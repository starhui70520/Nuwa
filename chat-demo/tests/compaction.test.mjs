/**
 * 模块职责：长对话上下文批量压缩（Compaction）的 Token 估算、摘要质量准入、并发 Worker 乱序合并、用户手改冲突保护、计费熔断、隐私脱敏日志与 413 二分降级测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`，测试 `compaction.ts`、`compactionConsent.ts`、`store.ts`、`sessionStore.ts`、`db.ts`、`drafts.ts`、`settings.ts` 与 `errorLog.ts`。
 * 核心约束：
 * 1. 仅 `finish_reason === 'stop'`、非空白（剔除关键词注释后仍有正文）且包装后总 Token 严格小于原文估算的完整摘要才被接纳；
 * 2. 并发 Worker 完成顺序无关，且绝不覆盖压缩期间用户手动编辑的摘要（报 `changed` 保留人工版本）；
 * 3. 遇到鉴权失败、计费网关 4xx/5xx、断流或尾随错误帧时立即触发熔断（停止未发任务并 abort 在途兄弟 Worker），诊断日志严禁包含会话 ID、提示词、错误原文或 IP；
 * 4. 仅明确的输入超长拒绝（413 / `context_length_exceeded` / `Input is too long`）才允许二分拆分子区间，且子请求序列化体积必须严格小于父请求。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { conversation, memory } from './fixtures.mjs'

const {
  estimateWrappedSummary,
  estimateAttachmentTokens,
  detectCompactionFormatFingerprint,
  generateCompactionSpan,
  inspectContextStats,
  missingCompactionFormatTokens,
  refreshCompactionEstimates,
  retryCompactionTargets,
  selectBatchCompactionTargets,
} = await import('../src/services/chat/compaction.ts')
const store = await import('../src/services/chat/store.ts')
const { setDraftText } = await import('../src/services/chat/drafts.ts')
const { useSettings } = await import('../src/services/settings.ts')
const { getAppLogs, clearAppLogs } = await import('../src/services/errorLog.ts')
globalThis.window = { setTimeout: () => 0, clearTimeout() {} }
globalThis.document = { visibilityState: 'hidden' }
const { setPlatformCompactionEnabled } = await import('../src/services/chat/compactionConsent.ts')
useSettings.setState({
  authMode: 'api-key',
  apiKey: 'synthetic',
  apiBaseUrl: 'https://offline.invalid/v1',
})
setPlatformCompactionEnabled(true)
const signal = new AbortController().signal

/** 构造标准 OpenAI SSE 流式响应桩（可选携带 `usage` 与 `[DONE]` 终止符）。 */
function response(text, finish = 'stop', done = true, usage) {
  const choices = [{ delta: { content: text }, finish_reason: finish }]
  return new Response(
    'data: ' + JSON.stringify({ choices, usage }) + '\n\n' + (done ? 'data: [DONE]\n\n' : ''),
    { headers: { 'Content-Type': 'text/event-stream' } }
  )
}

/** 挂载 `/chat/completions` 请求拦截器并返回累计调用次数读取器。 */
function mockReplies(handler) {
  let calls = 0
  globalThis.fetch = async (url, options) => {
    if (!String(url).includes('/chat/completions')) throw new Error('not a chat endpoint')
    return handler(calls++, String(url), JSON.parse(options.body), options.signal)
  }
  return () => calls
}

/** 初始化含指定轮数（每轮 200 字中文）与初始压缩片段的活跃测试会话，返回最新缓存读取闭包。 */
function setup(id, count, spans) {
  const session = conversation(id, count, { text: '甲'.repeat(200) })
  session.compactions = spans
  store.useChatStore.setState({
    ready: true,
    activeId: id,
    sessions: [session],
    sessionCache: { [id]: session },
  })
  return () => store.useChatStore.getState().sessionCache[id]
}

