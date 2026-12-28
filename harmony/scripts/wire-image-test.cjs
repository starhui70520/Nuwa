'use strict'

/**
 * 模块职责：线级请求体图片坐标追踪（`NativeWireImages`）与参数兼容性重试边界（HMY-03）全面回归测试套件，覆盖 OpenAI / Gemini / Anthropic / DeepSeek 四种发包布局下的损坏历史图片精准剔除与零误重试不变量。
 * 调用链与依赖：基于 `node:test` 运行，依赖 `./native-test-runtime.cjs`、`./native-test-stream.cjs` 与 `./native-test-turn.cjs` 联合驱动 `NativeWireImages`、`NativeChatClient`、`NativeRequestCompatibility` 与 `NativeChat`。
 * 核心约束：
 * 1. 线级图片来源追踪必须在系统提示注入、`latest_reminder` 过滤、Gemini 相邻同角色合并及内联文本折叠之后的真实发送数组上定位，且 `fileOrigins` / `occurrence` 等内部溯源字段严禁泄露至请求 JSON。
 * 2. 仅被唯一零基路径指认的历史轮次图片可在单次请求内临时略过（不污染会话持久状态或后续请求）；当前轮图片被拒、多错并存、5xx 网关错误、已收到任何流事件或用户中途取消/切渠道/切分支时严禁重放请求。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { sandbox, conversation, gate, pageFile, buffer } = require('./native-test-runtime.cjs')
const { fakeResponses, event, finished, fragment } = require('./native-test-stream.cjs')
const { turn, config, invoke, fixtureAttachment } = require('./native-test-turn.cjs')

const image = (id, extra = {}) => fixtureAttachment(id, {
  isImage: true, name: id + '.png', mimeType: 'image/png', ...extra,
})
const failure = (message, status = 400) => ({ status, body: JSON.stringify({ error: { message } }) })
const at = (m, b) => 'messages.' + m + '.content.' + b + ': invalid image'
const part = (m, b) => 'contents[' + m + '].parts[' + b + ']: unsupported image'
const anthropic = { ...config, protocol: 'anthropic', baseUrl: 'https://api.deepseek.com' }
const claude = { ...anthropic, baseUrl: 'https://api.anthropic.com' }
const gemini = { ...config, protocol: 'gemini', baseUrl: 'https://gemini.invalid' }
const complete = [
  { type: 'message_start', message: {} }, { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } },
  { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'done' } }, { type: 'content_block_stop', index: 0 },
  { type: 'message_delta', delta: { stop_reason: 'end_turn' } }, { type: 'message_stop' },
].map(event).join('')
const geminiComplete = event({ candidates: [{ content: { parts: [{ text: 'done' }] }, finishReason: 'STOP' }] })
const idOf = entry => entry.file_id ?? entry.file?.file_id ?? entry.source?.file_id
const ids = message => Array.isArray(message.content) ? message.content.map(idOf).filter(Boolean) : []
const dataUrl = id => 'data:image/png;base64,' + Buffer.from(id).toString('base64')

/** 构造携带指定多轮历史附件矩阵、当前轮待发附件及预设端点文件能力（`deepseek-flat`/`openai-nested`/`unsupported`）的会话回合夹具。 */
function scenario(history, current = [], capability = 'deepseek-flat') {
  const env = sandbox()
  const state = turn(env, current)
  if (history.length) {
    const older = conversation(env.api, history.length, 'old answer')
    history.forEach((files, i) => { older.messages[2*i].files = files })
    older.messages.at(-1).selectedChildId = state.question.id
    state.question.parentId = older.messages.at(-1).id
    state.session.messages.unshift(...older.messages)
    state.session.rootMessageId = older.rootMessageId
  }
  env.api.setNativeOpenAIFileCapability(config.baseUrl, capability)
  state.page.attachments.encodeImageDataUrl = async (_ctx, file) => dataUrl(file.id)
  state.page.attachments.readInlineText = async (_ctx, file) => 'inline-' + file.id
  return { env, ...state }
}

