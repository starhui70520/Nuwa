/**
 * 模块职责：2026-12-19 Web 端核实修复清单（FIX-20 ~ FIX-24）离线回归测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`，覆盖 `chat/store.ts`、`chat/streamReply.ts`、`chat/sessionStore.ts`、
 * `chat/attachmentDelivery.ts`、`api/client.ts`、`api/anthropic.ts`、`api/openai.ts` 与 `api/gemini.ts`。
 * 核心约束：
 * 1. FIX-20：续写中途附件补传失败后点击 `retryUpload` 必须保留续写前缀、不重复首段并累计两段用量（普通首轮上传失败重试仍不携带前缀）；
 * 2. FIX-21：含 `?query` 查询参数的 Base URL 在 OpenAI / Anthropic（standard_proxy 与 deepseek_ext）/ Gemini 全部端点均通过 `URL` 拼接路径与合并查询串，且 `verifyApiKey` 拒绝非法 URL；
 * 3. FIX-22：续写流中途触发 `pagehide` 刷盘到 IndexedDB 时必须保留首段已结算 `usage`，且多段用量帧与正常收尾均幂等不重复累加；
 * 4. FIX-23：`request()` 强制覆盖 `redirect: 'error'`，拒绝调用方传入 `redirect: 'follow'` 或 `'manual'`；
 * 5. FIX-24：`prepareFiles` 在大历史对话下保持线性查找（零 `messages.find` $O(N^2)$ 循环），并完整保留新补传的 `serverId` 与续写 `prefix`。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { setImmediate as turn } from 'node:timers/promises'
import { attachment, conversation } from './fixtures.mjs'

globalThis.window = {
  setTimeout: () => 0,
  clearTimeout() {},
  addEventListener() {},
  removeEventListener() {},
}
globalThis.document = {
  visibilityState: 'hidden',
  addEventListener() {},
  removeEventListener() {},
}
globalThis.requestAnimationFrame = () => 0
globalThis.cancelAnimationFrame = () => {}

const { useSettings } = await import('../src/services/settings.ts')
const { useChatStore, continueReply, retryUpload } = await import('../src/services/chat/store.ts')
const { streamReply } = await import('../src/services/chat/streamReply.ts')
const { bindChatPersistence, sessionWrites } = await import('../src/services/chat/sessionStore.ts')
const { prepareFiles } = await import('../src/services/chat/attachmentDelivery.ts')
const { saveSession, loadSession } = await import('../src/services/chat/db.ts')
const { toSessionSummary } = await import('../src/services/chat/types.ts')
const {
  request,
  verifyApiKey,
  uploadFile,
  deleteFile,
  streamMessage,
} = await import('../src/services/api/client.ts')
const { resolveStandardAnthropicBaseUrl } = await import('../src/services/api/anthropic.ts')
const { resolveOpenAIEndpoint } = await import('../src/services/api/openai.ts')
const {
  resolveGeminiBaseUrl,
  resolveGeminiModelsUrl,
  resolveGeminiStreamUrl,
} = await import('../src/services/api/gemini.ts')
const { getActiveFileProviderScope, setOpenAIFileCapability } =
  await import('../src/services/api/openaiFiles.ts')

const activateOpenAI = (apiKey = 'fix-offline-key', apiBaseUrl = 'https://offline.invalid/v1') =>
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'openai',
    apiBaseUrl,
    apiKey,
    apiModel: 'deepseek-flash',
  })

async function waitFor(predicate, label = 'condition', attempts = 400) {
  for (let i = 0; i < attempts; i++) {
    if (predicate()) {
      return
    }
    await turn()
  }
  assert.fail('timed out waiting for ' + label)
}

function openAISSE(text, usage) {
  const chunks = [
    { choices: [{ delta: { content: text }, finish_reason: 'stop' }] },
    ...(usage ? [{ choices: [], usage }] : []),
  ]
  return new Response(
    chunks.map((chunk) => 'data: ' + JSON.stringify(chunk) + '\n\n').join('') + 'data: [DONE]\n\n',
    { headers: { 'Content-Type': 'text/event-stream' } }
  )
}

/** FIX-20：续写遇 503 补传失败后点击重试上传（含连续两次 503），须保持续写前缀、不重复正文并准确累计用量；首轮上传失败重试不误带前缀。 */
test('FIX-20 retryUpload preserves continuation prefix and usage while keeping first-turn retries prefix-free', async (t) => {
  activateOpenAI()
  const file = {
    ...attachment('fix20-pdf', 11),
    isImage: false,
    name: 'draft.pdf',
    mimeType: 'application/pdf',
  }
  const session = conversation('fix20-cont', 1, { file })
  const prev = session.messages.at(-1)
  Object.assign(prev, {
    status: 'stopped',
    stopReason: 'max_tokens',
    prefix: true,
    blocks: [{ type: 'text', text: 'PART_ONE' }],
    usage: { input_tokens: 700, output_tokens: 50 },
    model: 'deepseek-flash',
  })
  await saveSession(session, [
    { id: file.id, blob: new Blob(['%PDF sample'], { type: 'application/pdf' }) },
  ])
  useChatStore.setState({
    ready: true,
    activeId: session.id,
    sessions: [toSessionSummary(session)],
    sessionCache: { [session.id]: session },
  })

  let failCount = 2
  const wireBodies = []
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    if (String(url).includes('/files')) {
      if (failCount > 0) {
        failCount--
        return new Response('Temporary failure', { status: 503 })
      }
      return Response.json({
        id: 'file-fix20-ok',
        object: 'file',
        bytes: 11,
        created_at: 1700000000,
        purpose: 'user_data',
        filename: 'draft.pdf',
      })
    }
    if (!String(url).includes('/chat/completions')) {
      throw new Error('unexpected request: ' + String(url))
    }
    wireBodies.push(JSON.parse(init.body))
    return openAISSE('PART_TWO', { prompt_tokens: 100, completion_tokens: 10 })
  })

  const last = () => useChatStore.getState().sessionCache[session.id].messages.at(-1)

  // 第 1 次续写：附件补传 503
  continueReply(session.id, prev.id)
  await waitFor(() => last().status === 'error', 'first upload error')
  assert.equal(last().error?.kind, 'upload')
  assert.equal(last().error?.isContinuation, true)
  assert.deepEqual(last().usage, { input_tokens: 700, output_tokens: 50 })

  // 第 1 次 retryUpload：再次 503，必须仍保留续写标记与首段用量
  retryUpload(session.id, prev.id)
  await waitFor(
    () => !useChatStore.getState().streaming[session.id] && last().status === 'error',
    'second upload error'
  )
  assert.equal(last().error?.kind, 'upload')
  assert.equal(last().error?.isContinuation, true)
  assert.deepEqual(last().usage, { input_tokens: 700, output_tokens: 50 })

  // 第 2 次 retryUpload：补传成功并续写完成
  retryUpload(session.id, prev.id)
  await waitFor(() => last().status === 'done', 'continuation retry done')
  assert.equal(wireBodies.length, 1)
  assert.deepEqual(
    wireBodies[0].messages.map((m) => m.role),
    ['system', 'user', 'assistant']
  )
  assert.equal(wireBodies[0].messages.at(-1).content, 'PART_ONE')
  const fullText = last()
    .blocks.filter((b) => b.type === 'text')
    .map((b) => b.text)
    .join('')
  assert.equal(fullText, 'PART_ONEPART_TWO')
  assert.equal(fullText.split('PART_ONE').length - 1, 1)
  assert.equal(last().usage?.input_tokens, 800)
  assert.equal(last().usage?.output_tokens, 60)

  // 对照：普通首轮（非续写）上传 503 后 retryUpload 不得携带 assistant 前缀
  const normalFile = {
    ...attachment('fix20-first', 11),
    isImage: false,
    name: 'first.pdf',
    mimeType: 'application/pdf',
  }
  const normalSession = conversation('fix20-normal', 1, { file: normalFile })
  const normalReply = normalSession.messages.at(-1)
  Object.assign(normalReply, {
    status: 'pending',
    prefix: true,
    blocks: [],
    usage: undefined,
    model: 'deepseek-flash',
  })
  await saveSession(normalSession, [
    { id: normalFile.id, blob: new Blob(['%PDF first'], { type: 'application/pdf' }) },
  ])
  useChatStore.setState({
    ready: true,
    activeId: normalSession.id,
    sessions: [toSessionSummary(normalSession)],
    sessionCache: { [normalSession.id]: normalSession },
  })
  failCount = 1
  await streamReply(normalSession.id, normalReply, {
    history: [],
    question: normalSession.messages[0],
  })
  const firstFailed = useChatStore.getState().sessionCache[normalSession.id].messages.at(-1)
  assert.equal(firstFailed.status, 'error')
  assert.equal(firstFailed.error?.kind, 'upload')
  assert.equal(firstFailed.error?.isContinuation, undefined)

  retryUpload(normalSession.id, normalReply.id)
  await waitFor(
    () => useChatStore.getState().sessionCache[normalSession.id].messages.at(-1).status === 'done',
    'normal retry done'
  )
  assert.equal(wireBodies.length, 2)
  assert.deepEqual(
    wireBodies[1].messages.map((m) => m.role),
    ['system', 'user']
  )
  const normalDone = useChatStore.getState().sessionCache[normalSession.id].messages.at(-1)
  assert.equal(normalDone.usage?.input_tokens, 100)
  assert.equal(normalDone.usage?.output_tokens, 10)
})

