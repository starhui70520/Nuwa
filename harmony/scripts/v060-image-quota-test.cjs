'use strict'
const test = require('node:test')
const assert = require('node:assert/strict')
const { randomUUID } = require('node:crypto')
const { sandbox, context, conversation, pageMethods, util, buffer } = require('./native-test-runtime.cjs')
const { turn, config, fixtureAttachment, invoke } = require('./native-test-turn.cjs')
const { fakeResponses, finished } = require('./native-test-stream.cjs')

const custom = { authMode: 'api-key', apiKey: 'test-no-real-credentials', model: 'custom', protocol: 'openai',
  baseUrl: 'https://custom.invalid/v1', thinking: true, search: false, attachmentBinding: 'binding',
  autoUseOtherQuotas: true, signedOut: false }
const modes = ['rankai-free', 'deepseek-account', 'api-key']
const photo = () => fixtureAttachment(randomUUID(), { isImage: true, name: 'studio-secret.jpg', mimeType: 'image/jpeg' })
const route = (api, mode = 'api-key', id = 'fixture-user') => api.nativeImageOwner(mode, { ...config, apiKey: id,
  accountToken: mode === 'deepseek-account' ? id : '' }, id)

test('0.6.0 every configured combination has exactly one order, never mixes tokens and defaults to manual', () => {
  const { api } = sandbox()
  for (let i = 0; i < 8; i++) {
    const rank = Boolean(i & 1)
    const token = i & 2 ? 'mock-account' : ''
    const settings = { ...custom, apiKey: i & 4 ? 'mock-key' : '' }
    const order = modes.filter((_, n) => i & (1 << n))
    const routes = api.nativeChatQuotaRoutes(settings, rank, 'mock-rank', token, 'https://rank.invalid', 'managed')
    assert.deepEqual(routes.map(r => r.mode), order)
    assert.equal(api.nativePreferredQuota(settings, rank, token), order[0] ?? 'unselected')
    for (const { mode, config: c } of routes) {
      assert.equal(c.accountToken, mode === modes[1] ? token : '')
      assert.equal(c.apiKey, mode === modes[0] ? 'mock-rank' : mode === modes[1] ? '' : settings.apiKey)
      assert.equal(c.protocol, mode === modes[1] ? 'anthropic' : 'openai')
    }
    for (const choice of modes) {
      assert.deepEqual(api.nativeQuotaOrder({ ...settings, authMode: choice, autoUseOtherQuotas: false }, rank, token),
        order.filter(m => m === choice))
    }
    assert.deepEqual(api.nativeQuotaOrder({ ...settings, signedOut: true }, true, token), [])
  }
})

test('0.6.0 only connect failures or explicit HTTP rejections permit fallback, never an SSE error or timeout', () => {
  const { api, load } = sandbox()
  const unavailable = (status, message, kind = 'http', event = false) =>
    api.nativeQuotaUnavailable(new api.NativeModelError(message, status, false, '', '', kind, undefined, event))
  for (const status of [401,402,404,408,429,500,502,503,504,529]) assert.ok(unavailable(status, 'unavailable'))
  for (const msg of ['insufficient_quota', '今日额度已用完', 'model_not_available', 'Your credit balance is too low']) {
    assert.ok(unavailable(403, msg))
  }
  for (const msg of ['invalid file_id', 'user input too long, exceeds max 32768 tokens', 'storage quota exceeded', 'content policy']) {
    assert.equal(unavailable(503, msg), false)
  }
  assert.equal(unavailable(503, 'unavailable', 'http', true), false)
  assert.equal(unavailable(200, 'insufficient_quota', 'protocol'), false)
  const { NativeStreamLifecycle } = load('./NativeStreamLifecycle')
  for (const code of [2300006,2300007,2300028,2300035,2300060,42]) {
    let fail
    const stream = new NativeStreamLifecycle('openai',{onDelta(){}, onClose(_, e){fail=e}})
    stream.disconnect(code,'arbitrary socket failure')
    assert.equal(api.nativeQuotaUnavailable(new api.NativeModelError(fail.message,fail.status,false,'','',
      fail.kind,undefined,fail.receivedEvent,fail.notSent)), [2300006,2300007].includes(code))
  }
})