/** 验证旧版摘要重算、未覆盖历史缺口计数与真实实测 `usage` 输入 Token（含缓存命中）统计彼此独立且版本对齐。 */
test('legacy summary estimates, history projection, raw gaps and last measured input remain independent', () => {
  const session = conversation('legacy', 725, { text: '甲'.repeat(1512) })
  const reply = session.messages.at(-1)
  reply.usage = { input_tokens: 150000, cache_read_input_tokens: 350000, output_tokens: 99 }
  const before = inspectContextStats(session.messages)
  session.compactions = [
    { ...memory(1, 400, '甲'.repeat(1000)), summaryTokensEstimate: 1500, editedByUser: true },
    memory(451, 600),
  ]
  const updated = refreshCompactionEstimates(session)
  assert.deepEqual(updated.compactions[0], {
    ...session.compactions[0],
    summaryTokensEstimate: 800,
  })
  assert.equal(refreshCompactionEstimates(updated), updated)
  const current = inspectContextStats(session.messages, session.compactions, 1000)
  assert.equal(current.lastRequestInput, 500000)
  assert.equal(current.uncompactedCount, 175)
  assert.equal(current.uncoveredEarlier, 50)
  assert.equal(current.estimatedProjectedTokens, current.uncompactedTokens + 802)
  assert.ok(current.estimatedProjectedTokens < before.estimatedProjectedTokens)
  assert.equal(current.effectiveTokens, current.estimatedProjectedTokens)
  reply.requestContext = { revision: current.revision }
  assert.equal(
    inspectContextStats(session.messages, session.compactions, 1000).effectiveTokens,
    500000
  )
  reply.usage = undefined
  assert.equal(
    inspectContextStats(session.messages, session.compactions).lastRequestInput,
    undefined
  )
})

/** 验证截断、内容过滤、缺终止符、纯关键词空摘要及负收益超长摘要全部被拒绝，仅有效正收益摘要与关键词被解析保留。 */
test('only complete, nonempty summaries reducing the full wrapped cost are accepted', async () => {
  const target = selectBatchCompactionTargets(
    conversation('valid', 20, { text: '甲'.repeat(200) }).messages
  )[0]
  for (const [text, finish, done, reason] of [
    ['半句', 'length', true, 'truncated'],
    ['拒答', 'content_filter', true, 'truncated'],
    ['半句', null, false],
    ['半句', null, true],
    [' ', 'stop', true, 'empty'],
    ['<!-- KEYWORDS: 甲乙 -->', 'stop', true, 'empty'],
    ['<!-- KEYWORDS: -->', 'stop', true, 'empty'],
    ['大'.repeat(10000), 'stop', true, 'noGain'],
  ]) {
    mockReplies(() => response(text, finish, done))
    await assert.rejects(
      generateCompactionSpan(target, 'manual', signal),
      (error) => !reason || error.reason === reason
    )
  }
  mockReplies(
    () =>
      new Response(
        'data: partial\n\ndata: {"choices":[{"delta":{"content":"x"},"finish_reason":"stop"}]}\n\n'
      )
  )
  await assert.rejects(generateCompactionSpan(target, 'manual', signal))
  mockReplies(() => response('摘要\n<!-- KEYWORDS: 甲乙、乙丙 -->'))
  const result = await generateCompactionSpan(target, 'manual', signal)
  assert.equal(result.summary, '摘要')
  assert.deepEqual(result.keywords, ['甲乙', '乙丙'])
  assert.ok(estimateWrappedSummary(result, target) < target.originalTokensEstimate)
  const tiny = selectBatchCompactionTargets(conversation('tiny', 4).messages)[0]
  assert.ok(result.summaryTokensEstimate < tiny.originalTokensEstimate)
  assert.ok(estimateWrappedSummary(result, tiny) >= tiny.originalTokensEstimate)
  await assert.rejects(generateCompactionSpan(tiny, 'manual', signal), { reason: 'noGain' })
})

