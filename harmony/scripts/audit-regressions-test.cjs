'use strict'

// Exercise the real ArkTS page methods, storage and stream lifecycle using in-memory kits.
const test = require('node:test')
const assert = require('node:assert/strict')
const { randomUUID } = require('node:crypto')
const { context, conversation, gate, pageMethods, sandbox } = require('./native-test-runtime.cjs')
const { config, fixtureAttachment } = require('./native-test-turn.cjs')
const { fakeResponses, finished, fragment, later } = require('./native-test-stream.cjs')

async function branches(action = 0) {
  const { api, fileIo, load } = sandbox()
  const ctx = context()
  await fileIo.mkdir(ctx.filesDir)
  const storage = new api.NativeChatStorage()
  const chat = conversation(api, 1)
  const other = conversation(api, 1)
  const cold = conversation(api, 1)
  const [only, shared, draft, sibling] = Array.from({ length: 4 }, () => fixtureAttachment(randomUUID()))
  const path = file => api.chatAttachmentDirectory(ctx) + '/' + file.id
  for (const file of [only, shared, draft, sibling]) fileIo.data.set(path(file), Buffer.alloc(file.size))
  chat.messages[0].files = [only, shared, draft, sibling]
  other.messages[0].files = [sibling]
  cold.messages[0].files = [shared]
  chat.messages.push(...other.messages)
  const selected = chat.messages[action * 2]
  chat.rootMessageId = selected.id
  await storage.saveConversations(ctx, { sessions: [chat, cold], activeId: chat.id })
  const history = await storage.loadConversations(ctx, true)
  history.sessions[0] = await storage.loadConversation(ctx, chat.id, true)
  assert.ok(history.sessions[1].unloaded)
  const choices = [action, 1]
  const page = pageMethods({ ...api, ...load('./NativeHistoryDeletion') }, [
    'versions', 'promptManageBranches', 'save', 'hasPendingHistorySave', 'releasePrunedFiles',
    'persistDrafts', 'removeDraftOriginals', 'rememberCurrentDraft',
  ])
  Object.assign(page, {
    loaded: true, history, storage, host: () => ctx, replies: [],
    session(id = this.history?.activeId) { return this.history.sessions.find(row => row.id === id) },
    getUIContext: () => ({ getPromptAction: () => ({ showDialog: async () => ({ index: choices.shift() }) }) }),
    label: (_, en) => en, toast() {}, canChangeVersion: () => true,
    branchScrollAnchor: { cancel() {} }, cancelLatestScroll() {}, closeMessageEditor() {}, closeSources() {},
    stopReadAloud() {}, historyWithPartialReplies() { return this.history },
    historySaveSequence: 0, historyWritesPending: 0, historyFailedSaveSequence: 0, historyFullSaveSequence: 0,
    conversationCache: { confirm() {} }, searchIndex: { indexSessionIncremental() {} },
    cancelHistorySaveRetry() {}, scheduleHistorySaveRetry() {}, trimConversationCache() {}, acknowledgeSentDrafts() {},
    draftStorageReady: true, draftStorage: new api.NativeDraftStorage(), draftHistoryWrites: new Map(),
    draft: 'active', drafts: new Map(), draftFiles: [{ item: draft, state: 'ready' }], newDraftFiles: new Set(),
    pendingBranchFiles: new Map(), unreferencedByHistory: new Map(), removedDraftFiles: new Map(),
    attachments: new api.NativeChatAttachments(),
  })
  const prune = () => page.promptManageBranches(selected)
  const verify = async removed => {
    assert.equal(fileIo.data.has(path(only)), !removed)
    for (const file of [shared, draft, sibling]) assert.ok(fileIo.data.has(path(file)))
    return storage.loadConversation(ctx, chat.id)
  }
  return { page, prune, verify, storage, ctx, chat, fileIo }
}

for (const action of [0, 1]) {
  test('P-W02 branch action ' + action + ' releases only the unshared original after publication', async () => {
    const { prune, verify, page } = await branches(action)
    await prune()
    assert.equal((await verify(true)).messages.length, 2)
    assert.equal(page.pendingBranchFiles.size, 0)
    assert.equal(page.removedDraftFiles.size, 0)
  })
}

test('P-W02 failed history save keeps the original until a later full save succeeds', async () => {
  const { prune, verify, page, storage } = await branches()
  const save = storage.saveConversations.bind(storage)
  storage.saveConversations = async () => { throw new Error('disk unavailable') }
  await prune()
  assert.equal((await verify(false)).messages.length, 4)
  assert.ok(page.hasPendingHistorySave())
  storage.saveConversations = save
  await page.save()
  assert.equal((await verify(true)).messages.length, 2)
})