/** FIX-21：带查询参数的 Base URL 在三大协议下均正确构造路径与查询串；`verifyApiKey` 拒绝畸形地址且不把 404 当合法地址放行。 */
test('FIX-21 URL resolvers and client endpoints preserve query parameters and reject malformed URLs', async (t) => {
  const proxyUrl = 'https://proxy.example/v1?token=abc'
  const gatewayUrl = 'https://gateway.example/anthropic/v1?x=1'

  // 1. 纯解析函数断言
  assert.equal(resolveOpenAIEndpoint(proxyUrl, 'models'), 'https://proxy.example/v1/models?token=abc')
  assert.equal(resolveOpenAIEndpoint(proxyUrl, 'files'), 'https://proxy.example/v1/files?token=abc')
  assert.equal(
    resolveOpenAIEndpoint(proxyUrl, 'chat/completions'),
    'https://proxy.example/v1/chat/completions?token=abc'
  )
  assert.equal(
    resolveOpenAIEndpoint('https://proxy.example?token=abc', 'models'),
    'https://proxy.example/v1/models?token=abc'
  )
  assert.equal(
    resolveOpenAIEndpoint('https://proxy.example/v1/chat/completions?token=abc', 'files'),
    'https://proxy.example/v1/files?token=abc'
  )

  assert.equal(resolveStandardAnthropicBaseUrl(proxyUrl), 'https://proxy.example/v1?token=abc')
  assert.equal(
    resolveStandardAnthropicBaseUrl('https://proxy.example?token=abc'),
    'https://proxy.example/v1?token=abc'
  )
  assert.equal(
    resolveStandardAnthropicBaseUrl('https://proxy.example/v1/messages?token=abc'),
    'https://proxy.example/v1?token=abc'
  )

  assert.equal(resolveGeminiBaseUrl(proxyUrl), 'https://proxy.example/v1?token=abc')
  assert.equal(
    resolveGeminiModelsUrl(proxyUrl),
    'https://proxy.example/v1/models?token=abc&pageSize=1'
  )
  assert.equal(
    resolveGeminiStreamUrl(proxyUrl, 'gemini-2.5-pro'),
    'https://proxy.example/v1/models/gemini-2.5-pro:streamGenerateContent?token=abc&alt=sse'
  )
  assert.equal(
    resolveGeminiModelsUrl(gatewayUrl),
    'https://gateway.example/anthropic/v1/models?x=1&pageSize=1'
  )
  assert.equal(
    resolveGeminiStreamUrl(gatewayUrl, 'gemini-2.5-flash'),
    'https://gateway.example/anthropic/v1/models/gemini-2.5-flash:streamGenerateContent?x=1&alt=sse'
  )

  // 2. 端到端通过 client.ts 发起 verifyApiKey / uploadFile / deleteFile / streamMessage 验证实际出网 URL
  const seen = []
  const allUrls = []
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    const rawUrl = String(url)
    allUrls.push(rawUrl)
    const parsed = new URL(rawUrl)
    // 后台余额轮询同样不得拼坏 query（绝不允许 ? 后再出现 /）
    assert.doesNotMatch(parsed.search, /\//)
    if (
      parsed.pathname.includes('/models') ||
      parsed.pathname.includes('/files') ||
      parsed.pathname.includes('/messages') ||
      parsed.pathname.includes('/chat/completions') ||
      parsed.pathname.includes(':streamGenerateContent')
    ) {
      seen.push(`${init.method} ${parsed.pathname}${parsed.search}`)
    }
    if (parsed.pathname.endsWith('/files')) {
      return Response.json({ id: 'file-q1' })
    }
    if (parsed.pathname.endsWith('/messages')) {
      return new Response('event: message_stop\ndata: {"type":"message_stop"}\n\n', {
        headers: { 'Content-Type': 'text/event-stream' },
      })
    }
    if (parsed.pathname.endsWith('/chat/completions')) {
      return openAISSE('ok')
    }
    if (parsed.pathname.includes(':streamGenerateContent')) {
      return new Response(
        'data: {"candidates":[{"content":{"parts":[{"text":"ok"}]},"finishReason":"STOP"}]}\n\n',
        { headers: { 'Content-Type': 'text/event-stream' } }
      )
    }
    return Response.json({ data: [] })
  })

  const chatBody = {
    model: 'test-model',
    system: '',
    messages: [{ role: 'user', content: 'hi' }],
    thinking: { type: 'disabled' },
  }
  const sampleFile = new File(['hello'], 'hello.txt')
  const signal = new AbortController().signal

  // OpenAI + ?token=abc
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'openai',
    apiBaseUrl: proxyUrl,
    apiKey: 'k1',
    apiModel: 'test-model',
  })
  await verifyApiKey('k1')
  await uploadFile('k1', sampleFile, 'user_data')
  await deleteFile('k1', 'file-q1')
  for await (const _ of streamMessage('k1', chatBody, signal)) {
    // consume stream
  }

  // Anthropic standard_proxy + ?token=abc
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'anthropic',
    apiBaseUrl: proxyUrl,
    apiKey: 'k2',
    apiModel: 'test-model',
  })
  await verifyApiKey('k2')
  await uploadFile('k2', sampleFile, null)
  await deleteFile('k2', 'file-q1')
  for await (const _ of streamMessage('k2', chatBody, signal)) {
    // consume stream
  }

  // Anthropic deepseek_ext + ?x=1
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'anthropic',
    apiBaseUrl: gatewayUrl,
    apiKey: 'k3',
    apiModel: 'test-model',
  })
  await verifyApiKey('k3')
  await uploadFile('k3', sampleFile, null)
  await deleteFile('k3', 'file-q1')
  for await (const _ of streamMessage('k3', chatBody, signal)) {
    // consume stream
  }

  // Gemini + ?token=abc
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'gemini',
    apiBaseUrl: proxyUrl,
    apiKey: 'k4',
    apiModel: 'gemini-2.5-pro',
  })
  await verifyApiKey('k4')
  for await (const _ of streamMessage('k4', { ...chatBody, model: 'gemini-2.5-pro' }, signal)) {
    // consume stream
  }

  assert.deepEqual(seen, [
    // OpenAI
    'GET /v1/models?token=abc',
    'POST /v1/files?token=abc',
    'DELETE /v1/files/file-q1?token=abc',
    'POST /v1/chat/completions?token=abc',
    // Anthropic standard_proxy
    'GET /v1/models?token=abc',
    'POST /v1/files?token=abc',
    'DELETE /v1/files/file-q1?token=abc',
    'POST /v1/messages?token=abc',
    // Anthropic deepseek_ext
    'GET /models?x=1',
    'POST /anthropic/v1/files?x=1',
    'DELETE /anthropic/v1/files/file-q1?x=1',
    'POST /anthropic/v1/messages?x=1',
    // Gemini
    'GET /v1/models?token=abc&pageSize=1',
    'POST /v1/models/gemini-2.5-pro:streamGenerateContent?token=abc&alt=sse',
  ])

  // 3. verifyApiKey 拒绝畸形 URL（绝不发网络请求）
  const beforeInvalidCount = seen.length
  for (const badUrl of [
    '',
    'not-a-url',
    'ftp://proxy.example/v1',
    'https://user:pass@proxy.example/v1',
    'https://proxy.example/v1#frag',
    'https://proxy.example/v1#',
    'https://proxy.example/v1\n/extra',
  ]) {
    await assert.rejects(
      verifyApiKey('k-valid', signal, {
        apiProtocol: 'openai',
        apiBaseUrl: badUrl,
        apiModel: 'test-model',
      }),
      (error) => error.kind === 'protocol' && error.localMessage?.key === 'apiBaseUrlInvalid'
    )
  }
  assert.equal(seen.length, beforeInvalidCount)
})