test('format fingerprint rejects a summary that explains syntax instead of preserving it', async () => {
  const fingerprint = detectCompactionFormatFingerprint([
    '## 标题',
    '- 列表项',
    '| A | B |',
    '|---|---|',
    '```mermaid',
    'flowchart TD',
    'A --> B',
    '```',
    '$x^2$',
  ].join('\n'))
  assert.deepEqual(fingerprint, {
    heading: true,
    list: true,
    table: true,
    fencedCode: true,
    mermaid: true,
    latex: true,
  })
  assert.deepEqual(missingCompactionFormatTokens('包含标题、列表、表格、Mermaid 和公式。', fingerprint), [
    'heading',
    'list',
    'table',
    'fencedCode',
    'mermaid',
    'latex',
  ])

  const source = conversation('format-reject', 20, { text: '普通正文' })
  source.messages[0].content = '## 原始标题\n- 原始列表\n```mermaid\nflowchart TD\nA --> B\n```\n$x$'
  const target = selectBatchCompactionTargets(source.messages)[0]
  mockReplies(() => response('模型把格式改写成说明'))
  await assert.rejects(generateCompactionSpan(target, 'manual', signal), { reason: 'format' })
})

test('attachment token estimates include bounded carried files and exclude memory-disabled files', () => {
  assert.equal(
    estimateAttachmentTokens([
      { id: 'image', name: 'image.png', size: 20_000_000, isImage: true, mimeType: 'image/png', serverId: null },
      { id: 'doc', name: 'doc.txt', size: 4_000, isImage: false, mimeType: 'text/plain', serverId: null },
      { id: 'unknown', name: 'unknown.bin', size: 0, isImage: false, mimeType: '', serverId: null },
      { id: 'excluded', name: 'excluded.pdf', size: 8_000, isImage: false, mimeType: 'application/pdf', serverId: null, excludeFromMemory: true },
    ]),
    2_048 + 1_000 + 512,
  )
})

/** 验证批处理部分失败时未成功区间保留完整原文，且后续显式重试仅针对缺口区间发起请求。 */
test('partial batch leaves the failed range in full and retry touches only that range', async () => {
  const current = setup('partial', 90)
  const calls = mockReplies((i) => response('摘要' + i, i === 1 ? 'length' : 'stop'))
  const first = await store.compactSession('partial')
  assert.equal(first.status, 'partial')
  assert.equal(first.total, 3)
  assert.equal(first.succeeded, 2)
  const saved = current().compactions.slice()
  const report = current().compactionReport
  assert.equal(report.failures.length, 1)
  assert.equal(report.failures[0].reason, 'truncated')
  assert.ok(report.after < report.before)
  const gaps = retryCompactionTargets(current().messages, current())
  assert.deepEqual(
    gaps.map((item) => [item.startRoundNumber, item.endRoundNumber]),
    [[41, 61]]
  )
  assert.equal(inspectContextStats(current().messages, saved).uncoveredEarlier, 21)
  assert.equal(
    (await store.compactSession('partial', 'manual', undefined, undefined, false, true)).status,
    'success'
  )
  assert.equal(calls(), 4)
  assert.ok(saved.every((span) => current().compactions.includes(span)))
  assert.equal(retryCompactionTargets(current().messages, current()).length, 0)
})

/** 验证乱序返回的并发压缩 Worker 互不丢数据，且无法覆盖压缩进行中用户手动修改的记忆文本。 */
test('out-of-order workers preserve one another and never replace a concurrent manual edit', async () => {
  const current = setup('workers', 165)
  mockReplies(async (i) => {
    await new Promise((resolve) => setTimeout(resolve, [0, 30, 15, 1][i] ?? 0))
    return response('摘要' + i)
  })
  const first = await store.compactSession('workers')
  assert.equal(first.status, 'success')
  assert.equal(current().compactions.length, first.total)
  assert.ok(first.total >= 4)
  const edited = setup('concurrent', 30, [memory(1, 4)])
  const started = Promise.withResolvers()
  const finished = Promise.withResolvers()
  mockReplies(async () => {
    started.resolve()
    await finished.promise
    return response('晚到摘要')
  })
  const pending = store.compactSession('concurrent')
  await started.promise
  store.updateCompactionSummary('concurrent', 'span-1', '人工保留')
  finished.resolve()
  assert.equal((await pending).status, 'failed')
  assert.equal(edited().compactions[0].summary, '人工保留')
  assert.equal(edited().compactions.length, 1)
  assert.equal(edited().compactionReport.failures[0].reason, 'changed')
})