test('P-W02 a concurrent checkpoint cannot strand cleanup after the original save is superseded', async () => {
  const { page, prune, verify, storage, ctx } = await branches()
  const saved = gate(), release = gate()
  const save = storage.saveConversations.bind(storage)
  storage.saveConversations = async (...args) => {
    await save(...args)
    saved.resolve()
    await release.promise
  }
  const pruning = prune()
  await saved.promise
  storage.saveConversations = save
  await page.save(ctx, true)
  release.resolve()
  await pruning
  assert.equal((await verify(true)).messages.length, 2)
  assert.equal(page.pendingBranchFiles.size, 0)
})

test('P-W02 a stale catalog, unreadable row or unconfirmed draft must retain files', async () => {
  for (const fault of ['stale', 'unreadable', 'draft', 'changed-during-draft']) {
    const { page, prune, verify, storage } = await branches()
    if (fault === 'unreadable') page.history.sessions[1].unreadable = true
    if (fault === 'draft') page.draftStorage.save = async () => { throw new Error('draft storage error') }
    if (fault === 'changed-during-draft') {
      const save = page.draftStorage.save.bind(page.draftStorage)
      page.draftStorage.save = async (ctx, rows) => {
        await save(ctx, rows)
        const kept = await storage.loadConversation(ctx, page.history.sessions[0].id, true)
        kept.messages[0].files = Array.from(page.removedDraftFiles.values())
        await storage.saveConversations(ctx, { sessions: [kept], activeId: kept.id })
      }
    }
    if (fault === 'stale') {
      const search = storage.searchCatalog.bind(storage)
      storage.searchCatalog = ctx => ({ ...search(ctx), current: () => false })
    }
    await prune()
    assert.equal((await verify(false)).messages.length, 2, fault)
    assert.equal(page.hasPendingHistorySave(), false, fault)
  }
})

function titles(responses) {
  const { api, http } = sandbox()
  const chat = conversation(api, 1)
  const requests = fakeResponses(http, responses)
  const page = pageMethods(api, ['generateAsyncSessionTitle', 'regenerateSidebarSessionTitle'])
  Object.assign(page, {
    settings: { autoGenerateTitleMode: 'on', attachmentBinding: 'first' }, history: { sessions: [chat], activeId: chat.id },
    titleJobs: new Map(), deletingSessionIds: new Set(), bindingForSession: () => undefined,
    session: () => page.history.sessions[0], requestConfig: () => config, save: async () => {},
    canEditSidebarMetadata: () => true, host: context, trimConversationCache() {}, toast() {}, label: (_, en) => en,
  })
  const generate = manual => manual ? page.regenerateSidebarSessionTitle(chat.id) :
    page.generateAsyncSessionTitle(context(), chat.id, 'question', 'first')
  return { page, requests, generate }
}

test('P-H03 automatic and manual timeout discard partial output and never start a fresh request', async t => {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'] })
  for (const manual of [false, true]) {
    for (const prefix of ['', fragment('unfinished')]) {
      const delayed = gate()
      const { page, requests, generate } = titles([[prefix, () => delayed.promise], finished('unexpected retry')])
      const task = generate(manual)
      await later()
      assert.equal(requests.length, 1)
      t.mock.timers.tick(25_000)
      await later()
      t.mock.timers.tick(1_201)
      await task
      assert.equal(requests.length, 1)
      assert.ok(requests[0].destroyed)
      assert.equal(page.titleJobs.size, 0)
      assert.equal(page.session().title, '')
      delayed.resolve(finished('late'))
      await later()
      assert.equal(page.session().title, '')
    }
  }
})

test('P-H03 a replacement title survives old cancellation and late output', async () => {
  const first = gate(), second = gate()
  const { page, requests, generate } = titles([[fragment('old'), () => first.promise], () => second.promise])
  const previous = generate(false)
  await later()
  const next = generate(true)
  await previous
  assert.equal(requests.length, 2)
  assert.equal(page.titleJobs.size, 1)
  first.resolve(finished('late'))
  await later()
  assert.equal(page.session().title, '')
  second.resolve(finished('new title'))
  await next
  assert.equal(page.session().title, 'new title')
  assert.equal(page.titleJobs.size, 0)
})

test('P-H03 a superseded cold row load cannot start a request over the newer title job', async () => {
  const read = gate(), delayed = gate()
  const { page, requests, generate } = titles([() => delayed.promise])
  page.session().unloaded = true
  page.retryConversation = () => read.promise
  const previous = generate(true)
  page.session().unloaded = false
  const current = generate(true)
  await later()
  read.resolve()
  await previous
  assert.equal(requests.length, 1)
  assert.equal(page.titleJobs.size, 1)
  delayed.resolve(finished('current'))
  await current
  assert.equal(page.session().title, 'current')
})

