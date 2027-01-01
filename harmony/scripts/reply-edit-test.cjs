'use strict'

const test = require('node:test')
const assert = require('node:assert/strict')
const { sandbox, conversation, context, pageMethods, componentMethods } = require('./native-test-runtime.cjs')
const { turn, config } = require('./native-test-turn.cjs')
const { fakeResponses, finished } = require('./native-test-stream.cjs')

function fixture(count = 3) {
  const env = sandbox({ './NativeToolTimeline': null, './NativeChatSources': null })
  const { api, load } = env
  Object.assign(api, load('./NativeReplyEdit'), load('./NativeSearchText'))
  const chat = conversation(api, count, '普通正文')
  const a = n => chat.messages[n * 2 - 1]
  const q = n => chat.messages[n * 2 - 2]
  const span = (first, last, disabled = false) => ({ id: first + '-' + last, startMessageId: q(first).id,
    endMessageId: a(last).id, coveredRounds: last - first + 1, originalTokensEstimate: 200,
    summaryTokensEstimate: 40, title: '剧情记忆', summary: '旧稿的摘要', source: 'auto', disabled,
    createdAt: chat.createdAt, updatedAt: chat.createdAt })
  return { ...env, chat, a, q, span }
}

test('reply selection actions run once and let the system dismiss the selection menu', t => {
  const { load } = sandbox({ '@kit.ArkUI': {} })
  const { nativePinSelectionMenu, nativeSelectionAction } = load('./NativeMessageSelection')
  const id = key => ({ key, equals: other => key === other.key })
  const previous = globalThis.TextMenuItemId
  globalThis.TextMenuItemId = { of: id }
  t.after(() => {
    if (previous === undefined) delete globalThis.TextMenuItemId
    else globalThis.TextMenuItemId = previous
  })
  const calls = []
  const menu = nativePinSelectionMenu('Pin', () => calls.push('pin'), 'Edit', () => calls.push('edit'))
  const items = menu.onCreateMenu([{ id: id('copy'), content: 'Copy' }])
  assert.deepEqual(menu.onCreateMenu(items).map(item => item.content), ['Edit', 'Pin', 'Copy'])
  for (const item of items) assert.equal(menu.onMenuItemClick(item), false)
  assert.deepEqual(calls, ['edit', 'pin'])
  calls.length = 0
  const controller = { clearTextSelection: () => calls.push('clear') }
  const handled = items.map(item => nativeSelectionAction(item, () => calls.push('pin'), () => calls.push('edit'), controller))
  assert.deepEqual(handled, [true, true, false])
  assert.deepEqual(calls, ['clear', 'edit', 'clear', 'pin'])
})

test('cross-paragraph selection creates its API 26 controller lazily and reuses it on rotation', () => {
  let created = 0
  class SelectionContainerController {
    constructor() { created++ }
  }
  const view = componentMethods({ SelectionContainerController }, 'NativeMessageSelection', 'NativeMessageSelection',
    ['selectionController'])
  assert.equal(created, 0)
  const selected = view.selectionController()
  assert.equal(view.selectionController(), selected)
  assert.equal(created, 1)
})

test('reply sheet keeps a draft through IME resize, phone rotation and original preview', () => {
  const { api } = fixture()
  const sheet = componentMethods(api, 'NativeReplyEditSheet', 'NativeReplyEditSheet',
    ['aboutToAppear', 'resizeEditor', 'canSave'])
  Object.assign(sheet, { initial: '修订正文', original: '最初正文', showOriginal: false, readOnly: false })
  sheet.aboutToAppear()
  assert.equal(sheet.canSave(), false)
  const draft = Array.from({ length: 36 }, (_, i) => i === 21 ? '会面地点在图书馆南门。' : '行程 ' + i).join('\n')
  sheet.draft = draft
  sheet.composing = true
  for (const [width, height, compact, inline] of [
    [390, 640, false, false], [759, 319, true, false], [759, 139, true, true],
    [0, 0, true, true], [390, 178, true, false], [390, 640, false, false], [759, 139, true, true],
  ]) {
    sheet.resizeEditor(width, height)
    assert.equal(sheet.compact, compact)
    assert.equal(sheet.sideActions, inline)
    assert.equal(sheet.draft, draft)
    assert.equal(sheet.canSave(), false, 'unfinished IME text cannot be committed')
  }
  sheet.composing = false
  assert.equal(sheet.canSave(), true)
  sheet.draft = '   '
  assert.equal(sheet.canSave(), false)
  sheet.preview = true
  sheet.resizeEditor(390, 640)
  assert.equal(sheet.canSave(), true)
  sheet.readOnly = true
  sheet.resizeEditor(759, 139)
  assert.equal(sheet.canSave(), false)
  assert.equal(sheet.draft, '   ')
})

