'use strict'

/**
 * 模块职责：平台赞助上下文压缩（`NativeCompactionRunner`）故障恢复与并发控制回归测试套件，覆盖限流/超时/5xx 停队、413 二分拆分降级、已派发成功保留、授权变更中止及自动压缩失败单次直发回退。
 * 调用链与依赖：通过 `node:test` 运行，依赖 `./native-test-runtime.cjs`、`./native-test-turn.cjs` 与 `./native-test-stream.cjs` 驱动 `NativeContextCompaction`、`NativeChatStorage` 及 `NativeChat.executeCompaction`。
 * 核心约束：
 * 1. 遇到 429/408/5xx/401/402 或网络错误时必须立即暂停后续排队分块，且绝不重放失败请求；已并发派发且正常完成的兄弟分块仍须落盘保留。
 * 2. 仅无流事件前置的明确输入超限（413 或 `context_length_exceeded` 等）允许二分拆分为严格更小的两个子块重试；不可再分的最小块最多剥离可选 `previousSummaries` 试探一次，严禁丢弃对话轮次或死循环。
 */
const test = require('node:test')
const assert = require('node:assert/strict')
const { sandbox, conversation, context, gate, buffer } = require('./native-test-runtime.cjs')
const { config, turn, fixtureAttachment } = require('./native-test-turn.cjs')
const { fakeResponses, later, event, fragment, finished } = require('./native-test-stream.cjs')

const failure = (status, message='fixture') => ({ status, body: JSON.stringify({ error: { message } }) })
const prompt = request => request.body.messages.find(row => row.role==='user').content
const promptBytes = request => Buffer.byteLength(JSON.stringify(prompt(request)))
const range = item => [item.startRoundNumber, item.endRoundNumber]
const retained = block => [block.start, block.end]
/** 生成指定分块数量的待压缩长对话与目标分块序列（按最长块递归二分）。 */
function batch(api, size=3) {
  const row = conversation(api, size>4 ? 32 : 20)
  const [target] = api.selectBatchNativeCompactionTargets(row)
  const chunks = [target]
  while (chunks.length<size) {
    const longest = Math.max(...chunks.map(part => part.rounds.length))
    const index = chunks.findLastIndex(part => part.rounds.length===longest)
    const split = api.splitNativeCompactionTarget(chunks[index])
    assert.ok(split)
    chunks.splice(index,1,split.left,split.right)
  }
  return {row,chunks}
}
/** 启动 `NativeCompactionRunner` 并收集分块状态、已提交摘要跨度与进度回调历史。 */
function run(env, chunks, opts={}) {
  const runner = new env.api.NativeCompactionRunner()
  const blocks = [], spans = [], progress = []
  const job = runner.runTargets(config, chunks, opts.source || 'manual', (span,target) => {
    if (opts.commit && !opts.commit(span,target)) return false
    spans.push(span)
    return true
  }, p => progress.push(p), opts.previous, opts.readAttachment, info => blocks.push(info), opts.current)
  return { runner, job, blocks, spans, progress }
}

test('sponsored compaction pauses both manual and automatic batches on rate limits, timeouts and server errors', async () => {
  for (const [status,reason] of [[429,'rate_limit'],[408,'timeout'],[500,'service'],[504,'service'],[599,'service'],
    [401,'failed'],[402,'failed']]) {
    for (const source of ['auto','manual']) {
      const env = sandbox()
      const {chunks} = batch(env.api)
      const sent = fakeResponses(env.http, [failure(status,'user input too long exceeds max 32768 tokens'),finished('unexpected')])
      const { job, blocks, spans, progress } = run(env,chunks,{source})
      const result = await job
      assert.equal(sent.length,1)
      assert.equal(sent[0].destroyed,true)
      assert.equal(spans.length,0)
      assert.deepEqual([result.status,result.errorCode,result.failureReason],['failed',status,reason])
      assert.deepEqual([result.total,result.succeeded,result.failed,result.skipped],[3,0,1,2])
      assert.deepEqual(blocks.map(b => b.result),[reason,'skipped','skipped'])
      assert.deepEqual(result.uncovered.map(retained),chunks.map(range))
      assert.deepEqual(progress.at(-1),{done:1,total:3})
    }
  }
})