test('HMY-03 final coordinates locate exactly one mixed-media image after an OpenAI system row', async () => {
  for (const style of ['deepseek-flat', 'openai-nested']) {
    const { env, session, ordinary } = scenario([[image('left'), fixtureAttachment('doc'), image('right')]], [image('now')], style)
    const originals = structuredClone(session.messages.map(message => message.files))
    const sent = fakeResponses(env.http, [failure(at(1, 2), 422), finished('ok')])
    await ordinary()
    assert.equal(sent.length, 2)
    assert.equal(sent[0].body.messages[0].role, 'system')
    assert.deepEqual(ids(sent[0].body.messages[1]), ['remote-left', 'remote-doc', 'remote-right'])
    assert.deepEqual(ids(sent[1].body.messages[1]), ['remote-left', 'remote-doc'])
    assert.deepEqual(sent[1].body.messages.at(-1), sent[0].body.messages.at(-1))
    assert.deepEqual(session.messages.map(message => message.files), originals)
    assert.doesNotMatch(JSON.stringify(sent.map(r => r.body)), /fileOrigins|occurrence|compaction|serverBinding/)
  }
})

test('HMY-03 documents, text, unknown paths, ambiguous responses and current images never discard an attachment', async () => {
  const reasons = [at(1, 1), at(1, 3), at(1, 100), at(0, 0), at(2, 0), at(3, 0), at(99, 0),
    at(1, 0) + ' and ' + at(1, 2), 'invalid image', part(1, 0), 'messages.1.content: invalid image',
    'messages.1.content.2.1: invalid image', 'messages.1.content.-1: invalid image',
    at(3, 0) + ', unsupported stream_options', at(1, 1) + ', invalid file_id']
  for (const reason of reasons) {
    const { env, ordinary, reply, session } = scenario([[image('left'), fixtureAttachment('doc'), image('right')]],
      [image('current')])
    const originals = structuredClone(session.messages.map(message => message.files))
    const sent = fakeResponses(env.http, [failure(reason), finished('unexpected')])
    await assert.rejects(ordinary())
    assert.equal(sent.length, 1, reason)
    assert.equal(reply.message.failure.kind, 'unsupported-image')
    assert.deepEqual(session.messages.map(message => message.files), originals)
  }
})

test('HMY-03 repeated history uses its newest occurrence, refusal never resurrects an older copy or persists', async () => {
  const repeated = image('shared')
  const { env, ordinary, reply } = scenario([[repeated], [repeated]], [image('current')])
  const sent = fakeResponses(env.http, [failure(at(3, 0)), finished('first'), finished('again')])
  await ordinary()
  reply.message.content = ''
  await ordinary()
  assert.equal(sent.length, 3)
  const appearances = sent.map(request => request.body.messages.flatMap(ids).length)
  assert.deepEqual(appearances, [2, 1, 2])
  for (const request of sent) {
    assert.deepEqual(ids(request.body.messages[1]), [])
    assert.deepEqual(ids(request.body.messages.at(-1)), ['remote-current'])
  }
  assert.deepEqual(ids(sent[0].body.messages[3]), [repeated.serverId])
  assert.deepEqual(ids(sent[2].body.messages[3]), [repeated.serverId])
  const current = scenario([[repeated], [repeated]], [repeated])
  const rejected = fakeResponses(current.env.http, [failure(at(5, 0)), finished('unexpected')])
  await assert.rejects(current.ordinary())
  assert.equal(rejected.length, 1)
  assert.deepEqual(rejected[0].body.messages.flatMap(ids), [repeated.serverId])
  assert.deepEqual(ids(rejected[0].body.messages.at(-1)), [repeated.serverId])
  assert.doesNotMatch(readFileSync(pageFile, 'utf8'), /nuwa_rejected_history_images|loadRejectedHistoryImages|markRejectedHistoryImage/)
})

