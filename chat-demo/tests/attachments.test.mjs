/**
 * 模块职责：多模态图片与文档附件校验、RankAI 尺寸策略、跨账号 `serverId` 作用域与过期自动重传、内联降级草稿保护及流中断一致性测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`，覆盖 `attachments.ts`、`openaiFiles.ts`、`openai.ts`、`client.ts`、
 * `reply.ts`、`compaction.ts`、`requestFiles.ts`、`store.ts`、`drafts.ts`、`settings.ts` 与 `db.ts`。
 * 核心约束：
 * 1. 仅已完成（`done`）或用户手动停止（`stopped`）且非拒答、非模板、非空白的历史轮次才可携带附件进入上下文回放；
 * 2. RankAI 50 MiB 文档配额与 `/files` 20 MiB 归一化图片上限仅精确匹配官方 HTTPS 域名或内置免费通道，`serverId` 严格绑定账号作用域与 `expires_at`；
 * 3. 发送前预检（内联二进制/NUL/超限/原件丢失）失败必须保留用户草稿与附件且零生成请求发出；
 * 4. 410/400 过期 `file_id` 自动恢复仅重传当前请求实际发送且精确命中的引用（绝不对 413 盲目重传），切换激活凭证立即中止在途流且切回不可复活。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { attachment, conversation, memory } from './fixtures.mjs'

const { getActiveSecret, useSettings } = await import('../src/services/settings.ts')
const { validateFiles, getUploadPurpose, fileExpiry, uploadAttachment, useUploads } =
  await import('../src/services/attachments.ts')
const { getActiveFileProviderScope, isServerIdUsableForCurrentScope, setOpenAIFileCapability } =
  await import('../src/services/api/openaiFiles.ts')
const { buildOpenAIChatBody } = await import('../src/services/api/openai.ts')
const { ApiError } = await import('../src/services/api/client.ts')
const { getContextRounds } = await import('../src/services/chat/reply.ts')
const { projectContextItems } = await import('../src/services/chat/compaction.ts')
const { resolveBadHistoryImageIds, invalidatedFileIds, assertCurrentFileBlocks } =
  await import('../src/services/chat/requestFiles.ts')
const { buildOpenAIRequestMessages, buildGeminiRequestMessages, sendMessage, useChatStore } =
  await import('../src/services/chat/store.ts')
const { getDraft, setDraftText, addDraftFiles, clearAllDrafts } =
  await import('../src/services/chat/drafts.ts')
const { saveFiles, loadSession, loadSessionSummaries, loadFile } =
  await import('../src/services/chat/db.ts')

globalThis.window = { setTimeout: () => 0, clearTimeout() {} }
const rankai = 'https://api.rankai.rankchord.com/v1'
const MiB = 1024 * 1024
const fakeFile = (name, size) => ({ name, size, type: '' })
const settings = (base = rankai, apiKey = 'synthetic') =>
  useSettings.setState({ authMode: 'api-key', apiProtocol: 'openai', apiBaseUrl: base, apiKey })
const signal = new AbortController().signal
const question = (...files) => ({
  history: [],
  question: { id: 'q', role: 'user', content: 'question', files, createdAt: 1 },
})

/** 验证仅 `done` 与 `stopped` 状态的有效回复轮次才重放对应提问与附件（过滤拒答、模板、错误与空文本）。 */
test('W4 only usable completed or stopped replies replay the question and its files', () => {
  for (const status of ['done', 'stopped', 'refusal', 'template', 'error', 'empty', 'blank']) {
    const history = conversation('history', 678).messages
    const reply = history.at(-1)
    if (status === 'refusal') reply.stopReason = 'refusal'
    else if (status === 'template') reply.blocks[0].isTemplate = true
    else if (status === 'empty') reply.blocks = []
    else if (status === 'blank') reply.blocks[0].text = '   '
    else reply.status = status
    assert.equal(getContextRounds(history).length, ['done', 'stopped'].includes(status) ? 678 : 677)
  }
})

