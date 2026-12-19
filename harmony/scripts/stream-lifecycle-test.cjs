'use strict'

/**
 * 模块职责：`NativeReplyStream`（OpenAI / Gemini / Anthropic 三协议 SSE 解析器）与 `NativeStreamLifecycle`（NetStack 流式生命周期及 `NativeChatClient` 传输适配层）隔离单元测试套件。
 * 调用链与依赖：通过 `node:test` 运行，借助 `./native-test-runtime.cjs` 与 `./native-test-stream.cjs` 单独加载 `NativeReplyStream`、`NativeStreamLifecycle` 及 `NativeChatClient`。
 * 核心约束：
 * 1. `isolated()` 严格实施白名单依赖注入，确保 `NativeReplyStream` 与 `NativeStreamLifecycle` 不偷偷引入任何 UI、套接字或凭据存储模块。
 * 2. 覆盖逐字节拆分的 UTF-8 多字节字符、BOM、CRLF、首包前 1 MiB 缓冲上限、多事件同帧中途 `cancel()`、5xx 与 4xx 状态冲突保护、8 KiB 错误响应体截断禁重放及替换请求销毁抗重入。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { native, util, transpile, buffer, MiB, sandbox, gate } = require('./native-test-runtime.cjs')
const { event, fragment, finished, prompt, later } = require('./native-test-stream.cjs')

/** 在零多余外部依赖的严格白名单下单独编译并实例化指定原生模块。 */
function isolated(name, imports) {
  const exports = {}
  const source = readFileSync(join(native, name + '.ets'), 'utf8')
  new Function('exports', 'require', transpile(source, name))(exports, spec => {
    assert.ok(Object.hasOwn(imports, spec), 'Unexpected dependency ' + spec)
    return imports[spec]
  })
  return exports
}

const ark = { '@kit.ArkTS': { util } }
const parser = isolated('NativeReplyStream', ark)
const { NativeStreamLifecycle } = isolated('NativeStreamLifecycle', { ...ark, './NativeReplyStream': parser })
const head = { 'Status-Line': 'HTTP/2 200', 'CONTENT-TYPE': 'Text/Event-Stream; charset=utf-8' }
const unconfirmed = { 'content-type': 'text/event-stream' }
const route = { baseUrl: 'https://fixture.invalid/v1', apiKey: 'simulated', model: 'fixture' }

function observer() {
  const deltas = [], events = [], titles = [], closed = []
  return {
    deltas, events, titles, closed,
    onDelta(text, thought, outcome) { deltas.push({ text, thought, outcome }) },
    onEvent(data) { events.push(JSON.parse(data)) },
    onTitle(title) { titles.push(title) },
    onClose(outcome, failure) { closed.push({ outcome, failure }) }
  }
}

function read(protocol) {
  const sink = observer()
  const stream = new parser.NativeReplyStream(sink.onDelta, protocol, sink.onEvent, sink.onTitle)
  return { stream, ...sink }
}

function receive(protocol = 'openai', overrides = {}) {
  const sink = { ...observer(), ...overrides }
  const stream = new NativeStreamLifecycle(protocol, sink)
  return { stream, ...sink }
}

test('reply parser accepts split UTF-8, BOM, CRLF, multiline data, comments and a separate usage frame', () => {
  const { stream, deltas } = read('openai')
  const text = '\uFEFF: comment\r\nevent: ping\r\ndata: ping\r\n\r\n' +
    'data: {"choices": [\r\ndata: {"delta": {"content":"星河✨"},"finish_reason":"stop"}]}\r\n\r\n' +
    event({ choices: [], usage: { prompt_tokens: 42, completion_tokens: 3, prompt_cache_hit_tokens: 11 } }) +
    event('[DONE]')
  for (const byte of new Uint8Array(buffer(text))) stream.push(Uint8Array.of(byte).buffer)
  assert.equal(stream.completed(), true)
  assert.deepEqual(deltas.map(d => d.text), ['星河✨'])
  assert.deepEqual(stream.end().usage, { inputTokens: 42, outputTokens: 3, cachedInputTokens: 11 })
  assert.equal(stream.receivedEvent && stream.receivedContent, true)
})