test('0.6.0 the real page retries across three channels only before first use and keeps preferences untouched', async () => {
  const env = sandbox()
  const { api } = env
  Object.assign(api,env.load('./NativeReplyBilling'))
  for (const first of ['reject','thinking','tool','usage','title','body','abort','director']) {
    const settings = { ...custom, authMode: modes[0], locale: 'zh-CN', ttsMuted: true }
    const routes = api.nativeChatQuotaRoutes(settings, true, config.apiKey, 'fake-account', config.baseUrl, config.model)
    const attempts = []
    const fail = () => new api.NativeModelError('busy',503,false,'','')
    const state = turn(env,[],{ settings, quotaRoutes: () => routes,
      bindingForSession: () => first === 'director' ? {mode:'creation_session', groupId:'group'} : null,
      projectById: () => ({id:'group',name:'Fixture',description:'',characterIds:[]}),
      runCreationDirectorTurn: async (_ctx,c,_s,r) => { attempts.push(c.model); r.quotaCommitted=true; throw fail() }
    })
    state.reply.client.send = async (c, _messages, delta, event, title) => {
      attempts.push(c.model)
      if (first === 'thinking') delta('', 'reasoning')
      if (first === 'tool') event('tool_use',{stopReason:''})
      if (first === 'usage') event('usage',{stopReason:'', usage:{inputTokens:11}})
      if (first === 'title') title('new')
      if (first === 'body') delta('part', '')
      if (first === 'abort') state.reply.stopped = true
      if (attempts.length < 3) throw fail()
      delta('ok','')
      return { stopReason:'end_turn' }
    }
    state.page.applyReplyTitle = () => {}
    state.page.label = zh => zh
    await state.page.receive(context(), { ...routes[0].config }, state.session, state.reply)
    assert.equal(attempts.length, first === 'reject' ? 3 : 1, first + ': ' + JSON.stringify(state.reply.message.failure))
    if (first === 'reject') {
      assert.deepEqual(attempts, [config.model,'deepseek-flash','custom'])
      assert.equal(state.reply.message.content,'ok')
      assert.equal(state.reply.message.model,'custom')
    }
    assert.equal(settings.authMode, modes[0])
    assert.equal(settings.attachmentBinding,'binding')
  }
})

test('0.6.0 local photo search handles ordinals, comparisons, paired labels, ambiguity and opt-outs', () => {
  const {api} = sandbox()
  const rows = ['白塔', '黑猫', '银杏'].map((alias, i) => ({ key: alias, alias, caption: '', name: 'x.jpg',
    ordinal: i + 1, slot: i === 1 ? 2 : 1, round: i < 2 ? 5 : 7, external: false, description: i === 1 ? '蓝裙 银发 88192' : '' }))
  const lookup = (q, upload = false) => api.nativePhotoRecall(q, rows, upload).keys
  assert.deepEqual(lookup('第 5 轮的第二张图片'),['黑猫'])
  assert.deepEqual(lookup('对比第一张和第三张图'),['白塔','银杏'])
  assert.deepEqual(lookup('Compare the second image and the last photo'),['黑猫','银杏'])
  assert.deepEqual(lookup('倒数第二张图片有什么？'),['黑猫'])
  assert.deepEqual(lookup('最近两张图有哪些不同'),['黑猫','银杏'])
  assert.deepEqual(lookup('还记得银杏吗'),['银杏'])
  assert.deepEqual(lookup('看看编号 88192 的照片'),['黑猫'])
  assert.deepEqual(lookup('不要再看之前的图片'),[])
  assert.deepEqual(lookup('这张图是什么',true),[])
  assert.deepEqual(lookup('比较这张和第二张图片',true),['黑猫'])
  assert.deepEqual(lookup('继续讲故事'),[])
  assert.deepEqual(api.nativeBatchImageLabels('分别叫白塔、黑猫、银杏。',3), ['白塔','黑猫','银杏'])
  assert.deepEqual(api.nativeBatchImageLabels('分别叫甲、乙。',3), [])
  assert.equal(api.nativePhotoRecall('还记得白塔的照片吗',[...rows,{...rows[0],key:'other'}],false).ambiguous,true)
})