/** 验证服务端报错指示的历史坏图索引精确定位内容块，绝不误删当前轮提问图片或猜测偏移。 */
test('W5 exact content block only. Never infer an offset, exclude the current question, or exclude its ID', () => {
  const images = (...ids) => ({
    role: 'user',
    content: ids.map((file_id) => ({ type: 'image', source: { type: 'file', file_id } })),
  })
  const messages = [images('a', 'b', 'c'), { role: 'assistant', content: [] }, images('last')]
  assert.deepEqual(resolveBadHistoryImageIds(messages, 0, 1).ids, ['b'])
  assert.deepEqual(resolveBadHistoryImageIds(messages, 0, 8).ids, [])
  assert.equal(resolveBadHistoryImageIds(messages, 2, 0).isCurrentTurn, true)
  messages[0].content.unshift({ type: 'text', text: 'text' })
  assert.deepEqual(resolveBadHistoryImageIds(messages, 0, 0).ids, [])
  messages[2] = images('a')
  assert.equal(resolveBadHistoryImageIds(messages, 0, 1).isCurrentTurn, true)
  const reminder = { role: 'latest_reminder', content: 'meta' }
  const withReminders = [reminder, reminder, ...messages]
  assert.deepEqual(resolveBadHistoryImageIds(withReminders, 0, 2).ids, [])
  assert.deepEqual(resolveBadHistoryImageIds(withReminders, 2, 2).ids, ['b'])
})

/** 验证 RankAI 50 MiB 文档策略与上传 purpose 仅对精确 HTTPS 官方主机及内置免费模式生效。 */
test('RankAI 50 MiB policy only matches the HTTPS host and built-in free channel', () => {
  settings()
  for (const name of ['a.txt', 'a.xlsx', 'a.pdf', 'a.docx']) {
    for (const size of [32 * MiB + 1, 50 * MiB])
      assert.equal(validateFiles([fakeFile(name, size)], 0), null)
    assert.equal(validateFiles([fakeFile(name, 50 * MiB + 1)], 0).params.size, 50)
  }
  assert.equal(getUploadPurpose('a.txt', false), 'user_data')
  assert.equal(getUploadPurpose('a.pdf', false), 'rich_layout_recognition')
  assert.equal(validateFiles([fakeFile('a.png', 64 * MiB)], 0), null)
  assert.equal(validateFiles([fakeFile('a.png', 64 * MiB + 1)], 0).params.size, 64)
  assert.equal(validateFiles([fakeFile('a.pdf', 1)], 50).key, 'uploadMaxFiles')
  for (const url of [
    'http://api.rankai.rankchord.com/v1',
    'https://api.rankai.rankchord.com.evil.invalid',
    'https://sandbox.rankai.rankchord.com',
    'https://api.rankai.rankchord.com:8443',
    'https://api.rankai.rankchord.com@elsewhere.invalid',
  ]) {
    settings(url)
    assert.equal(validateFiles([fakeFile('a.txt', 32 * MiB + 1)], 0).params.size, 32)
    assert.equal(validateFiles([fakeFile('a.pdf', 55 * MiB)], 0), null)
  }
  useSettings.setState({
    authMode: 'rankai-free',
    rcAccessToken: 'test',
    rcUser: { id: 123 },
    rcRankaiApiKey: 'test',
  })
  assert.equal(validateFiles([fakeFile('a.txt', 50 * MiB)], 0), null)
  assert.equal(validateFiles([fakeFile('a.pdf', 50 * MiB + 1)], 0).params.size, 50)
})