test('reply parser finalizes OpenAI source annotations once, with ordered text and stable prefill snapshots', () => {
  const { stream, events, deltas } = read('openai')
  stream.push(buffer(event({ choices: [{ delta: { reasoning_content: '想' } }] }) + fragment('一')))
  const earlier = stream.currentOutcome()
  const cite = { url: 'https://fixture.invalid/source', title: 'fixture' }
  stream.push(buffer(event({ choices: [{ delta: { content: '二', annotations: [cite, cite] }, finish_reason: 'stop' }] }) +
    event('[DONE]') + fragment('ignored')))
  stream.push(buffer(fragment('ignored again')))
  const result = stream.end()
  assert.deepEqual(result, stream.end())
  assert.deepEqual(earlier.prefillBlocks.map(b => b.text), ['想', '一'])
  assert.deepEqual(result.prefillBlocks.map(b => b.text), ['想', '一二'])
  assert.equal(deltas.map(d => d.text).join(''), '一二')
  assert.equal(events.filter(e => e.type === 'message_stop').length, 1)
  assert.deepEqual(events.find(e => e.content_block?.type === 'web_search_tool_result').content_block.content.map(i => i.url),
    [cite.url])
})

test('reply parser preserves Gemini reasoning, deduplicates grounding, counts thought usage and honors blocked content', () => {
  const { stream, events, deltas } = read('gemini')
  const groundingMetadata = { webSearchQueries: ['sample'], groundingChunks: [{ web: { uri: 'https://fixture.invalid' } }] }
  const first = { candidates: [{ content: { parts: [{ text: '推', thought: true }, { text: '答' }] }, groundingMetadata }] }
  const last = { candidates: [{ finishReason: 'MAX_TOKENS', groundingMetadata }],
    usageMetadata: { promptTokenCount: 24, candidatesTokenCount: 4, thoughtsTokenCount: 2, cachedContentTokenCount: 8 } }
  stream.push(buffer(event(first) + event(last).trimEnd()))
  const result = stream.end()
  assert.equal(result.stopReason, 'max_tokens')
  assert.deepEqual(result.usage, { inputTokens: 24, outputTokens: 6, cachedInputTokens: 8 })
  assert.deepEqual(deltas.map(d => [d.text, d.thought]), [['', '推'], ['答', '']])
  assert.equal(events.filter(e => e.content_block?.type === 'web_search_tool_result').length, 1)
  assert.equal(events.filter(e => e.type === 'message_stop').length, 1)
  const denied = read('gemini').stream
  denied.push(buffer(event(first) + event({ promptFeedback: { blockReason: 'SAFETY' } })))
  assert.equal(denied.end().stopReason, 'refusal')
  assert.deepEqual(denied.currentOutcome().prefillBlocks, [])
})

test('reply parser preserves Anthropic signatures, normalized search, title and split usage', () => {
  const { stream, events, titles } = read('anthropic')
  const frames = [
    { type: 'message_start', message: { usage: { input_tokens: 8, cache_read_input_tokens: 3, cache_creation_input_tokens: 5 } } },
    { type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: '想' } },
    { type: 'content_block_delta', index: 0, delta: { type: 'signature_delta', signature: 'fixture' } },
    { type: 'content_block_stop', index: 0 },
    { type: 'content_block_start', index: 1, content_block: { type: 'server_tool_use', name: 'web_search', id: 'item', input: { query: 'sample' } } },
    { type: 'content_block_stop', index: 1 },
    { type: 'content_block_start', index: 2, content_block: { type: 'text', text: '答' } },
    { type: 'content_block_stop', index: 2 },
    { type: 'message_delta', delta: { title: ' 标题 ', stop_reason: 'end_turn' }, usage: { output_tokens: 3 } },
    { type: 'message_stop' }
  ]
  stream.push(buffer(frames.map(event).join('')))
  const result = stream.end()
  assert.deepEqual(titles, ['标题'])
  assert.equal(result.thinkingSignature, 'fixture')
  assert.equal(result.canPrefill, false)
  assert.deepEqual(result.prefillBlocks.map(b => b.type), ['thinking', 'separator', 'text'])
  assert.deepEqual(result.usage, { inputTokens: 16, outputTokens: 3, cachedInputTokens: 3 })
  assert.deepEqual(events.find(e => e.content_block?.type === 'server_tool_use').content_block.input.queries, ['sample'])
})

