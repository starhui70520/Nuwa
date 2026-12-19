/**
 * 模块职责：多模型协议（Anthropic / OpenAI / Gemini）流式事件容错解析、Token 用量合并、字段兼容性协商重试、多模态 MIME 推断、图片裁剪不变性及开放平台 URL/语义化版本校验测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`，测试 `client.ts`、`requestPolicy.ts`、`dshAuth.ts`、`balanceLoad.ts`、`appUpdate.ts`、
 * `parseEvent.ts`、`reply.ts`、`gemini.ts`、`openai.ts`、`providerMessages.ts`、`attachments.ts`、`drafts.ts` 与 `db.ts`。
 * 核心约束：
 * 1. DeepSeek 授权跳转仅接纳精确 `https://platform.deepseek.com/dsh/authorize`（无非标端口），余额面板单次加载出错绝不自动无限轮询；
 * 2. OpenAI `stream_options.include_usage` 仅在明确 400 Schema 拒绝时剥离重试一次（429 限流严禁重试），且缓存命中 Token 不得与 `prompt_tokens` 重复计费；
 * 3. Gemini 原生支持音频/视频/HEIC 内联 Base64 与扩展名 MIME 推断（不调 `/files` 上传），429/5xx 瞬态故障绝不永久关闭 Google Search；
 * 4. 历史图片超限裁剪只替换发送投影中的旧轮图片为文本占位，绝不篡改已存消息或剥离用户当前轮显式附加的图片。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { conversation } from './fixtures.mjs'

const { useSettings } = await import('../src/services/settings.ts')
const { streamMessage, ApiError } = await import('../src/services/api/client.ts')
const {
  is32kInputLimitError,
  parseTooManyImagesLimit,
  parseUnsupportedImageError,
  limitRequestImages,
  historyImageKey,
  stripRejectedImages,
  serverTools,
} = await import('../src/services/chat/requestPolicy.ts')
const { deepSeekAuthorizationUrl } = await import('../src/services/api/dshAuth.ts')
const { shouldLoadBalanceTab } = await import('../src/services/api/balanceLoad.ts')
const { compareVersions } = await import('../src/services/appUpdate.ts')
const { readMessageEvent } = await import('../src/services/api/parseEvent.ts')
const { applyEvent } = await import('../src/services/chat/reply.ts')
const { buildGeminiRequestBody, isGeminiSearchRejectedError } =
  await import('../src/services/api/gemini.ts')
const { buildOpenAIChatBody, parseOpenAIStream } = await import('../src/services/api/openai.ts')
const { buildGeminiRequestMessages, buildOpenAIRequestMessages } =
  await import('../src/services/chat/providerMessages.ts')
const { validateFiles, attachmentAccept, useUploads } =
  await import('../src/services/attachments.ts')
const { addDraftFiles, clearAllDrafts, getDraft, prepareDraftMessage, removeDraftAttachment } =
  await import('../src/services/chat/drafts.ts')
const { saveFiles } = await import('../src/services/chat/db.ts')
const signal = new AbortController().signal
const settings = (apiProtocol) =>
  useSettings.setState({
    authMode: 'api-key',
    apiKey: 'fixture',
    apiBaseUrl: 'https://offline.invalid/v1',
    apiProtocol,
  })
const request = (messages) => ({ messages, model: 'fixture', system: '', stream: true })
const response = (frames) =>
  new Response(
    frames.map((frame) => 'data: ' + JSON.stringify(frame) + '\n\n').join('') + 'data: [DONE]\n\n',
    { headers: { 'content-type': 'text/event-stream' } }
  )
const collect = async (iter) => {
  const result = []
  for await (const event of iter) result.push(event)
  return result
}
const parse = (frames) =>
  collect(parseOpenAIStream(response(frames).body, signal, (message) => new Error(message)))

/** 验证仅官方 HTTPS 默认端口下的 `/dsh/authorize` 路径可通过开放平台授权 URL 校验。 */
test('only DeepSeek HTTPS authorization pages are valid browser destinations', () => {
  const target = 'https://platform.deepseek.com/dsh/authorize?locale=en_US'
  assert.equal(deepSeekAuthorizationUrl(target), target)
  for (const other of [
    undefined,
    '',
    'relative',
    'https://example.org/dsh/authorize',
    'http://platform.deepseek.com/dsh/authorize',
    'https://platform.deepseek.com/profile',
    'https://platform.deepseek.com:8000/dsh/authorize',
  ])
    assert.equal(deepSeekAuthorizationUrl(other), null)
})