test('0.6.0 persisted sharing is owner, role, branch and occurrence bound, never leaks other chat metadata', async () => {
  const { api, fileIo } = sandbox()
  const ctx = context()
  const owner = route(api)
  const foreign = route(api,'api-key','mock-foreign')
  const primary = conversation(api,1)
  const file = photo()
  primary.messages[0].files = [file]
  primary.messages[0].content = 'PRIVATE-SOURCE-PROMPT'
  primary.messages[1].content = 'PRIVATE-SOURCE-REPLY'
  const dest = conversation(api,2)
  const src = {session:primary, characterId:'alice'}
  const to = {session:dest,characterId:'alice'}
  const resolve = async id => id === primary.id ? src : to
  const current = () => true
  const store = new api.NativeImageMemory()
  await store.remember(ctx,primary.id,primary.messages[0],owner,current)
  const rows = (s,target,who = owner) => s.rows(ctx,target,api.visibleMessages(target.session),who,undefined,resolve)
  assert.equal((await rows(store,to)).length,0)
  assert.equal((await rows(store,src,foreign)).length,0)
  const [row] = await rows(store,src)
  await assert.rejects(store.update(ctx,row,owner,'','character',resolve,current))
  await store.update(ctx,row,owner,'白塔','character',resolve,current)
  await store.update(ctx,row,owner,'','session',resolve,current,'secret-index')
  const boot = new api.NativeImageMemory()
  const shared = await rows(boot,to)
  assert.equal(shared.length,1)
  assert.equal(shared[0].alias,'白塔')
  assert.equal(shared[0].file.serverId,null)
  for (const sensitive of ['PRIVATE-SOURCE','secret-index','studio-secret.jpg','remote-']) {
    assert.ok(!JSON.stringify(shared).includes(sensitive))
  }
  assert.equal((await rows(boot,to,foreign)).length,0)
  assert.equal((await rows(boot,{...to,characterId:'bob'})).length,0)
  src.characterId = 'bob'
  assert.equal((await rows(boot,to)).length,0)
  src.characterId = 'alice'
  primary.messages[1].stopReason = 'refusal'
  assert.equal((await rows(boot,to)).length,0)
  primary.messages[1].stopReason = 'end_turn'
  file.excludeFromMemory = true
  assert.equal((await rows(boot,to)).length,0)
  file.excludeFromMemory = false
  const before = primary.rootMessageId
  primary.rootMessageId = 'removed'
  primary.messages[0].role = 'hidden'
  assert.equal((await rows(boot,to)).length,0)
  primary.messages[0].role = 'user'
  primary.rootMessageId = before
  await assert.rejects(boot.update(ctx,shared[0],owner,'leak','user',resolve,current))
  await boot.update(ctx,shared[0],owner,'','session',resolve,current)
  assert.equal((await rows(boot,to)).length,0)
  await boot.update(ctx,row,owner,'','off',resolve,current)
  await assert.rejects(boot.update(ctx,row,owner,'old','session',resolve,current,'late photo'))
  const [off] = await rows(boot,src)
  assert.equal(off.visibility,'off')
  assert.equal(off.description,'')
  assert.equal(off.alias,'')
  assert.ok(api.nativeImagePlan(primary.messages,{content:'第一张照片'},[off],boot.revision).hidden.has(file.id))
  const deleted = api.editNativePhotoOccurrence(primary,row.messageId,file,true)
  assert.equal(deleted.messages[0].files.length,0)
  assert.equal(primary.messages[0].files.length,1)
  await boot.prune(ctx,new Set(),[deleted])
  for (const data of fileIo.data.values()) {
    assert.ok(!data.toString().includes('fixture-user'))
    assert.ok(!data.toString().includes('secret-index'))
    assert.ok(!data.toString().includes(file.id))
  }
  assert.notEqual(api.nativeImageDescriptionScope(owner,'model-a'),api.nativeImageDescriptionScope(owner,'model-b'))
})

