/**
 * 模块职责：回归验证规则原文静态锚定不得缓存截断稿、多根分享载荷必须全部可见，以及口头规则去重只保留最新有效块。
 * 调用链与依赖：依赖 `fixtures.mjs`，覆盖 `compactionAttachments.ts`、`compaction.ts`、`branches.ts` 与 `shareSession.ts`。
 * 核心约束：规则原文锚定必须由完整读取的文档填充；任何带省略标记的摘录只能作为普通摘要输入，绝不冒充原文。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { attachment, conversation, memory } from './fixtures.mjs'

const {
  clearCompactionDocTextCache,
  formatTranscriptForCompaction,
  generateCompactionSpan,
  projectContextItems,
  selectBatchCompactionTargets,
} = await import('../src/services/chat/compaction.ts')
const { compactionDocumentSource, compactionDocumentText } = await import(
  '../src/services/chat/compactionAttachments.ts'
)
const { getVisibleMessages } = await import('../src/services/chat/branches.ts')
const { buildSessionFromShare } = await import('../src/services/chat/history/shareSession.ts')
const { useSettings } = await import('../src/services/settings.ts')
const { setPlatformCompactionEnabled } = await import('../src/services/chat/compactionConsent.ts')

useSettings.setState({
  authMode: 'api-key',
  apiKey: 'synthetic',
  apiBaseUrl: 'https://offline.invalid/v1',
})
setPlatformCompactionEnabled(true)

const signal = new AbortController().signal
const ruleDoc = (source) => ({
  ...attachment('rule-doc', new Blob([source]).size),
  name: '写作规则.md',
  mimeType: 'text/markdown',
  isImage: false,
})
const sse = (text) =>
  new Response(
    'data: ' +
      JSON.stringify({
        choices: [{ delta: { content: text }, finish_reason: 'stop' }],
      }) +
      '\n\ndata: [DONE]\n\n',
    { headers: { 'Content-Type': 'text/event-stream' } }
  )

/** 验证空白很多但全文可完整读入的规则文档以完整原文入缓存，而不是把头尾截断稿挂到上下文顶部。 */
test('whitespace-heavy rule document anchors only its complete original, never a truncated excerpt', async () => {
  clearCompactionDocTextCache()
  const source = '甲'.repeat(4500) + ' '.repeat(8000) + '乙'.repeat(4500)
  const file = ruleDoc(source)
  const read = () => new Blob([source])
  const legacy = await compactionDocumentText(file, read, undefined, 16_000)
  assert.match(legacy, /中间省略/)
  const complete = await compactionDocumentSource(file, read, undefined, 64 * 1024)
  assert.deepEqual(complete, { text: source, complete: true })

  const messages = conversation('anchored-doc', 16, { file }).messages
  const target = selectBatchCompactionTargets(messages)[0]
  let requestPrompt = ''
  const originalFetch = globalThis.fetch
  globalThis.fetch = async (_url, options) => {
    requestPrompt = JSON.parse(options.body).messages.at(-1).content
    return sse('{"doc_types":{"rule-doc":"rule_or_persona"}}\n保留全部规则。')
  }
  try {
    const span = await generateCompactionSpan(target, 'manual', signal, (file, maxChars) =>
      compactionDocumentSource(file, read, undefined, maxChars)
    )
    assert.equal(span.docTypes['rule-doc'], 'rule_or_persona')
    assert.match(requestPrompt, /待判定文档键列表/)
    const anchored = projectContextItems(messages, [span])[0]
    assert.equal(anchored.type, 'compaction')
    assert.equal(anchored.span.title, '全局规则与设定原文锚定')
    assert.ok(anchored.span.summary.includes(source))
    assert.doesNotMatch(anchored.span.summary, /中间省略/)
  } finally {
    globalThis.fetch = originalFetch
    clearCompactionDocTextCache()
  }
})