/** 验证 RankAI `/files` 将压缩后图片限制在 20 MiB 以内，同时允许超 20 MiB 的大图经 Canvas 缩图后合规上传。 */
test('RankAI /files caps the normalized image at 20 MiB while allowing larger originals to shrink', async (t) => {
  settings()
  const limit = 20 * MiB
  const source = new Blob(['GIF89a', new Uint8Array(limit - 5)], { type: 'image/gif' })
  const gif = (size) => new File([source.slice(0, size)], 'large.gif', { type: 'image/gif' })
  const sizes = []
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    assert.ok(String(url).endsWith('/files'))
    sizes.push(init.body.get('file').size)
    return Response.json({ id: 'file-ok' })
  })
  const send = (file, id) => uploadAttachment(getActiveSecret(), id, file, file.name, true)
  const oversize = (error) =>
    error.status === 413 && error.localMessage.key === 'uploadMaxMBSize' && error.localMessage.params.size === 20
  assert.equal(validateFiles([gif(limit + 1)], 0), null)
  await send(gif(limit - 1), 'below')
  await send(gif(limit), 'at')
  await assert.rejects(send(gif(limit + 1), 'above'), oversize)
  assert.deepEqual(sizes, [limit - 1, limit])
  settings('https://other.invalid')
  await send(gif(limit + 1), 'third-party')
  useSettings.setState({
    authMode: 'rankai-free', rcAccessToken: 'test', rcUser: { id: 123 }, rcRankaiApiKey: 'test',
  })
  await assert.rejects(send(gif(limit + 1), 'free-above'), oversize)
  const globals = { document: globalThis.document, Image: globalThis.Image }
  t.after(() => Object.assign(globalThis, globals))
  globalThis.Image = class {
    naturalWidth = 5000
    naturalHeight = 4000
    set src(_) { this.onload() }
  }
  let converted = new Blob(['jpeg'])
  globalThis.document = {
    createElement: () => ({
      getContext: () => ({ drawImage() {} }),
      toBlob: (ready) => ready(converted),
    }),
  }
  await send(gif(limit + 1), 'shrunk')
  converted = source
  await assert.rejects(send(gif(100), 'grew'), oversize)
  assert.deepEqual(sizes, [limit - 1, limit, limit + 1, 4])
})

/** 验证服务端 `expires_at` 时间戳解析、`serverId` 账号作用域隔离与过期失效判定。 */
test('server timestamps are scoped to the upload account and only referenced until expiry', async () => {
  settings()
  const when = 2000000000
  assert.equal(fileExpiry(when), when * 1000)
  assert.equal(fileExpiry(new Date(when * 1000).toISOString()), when * 1000)
  assert.equal(fileExpiry('unknown'), undefined)
  const scope = getActiveFileProviderScope()
  assert.equal(isServerIdUsableForCurrentScope('file-rk-x', scope, Date.now() - 1), false)
  assert.equal(isServerIdUsableForCurrentScope('file-rk-x', scope, Date.now() + 5000), true)
  settings(rankai, 'other-key')
  assert.equal(isServerIdUsableForCurrentScope('file-rk-x', scope), false)
  let calls = 0
  globalThis.fetch = async (url) => {
    if (!String(url).endsWith('/files')) throw new Error('offline')
    calls++
    return Response.json({ id: 'file-rk-current', expires_at: when })
  }
  await assert.rejects(
    uploadAttachment('other-key', 'big', { size: 50 * MiB + 1 }, 'big.pdf', false),
    /50/
  )
  assert.equal(calls, 0)
  await uploadAttachment('other-key', 'small', new Blob(['abc']), 'small.pdf', false)
  assert.equal(useUploads.getState().tasks.small.expiresAt, when * 1000)
  assert.equal(calls, 1)
})

/** 验证当前轮内联媒体缺失或超预算时明确报错拒绝发送，防止附件静默丢失。 */
test('current inline media cannot silently disappear. File blocks remain available on the supported path', async () => {
  settings()
  const file = {
    ...attachment('large', 20 * MiB + 1),
    serverId: 'file-rk-current',
    serverIdScope: getActiveFileProviderScope(),
  }
  await saveFiles([
    { id: file.id, blob: new Blob([new Uint8Array(file.size)], { type: 'image/png' }) },
  ])
  const request = question(file)
  const { messages } = await buildOpenAIRequestMessages('session', request, signal, 16)
  const wire = buildOpenAIChatBody({ system: '', model: 'sample', messages })
  assert.equal(wire.messages.at(-1).content[0].file_id, file.serverId)
  await assert.rejects(
    buildOpenAIRequestMessages('session', request, signal, 16, undefined, {
      forceInlineImages: true,
    }),
    (error) => error.localMessage.key === 'attachmentImageUnavailable'
  )
  await assert.rejects(
    buildOpenAIRequestMessages('session', request, signal, 0),
    (error) => error.localMessage.key === 'attachmentBudgetExceeded'
  )
  const missing = question(attachment('missing'))
  await assert.rejects(buildGeminiRequestMessages('session', missing, signal, 16), /q.png/)
  await assert.rejects(buildOpenAIRequestMessages('session', missing, signal, 16), /q.png/)
  assert.throws(
    () => assertCurrentFileBlocks([{ role: 'user', content: 'text-only' }], [file]),
    /q.png/
  )
})