test('HMY-03 image-only history keeps its turn and the summary footer is recomputed from surviving references', async () => {
  const simple = scenario([[image('one')]])
  simple.session.messages[0].content = ''
  const simpleSent = fakeResponses(simple.env.http, [failure(at(1, 0)), finished('ok')])
  await simple.ordinary()
  assert.equal(simpleSent[1].body.messages[1].content, '[图片]')
  const { env, session, ordinary } = scenario([[image('ruleA')], [fixtureAttachment('rules'), image('ruleB')], []])
  session.compactions = [{ id: 'fixture-span', startMessageId: session.messages[0].id,
    endMessageId: session.messages[3].id, coveredRounds: 2, createdAt: session.createdAt, updatedAt: session.createdAt,
    title: 'summary', summary: 'summary body', keywords: [], source: 'auto', summaryTokensEstimate: 3, originalTokensEstimate: 100 }]
  const sent = fakeResponses(env.http, [failure(at(1, 2)), finished('ok')])
  await ordinary()
  assert.equal(sent.length, 2)
  assert.deepEqual(ids(sent[0].body.messages[1]), ['remote-ruleA', 'remote-rules', 'remote-ruleB'])
  assert.deepEqual(ids(sent[1].body.messages[1]), ['remote-ruleA', 'remote-rules'])
  assert.match(JSON.stringify(sent[0].body), /ruleB\.png/)
  assert.doesNotMatch(JSON.stringify(sent[1].body), /ruleB|fixture-span/)
  assert.match(JSON.stringify(sent[1].body), /ruleA\.png/)
  assert.equal(session.compactions[0].summary, 'summary body')
})

test('HMY-03 base64 and folded inline text are located by sent media blocks, never the attachment index', async () => {
  for (const route of [config, gemini]) {
    const { env, ordinary } = scenario([[fixtureAttachment('folded'), image('first'), image('second')]], [], 'unsupported')
    const message = route === config ? at(1, 0) : part(0, 0)
    const sent = fakeResponses(env.http, [failure(message), route === config ? finished('ok') : geminiComplete])
    await ordinary(route)
    assert.equal(sent.length, 2)
    const contents = body => route === config ? body.messages[1].content : body.contents[0].parts
    const getImage = block => route === config ? block.image_url.url : 'data:image/png;base64,' + block.inlineData.data
    assert.equal(getImage(contents(sent[0].body)[0]), dataUrl('first'))
    assert.equal(getImage(contents(sent[0].body)[1]), dataUrl('second'))
    assert.equal(getImage(contents(sent[1].body)[0]), dataUrl('second'))
    assert.match(contents(sent[1].body)[1].text, /inline-folded/)
  }
})

test('HMY-03 high-level image limits retain source positions and never trim a current attachment to make retry succeed', async () => {
  const { env, ordinary } = scenario([[image('oldest'), fixtureAttachment('doc'), image('middle'), image('recent')]],
    [image('now')])
  const sent = fakeResponses(env.http, [failure('Too many images: max 3 images'), failure(at(1, 1)), finished('ok')])
  await ordinary()
  assert.equal(sent.length, 3)
  assert.deepEqual(ids(sent[1].body.messages[1]), ['remote-doc', 'remote-middle', 'remote-recent'])
  assert.deepEqual(ids(sent[2].body.messages[1]), ['remote-doc', 'remote-recent'])
  assert.deepEqual(ids(sent[2].body.messages.at(-1)), ['remote-now'])
  const limited = scenario([], [image('one'), image('two')])
  const attempts = fakeResponses(limited.env.http, [failure('Too many images: max 1 images'), finished('unexpected')])
  await assert.rejects(limited.ordinary())
  assert.equal(attempts.length, 1)
  assert.equal(limited.reply.message.failure.kind, 'upload')
})

test('HMY-03 DeepSeek preserves the reminder row while official Claude drops it and never shifts a file block', async () => {
  for (const route of [anthropic, claude, { ...anthropic, accountToken: 'synthetic', apiKey: '', baseUrl: '' }]) {
    const { env, ordinary, page } = scenario([[image('first'), fixtureAttachment('doc'), image('last')]], [image('now')])
    page.settings.locationReminderBinding = 'binding'
    const sent = fakeResponses(env.http, [failure(at(0, 2)), complete])
    await ordinary({ ...route, system: 'separate system' })
    assert.equal(sent.length, 2)
    assert.equal(sent[0].body.system, 'separate system')
    assert.deepEqual(ids(sent[1].body.messages[0]), ['remote-first', 'remote-doc'])
    assert.deepEqual(ids(sent[1].body.messages.at(-1)), ['remote-now'])
    assert.equal(sent[1].body.messages.some(m => m.role === 'latest_reminder'), route !== claude)
    const currentIndex = route === claude ? 2 : 3
    const current = fakeResponses(env.http, [failure(at(currentIndex, 0)), complete])
    await assert.rejects(ordinary(route))
    assert.equal(current.length, 1)
  }
})