test('sponsored compaction stops after a network failure and does not reissue the same request', async () => {
  const env = sandbox()
  const {chunks} = batch(env.api)
  let sent = 0, destroyed = 0
  env.http.createHttp = () => ({
    on() {}, destroy() { destroyed++ },
    async requestInStream() { sent++; throw { code: 1, message: 'offline' } }
  })
  const result = await run(env,chunks).job
  assert.deepEqual([sent,destroyed],[1,1])
  assert.deepEqual([result.failureReason,result.failed,result.skipped],['network',1,2])
  assert.equal(result.errorCode,undefined)
})

test('sponsored compaction stops on interrupted, malformed, metadata-only or explicitly errored streams', async () => {
  for (const response of [
    fragment('partial'), 'data: {\n\n', event({ error:{message:'context_length_exceeded'} }),
    event({usage:{prompt_tokens:8}}) + event({error:{message:'too many tokens'}}),
    [fragment('partial'),()=>{throw new Error('reset')}], fragment('unknown','unexpected')
  ]) {
    const env=sandbox()
    const {chunks}=batch(env.api)
    const sent=fakeResponses(env.http,[response,finished('unexpected')])
    const {job,spans}=run(env,chunks)
    const result=await job
    assert.deepEqual([sent.length,spans.length],[1,0])
    assert.deepEqual([result.status,result.failureReason,result.failed,result.skipped],['failed','incomplete',1,2])
  }
})

test('a delayed 413 after a stream event does not authorize compaction splitting', async () => {
  const env=sandbox()
  const {chunks}=batch(env.api)
  let count=0
  env.http.createHttp=()=>{
    const listeners={}
    return {
      on(key,fn){listeners[key]=fn},destroy(){},
      async requestInStream(){
        count++
        listeners.headersReceive({'content-type':'text/event-stream'})
        listeners.dataReceive(buffer(event({usage:{prompt_tokens:8}})))
        return 413
      }
    }
  }
  const result=await run(env,chunks).job
  assert.equal(count,1)
  assert.deepEqual([result.failureReason,result.errorCode,result.skipped],['incomplete',413,2])
})

test('a rejected stream option or unrelated client error cannot replay sponsored input', async () => {
  for (const message of ['unsupported stream_options','invalid field include_usage','unsupported context property',
    'unsupported token counter','invalid parameter']) {
    const env=sandbox()
    const {chunks}=batch(env.api,1)
    const sent=fakeResponses(env.http,[failure(422,message),finished('unexpected')])
    const result=await run(env,chunks).job
    assert.equal(sent.length,1,message)
    assert.equal(result.status,'failed')
    assert.equal(result.failureReason,'failed')
    assert.deepEqual(result.uncovered.map(retained),chunks.map(range))
  }
})

test('only explicit size rejections allow resubmission and both child transcripts must be smaller', async () => {
  for (const [status,detail] of [[413,''],[400,'context_length_exceeded'],[422,'prompt too long'],
    [400,'user input too long exceeds max 32768 tokens'],[422,'输入超过上限']]) {
    const env=sandbox()
    const {chunks}=batch(env.api,1)
    const sent=fakeResponses(env.http,[failure(status,detail),finished('前半'),finished('后半')])
    const {job,spans,blocks,progress}=run(env,chunks)
    const result=await job
    assert.deepEqual([result.status,result.total,result.failed,result.skipped],['success',2,0,0])
    assert.equal(sent.length,3)
    assert.ok(sent.slice(1).every(r=>promptBytes(r)<promptBytes(sent[0])))
    assert.equal(spans[0].startMessageId,chunks[0].startMessageId)
    assert.equal(spans[1].endMessageId,chunks[0].endMessageId)
    assert.equal(spans[0].coveredRounds+spans[1].coveredRounds,chunks[0].rounds.length)
    assert.equal(blocks[0].end+1,blocks[1].start)
    assert.deepEqual(result.uncovered,[])
    assert.deepEqual(progress.at(-1),{done:2,total:2})
  }
})

