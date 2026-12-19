/**
 * 模块职责：多协议（Anthropic / OpenAI / Gemini）端到端流式回复投递（`streamReply`）的严格降级重试守卫、历史坏图精准剔除、流中途错误保留与连接及时释放测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`，测试 `chat/streamReply.ts`、`api/openai.ts`、`api/openaiFiles.ts`、`chat/store.ts`、`chat/db.ts` 与 `settings.ts`。
 * 核心约束：
 * 1. 任何协议字段降级、过期文件重传或图片裁剪重试的前提是：HTTP 状态码明确为输入拒绝（严禁在 429/504 上重试）且最终发出的请求体中确实包含被拒绝的字段/引用，且重试必须实质改变下一次请求体（有界防死循环）；
 * 2. 服务端报错定位坏图时，必须考虑内联或独立 `latest_reminder` 造成的索引偏移，仅跳过单张出问题的历史图片（下轮仍允许尝试其他图片），绝不删除当前轮（含截断续写轮）用户显式附带的图片；
 * 3. SSE 流一旦开始传输部分文本后若出现 `event: error`、显式 `finish_reason: 'error'` 或缺失协议终止帧，必须保留已生成部分文本并将状态标为 `error`，绝不伪装成 `done` 或静默重放生成；
 * 4. 收到 `[DONE]` 等终止标记后若底层 HTTP 流仍保持打开，解析器必须主动 `cancel()` 释放 Reader 锁，杜绝连接永久挂起。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { attachment, conversation } from './fixtures.mjs'

const { useSettings } = await import('../src/services/settings.ts')
const { getActiveFileProviderScope } = await import('../src/services/api/openaiFiles.ts')
const { parseOpenAIStream } = await import('../src/services/api/openai.ts')
const { streamReply } = await import('../src/services/chat/streamReply.ts')
const { useChatStore } = await import('../src/services/chat/store.ts')

globalThis.window = { setTimeout: () => 0, clearTimeout() {} }
globalThis.document = { visibilityState: 'hidden' }

const data = (payload) => 'data: ' + JSON.stringify(payload) + '\n\n'
const marker = 'data: [DONE]\n\n'
const anthropicText = data({
  type: 'content_block_start',
  index: 0,
  content_block: { type: 'text', text: 'partial' },
})
const anthropicEnd = data({ type: 'message_delta', delta: { stop_reason: 'end_turn' } })
const anthropicStop = data({ type: 'message_stop' })
const anthropicSuccess = anthropicText + anthropicEnd + anthropicStop
const openAIText = data({ choices: [{ delta: { content: 'partial' }, finish_reason: 'stop' }] })
const geminiText = data({
  candidates: [{ content: { parts: [{ text: 'partial' }] }, finishReason: 'STOP' }],
})
const stream = (...chunks) =>
  new Response(
    new ReadableStream({
      start(controller) {
        for (const chunk of chunks) controller.enqueue(new TextEncoder().encode(chunk))
        controller.close()
      },
    }),
    { headers: { 'Content-Type': 'text/event-stream' } }
  )
const reject = (message, status = 400) => Response.json({ error: { message } }, { status })
const images = (body) =>
  body.messages.flatMap(({ content }) =>
    Array.isArray(content)
      ? content.filter((block) => block.type === 'image').map((block) => block.source.file_id)
      : []
  )

const file = (serverId) => ({
  ...attachment(crypto.randomUUID()),
  serverId,
  serverIdScope: getActiveFileProviderScope(),
})
const fixture = ({ official = false, protocol = 'anthropic', history = [], current = [] } = {}) => {
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: protocol,
    apiKey: crypto.randomUUID(),
    apiBaseUrl:
      protocol === 'anthropic'
        ? official
          ? 'https://api.anthropic.com/v1'
          : 'https://offline.invalid/anthropic/v1'
        : 'https://offline.invalid/v1',
    apiModel: 'test-model',
  })
  const session = conversation(crypto.randomUUID(), 2)
  session.messages[0].files = history.map(file)
  session.messages[2].files = current.map(file)
  return session
}

/** 执行真实消息投影、模拟网络投递、SSE 流解析与状态落库的全链路辅助驱动器（硬限制最多 5 次请求防止无限重试）。 */
// Real projection, delivery, stream parsing and reply settlement. No network or credential logs.
async function deliver(session, respond, prefix, onUpload) {
  const initial = session.messages.at(-1)
  Object.assign(initial, { blocks: [], status: 'streaming' })
  useChatStore.setState({
    ready: true,
    activeId: session.id,
    sessions: [session],
    sessionCache: { [session.id]: session },
  })
  const bodies = []
  let restored = 0
  const previous = globalThis.fetch
  globalThis.fetch = async (url, options) => {
    if (onUpload && String(url).endsWith('/files')) return onUpload()
    if (!/\/messages$|\/chat\/completions$|:streamGenerateContent\b/.test(String(url))) {
      throw new Error('Unexpected non-chat request')
    }
    bodies.push(JSON.parse(options.body))
    if (bodies.length > 5) throw new Error('Unbounded request retry')
    return respond(bodies.length, bodies.at(-1))
  }
  try {
    await streamReply(
      session.id,
      initial,
      {
        history: session.messages.slice(0, -2),
        question: session.messages.at(-2),
        prefix,
      },
      () => {
        restored++
      }
    )
  } finally {
    globalThis.fetch = previous
  }
  const saved = useChatStore.getState().sessionCache[session.id]
  return { saved, reply: saved.messages.at(-1), restored, bodies }
}