/** 验证强制重压缩替换时仅清理被成功新区间完全覆盖且未经用户手改的已停用旧片段。 */
test('successful replacement only purges fully covered unedited disabled ranges', async () => {
  const disabled = { ...memory(1, 10), disabled: true }
  const edited = { ...memory(11, 30), disabled: true, editedByUser: true }
  const failed = { ...memory(42, 60), disabled: true }
  const current = setup('purge', 75, [disabled, edited, failed])
  mockReplies((i) => response('替换', i === 0 ? 'stop' : 'length'))
  const outcome = await store.compactSession('purge', 'manual', undefined, undefined, true)
  assert.equal(outcome.status, 'partial')
  assert.deepEqual(
    current().compactions.filter((item) => item.disabled),
    [edited, failed]
  )
})

/** 验证 401 熔断首败即停、完整保留原文，且应用错误日志零敏感信息（会话名、提问内容、文件名、IP、网关域名）泄露。 */
test('circuit breaker keeps all source text and diagnostics exclude IDs, endpoint, errors and prompts', async () => {
  clearAppLogs()
  const current = setup('private-session', 90)
  current().messages[0].content = 'sensitive question'
  const calls = mockReplies(
    () => new Response('{"error":{"message":"secret-contract.pdf 192.0.2.10"}}', { status: 401 })
  )
  assert.equal((await store.compactSession('private-session')).status, 'failed')
  assert.equal(calls(), 1)
  assert.equal(current().compactionReport.failures.length, 3)
  assert.equal(current().compactions, undefined)
  assert.equal(current().compactionReport.after, current().compactionReport.before)
  const logs = JSON.stringify(getAppLogs())
  assert.match(logs, /chat.compaction/)
  assert.doesNotMatch(
    logs,
    /private-session|sensitive question|secret-contract|192\.0\.2|rankchord|uuid-/
  )
})

/** 验证各类可能产生计费争议的 HTTP 错误、网络断连、流截断与尾随 SSE 错误均在首请求后立即停止整批队列。 */
test('an ambiguous paid request stops the batch after one send and retains every unprocessed range', async () => {
  const cases = [
    ...[400, 408, 422, 429, 500, 503, 504].map((status) => [
      String(status),
      () => Response.json({ error: { message: 'Unsupported request field' } }, { status }),
    ]),
    [
      'network',
      () => {
        throw new Error('offline')
      },
    ],
    ['truncated-stream', () => response('partial', null, false)],
    [
      'late-stream-error',
      () =>
        new Response(
          'data: {"choices":[{"delta":{"content":"partial"},"finish_reason":"stop"}]}\n\n' +
            'data: [DONE]\n\nevent: error\ndata: {"message":"failed"}',
          { headers: { 'Content-Type': 'text/event-stream' } }
        ),
    ],
  ]
  for (const [tag, reply] of cases) {
    const id = 'paid-' + tag
    const current = setup(id, 90)
    const original = current().messages
    const calls = mockReplies(reply)
    const outcome = await store.compactSession(id)
    assert.equal(calls(), 1, tag)
    assert.equal(outcome.status, 'failed')
    assert.equal(outcome.total, 3)
    assert.equal(outcome.succeeded, 0)
    assert.equal(current().compactions, undefined)
    assert.equal(current().messages, original)
    assert.deepEqual(
      current().compactionReport.failures.map((item) => item.reason),
      ['request', 'cancelled', 'cancelled']
    )
    assert.equal(retryCompactionTargets(current().messages, current()).length, 3)
  }
})