test('reply editor stays within the resized chat and blocks stale selection, drawer and file actions', async () => {
  const page = pageMethods({}, ['replyEditorHeight', 'dismissReplyEditor', 'canPanDrawer', 'canReceiveFileDrop',
    'pinFixedMemory', 'openReplyEditor'])
  page.replyEditorVisible = true
  page.replyEditScope = { content: 'unchanged' }
  page.replyEditPreview = true
  page.replyEditGuidance = 'summary'
  page.session = () => assert.fail('selection menu callbacks must not reach the obscured chat')
  await page.pinFixedMemory('chat', 'reply')
  page.openReplyEditor('chat', 'reply')
  for (const height of [849, 386, 206, 139, 151, 331, 820]) {
    page.viewportHeight = height
    const panel = page.replyEditorHeight()
    assert.ok(panel > 0 && panel < height)
    if (height < 500) assert.equal(height - panel, 12)
    assert.equal(page.replyEditScope.content, 'unchanged')
    assert.equal(page.canPanDrawer(), false)
    assert.equal(page.canReceiveFileDrop(), false)
  }
  page.dismissReplyEditor()
  assert.equal(page.replyEditorVisible, false)
  assert.equal(page.replyEditScope, null)
  assert.equal(page.replyEditPreview, false)
  assert.equal(page.replyEditGuidance, '')
})