/** 验证超过有界读取窗口的文档明确标记为不完整，不进入静态原文缓存或分类提示词，仍按普通附件摘录处理。 */
test('truncated oversized rule document is never advertised or cached as an original', async () => {
  clearCompactionDocTextCache()
  const source = '甲'.repeat(1500) + ' '.repeat(70_000) + '乙'.repeat(1500)
  const file = ruleDoc(source)
  const read = () => new Blob([source])
  const partial = await compactionDocumentSource(file, read, undefined, 64 * 1024)
  assert.equal(partial.complete, false)
  assert.match(partial.text, /中间省略/)
  const messages = conversation('oversized-doc', 16, { file }).messages
  const target = selectBatchCompactionTargets(messages)[0]
  let requestPrompt = ''
  const originalFetch = globalThis.fetch
  globalThis.fetch = async (_url, options) => {
    requestPrompt = JSON.parse(options.body).messages.at(-1).content
    return sse('{"doc_types":{"rule-doc":"rule_or_persona"}}\n只保留摘录的摘要。')
  }
  try {
    const span = await generateCompactionSpan(target, 'manual', signal, (file, maxChars) =>
      compactionDocumentSource(file, read, undefined, maxChars)
    )
    assert.doesNotMatch(requestPrompt, /待判定文档键列表/)
    const projected = projectContextItems(messages, [span])
    assert.ok(projected.every((item) => item.span?.title !== '全局规则与设定原文锚定'))
    assert.ok(!projected.some((item) => item.span?.summary?.includes('中间省略') && item.span?.summary?.includes('原文】')))
  } finally {
    globalThis.fetch = originalFetch
    clearCompactionDocTextCache()
  }
})

/** 验证带多个独立 USER 根节点的分享载荷被顺序接入同一条可见链，第二条问答不再被 rootMessageId 遮蔽。 */
test('share normalization keeps every root question and answer on the visible chain', () => {
  const share = buildSessionFromShare('multi-root', [
    { id: 1, parent_id: null, role: 'USER', fragments: [{ type: 'REQUEST', content: '第一个问题' }] },
    { id: 2, parent_id: 1, role: 'ASSISTANT', fragments: [{ type: 'RESPONSE', content: '第一个回答' }] },
    { id: 3, parent_id: null, role: 'USER', fragments: [{ type: 'REQUEST', content: '第二个问题' }] },
    { id: 4, parent_id: 3, role: 'ASSISTANT', fragments: [{ type: 'RESPONSE', content: '第二个回答' }] },
    { id: 5, parent_id: null, role: 'ASSISTANT', fragments: [{ type: 'RESPONSE', content: '补充回答' }] },
  ])
  assert.equal(share.messages.filter((m) => m.parentId === null).length, 1)
  const visible = getVisibleMessages(share)
  assert.deepEqual(
    visible.map((m) => m.role),
    ['user', 'assistant', 'user', 'assistant', 'user', 'assistant']
  )
  assert.deepEqual(
    visible.filter((m) => m.content).map((m) => m.content),
    ['第一个问题', '第二个问题']
  )
  assert.deepEqual(
    visible
      .filter((m) => m.blocks)
      .flatMap((m) => m.blocks.map((b) => b.text)),
    ['第一个回答', '第二个回答', '补充回答']
  )
  assert.equal(share.rootMessageId, visible[0].id)
})

/** 验证旧摘要先出现时，相同口头规则由最新摘要保留其原始排版，旧副本从投影中移除且只出现一次。 */
test('oral rule projection keeps the newest copy instead of the oldest duplicate', () => {
  const messages = conversation('oral-rules', 24).messages
  const older = {
    ...memory(1, 8, '### 0. 硬性规则\n1. 每轮至少3000字\n### 2. 剧情\n旧剧情'),
    id: 'span-old',
  }
  const newer = {
    ...memory(9, 16, '### 0. 硬性规则\n-   每轮至少3000字\n### 2. 剧情\n新剧情'),
    id: 'span-new',
  }
  const projected = projectContextItems(messages, [older, newer]).filter(
    (item) => item.type === 'compaction'
  )
  assert.equal(projected.length, 2)
  const summaries = projected.map((item) => item.span.summary)
  assert.equal(summaries.join('\n').match(/每轮至少3000字/g)?.length, 1)
  assert.ok(summaries.some((text) => text.includes('-   每轮至少3000字')))
  assert.ok(!summaries.some((text) => text.includes('1. 每轮至少3000字')))
  assert.ok(summaries.some((text) => text.includes('新剧情')))
})