test('a split never expands the request when intervening previous summaries grow', async () => {
  const env=sandbox()
  const {chunks}=batch(env.api,1)
  const sent=fakeResponses(env.http,[failure(413),finished('前半'),finished('后半')])
  const previous=()=>sent.length ? [{title:'新增',summary:'增长'.repeat(5000)}] : []
  const outcome=await run(env,chunks,{previous}).job
  assert.equal(outcome.succeeded,2)
  assert.equal(sent.length,3)
  assert.ok(sent.slice(1).every(r=>promptBytes(r)<promptBytes(sent[0])))
  assert.equal(chunks[0].previousSummaries.length,0)
})

test('a minimal rejected block can drop optional context but never discard a conversation round or loop', async () => {
  const env=sandbox()
  const target=batch(env.api,4).chunks.at(-1)
  assert.equal(env.api.splitNativeCompactionTarget(target),null)
  target.previousSummaries=[{title:'前文',summary:'参考'}]
  const sent=fakeResponses(env.http,[failure(413),failure(413),finished('unexpected')])
  const result=await run(env,[target]).job
  assert.equal(sent.length,2)
  assert.ok(promptBytes(sent[1])<promptBytes(sent[0]))
  for (const round of target.rounds) assert.ok(prompt(sent[1]).includes(round.question.content))
  assert.equal(target.previousSummaries.length,1)
  assert.deepEqual([result.total,result.failed,result.failureReason],[1,1,'too_large'])
  assert.deepEqual(result.uncovered.map(retained),[range(target)])
})

test('a paused batch accepts an already dispatched success, wakes pending attachment reads and leaves the queue untouched', async () => {
  const env=sandbox()
  const {chunks}=batch(env.api,5)
  chunks[3].rounds[0].question.files=[fixtureAttachment('slow')]
  const trigger=gate(),complete=gate(),reading=gate(),held=gate()
  const rateLimit=async()=>{await trigger.promise;return failure(429)}
  rateLimit.status=429
  const sent=fakeResponses(env.http,[finished('开头'),rateLimit,async()=>{await complete.promise;return finished('已发出')},
    finished('unexpected'),finished('unexpected')])
  const state=run(env,chunks,{readAttachment:async()=>{reading.resolve();return held.promise}})
  await reading.promise
  assert.equal(sent.length,3)
  trigger.resolve()
  await later()
  assert.equal(sent.length,3)
  complete.resolve()
  const result=await state.job
  held.resolve('迟到正文')
  await later()
  assert.equal(sent.length,3)
  assert.deepEqual(state.spans.map(s=>s.summary),['开头','已发出'])
  assert.deepEqual([result.status,result.succeeded,result.failed,result.skipped,result.total],['partial',2,1,2,5])
  assert.deepEqual(result.uncovered.map(retained),[chunks[1],chunks[3],chunks[4]].map(range))
  assert.deepEqual(result.uncovered.map(b=>b.result),['rate_limit','skipped','skipped'])
  assert.deepEqual(state.progress.at(-1),{done:3,total:5})
  assert.equal(state.blocks.length,5)
})

test('an in-flight 413 cannot restart a paused queue or abandon another already dispatched success', async () => {
  const env=sandbox()
  const {chunks}=batch(env.api,5)
  const release=gate()
  const oversized=async()=>{await release.promise;return failure(413)}
  oversized.status=413
  const sent=fakeResponses(env.http,[finished('开头'),failure(504),oversized,
    async()=>{await release.promise;return finished('已发出')},finished('unexpected')])
  const state=run(env,chunks)
  await later()
  assert.equal(sent.length,4)
  release.resolve()
  const result=await state.job
  assert.equal(sent.length,4)
  assert.deepEqual([result.succeeded,result.failed,result.skipped,result.total],[2,2,1,5])
  assert.equal(result.errorCode,504)
  assert.equal(result.failureReason,'service')
  assert.deepEqual(result.uncovered.map(b=>b.result),['service','too_large','skipped'])
})

