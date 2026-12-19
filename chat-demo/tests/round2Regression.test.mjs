/**
 * 模块职责：第二轮深挖缺陷的 Web 离线回归测试套件，覆盖跨标签页鉴权模式同步、纯规则旧摘要去重与标准 Anthropic 代理超预算附件投递。
 * 调用链与依赖：依赖 `fixtures.mjs` 内存存储与离线网络沙盒，测试 `settings.ts`、`compaction.ts`、`streamReply.ts`、`store.ts` 与 `db.ts`。
 * 核心约束：
 * 1. 同一源的两个标签页共享 `localStorage`；另一页切换 `chat-demo:auth-mode` 后，本页必须同步采用新模式并拒绝旧模式继续发请求；
 * 2. 去重后整段为空的旧压缩摘要不得回退保留重复的 `### 0.` 规则副本，且不得让已覆盖旧轮次重新作为原文注入。
 * 3. 选择阶段允许的标准代理 PDF 即使超过单次内联预算，也必须走可用的 Files API 上传路径或给出明确可重试失败，不能在附件已接收后必然卡死。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { attachment, conversation, memory } from './fixtures.mjs'

const listeners = new Map()
globalThis.window = {
  setTimeout: () => 0,
  clearTimeout() {},
  addEventListener(type, listener) {
    if (!listeners.has(type)) listeners.set(type, new Set())
    listeners.get(type).add(listener)
  },
  removeEventListener(type, listener) {
    listeners.get(type)?.delete(listener)
  },
}
globalThis.document = { visibilityState: 'hidden', addEventListener() {}, removeEventListener() {} }
globalThis.requestAnimationFrame = () => 0
globalThis.cancelAnimationFrame = () => {}
const localStorage = globalThis.localStorage
localStorage.setItem('chat-demo:auth-mode', 'api-key')
localStorage.setItem('chat-demo:api-key', 'synthetic-old-key')
localStorage.setItem('chat-demo:api-base-url', 'https://old.invalid/v1')
localStorage.setItem('chat-demo:api-protocol', 'openai')
localStorage.setItem('chat-demo:api-model', 'old-model')
localStorage.setItem('chat-demo:dsh-token', 'synthetic-dsh-token')

const { useSettings, isCurrentProvider, isUsingDeepSeekAccount, syncStoredApiProfile } =
  await import('../src/services/settings.ts')
const {
  cacheCompactionDocText,
  clearCompactionDocTextCache,
  inspectContextStats,
  projectContextItems,
} = await import('../src/services/chat/compaction.ts')
const { streamReply } = await import('../src/services/chat/streamReply.ts')
const { useChatStore } = await import('../src/services/chat/store.ts')
const { saveFiles } = await import('../src/services/chat/db.ts')
syncStoredApiProfile()

/** 模拟其他标签页写入同一 `localStorage` 后浏览器派发的 storage 事件。 */
function storageEvent(key) {
  const event = new Event('storage')
  Object.defineProperty(event, 'key', { value: key })
  for (const listener of listeners.get('storage') ?? []) listener(event)
}

/** 验证其他标签页把激活渠道从 API Key 切成 DeepSeek 账号后，本页立即失效旧渠道且不再通过 isCurrentProvider。 */
test('auth mode switched in another tab deactivates the stale local provider', () => {
  assert.equal(useSettings.getState().authMode, 'api-key')
  localStorage.setItem('chat-demo:auth-mode', 'deepseek-account')
  storageEvent('chat-demo:auth-mode')
  assert.equal(useSettings.getState().authMode, 'deepseek-account')
  assert.equal(isUsingDeepSeekAccount(), true)
  useSettings.setState({ authMode: 'api-key' })
  assert.equal(isCurrentProvider(), false, 'stored auth mode wins even before the storage event arrives')
  localStorage.setItem('chat-demo:auth-mode', 'api-key')
})

/** 验证旧压缩块只有重复 `### 0.` 规则时，投影结果只保留最新块一份且不还原已覆盖原文轮次。 */
test('oral rule dedup drops an older rule-only memory without resurrecting covered rounds', () => {
  const session = conversation('rule-only-dedup', 4)
  const rule = '### 0. 硬性格式\n- 每次回复只输出正文'
  const spans = [memory(1, 2, rule), memory(3, 4, rule)]
  const projected = projectContextItems(session.messages, spans)
  const summaries = projected
    .filter((item) => item.type === 'compaction')
    .map((item) => item.span.summary)
  assert.equal(summaries.join('\n').split('每次回复只输出正文').length - 1, 1)
  assert.equal(projected.filter((item) => item.type === 'round').length, 0)
})