/** 验证不支持 `/files` 时的文本内联降级逐一校验 NUL 字节与 200 KiB 体积上限。 */
test('inline text and binary fallback validate each actual file even with a nonempty question', async () => {
  settings()
  const file = { ...attachment('txt'), name: 'sample.txt', mimeType: 'text/plain', isImage: false }
  const request = question(file)
  await saveFiles([{ id: 'txt', blob: new Blob(['abc']) }])
  const accepted = await buildOpenAIRequestMessages('s', request, signal, 16)
  assert.match(accepted.messages[0].content, /abc/)
  await saveFiles([{ id: 'txt', blob: new Blob(['a\0b']) }])
  await assert.rejects(buildOpenAIRequestMessages('s', request, signal, 16), /sample.txt/)
  await saveFiles([{ id: 'txt', blob: new Blob([new Uint8Array(200 * 1024 + 1)]) }])
  await assert.rejects(buildOpenAIRequestMessages('s', request, signal, 16), /sample.txt/)
})

/** 验证发送预检失败时保留输入框草稿文本与原始 File 对象，且不向 `/chat/completions` 发起任何网络请求。 */
test('failed preflight keeps the file and draft and sends no generation request', async () => {
  settings()
  setOpenAIFileCapability('unsupported')
  useChatStore.setState({ ready: true })
  setDraftText(null, 'unsent')
  let calls = 0
  globalThis.fetch = async (url) => {
    if (String(url).includes('/chat/completions')) calls++
    throw new Error('unexpected')
  }
  const file = new File(['a\0b'], 'broken.txt', { type: 'text/plain' })
  assert.equal(addDraftFiles(null, [file], 'synthetic'), null)
  assert.equal(sendMessage(null), true)
  const id = useChatStore.getState().activeId
  await new Promise((resolve) => {
    if (!useChatStore.getState().streaming[id]) return resolve()
    const stop = useChatStore.subscribe((state) => {
      if (!state.streaming[id]) {
        stop()
        resolve()
      }
    })
  })
  assert.equal(calls, 0)
  assert.equal(getDraft(null).text, 'unsent')
  assert.equal(getDraft(null).attachments[0].file, file)
  assert.equal(getDraft(id).text, '', '临时会话键下不得残留不可达的恢复草稿')
  assert.equal(getDraft(id).attachments.length, 0)
  // 新对话首轮附件预检失败：草稿回到该会话输入框，0 消息幽灵会话被撤销且不残留在目录或详情缓存中。
  assert.equal(useChatStore.getState().sessionCache[id], undefined)
  assert.equal(useChatStore.getState().sessions.some((item) => item.id === id), false)
  assert.equal(useChatStore.getState().activeId, null)
  const attachmentId = getDraft(null).attachments[0].id
  assert.equal(await loadSession(id), undefined)
  assert.equal((await loadSessionSummaries()).some((item) => item.id === id), false)
  assert.equal(await loadFile(attachmentId), undefined)
  clearAllDrafts()
})

/** 验证过期 `file_id` 解析仅与已发送块求交集，并在 413 Payload Too Large 时禁止重传。 */
test('expired ID recovery considers only sent blocks, with exact named intersections and no 413 reupload', () => {
  const sent = [
    {
      role: 'user',
      content: [
        { type: 'file', file_id: 'file-rk-a' },
        { type: 'document', source: { type: 'file', file_id: 'file-api-b' } },
        { type: 'image_url', image_url: { url: 'data:image/png;base64,AA==' } },
      ],
    },
  ]
  const invalid = (message, status = 400) => [
    ...invalidatedFileIds(sent, new ApiError('http', message, status)),
  ]
  assert.deepEqual(invalid('invalid file_id'), ['file-rk-a', 'file-api-b'])
  assert.deepEqual(invalid('invalid file_id file-api-b'), ['file-api-b'])
  assert.deepEqual(invalid('file_id file-rk-a expired', 410), ['file-rk-a'])
  assert.deepEqual(invalid('invalid file_id file-rk-elsewhere'), [])
  assert.deepEqual(invalid('invalid file_id', 413), [])
})