test('accepted compaction stays durable after overload and a later manual run selects only uncovered history', async () => {
  const env=sandbox()
  const {api}=env
  const {row,chunks}=batch(api)
  let current=row
  const guard=new api.NativeCompactionCommitGuard(row)
  const sent=fakeResponses(env.http,[finished('保留已完成摘要'),failure(429),finished('unexpected')])
  const state=run(env,chunks,{commit:(span,target)=>{
    const updated=guard.commit(current,span,target,false)
    if (!updated) return false
    current=updated
    return true
  }})
  const result=await state.job
  assert.equal(sent.length,2)
  assert.deepEqual([result.status,result.succeeded,result.failed,result.skipped],['partial',1,1,1])
  assert.deepEqual(result.uncovered.map(retained),chunks.slice(1).map(range))
  const ctx=context()
  await new api.NativeChatStorage().saveConversations(ctx,{sessions:[current],activeId:current.id})
  const reloaded=await new api.NativeChatStorage().loadConversations(ctx)
  current=reloaded.sessions[0]
  assert.equal(current.compactions.length,1)
  assert.equal(current.compactions[0].summary,'保留已完成摘要')
  const originalId=current.compactions[0].id
  const rest=api.selectBatchNativeCompactionTargets(current)
  assert.ok(rest.length)
  assert.equal(rest[0].startRoundNumber,chunks[1].startRoundNumber)
  assert.ok(rest.every(t=>t.startRoundNumber>chunks[0].endRoundNumber))
  const resumeGuard=new api.NativeCompactionCommitGuard(current)
  const resumed=fakeResponses(env.http,rest.map(()=>finished('继续整理')))
  const next=await run(env,rest,{commit:(span,target)=>{
    current=resumeGuard.commit(current,span,target,false)
    return !!current
  }}).job
  assert.equal(next.status,'success')
  assert.equal(resumed.length,rest.length)
  assert.equal(current.compactions.filter(span=>span.id===originalId).length,1)
  assert.deepEqual(current.messages.map(m=>m.content),row.messages.map(m=>m.content))
})

test('a changed authorization while awaiting an attachment or a split stops before the next sponsored send', async () => {
  for (const stage of ['preparation','split','commit']) {
    const env=sandbox()
    const {chunks}=batch(env.api)
    let valid=true
    chunks[0].rounds[0].question.files=[fixtureAttachment('document')]
    const first=async()=>{
      valid=false
      return stage==='split' ? failure(413) : finished('late answer')
    }
    first.status=stage==='split'?413:200
    const sent=fakeResponses(env.http,[first,finished('unexpected')])
    const state=run(env,chunks,{current:()=>valid,readAttachment:async()=>{
      if(stage==='preparation') valid=false
      return 'fixture'
    }})
    const result=await state.job
    assert.equal(sent.length,stage==='preparation'?0:1)
    assert.equal(state.spans.length,0)
    assert.equal(result.failureReason,'changed')
    assert.equal(result.uncovered.length,result.total)
  }
})