/** 验证部分成功的压缩前缀持久化至 IndexedDB 后，自动发送不会盲目重试失败缺口，直至用户显式修复缺口。 */
test('a completed batch prefix survives IndexedDB reload and automatic sends wait for explicit gap repair', async () => {
  const { sessionWrites } = await import('../src/services/chat/sessionStore.ts')
  const { loadSession } = await import('../src/services/chat/db.ts')
  const id = 'manual-repair-after-reload'
  const current = setup(id, 90)
  useSettings.setState({ autoCompactEnabled: true })
  current().autoCompact = true
  const calls = mockReplies((i) =>
    i === 1 ? Response.json({}, { status: 429 }) : response('摘要' + i)
  )
  const result = await store.compactSession(id)
  assert.equal(result.status, 'partial')
  assert.equal(result.errorCode, 429)
  assert.equal(result.succeeded, 1)
  assert.equal(calls(), 2)
  const accepted = structuredClone(current().compactions[0])
  await sessionWrites.waitForWrites(id)
  const saved = await loadSession(id)
  assert.deepEqual(saved.compactions, [accepted])
  assert.deepEqual(
    saved.compactionReport.failures.map((entry) => entry.reason),
    ['request', 'cancelled']
  )
  store.useChatStore.setState({ sessionCache: { [id]: saved } })
  assert.equal((await store.compactSession(id, 'auto')).status, 'empty')
  assert.equal(calls(), 2)
  assert.equal(
    (await store.compactSession(id, 'manual', undefined, undefined, false, true)).status,
    'success'
  )
  assert.equal(calls(), 4)
  assert.deepEqual(current().compactions[0], accepted)
  assert.equal(current().compactionReport.failures.length, 0)
  const expanded = conversation(id, 145, { text: '甲'.repeat(200) })
  store.useChatStore.setState({
    sessionCache: { [id]: { ...current(), messages: expanded.messages } },
  })
  assert.equal((await store.compactSession(id, 'auto')).status, 'success')
  assert.ok(calls() > 4)
})

/** 验证多并发 Worker 下任一计费请求超时（504）立即通过 AbortSignal 取消其余在途请求且不再拉起新分段。 */
test('a paid batch failure aborts other in-flight requests without starting another queued range', async () => {
  const current = setup('halt-workers', 270)
  const calls = mockReplies(async (i, _url, _body, signal) => {
    if (i === 0) return response('opening')
    if (i === 1) return Response.json({}, { status: 504 })
    if (!signal.aborted)
      await new Promise((resolve) => signal.addEventListener('abort', resolve, { once: true }))
    throw new Error('cancelled')
  })
  const result = await store.compactSession('halt-workers')
  assert.equal(result.status, 'partial')
  assert.equal(result.errorCode, 504)
  assert.equal(result.succeeded, 1)
  assert.ok(result.total > 4)
  assert.ok(calls() >= 2 && calls() <= 4)
  assert.equal(current().compactions.length, 1)
  assert.equal(current().compactionReport.failures.length, result.total - 1)
  assert.equal(
    current().compactionReport.failures.filter((entry) => entry.reason === 'request').length,
    1
  )
})

/** 验证仅 413 或明确上下文长度超限错误才触发区间二分降级，并断言拆分后的每个子请求字节数严格减小。 */
test('only an explicit input rejection permits smaller compaction requests', async () => {
  for (const [status, message] of [
    [413, ''],
    [400, 'context_length_exceeded'],
    [422, 'Input is too long'],
  ]) {
    const id = 'split-' + status
    const current = setup(id, 30)
    const bytes = []
    const calls = mockReplies((i, _url, body) => {
      bytes.push(Buffer.byteLength(JSON.stringify(body)))
      return i === 0 ? Response.json({ error: { message } }, { status }) : response('short')
    })
    const outcome = await store.compactSession(id)
    assert.equal(outcome.status, 'success')
    assert.equal(calls(), 3)
    assert.equal(current().compactions.length, 2)
    assert.ok(bytes.slice(1).every((size) => size < bytes[0]))
  }
})