test('in-place editing preserves thinking, original, usage and branch identity across cold storage and restore', async () => {
  const { api, chat, a } = fixture()
  const original = '她说自己叫沈枝。\n\n原稿CODE'
  const replacement = '她说自己叫沈栀。\n\n修订CODE'
  const target = a(1)
  Object.assign(target, {
    content: original, model: 'fixture-model', stopReason: 'end_turn', usage: { inputTokens: 90, outputTokens: 62 },
    reasoning: 'hidden', thinkingSignature: 'signed',
    toolTimeline: { steps: [{ key: 't', type: 'thinking', text: 'hidden' }], answer: original, answerOffset: 0 },
    prefillBlocks: [{ type: 'thinking', text: 'hidden', signature: 'signed' }, { type: 'text', text: original }],
  })
  const scope = api.nativeReplyEditScope(chat, target.id)
  assert.ok(scope)
  const first = api.applyNativeReplyEdit(chat, scope, '中间稿', 1790000001000)
  assert.equal(api.applyNativeReplyEdit(first, scope, 'stale'), undefined)
  const second = api.applyNativeReplyEdit(first, api.nativeReplyEditScope(first, target.id), replacement, 1790000002000)
  assert.equal(target.content, original)
  assert.equal(second.messages[1].replyEdit.original, original)
  assert.deepEqual(second.messages.map(m => m.id), chat.messages.map(m => m.id))
  assert.equal(second.messages[3], chat.messages[3])
  assert.deepEqual(second.messages[1].prefillBlocks, [target.prefillBlocks[0], { type: 'text', text: replacement }])
  assert.equal(second.messages[1].toolTimeline.answer, '')
  assert.equal(api.canEditNativeReply(second.messages[1]), true)
  const ctx = context()
  const store = new api.NativeChatStorage()
  await store.saveConversations(ctx, { sessions: [second], activeId: chat.id })
  const loaded = await new api.NativeChatStorage().loadSelectedConversation(ctx, chat.id)
  const message = loaded.messages[1]
  for (const k of ['id','createdAt','model','reasoning','thinkingSignature','parentId','selectedChildId','usage']) {
    assert.deepEqual(message[k], target[k])
  }
  assert.equal(message.replyEdit.edited_at, 1790000002000)
  assert.equal(message.content, replacement)
  assert.equal(api.findInMemorySearchHit(loaded, api.parseSearchQuery('原稿CODE')), null)
  assert.equal(api.findInMemorySearchHit(loaded, api.parseSearchQuery('hidden')), null)
  assert.ok(api.findInMemorySearchHit(loaded, api.parseSearchQuery('修订CODE')))
  const transcript = api.formatTranscriptForNativeCompaction({
    rounds: api.extractNativeContextRounds(loaded), previousSummaries: [], startRoundNumber: 1 })
  assert.match(transcript, /沈栀/)
  assert.doesNotMatch(transcript, /沈枝|hidden|中间稿/)
  const markdown = api.formatNativeSessionAsMarkdown(loaded, 'zh-CN')
  assert.match(markdown, /用户已编辑/)
  assert.doesNotMatch(markdown, /沈枝|中间稿|hidden/)
  assert.doesNotMatch(api.exportSelectedNativeRoundsMarkdown(loaded, [0], 'en-US',
    { includeThinking: true }), /沈枝|中间稿|hidden/)
  const fork = api.branchConversation(loaded, new Set(), 'chat', 'branch')
  assert.deepEqual(fork.messages[1].replyEdit, message.replyEdit)
  assert.notEqual(fork.messages[1].replyEdit, message.replyEdit)
  const restored = api.applyNativeReplyEdit(loaded, api.nativeReplyEditScope(loaded, target.id), message.replyEdit.original)
  assert.equal(restored.messages[1].content, original)
  assert.equal(restored.messages[1].replyEdit, undefined)
  assert.equal(restored.messages[1].prefillBlocks[1].text, original)
  assert.ok(api.findInMemorySearchHit(restored, api.parseSearchQuery('原稿CODE')))
  assert.equal(api.findInMemorySearchHit(restored, api.parseSearchQuery('修订CODE')), null)
  assert.doesNotMatch(api.formatNativeSessionAsMarkdown(restored, 'en-US'), /Edited by user|修订CODE/)
})

test('only complete plain replies can be changed, preserving the 32768 UTF16 budget and absent originals', () => {
  const { api, chat, a } = fixture()
  for (const patch of [
    { role: 'user' }, { parentId: null }, { status: 'stopped' }, { status: 'streaming' }, { status: 'error' },
    { status: 'pending' }, { stopReason: 'max_tokens' }, { stopReason: 'refusal' }, { stopReason: 'tool_use' },
    { content: '  ' }, { content: '<think>hidden</think>text' }, { failure: {} }, { citations: [{}] },
    { sources: [{}] }, { files: [{}] }, { readLinks: [{}] }, { toolTimeline: { steps: [{ type: 'search' }] } },
    { toolTimeline: { steps: [], answerOffset: 1 } }, { prefillBlocks: [{ type: 'separator', text: '' }] },
    { archiveStructuredReply: true }, { creationStage: 'director' },
  ]) assert.equal(api.canEditNativeReply({ ...a(1), ...patch }), false, JSON.stringify(patch))
  assert.equal(api.canEditNativeReply(a(1), true), false)
  const scope = api.nativeReplyEditScope(chat, a(1).id)
  assert.equal(api.applyNativeReplyEdit(chat, scope, '  \n '), undefined)
  assert.equal(api.applyNativeReplyEdit(chat, scope, '😀'.repeat(16384) + '!'), undefined)
  assert.equal(api.applyNativeReplyEdit(chat, scope, '😀'.repeat(16384)).messages[1].content.length, 32768)
  assert.equal(api.applyNativeReplyEdit(chat, scope, a(1).content), chat)
  a(1).replyEdit = { edited_at: 123 }
  const next = api.applyNativeReplyEdit(chat, api.nativeReplyEditScope(chat, a(1).id), 'shared followup')
  assert.equal(next.messages[1].replyEdit.original, undefined)
})

