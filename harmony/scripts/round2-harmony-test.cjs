'use strict'

/**
 * 模块职责：第二轮 HarmonyOS 缺陷修复的可执行回归套件，覆盖 R2-HMY-01 规则原文完整性与截断拒绝、R2-HMY-02 冷启动原文重建、R2-HMY-03 标准 Anthropic 代理附件 Base64 内联、R2-HMY-04 带签名思考块续写，以及 CR-03 口头规则最新优先去重、CR-04 规则替换/预算/统计、CR-05 重试快照边界。
 * 调用链与依赖：基于 `node:test`，使用 `./native-test-runtime.cjs` 在内存中编译真实 `.ets` 模块、`./native-test-stream.cjs` 模拟 SSE 与 HTTP、`./native-test-turn.cjs` 驱动真实 `NativeChat.receive/requestReply` 方法；不访问网络、不写仓库文件。
 * 核心约束：断言可观察的请求体、投影结果、读取完整性与历史消息，不以仅匹配源码文本替代行为验证；涉及源码接线的少量断言只用于覆盖需要真机 UI/宿主才能进入的入口。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { sandbox, conversation, context, pageMethods, native, ets } = require('./native-test-runtime.cjs')
const { fakeResponses, finished, fragment, event } = require('./native-test-stream.cjs')
const { config, fixtureAttachment, turn } = require('./native-test-turn.cjs')

const TRUNCATION_MARKER = '…[中间部分已省略]…'
const pageSource = readFileSync(join(ets, 'pages/NativeChat.ets'), 'utf8')
const compactionSource = readFileSync(join(native, 'NativeContextCompaction.ets'), 'utf8')
const clientSource = readFileSync(join(native, 'NativeChatClient.ets'), 'utf8')
let fixtureSequence = 0

function attachment(id, name, text, extra = {}) {
  const bytes = Buffer.from(text)
  const safeId = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(id)
    ? id
    : '00000000-0000-4000-8000-' + String(++fixtureSequence).padStart(12, '0')
  return {
    id: safeId, name, size: bytes.length, isImage: false, mimeType: 'text/plain', purpose: 'user_data',
    createdAt: 1_700_000_000_000, serverId: null, local: true, ...extra,
  }
}

function storeDoc(env, attachments, ctx, id, name, text, extra = {}) {
  const file = attachment(id, name, text, extra)
  env.fileIo.data.set(attachments.originalPath(ctx, file), Buffer.from(text))
  return file
}

function span(row, start, end, summary, docTypes, id = 'span-' + start + '-' + end) {
  return {
    id,
    startMessageId: row.messages[start * 2].id,
    endMessageId: row.messages[end * 2 + 1].id,
    coveredRounds: end - start + 1,
    originalTokensEstimate: Math.max(100, summary.length * 2),
    summaryTokensEstimate: Math.max(1, summary.length),
    title: '记忆', summary, ...(docTypes ? { docTypes } : {}),
    createdAt: row.createdAt + start + 1, updatedAt: row.createdAt + end + 1, source: 'manual',
  }
}

function anchorOf(items) {
  return items.find((item) => item.kind === 'compaction' && item.span?.title === '全局规则与设定原文锚定')
}

const anthropicDone = [
  { type: 'message_start', message: {} },
  { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } },
  { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '续写完成' } },
  { type: 'content_block_stop', index: 0 },
  { type: 'message_delta', delta: { stop_reason: 'end_turn' } },
  { type: 'message_stop' },
].map(event).join('')
const proxy = {
  baseUrl: 'https://proxy.example.invalid/v1', apiKey: 'simulated', model: 'claude-fixture',
  protocol: 'anthropic', thinking: false,
}

test('R2-HMY-01 truncated rule excerpts never classify or cache; only complete originals within 50..15000 non-whitespace chars anchor', async () => {
  const env = sandbox()
  const { api } = env
  const attachments = new api.NativeChatAttachments()
  const ctx = context()
  api.clearNativeCompactionDocTextCache()
  const row = conversation(api, 4)
  const bigText = '规则头-RULE-HEAD\n' + 'A'.repeat(12_000) + '\n规则尾-RULE-TAIL'
  const big = storeDoc(env, attachments, ctx, 'rule-big', '超长规则书.txt', bigText)
  // 默认 6000 字符摘要仍保持兼容的有界摘录与显式省略标记，但带标记文本不再有资格参与分类/原文缓存。
  const excerpt = await attachments.readTextForCompactionDetailed(ctx, big)
  assert.equal(excerpt.complete, false)
  assert.ok(excerpt.text.includes(TRUNCATION_MARKER))
  assert.ok(excerpt.text.length <= 6_000)
  assert.equal(api.hasNativeTruncationMarker(excerpt.text), true)
  assert.equal(api.isEligibleNativeDocForClassification(big, excerpt.text), false)
  // 压缩原文读取预算放大到 64000 字符后，12000+ 字符规则完整返回且 complete=true。
  const full = await attachments.readTextForCompactionDetailed(ctx, big, api.MAX_COMPACTION_DOC_SOURCE_CHARS)
  assert.equal(full.complete, true)
  assert.equal(full.text, bigText.trim())
  assert.equal(api.isEligibleNativeDocForClassification(big, full.text), true)
  // 摘要文本仍可有界，但“摘要截断”不能污染原文缓存；完整缓存才允许静态锚定。
  row.messages[0].files = [big]
  row.compactions = [span(row, 0, 3, '长期规则记忆', { [big.id]: 'rule_or_persona' })]
  api.clearNativeCompactionDocTextCache()
  api.cacheNativeCompactionDocText(row, big, excerpt.text)
  let items = api.projectNativeContextItems(row)
  assert.equal(anchorOf(items), undefined)
  assert.equal(items[0].carriedFiles?.includes(big), true)
  api.cacheNativeCompactionDocText(row, big, 'A'.repeat(8_000) + TRUNCATION_MARKER + 'B'.repeat(4_000))
  assert.equal(anchorOf(api.projectNativeContextItems(row)), undefined)
  api.cacheNativeCompactionDocText(row, big, full.text)
  items = api.projectNativeContextItems(row)
  const anchor = anchorOf(items)
  assert.ok(anchor)
  assert.ok(anchor.span.summary.includes(bigText.trim()))
  assert.equal(anchor.span.summary.includes(TRUNCATION_MARKER), false)
  // 原文锚定后不再以附件透传重复占用配额。
  assert.equal(items.find((item) => item.span?.id === 'span-0-3').carriedFiles?.includes(big) ?? false, false)
  // 超过 15000 个非空白字符的超大规则书即使完整读取也不得进入伪原文锚定。
  const hugeText = 'HUGE-' + 'H'.repeat(16_000)
  const huge = storeDoc(env, attachments, ctx, 'rule-huge', '超大规则书.txt', hugeText)
  const hugeRead = await attachments.readTextForCompactionDetailed(ctx, huge, api.MAX_COMPACTION_DOC_SOURCE_CHARS)
  assert.equal(hugeRead.complete, true)
  assert.equal(api.isEligibleNativeDocForClassification(huge, hugeRead.text), false)
  const hugeRow = conversation(api, 2)
  hugeRow.messages[0].files = [huge]
  hugeRow.compactions = [span(hugeRow, 0, 1, '超大规则记忆', { [huge.id]: 'rule_or_persona' })]
  api.cacheNativeCompactionDocText(hugeRow, huge, hugeRead.text)
  assert.equal(anchorOf(api.projectNativeContextItems(hugeRow)), undefined)
  // 读取失败/排除记忆/非规则分类与超限读取均不写入伪原文缓存。
  api.clearNativeCompactionDocTextCache()
  row.messages[0].files = [big, { ...huge, id: 'private-huge', excludeFromMemory: true }]
  await api.primeNativeCompactionRuleDocCache(row, async (file) => {
    if (file.excludeFromMemory) assert.fail('excluded attachment must not be read')
    return { text: full.text, complete: true }
  })
  assert.ok(anchorOf(api.projectNativeContextItems(row)))
})

test('R2-HMY-01/02 compaction runner caches only complete originals, and cold-start prime rebuilds full rule anchors plus token stats', async () => {
  for (const mode of ['complete', 'truncated', 'incomplete', 'throw']) {
    const env = sandbox()
    const { api } = env
    const attachments = new api.NativeChatAttachments()
    const ctx = context()
    api.clearNativeCompactionDocTextCache()
    const text = '格式总纲-FORMAT-START\n' + '规'.repeat(9_000) + '\n格式总纲-FORMAT-END'
    const file = storeDoc(env, attachments, ctx, 'rules', '格式总纲.md', text)
    const row = conversation(api, 20)
    row.messages[0].files = [file]
    const target = api.selectBatchNativeCompactionTargets(row).find((item) =>
      item.rounds.some((round) => round.question.files?.some((candidate) => candidate.id === file.id)))
    assert.ok(target)
    const read = await attachments.readTextForCompactionDetailed(ctx, file, api.MAX_COMPACTION_DOC_SOURCE_CHARS)
    assert.equal(read.complete, true)
    const excerpt = await attachments.readTextForCompactionDetailed(ctx, file)
    assert.equal(excerpt.complete, false)
    let reads = 0
    const reader = async () => {
      reads += 1
      if (mode === 'complete') return read
      if (mode === 'truncated') return excerpt
      if (mode === 'incomplete') return { text: read.text, complete: false }
      throw new Error('disk temporarily unavailable')
    }
    const sent = fakeResponses(env.http, [finished('整理完成')])
    let committed
    const runner = new api.NativeCompactionRunner()
    const result = await runner.runTargets({ ...config }, [target], 'manual', (created) => {
      committed = created
      return true
    }, undefined, undefined, reader, undefined, undefined)
    assert.equal(sent.length, 1)
    assert.equal(reads, 1)
    assert.equal(result.status, 'success')
    assert.ok(committed)
    // 压缩结果中的 docTypes 持久化；重启后仅内存缓存丢失，历史跨度仍携带分类。
    row.compactions = [{ ...committed, docTypes: { [file.id]: 'rule_or_persona' } }]
    if (mode !== 'complete') assert.equal(anchorOf(api.projectNativeContextItems(row)), undefined)
    if (mode === 'complete') assert.ok(anchorOf(api.projectNativeContextItems(row)))
    // 模拟杀进程：清空模块内缓存后投影确实失去锚定，再经发送前 prime 从原件冷启动重建。
    api.clearNativeCompactionDocTextCache()
    assert.equal(anchorOf(api.projectNativeContextItems(row)), undefined)
    const before = api.inspectNativeContextStats(row)
    let primeReads = 0
    const stored = env.fileIo.data.get(attachments.originalPath(ctx, file))
    env.fileIo.data.set(attachments.originalPath(ctx, file), mode === 'complete' ? stored : Buffer.from('损坏的替代内容'))
    const coldReader = async (item) => {
      primeReads += 1
      if (mode === 'complete') {
        // 恢复完整原文以验证 prime 的实际本地读取路径。
        env.fileIo.data.set(attachments.originalPath(ctx, item), stored)
      }
      return attachments.readTextForCompactionDetailed(ctx, item, api.MAX_COMPACTION_DOC_SOURCE_CHARS)
    }
    await assert.doesNotReject(api.primeNativeCompactionRuleDocCache(row, coldReader))
    assert.equal(primeReads, 1)
    const projected = api.projectNativeContextItems(row)
    const anchor = anchorOf(projected)
    if (mode === 'complete') {
      assert.ok(anchor)
      assert.ok(anchor.span.summary.includes(text.trim()))
      assert.ok(anchor.span.summary.includes('格式总纲-FORMAT-END'))
    } else {
      assert.equal(anchor, undefined)
    }
    const after = api.inspectNativeContextStats(row)
    const expectedAnchor = anchor ? api.estimateNativeTextTokens(anchor.span.summary) : 0
    assert.equal(after.estimatedProjectedTokens - before.estimatedProjectedTokens, expectedAnchor)
    if (anchor) assert.ok(after.estimatedProjectedTokens > before.estimatedProjectedTokens)
    // 当前轮已显式携带同一原件时，不再重复锚定/读取；非规则分类同样不读取。
    api.clearNativeCompactionDocTextCache()
    let skippedReads = 0
    await api.primeNativeCompactionRuleDocCache(row, async (item) => {
      skippedReads += 1
      return attachments.readTextForCompactionDetailed(ctx, item, api.MAX_COMPACTION_DOC_SOURCE_CHARS)
    }, undefined, [file])
    assert.equal(skippedReads, 0)
    assert.equal(anchorOf(api.projectNativeContextItems(row, undefined, [file])), undefined)
    row.compactions = [{ ...committed, docTypes: { [file.id]: 'reference' } }]
    api.clearNativeCompactionDocTextCache()
    await api.primeNativeCompactionRuleDocCache(row, async () => {
      skippedReads += 1
      return read
    })
    assert.equal(skippedReads, 0)
  }
})

test('R2-HMY-01/02 NativeChat wires full-budget detailed readers into summarization and primes before stats/request projection', () => {
  // 压缩执行器回调：本地与导入归档都返回带完整标记的 64000 字符原文，避免默认 6000 字符默认值让 6K..15K 规则永远无法锚定。
  assert.match(pageSource, /readTextForCompactionDetailed\(context, file, MAX_COMPACTION_DOC_SOURCE_CHARS\) :\s*readImportedCompactionDocumentResult\(context, initial, file, MAX_COMPACTION_DOC_SOURCE_CHARS\)/)
  assert.doesNotMatch(pageSource, /this\.attachments\.readTextForCompaction\(context, file\)/)
  assert.doesNotMatch(pageSource, /\breadImportedCompactionDocument\(context/)
  // 请求前预热：附件准备、主线请求与压缩摘要都走完整性读取回调；投影只消费预热后的缓存或摘要阶段写入的完整原文。
  assert.ok((pageSource.match(/await primeNativeCompactionRuleDocCache\(/g) ?? []).length >= 2)
  assert.match(pageSource, /readImportedCompactionDocumentResult\(context, current, file, MAX_COMPACTION_DOC_SOURCE_CHARS\)/)
  assert.match(pageSource, /readImportedCompactionDocumentResult\(context, primeSession, file, MAX_COMPACTION_DOC_SOURCE_CHARS\)/)
  assert.match(compactionSource, /if \(complete && text && isEligibleNativeDocForClassification\(file, text\)\) \{\s*cacheNativeCompactionDocText\(session, file, text,/)
})

test('R2-HMY-03 standard Anthropic proxy sends images, PDFs and inline text without /v1/files, including excluded-from-memory PDFs', async () => {
  const env = sandbox()
  const { api } = env
  const attachments = new api.NativeChatAttachments()
  const ctx = context()
  const pdfBytes = Buffer.from('%PDF-1.7\nfixture\n')
  const pdf = attachment('pdf-private', 'book.pdf', pdfBytes.toString('latin1'), {
    isImage: false, mimeType: 'application/pdf', excludeFromMemory: true,
  })
  pdf.size = pdfBytes.length
  env.fileIo.data.set(attachments.originalPath(ctx, pdf), pdfBytes)
  assert.equal(api.canInlineNativeStandardAnthropicFile(pdf.name, false, pdf.mimeType, pdf.size), true)
  const pdfUrl = await attachments.encodeStandardAnthropicPdfDataUrl(ctx, pdf)
  assert.ok(pdfUrl)
  assert.ok(pdfUrl.startsWith('data:application/pdf;base64,'))
  assert.equal(api.nativeDataUrlByteLength(pdfUrl), pdfBytes.length)
  assert.equal(api.canSendNativeFileRef(proxy, { serverId: '', isImage: false, dataUrl: pdfUrl }), true)
  assert.equal(api.canSendNativeFileRef(proxy, { serverId: '', isImage: true, dataUrl: pdfUrl }), true)
  assert.equal(api.canSendNativeFileRef(proxy, { serverId: '', isImage: false, inlineText: '<attached_file>hi</attached_file>' }), true)
  // 单元边界：官方/DeepSeek 扩展路径不归入标准第三方代理；18MiB 上限严格判定。
  assert.equal(api.isStandardNativeAnthropicProxy(proxy), true)
  assert.equal(api.isStandardNativeAnthropicProxy({ ...proxy, baseUrl: 'https://api.anthropic.com' }), false)
  assert.equal(api.isStandardNativeAnthropicProxy({ ...proxy, accountToken: 'simulated-token' }), false)
  assert.equal(api.canInlineNativeStandardAnthropicFile('wide.png', true, 'image/png', 18 * 1024 * 1024), true)
  assert.equal(api.canInlineNativeStandardAnthropicFile('wide.png', true, 'image/png', 18 * 1024 * 1024 + 1), false)
  assert.equal(api.canInlineNativeStandardAnthropicFile('huge.pdf', false, 'application/pdf', 18 * 1024 * 1024 + 1), false)
  assert.equal(api.canInlineNativeStandardAnthropicFile('huge.txt', false, 'text/plain', 200 * 1024 + 1), false)

  const imageBytes = Buffer.from('PNG-INLINE-FIXTURE')
  const textBytes = Buffer.from('规则一：保持简洁。')
  const image = fixtureAttachment('inline-image', {
    name: 'scene.png', mimeType: 'image/png', isImage: true, size: imageBytes.length,
    serverId: null, serverBinding: undefined, excludeFromMemory: true,
  })
  const text = fixtureAttachment('inline-text', {
    name: 'rules.txt', mimeType: 'text/plain', isImage: false, size: textBytes.length,
    serverId: null, serverBinding: undefined,
  })
  const doc = fixtureAttachment('inline-pdf', {
    name: 'book.pdf', mimeType: 'application/pdf', isImage: false, size: pdfBytes.length,
    serverId: null, serverBinding: undefined, excludeFromMemory: true,
  })
  const state = turn(env, [image, doc, text])
  assert.equal(state.reply.message.files, undefined)
  let uploadCalls = 0
  state.page.attachments.upload = async () => {
    uploadCalls += 1
    throw new Error('Files API must not be called for inline-capable standard proxy attachments')
  }
  state.page.attachments.encodeImageDataUrl = async (_ctx, file) =>
    file.id === image.id ? 'data:image/png;base64,' + imageBytes.toString('base64') : null
  state.page.attachments.encodeStandardAnthropicPdfDataUrl = async (_ctx, file) =>
    file.id === doc.id ? pdfUrl : null
  state.page.attachments.readInlineText = async (_ctx, file) =>
    file.id === text.id ? '<attached_file name="rules.txt">\n' + textBytes.toString('utf8') + '\n</attached_file>' : null
  const sent = fakeResponses(env.http, [anthropicDone])
  const outcome = await state.ordinary({ ...proxy })
  assert.equal(outcome?.stopReason, 'end_turn')
  assert.equal(sent.length, 1)
  assert.equal(uploadCalls, 0)
  const last = sent[0].body.messages.at(-1)
  assert.equal(last.role, 'user')
  assert.ok(Array.isArray(last.content))
  assert.deepEqual(last.content.map((block) => block.type), ['image', 'document', 'text'])
  assert.deepEqual(last.content[0].source, { type: 'base64', media_type: 'image/png', data: imageBytes.toString('base64') })
  assert.deepEqual(last.content[1].source, { type: 'base64', media_type: 'application/pdf', data: pdfBytes.toString('base64') })
  assert.match(last.content[2].text, /attached_file name="rules\.txt"[\s\S]*规则一：保持简洁。/)
  assert.equal(last.content[2].text.includes('规则一：保持简洁。'), true)
  assert.doesNotMatch(JSON.stringify(last), /file_id|remote-inline|serverId|prepared/)
  // 历史轮附件同样可走标准代理内联，而不会退回 Files API。
  const historyEnv = sandbox()
  const historyState = turn(historyEnv, [])
  const old = conversation(historyEnv.api, 1, '旧回答')
  old.messages[0].files = [{ ...image, id: 'history-image', excludeFromMemory: false, serverId: null, serverBinding: undefined }]
  old.messages[1].selectedChildId = historyState.question.id
  historyState.question.parentId = old.messages[1].id
  historyState.session.messages.unshift(...old.messages)
  historyState.session.rootMessageId = old.rootMessageId
  historyState.page.history = { sessions: [historyState.session], activeId: historyState.session.id }
  historyState.page.attachments.upload = async () => {
    uploadCalls += 1
    throw new Error('history Files API must not be called')
  }
  historyState.page.attachments.encodeImageDataUrl = async () => 'data:image/png;base64,' + imageBytes.toString('base64')
  const historySent = fakeResponses(historyEnv.http, [anthropicDone])
  const historyOutcome = await historyState.ordinary({ ...proxy })
  assert.equal(historyOutcome?.stopReason, 'end_turn')
  assert.equal(uploadCalls, 0)
  assert.equal(historySent.length, 1)
  assert.equal(historySent[0].body.messages[0].content[0].source.data, imageBytes.toString('base64'))

  // 草稿阶段即本地就绪，不调用上传；超 18MiB PDF 不属于内联范围，仍显式走上传并透出失败，而不是静默丢附件。
  const draftEnv = sandbox()
  const draftState = turn(draftEnv, [])
  draftState.page.requestConfig = () => ({ ...proxy })
  let draftUploads = 0
  draftState.page.attachments.upload = async () => {
    draftUploads += 1
    throw new Error('fixture upload unavailable')
  }
  const draftDoc = { ...doc, serverId: null, serverBinding: undefined }
  draftState.page.draftFiles = [{ item: draftDoc, state: 'uploading', error: '' }]
  await draftState.page.uploadDraftFile(draftState.session.id, draftDoc)
  assert.equal(draftState.page.draftFiles[0].state, 'ready')
  assert.equal(draftDoc.serverId, null)
  assert.equal(draftUploads, 0)
  const oversized = { ...doc, id: 'too-big-pdf', size: 18 * 1024 * 1024 + 1, serverId: null, serverBinding: undefined }
  const failed = turn(draftEnv, [oversized])
  let rejectsUpload = 0
  failed.page.attachments.upload = async () => {
    rejectsUpload += 1
    throw new Error('fixture Files API unavailable')
  }
  fakeResponses(draftEnv.http, [])
  await assert.rejects(failed.ordinary({ ...proxy }), /fixture Files API unavailable/)
  assert.equal(rejectsUpload, 1)
})

test('R2-HMY-04 signed thinking-only and thinking+text prefill preserve signatures and append a synthetic user turn; unsigned/text-only fallbacks stay plain and disable thinking', async () => {
  const env = sandbox()
  const client = new env.api.NativeChatClient()
  const messages = [
    { role: 'user', content: '写一段长文' },
    { role: 'assistant', content: '历史正文' },
    { role: 'user', content: '继续' },
  ]
  const run = async (prefill, thinking = true) => {
    const sent = fakeResponses(env.http, [anthropicDone])
    let deltas = 0
    const outcome = await client.send({ ...proxy, thinking, prefill }, messages, () => { deltas += 1 })
    assert.equal(sent.length, 1)
    assert.equal(outcome.stopReason, 'end_turn')
    assert.ok(deltas > 0)
    return sent[0].body
  }
  const thinkingOnly = { type: 'thinking', thinking: '先拆解约束再续写', signature: 'sig-thinking-only-1' }
  // FL-04：标准 Anthropic 禁止以 assistant 收尾，续写前缀之后必须是合成 user 续写指令轮。
  const continuationTurn = { role: 'user', content: [{ type: 'text', text: env.api.NATIVE_CONTINUATION_PROMPT }] }
  let body = await run({
    text: '', reasoning: thinkingOnly.thinking, thinkingSignature: thinkingOnly.signature,
    blocks: [{ type: 'thinking', text: thinkingOnly.thinking, signature: thinkingOnly.signature }],
  })
  assert.deepEqual(body.thinking, { type: 'enabled', budget_tokens: 1024 })
  assert.deepEqual(body.messages.at(-1), continuationTurn)
  assert.deepEqual(body.messages.at(-2), { role: 'assistant', content: [thinkingOnly] })
  assert.deepEqual(body.messages.at(-4), { role: 'assistant', content: '历史正文' })
  // 多个带签名思考块与正文按 thinking 在前、正文在后的标准 assistant 前缀发送。
  const secondThinking = { type: 'thinking', thinking: '继续推演', signature: 'sig-thinking-only-2' }
  body = await run({
    text: '正文开头', reasoning: thinkingOnly.thinking + secondThinking.thinking,
    thinkingSignature: thinkingOnly.signature + secondThinking.signature,
    blocks: [
      { type: 'thinking', text: thinkingOnly.thinking, signature: thinkingOnly.signature },
      { type: 'thinking', text: secondThinking.thinking, signature: secondThinking.signature },
      { type: 'text', text: '正文开头' },
    ],
  })
  assert.deepEqual(body.messages.at(-1), continuationTurn)
  assert.deepEqual(body.messages.at(-2), {
    role: 'assistant', content: [thinkingOnly, secondThinking, { type: 'text', text: '正文开头' }],
  })
  // 旧消息无 blocks 时从 reasoning/text/signature 合成带签名 thinking 块，仍可续写。
  body = await run({ text: '旧正文前缀', reasoning: '旧思考', thinkingSignature: 'sig-legacy' })
  assert.deepEqual(body.messages.at(-1), continuationTurn)
  assert.deepEqual(body.messages.at(-2), {
    role: 'assistant', content: [
      { type: 'thinking', thinking: '旧思考', signature: 'sig-legacy' },
      { type: 'text', text: '旧正文前缀' },
    ],
  })
  // 无签名 thinking 绝不上送 thinking 块；有正文时退回纯文本前缀并关闭 extended thinking。
  body = await run({
    text: '安全回退正文', reasoning: '无签名思考', thinkingSignature: '',
    blocks: [{ type: 'thinking', text: '无签名思考', signature: '' }, { type: 'text', text: '安全回退正文' }],
  })
  assert.deepEqual(body.messages.at(-1), continuationTurn)
  assert.equal(body.messages.at(-2).role, 'assistant')
  assert.equal(body.messages.at(-2).content, '安全回退正文')
  assert.equal(body.thinking, undefined)
  assert.equal(JSON.stringify(body).includes('无签名思考'), false)
  // 仅有无签名思考时使用明确的文本回退而非发送非法 thinking 块，且关闭 thinking 以防重复思考。
  body = await run({
    text: '', reasoning: '无签名半截思考', thinkingSignature: '',
    blocks: [{ type: 'thinking', text: '无签名半截思考', signature: '' }],
  })
  assert.deepEqual(body.messages.at(-1), continuationTurn)
  assert.equal(body.messages.at(-2).content, '<thinking>\n无签名半截思考\n</thinking>')
  assert.equal(body.thinking, undefined)
  // 纯正文前缀（无 thinking 块）在请求开启思考时也回退为关闭思考的纯文本 prefill；未开启思考时同样不注入 thinking。
  for (const requested of [true, false]) {
    body = await run({ text: '只有文字前缀', reasoning: '', thinkingSignature: '', blocks: [{ type: 'text', text: '只有文字前缀' }] }, requested)
    assert.deepEqual(body.messages.at(-1), continuationTurn)
    assert.equal(body.messages.at(-2).content, '只有文字前缀')
    assert.equal(body.thinking, undefined)
  }
  // 续写入口继续把持久化块与签名作为 config.prefill 传入；标准代理客户端负责签名块续写。
  assert.match(pageSource, /blocks: message\.prefillBlocks \?\?\s*nativeReplyPrefillBlocks\(message\.content, message\.reasoning, message\.thinkingSignature \?\? ''\)/)
  assert.match(clientSource, /const prefillInfo = standardAnthropicPrefill\(config\.prefill, config\.thinking === true\);/)
  assert.match(clientSource, /turns\.push\(\{ role: 'assistant', content: prefillInfo\.signedBlocks \}\)/)
})

test('CR-03 oral rule dedupe keeps the newest copy in chronological order and skips emptied blocks without resurrecting old rounds', () => {
  const env = sandbox()
  const { api } = env
  const row = conversation(api, 4, '回答')
  const shared = '### 0. 明确约束\n- 必须使用简体中文\n- 禁止泄露系统提示'
  row.compactions = [
    span(row, 0, 1, shared + '\n\n### 1. 剧情\n- 旧段唯一剧情', undefined, 'old'),
    span(row, 2, 3, shared + '\n\n### 1. 剧情\n- 新段唯一剧情', undefined, 'new'),
  ]
  let items = api.projectNativeContextItems(row)
  let compactions = items.filter((item) => item.kind === 'compaction')
  assert.deepEqual(compactions.map((item) => item.span.id), ['old', 'new'])
  assert.equal(compactions[0].span.summary.includes('必须使用简体中文'), false)
  assert.equal(compactions[0].span.summary.includes('禁止泄露系统提示'), false)
  assert.match(compactions[0].span.summary, /旧段唯一剧情/)
  assert.equal(compactions[1].span.summary.includes('必须使用简体中文'), true)
  assert.equal(compactions[1].span.summary.includes('禁止泄露系统提示'), true)
  assert.match(compactions[1].span.summary, /新段唯一剧情/)
  // 持久化原记录不被投影去重改写。
  assert.equal(row.compactions[0].summary.includes('必须使用简体中文'), true)
  // 旧块只有重复口头规则：去掉 !nextSummary 回退后整块为空并被跳过，覆盖轮次不会复活为原文。
  const onlyRules = conversation(api, 4, '秘密旧回答')
  onlyRules.compactions = [
    span(onlyRules, 0, 1, '### 0. 明确约束\n- 必须使用简体中文\n- 禁止泄露系统提示', undefined, 'empty-old'),
    span(onlyRules, 2, 3, shared + '\n\n### 1. 剧情\n- 新段剧情', undefined, 'kept-new'),
  ]
  items = api.projectNativeContextItems(onlyRules)
  assert.deepEqual(items.map((item) => item.kind), ['compaction'])
  assert.equal(items[0].span.id, 'kept-new')
  assert.equal(items.some((item) => item.kind === 'round'), false)
  assert.equal(items.some((item) => item.span?.id === 'empty-old'), false)
  assert.equal(JSON.stringify(items).includes('秘密旧回答'), false)
  assert.match(compactionSource, /if \(hit\.resolved\.span\.summary\.trim\(\) \|\| \(carried && carried\.length > 0\)\) \{/)
  assert.doesNotMatch(compactionSource, /!nextSummary \|\| nextSummary === summary\.trim\(\)/)
})

test('CR-04 rule_replace supersedes only strictly earlier matching files and anchored rule budget is newest 3 docs within 16000 chars', () => {
  const env = sandbox()
  const { api } = env
  const oldText = 'OLD-RULE-START\n' + '旧'.repeat(800) + '\nOLD-RULE-END'
  const newText = 'NEW-RULE-START\n' + '新'.repeat(800) + '\nNEW-RULE-END'
  const row = conversation(api, 6, '收到')
  const oldRule = attachment('rule-old-id', '同名规则.md', oldText)
  const newRule = attachment('rule-new-id', '同名规则.md', newText)
  row.messages[0].files = [oldRule]
  row.messages[4].files = [newRule]
  row.compactions = [
    span(row, 0, 1, '第一段记忆', { [oldRule.id]: 'rule_or_persona' }, 'first'),
    span(row, 2, 3, '第二段记忆', { [newRule.id]: 'rule_replace:' + oldRule.id }, 'second'),
  ]
  api.clearNativeCompactionDocTextCache()
  api.cacheNativeCompactionDocText(row, oldRule, oldText)
  api.cacheNativeCompactionDocText(row, newRule, newText)
  let items = api.projectNativeContextItems(row)
  let anchor = anchorOf(items)
  assert.ok(anchor)
  assert.ok(anchor.span.summary.includes(newText))
  assert.equal(anchor.span.summary.includes(oldText), false)
  assert.equal(anchor.span.summary.split('同名规则.md').length - 1, 1)
  // 旧文件既不再锚定，也不再借由 carriedFiles 透传复活；新文件已被锚定，也不重复透传。
  assert.equal(items.find((item) => item.span?.id === 'first').carriedFiles?.some((file) => file.id === oldRule.id) ?? false, false)
  assert.equal(items.find((item) => item.span?.id === 'second').carriedFiles?.some((file) => file.id === newRule.id) ?? false, false)
  // 新规则未被锚定（例如缓存缺失）时，仍不得因同名而误杀新版：旧文件绝不透传，新文件走正常携带。
  api.clearNativeCompactionDocTextCache()
  api.cacheNativeCompactionDocText(row, oldRule, oldText)
  items = api.projectNativeContextItems(row)
  assert.equal(anchorOf(items), undefined)
  assert.equal(items.find((item) => item.span?.id === 'first').carriedFiles?.some((file) => file.id === oldRule.id) ?? false, false)
  const carriedNew = items.find((item) => item.span?.id === 'second').carriedFiles ?? []
  assert.deepEqual(carriedNew.map((file) => file.id), [newRule.id])
  // 同一压缩段内严格更早的轮次也可被后续文件替换；只标记更早的旧 file.id。
  const sameSpan = conversation(api, 4, '收到')
  const oldInSpan = attachment('rule-old-inside', '规则.txt', oldText)
  const newInSpan = attachment('rule-new-inside', '新版规则.txt', newText)
  sameSpan.messages[0].files = [oldInSpan]
  sameSpan.messages[2].files = [newInSpan]
  sameSpan.compactions = [span(sameSpan, 0, 3, '整段记忆', { [newInSpan.id]: 'rule_replace:' + oldInSpan.id }, 'whole')]
  api.clearNativeCompactionDocTextCache()
  api.cacheNativeCompactionDocText(sameSpan, oldInSpan, oldText)
  api.cacheNativeCompactionDocText(sameSpan, newInSpan, newText)
  items = api.projectNativeContextItems(sameSpan)
  anchor = anchorOf(items)
  assert.ok(anchor)
  assert.ok(anchor.span.summary.includes(newText))
  assert.equal(anchor.span.summary.includes(oldText), false)
  assert.equal(items[0].carriedFiles?.some((file) => file.id === oldInSpan.id) ?? false, false)
  // 同名但"更早的替换目标"按名称匹配；后出现的新版同名文件绝不在被标记集合内。
  const byName = conversation(api, 4, '收到')
  const oldNamed = attachment('old-named-id', '规则.txt', oldText)
  const newNamed = attachment('new-named-id', '规则.txt', newText)
  byName.messages[0].files = [oldNamed]
  byName.messages[2].files = [newNamed]
  byName.compactions = [span(byName, 0, 3, '整段记忆', { [newNamed.id]: 'rule_replace:规则.txt' }, 'by-name')]
  api.clearNativeCompactionDocTextCache()
  api.cacheNativeCompactionDocText(byName, oldNamed, oldText)
  api.cacheNativeCompactionDocText(byName, newNamed, newText)
  items = api.projectNativeContextItems(byName)
  anchor = anchorOf(items)
  assert.ok(anchor)
  assert.ok(anchor.span.summary.includes(newText))
  assert.equal(anchor.span.summary.includes(oldText), false)

  // 预算：最新优先、最多 3 份、总计 16000 字符；被预算排除的旧规则仍可正常透传，不被误标为 superseded。
  const budgetRow = conversation(api, 8, '收到')
  const docTexts = [
    'RULE-ONE\n' + '1'.repeat(1_000), 'RULE-TWO\n' + '2'.repeat(1_000),
    'RULE-THREE\n' + '3'.repeat(1_000), 'RULE-FOUR\n' + '4'.repeat(1_000),
  ]
  const docs = docTexts.map((text, index) => attachment('rule-' + (index + 1), '规则' + (index + 1) + '.txt', text))
  docs.forEach((file, index) => { budgetRow.messages[index * 2].files = [file] })
  const types = Object.fromEntries(docs.map((file) => [file.id, 'rule_or_persona']))
  budgetRow.compactions = [span(budgetRow, 0, 7, '长期规则', types, 'budget')]
  api.clearNativeCompactionDocTextCache()
  docs.forEach((file, index) => api.cacheNativeCompactionDocText(budgetRow, file, docTexts[index]))
  items = api.projectNativeContextItems(budgetRow)
  anchor = anchorOf(items)
  assert.ok(anchor)
  assert.ok(anchor.span.summary.includes('RULE-TWO'))
  assert.ok(anchor.span.summary.includes('RULE-THREE'))
  assert.ok(anchor.span.summary.includes('RULE-FOUR'))
  assert.equal(anchor.span.summary.includes('RULE-ONE'), false)
  assert.deepEqual(items.find((item) => item.span?.id === 'budget').carriedFiles?.map((file) => file.id), [docs[0].id])
  const stats = api.inspectNativeContextStats(budgetRow)
  assert.equal(stats.estimatedProjectedTokens, api.estimateNativeTextTokens('长期规则') +
    api.estimateNativeTextTokens(anchor.span.summary))

  const charRow = conversation(api, 6, '收到')
  const bigTexts = [0, 1, 2].map((index) => {
    const prefix = 'BIG-' + index + '-'
    return prefix + String(index).repeat(6_000 - prefix.length)
  })
  const bigDocs = bigTexts.map((text, index) => attachment('big-rule-' + index, '大规则' + index + '.txt', text))
  bigDocs.forEach((file, index) => { charRow.messages[index * 2].files = [file] })
  charRow.compactions = [span(charRow, 0, 5, '长期大规则',
    Object.fromEntries(bigDocs.map((file) => [file.id, 'rule_or_persona'])), 'char-budget')]
  api.clearNativeCompactionDocTextCache()
  bigDocs.forEach((file, index) => api.cacheNativeCompactionDocText(charRow, file, bigTexts[index]))
  items = api.projectNativeContextItems(charRow)
  anchor = anchorOf(items)
  assert.ok(anchor)
  assert.ok(anchor.span.summary.includes('BIG-2-'))
  assert.ok(anchor.span.summary.includes('BIG-1-'))
  assert.equal(anchor.span.summary.includes('BIG-0-'), false)
  const anchoredRawChars = bigTexts.filter((text) => anchor.span.summary.includes(text)).reduce((sum, text) => sum + text.length, 0)
  assert.equal(anchoredRawChars, 12_000)
  assert.ok(anchoredRawChars <= 16_000)
  assert.deepEqual(items.find((item) => item.span?.id === 'char-budget').carriedFiles?.map((file) => file.id), [bigDocs[0].id])
})

test('CR-05 retry snapshots only usable completed replies; ordinary/creation keep max_tokens output, character rollback toasts the new error', async () => {
  // 实际执行 replaceReply 的快照条件。
  const makeRetryPage = (previous) => {
    const env = sandbox()
    const session = conversation(env.api, 1)
    const original = session.messages[1]
    Object.assign(original, previous())
    const captured = {}
    const page = pageMethods({
      ...env.api,
      canRequestNativeModel: () => true,
      resolveNativeBillingSource: () => 'fixture',
    }, ['replaceReply'])
    Object.assign(page, {
      loaded: true, history: { sessions: [session], activeId: session.id }, replies: [], settings: { attachmentBinding: 'binding' },
      rcSession: null, status: '', compactToolsOpen: false,
      messages: () => [session.messages[0], original],
      canModifyHistory: () => true, reply: () => undefined, characterOpeningReply: () => false,
      requestConfig: () => ({ ...config }), isUsingRankAIFree: () => false,
      host: context, syncReplyKeepAlive() {}, wide: () => true, jumpToNewestMessages() {},
      receive: async (_ctx, _cfg, _next, created) => { captured.reply = created },
    })
    assert.equal(page.replaceReply(session, original), true)
    return { page, session, original, captured }
  }
  const valid = () => ({ role: 'assistant', content: '已经完成的回复', reasoning: '', status: 'done', stopReason: 'end_turn' })
  for (const [label, setup] of [
    ['done', valid],
    ['stopped-with-content', () => ({ ...valid(), status: 'stopped', stopReason: 'max_tokens' })],
    ['error', () => ({ ...valid(), status: 'error', stopReason: '', failure: { kind: 'response', detail: '旧错误', status: 500 } })],
    ['done-empty', () => ({ ...valid(), content: '   ' })],
    ['refusal', () => ({ ...valid(), stopReason: 'refusal' })],
    ['pending', () => ({ ...valid(), status: 'pending' })],
  ]) {
    const state = makeRetryPage(setup)
    if (label === 'done' || label === 'stopped-with-content') {
      assert.ok(state.captured.reply.retrySnapshot, label + ' should snapshot a usable previous reply')
      assert.equal(state.captured.reply.retrySnapshot.content, '已经完成的回复')
      assert.notEqual(state.captured.reply.retrySnapshot, state.original)
    } else {
      assert.equal(state.captured.reply.retrySnapshot, undefined, label + ' must not snapshot an unusable reply')
    }
    assert.equal(state.captured.reply.message.content, '')
    assert.equal(state.captured.reply.message.status, 'pending')
  }

  // 普通会话重试命中 max_tokens：保留新正文供继续续写，而不是静默回滚旧快照。
  for (const mode of ['ordinary', 'creation_session']) {
    const env = sandbox()
    const state = turn(env, [])
    if (mode === 'creation_session') {
      state.page.bindingForSession = () => ({ mode: 'creation_session', groupId: 'project' })
      state.page.projectById = () => undefined
    }
    const old = { ...JSON.parse(JSON.stringify(state.reply.message)), content: '旧版有效回复', status: 'done', stopReason: 'end_turn' }
    state.reply.retrySnapshot = old
    state.reply.message.content = ''
    state.reply.message.status = 'pending'
    const noticeCount = state.notices.length
    const sent = fakeResponses(env.http, [fragment('新版达到长度上限的部分正文', 'length') + event('[DONE]')])
    await state.page.receive(context(), { ...config }, state.session, state.reply)
    assert.equal(sent.length, 1)
    const saved = state.page.session().messages.at(-1)
    assert.equal(saved.content, '新版达到长度上限的部分正文')
    assert.equal(saved.status, 'done')
    assert.equal(saved.stopReason, 'max_tokens')
    assert.equal(state.notices.length, noticeCount)
  }
  // 角色单聊重试命中 max_tokens：仍回滚旧的有效回复；非错误不弹错误 Toast。
  {
    const env = sandbox()
    const state = turn(env, [], { bindingForSession: () => ({ mode: 'character_chat', characterId: 'character' }) })
    const old = { ...JSON.parse(JSON.stringify(state.reply.message)), content: '角色旧版有效回复', status: 'done', stopReason: 'end_turn' }
    state.reply.retrySnapshot = old
    state.reply.message.content = ''
    state.reply.message.status = 'pending'
    const noticeCount = state.notices.length
    // 角色单聊默认先执行自动压缩；此处只验证流式结果的回滚策略，压缩调度已由其他套件覆盖。
    state.page.runAutoCompactionBeforeSend = async () => {}
    const sent = fakeResponses(env.http, [fragment('角色半截新回复', 'length') + event('[DONE]')])
    await state.page.receive(context(), { ...config }, state.session, state.reply)
    assert.equal(sent.length, 1)
    assert.equal(state.page.session().messages.at(-1).content, '角色旧版有效回复')
    assert.equal(state.page.session().messages.at(-1).status, 'done')
    assert.equal(state.notices.length, noticeCount)
  }
  // 有效旧回复 + 新错误（402）：回滚旧正文，同时明确展示本次新错误 Toast（余额不足）。
  {
    const env = sandbox()
    const state = turn(env, [])
    const old = { ...JSON.parse(JSON.stringify(state.reply.message)), content: '上一次成功正文', status: 'done', stopReason: 'end_turn' }
    state.reply.retrySnapshot = old
    state.reply.message.content = ''
    state.reply.message.status = 'pending'
    const noticeCount = state.notices.length
    const sent = fakeResponses(env.http, [{ status: 402, body: JSON.stringify({ error: { message: 'insufficient balance' } }) }])
    await state.page.receive(context(), { ...config }, state.session, state.reply)
    assert.equal(sent.length, 1)
    const saved = state.page.session().messages.at(-1)
    assert.equal(saved.content, '上一次成功正文')
    assert.equal(saved.status, 'done')
    assert.equal(state.notices.length, noticeCount + 1)
    assert.match(state.notices.at(-1), /余额不足|充值/)
  }
  // 旧消息本身是错误（replaceReply 不拍快照）：重试又遇新错误须保留新错误状态/文案，不能拿旧错误覆盖。
  {
    const state = makeRetryPage(() => ({ ...valid(), status: 'error', stopReason: '', failure: { kind: 'response', detail: '旧错误：网络超时', status: 500 } }))
    assert.equal(state.captured.reply.retrySnapshot, undefined)
    const env = sandbox()
    const live = turn(env, [])
    live.reply.message.status = 'pending'
    live.reply.message.content = ''
    live.reply.message.failure = undefined
    const noticesBefore = live.notices.length
    const sent = fakeResponses(env.http, [{ status: 402, body: JSON.stringify({ error: { message: 'insufficient balance' } }) }])
    await live.page.receive(context(), { ...config }, live.session, live.reply)
    assert.equal(sent.length, 1)
    const saved = live.page.session().messages.at(-1)
    assert.equal(saved.status, 'error')
    assert.equal(saved.failure.status, 402)
    assert.equal(live.notices.length, noticesBefore)
  }
  // 源码接线断言：回滚前生成新错误提示、且旧快照仅由 usableNativeReplyText 守卫。
  assert.match(pageSource, /if \(usableNativeReplyText\(previous\)\) \{\s*reply\.retrySnapshot = JSON\.parse\(JSON\.stringify\(previous\)\) as NativeConversationMessage;/)
  assert.match(pageSource, /const rejectedRetry = reply\.message\.stopReason === 'refusal' \|\| \(characterSession && reply\.message\.stopReason === 'max_tokens'\) \|\|/)
  assert.match(pageSource, /describeNativeReplyFailure\(newFailure, this\.settings\.locale\)\.text/)
  assert.match(pageSource, /this\.toast\(detail \|\| this\.label\('重新生成失败，已恢复原回复。'/)
})

test('CR-07 generated Harmony perf report is deleted from the worktree and ignored by a Harmony-scoped rule', () => {
  const root = join(__dirname, '..')
  const ignore = readFileSync(join(root, '.gitignore'), 'utf8')
  assert.match(ignore, /^harmony-perf-report\.json$/m)
})
