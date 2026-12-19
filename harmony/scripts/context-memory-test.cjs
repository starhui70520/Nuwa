'use strict'

/**
 * 模块职责：上下文记忆投影、压缩摘要关键词召回、UTF-8/DOCX 双端截断代理对完整性、场景识别（创作/通用）、1M 长上下文释放阈值及规则附件携带策略测试套件。
 * 调用链与依赖：通过 `node:test` 运行，依赖 `./native-test-runtime.cjs` 沙箱测试 `NativeContextCompaction`、`NativeChatAttachments`、`NativeBackupZip`、`NativeChatStorage` 及 `NativeChat.buildPreparedMessages`。
 * 核心约束：
 * 1. 角色开场白仅在活跃 `character_chat` 会话且位于当前可见根路径时注入一次；`excludeFromMemory: true` 的隐私附件绝不随压缩记忆携带或写入压缩转录稿。
 * 2. 超长文本与跨窗口 DOCX 提取在保留首尾片段时必须严格通过 `isWellFormed()` 校验，禁止产生孤立 UTF-16 代理项或 `U+FFFD` 替换符。
 */
const test = require('node:test')
const assert = require('node:assert/strict')
const {randomUUID} = require('node:crypto')
const {sandbox,pageMethods,conversation,context} = require('./native-test-runtime.cjs')
function doc(name='rules.txt',size=512,options={}) {
  return {id:randomUUID(),name,size,mimeType:'text/plain',purpose:'user_data',createdAt:1700000000000,
    isImage:false,local:true,serverId:null,...options}
}
function memory(row, n=2, keywords=[]) {
  return {id:randomUUID(),startMessageId:row.messages[0].id,endMessageId:row.messages[2*n-1].id,coveredRounds:n,
    title:'林场',summary:'林场笔记',keywords,createdAt:row.createdAt,updatedAt:row.createdAt,source:'auto',
    summaryTokensEstimate:20,originalTokensEstimate:1000}
}

test('only active character greeting is carried once across the initial prompt, branch edits and compaction',() => {
  const {api} = sandbox()
  for (const count of [1,5]) {
    const row = conversation(api,count)
    if (count>1) row.compactions = [memory(row,2)]
    const greeting = api.createConversationMessage('assistant','夜风微凉，先坐吧。','',row.createdAt-1,'done')
    greeting.selectedChildId = row.rootMessageId
    row.messages[0].parentId = greeting.id
    row.messages.unshift(greeting)
    row.rootMessageId = greeting.id
    const page = pageMethods(api,['buildPreparedMessages'])
    let mode = 'character_chat'
    Object.assign(page,{ settings:{},session:() => row,studioActiveTurnPrefix:new Map(),bindingForSession:id => ({mode,sessionId:id}) })
    const reply={message:row.messages.at(-1)}
    const payload=()=>page.buildPreparedMessages(row,{protocol:'openai'},reply,new Map(),new Set(),6)
    assert.equal(JSON.stringify(payload()).split(greeting.content).length,2)
    assert.equal(payload()[0].role,'user')
    mode='creation_session'
    assert.doesNotMatch(JSON.stringify(payload()), /夜风微凉/)
    mode='character_chat'
    row.rootMessageId=row.messages[1].id
    row.messages[1].parentId=null
    assert.doesNotMatch(JSON.stringify(payload()), /夜风微凉/)
  }
})

test('unquoted long Han and multiword English index terms trigger recall without a generic recall verb', () => {
  const {api}=sandbox()
  for(const [keyword,query] of [['林场避难所','去林场避难所吧'],['Project Pine','open PROJECT   pine now']]) {
    const row=conversation(api,5,'正常回应')
    row.messages[1].content=keyword+' 的暗号为 PINE-91'
    row.compactions=[memory(row,3,[keyword])]
    const match=api.recallNativeRelevantHistory(query,row)
    assert.deepEqual(match?.roundNumbers,[1])
    assert.match(match.blockText,/PINE-91/)
    if (keyword.startsWith('Project')) assert.equal(api.recallNativeRelevantHistory('Project Pineapple',row),null)
    row.messages.at(-1).content=keyword
    assert.equal(api.recallNativeRelevantHistory(query,row),null)
    row.messages.at(-1).content='正常回应'
    row.compactions[0].disabled=true
    assert.equal(api.recallNativeRelevantHistory(query,row),null)
  }
})