test('0.6.0 image memory reads the original after compaction and sends it once, independent of the transcript', async () => {
  const env = sandbox()
  const {api} = env
  const session = conversation(api,13,'original')
  const first = session.messages[0]
  const last = session.messages.at(-2)
  const selected = photo()
  first.files = [selected]
  const unrelated = photo()
  session.messages[2].files = [unrelated]
  last.content = '再看看第一张图'
  const history = session.messages.slice(0,-2)
  const rows = api.nativeImageRows(session,history,route(api),'',new Map())
  const plan = api.nativeImagePlan(history,last,rows,0)
  assert.equal(plan.hits.length,1)
  assert.equal(plan.hits[0].file.id,selected.id)
  session.compactions = [{id:'fold',startMessageId:first.id,endMessageId:history[7].id,coveredRounds:4,
    originalTokensEstimate:100,summaryTokensEstimate:8,title:'fixture',summary:'summary',createdAt:1,updatedAt:1,source:'auto'}]
  const snapshot = JSON.stringify(session)
  const page = pageMethods(api,['buildPreparedMessages','collectActiveHistoryFiles'])
  Object.assign(page,{session:()=>session,bindingForSession:()=>null,settings:{attachmentBinding:'b'},studioActiveTurnPrefix:new Map(),label:s=>s})
  const reply = {message:session.messages.at(-1),attachmentBinding:'b',imagePlan:plan}
  assert.equal(page.collectActiveHistoryFiles(session,session.messages,reply).length,0)
  const ref = {serverId:'',isImage:true,dataUrl:'data:image/jpeg;base64,AA=='}
  const prepared = new Map([[plan.hits[0].key,ref],[selected.id,ref],[unrelated.id,ref]])
  for (const protocol of ['openai','anthropic','gemini']) {
    const payload = page.buildPreparedMessages(session,{...config,protocol},reply,prepared,new Set(),6)
    assert.equal(payload.flatMap(m=>m.files??[]).length,1)
    assert.equal(payload.at(-1).content,last.content)
    assert.ok(payload.at(-3).content.includes('历史图片'))
    const occurrence = payload.at(-3).fileOrigins[0].occurrence
    const retry = page.buildPreparedMessages(session,{...config,protocol},reply,prepared,new Set([occurrence]),6)
    assert.equal(retry.flatMap(m=>m.files??[]).length,0)
  }
  assert.equal(JSON.stringify(session),snapshot)
})

test('0.6.0 unreliable transport evidence and certificate errors cannot trigger another paid request', () => {
  const { api, load } = sandbox()
  const { NativeStreamLifecycle } = load('./NativeStreamLifecycle')
  const failed = (header, body, close) => {
    let failure
    const stream = new NativeStreamLifecycle('openai', {onDelta(){},onClose(_,e){failure=e}})
    if (header) stream.headers({'Status-Line':'HTTP/2 '+header,'Content-Type':'application/json'})
    if (body) stream.data(buffer(body))
    close(stream)
    assert.ok(failure)
    const e = new api.NativeModelError(failure.message, failure.status, failure.receivedContent, '', '',
      failure.kind, undefined, failure.receivedEvent, failure.notSent, failure.replayUnsafe)
    return api.nativeQuotaUnavailable(e)
  }
  assert.equal(failed(503,'temporarily unavailable',s=>s.finish(503)),true)
  for (const [status, text, end] of [
    [503,'certificate verification failed',s=>s.finish(503)],
    [503,'SSL handshake aborted',s=>s.finish(503)],
    [503,'上游证书无效',s=>s.finish(503)],
    [503,'unavailable',s=>s.finish(200)],
    [403,'quota exceeded',s=>s.finish(503)],
    [503,'unexpected',s=>s.disconnect(2300060,'bad certificate')],
    [503,'x'.repeat(8193),s=>s.finish(503)],
    [503,JSON.stringify({usage:{output_tokens:1},error:{message:'busy'}}),s=>s.finish(503)],
    [503,JSON.stringify([{message:'busy'},{message:'cancel'}]),s=>s.finish(503)],
    [503,'data: {"choices":[{}]}\n\n',s=>s.finish(503)],
    [0,'',s=>s.failedToStart(2300060)],
    [0,'',s=>s.failedToStart()],
  ]) assert.equal(failed(status,text,end),false)
})