test('HMY-03 Gemini merged adjacent roles, Claude filtering and OpenAI system choices use actual serialized rows', async () => {
  for (const route of [gemini, claude, anthropic, config, { ...config, system: '' }]) {
    const { api, http } = sandbox()
    const source = api.nativeFileOrigin('history', 'original', 1, 'image')
    const other = api.nativeFileOrigin('current', 'current', 0, 'photo')
    const file = { dataUrl: dataUrl('shared'), isImage: true, serverId: '' }
    const prompt = [
      { role: 'latest_reminder', content: 'fixture-reminder' },
      { role: 'user', content: 'prior text' },
      { role: 'assistant', content: '' },
      { role: 'user', content: 'mixed', files: [{ isImage: false, serverId: '', inlineText: 'folded' }, file],
        fileOrigins: [api.nativeFileOrigin('history', 'original', 0, 'doc'), source] },
      { role: 'user', content: 'now', files: [file], fileOrigins: [other] },
    ]
    const index = route === anthropic ? 3 : (route === config ? 2 : 1)
    const target = route === gemini ? part(0, 1) : at(index, 0)
    const present = route === gemini ? part(0, 3) : at(index + 1, 0)
    const sent = fakeResponses(http, [failure(target), failure(present)])
    for (const [kind, wanted] of [['history', source], ['current', other]]) {
      await assert.rejects(new api.NativeChatClient().send(route, prompt, () => {}), error => {
        assert.deepEqual(error.rejectedImage, { kind, occurrence: wanted.occurrence })
        return true
      })
    }
    if (route === gemini) {
      assert.equal(sent[0].body.contents.length, 1)
      assert.equal(sent[0].body.contents[0].parts.length, 5)
    } else {
      assert.equal(sent[0].body.messages[index].content[0].type, route.protocol === 'anthropic' ? 'image' : 'image_url')
    }
    assert.doesNotMatch(JSON.stringify(sent[0].body), /fileOrigins|occurrence|original/)
  }
})

test('HMY-03 unknown or duplicated provenance remains unresolved even with a syntactically exact path', () => {
  const { api } = sandbox()
  const body = [{}, {}, {}]
  const wire = new api.NativeWireImages(false)
  const repeated = api.nativeFileOrigin('history', 'same', 0, 'id')
  wire.register(body[0], repeated)
  wire.register(body[1], repeated)
  wire.register(body[2], api.nativeFileOrigin('history', '', 0, 'id'))
  wire.capture(2, body)
  wire.releaseParts()
  for (const index of [0, 1, 2, 3]) assert.equal(wire.rejection(at(2, index), 400).kind, 'unresolved')
  assert.equal(wire.rejection(at(2, 0), 504), undefined)
  assert.equal(wire.rejection('invalid file_id', 400), undefined)
})

test('HMY-03 director synthesis never treats the original prompt as history after the synthetic user followup', async () => {
  const { env, director, calls, reply } = scenario([[image('history')]], [image('now')])
  const sent = fakeResponses(env.http, [finished(invoke), finished('actor answer'), failure(at(3, 0)), finished('unexpected')])
  await assert.rejects(director())
  assert.equal(sent.length, 3)
  assert.equal(calls.length, 1)
  assert.equal(reply.message.failure.kind, 'unsupported-image')
  assert.deepEqual(ids(sent[2].body.messages[3]), ['remote-now'])
  assert.equal(sent[2].body.messages.at(-1).role, 'user')
})