/** 验证余额标签页仅在未加载、非加载中且无错误态时自动拉取一次，出错后需等待用户显式重试。 */
test('balance tabs load once until the user retries and never reschedule an error', () => {
  assert.equal(shouldLoadBalanceTab(null, false, null), true)
  for (const state of [
    [null, true, null],
    [null, false, 'offline'],
    [null, false, ''],
    [[], false, null],
  ]) {
    assert.equal(shouldLoadBalanceTab(...state), false)
  }
})

/** 验证语义化版本比较器将正式版排在预发布（alpha/beta/rc）之后并忽略 `+build` 构建元数据与尾随 `.0`。 */
test('release versions sort after release candidates while ignoring build metadata', () => {
  const list = [
    '1.0.0-alpha',
    '1.0.0-alpha.1',
    '1.0.0-beta.2',
    '1.0.0-beta.10',
    '1.0.0-rc.1',
    '1.0.0',
    '1.0.1',
  ]
  for (let i = 1; i < list.length; i++) {
    assert.equal(compareVersions(list[i], list[i - 1]), 1)
    assert.equal(compareVersions(list[i - 1], list[i]), -1)
  }
  assert.equal(compareVersions('v1.0.0+desktop', '1.0+mobile'), 0)
})

/** 验证 Anthropic `message_start` 输入用量与后续独立 `message_delta` 输出用量无损合并且兼容缺失缓存字段与空值。 */
test('Anthropic input and later standalone output usage are merged without mandatory cache fields', () => {
  const indexes = new Map()
  let reply = conversation('claude', 1).messages[1]
  for (const frame of [
    {
      type: 'message_start',
      message: { id: 'reply', usage: { input_tokens: 701, output_tokens: 1 } },
    },
    { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage: { output_tokens: 52 } },
    { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage: { input_tokens: null } },
  ]) {
    const decoded = readMessageEvent(frame)
    assert.ok(decoded)
    reply = applyEvent(reply, decoded, 1, indexes)
  }
  assert.deepEqual(reply.usage, {
    input_tokens: 701,
    output_tokens: 52,
    cache_creation_input_tokens: 0,
    cache_read_input_tokens: 0,
  })
})

/** 验证 OpenAI 尾部 `usage` 帧从总 `prompt_tokens` 中扣除 `cached_tokens` 避免双计，并忽略空/null 尾帧覆盖。 */
test('OpenAI usage survives empty and partial trailing frames without double-counting cached input', async () => {
  const events = await parse([
    { choices: [{ delta: { content: 'ok' }, finish_reason: 'stop' }] },
    {
      usage: {
        prompt_tokens: 4500,
        completion_tokens: 300,
        prompt_tokens_details: { cached_tokens: 500 },
      },
    },
    { usage: {} },
    { usage: null },
    { usage: { prompt_tokens: null, completion_tokens: 301 } },
  ])
  const usage = events.find((event) => event.type === 'message_delta').usage
  assert.deepEqual(usage, {
    input_tokens: 4000,
    output_tokens: 301,
    cache_creation_input_tokens: 0,
    cache_read_input_tokens: 500,
  })
})

/** 验证 OpenAI `stream_options` 不兼容时自动降级重发一次，但遇到 429 配额限流时直接失败不重试。 */
test('OpenAI usage negotiation retries one explicit schema rejection, never a quota failure', async (t) => {
  settings('openai')
  const sent = []
  let status = 400
  t.mock.method(globalThis, 'fetch', async (_, options) => {
    const body = JSON.parse(options.body)
    sent.push(body)
    if (body.stream_options) {
      return Response.json({ error: { message: 'unsupported field stream_options' } }, { status })
    }
    return response([{ choices: [{ delta: { content: 'ok' }, finish_reason: 'stop' }] }])
  })
  const run = () =>
    collect(streamMessage('fixture', request([{ role: 'user', content: 'hi' }]), signal))
  await run()
  assert.equal(sent.length, 2)
  assert.deepEqual(sent[0].stream_options, { include_usage: true })
  assert.equal(sent[1].stream_options, undefined)
  assert.deepEqual(sent[0].messages, sent[1].messages)
  status = 429
  await assert.rejects(run(), { status: 429 })
  assert.equal(sent.length, 3)
})