test('pausing on overload reports failed and skipped ranges and does not silently grant a future manual request', async () => {
  const env=sandbox()
  const {row,chunks}=batch(env.api)
  const {page,notices}=turn(env,[])
  page.history={sessions:[row],activeId:row.id}
  page.settings={authMode:'api-key',attachmentBinding:'binding',autoCompactEnabled:false,automaticCompactionBinding:''}
  const sent=fakeResponses(env.http,[finished('已完成'),failure(429),finished('unexpected')])
  await page.executeCompaction(context(),row,chunks,false)
  assert.equal(sent.length,0)
  await page.executeCompaction(context(),row,chunks,false,undefined,'binding')
  assert.equal(sent.length,2)
  assert.equal(page.session().compactions.length,1)
  const notice=notices.at(-1)
  assert.match(notice,/已整理 1 段，2 段保留原文/)
  assert.match(notice,/失败 1，未处理 1/)
  assert.ok(notice.includes('第 '+chunks[1].startRoundNumber+'–'+chunks[2].endRoundNumber+' 轮'))
  assert.match(notice,/请求受限/)
  assert.match(env.logs.at(-1)[3],/status=partial accepted=1 retained=2 failed=1 skipped=1/)
  assert.equal(env.logs.filter(entry=>entry[2]==='Compaction block').length,3)
  assert.doesNotMatch(JSON.stringify(env.logs),/已完成|fixture|simulated|api\.rankai/)
  assert.equal(page.compactionRunners.size,0)
  assert.equal(page.settings.automaticCompactionBinding,'')
  await page.executeCompaction(context(),page.session(),chunks.slice(1),false)
  assert.equal(sent.length,2)
})

test('an uncertain automatic compaction leaves the original chat request available exactly once', async () => {
  const env=sandbox()
  const {row,chunks}=batch(env.api)
  const state=turn(env,[])
  const {page,question,reply}=state
  row.autoCompact=true
  const previous=row.messages.at(-1)
  previous.selectedChildId=question.id
  question.parentId=previous.id
  row.messages.push(question,reply.message)
  reply.sessionId=row.id
  page.history={sessions:[row],activeId:row.id}
  page.settings={authMode:'api-key',attachmentBinding:'binding',autoCompactEnabled:true,
    automaticCompactionBinding:'binding',ttsMuted:true}
  page.runAutoCompactionBeforeSend=async(ctx,id,activeReply)=>{
    assert.equal(id,row.id)
    await page.executeCompaction(ctx,row,chunks,false,activeReply)
  }
  const sent=fakeResponses(env.http,[failure(408),finished('实际聊天')])
  await page.receive(context(),{...config},row,reply)
  assert.equal(sent.length,2)
  assert.equal(sent[0].body.messages.length,2)
  assert.ok(sent[1].body.messages.length>2)
  assert.equal(page.session().messages.at(-1).content,'实际聊天')
  assert.equal(page.session().messages.at(-1).status,'done')
  assert.equal(page.session().compactions?.length??0,0)
  assert.equal(reply.autoCompaction,undefined)
  assert.match(state.notices.at(-1),/请求超时/)
})

test('aborting a running batch retains accepted blocks and does not dispatch anything after cancellation', async () => {
  const env=sandbox()
  const {chunks}=batch(env.api)
  const live=gate(),held=gate()
  const sent=fakeResponses(env.http,[finished('完成'),async()=>{live.resolve();return held.promise},finished('unexpected')])
  const state=run(env,chunks)
  await live.promise
  state.runner.abort()
  const result=await state.job
  held.resolve(finished('late'))
  await later()
  assert.equal(sent.length,2)
  assert.deepEqual([result.status,result.succeeded,result.failed],['aborted',1,0])
  assert.equal(state.spans.length,1)
  assert.deepEqual(result.uncovered.map(retained),chunks.slice(1).map(range))
  assert.ok(result.uncovered.every(b=>b.result==='aborted'))
})

test('uncovered range display joins adjacent rounds, skips accepted ones, and keeps disjoint ranges separate', () => {
  const {api}=sandbox()
  const list = [[7,9,'skipped'],[1,2,'failed'],[4,5,'accepted'],[6,6,'service'],[12,12,'failed']]
    .map(([start,end,result])=>({start,end,result,summary:0,original:1}))
  const copy=structuredClone(list)
  assert.equal(api.nativeUncoveredRoundRanges(list),'1–2, 6–9, 12')
  assert.deepEqual(list,copy)
  assert.equal(api.nativeUncoveredRoundRanges([]),'')
})
