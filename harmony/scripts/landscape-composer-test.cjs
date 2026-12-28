'use strict'

// Exercise the actual ArkTS layout decisions and the focus path used by startReply.
const assert = require('node:assert/strict')
const { test } = require('node:test')
const { pageMethods, pageSource, sandbox, context } = require('./native-test-runtime.cjs')
const { turn, config } = require('./native-test-turn.cjs')

function makeChat(width, height) {
  const focus = []
  const callbacks = []
  const frames = []
  const edges = []
  const constants = {}
  for (const key of ['FLOATING_CHAT_MIN_HEIGHT_VP', 'FLOATING_COMPOSER_MIN_INSET_VP', 'FLOATING_COMPOSER_GAP_VP',
    'CHAT_STICKY_THRESHOLD', 'FOLLOW_LATEST_MAX_OVERFLOW_VP']) {
    constants[key] = Number(pageSource.text.match(new RegExp('const ' + key + ' = ([0-9]+)'))[1])
  }
  const page = pageMethods({
    ...constants,
    AfterRenderCallback: class { constructor(run) { this.run = run } },
    Edge: { Bottom: 'bottom' }, ScrollState: { Idle: 'idle' }, ScrollSource: { DRAG: 'drag' },
    isHarmonyLowPerfDevice: () => false,
    FontWeight: { Medium: 500 },
    nativeSpringCurve: () => ({}),
    setTimeout: fn => callbacks.push(fn),
    canRequestNativeModel: () => true,
    createConversationMessage: () => ({ id: 'answer' }),
    resolveNativeBillingSource: () => 'fixture',
    appendBranch: session => session,
    upsertConversation: (_, session) => ({ activeId: session.id }),
    NativeChatClient: class {},
  }, [
    'compact', 'wide', 'shortChat', 'landscapeChat', 'autoFocusComposer', 'inlineComposer', 'shouldShowChatHeader',
    'composerFieldMinHeight', 'composerFieldMaxHeight', 'composerToggleLabelsFit', 'transcriptEndInset',
    'appFontScale', 'fontPreferenceScale', 'appFontSize', 'updateDraftText', 'startReply',
    'canFollowLatest', 'followSettledReply', 'scrollToLatest', 'nearListEnd', 'observeMessageScroll',
    'floatingImmersiveChat', 'cancelLatestScroll', 'cancelLatestScrollOnInput',
  ])
  Object.assign(page, {
    viewportWidth: width, viewportHeight: height, composerHeight: 130, draft: '', draftFiles: [],
    settings: { chatFontSize: 16 }, history: { activeId: 'chat' }, replies: [], visible: true, loaded: true,
    session() { return { id: this.history.activeId } }, messagePath: [{ id: 'older' }, { id: 'last' }],
    scroller: { scrollEdge: edge => edges.push(edge), isAtEnd: () => false },
    messageList: { totalCount: () => page.messagePath.length }, listViewportHeight: height,
    followLatest: true, earlierCount: 0, laterCount: 0, latestScrollGeneration: 0, latestScrollQueued: false,
    anchorTimer: -1, smoothScrollMode: 'none', dismissComposerTooltip() {},
    drafts: new Map(), draftHistoryWrites: new Map(), reply() {}, activeCreationGroup() {},
    label: zh => zh, canModifyHistory: () => true, requestConfig: () => ({ model: 'fixture' }),
    host() {}, syncReplyKeepAlive() {}, jumpToNewestMessages() {}, isUsingRankAIFree: () => false,
    receive() {}, scheduleDraftSave() {}, persistDrafts() {},
    getUIContext: () => ({
      postFrameCallback: frame => frames.push(frame.run),
      animateTo: (_, fn) => fn(), px2vp: size => size,
      getMeasureUtils: () => ({ measureText: ({ textContent, fontSize }) => textContent.length * fontSize }),
      getFocusController: () => ({ clearFocus: () => focus.push('clear'), requestFocus: id => focus.push(id) }),
    }),
  })
  return { page, focus, callbacks, frames, edges }
}

test('landscape IME reserves message space and lets a multiline draft scroll without losing text', () => {
  const { page } = makeChat(789, 331)
  const draft = '一段很长的草稿\n'.repeat(100)
  page.updateDraftText(draft)
  for (const height of [331, 261, 260, 198, 151, 198, 260, 261, 331]) {
    page.viewportHeight = height
    const short = height <= 260
    assert.equal(page.shouldShowChatHeader(), !short)
    assert.equal(page.inlineComposer(), short)
    assert.equal(page.autoFocusComposer(), false)
    assert.equal(page.transcriptEndInset(true), short ? 6 : 144)
    const max = page.composerFieldMaxHeight(page.inlineComposer())
    assert.ok(max >= page.composerFieldMinHeight(page.inlineComposer()))
    if (short) assert.ok(height - max >= 100, 'leave room for the row padding and visible messages')
    else assert.ok(max < 120, 'a long draft must not fill a phone in landscape')
    assert.equal(page.draft, draft)
  }
  page.viewportHeight = 151
  page.settings.chatFontSize = 22
  page.draftFiles = [{ item: { name: 'file' } }]
  assert.equal(page.composerFieldMaxHeight(true), page.composerFieldMinHeight(true))
  page.composerToggleWidth = 200
  assert.equal(page.composerToggleLabelsFit(), false)
  page.settings.chatFontSize = 16
  assert.equal(page.composerToggleLabelsFit(), true)
  page.sourcePanelEntry = {}
  assert.equal(page.inlineComposer(), false, 'a source panel can leave too little width for inline tools')
})