/** 验证 OpenAI 与 Gemini 请求构建器仅在 `latestReminder` 快照发生变化时注入一次上下文提醒且位于当前提问之前。 */
test('OpenAI and Gemini receive changes to the context reminder once per snapshot', async () => {
  const history = conversation('reminders', 2).messages
  history[1].latestReminder = 'Day 1'
  history[3].latestReminder = 'Day 1'
  const turn = {
    history,
    question: { id: 'current', role: 'user', content: 'today', files: [] },
    latestReminder: 'Day 2',
  }
  const open = await buildOpenAIRequestMessages('reminders', turn, signal, 4)
  const gemini = await buildGeminiRequestMessages('reminders', turn, signal, 4)
  for (const body of [
    buildOpenAIChatBody(request(open.messages)),
    buildGeminiRequestBody(request(gemini.messages)),
  ]) {
    const text = JSON.stringify(body)
    assert.equal(text.match(/Day 1/g)?.length, 1)
    assert.equal(text.match(/Day 2/g)?.length, 1)
    assert.doesNotMatch(text, /latest_reminder/)
    assert.ok(text.indexOf('Day 2') < text.indexOf('today'))
  }
})

/** 验证移除草稿附件时幂等释放一次 `URL.revokeObjectURL` 并同步清除上传任务状态。 */
test('removing a local draft attachment releases its preview and upload state exactly once', (t) => {
  settings('gemini')
  const revoke = t.mock.method(URL, 'revokeObjectURL')
  const file = new File(['photo'], 'preview.png', { type: 'image/png' })
  assert.equal(addDraftFiles('preview', [file], 'fixture'), null)
  const original = getDraft('preview').attachments[0]
  assert.ok(useUploads.getState().tasks[original.id])
  removeDraftAttachment('preview', original.id)
  removeDraftAttachment('preview', original.id)
  assert.equal(getDraft('preview').attachments.length, 0)
  assert.equal(useUploads.getState().tasks[original.id], undefined)
  assert.equal(revoke.mock.callCount(), 1)
  assert.deepEqual(revoke.mock.calls[0].arguments, [original.previewUrl])
})

/** 验证 MP3 / HEIC / MP4 仅在 Gemini 协议下放行并按扩展名推断准确 MIME 直接编码为 `inlineData`。 */
test('Gemini native media reach inlineData with MIME inference only on Gemini, with no upload calls', async (t) => {
  const old = globalThis.FileReader
  t.after(() => {
    clearAllDrafts()
    if (old) globalThis.FileReader = old
    else delete globalThis.FileReader
  })
  globalThis.FileReader = class {
    async readAsDataURL(blob) {
      this.result =
        'data:' + blob.type + ';base64,' + Buffer.from(await blob.arrayBuffer()).toString('base64')
      this.onload()
    }
  }
  const files = ['voice.mp3', 'camera.HEIC', 'movie.mp4'].map(
    (name) => new File(['abc'], name, { type: 'application/octet-stream' })
  )
  settings('openai')
  assert.equal(validateFiles(files, 0).key, 'uploadUnsupportedFormat')
  assert.doesNotMatch(attachmentAccept(useSettings.getState()), /\.heic/)
  settings('gemini')
  assert.match(attachmentAccept(useSettings.getState()), /\.heic/)
  assert.equal(addDraftFiles('media', files, 'fixture'), null)
  const prepared = prepareDraftMessage(getDraft('media'), useUploads.getState().tasks)
  assert.ok(prepared)
  await saveFiles(prepared.files.map(({ id, blob }) => ({ id, blob })))
  const turn = {
    history: [],
    question: { id: 'media', role: 'user', content: 'describe', files: prepared.files },
  }
  const result = await buildGeminiRequestMessages('media', turn, signal, 4)
  const parts = buildGeminiRequestBody(request(result.messages)).contents[0].parts
  assert.deepEqual(
    parts.filter((item) => item.inlineData).map((item) => item.inlineData.mimeType),
    ['audio/mpeg', 'image/heic', 'video/mp4']
  )
})