/** 验证当被报错指责的字段根本未出现在实际发送的协议请求体中时，400/422 绝不触发无效的降级重发。 */
test('400 and 422 cannot disable or replay fields that were absent from the final protocol body', async () => {
  for (const status of [400, 422]) {
    for (const [protocol, detail] of [
      ['openai', 'unsupported web_search_options'],
      ['openai', 'unknown parameter thinking'],
      ['openai', 'unsupported content type file'],
      ['openai', 'file_id file-rk-absent expired'],
      ['gemini', 'unknown thinkingConfig'],
      ['gemini', 'google_search not supported'],
    ]) {
      const result = await deliver(fixture({ protocol }), () => reject(detail, status))
      assert.equal(result.bodies.length, 1)
      assert.equal(result.reply.error.status, status)
      const body = result.bodies[0]
      assert.equal(body.tools, undefined)
      assert.equal(body.web_search_options, undefined)
      assert.equal(body.thinking, undefined)
      assert.equal(body.generationConfig, undefined)
      assert.doesNotMatch(JSON.stringify(body), /file_id/)
    }
  }
})

/** 验证开启原生联网搜索时不会误触发 DeepSeek 32K 工具剥离降级或不相关的搜索格式回退。 */
test('native search cannot trigger a DeepSeek 32K or unrelated search-format fallback', async () => {
  const length = 'User input too long, exceeds max 32768 tokens'
  for (const [protocol, detail] of [
    ['anthropic', length],
    ['openai', length],
    ['gemini', length],
    ['openai', 'unsupported tools deepseek_web_search'],
  ]) {
    const session = fixture({ protocol, official: protocol === 'anthropic' })
    session.messages.at(-1).search = true
    const result = await deliver(session, () => reject(detail))
    assert.equal(result.bodies.length, 1)
    assert.equal(result.reply.error.status, 400)
    assert.ok(result.bodies[0].web_search_options || result.bodies[0].tools?.length)
  }
})

/** 验证 Gemini 依次遇到 `thinkingConfig` 与 `google_search` 不支持报错时，每次重试仅精确剥离当前被拒字段直至成功。 */
test('a supported Gemini fallback removes only the explicitly rejected field on each request', async () => {
  const session = fixture({ protocol: 'gemini' })
  Object.assign(session.messages.at(-1), { search: true, thinking: true })
  const result = await deliver(session, (n) => {
    if (n === 1) return reject('unknown field thinkingConfig', 422)
    if (n === 2) return reject('google_search not supported', 400)
    return stream(geminiText, marker)
  })
  assert.equal(result.reply.status, 'done')
  assert.deepEqual(
    result.bodies.map((body) => [
      Boolean(body.generationConfig?.thinkingConfig),
      Boolean(body.tools?.length),
    ]),
    [
      [true, true],
      [false, true],
      [false, false],
    ]
  )
})