test('HMY-03 a cancellation, account switch or branch change before rejection never starts the next attempt', async () => {
  for (const action of ['cancel', 'channel', 'branch']) {
    const { env, ordinary, page, session, question } = scenario([[image('before')]], [image('now')])
    const started = gate(), held = gate()
    const late = async () => { started.resolve(); await held.promise; return failure(at(1, 0)) }
    late.status = 400
    const sent = fakeResponses(env.http, [late, finished('unexpected')])
    const pending = ordinary()
    await started.promise
    if (action === 'cancel') page.stopReply()
    if (action === 'channel') page.settings.attachmentBinding = 'other'
    if (action === 'branch') {
      const alternate = { ...session.messages.at(-1), id: 'different', parentId: question.id }
      session.messages.push(alternate)
      question.selectedChildId = alternate.id
    }
    held.resolve()
    if (action === 'cancel') await pending
    else await assert.rejects(pending)
    assert.equal(sent.length, 1, action)
    assert.equal(session.messages[0].files[0].serverId, 'remote-before')
  }
})

test('HMY-03 a gateway error containing validation keywords cannot trigger compatibility or image replays', async () => {
  for (const message of [at(0, 0), 'Too many images: max 1 images', 'user input too long exceeds max 32768 tokens',
    'invalid file_id', 'unsupported stream_options', 'invalid field thinking']) {
    const { env, ordinary } = scenario([[image('one'), image('two')]])
    const sent = fakeResponses(env.http, [failure(message, 504), complete])
    await assert.rejects(ordinary(anthropic), error => error.status === 504)
    assert.equal(sent.length, 1, message)
  }
})

test('HMY-03 any earlier metadata, title, usage, tool or content frame forbids replay on a delayed HTTP failure', async () => {
  for (const [route, frame] of [
    [config, event({ choices: [], usage: { prompt_tokens: 5 } })],
    [config, event({ choices: [{ delta: { role: 'assistant' } }] })],
    [config, fragment('visible')],
    [anthropic, event({ type: 'message_start', message: { usage: { input_tokens: 12 } } })],
    [anthropic, event({ type: 'message_delta', delta: { stop_reason: 'end_turn', title: 'fixture' } })],
    [anthropic, event({ type: 'content_block_start', index: 0, content_block: { type: 'server_tool_use' } })],
    [gemini, event({ usageMetadata: { promptTokenCount: 10 } })],
  ]) {
    const { env, ordinary } = scenario([[image('one')]])
    let count = 0
    env.http.createHttp = () => {
      const listeners = {}
      return {
        on(name, callback) { listeners[name] = callback }, destroy() {},
        async requestInStream() {
          count++
          listeners.headersReceive({ 'Content-Type': 'text/event-stream' })
          listeners.dataReceive(buffer(frame))
          listeners.dataReceive(buffer('unsupported stream_options ' + at(1, 0)))
          return 400
        },
      }
    }
    await assert.rejects(ordinary(route), error => error.receivedEvent === true)
    assert.equal(count, 1)
  }
})

test('HMY-03 multiple reported failures and missing provenance cannot authorize a partial resend', async () => {
  const { env, ordinary } = scenario([[image('first'), image('second')]])
  const body = JSON.stringify([0, 1].map(i => ({ error: { message: at(1, i) } })))
  const sent = fakeResponses(env.http, [{ status: 400, body }, finished('unexpected')])
  await assert.rejects(ordinary())
  assert.equal(sent.length, 1)
  const raw = fakeResponses(env.http, [failure(at(1, 0))])
  const rows = [{ role: 'user', content: 'fixture', files: [{ isImage: true, serverId: 'fixture-file' }] }]
  await assert.rejects(new env.api.NativeChatClient().send(config, rows, () => {}), e => e.rejectedImage.kind === 'unresolved')
  assert.equal(raw.length, 1)
})