/** 验证 413 之后才迟到落盘的大附件原件不能令拆分后的子请求线体积反超原父请求。 */
test('an attachment becoming available after a 413 cannot make a split child exceed the original wire size', async () => {
  const { saveFiles } = await import('../src/services/chat/db.ts')
  const current = setup('size-check', 30)
  const file = {
    id: 'late-file',
    name: 'late.txt',
    size: 36000,
    isImage: false,
    mimeType: 'text/plain',
    serverId: null,
  }
  current().messages[0].files = [file]
  const bytes = []
  const calls = mockReplies(async (i, _url, body) => {
    bytes.push(Buffer.byteLength(JSON.stringify(body)))
    if (i === 0) {
      await saveFiles([
        { id: file.id, blob: new Blob(['甲'.repeat(12000)], { type: 'text/plain' }) },
      ])
      return Response.json({}, { status: 413 })
    }
    return response('short')
  })
  const result = await store.compactSession('size-check')
  assert.equal(result.status, 'partial')
  assert.equal(calls(), 2)
  assert.ok(bytes[1] < bytes[0])
  assert.equal(current().compactionReport.failures.length, 1)
  assert.equal(current().compactionReport.failures[0].startMessageId, current().messages[0].id)
})

/** 验证输出长度耗尽（`length`）、内容审核（`content_filter`）或模型拒答（`refusal`）不触发输入二分拆分。 */
test('completed refusals and output length limits stay uncompressed without triggering input splits', async () => {
  for (const finish of ['length', 'content_filter', 'refusal']) {
    const current = setup('terminal-' + finish, 30)
    current().autoCompact = true
    const calls = mockReplies(() => response('partial', finish))
    assert.equal((await store.compactSession(current().id)).status, 'failed')
    assert.equal(current().compactionReport.failures[0].reason, 'truncated')
    assert.equal(current().compactions, undefined)
    assert.equal((await store.compactSession(current().id, 'auto')).status, 'empty')
    assert.equal(calls(), 1)
  }
})

/** 验证发送消息前触发的自动压缩批次 ID 关联至紧随其后的真实对话请求，且 OpenAI `prompt_tokens` 不重复累加缓存命中数。 */
test('automatic compaction links its batch to the following real request and does not double-count cached usage', async () => {
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'openai',
    apiBaseUrl: 'https://offline.invalid/v1',
    apiKey: 'synthetic',
    autoCompactEnabled: true,
  })
  const current = setup('automatic', 25)
  current().autoCompact = true
  setDraftText('automatic', 'new question')
  let payload
  const calls = mockReplies((_, url, body) => {
    if (!url.includes('offline.invalid')) return response('已压缩')
    payload = JSON.stringify(body.messages)
    return response('回复', 'stop', true, {
      prompt_tokens: 9200,
      prompt_cache_hit_tokens: 8900,
      completion_tokens: 15,
    })
  })
  assert.equal(store.sendMessage('automatic'), true)
  await new Promise((resolve) => {
    if (!store.useChatStore.getState().streaming.automatic) return resolve()
    const stop = store.useChatStore.subscribe((state) => {
      if (!state.streaming.automatic) {
        stop()
        resolve()
      }
    })
  })
  assert.equal(calls(), 2)
  assert.match(payload, /已压缩/)
  assert.match(payload, /new question/)
  const reply = current().messages.at(-1)
  assert.equal(reply.status, 'done')
  assert.equal(reply.requestContext.batchId, current().compactionReport.id)
  assert.equal(
    inspectContextStats(current().messages, current().compactions).lastRequestInput,
    9200
  )
})