/** 验证 OpenAI 兼容网关拒绝 `web_search_options` 时，重发请求切换为 `deepseek_web_search` tools 格式后成功完成。 */
test('OpenAI compatibility fallback changes an actual web search field before resending', async () => {
  const session = fixture({ protocol: 'openai' })
  session.messages.at(-1).search = true
  const result = await deliver(session, (n) =>
    n === 1 ? reject('unsupported web_search_options tool', 422) : stream(openAIText, marker)
  )
  assert.equal(result.reply.status, 'done')
  assert.equal(result.bodies.length, 2)
  assert.ok(result.bodies[0].web_search_options)
  assert.equal(result.bodies[1].web_search_options, undefined)
  assert.ok(result.bodies[1].tools.some((entry) => entry.type === 'deepseek_web_search'))
})

/** 验证过期文档重传若服务端仍返回相同的被拒 `file_id`，客户端立即终止重放并报告 410 错误以防死循环。 */
test('reupload returning the rejected ID cannot replay a nested OpenAI or Anthropic file reference', async () => {
  const { saveFiles } = await import('../src/services/chat/db.ts')
  const { setOpenAIFileCapability } = await import('../src/services/api/openaiFiles.ts')
  for (const protocol of ['openai', 'anthropic']) {
    const session = fixture({ protocol })
    if (protocol === 'openai') setOpenAIFileCapability('openai-nested')
    const document = {
      ...file('file-rk-original'),
      name: 'test.pdf',
      isImage: false,
      mimeType: 'application/pdf',
    }
    session.messages[0].files = [document]
    await saveFiles([{ id: document.id, blob: new Blob(['abc']) }])
    let uploads = 0
    const result = await deliver(
      session,
      () => reject('file_id file-rk-original expired', 410),
      undefined,
      () => {
        uploads++
        return Response.json({ id: document.serverId })
      }
    )
    assert.equal(result.bodies.length, 1)
    assert.equal(uploads, 1)
    assert.equal(result.reply.status, 'error')
    assert.equal(result.reply.error.status, 410)
    if (protocol === 'openai')
      assert.match(JSON.stringify(result.bodies[0]), /"file":\{"file_id":"file-rk-original"\}/)
  }
})

/** 验证 Anthropic 官方直连模式下正确扣除内联 `latest_reminder` 块偏移、仅单次跳过报错的重复历史图且下一轮对话恢复全图可用。 */
test('official Anthropic resolves the inline reminder index, skips one duplicate and reuses all images on the next turn', async () => {
  const history = ['left', 'repeat', 'right', 'repeat']
  const session = fixture({ official: true, history })
  session.messages[1].latestReminder = 'historical reminder'
  const legacy = [{ scope: getActiveFileProviderScope(), serverId: 'left' }]
  session.excludedHistoryImages = legacy
  const first = await deliver(session, (attempt) =>
    attempt === 1 ? reject('messages.0.content.2: invalid image', 422) : stream(anthropicSuccess)
  )
  assert.equal(first.reply.status, 'done')
  assert.equal(first.reply.omittedHistoryFiles, 1)
  assert.equal(first.bodies[0].messages[0].content[0].type, 'text')
  assert.deepEqual(first.bodies.map(images), [history, ['left', 'right', 'repeat']])
  assert.deepEqual(first.saved.excludedHistoryImages, legacy)
  assert.deepEqual(
    first.saved.messages[0].files.map((item) => item.serverId),
    history
  )
  const next = conversation(session.id, 3)
  next.messages.splice(0, 4, ...structuredClone(first.saved.messages))
  next.excludedHistoryImages = first.saved.excludedHistoryImages
  const second = await deliver(next, () => stream(anthropicSuccess))
  assert.deepEqual(second.bodies.map(images), [history])
  assert.equal(second.reply.omittedHistoryFiles, undefined)
})