/** 验证压缩摘要携带附件按文件 ID 引用去重（而非仅按名称与大小），避免与未压缩轮或当前轮重复发送。 */
test('summary attachments deduplicate by reference, never by name and size alone', () => {
  const first = attachment('a')
  const second = attachment('b')
  const { messages } = conversation('carry', 12, { file: first })
  messages[2].files = [second]
  const projected = (current) =>
    projectContextItems(messages, [memory(1, 5)], current)[0].carriedFiles?.map((f) => f.id) ?? []
  assert.deepEqual(projected([]), ['a', 'b'])
  messages.at(-2).files = [second]
  assert.deepEqual(projected([]), ['a'])
  assert.deepEqual(projected([first]), [])
})

/** 订阅等待指定会话退出流式生成态。 */
const waitForReply = async (id) => {
  if (!useChatStore.getState().streaming[id]) return
  await new Promise((resolve) => {
    const stop = useChatStore.subscribe((state) => {
      if (!state.streaming[id]) {
        stop()
        resolve()
      }
    })
  })
}

/** 验证经历两次历史图片数量裁剪重试后再遇单个命名 `file_id` 410 过期时，仅精确重传该过期文档且不触碰正常及拒答轮文件。 */
test('after two format retries, one named expired reference is reuploaded while sibling and refused files stay untouched', async () => {
  settings()
  setOpenAIFileCapability('deepseek-flat')
  globalThis.document = { visibilityState: 'hidden' }
  const session = conversation('retry-files', 3)
  const scope = getActiveFileProviderScope()
  const documents = ['expired', 'good', 'refused'].map((id) => ({
    id,
    name: id + '.pdf',
    size: 3,
    mimeType: 'application/pdf',
    isImage: false,
    serverId: 'file-rk-' + id,
    serverIdScope: scope,
  }))
  for (let i = 0; i < documents.length; i++) session.messages[i * 2].files = [documents[i]]
  const images = [1, 2, 3].map((n) => ({
    ...attachment('historical-' + n),
    serverId: 'file-rk-photo-' + n,
    serverIdScope: scope,
  }))
  session.messages[0].files.push(...images)
  session.messages.at(-1).stopReason = 'refusal'
  await saveFiles(documents.map((file) => ({ id: file.id, blob: new Blob(['abc']) })))
  useChatStore.setState({
    ready: true,
    activeId: session.id,
    sessions: [session],
    sessionCache: { [session.id]: session },
  })
  const uploads = []
  const payloads = []
  globalThis.fetch = async (url, options) => {
    if (String(url).endsWith('/files')) {
      uploads.push(options.body.get('file').name)
      return Response.json({ id: 'file-rk-renewed' })
    }
    if (!String(url).includes('/chat/completions')) throw new Error('offline')
    payloads.push(JSON.stringify(JSON.parse(options.body).messages))
    if (payloads.length < 3) {
      return Response.json(
        { error: { message: 'Too many images: max ' + (3 - payloads.length) + ' images' } },
        { status: 400 }
      )
    }
    if (payloads.length === 3) {
      return Response.json(
        { error: { message: 'file_id file-rk-expired expired' } },
        { status: 410 }
      )
    }
    return new Response(
      'data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n',
      { headers: { 'Content-Type': 'text/event-stream' } }
    )
  }
  setDraftText(session.id, 'question')
  assert.equal(sendMessage(session.id), true)
  await waitForReply(session.id)
  assert.equal(payloads.length, 4)
  assert.deepEqual(payloads.map((body) => body.match(/file-rk-photo-/g)?.length), [3, 2, 1, 1])
  assert.deepEqual(uploads, ['expired.pdf'])
  assert.match(payloads[0], /file-rk-expired/)
  assert.match(payloads[3], /file-rk-renewed/)
  assert.doesNotMatch(payloads[3], /file-rk-expired/)
  for (const body of payloads) {
    assert.match(body, /file-rk-good/)
    assert.doesNotMatch(body, /file-rk-refused/)
  }
  const reply = useChatStore.getState().sessionCache[session.id].messages.at(-1)
  assert.equal(reply.status, 'done', JSON.stringify(reply.error))
})