/** FIX-22：续写流中途触发 `pagehide` 落盘保留首段用量，收到分段用量帧及正常完成时不重复累加。 */
test('FIX-22 continuation retains baseUsage across mid-stream pagehide and merges new usage idempotently', async (t) => {
  const listeners = {}
  const origAdd = window.addEventListener
  const origRemove = window.removeEventListener
  window.addEventListener = (event, fn) => {
    listeners[event] = fn
  }
  window.removeEventListener = (event) => {
    delete listeners[event]
  }
  const unbind = bindChatPersistence()
  t.after(() => {
    unbind()
    window.addEventListener = origAdd
    window.removeEventListener = origRemove
  })

  // 1. OpenAI 续写中途（尚无第二段 usage）触发 pagehide -> IndexedDB 须保留 700 / 50
  activateOpenAI()
  const s = conversation('fix22-pagehide', 1)
  const prev = s.messages.at(-1)
  Object.assign(prev, {
    status: 'stopped',
    stopReason: 'max_tokens',
    prefix: true,
    blocks: [{ type: 'text', text: 'PART_ONE' }],
    usage: { input_tokens: 700, output_tokens: 50 },
    model: 'deepseek-flash',
  })
  await saveSession(s)
  useChatStore.setState({
    ready: true,
    activeId: s.id,
    sessions: [toSessionSummary(s)],
    sessionCache: { [s.id]: s },
  })
  let streamCtrl
  t.mock.method(globalThis, 'fetch', async () =>
    new Response(
      new ReadableStream({
        start(ctrl) {
          streamCtrl = ctrl
          ctrl.enqueue(
            new TextEncoder().encode(
              'data: {"choices":[{"delta":{"content":"PART_TWO"}}]}\n\n'
            )
          )
        },
      }),
      { headers: { 'Content-Type': 'text/event-stream' } }
    )
  )

  const last = () => useChatStore.getState().sessionCache[s.id].messages.at(-1)
  continueReply(s.id, prev.id)
  await waitFor(() => last().blocks.some((b) => b.text === 'PART_TWO'), 'part two chunk')
  listeners.pagehide()
  await sessionWrites.waitForWrites()
  const savedMid = (await loadSession(s.id)).messages.at(-1)
  assert.deepEqual(savedMid.usage, { input_tokens: 700, output_tokens: 50 })

  // 接着送入完整尾帧 usage + [DONE]，验证正常完成时只累加一次（800 / 60）
  streamCtrl.enqueue(
    new TextEncoder().encode(
      'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n' +
        'data: {"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":10}}\n\n' +
        'data: [DONE]\n\n'
    )
  )
  streamCtrl.close()
  await waitFor(() => !useChatStore.getState().streaming[s.id], 'stream done')
  await sessionWrites.waitForWrites()
  const savedDone = (await loadSession(s.id)).messages.at(-1)
  assert.equal(savedDone.status, 'done')
  assert.equal(savedDone.usage?.input_tokens, 800)
  assert.equal(savedDone.usage?.output_tokens, 60)
  assert.equal(savedDone.usage?.lastRequest?.input_tokens, 100)
  assert.equal(savedDone.usage?.lastRequest?.output_tokens, 10)

  // 2. Anthropic 续写收到 message_start 与 message_delta 两帧增量用量，验证中途与收尾均不重复叠加
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'anthropic',
    apiBaseUrl: 'https://offline.invalid/anthropic/v1',
    apiKey: 'fix22-anth-key',
    apiModel: 'deepseek-flash',
  })
  const sAnth = conversation('fix22-anthropic', 1)
  const prevAnth = sAnth.messages.at(-1)
  Object.assign(prevAnth, {
    status: 'stopped',
    stopReason: 'max_tokens',
    prefix: true,
    blocks: [{ type: 'text', text: 'FIRST' }],
    usage: {
      input_tokens: 500,
      cache_creation_input_tokens: 0,
      cache_read_input_tokens: 0,
      output_tokens: 40,
    },
    model: 'deepseek-flash',
  })
  await saveSession(sAnth)
  useChatStore.setState({
    ready: true,
    activeId: sAnth.id,
    sessions: [toSessionSummary(sAnth)],
    sessionCache: { [sAnth.id]: sAnth },
  })
  let anthCtrl
  globalThis.fetch.mock.mockImplementation(async () =>
    new Response(
      new ReadableStream({
        start(ctrl) {
          anthCtrl = ctrl
          ctrl.enqueue(
            new TextEncoder().encode(
              'data: {"type":"message_start","message":{"id":"m1","usage":{"input_tokens":120,"output_tokens":2}}}\n\n' +
                'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"SECOND"}}\n\n'
            )
          )
        },
      }),
      { headers: { 'Content-Type': 'text/event-stream' } }
    )
  )
  const lastAnth = () => useChatStore.getState().sessionCache[sAnth.id].messages.at(-1)
  continueReply(sAnth.id, prevAnth.id)
  await waitFor(() => lastAnth().blocks.some((b) => b.text === 'SECOND'), 'anthropic chunk')
  listeners.pagehide()
  await sessionWrites.waitForWrites()
  const anthMid = (await loadSession(sAnth.id)).messages.at(-1)
  assert.equal(anthMid.usage?.input_tokens, 620)
  assert.equal(anthMid.usage?.output_tokens, 42)

  anthCtrl.enqueue(
    new TextEncoder().encode(
      'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":15}}\n\n' +
        'data: {"type":"message_stop"}\n\n'
    )
  )
  anthCtrl.close()
  await waitFor(() => !useChatStore.getState().streaming[sAnth.id], 'anthropic done')
  await sessionWrites.waitForWrites()
  const anthDone = (await loadSession(sAnth.id)).messages.at(-1)
  assert.equal(anthDone.status, 'done')
  assert.equal(anthDone.usage?.input_tokens, 620)
  assert.equal(anthDone.usage?.output_tokens, 55)
  assert.equal(anthDone.usage?.lastRequest?.input_tokens, 120)
  assert.equal(anthDone.usage?.lastRequest?.output_tokens, 15)
})