/** 验证兼容网关在先触发图片总数上限裁剪、再触发坏图索引报错时，按裁剪后的真实发送位置精确定位且不恢复已被裁掉的早期旧图。 */
test('gateway uses the submitted reminder and post-cap indexes without restoring earlier clipped images', async () => {
  const session = fixture({ history: ['oldest', 'rejected', 'sibling'], current: ['current'] })
  session.messages[1].latestReminder = 'separate reminder'
  const result = await deliver(session, (attempt) => {
    if (attempt === 1) return reject('Too many images: max 3 images')
    if (attempt === 2) return reject('messages.1.content.0: unsupported image')
    return stream(anthropicSuccess)
  })
  assert.equal(result.reply.status, 'done')
  assert.equal(result.bodies[0].messages[0].role, 'latest_reminder')
  assert.deepEqual(result.bodies.map(images), [
    ['oldest', 'rejected', 'sibling', 'current'],
    ['rejected', 'sibling', 'current'],
    ['sibling', 'current'],
  ])
  assert.equal(result.saved.excludedHistoryImages, undefined)
  assert.equal(result.reply.omittedHistoryFiles, 2)
})

/** 验证当前轮用户图片（包括在续写模式下带有合成末尾 user 消息的场景及与历史同 ID 的场景）遇到报错时直接提示用户并恢复草稿，绝不静默删图重发。 */
test('current images, including a continued turn with a synthetic final user message, are never removed', async () => {
  for (const shared of [true, false]) {
    const session = fixture({ official: true, history: ['old'], current: [shared ? 'old' : 'new'] })
    const prefix = { ...session.messages.at(-1), prefix: true, latestReminder: 'continuation' }
    const result = await deliver(
      session,
      () =>
        reject(
          shared ? 'messages.0.content.0: invalid image' : 'messages.2.content.1: invalid image'
        ),
      prefix
    )
    assert.equal(result.bodies[0].messages.length, 5)
    assert.equal(result.bodies[0].messages.at(-1).role, 'user')
    assert.equal(result.reply.status, 'error')
    assert.equal(result.reply.error.localMessage.key, 'replyUnsupportedImage')
    assert.equal(result.restored, 1)
    assert.equal(result.bodies.length, 1)
    assert.equal(result.saved.excludedHistoryImages, undefined)
  }
})

/** 验证多处索引歧义、指向文本块、指向非 user 角色或越界位置的错误信息不会驱动任何盲目删图重试。 */
test('ambiguous indexes, text, non-user blocks and absent positions cannot drive a rejection retry', async () => {
  for (const message of [
    'messages.0.content.0: invalid image, messages.2.content.0: invalid image',
    'messages.0.content.2: unsupported image',
    'messages.1.content.0: invalid image',
    'messages.0.content.9: unsupported image',
    'messages.0.content.0: invalid image',
  ]) {
    const session = fixture({ history: ['a', 'b'] })
    if (message === 'messages.0.content.0: invalid image')
      session.messages[1].latestReminder = 'meta'
    const result = await deliver(session, () => reject(message))
    assert.equal(result.bodies.length, 1)
    assert.equal(result.reply.status, 'error')
    assert.equal(result.saved.excludedHistoryImages, undefined)
  }
})

/** 验证 429 限流与 504 网关超时即使响应文本包含各类不支持关键字，也绝不触发任何协议降级或文件重传重试。 */
test('429 and 504 never trigger media, expired-file, search, thinking, usage or length retries', async () => {
  const detail =
    'messages.0.content.0: invalid image. Too many images: max 1 images. ' +
    'file_id expired. User input too long, exceeds max 32768 tokens. ' +
    'stream_options include_usage thinkingConfig google_search not supported'
  for (const status of [429, 504]) {
    for (const protocol of ['anthropic', 'gemini', 'openai']) {
      const session = fixture({ protocol, history: protocol === 'anthropic' ? ['a', 'b'] : [] })
      Object.assign(session.messages.at(-1), { thinking: true, search: true })
      const result = await deliver(session, () => reject(detail, status))
      assert.equal(result.bodies.length, 1)
      assert.equal(result.reply.status, 'error')
      assert.equal(result.reply.error.status, status)
      assert.equal(result.saved.excludedHistoryImages, undefined)
    }
  }
})