/** 验证标准 Anthropic 代理下大于内联预算但仍合法的 PDF 会先经 Files API 上传并以 file 引用发送，而非在编码阶段必然失败。 */
test('standard Anthropic proxy uploads an oversized PDF instead of skipping upload then failing inline', async () => {
  const mib = 1024 * 1024
  localStorage.setItem('chat-demo:auth-mode', 'api-key')
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'anthropic',
    apiBaseUrl: 'https://gateway.invalid/v1',
    apiKey: 'synthetic',
    apiModel: 'test-model',
  })
  const session = conversation('standard-anthropic-big-pdf', 2)
  const file = {
    ...attachment('big-pdf', 19 * mib),
    name: 'rulebook.pdf',
    mimeType: 'application/pdf',
    isImage: false,
  }
  session.messages[2].files = [file]
  await saveFiles([{ id: file.id, blob: new Blob([new Uint8Array(file.size)], { type: 'application/pdf' }) }])
  const initial = session.messages.at(-1)
  Object.assign(initial, { blocks: [], status: 'streaming' })
  useChatStore.setState({
    ready: true,
    activeId: session.id,
    sessions: [session],
    sessionCache: { [session.id]: session },
  })
  const urls = []
  let messageBody
  const previous = globalThis.fetch
  globalThis.fetch = async (url, init) => {
    urls.push(init.method + ' ' + new URL(url).pathname)
    if (String(url).endsWith('/files')) return Response.json({ id: 'file-big-pdf' })
    if (String(url).endsWith('/messages')) {
      messageBody = JSON.parse(init.body)
      return new Response(
        'event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"ok"}}\n\n' +
          'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}\n\n' +
          'event: message_stop\ndata: {"type":"message_stop"}\n\n',
        { headers: { 'Content-Type': 'text/event-stream' } }
      )
    }
    throw new Error('Unexpected request: ' + init.method + ' ' + new URL(url).pathname)
  }
  try {
    await streamReply(session.id, initial, {
      history: session.messages.slice(0, -2),
      question: session.messages.at(-2),
    })
  } finally {
    globalThis.fetch = previous
  }
  const reply = useChatStore.getState().sessionCache[session.id].messages.at(-1)
  assert.equal(reply.status, 'done', JSON.stringify({ urls, error: reply.error }))
  assert.deepEqual(urls.slice(0, 2), ['POST /v1/files', 'POST /v1/messages'])
  const document = messageBody.messages.at(-1).content.find((block) => block.type === 'document')
  assert.equal(document.source.type, 'file')
  assert.equal(document.source.file_id, 'file-big-pdf')
})

/** 验证 Web 规则锚定全集先归并替换，再选最新 3 份/16000 非空白字符，并让统计看到实际注入的原文 Token。 */
test('newest rule anchors win within budget and anchor tokens are counted in stats', () => {
  clearCompactionDocTextCache()
  const session = conversation('web-anchor-budget', 4)
  const files = [1, 2, 3, 4].map((index) => ({
    ...attachment(`web-rule-${index}`, 15_000),
    name: `规则${index}.md`,
    isImage: false,
    mimeType: 'text/markdown',
  }))
  for (let index = 0; index < files.length; index++) {
    session.messages[index * 2].files = [files[index]]
  }
  const span = {
    ...memory(1, 4, '摘要正文'),
    coveredRounds: 4,
    docTypes: Object.fromEntries(files.map((file) => [file.id, 'rule_or_persona'])),
  }
  const withoutAnchors = inspectContextStats(session.messages, [span])
  for (let index = 0; index < files.length; index++) {
    cacheCompactionDocText(files[index].id, `规则${index + 1}铁律。`.repeat(800))
  }
  const projected = projectContextItems(session.messages, [span])
  const anchor = projected.find((item) => item.span?.title === '全局规则与设定原文锚定')
  assert.ok(anchor)
  assert.doesNotMatch(anchor.span.summary, /规则1铁律/, '超过总预算时优先淘汰最旧规则')
  assert.match(anchor.span.summary, /规则2铁律/)
  assert.match(anchor.span.summary, /规则3铁律/)
  assert.match(anchor.span.summary, /规则4铁律/)
  const withAnchors = inspectContextStats(session.messages, [span])
  assert.ok(
    withAnchors.estimatedProjectedTokens >= withoutAnchors.estimatedProjectedTokens + 5_000,
    `anchor tokens missing: before=${withoutAnchors.estimatedProjectedTokens} after=${withAnchors.estimatedProjectedTokens}`
  )
  clearCompactionDocTextCache()
})

/** 验证 rule_replace 按名称/ID 只淘汰严格早于替换项的旧文件，旧原件不再借 carriedFiles 复活，同名新版正常锚定。 */
test('rule replace removes superseded original from carried files without killing same-name replacement', () => {
  clearCompactionDocTextCache()
  const session = conversation('web-rule-replace', 4)
  const oldFile = {
    ...attachment('rules-old', 12_000),
    name: 'rules.md',
    isImage: false,
    mimeType: 'text/markdown',
  }
  const newFile = {
    ...attachment('rules-new', 12_000),
    name: 'rules.md',
    isImage: false,
    mimeType: 'text/markdown',
  }
  session.messages[0].files = [oldFile]
  session.messages[4].files = [newFile]
  const oldText = '旧版规则：必须使用旧格式。'.repeat(300)
  const newText = '新版规则：只输出新版正文格式。'.repeat(300)
  cacheCompactionDocText(oldFile.id, oldText)
  cacheCompactionDocText(newFile.id, newText)
  const spans = [
    { ...memory(1, 2, '旧段摘要'), coveredRounds: 2, docTypes: { [oldFile.id]: 'rule_or_persona' } },
    {
      ...memory(3, 4, '新段摘要'),
      coveredRounds: 2,
      docTypes: { [newFile.id]: 'rule_replace:rules.md' },
    },
  ]
  const projected = projectContextItems(session.messages, spans)
  const anchor = projected.find((item) => item.span?.title === '全局规则与设定原文锚定')
  assert.ok(anchor)
  assert.match(anchor.span.summary, /新版规则/)
  assert.doesNotMatch(anchor.span.summary, /旧版规则/)
  const carriedIds = projected.flatMap((item) => item.carriedFiles ?? []).map((file) => file.id)
  assert.equal(carriedIds.includes(oldFile.id), false, '被替换旧文件不得借透传附件复活')
  assert.equal(anchor.span.summary.includes('新版规则'), true, '替换项之后上传的同名新版不得被误杀')
  clearCompactionDocTextCache()
})