/** 验证切换当前 API 密钥立即 abort 在途流式请求并置为 `stopped`，即使迅速切回原密钥也不会采纳迟到响应。 */
test('switching active credentials cancels a pending stream and switching back cannot revive it', async (t) => {
  settings('https://offline.invalid/v1', 'fixture-a')
  globalThis.document = { visibilityState: 'hidden' }
  const session = conversation('owner-change', 1)
  useChatStore.setState({ ready: true, activeId: session.id, sessions: [session], sessionCache: { [session.id]: session } })
  const pending = Promise.withResolvers()
  const received = Promise.withResolvers()
  let calls = 0
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    if (!String(url).endsWith('/chat/completions')) return Response.json({}, { status: 404 })
    calls++
    received.resolve(options.signal)
    return pending.promise
  })
  setDraftText(session.id, 'hello')
  assert.equal(sendMessage(session.id), true)
  const signal = await received.promise
  useSettings.setState({ rcGeneration: useSettings.getState().rcGeneration + 1 })
  assert.equal(signal.aborted, false)
  useSettings.setState({ apiKey: 'fixture-b' })
  useSettings.setState({ apiKey: 'fixture-a' })
  assert.equal(signal.aborted, true)
  pending.resolve(new Response(
    'data: {"choices":[{"delta":{"content":"stale"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n',
    { headers: { 'Content-Type': 'text/event-stream' } }
  ))
  await waitForReply(session.id)
  const reply = useChatStore.getState().sessionCache[session.id].messages.at(-1)
  assert.equal(reply.status, 'stopped')
  assert.deepEqual(reply.blocks, [])
  assert.equal(calls, 1)
})

/** 验证未收到终止原因与 `[DONE]` 提前断开的半截流标记为 `error`，不会计入下一轮上下文重放。 */
test('stream ending after partial content cannot become a completed turn or trigger a replay', async () => {
  settings()
  globalThis.document = { visibilityState: 'hidden' }
  const session = conversation('incomplete-reply', 1)
  useChatStore.setState({
    ready: true,
    activeId: session.id,
    sessions: [session],
    sessionCache: { [session.id]: session },
  })
  let calls = 0
  globalThis.fetch = async (url) => {
    if (!String(url).includes('/chat/completions')) throw new Error('offline')
    calls++
    return new Response(
      'data: {"choices":[{"delta":{"content":"half"},"finish_reason":null}]}\n\n',
      { headers: { 'Content-Type': 'text/event-stream' } }
    )
  }
  setDraftText(session.id, 'question')
  assert.equal(sendMessage(session.id), true)
  await waitForReply(session.id)
  const messages = useChatStore.getState().sessionCache[session.id].messages
  assert.equal(calls, 1)
  assert.equal(messages.at(-1).status, 'error')
  assert.equal(messages.at(-1).blocks.at(-1).text, 'half')
  assert.equal(getContextRounds(messages).length, 1)
})

/** 验证 `size: 0` 的未校验历史文档不能绕过压缩携带预算，且在本地原件存在时可自动读取并回填真实字节大小。 */
test('unverified sizes cannot bypass compressed document budgets. Local originals can recover their size', async () => {
  settings()
  setOpenAIFileCapability('deepseek-flat')
  globalThis.document = { visibilityState: 'hidden' }
  const file = {
    id: 'unknown-bytes',
    name: 'document.txt',
    size: 0,
    isImage: false,
    mimeType: 'text/plain',
    serverId: 'file-rk-verified',
    serverIdScope: getActiveFileProviderScope(),
  }
  const session = conversation('recover-size', 8, { file })
  session.compactions = [memory(1, 4)]
  assert.equal(
    projectContextItems(session.messages, session.compactions)[0].carriedFiles?.length ?? 0,
    0
  )
  await saveFiles([{ id: file.id, blob: new Blob(['abc']) }])
  useChatStore.setState({
    ready: true,
    activeId: session.id,
    sessions: [session],
    sessionCache: { [session.id]: session },
  })
  let sent
  globalThis.fetch = async (url, options) => {
    if (!String(url).includes('/chat/completions')) throw new Error('offline')
    sent = JSON.stringify(JSON.parse(options.body).messages)
    return new Response(
      'data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n',
      { headers: { 'Content-Type': 'text/event-stream' } }
    )
  }
  setDraftText(session.id, 'new question')
  assert.equal(sendMessage(session.id), true)
  await waitForReply(session.id)
  assert.match(sent, /file-rk-verified/)
  assert.equal(useChatStore.getState().sessionCache[session.id].messages[0].files[0].size, 3)
})