/** 验证图片总数裁剪若无法在不丢弃当前轮文件的前提下改变请求体则直接报错，且 32K 工具剥离重试最多额外执行一次。 */
test('a count limit must change the body without dropping the current files, and the 32K retry is bounded', async () => {
  for (const current of [[], ['one', 'two']]) {
    const result = await deliver(fixture({ current }), () =>
      reject('Too many images: max 1 images')
    )
    assert.equal(result.reply.status, 'error')
    assert.equal(result.bodies.length, 1)
    assert.equal(result.restored, current.length ? 1 : 0)
    assert.deepEqual(images(result.bodies[0]), current)
  }
  const result = await deliver(fixture(), () =>
    reject('User input too long, exceeds max 32768 tokens')
  )
  assert.equal(result.reply.status, 'error')
  assert.equal(result.bodies.length, 2)
  assert.ok(result.bodies[0].tools.length > 0)
  assert.equal(result.bodies[1].tools, undefined)
})

/** 遍历三大协议，验证流中或终止标记后收到任意格式的 SSE 错误事件时均完整保留已输出文本、标记 `error` 且不重放请求。 */
for (const [protocol, start, stop] of [
  ['anthropic', anthropicText + anthropicEnd, anthropicStop],
  ['openai', openAIText, marker],
  ['gemini', geminiText, marker],
]) {
  test(
    protocol + ' preserves partial text and records terminal errors without replaying generation',
    async () => {
      const message = 'messages.0.content.0: invalid image. Too many images: max 1 images'
      for (const tail of [
        ['event: error\n', data({ message }), stop],
        [stop, 'event: error\n', data({ code: 504 })],
        [stop, 'event: error\n', 'data: ' + message],
        [stop, 'data: ' + JSON.stringify({ error: { message } })],
        [stop, data({ type: 'error', message })],
        [stop, 'event: error\n\n'],
      ]) {
        const result = await deliver(fixture({ protocol }), () => stream(start, ...tail))
        assert.equal(result.bodies.length, 1)
        assert.equal(result.reply.status, 'error')
        assert.equal(result.reply.error.kind, 'stream')
        assert.equal(result.reply.blocks.find((block) => block.type === 'text').text, 'partial')
      }
      const normal = await deliver(fixture({ protocol }), () => stream(start, stop))
      assert.equal(normal.reply.status, 'done')
      assert.equal(normal.bodies.length, 1)
    }
  )
}

/** 验证缺少 `message_stop` 或携带 `error` 结束原因的流式响应绝不会被误判为成功完成。 */
test('a missing Anthropic stop or explicit finish error cannot turn partial content into success', async () => {
  for (const [protocol, frames] of [
    ['anthropic', anthropicText + anthropicEnd],
    [
      'anthropic',
      anthropicText +
        data({ type: 'message_delta', delta: { stop_reason: 'error' } }) +
        anthropicStop,
    ],
    ['openai', openAIText + marker + 'data: {"choices":[{"finish_reason":"error"}]}'],
    ['openai', openAIText + data({ choices: [{ finish_reason: 'error' }] }) + marker],
    ['gemini', geminiText + data({ candidates: [{ finishReason: 'ERROR' }] })],
  ]) {
    const result = await deliver(fixture({ protocol }), () => stream(frames))
    assert.equal(result.reply.status, 'error')
    assert.equal(result.bodies.length, 1)
  }
})