/** 验证 32K 输入长度限制、图片超数与坏图定位仅在 HTTP 400 输入拒绝时生效，忽略 429/503 与流中途错误。 */
test('length and media fallback require a clear input rejection before changing the request', () => {
  const text =
    'User input too long, exceeds max 32768 tokens. Too many images: max 7 images. messages.2.content.0: invalid image'
  for (const failure of [
    new ApiError('http', text, 429),
    new ApiError('http', text, 503),
    new ApiError('stream', text),
  ]) {
    assert.equal(is32kInputLimitError(failure), false)
    assert.equal(parseTooManyImagesLimit(failure), null)
    assert.equal(parseUnsupportedImageError(failure), null)
  }
  const failure = new ApiError('http', text, 400)
  assert.equal(is32kInputLimitError(failure), true)
  assert.equal(parseTooManyImagesLimit(failure), 7)
  assert.deepEqual(parseUnsupportedImageError(failure), { messageIndex: 2, blockIndex: 0 })
  assert.equal(serverTools(true, true).length, 2)
  assert.deepEqual(serverTools(true, false), [])
})

/** 验证图片数量限制与拒绝剔除仅替换历史轮投影为文本说明，绝不修改原始消息数组或剥离当前轮图片。 */
test('media filtering never changes the stored turn or strips an explicitly attached current image', () => {
  const question = (id) => ({
    role: 'user',
    content: [{ type: 'image', source: { type: 'file', file_id: id } }],
  })
  const messages = [question('old'), { role: 'assistant', content: [] }, question('new')]
  const before = structuredClone(messages)
  for (const projected of [
    limitRequestImages(messages, 1),
    limitRequestImages(messages, 0),
    stripRejectedImages(messages, new Set([historyImageKey(0, 0, 'old'), historyImageKey(2, 0, 'new')])),
  ]) {
    assert.equal(projected[0].content[0].type, 'text')
    assert.equal(projected[2].content[0].source.file_id, 'new')
  }
  assert.deepEqual(messages, before)
})

/** 验证仅 400 明确拒绝才判定 Gemini `google_search` 不受支持，401/429/5xx 均保持搜索能力可用。 */
test('Gemini quota and transient failures never disable Google Search', () => {
  const error = (status) => Object.assign(new Error('google_search not supported'), { status })
  for (const status of [401, 429, 500, 503])
    assert.equal(isGeminiSearchRejectedError(error(status)), false)
  assert.equal(isGeminiSearchRejectedError(error(400)), true)
})

/** 验证 OpenAI 兼容流中无名或复用 `index: 0` 的服务端网页工具事件仍分配互异稳定 ID 并正确配对 URL 与结果块。 */
test('OpenAI anonymous page calls use stable ids, action and URL even when a tool index is reused', async () => {
  const frames = []
  for (const [i, extra] of [{}, { index: 0 }, { index: 0 }, { id: 'named' }].entries()) {
    const action = { type: 'find_in_page', url: 'https://example.org/' + i, pattern: 'match' }
    frames.push({
      choices: [{ server_tool_event: { type: 'call_started', call: { ...extra, action } } }],
    })
    frames.push({ choices: [{ server_tool_event: { type: 'call_completed', call: extra } }] })
  }
  const blocks = (await parse(frames))
    .filter((event) => event.type === 'content_block_start')
    .map((event) => event.content_block)
  assert.equal(blocks.length, 8)
  assert.equal(
    new Set(blocks.filter((item) => item.type === 'server_tool_use').map((item) => item.id)).size,
    4
  )
  for (let i = 0; i < 4; i++) {
    const [use, result] = blocks.slice(2 * i, 2 * i + 2)
    assert.equal(use.input.action, 'find_in_page')
    assert.equal(result.type, 'web_fetch_tool_result')
    assert.equal(result.tool_use_id, use.id)
    assert.equal(result.content.url, 'https://example.org/' + i)
  }
})
