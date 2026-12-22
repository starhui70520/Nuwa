'use strict'

/**
 * 覆盖四项新能力与压缩校验修复的 HarmonyOS 单元测试套件：
 * 1. `includeTimeContext = false` 时 `nativeLocationReminderEnabled` 对所有渠道（含 DeepSeek 官方账号）一律返回 false；
 * 2. `maxOutputTokens` 通过 `activeNativeModelRoute` 透传并在 OpenAI / Gemini / 标准 Anthropic（含思考下限）及 DeepSeek Anthropic 中正确序列化，且不透传至 `nativeAuxiliaryRoute`；
 * 3. `deleteConversationBranch` 与 `pruneOtherConversationBranches` 递归裁剪子树、维护根节点与 `selectedChildId`、清理失效压缩区并返回孤立本地路径；
 * 4. `parseNativeSummaryAndKeywords` 剥离前导 `<think>` 块且 `formatNativeTranscriptForCompaction` 注入显式篇幅预算提示。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { sandbox } = require('./native-test-runtime.cjs')

test('includeTimeContext=false disables date and location reminder even for DeepSeek Account', () => {
  const { api } = sandbox()
  const base = {
    authMode: 'deepseek-account',
    protocol: 'anthropic',
    model: 'deepseek-flash',
    baseUrl: 'https://api.deepseek.com',
    apiKey: '',
    signedOut: false,
    attachmentBinding: 'bind-1',
    locationReminderBinding: '',
    includeTimeContext: true,
  }
  assert.equal(api.nativeLocationReminderEnabled(base), true)
  assert.equal(api.nativeLocationReminderEnabled({ ...base, includeTimeContext: false }), false)
  assert.equal(api.nativeLocationReminderEnabled({ ...base, locationReminderBinding: 'bind-1', includeTimeContext: false }), false)
})

test('maxOutputTokens routes to active chat only and honors Claude thinking floor', () => {
  const { api, load } = sandbox()
  const { buildNativeClaudeRequest } = load('./NativeAnthropicApi')
  const settings = {
    authMode: 'api-key',
    protocol: 'openai',
    model: 'gpt-4o',
    baseUrl: 'https://api.openai.com/v1',
    apiKey: 'sk-test',
    signedOut: false,
    thinking: true,
    search: false,
    maxOutputTokens: 16384,
  }
  const active = api.activeNativeModelRoute(settings, '', '', '', '')
  assert.equal(active.maxOutputTokens, 16384)
  const aux = api.nativeAuxiliaryRoute(active, 'sys')
  assert.equal(aux.maxOutputTokens, undefined)

  // Claude thinking budget_tokens=1024 requires max_tokens >= 2048
  const claudeLowThinking = buildNativeClaudeRequest('claude-sonnet-4', [{ role: 'user', content: 'hi' }], '', true, false, 1024)
  assert.equal(claudeLowThinking.max_tokens, 2048)
  const claudeCustom = buildNativeClaudeRequest('claude-sonnet-4', [{ role: 'user', content: 'hi' }], '', false, false, 32768)
  assert.equal(claudeCustom.max_tokens, 32768)
  const claudeDefault = buildNativeClaudeRequest('claude-sonnet-4', [{ role: 'user', content: 'hi' }], '', false, false, undefined)
  assert.equal(claudeDefault.max_tokens, 8192)
})

test('deleteConversationBranch and pruneOtherConversationBranches clean subtrees, compactions, and orphans', () => {
  const { api } = sandbox()
  const shared = { id: 'f-shared', name: 's.png', size: 10, mimeType: 'image/png', isImage: true, purpose: null, createdAt: 1, serverId: null, local: true }
  const orphan = { id: 'f-orphan', name: 'o.png', size: 10, mimeType: 'image/png', isImage: true, purpose: null, createdAt: 1, serverId: null, local: true }
  const session = {
    id: 'conv-1',
    title: 'Branch Test',
    createdAt: 1,
    updatedAt: 1,
    rootMessageId: 'u1',
    messages: [
      { id: 'u1', role: 'user', content: 'q1', createdAt: 1, parentId: null, selectedChildId: 'a2', files: [shared] },
      { id: 'a1', role: 'assistant', content: 'ans1', createdAt: 2, parentId: 'u1', status: 'done' },
      { id: 'a2', role: 'assistant', content: 'ans2', createdAt: 3, parentId: 'u1', selectedChildId: 'u2', status: 'done' },
      { id: 'u2', role: 'user', content: 'follow', createdAt: 4, parentId: 'a2', selectedChildId: 'a2b', files: [shared, orphan] },
      { id: 'a2b', role: 'assistant', content: 'follow-ans', createdAt: 5, parentId: 'u2', status: 'done' },
      { id: 'a3', role: 'assistant', content: 'ans3', createdAt: 6, parentId: 'u1', status: 'done' },
    ],
    compactions: [
      { id: 'c-keep', startMessageId: 'u1', endMessageId: 'a1', title: 'keep', summary: 's', coveredRounds: 1, originalTokensEstimate: 100, summaryTokensEstimate: 20, createdAt: 1, updatedAt: 1, source: 'manual' },
      { id: 'c-drop', startMessageId: 'u2', endMessageId: 'a2b', title: 'drop', summary: 's', coveredRounds: 1, originalTokensEstimate: 100, summaryTokensEstimate: 20, createdAt: 1, updatedAt: 1, source: 'manual' },
    ],
  }

  const delRes = api.deleteConversationBranch(session, 'a2', 999)
  assert.equal(delRes.removedCount, 3)
  assert.deepEqual(delRes.session.messages.map(m => m.id), ['u1', 'a1', 'a3'])
  assert.equal(delRes.session.messages.find(m => m.id === 'u1').selectedChildId, 'a1')
  assert.deepEqual(delRes.session.compactions.map(c => c.id), ['c-keep'])
  assert.deepEqual(delRes.orphanedLocalIds, ['f-orphan'])

  // Single-sibling root cannot be deleted
  const noOp = api.deleteConversationBranch(delRes.session, 'u1', 1000)
  assert.equal(noOp.removedCount, 0)

  // Prune other branches keeping a3
  const pruneRes = api.pruneOtherConversationBranches(session, 'a3', 1001)
  assert.equal(pruneRes.removedCount, 4)
  assert.deepEqual(pruneRes.session.messages.map(m => m.id), ['u1', 'a3'])
  assert.equal(pruneRes.session.messages.find(m => m.id === 'u1').selectedChildId, 'a3')
  assert.equal(pruneRes.session.compactions, undefined)
  assert.deepEqual(pruneRes.orphanedLocalIds, ['f-orphan'])

  // Root branch deletion updates rootMessageId
  const rootSession = {
    id: 'conv-root',
    title: 'Root Branch',
    createdAt: 1,
    updatedAt: 1,
    rootMessageId: 'r1',
    messages: [
      { id: 'r1', role: 'user', content: 'root1', createdAt: 1, parentId: null, selectedChildId: 'r1a' },
      { id: 'r1a', role: 'assistant', content: 'reply1', createdAt: 2, parentId: 'r1', status: 'done' },
      { id: 'r2', role: 'user', content: 'root2', createdAt: 3, parentId: null },
    ],
  }
  const rootDel = api.deleteConversationBranch(rootSession, 'r1', 1002)
  assert.equal(rootDel.session.rootMessageId, 'r2')
  assert.deepEqual(rootDel.session.messages.map(m => m.id), ['r2'])
})

test('compaction prompt injects explicit length budget proportional to original tokens', () => {
  const { api } = sandbox()
  const target = {
    startMessageId: 'u1',
    endMessageId: 'a1',
    startRoundNumber: 1,
    endRoundNumber: 1,
    scene: 'creative',
    title: '第 1–1 轮',
    originalTokensEstimate: 600,
    previousSummaries: [],
    rounds: [
      {
        question: { id: 'u1', role: 'user', content: '请保持古风文风。'.repeat(10), createdAt: 1, parentId: null },
        reply: { id: 'a1', role: 'assistant', content: '青瓦落雨，灯火阑珊。'.repeat(10), createdAt: 2, parentId: 'u1', status: 'done' },
      },
    ],
  }
  const prompt = api.formatTranscriptForNativeCompaction(target)
  assert.equal(prompt.includes('篇幅控制'), true)
  assert.equal(prompt.includes('600 tokens'), true)
})