/** 验证严格模式（压缩摘要流）下即使在 `[DONE]` 之后紧跟 `event: error`，也会抛错拒绝提交可能残缺的摘要。 */
test('a compaction stream cannot commit a summary followed by an explicit error', async () => {
  const response = stream(openAIText, marker, 'event: error\n', data({ message: 'summary failed' }))
  const events = parseOpenAIStream(
    response.body,
    new AbortController().signal,
    (msg) => new Error(msg),
    true
  )
  await assert.rejects(Array.fromAsync(events), /summary failed/)
})

/** 验证读取到 `[DONE]` 终止符后立即主动取消未关闭的底层 `ReadableStream` 并释放流锁，避免长连接死等。 */
test(
  'an open connection after the terminal marker is released without waiting indefinitely',
  { timeout: 4000 },
  async () => {
    let cancelled = false
    const body = new ReadableStream({
      start(controller) {
        controller.enqueue(new TextEncoder().encode(openAIText + marker))
      },
      cancel() {
        cancelled = true
      },
    })
    const events = parseOpenAIStream(body, new AbortController().signal, (msg) => new Error(msg))
    assert.equal((await Array.fromAsync(events)).at(-1).type, 'message_stop')
    assert.equal(cancelled, true)
    assert.equal(body.locked, false)
  }
)

/** 标准第三方 Anthropic 代理把历史图片内联为 Base64：400 指向单张坏图时只剥离该历史块后成功重放，不修改本地消息。 */
test('standard Anthropic proxy strips a rejected Base64 history image and retries once', async (t) => {
  const oldReader = globalThis.FileReader
  t.after(() => {
    if (oldReader) globalThis.FileReader = oldReader
    else delete globalThis.FileReader
  })
  globalThis.FileReader = class {
    async readAsDataURL(blob) {
      this.result =
        'data:' + blob.type + ';base64,' + Buffer.from(await blob.arrayBuffer()).toString('base64')
      this.onload()
    }
  }
  const { saveFiles } = await import('../src/services/chat/db.ts')
  const session = fixture({ history: ['a', 'b', 'c', 'd'] })
  useSettings.setState({ apiBaseUrl: 'https://gateway.invalid/v1' })
  await saveFiles(
    session.messages[0].files.map((file, index) => ({
      id: file.id,
      blob: new Blob([new Uint8Array([137, 80, 78, 71, index + 1])], { type: 'image/png' }),
    }))
  )
  const countInline = (body) =>
    body.messages.reduce(
      (total, message) =>
        total +
        (Array.isArray(message.content)
          ? message.content.filter(
              (block) => block.type === 'image' && block.source?.type === 'base64'
            ).length
          : 0),
      0
    )
  let rejected = 0
  const result = await deliver(session, (attempt, body) => {
    if (attempt === 1) {
      const blockIndex = body.messages[0].content.findIndex(
        (block) => block.type === 'image' && block.source?.type === 'base64'
      )
      rejected = blockIndex
      return reject(`messages.0.content.${blockIndex}: unsupported image`, 422)
    }
    return stream(anthropicSuccess)
  })
  assert.ok(rejected >= 0)
  assert.equal(result.bodies.length, 2)
  assert.equal(countInline(result.bodies[0]), 4)
  assert.equal(countInline(result.bodies[1]), 3)
  assert.equal(result.reply.status, 'done')
  assert.equal(result.restored, 0)
  assert.equal(result.saved.messages[0].files.length, 4)
  assert.equal(result.saved.excludedHistoryImages, undefined)
})