test('HMY-03 disabled search, absent thinking, files and 32K extensions never replay ordinary 400 or 422 responses', async () => {
  const custom = { ...config, baseUrl: 'https://fixture.invalid/v1' }
  const rejected = ['unsupported tool web_search', 'unknown parameter thinking', 'unsupported content type file',
    'invalid file_id', 'user input too long exceeds max 32768 tokens']
  for (const status of [400, 422]) {
    for (const route of [custom, gemini, claude]) {
      for (const message of rejected) {
        const { env, ordinary } = scenario([])
        const bad = failure(message, status)
        const sent = fakeResponses(env.http, [bad, bad, bad])
        await assert.rejects(ordinary({ ...route, search: false, thinking: false }), error => error.status === status)
        assert.equal(sent.length, 1, route.protocol + ' ' + status + ' ' + message)
        const body = sent[0].body
        for (const field of ['tools', 'web_search_options', 'thinking', 'generationConfig', 'safety_check']) {
          assert.equal(body[field], undefined, field)
        }
        assert.doesNotMatch(JSON.stringify(body), /file_id|inlineData|image_url/)
      }
    }
  }
})

test('HMY-03 ordinary requests never retry an absent file block, disabled DeepSeek tools or inactive 32K mode', async () => {
  const long = 'user input too long exceeds max 32768 tokens'
  for (const status of [400, 422]) {
    const cases = [
      [config, [fixtureAttachment('inline')], 'unsupported', 'unsupported content type file'],
      [{ ...config, search: false }, [], 'deepseek-flat', 'unsupported tool deepseek_web_search'],
      [{ ...anthropic, search: false, omitExtended: true }, [], 'deepseek-flat', long],
      [{ ...anthropic, search: false }, [fixtureAttachment('doc')], 'deepseek-flat', long]
    ]
    for (const [route, files, capability, message] of cases) {
      const { env, ordinary } = scenario([], files, capability)
      const bad = failure(message, status)
      const sent = fakeResponses(env.http, [bad, bad, bad])
      await assert.rejects(ordinary(route), error => error.status === status)
      assert.equal(sent.length, 1, route.protocol + ' ' + message)
      assert.equal(sent[0].body.tools, undefined)
      if (route.protocol === 'anthropic') assert.equal(sent[0].body.safety_check.level, 'low')
      if (capability === 'unsupported') {
        assert.doesNotMatch(JSON.stringify(sent[0].body), /file_id/)
        assert.match(JSON.stringify(sent[0].body), /inline-inline/)
      }
    }
  }
})

test('HMY-03 ordinary compatibility retries remove an actually sent field and stop when the same rejection repeats', async () => {
  const official = { ...config, baseUrl: 'https://api.deepseek.com' }
  for (const [route, message, field] of [
    [{ ...official, search: true }, 'unsupported tool deepseek_web_search', 'tools'],
    [{ ...official, thinking: false }, 'unknown parameter thinking', 'thinking'],
    [{ ...gemini, thinking: true }, 'unknown field thinkingConfig', 'generationConfig'],
    [{ ...gemini, search: true }, 'unsupported tool google_search', 'tools'],
    [anthropic, 'user input too long exceeds max 32768 tokens', 'tools']
  ]) {
    const { env, ordinary } = scenario([])
    const bad = failure(message, 422)
    const sent = fakeResponses(env.http, [bad, bad, bad])
    await assert.rejects(ordinary(route), error => error.status === 422)
    assert.equal(sent.length, 2, route.protocol + ' ' + field)
    assert.ok(sent[0].body[field])
    assert.equal(sent[1].body[field], undefined)
    assert.notDeepEqual(sent[0].body, sent[1].body)
  }
})

test('HMY-03 image count errors cannot replay a no-image or already compliant request', async () => {
  const duplicates = []
  for (const status of [400, 422, 413]) {
    for (const [route, history, current] of [
      [config, [], []], [anthropic, [], [image('now')]], [gemini, [[image('history')]], []],
      [claude, [[fixtureAttachment('document')]], []]
    ]) {
      const { env, ordinary } = scenario(history, current)
      const bad = failure('Too many images: max 1 images', status)
      const sent = fakeResponses(env.http, [bad, bad])
      await assert.rejects(ordinary(route), error => error.status === status)
      if (sent.length > 1) {
        duplicates.push([route.protocol, status, sent.length, JSON.stringify(sent[0].body) === JSON.stringify(sent[1].body)])
      }
    }
  }
  assert.deepEqual(duplicates, [])
})
