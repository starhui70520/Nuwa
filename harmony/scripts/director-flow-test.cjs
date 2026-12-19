'use strict'

/**
 * 模块职责：多角色创作工作室三阶段导演回合（导演规划 -> 隔离演员调用 -> 叙事合成）端到端协议与容错回归测试套件。
 * 调用链与依赖：基于 `node:test` 运行，依赖 `./native-test-runtime.cjs`、`./native-test-turn.cjs` 与 `./native-test-stream.cjs` 驱动 `NativeDirectorTurn` 与 `NativeChat.runCreationDirectorTurn`。
 * 核心约束：
 * 1. 在发起第一次计费演员子请求前必须校验全部 `<call_character>` 标签完整性与目标角色存在性，单回合自动演员调用上限为 3 次。
 * 2. 演员子请求必须与主会话当前问题文本及附件隔离，仅携带同角色在当前活跃未压缩分支上最近 2 次已完成调用记录；任何阶段已流出部分正文后严禁自动重放。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { sandbox, conversation } = require('./native-test-runtime.cjs')
const { config, invoke, turn, fixtureAttachment } = require('./native-test-turn.cjs')
const { fakeResponses, event, fragment, finished } = require('./native-test-stream.cjs')

const official = { ...config, baseUrl: 'https://api.deepseek.com', model: 'deepseek-reasoner', thinking: true, search: true }
const rejection = message => ({ status: 400, body: JSON.stringify({ error: { message } }) })

test('all well-formed calls are parsed, names keep apostrophes, at most three automatic actor calls run', async () => {
  const env = sandbox()
  const name = "O'Connor"
  const single = invoke.replace('旅者', name)
  const calls = single.repeat(4)
  assert.equal(env.api.extractCharacterCalls(calls).calls.length, 4)
  assert.equal(env.api.extractCharacterCalls(single).calls[0].characterName, name)
  const state = turn(env, [])
  state.page.studioSnapshot.characters[0].name = name
  const sent = fakeResponses(env.http, [finished(calls), finished('A'), finished('B'), finished('C'), finished('合成完成')])
  await state.director()
  assert.equal(sent.length, 5)
  assert.equal(state.calls.length, 3)
  assert.ok(state.notices.some(text => /3/.test(text)))
  assert.equal(state.reply.message.content, '合成完成')
  assert.doesNotMatch(JSON.stringify(state.reply.message), /call_character/)
})

test('all targets are validated before the first paid actor call', async () => {
  for (const damaged of [invoke + invoke.replace('旅者', '不在名单'), invoke.repeat(3) + '<call_character>']) {
    const env = sandbox()
    const state = turn(env, [])
    const sent = fakeResponses(env.http, [finished(damaged), finished('would be paid')])
    await assert.rejects(state.director())
    assert.equal(sent.length, 1)
  }
})

test('both director stages use the regular fallback and keep isolated actor requests', async () => {
  const env = sandbox()
  const state = turn(env, [fixtureAttachment('outline')])
  const sent = fakeResponses(env.http, [
    rejection('unknown parameter thinking'), finished(invoke), finished('门开了'),
    rejection('unsupported tool deepseek_web_search'), finished('完成')
  ])
  await state.director(official)
  assert.equal(sent.length, 5)
  assert.equal(sent[0].body.thinking.type, 'enabled')
  assert.equal(sent[1].body.thinking, undefined)
  assert.ok(sent[1].body.tools.length)
  assert.equal(sent[1].body.model, 'deepseek-reasoner')
  assert.doesNotMatch(JSON.stringify(sent[2].body), /本轮问题|remote-outline/)
  assert.equal(sent[3].body.model, 'deepseek-chat')
  assert.equal(sent[3].body.thinking?.type ?? 'disabled', 'disabled')
  assert.equal(sent[4].body.tools, undefined)
  assert.equal(JSON.stringify(sent[4].body).split('remote-outline').length, 2)
  assert.equal(state.reply.message.content, '完成')
})

test('custom aliases keep the selected model and partial director or synthesis output is never replayed', async () => {
  for (const pass of [1, 2]) {
    const env = sandbox()
    const state = turn(env, [])
    const partial = [fragment('先说'), event({ error: { message: 'unknown parameter thinking' } })]
    const sent = fakeResponses(env.http, pass === 1 ? [partial] : [finished(invoke), finished('门开了'), partial])
    await assert.rejects(state.director({ ...official, baseUrl: config.baseUrl }))
    assert.equal(sent.length, pass === 1 ? 1 : 3)
    assert.equal(sent.at(-1).body.model, official.model)
    assert.equal(state.reply.message.content, '先说')
  }
})

test('director search and synthesis references remain visible in the final answer', async () => {
  const env = sandbox({ './NativeChatSources': undefined, './NativeToolTimeline': undefined, './NativeReadLinks': undefined })
  const state = turn(env, [])
  const answer = (text, label) => event({
    choices: [{ delta: { content: text }, finish_reason: 'stop' }],
    search_results: [{ title: label, url: 'https://example.com/' + label }]
  }) + event('[DONE]')
  const sent = fakeResponses(env.http, [answer(invoke, 'first'), finished('打开门'), answer('完成', 'second')])
  await state.director({ ...config, search: true, thinking: true })
  assert.equal(sent[0].body.tools.length, 2)
  assert.equal(sent[2].body.tools.length, 2)
  assert.equal(sent[2].body.thinking.type, 'disabled')
  assert.match(JSON.stringify(state.reply.message.sources), /example\.com\/first/)
  assert.match(JSON.stringify(state.reply.message.sources), /example\.com\/second/)
})

test('only two prior completed calls by the same actor on the active, uncompacted branch enter actor context', () => {
  const { api } = sandbox()
  const row = conversation(api, 6)
  function record(round, name, extra) {
    return { sessionId: row.id, characterId: 'A', assistantMessageId: row.messages[round*2+1].id,
      status: 'done', promptToCharacter: 'prompt-' + name, characterReply: 'reply-' + name, seqOrder: 0, ...extra }
  }
  const records = [
    record(0, 'zero'), record(1, 'one'), record(2, 'two'), record(3, 'three'), record(4, 'failure', {status:'error'}),
    record(4, 'other', {characterId:'B'}), record(4, 'external', {sessionId:'other'}),
    record(4, 'sibling', {assistantMessageId:'hidden'}), record(5, 'current'),
  ]
  const history = row.messages.slice(0,-2)
  const messages = () => api.nativeDirectorActorMessages(row, history, records, 'A', 'current')
  assert.deepEqual(messages().map(m => m.content), ['prompt-two', 'reply-two', 'prompt-three', 'reply-three', 'current'])
  row.compactions = [{ id:'span', startMessageId:row.messages[0].id, endMessageId:row.messages[5].id,
    coveredRounds:3, createdAt:row.createdAt, updatedAt:row.createdAt, title:'summary', summary:'short', keywords:[],
    source:'auto', summaryTokensEstimate:1, originalTokensEstimate:90 }]
  assert.deepEqual(messages().map(m => m.content), ['prompt-three', 'reply-three', 'current'])
  row.messages[7].status = 'stopped'
  assert.deepEqual(messages().map(m => m.content), ['current'])
})

test('director upload recovery, synthesis revalidation and inline fallback never replay an actor', async () => {
  for (const phase of [0, 1]) {
    const env = sandbox()
    const state = turn(env, [fixtureAttachment('scene')])
    let uploads = 0
    state.page.attachments.upload = async () => { uploads++; return 'replacement' }
    const failure = rejection('invalid file_id')
    const fixtures = [finished(invoke), finished('回答'), finished('成功')]
    fixtures.splice(phase * 2, 0, failure)
    const sent = fakeResponses(env.http, fixtures)
    await state.director()
    assert.equal(uploads, 1)
    assert.equal(sent.length, 4)
    assert.equal(state.calls.length, 1)
    assert.equal(state.reply.message.content, '成功')
    assert.match(JSON.stringify(sent.at(-1).body), /replacement/)
  }
  const env = sandbox()
  const state = turn(env, [fixtureAttachment('notes')])
  state.page.attachments.readInlineText = async () => 'inline fallback'
  const unsupported = rejection('unsupported content type file')
  const sent = fakeResponses(env.http, [unsupported, unsupported, finished(invoke), finished('回答'), finished('成功')])
  await state.director()
  for (const index of [2,4]) assert.match(JSON.stringify(sent[index].body), /inline fallback/)
  assert.doesNotMatch(JSON.stringify(sent[3].body), /inline fallback/)
})

test('32K rejection switches director to long context only before any streamed output', async () => {
  const env = sandbox()
  const state = turn(env, [])
  const success = [
    { type:'message_start',message:{} }, { type:'content_block_start', index:0,content_block:{type:'text',text:''} },
    { type:'content_block_delta',index:0,delta:{type:'text_delta',text:'完成'} }, {type:'content_block_stop',index:0},
    { type:'message_delta',delta:{stop_reason:'end_turn'} },{ type:'message_stop' },
  ].map(event).join('')
  const sent = fakeResponses(env.http, [rejection('user input too long, exceeds max 32768 tokens'), success])
  await state.director({ ...official, protocol: 'anthropic', model: 'deepseek-flash' })
  assert.equal(sent.length, 2)
  assert.equal(sent[0].body.tools.length, 2)
  assert.equal(sent[1].body.tools, undefined)
  assert.equal(state.reply.message.content, '完成')
  assert.ok(state.page.sessionsRequiring1M.has(state.session.id))
})