/** FIX-23：`request()` 强制将 `redirect` 锁死为 `'error'`，即使调用方显式传入 `redirect: 'follow'` 或 `'manual'`。 */
test('FIX-23 request() enforces redirect: error even when caller init passes another redirect mode', async (t) => {
  const observedRedirects = []
  t.mock.method(globalThis, 'fetch', async (_url, init) => {
    observedRedirects.push(init.redirect)
    return Response.json({ ok: true })
  })
  await request('https://offline.invalid/v1/models', { method: 'GET', redirect: 'follow' })
  await request('https://offline.invalid/v1/models', { method: 'GET', redirect: 'manual' })
  assert.deepEqual(observedRedirects, ['error', 'error'])
})

/** FIX-24：`prepareFiles` 消除 O(N^2) `messages.find` 查找，大历史（含无上传与有上传两种路径）均保持线性且保留 fileId 与续写前缀。 */
test('FIX-24 prepareFiles avoids O(N^2) messages.find scans and preserves serverId and prefix', async (t) => {
  activateOpenAI()
  t.mock.method(globalThis, 'fetch', async (url) => {
    if (String(url).includes('/files')) {
      return Response.json({
        id: 'file-fix24-new',
        object: 'file',
        bytes: 8,
        created_at: 1700000000,
        purpose: 'user_data',
        filename: 'doc.pdf',
      })
    }
    throw new Error('unexpected network call: ' + String(url))
  })

  // 1. 纯文本 2,000 条历史 + OpenAI unknown 能力分支：0 次 messages.find 比较，prefix 原样保留
  const large = conversation('fix24-large', 1001)
  useChatStore.setState({
    ready: true,
    activeId: large.id,
    sessions: [toSessionSummary(large)],
    sessionCache: { [large.id]: large },
  })
  const history = large.messages.slice(0, -2)
  const question = large.messages.at(-2)
  const prefix = large.messages.at(-1)
  let comparisons = 0
  const origFind = large.messages.find
  Object.defineProperty(large.messages, 'find', {
    configurable: true,
    value(pred, that) {
      return origFind.call(this, (...args) => {
        comparisons++
        return pred.apply(that, args)
      })
    },
  })
  let result
  try {
    result = await prepareFiles(
      large.id,
      { history, question, prefix },
      new AbortController().signal,
      getActiveFileProviderScope()
    )
  } finally {
    delete large.messages.find
  }
  assert.equal(comparisons, 0)
  assert.equal(result.history.length, 2000)
  assert.equal(result.prefix, prefix)

  // 2. 带附件上传（serverIds.size > 0）且走完主路径（capability = deepseek-flat）：仍为 0 次 messages.find，且新 serverId 与 prefix 均完整保留
  setOpenAIFileCapability('deepseek-flat')
  const doc = {
    ...attachment('fix24-doc', 8),
    isImage: false,
    name: 'doc.pdf',
    mimeType: 'application/pdf',
  }
  const withUpload = conversation('fix24-upload', 201)
  withUpload.messages.at(-2).files = [doc]
  await saveSession(withUpload, [
    { id: doc.id, blob: new Blob(['%PDF-doc'], { type: 'application/pdf' }) },
  ])
  useChatStore.setState({
    ready: true,
    activeId: withUpload.id,
    sessions: [toSessionSummary(withUpload)],
    sessionCache: { [withUpload.id]: withUpload },
  })
  let uploadComparisons = 0
  const uploadPrefix = withUpload.messages.at(-1)
  const origProtoFind = Array.prototype.find
  // 监控该会话（含 saveServerIds 替换后的新数组）messages 上的 find 调用
  Array.prototype.find = function (pred, that) {
    if (this === useChatStore.getState().sessionCache[withUpload.id]?.messages) {
      return origProtoFind.call(this, (...args) => {
        uploadComparisons++
        return pred.apply(that, args)
      })
    }
    return origProtoFind.call(this, pred, that)
  }
  let uploadedResult
  try {
    uploadedResult = await prepareFiles(
      withUpload.id,
      {
        history: withUpload.messages.slice(0, -2),
        question: withUpload.messages.at(-2),
        prefix: uploadPrefix,
      },
      new AbortController().signal,
      getActiveFileProviderScope()
    )
  } finally {
    Array.prototype.find = origProtoFind
  }
  assert.equal(uploadComparisons, 0)
  assert.equal(uploadedResult.question.files[0].serverId, 'file-fix24-new')
  assert.equal(uploadedResult.prefix, uploadPrefix)
})