test('UTF-8 and DOCX extracts and transcript-level caps preserve both ends without broken surrogate pairs',async () => {
  const {api,fileIo,load} = sandbox()
  const ctx=context()
  const offsets=new Map()
  fileIo.lseek=(fd,offset)=>offsets.set(fd,offset)
  fileIo.read=async (fd,output)=>{
    const offset=offsets.get(fd) ?? 0
    const n=fileIo.readSync(fd,output,{offset})
    offsets.set(fd,offset+n)
    return n
  }
  const zip=load('./NativeBackupZip')
  const store=new api.NativeChatAttachments()
  const text='HEAD🌓' + '在林场🌿'.repeat(12000) + '🌙END'
  const original=Buffer.from(text)
  const word=zip.writeBackupZip([{name:'word/document.xml',data:Buffer.from('<w:p><w:t>'+text+'</w:t></w:p>')}])
  for (const [name,bytes] of [['notes.txt',original],['notes.docx',word]]) {
    const file=doc(name,bytes.length)
    fileIo.data.set(store.originalPath(ctx,file),Buffer.from(bytes))
    const clipped=await store.readTextForCompaction(ctx,file,6000)
    assert.ok(clipped?.startsWith('HEAD🌓') && clipped.endsWith('🌙END') && clipped.length<=6000)
    assert.equal(clipped.isWellFormed(),true)
    assert.doesNotMatch(clipped,/�/)
    const row=conversation(api,12)
    row.messages[0].files=[file]
    const transcript=api.formatTranscriptForNativeCompaction(api.selectBatchNativeCompactionTargets(row)[0],
      new Map([[file.id,text]]))
    assert.match(transcript,/HEAD🌓/)
    assert.match(transcript,/🌙END/)
  }
})

test('manual 42-round eligible range avoids a two-round tail, both pressure splits retain scene and previous memory',() => {
  const {api}=sandbox()
  const row=conversation(api,50,'短回复')
  const targets=api.selectBatchNativeCompactionTargets(row)
  assert.equal(targets.length,2)
  assert.equal(targets.flatMap(t=>t.rounds).length,42)
  assert.ok(targets.every(t=>t.rounds.length>=6 && t.rounds.length<=40))
  const target=targets[0]
  target.scene='creative'
  target.previousSummaries=[memory(row)]
  const {left,right}=api.splitNativeCompactionTarget(target)
  for (const half of [left,right]) {
    assert.equal(half.scene,'creative')
    assert.deepEqual(half.previousSummaries,target.previousSummaries)
    assert.equal(half.rounds.length,half.endRoundNumber-half.startRoundNumber+1)
  }
  assert.equal(right.startRoundNumber,left.endRoundNumber+1)
})

test('modern fiction and emotional companionship keep voice and confirmed pronouns without forcing ordinary tasks into fiction',() => {
  const {api}=sandbox()
  for(const [question,answer,scene] of [
    ['续写这段都市短篇，保留她的独白。','晚高峰的地铁里，她轻声说：“等下一站吧。”','creative'],
    ['今天很难过，能陪我聊聊吗？','我在这里，慢慢说。','creative'],
    ['检查缓存过期时间，说明计算步骤。','缓存到期后刷新。','general'],
  ]) {
    const row=conversation(api,1,answer)
    row.messages[0].content=question
    assert.equal(api.detectNativeConversationScene(api.extractNativeContextRounds(row)),scene)
  }
  assert.match(api.systemPromptForCompactionScene('creative'),/性别|代词/)
})

