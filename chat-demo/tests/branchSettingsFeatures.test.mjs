import assert from 'node:assert/strict'
import test from 'node:test'
import './fixtures.mjs'

const { buildAnthropicBody } = await import('../src/services/api/anthropic.ts')
const { buildGeminiRequestBody } = await import('../src/services/api/gemini.ts')
const { buildOpenAIChatBody } = await import('../src/services/api/openai.ts')
const { deleteBranch, pruneOtherBranches } = await import('../src/services/chat/branches.ts')
const {
  detectCompactionFormatFingerprint,
  formatTranscriptForCompaction,
  readCompactionSummary,
} = await import('../src/services/chat/compaction.ts')
const { toRequestMessages } = await import('../src/services/chat/reply.ts')
const {
  setIncludeTimeContext,
  setMaxOutputTokens,
  useSettings,
} = await import('../src/services/settings.ts')

const makeUser = (id, content, extra = {}) => ({
  id,
  role: 'user',
  content,
  files: [],
  createdAt: 1,
  ...extra,
})

const makeAssistant = (id, text, extra = {}) => ({
  id,
  role: 'assistant',
  blocks: [{ type: 'text', text }],
  status: 'done',
  createdAt: 2,
  ...extra,
})

test('includeTimeContext and maxOutputTokens settings persist and clamp safely', () => {
  assert.equal(useSettings.getState().includeTimeContext, true)
  assert.equal(useSettings.getState().maxOutputTokens, null)

  setIncludeTimeContext(false)
  assert.equal(useSettings.getState().includeTimeContext, false)
  setIncludeTimeContext(true)
  assert.equal(useSettings.getState().includeTimeContext, true)

  setMaxOutputTokens(16384)
  assert.equal(useSettings.getState().maxOutputTokens, 16384)
  setMaxOutputTokens(100)
  assert.equal(useSettings.getState().maxOutputTokens, null)
  setMaxOutputTokens(200000)
  assert.equal(useSettings.getState().maxOutputTokens, null)
  setMaxOutputTokens(null)
  assert.equal(useSettings.getState().maxOutputTokens, null)
})

test('toRequestMessages suppresses both historical and current reminders when includeReminders is false', () => {
  const history = [
    makeUser('u1', '第一轮'),
    makeAssistant('a1', '旧回复', { latestReminder: '2026-12-20,星期日,上海市,Web,中文' }),
  ]
  const q = makeUser('u2', '现在是架空历第 5 年')

  const enabled = toRequestMessages(history, q, undefined, false, '2026-12-21,星期一,上海市,Web,中文', undefined, true)
  assert.equal(enabled.some((m) => m.role === 'latest_reminder'), true)

  const disabled = toRequestMessages(history, q, undefined, false, undefined, undefined, false)
  assert.equal(disabled.some((m) => m.role === 'latest_reminder'), false)
  assert.equal(JSON.stringify(disabled).includes('2026-12-20'), false)
})

test('max_tokens serializes per protocol and honors Anthropic thinking floor', () => {
  const baseReq = {
    model: 'test-model',
    system: '',
    messages: [{ role: 'user', content: 'hello' }],
    thinking: { type: 'disabled' },
  }

  assert.equal('max_tokens' in buildOpenAIChatBody(baseReq), false)
  assert.equal(buildOpenAIChatBody({ ...baseReq, max_tokens: 16384 }).max_tokens, 16384)

  assert.equal(buildGeminiRequestBody(baseReq).generationConfig, undefined)
  assert.equal(
    buildGeminiRequestBody({ ...baseReq, max_tokens: 32768 }, { enableThinking: true }).generationConfig
      ?.maxOutputTokens,
    32768
  )

  assert.equal(buildAnthropicBody(baseReq).max_tokens, 8192)
  assert.equal(buildAnthropicBody({ ...baseReq, max_tokens: 32768 }).max_tokens, 32768)
  assert.equal(
    buildAnthropicBody({ ...baseReq, thinking: { type: 'enabled' }, max_tokens: 1024 }).max_tokens,
    2048
  )
})