test('P-H03 timeout budget includes the automatic retry and a model fallback', async t => {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'] })
  for (const fallback of [true, false]) {
    const delayed = gate()
    const error = { status: 404, body: JSON.stringify({ error: { message: 'model_not_available' } }) }
    const { page, requests, generate } = titles([fallback ? error : finished('新对话'), [fragment('partial'), () => delayed.promise]])
    const task = generate(false)
    await later()
    t.mock.timers.tick(1_201)
    await later()
    assert.equal(requests.length, 2)
    assert.equal(requests[0].body.model !== requests[1].body.model, fallback)
    t.mock.timers.tick(25_000 - 1_201)
    await task
    assert.ok(requests[1].destroyed)
    assert.equal(page.session().title, '')
    delayed.resolve(finished('late'))
  }
})

test('P-H02 Markdown verifies every row and the final catalog before touching the picker destination', async () => {
  for (const fault of ['cold', 'fsync', 'first', 'last', 'picker', 'cancel', 'none']) {
    const { api, fileIo, load } = sandbox({
      '@kit.ArkData': { uniformTypeDescriptor: { UniformDataType: { MARKDOWN: 'md' } } },
      '@kit.ShareKit': { systemShare: {}, harmonyShare: {} }, './NativeImmersiveUI': {},
    })
    const target = '/sandbox/export.md'
    const ctx = context()
    const storage = new api.NativeChatStorage()
    const sessions = [conversation(api, 1, 'first body'), conversation(api, 1, 'second body')]
    await storage.saveConversations(ctx, { sessions, activeId: null })
    const rows = (await storage.loadConversations(ctx, true)).sessions
    const plan = api.prepareHistoryExport(ctx, storage, rows)
    const changeCatalog = async () => {
      sessions[0].messages[0].content += ' changed'
      await storage.saveConversations(ctx, { sessions, activeId: null })
    }
    const kit = load('@kit.CoreFileKit')
    kit.picker = {
      DocumentSaveOptions: class {},
      DocumentViewPicker: class {
        async save() {
          if (fault === 'picker') await changeCatalog()
          return fault === 'cancel' ? [] : [target]
        }
      },
    }
    const share = load('./NativeHarmonyShare')
    fileIo.data.set(target, Buffer.from('previous document'))
    let opened = 0, chunks = 0
    const open = fileIo.open
    fileIo.open = async (path, mode) => {
      if (path === target) {
        opened++
        if (mode & fileIo.OpenMode.TRUNC) fileIo.data.set(target, Buffer.alloc(0))
      }
      return open(path, mode)
    }
    const sync = fileIo.fsync
    fileIo.fsync = async fd => {
      if (fault === 'fsync' && fd.endsWith('.md')) throw new Error('fsync failed')
      return sync(fd)
    }
    const write = fileIo.write
    fileIo.write = async (fd, ...args) => {
      const length = await write(fd, ...args)
      if (fd.endsWith('.md') && ++chunks === (fault === 'first' ? 1 : fault === 'last' ? 2 : -1)) await changeCatalog()
      return length
    }
    const read = async id => {
      if (fault === 'cold' && id === rows[1].id) throw new Error('read failed')
      return plan.loadBody(id)
    }
    const task = share.exportSessionsAsMarkdown(ctx, rows, false, 'en-US', read, plan.checkCurrent)
    if (fault === 'none' || fault === 'cancel') assert.equal(await task, fault === 'none')
    else await assert.rejects(task, fault === 'cold' ? /read failed/ : fault === 'fsync' ? /fsync failed/ : /EXPORT_CHANGED/)
    const output = fileIo.data.get(target).toString()
    assert.equal(opened, fault === 'none' ? 1 : 0, fault)
    if (fault === 'none') assert.match(output, /first body[\s\S]*second body/)
    else assert.equal(output, 'previous document', fault)
    assert.ok(!Array.from(fileIo.data.keys()).some(path => path.includes('/nuwa-share/')), fault)
  }
})

test('M-H05 model routes and request bodies share both output token cutoffs', async () => {
  const { api, http, load } = sandbox()
  const { buildNativeClaudeRequest } = load('./NativeAnthropicApi')
  const cases = [[255, undefined], [256, 256], [300.8, 300], [131072, 131072], [131073, undefined], [NaN, undefined]]
  const requests = fakeResponses(http, cases.map(() => finished('ok')))
  for (const [value, expected] of cases) {
    const active = api.activeNativeModelRoute({ ...config, authMode: 'api-key', maxOutputTokens: value }, '', '', '', '')
    assert.equal(active.maxOutputTokens, expected)
    const claude = buildNativeClaudeRequest('claude', [], undefined, false, false, value)
    assert.equal(claude.max_tokens, expected ?? 8192)
    await new api.NativeChatClient().send({ ...config, maxOutputTokens: value }, [{ role: 'user', content: 'q' }], () => {})
    assert.equal(requests.at(-1).body.max_tokens, expected)
  }
})