test('ordinary portrait and desktop keep their original layout and maximum text height', () => {
  for (const [width, height, desktop] of [[390, 820, false], [1280, 800, true]]) {
    const { page } = makeChat(width, height)
    assert.equal(page.shouldShowChatHeader(), true)
    assert.equal(page.inlineComposer(), false)
    assert.equal(page.autoFocusComposer(), desktop)
    assert.equal(page.composerFieldMaxHeight(false), 336)
    assert.equal(page.transcriptEndInset(false), 16)
    assert.equal(page.transcriptEndInset(true), 144)
  }
})

test('sending never reopens the phone IME and a deferred desktop focus rechecks the window', () => {
  for (const height of [151, 331, 800]) {
    const { page, focus, callbacks } = makeChat(789, height)
    page.draft = 'hello'
    page.composerFocused = true
    assert.equal(page.startReply({ id: 'chat', title: 'chat' }, null, { id: 'question' }, true), true)
    assert.equal(page.draft, '')
    if (height <= 331) {
      assert.deepEqual(focus, ['clear'])
      assert.equal(page.composerFocused, false)
      assert.equal(callbacks.length, 0)
    } else {
      assert.equal(callbacks.length, 1)
      callbacks[0]()
      assert.deepEqual(focus, ['nuwa-composer'])
      page.viewportHeight = 151
      callbacks[0]()
      assert.deepEqual(focus, ['nuwa-composer'])
    }
  }
})

test('a short reply settles before the first stream paint and still scrolls above the portrait composer', async () => {
  const { page, frames, edges } = makeChat(359, 746)
  const state = turn(sandbox(), [], { followLatest: true })
  state.page.settings.ttsMuted = true
  page.history.activeId = state.session.id
  const last = state.reply.message.id
  page.messagePath = state.session.messages
  state.page.requestReply = async () => {
    Object.assign(state.reply.message, { content: 'NuwaQA', stopReason: 'end_turn' })
  }
  state.page.followSettledReply = id => {
    assert.equal(id, last)
    assert.equal(state.page.replies.length, 0, 'the final follow must run after the stream was detached')
    page.followSettledReply(id)
  }
  await state.page.receive(context(), { ...config }, state.session, state.reply)
  assert.equal(state.page.session().messages.at(-1).content, 'NuwaQA')
  assert.equal(frames.length, 1, 'no streaming frame or mounted toolbar is required')
  frames.shift()()
  assert.deepEqual(edges, ['bottom'])
  page.followSettledReply(last) // final layout adds the actions below the Markdown
  page.followSettledReply(last) // same frame must be coalesced
  assert.equal(frames.length, 1)
  frames.shift()()
  assert.deepEqual(edges, ['bottom', 'bottom'])
})

test('a late layout respects manual reading, search, anchor restoration, edits and session changes', () => {
  for (const change of [{ followLatest: false }, { laterCount: 1 }, { editId: 'older' }, { anchorTimer: 0 },
    { pendingJumpMessageId: 'older' }, { smoothScrollMode: 'top' }, { visible: false }]) {
    const { page, frames, edges } = makeChat(789, 331)
    page.followSettledReply('older')
    assert.equal(frames.length, 0)
    page.followSettledReply('last')
    assert.equal(frames.length, 1)
    Object.assign(page, change)
    frames.shift()()
    page.followSettledReply('last')
    assert.equal(frames.length, 0)
    assert.deepEqual(edges, [])
  }
  const { page, frames, edges } = makeChat(359, 746)
  page.followSettledReply('last')
  page.history.activeId = 'another'
  frames.shift()()
  assert.deepEqual(edges, [])
})

test('manual upward scroll over the floating composer cancels an already queued follow', () => {
  const { page, frames, edges } = makeChat(359, 746)
  const end = page.listViewportHeight - page.transcriptEndInset(true)
  page.scroller.getItemRect = () => ({ y: end - 40, height: 100 }) // 60vp obscured, within physical viewport
  page.followSettledReply('last')
  page.cancelLatestScrollOnInput('drag')
  page.observeMessageScroll(-60, 'drag')
  assert.equal(page.followLatest, false)
  frames.shift()()
  page.followSettledReply('last')
  assert.equal(frames.length, 0)
  assert.deepEqual(edges, [])
  page.scroller.getItemRect = () => ({ y: end - 100, height: 100 })
  page.observeMessageScroll(60, 'drag')
  assert.equal(page.followLatest, true)
})

test('a long streaming reply still advances in damped steps until the user intervenes', () => {
  const { page, frames, edges } = makeChat(359, 746)
  const steps = []
  page.reply = () => ({})
  page.scroller.getItemRect = () => ({ y: -300, height: 1000 })
  page.scroller.scrollBy = (x, y) => steps.push(y)
  page.scrollToLatest()
  frames.shift()()
  assert.equal(steps.length, 1)
  assert.ok(steps[0] > 0 && steps[0] < 100)
  page.cancelLatestScrollOnInput('drag')
  frames.shift()()
  assert.equal(steps.length, 1)
  assert.deepEqual(edges, [])
})