test('historical tag examples restore literally, dates and nulls are validated separately from editor syntax', () => {
  const { api, chat, a } = fixture()
  const original = '技术示例：<think>示例</think>。'
  a(1).content = original
  const scope = api.nativeReplyEditScope(chat, a(1).id)
  assert.ok(scope)
  for (const text of ['foo\u0000bar','<think>not editable</think>']) assert.equal(api.applyNativeReplyEdit(chat, scope, text), undefined)
  for (const ms of [-1, 0, 0.7, 253402300800000]) {
    assert.equal(api.readNativeReplyEdit({ edited_at: ms, original }), undefined)
    assert.equal(api.applyNativeReplyEdit(chat, scope, 'new', ms), undefined)
  }
  const edited = api.applyNativeReplyEdit(chat, scope, '修订', 253402300799999)
  assert.equal(edited.messages[1].replyEdit.original, original)
  const restored = api.applyNativeReplyEdit(edited, api.nativeReplyEditScope(edited, a(1).id), original)
  assert.equal(restored.messages[1].content, original)
  assert.equal(restored.messages[1].reasoning, '')
  assert.equal(restored.messages[1].replyEdit, undefined)
  assert.equal(api.readNativeReplyEdit({ edited_at: 1, original: 'orig\u0000inal' }).original, undefined)
})

test('edits invalidate downstream context usage and cached quotations without changing original bills', async () => {
  const { api, chat, a } = fixture(3)
  const usage = { inputTokens: 510000, outputTokens: 900, lastRequestInputTokens: 490000, requestCompactionsUpdatedAt: 0 }
  a(1).usage = { inputTokens: 100, outputTokens: 10 }
  a(3).usage = usage
  a(3).recalledMemory = { roundNumbers: [2], spanTitles: ['旧稿'], blockText: '旧的引用' }
  assert.equal(api.inspectNativeContextStats(chat).effectiveTokens, 490000)
  const edited = api.applyNativeReplyEdit(chat, api.nativeReplyEditScope(chat, a(2).id), '新回复')
  assert.equal(edited.messages[1].contextMeasurementStale, undefined)
  assert.equal(edited.messages[5].contextMeasurementStale, true)
  assert.equal(edited.messages[5].recalledMemory.blockText, undefined)
  assert.deepEqual(JSON.parse(JSON.stringify(edited.messages[5].usage)), usage)
  const ctx = context()
  await new api.NativeChatStorage().saveConversations(ctx, { sessions: [edited], activeId: chat.id })
  const loaded = await new api.NativeChatStorage().loadSelectedConversation(ctx, chat.id)
  const stats = api.inspectNativeContextStats(loaded)
  assert.equal(stats.latestRequestInputTokens, 490000)
  assert.equal(stats.effectiveTokens, stats.estimatedProjectedTokens)
  assert.equal(stats.latestRequestPredatesCompaction, true)
  assert.deepEqual(JSON.parse(JSON.stringify(loaded.messages[5].usage)), usage)
})