test('0.6.0 real director commits the provider before actor or synthesis errors', async () => {
  for (const actorFails of [true,false]) {
    const env = sandbox()
    const { api } = env
    Object.assign(api,env.load('./NativeReplyBilling'))
    const settings={...custom,authMode:modes[0],locale:'zh-CN',ttsMuted:true}
    const routes=api.nativeChatQuotaRoutes(settings,true,config.apiKey,'fake-account',config.baseUrl,config.model)
    const state=turn(env,[],{
      settings,quotaRoutes:()=>routes,
      bindingForSession:()=>({mode:'creation_session',groupId:'group'}),
      projectById:()=>({id:'group',name:'Fixture',description:'',characterIds:['character']})
    })
    const responses=[finished(invoke)]
    if (!actorFails) responses.push(finished('走进城门'))
    responses.push({status:503,body:'temporarily unavailable'})
    const sent=fakeResponses(env.http,responses)
    await state.page.receive(context(),{...routes[0].config},state.session,state.reply)
    assert.equal(state.reply.quotaCommitted,true)
    assert.equal(sent.length,actorFails?2:3)
    assert.equal(state.reply.wireBinding,undefined)
    assert.equal(settings.authMode,modes[0])
  }
})

test('0.6.0 a conversation copy preserves photo ownership and forget requests, never the original grants', async () => {
  const {api}=sandbox()
  const ctx=context()
  const owner=route(api)
  const other=route(api,'api-key','other-test-user')
  const original=conversation(api,2)
  const first=photo(), second=photo()
  original.messages[0].files=[first]
  original.messages[2].files=[second]
  const store=new api.NativeImageMemory()
  const current=()=>true
  const source={session:original,characterId:'role-a'}
  const resolve=async()=>source
  const rows=(s,session,who)=>s.rows(ctx,{session,characterId:'role-a'},api.visibleMessages(session),who,'',resolve,false)
  await store.remember(ctx,original.id,original.messages[0],owner,current)
  await store.remember(ctx,original.id,original.messages[2],owner,current)
  const [a,b]=await rows(store,original,owner)
  await store.update(ctx,a,owner,'private-label','character',resolve,current)
  await store.update(ctx,b,owner,'','off',resolve,current)
  const copy=api.branchConversation(original,new Set(),'new','branch')
  await store.copyOwnership(ctx,original,copy,current)
  const reloaded=new api.NativeImageMemory()
  assert.deepEqual(await rows(reloaded,copy,other),[])
  const [fresh,disabled]=await rows(reloaded,copy,owner)
  assert.equal(fresh.visibility,'session')
  assert.equal(fresh.alias,'')
  assert.equal(disabled.visibility,'off')
  await assert.rejects(reloaded.remember(ctx,copy.id,copy.messages[0],other,current))
  await assert.rejects(reloaded.remember(ctx,copy.id,copy.messages[0],'',current))
  assert.equal((await rows(reloaded,original,owner))[0].alias,'private-label')
})

test('0.6.0 compaction hides irrelevant photos, respects opt-out and keeps at most six carried + recalled images', () => {
  const {api}=sandbox()
  const session=conversation(api,10)
  const ids=[]
  for (let i=0;i<9;i++) {
    const file=photo()
    session.messages[i*2].files=[file]
    session.messages[i*2].content=i===0?'角色设定，请遵守':'test '+i
    ids.push(file.id)
  }
  const history=session.messages.slice(0,-2)
  const rows=api.nativeImageRows(session,history,route(api),'',new Map())
  const lookup=query=>api.nativeImagePlan(history,{content:query},rows,0,false,ids)
  const plain=lookup('继续讲故事')
  assert.deepEqual(ids.filter(id=>!plain.hidden.has(id)),[ids[0]])
  const declined=lookup('不要再看之前的图片')
  assert.ok(ids.every(id=>declined.hidden.has(id)))
  for (const query of ['这次不要查看任何历史图片，请只回答 NA。', '请勿回看那张照片', '不要附带旧相片', 'Do not upload prior pictures.']) {
    const declinedByUser = lookup(query)
    assert.ok(ids.every(id=>declinedByUser.hidden.has(id)), query)
  }
  const inventory=lookup('所有图片')
  assert.equal(ids.filter(id=>!inventory.hidden.has(id)).length,6)
  const requested=lookup('再看第七张图')
  assert.equal(requested.hits[0].file.id,ids[6])
  assert.ok(requested.hidden.has(ids[6]))
  assert.ok(ids.filter(id=>!requested.hidden.has(id)).length+requested.hits.length<=6)
})