test('reply parser distinguishes transport EOF, malformed data and explicit errors for each protocol', () => {
  for (const protocol of ['openai', 'gemini', 'anthropic']) {
    const early = read(protocol).stream
    early.push(buffer(event({})))
    assert.throws(() => early.end(), e => e instanceof parser.NativeReplyStreamError && e.kind === 'interrupted')
    const malformed = read(protocol).stream
    assert.throws(() => malformed.push(buffer('data: {\n\n')), e => e.kind === 'protocol')
    const explicit = read(protocol).stream
    assert.throws(() => explicit.push(buffer('event: error\ndata: offline\n\n')), e => e.kind === 'stream')
    assert.equal(explicit.receivedEvent, true)
  }
})

test('stream lifecycle replays early bytes only after final SSE headers and closes once before callbacks reenter', () => {
  const closed = []
  const { stream, deltas } = receive('openai', {
    onClose(outcome, failure) {
      closed.push({ outcome, failure })
      stream.cancel()
      stream.disconnect(1, 'late socket error')
      stream.headers(head)
      stream.data(buffer(finished('late')))
    }
  })
  stream.data(buffer(fragment('前')))
  stream.headers({ 'HTTP/1.1 100 Continue': '' })
  stream.headers({ 'HTTP/1.1 200 Connection established': '' })
  stream.data(buffer(finished('后')))
  assert.deepEqual(deltas, [])
  stream.headers({ 'HTTP/2 200 OK': '', 'CoNTent-TYPe': 'TEXT/EVENT-STREAM; charset=utf-8' })
  stream.finish(504)
  assert.deepEqual(deltas.map(d => d.text), ['前', '后'])
  assert.equal(closed.length, 1)
  assert.equal(closed[0].outcome.stopReason, 'end_turn')
  assert.equal(closed[0].failure, undefined)
})

test('stream lifecycle bounds the queue before headers and rejects non-stream or missing response metadata', () => {
  for (const reason of ['overflow', 'not SSE', 'missing']) {
    const { stream, closed, deltas } = receive()
    stream.data(buffer(finished('not accepted')))
    if (reason === 'overflow') {
      stream.data(new ArrayBuffer(MiB))
      stream.headers(head)
    } else if (reason === 'not SSE') {
      stream.headers({ 'content-type': 'application/json' })
    }
    stream.finish(200)
    assert.equal(closed[0].failure.kind, 'protocol', reason)
    assert.deepEqual(deltas, [], reason)
  }
})

test('stream lifecycle cancels inside a multi-event buffer without publishing later text, title or usage', () => {
  const seen = []
  const { stream, closed, titles, events } = receive('anthropic', {
    onDelta(text) {
      seen.push(text)
      stream.cancel()
    }
  })
  stream.headers(head)
  stream.data(buffer([
    { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '保留' } },
    { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '忽略' } },
    { type: 'message_delta', delta: { stop_reason: 'end_turn', title: '忽略' }, usage: { output_tokens: 8 } },
    { type: 'message_stop' }
  ].map(event).join('')))
  stream.finish(200)
  stream.data(buffer(event({ type: 'message_stop' })))
  assert.deepEqual(seen, ['保留'])
  assert.deepEqual(titles, [])
  assert.equal(events.length, 1)
  assert.equal(closed.length, 1)
  assert.equal(closed[0].failure, undefined)
  assert.deepEqual(closed[0].outcome.prefillBlocks.map(b => b.text), ['保留'])
  assert.equal(closed[0].outcome.stopReason, '')
  assert.equal(closed[0].outcome.usage, undefined)
})