/** 标准代理当前轮的 Base64 坏图不静默重放，直接恢复草稿并给出不支持图片提示。 */
test('standard Anthropic proxy restores the draft instead of replaying a rejected Base64 current image', async (t) => {
  const oldReader = globalThis.FileReader
  t.after(() => {
    if (oldReader) globalThis.FileReader = oldReader
    else delete globalThis.FileReader
  })
  globalThis.FileReader = class {
    async readAsDataURL(blob) {
      this.result =
        'data:' + blob.type + ';base64,' + Buffer.from(await blob.arrayBuffer()).toString('base64')
      this.onload()
    }
  }
  const { saveFiles } = await import('../src/services/chat/db.ts')
  const session = fixture({ current: ['current'] })
  useSettings.setState({ apiBaseUrl: 'https://gateway.invalid/v1' })
  const currentFile = session.messages[2].files[0]
  await saveFiles([
    { id: currentFile.id, blob: new Blob([new Uint8Array([137, 80, 78, 71, 9])], { type: 'image/png' }) },
  ])
  const result = await deliver(session, (attempt, body) => {
    if (attempt > 1) throw new Error('current bad image must not be replayed')
    const messageIndex = body.messages.findLastIndex((message) => message.role === 'user')
    const blockIndex = body.messages[messageIndex].content.findIndex(
      (block) => block.type === 'image' && block.source?.type === 'base64'
    )
    assert.ok(blockIndex >= 0)
    return reject(`messages.${messageIndex}.content.${blockIndex}: invalid image`, 400)
  })
  assert.equal(result.bodies.length, 1)
  assert.equal(result.restored, 1)
  assert.equal(result.reply.status, 'error')
  assert.equal(result.reply.error.localMessage.key, 'replyUnsupportedImage')
})

/** RG-07：刷新后规则原文缓存为空时，自动压缩前的附件补传必须先预热缓存：规则文档锚定不占上传名额，参考文档照常补齐上传。 */
test('RG-07 cold rule cache is warmed before file delivery so only carried reference documents upload', async () => {
  const { saveFiles } = await import('../src/services/chat/db.ts')
  const { setOpenAIFileCapability } = await import('../src/services/api/openaiFiles.ts')
  const { memory } = await import('./fixtures.mjs')
  const { clearCompactionDocTextCache, projectContextItems } = await import(
    '../src/services/chat/compaction.ts'
  )
  clearCompactionDocTextCache()
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'openai',
    apiKey: crypto.randomUUID(),
    apiBaseUrl: 'https://offline.invalid/v1',
    apiModel: 'test-model',
  })
  setOpenAIFileCapability('deepseek-flat')
  const ruleText = '这是一条必须逐字遵守的全局写作规则，禁止省略。'.repeat(12)
  const ruleBlob = new Blob([ruleText], { type: 'text/markdown' })
  const refBlob = new Blob(['参考资料正文。'.repeat(20)], { type: 'text/markdown' })
  const ruleFile = {
    ...attachment('rg07-rules'),
    name: 'writing-rules.md',
    size: ruleBlob.size,
    mimeType: 'text/markdown',
    isImage: false,
  }
  const refFile = {
    ...attachment('rg07-reference'),
    name: 'reference-notes.md',
    size: refBlob.size,
    mimeType: 'text/markdown',
    isImage: false,
  }
  const session = conversation('rg07-cold-cache', 5)
  session.messages[0].files = [ruleFile, refFile]
  session.compactions = [
    {
      ...memory(1, 4, '已整理的前四轮记忆'),
      docTypes: { [ruleFile.id]: 'rule_or_persona', [refFile.id]: 'reference' },
    },
  ]
  await saveFiles([
    { id: ruleFile.id, blob: ruleBlob },
    { id: refFile.id, blob: refBlob },
  ])
  let uploads = 0
  try {
    const result = await deliver(
      session,
      () => stream(openAIText, marker),
      undefined,
      () => {
        uploads++
        return Response.json({ id: 'file-rg07-uploaded-' + uploads })
      }
    )
    assert.equal(result.reply.status, 'done')
    assert.equal(result.bodies.length, 1)
    assert.equal(uploads, 1)
    const projected = projectContextItems(result.saved.messages.slice(0, -2), session.compactions, [])
    assert.equal(projected[0].span.title, '全局规则与设定原文锚定')
    assert.ok(projected[0].span.summary.includes(ruleText))
    assert.deepEqual(
      projected.filter((item) => item.carriedFiles).flatMap((item) => item.carriedFiles.map((file) => file.name)),
      ['reference-notes.md']
    )
    const sent = JSON.stringify(result.bodies[0])
    assert.match(sent, /file-rg07-uploaded-1/)
  } finally {
    clearCompactionDocTextCache()
  }
})
