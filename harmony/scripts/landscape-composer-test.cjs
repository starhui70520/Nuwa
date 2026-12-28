'use strict'

// Exercise the actual ArkTS layout decisions and the focus path used by startReply.
const assert = require('node:assert/strict')
const { test } = require('node:test')
const { pageMethods, pageSource } = require('./native-test-runtime.cjs')

function makeChat(width, height) {
  const focus = []
  const callbacks = []
  const constants = {}
  for (const key of ['FLOATING_CHAT_MIN_HEIGHT_VP', 'FLOATING_COMPOSER_MIN_INSET_VP', 'FLOATING_COMPOSER_GAP_VP']) {
    constants[key] = Number(pageSource.text.match(new RegExp('const ' + key + ' = ([0-9]+)'))[1])
  }
  const page = pageMethods({
    ...constants,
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
    'appFontScale', 'fontPreferenceScale', 'appFontSize', 'updateDraftText', 'startReply', 'followLandscapeReplyControls',
  ])
  Object.assign(page, {
    viewportWidth: width, viewportHeight: height, composerHeight: 130, draft: '', draftFiles: [],
    settings: { chatFontSize: 16 }, history: { activeId: 'chat' }, replies: [], visible: true, loaded: true,
    drafts: new Map(), draftHistoryWrites: new Map(), reply() {}, activeCreationGroup() {},
    label: zh => zh, canModifyHistory: () => true, requestConfig: () => ({ model: 'fixture' }),
    host() {}, syncReplyKeepAlive() {}, jumpToNewestMessages() {}, isUsingRankAIFree: () => false,
    receive() {}, scheduleDraftSave() {}, persistDrafts() {},
    getUIContext: () => ({
      animateTo: (_, fn) => fn(), px2vp: size => size,
      getMeasureUtils: () => ({ measureText: ({ textContent, fontSize }) => textContent.length * fontSize }),
      getFocusController: () => ({ clearFocus: () => focus.push('clear'), requestFocus: id => focus.push(id) }),
    }),
  })
  return { page, focus, callbacks }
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

test('newly mounted reply controls follow the last message only when already following it', () => {
  const { page } = makeChat(789, 331)
  let scrolls = 0
  const normal = {
    followLatest: true, laterCount: 0, editId: '', pendingJumpMessageId: '', smoothScrollMode: 'none',
    messagePath: [{ id: 'older' }, { id: 'last' }], scrollToLatest: () => { scrolls++ },
  }
  Object.assign(page, normal)
  page.followLandscapeReplyControls('last')
  page.followLandscapeReplyControls('older')
  assert.equal(scrolls, 1)
  for (const change of [{ followLatest: false }, { laterCount: 1 }, { editId: 'older' },
    { pendingJumpMessageId: 'older' }, { smoothScrollMode: 'top' }, { viewportHeight: 800 }]) {
    Object.assign(page, normal, change)
    page.followLandscapeReplyControls('last')
    assert.equal(scrolls, 1)
  }
})