test('small compressed documents and unknown lengths keep 1M safe, while known small text can release',() => {
  const {api}=sandbox()
  for (const [file,expected] of [[doc('rules.docx',4096),false],[doc('draft.txt',0),false],[doc('draft.txt',3072),true]]) {
    assert.equal(api.shouldReleaseNative1MMode(1000,600,[{kind:'compaction',carriedFiles:[file]}]),expected)
    assert.equal(api.shouldReleaseNative1MMode(1000,600,[{kind:'round',round:{question:{files:[file]}}}]),expected)
    assert.equal(api.shouldReleaseNative1MMode(1000,600,[],[file]),expected)
  }
  assert.equal(api.shouldReleaseNative1MMode(26990,100,[]),false)
})

test('large rules, earliest rule images, excluded metadata, and honest transcript descriptions',async () => {
  const {api} = sandbox()
  const row=conversation(api,12)
  const excluded=doc('private.txt',42,{excludeFromMemory:true})
  const rule=doc('format-rules.txt',88*1024)
  const first=doc('rules.png',2048,{isImage:true})
  row.messages[0].files=[excluded,rule,first]
  for(let i=1;i<9;i++) row.messages[i*2].files=[doc('guideline-'+i+'.png',2048,{isImage:true})]
  row.compactions=[memory(row,9)]
  const carried=api.projectNativeContextItems(row)[0].carriedFiles
  assert.ok(carried.includes(rule))
  assert.ok(carried.includes(first))
  assert.equal(carried.filter(f=>f.isImage).length,6)
  assert.equal(carried.includes(excluded),false)
  row.compactions=[]
  const target=api.selectBatchNativeCompactionTargets(row)[0]
  const transcript=api.formatTranscriptForNativeCompaction(target,new Map([[excluded.id,'NEVER_EXPORT']]))
  assert.doesNotMatch(transcript,/private\.txt|NEVER_EXPORT|原图已随记忆保留|原文件已随记忆保留/)
})

test('only a verified local original fills an unknown size during a full or lazy restart', async () => {
  const { api, fileIo } = sandbox()
  const ctx = context()
  const row = conversation(api, 2)
  const small = doc('old.txt', 0)
  const missing = doc('lost.docx', 0)
  const metadataOnly = doc('offline.txt', 0, { local: false })
  row.messages[0].files = [small, missing, metadataOnly]
  const path = new api.NativeChatAttachments().originalPath(ctx, small)
  fileIo.data.set(path, Buffer.from('original'))
  const store = new api.NativeChatStorage()
  await store.saveConversations(ctx, { sessions:[row], activeId:row.id })
  const full = (await store.loadConversations(ctx)).sessions[0]
  const lazy = await store.loadSelectedConversation(ctx, row.id)
  for (const active of [full,lazy]) {
    assert.deepEqual(active.messages[0].files.map(f => f.size), [8,0,0])
    active.compactions=[memory(active,1)]
    const carried = api.projectNativeContextItems(active)[0].carriedFiles
    assert.deepEqual(carried.map(f => f.id),[small.id])
  }
  assert.equal(small.size, 0)
})

test('a DOCX spanning both byte windows keeps the tail after a clipped multibyte sequence', async () => {
  const { load } = sandbox()
  const zip = load('./NativeBackupZip')
  const body = '<w:p><w:t>FIRST' + '🌿风'.repeat(84000) + 'LAST</w:t></w:p>'
  const bytes = zip.writeBackupZip([{ name:'word/document.xml', data:Buffer.from(body) }])
  const text = await zip.extractDocxPlainTextFromZipBytes(bytes, 2100)
  assert.ok(text.startsWith('FIRST'))
  assert.ok(text.endsWith('LAST'))
  assert.ok(text.length <= 2100)
  assert.equal(text.isWellFormed(),true)
  assert.doesNotMatch(text, /�/)
})