test('deleteBranch and pruneOtherBranches clean subtrees, compactions, and root pointers', () => {
  const session = {
    id: 's1',
    title: 'Branch test',
    createdAt: 1,
    updatedAt: 1,
    rootMessageId: 'u1',
    messages: [
      makeUser('u1', 'q1', { parentId: null, selectedChildId: 'a2' }),
      makeAssistant('a1', 'ans1', { parentId: 'u1' }),
      makeAssistant('a2', 'ans2', { parentId: 'u1', selectedChildId: 'u2' }),
      makeUser('u2', 'follow', { parentId: 'a2', selectedChildId: 'a2b' }),
      makeAssistant('a2b', 'follow-ans', { parentId: 'u2' }),
      makeAssistant('a3', 'ans3', { parentId: 'u1' }),
    ],
    compactions: [
      {
        id: 'c-keep',
        startMessageId: 'u1',
        endMessageId: 'a1',
        title: 'keep',
        summary: 's',
        source: 'manual',
        coveredRounds: 1,
        originalTokensEstimate: 100,
        summaryTokensEstimate: 20,
        createdAt: 1,
        updatedAt: 1,
      },
      {
        id: 'c-drop',
        startMessageId: 'u2',
        endMessageId: 'a2b',
        title: 'drop',
        summary: 's',
        source: 'manual',
        coveredRounds: 1,
        originalTokensEstimate: 100,
        summaryTokensEstimate: 20,
        createdAt: 1,
        updatedAt: 1,
      },
    ],
  }

  const del = deleteBranch(session, 'a2', 999)
  assert.equal(del.removedCount, 3)
  assert.deepEqual(
    del.session.messages.map((m) => m.id),
    ['u1', 'a1', 'a3']
  )
  assert.equal(del.session.messages.find((m) => m.id === 'u1')?.selectedChildId, 'a1')
  assert.deepEqual(
    del.session.compactions?.map((c) => c.id),
    ['c-keep']
  )

  const noOp = deleteBranch(del.session, 'u1', 1000)
  assert.equal(noOp.removedCount, 0)

  const pruned = pruneOtherBranches(session, 'a3', 1001)
  assert.equal(pruned.removedCount, 4)
  assert.deepEqual(
    pruned.session.messages.map((m) => m.id),
    ['u1', 'a3']
  )
  assert.equal(pruned.session.messages.find((m) => m.id === 'u1')?.selectedChildId, 'a3')
  assert.equal(pruned.session.compactions, undefined)

  const rootSession = {
    id: 's-root',
    title: 'Root',
    createdAt: 1,
    updatedAt: 1,
    rootMessageId: 'r1',
    messages: [
      makeUser('r1', 'root1', { parentId: null, selectedChildId: 'r1a' }),
      makeAssistant('r1a', 'reply1', { parentId: 'r1' }),
      makeUser('r2', 'root2', { parentId: null }),
    ],
  }
  const rootDel = deleteBranch(rootSession, 'r1', 1002)
  assert.equal(rootDel.session.rootMessageId, 'r2')
  assert.deepEqual(
    rootDel.session.messages.map((m) => m.id),
    ['r2']
  )
})

test('compaction avoids currency and pipe-header false positives, strips think tags, and adds length budget', async () => {
  const prose = '第一轮：商品从 $10 涨到 $20。\n| 第5年5月 | 未时 | 太虚山 |\n普通叙述。'
  const fp = detectCompactionFormatFingerprint(prose)
  assert.equal(fp.latex, false)
  assert.equal(fp.table, false)

  const realMathAndTable = '| A | B |\n|---|---|\n| 1 | 2 |\n方程 $x^2 + 1 = 0$'
  const fpReal = detectCompactionFormatFingerprint(realMathAndTable)
  assert.equal(fpReal.latex, true)
  assert.equal(fpReal.table, true)

  const target = {
    startMessageId: 'u1',
    endMessageId: 'a1',
    startRoundNumber: 1,
    endRoundNumber: 1,
    scene: 'creative',
    title: '第 1–1 轮',
    originalTokensEstimate: 600,
    previousSummaries: [],
    rounds: [[makeUser('u1', '请保持古风'), makeAssistant('a1', '好的')]],
  }
  const prompt = formatTranscriptForCompaction(target)
  assert.equal(prompt.includes('篇幅控制'), true)

  async function* fakeEvents() {
    yield {
      type: 'content_block_delta',
      index: 0,
      delta: { type: 'text_delta', text: '<think>整理要点</think>\n### 1. 摘要\n- 剧情推进' },
    }
    yield { type: 'message_delta', delta: { stop_reason: 'end_turn' } }
    yield { type: 'message_stop' }
  }
  const parsed = await readCompactionSummary(fakeEvents(), new AbortController().signal)
  assert.equal(parsed.summary.includes('<think>'), false)
  assert.equal(parsed.summary.includes('剧情推进'), true)
})