test('shared hidden-branch summaries block changes, disabled spans and stale recall quotations cannot be resurrected', () => {
  const { api, chat, q, a, span } = fixture(4)
  const forkQuestion = api.createConversationMessage('user', '另一分支', '')
  const forkReply = api.createConversationMessage('assistant', '另外一条', '', Date.now(), 'done')
  const branch = api.appendBranch(chat, a(1).id, [forkQuestion, forkReply])
  const unrelated = span(3,4,true)
  branch.compactions = [span(1,2), unrelated]
  branch.fixedMemories = [{ id: 'pin', kind: 'summary', text: '只按手动精简稿执行', sourceMessageIds: [q(1).id, a(2).id],
    sourceFileIds: [], sourceSpanId: '1-2', enabled: true, edited: true, updatedAt: 2000 }]
  forkReply.recalledMemory = { roundNumbers: [1], spanTitles: ['old'], blockText: '旧稿的召回' }
  branch.messages.at(-1).recalledMemory = forkReply.recalledMemory
  const blocked = api.nativeReplyEditScope(branch, a(1).id)
  assert.equal(blocked.summarized, true)
  assert.equal(blocked.shared, true)
  assert.equal(blocked.fixed, true)
  assert.equal(api.nativeReplyEditScope(branch, a(2).id), undefined)
  assert.equal(api.applyNativeReplyEdit(branch, blocked, 'new'), undefined)
  branch.compactions[0].disabled = true
  const scope = api.nativeReplyEditScope(branch, a(1).id)
  const staleGuard = new api.NativeCompactionCommitGuard(branch)
  const updated = api.applyNativeReplyEdit(branch, scope, 'new')
  assert.equal(staleGuard.matches(updated), false)
  assert.deepEqual(updated.compactions, [api.copyCompactionSpan(unrelated)])
  assert.deepEqual(updated.fixedMemories, branch.fixedMemories)
  assert.equal(updated.messages.at(-1).recalledMemory.blockText, undefined)
  assert.equal(branch.messages.at(-1).recalledMemory.blockText, '旧稿的召回')
  assert.equal(api.visibleMessages(updated)[1].content, 'new')
  assert.equal(api.visibleMessages(api.selectMessageVersion(updated, q(2).id))[1].content, 'new')
  branch.compactions[0].disabled = false
  assert.equal(api.applyNativeReplyEdit(branch, scope, 'unexpected'), undefined)
})

for (const role of [false, true]) test('3000-round ' + (role ? 'character' : 'ordinary') +
  ' editor sends no request and the next turn uses only the correction', async () => {
  const env = fixture(3000)
  const { chat, api, a, span } = env
  const state = turn(env, [], { canModifyHistory: () => true, reply: () => undefined, save() { this.saves++ },
    saves: 0, activeCharacter: () => role ? { memories: [{}] } : undefined, label: zh => zh,
    bindingForSession: () => role ? { mode: 'character_chat', characterId: 'character' } : undefined })
  const { page, question, reply } = state
  const methods = ['openReplyEditor', 'saveReplyEdit', 'dismissReplyEditor', 'assistantResponseText', 'copyableReply', 'archivedReplyTemplate']
  const tested = pageMethods(api, methods)
  for (const name of methods) page[name] = tested[name]
  chat.compactions = []
  for (let i = 1; i <= 2992; i += 25) chat.compactions.push(span(i, Math.min(2992, i+24)))
  chat.fixedMemories = [{ id: 'pin', kind: 'message', text: '手动精简的记忆', sourceMessageIds: [a(2999).id],
    sourceFileIds: [], enabled: true, edited: true, updatedAt: 2000 }]
  const target = a(2999)
  target.content = '过期正文'
  target.prefillBlocks = [{ type: 'text', text: '过期正文' }]
  page.history = { sessions: [chat], activeId: chat.id }
  page.openReplyEditor(chat.id, a(500).id)
  assert.match(state.notices.pop(), /恢复原文/)
  page.openReplyEditor(chat.id, target.id)
  assert.match(page.replyEditGuidance, /固定记忆/)
  if (role) assert.match(page.replyEditGuidance, /角色记忆|全部气泡/)
  page.saveReplyEdit('修订正文\n\n第二段')
  assert.equal(page.saves, 1)
  const edited = page.session()
  assert.equal(page.copyableReply(edited.messages[5997]), '修订正文\n\n第二段')
  assert.equal(page.assistantResponseText(edited.messages[5997]), '修订正文\n\n第二段')
  assert.equal(edited.compactions.length, 120)
  assert.deepEqual(edited.fixedMemories, api.copyNativeFixedMemories(chat.fixedMemories))
  const next = api.appendBranch(edited, a(3000).id, [question, reply.message])
  reply.sessionId = next.id
  page.history = { sessions: [next], activeId: next.id }
  page.reply = () => reply
  const sent = fakeResponses(env.http, [finished('下一轮')])
  await page.requestReply(context(), { ...config }, next, reply)
  assert.equal(sent.length, 1)
  const wire = JSON.stringify(sent[0].body)
  assert.match(wire, /修订正文/)
  assert.match(wire, /手动精简的记忆/)
  assert.doesNotMatch(wire, /过期正文|replyEdit|edited_at/)
})
