import test from 'node:test'
import assert from 'node:assert/strict'
import { conversation, memory } from './fixtures.mjs'

const {
  estimateWrappedSummary,
  generateCompactionSpan,
  inspectContextStats,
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
const signal = new AbortController().signal

function response(text, finish = 'stop', done = true, usage) {
  const choices = [{ delta: { content: text }, finish_reason: finish }]
  return new Response(
    'data: ' + JSON.stringify({ choices, usage }) + '\n\n' + (done ? 'data: [DONE]\n\n' : ''),
    { headers: { 'Content-Type': 'text/event-stream' } }
  )
}

function mockReplies(handler) {
  let calls = 0
  globalThis.fetch = async (url, options) => {
    if (!String(url).includes('/chat/completions')) throw new Error('not a chat endpoint')
    return handler(calls++, String(url), JSON.parse(options.body), options.signal)
  }
  return () => calls
}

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
    summaryTokensEstimate: 650,
  })
  assert.equal(refreshCompactionEstimates(updated), updated)
  const current = inspectContextStats(session.messages, session.compactions, 1000)
  assert.equal(current.lastRequestInput, 500000)
  assert.equal(current.uncompactedCount, 175)
  assert.equal(current.uncoveredEarlier, 50)
  assert.equal(current.estimatedProjectedTokens, current.uncompactedTokens + 652)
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
    [[41, 80]]
  )
  assert.equal(inspectContextStats(current().messages, saved).uncoveredEarlier, 40)
  assert.equal(
    (await store.compactSession('partial', 'manual', undefined, undefined, false, true)).status,
    'success'
  )
  assert.equal(calls(), 4)
  assert.ok(saved.every((span) => current().compactions.includes(span)))
  assert.equal(retryCompactionTargets(current().messages, current()).length, 0)
})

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