test('0.6.0 role bubbles read the current row and omit hidden reasoning across stream, settle and retry', () => {
  const { api, load } = sandbox({ './markdown/NativeMarkdownAst': {} })
  const { splitCharacterChatBubbles } = load('./NativeCharacterStudio')
  const page = pageMethods({ ...api, splitCharacterChatBubbles },
    ['settledCharacterBubbles', 'plainCharacterBubble', 'withCitationMarkers'])
  let row = { id: 'same-row', role: 'assistant', status: 'pending', content: '' }
  const current = () => row
  assert.deepEqual(page.settledCharacterBubbles(current), [])
  row = { ...row, status: 'complete', content: '工具内容第一段\n\n第二段', toolTimeline: { answerOffset: 4 } }
  assert.deepEqual(page.settledCharacterBubbles(current), ['第一段', '第二段'])
  row = { ...row, content: '工具内容1795' }
  assert.deepEqual(page.settledCharacterBubbles(current), ['1795'])
  row = { ...row, content: '工具内容3101' }
  assert.deepEqual(page.settledCharacterBubbles(current), ['3101'])
  const { nativeBubbleRenderKey } = load('./NativeMarkdownStructure')
  assert.notEqual(nativeBubbleRenderKey('1795'), nativeBubbleRenderKey('3101'))
  assert.equal(nativeBubbleRenderKey('1795'), nativeBubbleRenderKey('1795'))
  assert.equal(page.plainCharacterBubble('无图'), true)
  assert.equal(page.plainCharacterBubble('1795 3101'), true)
  for (const text of ['**Markdown**', '[citation:1]', 'https://example.com', 'A\nB', '1. item', '$x$']) {
    assert.equal(page.plainCharacterBubble(text), false, text)
  }
})

test('0.6.0 long press uses selectable original text without a separate action or sheet', () => {
  const read = file => require('node:fs').readFileSync(require('node:path').join(__dirname, '../entry/src/main/ets', file), 'utf8')
  const page = read('pages/NativeChat.ets')
  assert.doesNotMatch(page, /NativeTextSelectionSheet|NativeSelectTextOutlineIcon|openTextSelection|nuwa-select-text-/)
  const userText = page.slice(page.indexOf('Text(message.content)'), page.indexOf('NativeMessageCopyButton({ text: message.content'))
  assert.match(userText, /native_chat_bubble'\)\)\.copyOption\(CopyOptions\.LocalDevice\)/)
  assert.match(page, /Text\(bubble\)[\s\S]{0,220}\.copyOption\(CopyOptions\.LocalDevice\)/)
  assert.match(page, /this\.characterImAssistantMessage\(\s*this\.activeCharacter\(\)!,\s*\(\) => this\.activeReplyMessage\(message\(\)\.id\) \?\? message\(\),\s*message,/)
  const markdown = read('native/NativeMarkdown.ets')
  assert.match(markdown, /NativeMessageSelection\(\{ streaming: this\.loading/)
  assert.match(markdown, /\.copyOption\(CopyOptions\.LocalDevice\)/)
  assert.match(read('native/NativeMessageSelection.ets'), /!this\.streaming && deviceInfo\.apiAvailable\('26\.0\.0'\)/)
})

test('0.6.0 billed metadata in a validation body blocks protocol renegotiation and compaction replay', async () => {
  const env=sandbox()
  const {api}=env
  const sent=fakeResponses(env.http,[{status:400,body:JSON.stringify({
    error:{message:'unsupported stream_options; maximum context length exceeded'},
    usage:{input_tokens:20,output_tokens:4}
  })}])
  const client=new api.NativeChatClient()
  const guard=new api.NativeRequestCompatibility({...config})
  const {nativeCompactionRecovery}=env.load('./NativeCompactionRecovery')
  await assert.rejects(client.send({...config},[{role:'user',content:'fixture'}],()=>{}),e=>{
    assert.equal(e.replayUnsafe,true)
    assert.equal(guard.canRetry(e),false)
    assert.equal(api.nativeQuotaUnavailable(e),false)
    assert.equal(nativeCompactionRecovery(e).action,'pause')
    return true
  })
  assert.equal(sent.length,1)
})