test('stream lifecycle distinguishes a valid terminal event from interrupted data on a socket reset', () => {
  for (const [payload, expected] of [
    [finished('ok'), undefined], [fragment('partial'), 'protocol'], [event({ error: { message: 'failed' } }), 'stream']
  ]) {
    const { stream, closed } = receive()
    stream.headers(unconfirmed)
    stream.data(buffer(payload))
    assert.equal(closed.length, 0)
    stream.disconnect(1, 'reset')
    stream.finish(200)
    assert.equal(closed.length, 1)
    assert.equal(closed[0].failure?.kind, expected)
    if (expected) assert.equal(closed[0].failure.receivedEvent, true)
    else assert.equal(closed[0].outcome.stopReason, 'end_turn')
  }
})

test('stream lifecycle returns a single interrupted result on EOF and treats callback errors as protocol failures', () => {
  const early = receive()
  early.stream.headers(head)
  early.stream.data(buffer(fragment('一')))
  early.stream.finish(200)
  assert.equal(early.closed[0].failure.kind, 'interrupted')
  assert.equal(early.closed[0].failure.receivedContent, true)
  const badCallback = receive('openai', { onDelta() { throw new Error('fixture callback') } })
  badCallback.stream.headers(head)
  badCallback.stream.data(buffer(finished('一')))
  badCallback.stream.finish(200)
  assert.equal(badCallback.closed.length, 1)
  assert.equal(badCallback.closed[0].failure.kind, 'protocol')
  assert.equal(badCallback.closed[0].failure.receivedEvent, true)
})

test('stream lifecycle remembers an incomplete data line before a delayed schema rejection', () => {
  const { stream, closed } = receive()
  stream.headers(unconfirmed)
  stream.data(buffer('data: {"usage":{"completion_tokens":1}}\n'))
  stream.finish(422)
  assert.equal(closed[0].failure.status, 422)
  assert.equal(closed[0].failure.receivedEvent, true)
  assert.equal(closed[0].failure.receivedContent, false)
})

test('stream lifecycle refuses replay hints from contradictory gateway status or truncated and multi-error bodies', () => {
  const prefix = 'messages.1.content.0: invalid image'
  const truncated = prefix + ' '.repeat(8192) + 'messages.1.content.1: invalid image'
  const multi = JSON.stringify([{ message: prefix }, { message: prefix }])
  for (const [header, final, body, status, preserved] of [
    [504, 400, 'unsupported stream_options', 504, true],
    [422, 504, 'unsupported stream_options', 504, true],
    [400, 400, truncated, 400, false],
    [422, 422, multi, 422, false],
    [422, 422, JSON.stringify([{ error: { message: prefix } }]), 422, true]
  ]) {
    const { stream, closed, deltas } = receive()
    stream.headers({ 'Status-Line': 'HTTP/2 ' + header, 'Content-Type': 'text/event-stream' })
    stream.data(buffer(body))
    if (header === 504) stream.headers({ 'Status-Line': 'HTTP/2 400', 'Content-Type': 'application/json' })
    stream.finish(final)
    assert.equal(closed[0].failure.status, status)
    assert.equal(closed[0].failure.kind, 'http')
    assert.equal(/stream_options|invalid image/.test(closed[0].failure.message), preserved)
    assert.deepEqual(deltas, [])
  }
})

test('stream lifecycle distinguishes a startup failure from a deferred socket failure and an HTTP response', () => {
  for (const [type, expected] of [['start', 'network'], ['socket', 'network'], ['header', 'http']]) {
    const { stream, closed } = receive()
    if (type === 'header') stream.headers({ 'HTTP/2 503': '' })
    if (type === 'start') stream.failedToStart()
    stream.disconnect(42, 'late')
    stream.finish(200)
    assert.equal(closed.length, 1)
    assert.equal(closed[0].failure.kind, expected)
    assert.equal(closed[0].failure.status, type === 'header' ? 503 : 0)
    assert.equal(closed[0].failure.receivedEvent, false)
  }
})

/** 为沙箱 `http` 挂载可控异步栅栏且在 `destroy()` 时故意重入推送迟到数据并抛错的极端传输层模拟器。 */
function transport(http) {
  const requests = []
  http.createHttp = () => {
    const request = {
      result: gate(), callbacks: {}, destroyed: 0,
      on(event, callback) { this.callbacks[event] = callback },
      requestInStream() { requests.push(this); return this.result.promise },
      destroy() {
        this.destroyed++
        this.callbacks.dataReceive(buffer(finished('ignored on destroy')))
        throw new Error('already closed')
      }
    }
    return request
  }
  return requests
}

test('stream adapter keeps a replacement request alive through overdue callbacks, cancellation and destroy errors', async () => {
  const { api, http } = sandbox()
  const requests = transport(http)
  const client = new api.NativeChatClient()
  const oldText = [], newText = []
  const first = client.send(route, prompt, text => oldText.push(text))
  const old = requests[0]
  old.callbacks.headersReceive(head)
  old.callbacks.dataReceive(buffer(fragment('old')))
  const next = client.send(route, prompt, text => newText.push(text))
  const current = requests[1]
  assert.equal((await first).stopReason, '')
  old.callbacks.dataReceive(buffer(finished('stale')))
  old.result.resolve(422)
  await later()
  current.callbacks.headersReceive(head)
  current.callbacks.dataReceive(buffer(finished('new')))
  current.result.reject({ code: 1, message: 'late' })
  assert.equal((await next).stopReason, 'end_turn')
  client.cancel()
  assert.deepEqual(oldText, ['old'])
  assert.deepEqual(newText, ['new'])
  assert.deepEqual(requests.map(r => r.destroyed), [1, 1])
})

test('stream adapter suppresses schema replays after a gateway status, an oversized response or partial metadata', async () => {
  for (const [header, final, body, expected] of [
    [{ 'HTTP/2 504': '' }, 400, 'unsupported stream_options', 504],
    [{ 'HTTP/2 400': '' }, 400, 'unsupported stream_options' + ' '.repeat(8192) + 'more data', 400],
    [unconfirmed, 422, 'data: {"message":"unsupported stream_options"}\n', 422]
  ]) {
    const { api, http } = sandbox()
    const requests = transport(http)
    const sent = new api.NativeChatClient().send(route, prompt, () => assert.fail('unexpected delta'))
    requests[0].callbacks.headersReceive(header)
    requests[0].callbacks.dataReceive(buffer(body))
    requests[0].result.resolve(final)
    await assert.rejects(sent, e => e.status === expected)
    assert.deepEqual(requests.map(r => r.destroyed), [1])
  }
})

test('stream adapter destroys the handle on synchronous setup failure and filters the supplied error text', async () => {
  const { api, http } = sandbox()
  let destroyed = 0
  http.createHttp = () => ({
    on() { throw new Error('unfiltered transport text') },
    destroy() { destroyed++ }
  })
  await assert.rejects(new api.NativeChatClient().send(route, prompt, () => {}),
    e => e.kind === 'network' && !e.message.includes('unfiltered'))
  assert.equal(destroyed, 1)
})

test('stream adapter never locates a history image from only the prefix of a longer error response', async () => {
  const { api, http } = sandbox()
  const requests = transport(http)
  const row = {
    role: 'user', content: 'history',
    files: ['a', 'b'].map(id => ({ serverId: id, isImage: true })),
    fileOrigins: ['a', 'b'].map(occurrence => ({ occurrence, current: false }))
  }
  const body = 'messages.1.content.0: invalid image' + ' '.repeat(8192) + 'messages.1.content.1: invalid image'
  const sent = new api.NativeChatClient().send(route, [row, ...prompt], () => {})
  requests[0].callbacks.headersReceive({ 'HTTP/2 400': '' })
  requests[0].callbacks.dataReceive(buffer(body.slice(0, 8192)))
  requests[0].callbacks.dataReceive(buffer(body.slice(8192)))
  requests[0].result.resolve(400)
  await assert.rejects(sent, e => e.status === 400 && e.rejectedImage === undefined)
  assert.deepEqual(requests.map(r => r.destroyed), [1])
  assert.deepEqual(row.files.map(file => file.serverId), ['a', 'b'])
})
