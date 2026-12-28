'use strict'

/**
 * 模块职责：HarmonyOS 原生架构核心治理与数据不变量总回归测试套件（H1-H6 及十万级目录/工作室扩展基准），验证历史目录原子发布、工作室 32 MiB 读写锁、附件与计费隔离、上下文压缩守卫、侧边栏可取消分页检索与流式空库恢复。
 * 调用链与依赖：在 Node 22+ 下通过 `node:test` 运行，借助 `./native-test-runtime.cjs`、`./native-test-turn.cjs` 与 `./native-test-stream.cjs` 直接编译执行 `ets/native/` 与 `NativeChat.ets` 生产代码；支持 `NUWA_CATALOG_SIZE`、`NUWA_STUDIO_IMPORT_SIZE`、`NUWA_BINDING_SIZE` 环境变量开启 10 万~30 万规模基准测试。
 * 核心约束：
 * 1. 全程运行于内存沙箱文件系统与模拟流式 HTTP 之上，零真实网络套接字、零宿主磁盘写入、零外部凭据依赖，且严禁在诊断日志中泄露用户文件名、会话 ID 或原始正文。
 * 2. 所有涉及历史 `index.json` 与工作室 `studio-state.json` 的故障注入（短写、重命名中断、目录 `fsync` 失败、冷重启）均须保证任意时刻有且仅有一个可读且引用自洽的已提交版本。
 */
const assert = require('node:assert/strict')
const { test } = require('node:test')
const { readFileSync } = require('node:fs')
const { join, basename, dirname } = require('node:path')
const { createHash, randomUUID } = require('node:crypto')
const {
  ts, ets, native, MiB, context, buffer, noEntry, memoryStorage, util, cryptoFramework, transpile, sandbox,
  pageFile, pageSource, pageStruct, pageMethods, conversation,
} = require('./native-test-runtime.cjs')

test('request usage runs independently of chat, attachment and network modules', () => {
  const usage = {}
  const source = readFileSync(join(native, 'NativeRequestUsage.ets'), 'utf8')
  new Function('exports', 'require', transpile(source, 'NativeRequestUsage'))(usage,
    spec => assert.fail('Unexpected usage dependency ' + spec))
  const main = usage.mergeNativeRequestUsage(undefined, { inputTokens: 300000, outputTokens: 90 }, 12)
  const side = usage.mergeNativeRequestUsage(main, { inputTokens: 10000, outputTokens: 50 }, 13, false)
  assert.equal(side.lastRequestInputTokens, 300000)
  assert.equal(side.requestCompactionsUpdatedAt, 12)
  const last = usage.mergeNativeRequestUsage(side, { inputTokens: 397000, outputTokens: 30 }, 13)
  assert.equal(last.inputTokens, 707000)
  assert.equal(last.outputTokens, 170)
  assert.equal(last.lastRequestInputTokens, 397000)
  assert.equal(last.requestCompactionsUpdatedAt, 13)
})

test('H1: unpublished failures reclaim staging space, published failures retain every referenced original', async () => {
  for (const afterRename of [false, true]) {
    const { api, fileIo } = sandbox()
    const ctx = context()
    const storage = new api.NativeChatStorage()
    const initial = { sessions: [conversation(api, 1)], activeId: null }
    const save = history => storage.saveConversations(ctx, history)
    await save(initial)
    const incoming = conversation(api, 1)
    const ids = [randomUUID(), randomUUID()]
    incoming.archiveJson = JSON.stringify({ session: { id: incoming.id, messages: [] },
      source: { blobId: ids[0] }, images: [{ blobId: ids[1], path: 'fixture.png' }] })
    for (const id of ids) fileIo.data.set(api.backupImagePath(ctx, id), Buffer.from('original'))
    let published = false
    fileIo.rename = async (from, to) => {
      if (to.endsWith('/index.json')) {
        if (!afterRename) throw new Error('before rename')
        published = true
      }
      fileIo.renameSync(from, to)
    }
    fileIo.fsync = async fd => { if (published && fd.endsWith('/nuwa-native-history')) throw new Error('after rename') }
    const commit = api.commitChatBackup(ctx, initial, [incoming], save)
    if (!afterRename) await assert.rejects(commit, /before rename/)
    else assert.equal((await commit).pendingSync, true)
    fileIo.fsync = async () => {}
    const restarted = await new api.NativeChatStorage().loadConversations(ctx)
    assert.equal(restarted.sessions.length, afterRename ? 2 : 1)
    assert.equal(restarted.sessions.some(s => s.unreadable), false)
    for (const id of ids) assert.equal(fileIo.data.has(api.backupImagePath(ctx, id)), afterRename)
    if (afterRename) {
      const retry = await api.commitChatBackup(ctx, restarted, [incoming], save)
      assert.equal(retry.importedCount, 0)
      for (const id of ids) assert.equal(fileIo.data.get(api.backupImagePath(ctx, id)).toString(), 'original')
    }
  }
})

test('H2: delayed mkdir, short writes, invalid JSON, oversized reads and 32 MiB UTF-8 boundary', async () => {
  const { api, fileIo } = sandbox()
  const ctx = context()
  const storage = new api.NativeCharacterStudioStorage()
  const empty = await storage.load(ctx)
  const mkdir = fileIo.mkdir
  fileIo.mkdir = async dir => { await new Promise(resolve => setImmediate(resolve)); await mkdir(dir) }
  await storage.save(ctx, empty)
  const path = ctx.filesDir + '/nuwa-character-studio/studio-state.json'
  const original = fileIo.data.get(path)
  const write = fileIo.writeSync
  fileIo.writeSync = (fd, bytes) => write(fd, bytes) - 1
  await assert.rejects(storage.save(ctx, empty), /Incomplete/)
  assert.deepEqual(fileIo.data.get(path), original)
  await assert.rejects(storage.saveAvatarBytes(ctx, new Uint8Array([1, 2])), /Incomplete/)
  fileIo.writeSync = write
  const close = fileIo.closeSync
  fileIo.closeSync = () => { throw new Error('close failed') }
  await assert.rejects(storage.load(ctx))
  fileIo.closeSync = close
  await assert.rejects(storage.save(ctx, empty))
  assert.equal(fileIo.data.get(path), original)
  for (const bytes of [Buffer.alloc(0), Buffer.from('{'), Buffer.from('{}'), Buffer.alloc(32 * MiB + 1)]) {
    fileIo.data.set(path, bytes)
    await assert.rejects(storage.load(ctx))
    await assert.rejects(storage.save(ctx, empty))
    assert.equal(fileIo.data.get(path), bytes)
  }
  fileIo.data.set(path, original)
  const restored = await storage.load(ctx)
  restored.padding = '汉'
  restored.padding += 'a'.repeat(32 * MiB - Buffer.byteLength(JSON.stringify(restored)))
  await storage.save(ctx, restored)
  assert.equal(fileIo.data.get(path).length, 32 * MiB)
  assert.equal((await storage.load(ctx)).padding.length, restored.padding.length)
  restored.padding += '!'
  await assert.rejects(storage.save(ctx, restored), /STUDIO_SIZE_LIMIT/)
  assert.equal(fileIo.data.get(path).length, 32 * MiB)
})

test('studio: a large binding read is shared and fully validated before the first edit can commit', async () => {
  const { api, fileIo, load } = sandbox()
  const store = new api.NativeCharacterStudioStorage()
  const ctx = context()
  const path = ctx.filesDir + '/nuwa-character-studio/studio-state.json'
  const initial = await store.load(ctx)
  const expected = api.createEmptyStudioSnapshot()
  expected.bindings = Array.from({ length: 19000 }, (_, i) => ({
    sessionId: '分支-' + i, mode: 'creation_session', groupId: 'project-' + (i % 31), createdAt: i,
  }))
  expected.invocations.push({ id: 'older', sessionId: '分支-17' })
  await store.save(ctx, expected)
  const bytes = fileIo.data.get(path)
  let release, paused, turns = 0, reads = 0
  const resume = new Promise(resolve => { release = resolve })
  const entered = new Promise(resolve => { paused = resolve })
  load('./NativeDevicePerf').yieldNativeTurn = async () => {
    if (++turns === 2) { paused(); await resume }
  }
  const read = fileIo.readSync
  fileIo.readSync = (...args) => { reads++; return read(...args) }
  const request = store.load(ctx)
  await entered
  const repeated = store.load(ctx)
  await assert.rejects(store.load(context()), /Another Studio/)
  await assert.rejects(store.save(ctx, initial), /still loading/)
  assert.equal(fileIo.data.get(path), bytes)
  release()
  const loaded = await request
  assert.equal(loaded, await repeated)
  const chunk = 256 * 1024
  assert.ok(reads > 1)
  assert.equal(reads, Math.ceil(bytes.length / chunk))
  assert.ok(turns >= 4)
  assert.deepEqual(loaded, expected)
  const edited = { ...loaded, invocations: [...loaded.invocations, { id: 'new', sessionId: '分支-91' }] }
  const saving = store.save(ctx, edited)
  const reopen = store.load(ctx)
  await saving
  assert.deepEqual(await reopen, edited)
  assert.deepEqual(await new api.NativeCharacterStudioStorage().load(ctx), edited)
})

test('studio: large noncanonical data remains readable, invalid tails and interrupted reads never unlock writes', async () => {
  const { api, fileIo, load } = sandbox()
  const store = new api.NativeCharacterStudioStorage()
  const ctx = context()
  const path = ctx.filesDir + '/nuwa-character-studio/studio-state.json'
  const original = await store.load(ctx)
  const session = { sessionId: 'large', mode: 'character_chat', characterId: 'hero', createdAt: 7 }
  const fixture = { ...original, bindings: [session, { ...session, sessionId: 'end' }] }
  const text = JSON.stringify({ ...fixture, bindings: [
    { ...session, label: '文'.repeat(530000) + '},{' + '字'.repeat(530000) }, session,
  ] })
  const canonical = JSON.stringify({ ...fixture, bindings: Array(16500).fill(session) })
  const nested = canonical.replace('"version":1', '"version":1,"extra":{"bindings":[]}')
  const duplicate = canonical.replace('"invocations":[]', '"bindings":[],"invocations":[]')
  const spaced = canonical.replace('"bindings":[', '"bindings" : [')
  for (const raw of [text, nested, duplicate, spaced, canonical]) {
    const data = Buffer.from(raw)
    fileIo.data.set(path, data)
    assert.deepEqual(await store.load(ctx), JSON.parse(raw))
    assert.equal(fileIo.data.get(path), data)
  }
  const suffix = canonical.lastIndexOf('],"invocations":[')
  const badSuffix = canonical.slice(0, suffix)
  for (const data of [Buffer.from(badSuffix + ',]' + canonical.slice(suffix + 1)),
    Buffer.from(badSuffix + ',null' + canonical.slice(suffix)),
    Buffer.from(badSuffix + ',{"mode":"other","sessionId":"bad"}' + canonical.slice(suffix)),
    Buffer.from(canonical.slice(0, -1)), Buffer.concat([Buffer.from(canonical), Buffer.of(255)])]) {
    fileIo.data.set(path, data)
    await assert.rejects(store.load(ctx))
    await assert.rejects(store.save(ctx, original))
    assert.equal(fileIo.data.get(path), data)
  }
  const data = Buffer.from(canonical)
  fileIo.data.set(path, data)
  let turns = 0
  load('./NativeDevicePerf').yieldNativeTurn = async () => { if (++turns === 2) throw new Error('cancel read') }
  await assert.rejects(store.load(ctx), /Studio snapshot read failed/)
  await assert.rejects(store.save(ctx, original))
  assert.equal(fileIo.data.get(path), data)
  assert.deepEqual(await store.load(ctx), JSON.parse(canonical))
})

const { studioSnapshot, config, fixtureAttachment, turn, invoke } = require('./native-test-turn.cjs')

test('H3: 16 status memories keep the actual first 8, v1 ordering is stable, avatar bytes and split branches survive either restore order', async () => {
  const { api, fileIo } = sandbox()
  const ctx = context()
  const storage = new api.NativeCharacterStudioStorage()
  const chat = conversation(api, 1, 'from backup')
  const snapshot = studioSnapshot(api, chat)
  const avatar = new Uint8Array([137, 80, 78, 71, 1, 2, 3])
  snapshot.characters[0].avatarUri = await storage.saveAvatarBytes(ctx, avatar, 'png')
  const assets = await storage.collectAvatars(ctx, snapshot.characters)
  const json = api.exportAllStudioDataJson(snapshot, assets, [chat])
  assert.equal(json.includes(ctx.filesDir), false)
  const active = s => api.retrieveLocalKnowledge('天色如何？', '', [], s.characters[0], 2400).activeStateMemories.map(m => m.id)
  assert.deepEqual(active(snapshot), ['m16', 'm15', 'm14', 'm13', 'm12', 'm11', 'm10', 'm9'])
  const original = conversation(api, 1, 'local branch')
  original.id = chat.id
  original.createdAt -= 1000
  const merged = api.mergeChatBackup({ sessions: [original], activeId: null }, [chat]).history
  const split = merged.sessions.find(s => s.id !== chat.id)
  assert.ok(split && split.archiveSessionId === chat.id)
  for (const order of [[], [original], merged.sessions]) {
    const payload = api.importProjectOrWorldbookJson(json)
    await storage.restoreAvatars(ctx, payload, [])
    const first = api.importStudioPayloadIntoSnapshot(api.createEmptyStudioSnapshot(), payload, undefined, order)
    if (order.length === 1) assert.notEqual(first.bindings[0].sessionId, original.id)
    const restored = api.resolveStudioBindings(first, merged.sessions)
    assert.equal(restored.bindings[0].sessionId, split.id)
    assert.deepEqual(active(restored), active(snapshot))
    assert.deepEqual(restored.characters[0].memories, snapshot.characters[0].memories)
    assert.deepEqual([...fileIo.data.get(restored.characters[0].avatarUri)], [...avatar])
  }
  const v1 = JSON.parse(json)
  delete v1.version
  for (const memory of v1.characters[0].memories) { delete memory.createdAt; delete memory.updatedAt }
  const old = api.importStudioPayloadIntoSnapshot(api.createEmptyStudioSnapshot(), api.importProjectOrWorldbookJson(JSON.stringify(v1)))
  assert.deepEqual(active(old), active(snapshot))
})

function studioPackage(bindings) {
  return { sourceFormat: 'fixture', characters: [], groups: [], worldbook: [], bindings }
}
function studioLink(sessionId, sourceSessionId, sessionCreatedAt, groupId = 'g') {
  return { sessionId, sourceSessionId, sessionCreatedAt, mode: 'creation_session', groupId, createdAt: 1 }
}

test('studio import: source and timestamp deduplicate in order, including absent dates, zero and irregular IDs', () => {
  const { api } = sandbox()
  const snapshot = api.createEmptyStudioSnapshot()
  const first = { ...studioLink('held', 'a:0'), extension: { key: 1 } }
  snapshot.bindings = [first]
  const payload = studioPackage([
    studioLink('discard-existing', 'a:0', undefined, 'other'),
    studioLink('zero', 'a:0', 0), studioLink('discard-zero', 'a:0', -0, 'other'),
    studioLink('one', 'a:0', 1), studioLink('discard-one', 'a:0', 1, 'other'),
    studioLink('two', 'a:0', 2), studioLink('discard-two', 'a:0', 2, 'other'),
    studioLink('a', undefined, 0), studioLink('__proto__'), studioLink('constructor'),
    { ...studioLink('a\u0000b|1:2 🐾'), extra: 1 }, studioLink('discard', 'a\u0000b|1:2 🐾'),
  ])
  const start = structuredClone({ snapshot, payload })
  const current = api.importStudioPayloadIntoSnapshot(snapshot, payload, 'replacement')
  const ids = ['held', 'zero', 'one', 'two', 'a', '__proto__', 'constructor', 'a\u0000b|1:2 🐾']
  assert.deepEqual(current.bindings.map(row => row.sessionId), ids)
  assert.equal(current.bindings[0], first)
  assert.ok(current.bindings.slice(1).every(row => row.groupId === 'replacement'))
  assert.equal('extra' in current.bindings.at(-1), false)
  assert.deepEqual(api.importStudioPayloadIntoSnapshot(current, payload, 'new').bindings, current.bindings)
  assert.deepEqual({ snapshot, payload }, start)
})

test('studio import: first local wins, same-time splits stay pending and only a missing split permits a local fallback', () => {
  const { api } = sandbox()
  const snapshot = api.createEmptyStudioSnapshot()
  const sessions = [{ id: 'same', createdAt: 1 }, { id: 'source', createdAt: 2 },
    { id: 'unique', archiveSessionId: 'elsewhere', createdAt: 0 }]
  for (let i = 0; i < 16; i++) sessions.push({ id: 'branch' + i, archiveSessionId: 'source', createdAt: i })
  sessions.push({ id: 'dup', archiveSessionId: 'source', createdAt: 2 })
  sessions.push({ id: 'fallback', createdAt: 7 }, { id: 'wrong', archiveSessionId: 'fallback', createdAt: 5 })
  const original = { ...studioLink('same'), extension: 'keep' }
  const ambiguous = { ...studioLink('undecided', 'source', 2), extra: true }
  snapshot.bindings = [
    studioLink('coalesce', 'same', 1), studioLink('conflict', 'same', 1, 'other'),
    original, studioLink('same', undefined, undefined, 'other'),
    ambiguous, studioLink('undated', 'source'), studioLink('fresh', 'source', 0),
    studioLink('missing', 'fallback', 7), studioLink('only', 'elsewhere'),
  ]
  const start = structuredClone({ snapshot, sessions })
  const current = api.resolveStudioBindings(snapshot, sessions)
  const links = current.bindings
  assert.match(links[0].sessionId, /^pending-/)
  assert.equal(links[0].groupId, 'other')
  assert.equal(links[1], original)
  assert.equal(links[3], ambiguous)
  assert.deepEqual(links.slice(1).map(item => item.sessionId),
    ['same', 'same', 'undecided', 'undated', 'branch0', 'fallback', 'unique'])
  assert.deepEqual({ snapshot, sessions }, start)
  // A conflict stays unresolved on another pass. The generated pending ID may rotate.
  const next = api.resolveStudioBindings(current, sessions)
  assert.match(next.bindings[0].sessionId, /^pending-/)
  assert.deepEqual(next.bindings.slice(1), links.slice(1))
})

test('studio import: source, local and branch probes stay bounded when replaying a large group', () => {
  const { api } = sandbox()
  const count = 192
  const probes = [0, 0, 0]
  const repeated = api.createEmptyStudioSnapshot()
  const collisions = api.createEmptyStudioSnapshot()
  const splits = api.createEmptyStudioSnapshot()
  const imported = []
  const sessions = []
  const branches = []
  for (let i = 0; i < count; i++) {
    const id = 's' + i
    imported.push(studioLink(id, id, i))
    repeated.bindings.push({ ...studioLink(id, id, i), get sourceSessionId() { probes[0]++; return id } })
    collisions.bindings.push({ ...studioLink(id), get sourceSessionId() { probes[1]++; return undefined } })
    sessions.push({ id, createdAt: i })
    branches.push({ id, archiveSessionId: 'origin', get createdAt() { probes[2]++; return i } })
    splits.bindings.push(studioLink(id, 'origin', i))
  }
  collisions.bindings.push(...imported)
  assert.deepEqual(api.importStudioPayloadIntoSnapshot(repeated, studioPackage(imported), undefined, sessions).bindings, repeated.bindings)
  assert.deepEqual(api.resolveStudioBindings(collisions, sessions).bindings, collisions.bindings.slice(0, count))
  assert.equal(api.resolveStudioBindings(splits, branches), splits)
  assert.ok(probes.every(value => value < 20 * count), 'excessive repeated scans ' + probes.join(', '))
})

test('studio import: replay the same Studio JSON after saving and reopening a split catalog', async () => {
  const { api } = sandbox()
  const ctx = context()
  const original = api.createEmptyStudioSnapshot()
  const origin = '分支:0|__proto__'
  original.creationGroups = [{ id: 'g', name: '项目', description: '', characterIds: [], createdAt: 1, updatedAt: 1 }]
  const branches = []
  for (let i = 0; i < 192; i++) {
    original.bindings.push(studioLink('temporary-' + i, origin, i))
    branches.push({ id: 'branch-' + i, archiveSessionId: origin, createdAt: i })
  }
  const text = api.exportAllStudioDataJson(original)
  const readPackage = () => api.importProjectOrWorldbookJson(text)
  const store = new api.NativeCharacterStudioStorage()
  const first = api.importStudioPayloadIntoSnapshot(await store.load(ctx), readPackage(), undefined, branches)
  assert.deepEqual(first.bindings.map(link => link.sessionId), branches.map(row => row.id))
  await store.save(ctx, first)
  const reopened = await new api.NativeCharacterStudioStorage().load(ctx)
  const replay = api.importStudioPayloadIntoSnapshot(reopened, readPackage(), undefined, [...branches].reverse())
  assert.deepEqual(replay.bindings, reopened.bindings)
  for (let i = 0; i < branches.length; i++) {
    assert.equal(replay.bindings[i], reopened.bindings[i])
    assert.equal(replay.bindings[i].sourceSessionId, origin)
    assert.equal(replay.bindings[i].sessionCreatedAt, i)
  }
})

test('H4: new sessions use the same switch as existing ones, including in-flight attachment completion', async () => {
  const { api } = sandbox()
  const first = conversation(api, 1)
  const second = conversation(api, 0)
  const calls = []
  const page = pageMethods(api, ['activate', 'rememberCurrentDraft', 'restoreDraft', 'draftItems', 'updateDraftItems', 'persistDrafts'])
  let rows
  Object.assign(page, {
    loaded: true, draftDirty: true, draftStorageReady: true, drafts: new Map(), draftHistoryWrites: new Map(),
    removedDraftFiles: new Map(), draftStorage: { save: async (_, saved) => { rows = saved } },
    history: { sessions: [first], activeId: first.id }, draft: 'pending text',
    draftFiles: [{ item: { id: 'ready' }, state: 'ready' }, { item: { id: 'pending' }, state: 'uploading' }],
    session(id) { return this.history.sessions.find(s => s.id === id) },
    host: () => ({}), canModifyHistory: () => true, syncActiveCompactionProgress() {}, cancelSmoothScroll() {}, closeInlineCamera() {},
    stopVoice() { calls.push('voice') }, closeMessageEditor() { calls.push('editor') },
    scrollToLatest() {}, save() {}, setDrawer() {}, syncContinuationState() {}, trimConversationCache() {},
    scheduleDraftSave() { this.draftDirty = true }, removeDraftOriginals() {},
  })
  page.activate(second.id, '', second)
  assert.deepEqual([page.draft, page.draftFiles.length], ['', 0])
  page.updateDraftItems(first.id, page.draftItems(first.id).map(f => ({ ...f, state: 'ready' })))
  await page.persistDrafts()
  assert.deepEqual(rows.map(row => [row.sessionId, row.text, row.files.length]), [[first.id, 'pending text', 2]])
  page.activate(first.id)
  assert.equal(page.draft, 'pending text')
  assert.deepEqual(page.draftFiles.map(f => f.state), ['ready', 'ready'])
  assert.deepEqual(calls, ['voice', 'editor', 'voice', 'editor'])
})

test('repeated composer lookups skip a blank chat and validate the current row after reordering', () => {
  const page = pageMethods({}, ['session'])
  const last = { id: 'last' }
  let inspected = 0
  const sessions = [{ get id() { inspected++; return 'first' } }, last]
  page.history = { sessions, activeId: null }
  page.lastSessionIndex = -1
  assert.equal(page.session(), undefined)
  assert.equal(inspected, 0)
  page.history.activeId = 'last'
  assert.equal(page.session(), last)
  assert.equal(inspected, 1)
  for (let i = 0; i < 50; i++) assert.equal(page.session(), last)
  assert.equal(inspected, 1)
  const updated = { id: 'last', title: 'updated' }
  page.history.sessions = [sessions[0], updated]
  assert.equal(page.session(), updated)
  page.history.sessions = [{ id: 'extra' }, ...page.history.sessions]
  assert.equal(page.session(), updated)
  page.history.sessions.pop()
  assert.equal(page.session(), undefined)
  assert.equal(page.session('first'), sessions[0])
})

test('Activating a catalog row queues its body ahead of its checkpoint and does not publish stale jumps', () => {
  const { api } = sandbox()
  const first = conversation(api, 3)
  const second = { ...conversation(api, 4), unloaded: true, messages: [], rootMessageId: null }
  const calls = []
  const page = pageMethods(api, ['activate'])
  Object.assign(page, {
    history: { sessions: [first, second], activeId: first.id },
    session(id) { return this.history.sessions.find(s => s.id === id) },
    host: () => ({}), canModifyHistory: () => true, syncActiveCompactionProgress() {}, cancelSmoothScroll() {},
    closeInlineCamera() {}, rememberCurrentDraft() {}, restoreDraft() {}, stopVoice() {}, closeMessageEditor() {},
    scrollToLatest() {}, setDrawer() {}, syncContinuationState() {},
    save(_, checkpoint) { calls.push(checkpoint ? 'checkpoint' : 'full') },
    retryConversation(id) { calls.push('read:' + id) },
    applyPendingJumpIfReady() { calls.push('jump:' + this.pendingJumpMessageId) },
    // FL-10：缓存会话的搜索跳转不再在 activate 内同步消费，而是等新建 List 首次布局完成后再定位。
    schedulePendingJumpAfterLayout(id) { calls.push('schedule:' + id) },
  })
  page.activate(second.id, 'target')
  assert.equal(page.history.activeId, second.id)
  assert.deepEqual(calls.splice(0), ['read:' + second.id, 'checkpoint'])
  page.activate(second.id, 'retry')
  assert.deepEqual(calls.splice(0), ['read:' + second.id])
  page.activate(first.id, 'known')
  assert.deepEqual(calls.splice(0), ['checkpoint', 'schedule:' + first.id])
  assert.equal(page.pendingJumpMessageId, 'known')
  const fresh = conversation(api, 0)
  page.activate(fresh.id, '', fresh)
  assert.deepEqual(calls, ['full'])
})

const { event, fragment, finished, later, prompt, fakeResponses } = require('./native-test-stream.cjs')

function oldSpan(session, start, end, options = {}) {
  return { id: randomUUID(), startMessageId: session.messages[(start - 1) * 2].id, endMessageId: session.messages[end * 2 - 1].id,
    coveredRounds: end - start + 1, originalTokensEstimate: 1, summaryTokensEstimate: 1500, summary: '汉'.repeat(1000),
    title: '已存记忆', source: 'manual', createdAt: 1700000010000, updatedAt: 1700000010000, ...options }
}

test('OpenAI, Gemini and Anthropic distinguish termination, truncation, malformed frames and EOF', async () => {
  const { api, http } = sandbox()
  const client = new api.NativeChatClient()
  const rows = [
    ['openai', fragment('正文'), 'interrupted'],
    ['openai', fragment('正文') + event('{bad') + event('[DONE]'), 'protocol'],
    ['openai', finished('正文'), 'end_turn'],
    ['openai', fragment('正文') + event('[DONE]'), 'end_turn'],
    ['openai', fragment('正文', 'stop').trimEnd(), 'end_turn'],
    ['openai', fragment('正文', 'length') + event('[DONE]'), 'max_tokens'],
    ['openai', fragment('正文', 'tool_calls'), 'tool_use'],
    ['openai', fragment('正文', 'content_filter'), 'refusal'],
    ['openai', fragment('正文', 'unexpected'), 'unknown'],
    ['gemini', event({ candidates: [{ content: { parts: [{ text: '正文' }] } }] }), 'interrupted'],
    ['gemini', event({ candidates: [{ finishReason: 'STOP', content: { parts: [{ text: '正文' }] } }] }), 'end_turn'],
    ['anthropic', event({ type: 'message_start', message: {} }), 'interrupted'],
    ['anthropic', event({ type: 'message_delta', delta: { stop_reason: 'end_turn' } }) + event({ type: 'message_stop' }), 'end_turn'],
  ]
  const requests = fakeResponses(http, rows.map(row => row[1]))
  for (const [protocol, , expected] of rows) {
    const sent = client.send({ ...config, protocol }, prompt, () => {})
    if (['interrupted', 'protocol'].includes(expected)) {
      await assert.rejects(sent, err => err.kind === expected && (protocol === 'anthropic' || err.receivedContent))
    } else assert.equal((await sent).stopReason, expected)
  }
  assert.equal(requests.length, rows.length)
  assert.ok(requests.every(request => request.destroyed))
})

test('history estimate, gaps, tail, version and repeated usage snapshots remain independent after restart', async () => {
  const { api } = sandbox()
  let session = conversation(api, 20)
  const old = oldSpan(session, 1, 5, { coveredRounds: 900 })
  const next = oldSpan(session, 8, 12)
  const disabled = oldSpan(session, 13, 14, { disabled: true })
  session = api.updateConversationCompactions(session, [old, next, disabled], 1700000010000)
  const message = session.messages.at(-1)
  const page = pageMethods(api, ['applyReplyOutcome'])
  const reply = { message, requestRevision: session.compactionsUpdatedAt }
  const main = (input, output) => page.applyReplyOutcome(reply, {
    stopReason: 'end_turn', canPrefill: true, usage: { inputTokens: input, outputTokens: output, cachedInputTokens: 1 },
  }, [])
  main(3000, 10)
  main(3000, 15)
  message.usage = api.mergeNativeRequestUsage(message.usage, { inputTokens: 1800, outputTokens: 17 }, reply.requestRevision, false)
  assert.equal(message.usage.lastRequestInputTokens, 3000)
  reply.usageBeforeRequest = message.usage
  main(5000, 25)
  main(5000, 25)
  assert.equal(message.usage.inputTokens, 9800)
  assert.equal(message.usage.outputTokens, 57)
  assert.equal(message.usage.cachedInputTokens, 2)
  const stats = api.inspectNativeContextStats(session)
  assert.equal(stats.activeCompactions[0].span.summaryTokensEstimate, 650)
  assert.equal(stats.disabledCompactions[0].span.summaryTokensEstimate, 650)
  assert.equal(session.compactions[0].summaryTokensEstimate, 1500)
  assert.equal(session.compactions[0].summary, old.summary)
  assert.deepEqual([stats.totalRounds, stats.compactedRounds, stats.uncoveredGapRounds, stats.retainedTailRounds], [20, 10, 2, 8])
  const rounds = api.extractNativeContextRounds(session)
  const expected = 2 * 650 + rounds.filter(r => [6, 7].includes(r.roundNumber) || r.roundNumber > 12)
    .reduce((sum, r) => sum + api.estimateNativeRoundTokens(r), 0)
  assert.equal(stats.estimatedProjectedTokens, expected)
  assert.equal(stats.pressure, expected / api.DISPLAY_CONTEXT_WINDOW_TOKENS)
  assert.equal(stats.latestRequestInputTokens, 5000)
  assert.equal(stats.effectiveTokens, 5000)
  assert.equal(stats.latestRequestPredatesCompaction, false)
  const edited = api.updateConversationCompactions(session, api.updateNativeCompactionSummary(old.id, '新记忆', session.compactions).spans,
    session.compactionsUpdatedAt)
  const stale = api.inspectNativeContextStats(edited)
  assert.equal(stale.latestRequestInputTokens, 5000)
  assert.equal(stale.latestRequestPredatesCompaction, true)
  assert.equal(stale.effectiveTokens, stale.estimatedProjectedTokens)
  assert.equal(api.inspectNativeContextStats(session, session.messages.slice(0, -2)).latestRequestInputTokens, undefined)
  const ctx = context()
  const storage = new api.NativeChatStorage()
  await storage.saveConversations(ctx, { sessions: [session], activeId: session.id })
  const reloaded = await new api.NativeChatStorage().loadConversations(ctx)
  assert.deepEqual(api.inspectNativeContextStats(reloaded.sessions[0]), stats)
  assert.equal(reloaded.sessions[0].messages.at(-1).usage.inputTokens, 9800)
})

test('compaction publishes only a complete, meaningful, net-smaller summary through the actual stream', async () => {
  const { api, http } = sandbox()
  const session = conversation(api, 20)
  const [target] = api.selectBatchNativeCompactionTargets(session)
  assert.ok(target)
  const cases = [
    [fragment('未结束'), 'incomplete'],
    [fragment('截断', 'length') + event('[DONE]'), 'truncated'],
    [fragment('工具', 'tool_calls'), 'incomplete'],
    [fragment('拒绝', 'content_filter'), 'incomplete'],
    [finished(''), 'invalid'],
    [finished('<!-- KEYWORDS: 旅者、城门 -->'), 'invalid'],
    [finished('<!-- KEYWORDS:  -->'), 'invalid'],
    [finished('<!-- only comments -->'), 'invalid'],
    [finished('…！  ----'), 'invalid'],
    [finished('汉'.repeat(target.originalTokensEstimate * 2)), 'no_savings'],
    [finished('旅者抵达城门。\n<!-- KEYWORDS: 旅者、城门 -->'), 'accepted'],
  ]
  const requests = fakeResponses(http, cases.map(([data]) => data))
  const saved = []
  for (const [, expected] of cases) {
    const results = []
    const outcome = await new api.NativeCompactionRunner().runTargets(config, [target], 'manual',
      span => { saved.push(span); return true }, undefined, undefined, undefined, result => results.push(result))
    assert.equal(results.length, 1)
    assert.equal(results[0].result, expected)
    assert.equal(outcome.succeeded, expected === 'accepted' ? 1 : 0)
    assert.equal(outcome.status, expected === 'accepted' ? 'success' : 'failed')
  }
  assert.equal(requests.length, cases.length)
  assert.equal(saved.length, 1)
  assert.equal(saved[0].summary, '旅者抵达城门。')
  assert.deepEqual(saved[0].keywords, ['旅者', '城门'])
  assert.throws(() => api.acceptNativeCompactionSummary({ ...target, originalTokensEstimate: 50 }, 'auto',
    '看似很短的摘要', 'end_turn'), err => err.reason === 'no_savings')
})

test('one batch retains failed and orphaned backups, detects edits, branch swaps and concurrent compaction', async () => {
  const { api, http } = sandbox()
  let session = conversation(api, 20)
  const original = api.selectBatchNativeCompactionTargets(session)[0]
  const { left, right } = api.splitNativeCompactionTarget(original)
  const backup = t => oldSpan(session, t.startRoundNumber, t.endRoundNumber, { disabled: true })
  const kept = backup(right)
  const deleted = backup(left)
  const spanning = backup(original)
  const orphan = { ...backup(original), endMessageId: 'missing' }
  session = api.updateConversationCompactions(session, [kept, deleted, spanning, orphan])
  const guard = new api.NativeCompactionCommitGuard(session)
  const accepted = t => api.acceptNativeCompactionSummary(t, 'manual', '短摘要', 'end_turn')
  const commit = (span, target) => {
    const next = guard.commit(session, span, target, true)
    if (next) session = next
    return !!next
  }
  fakeResponses(http, [finished('有效记忆'), fragment('中断内容', 'length')])
  const result = await new api.NativeCompactionRunner().runTargets(config, [left, right], 'manual', commit)
  assert.deepEqual([result.status, result.succeeded, result.failed, result.failureReason], ['partial', 1, 1, 'truncated'])
  assert.deepEqual(session.compactions.filter(c => c.disabled).map(c => c.id), [kept.id, spanning.id, orphan.id])
  assert.equal(api.inspectNativeContextStats(session).compactedRounds, left.rounds.length)
  assert.ok(guard.matches(session))
  for (const change of [
    s => { s.messages[0].content += 'edited' },
    s => { s.messages[0].selectedChildId = undefined },
    s => { s.compactions[0].summary = 'manual edit' },
    s => { s.compactionsUpdatedAt++ },
    s => { s.compactions[0].disabled = false },
    s => { s.messages[0].files = [fixtureAttachment('new')] },
  ]) {
    const other = structuredClone(session)
    change(other)
    assert.equal(guard.commit(other, accepted(right), right, true), undefined)
  }
  // A late result may arrive after the user restores the original text.
  fakeResponses(http, [() => { session.compactions[0].summary = 'manual edit'; return finished('迟到结果') }])
  const stale = await new api.NativeCompactionRunner().runTargets(config, [right], 'manual', commit)
  assert.equal(stale.succeeded, 0)
  assert.equal(stale.failureReason, 'changed')
  assert.equal(session.compactions[0].summary, 'manual edit')
  assert.equal(api.inspectNativeContextStats(session).compactedRounds, left.rounds.length)
})

test('aborting compaction wakes pending reads and live HTTP immediately', async () => {
  const { api, http } = sandbox()
  const session = conversation(api, 20)
  const [target] = api.selectBatchNativeCompactionTargets(session)
  target.rounds[0].question.files = [fixtureAttachment('doc')]
  for (const stage of ['read', 'live']) {
    const pending = () => new Promise(() => {})
    const requests = fakeResponses(http, [pending])
    const runner = new api.NativeCompactionRunner()
    const job = runner.runTargets(config, [target], 'auto', () => assert.fail('Must not publish'), undefined,
      undefined, stage === 'read' ? pending : undefined)
    await later()
    runner.abort()
    const result = await Promise.race([job, later().then(() => ({ status: 'unresolved' }))])
    assert.equal(result.status, 'aborted')
    assert.equal(requests.length, stage === 'read' ? 0 : 1)
    assert.ok(requests.every(request => request.destroyed))
  }
})

test('RankAI regular file boundaries and vision post-conversion checks apply only to the exact HTTPS origin', async () => {
  const { api, fileIo, http, logs } = sandbox()
  const ctx = context()
  const attachments = new api.NativeChatAttachments()
  const fallback = { ...config, baseUrl: 'https://example.invalid/v1' }
  for (const bad of [
    { ...config, baseUrl: 'http://api.rankai.rankchord.com' },
    { ...config, baseUrl: 'https://api.rankai.rankchord.com.invalid' },
    { ...config, baseUrl: 'https://api.rankai.rankchord.com:9443' },
    { ...config, baseUrl: 'https://invalid@api.rankai.rankchord.com/' },
    { ...config, accountToken: 'fixture' },
    { ...config, protocol: 'gemini' }, fallback,
  ]) {
    assert.equal(api.usesRankAIFileLimit(bad), false)
    assert.equal(api.nativeAttachmentByteLimit('a.txt', false, bad), 32 * MiB)
    assert.equal(api.nativeAttachmentByteLimit('a.pdf', false, bad), 64 * MiB)
  }
  assert.equal(api.nativeAttachmentByteLimit('a.png', true, config), 64 * MiB)
  assert.equal(api.NATIVE_ATTACHMENT_MAX_COUNT, 50)
  assert.equal(api.MAX_NATIVE_INLINE_TEXT_BYTES, 200 * 1024)
  for (const name of ['a.txt', 'a.xlsx', 'a.pdf']) {
    for (const size of [32 * MiB + 1, 50 * MiB]) api.validateNativeAttachmentBytes(name, false, size, config)
    assert.throws(() => api.validateNativeAttachmentBytes(name, false, 50 * MiB + 1, config), err => err.limit === 50)
  }
  let actual = 50 * MiB
  const uploads = []
  fileIo.stat = async () => ({ size: actual })
  http.HttpDataType = { STRING: 'str' }
  http.createHttp = () => ({
    request: async (url, options) => {
      uploads.push([url, options.multiFormDataList])
      return { responseCode: 200, result: JSON.stringify({ id: 'fixture-id' }) }
    },
    destroy() {},
  })
  const doc = fixtureAttachment(randomUUID(), { name: 'private-name.txt', size: actual })
  assert.equal(await attachments.upload(ctx, config, doc), 'fixture-id')
  assert.equal(uploads[0][1][0].data, 'user_data')
  actual++
  await assert.rejects(attachments.upload(ctx, config, doc), err => err.limit === 50)
  actual = 20 * MiB
  const image = fixtureAttachment(randomUUID(), { isImage: true, name: 'private-name.png', mimeType: 'image/png', size: actual })
  assert.equal(await attachments.upload(ctx, config, image), 'fixture-id')
  actual++
  image.size = actual
  await assert.rejects(attachments.upload(ctx, config, image), err => err.kind === 'vision')
  assert.equal(await attachments.upload(ctx, fallback, image), 'fixture-id')
  assert.equal(uploads.length, 3)
  assert.doesNotMatch(JSON.stringify(logs), /private-name|fixture-id|reference\.txt|simulated/)
})

test('H5: director and synthesis serialize the same attachment, character requests stay isolated and billing stays separate', async () => {
  const env = sandbox()
  const file = fixtureAttachment('confidential')
  const { session, page, director, calls, reply } = turn(env, [file])
  const requests = fakeResponses(env.http, [finished(invoke, 130), finished('敲门', 40), finished('轻叩城门。', 206)])
  await director()
  assert.equal(requests.length, 3)
  for (const index of [0, 2]) {
    assert.equal(JSON.stringify(requests[index].body).split(file.serverId).length - 1, 1)
  }
  assert.doesNotMatch(JSON.stringify(requests[1].body), /confidential|本轮问题/)
  assert.equal(calls.length, 1)
  assert.equal(calls[0].characterReply, '敲门')
  assert.equal(reply.message.content, '轻叩城门。')
  assert.equal(reply.message.usage.inputTokens, 376)
  assert.equal(reply.message.usage.lastRequestInputTokens, 206)
  assert.equal(reply.message.usage.outputTokens, 15)
  assert.equal(reply.message.canPrefill, false)
  const updated = env.api.updateConversationMessage(session, reply.message)
  assert.equal(updated.messages.at(-1).creationStage, 'synthesis')
  assert.equal(page.canContinue({ ...reply.message, status: 'stopped', canPrefill: true }), false)
  const retry = turn(env, [file])
  const resumed = fakeResponses(env.http, [finished('后文')])
  await retry.director({ ...config, prefill: { text: '前文', reasoning: '', thinkingSignature: '' } })
  assert.equal(retry.reply.message.content, '前文后文')
  assert.equal(resumed[0].body.messages.at(-1).content, '前文')
  assert.match(resumed[0].body.messages[0].content, /导演与叙事统筹/)
  assert.match(JSON.stringify(resumed[0].body), /remote-confidential/)
})

test('H6: stop during each of the three stages cancels the live request and late character output is discarded', async () => {
  for (const phase of [0, 1, 2]) {
    const env = sandbox()
    const { page, director, calls, reply } = turn(env, [])
    let finish
    const pending = () => new Promise(resolve => { finish = resolve })
    const requests = fakeResponses(env.http, [...[finished(invoke), finished('敲门')].slice(0, phase), pending])
    const job = director()
    await later()
    assert.equal(requests.length, phase + 1)
    page.stopReply()
    assert.equal(requests.at(-1).destroyed, true)
    await job
    const before = reply.message.content
    finish(finished('迟到结果'))
    await later()
    assert.equal(reply.message.content, before)
    assert.equal(requests.length, phase + 1)
    assert.equal(page.liveInvocations.length, 0)
    assert.equal(calls.length, phase === 2 ? 1 : 0)
  }
})

test('H6: older and interrupted extraction results cannot overwrite a newer slot or a manual edit', async () => {
  const env = sandbox()
  const { page, session, reply } = turn(env, [], {
    bindingForSession: id => ({ mode: 'character_chat', characterId: 'character', sessionId: id }),
  })
  Object.assign(reply.message, { content: '进入东门', status: 'done' })
  const result = value => JSON.stringify([{ content: value, category: '状态', slot_key: '位置' }])
  let finish
  const pending = () => new Promise(resolve => { finish = resolve })
  const requests = fakeResponses(env.http, [pending, finished(result('已到北门'))])
  const extract = () => page.extractCharacterMemoriesFromSession(page.characterById(), session.id)
  const older = extract()
  const newer = extract()
  assert.equal(requests[0].destroyed, true)
  assert.equal(await newer, 1)
  finish(finished(result('已到西门')))
  assert.equal(await older, 0)
  const card = page.characterById()
  assert.equal(card.memories[0].content, '已到北门')
  fakeResponses(env.http, [pending, fragment(result('已到西门'), 'length'), fragment(result('已到西门'))])
  const inFlight = extract()
  card.memories[0].content = '人工修订位置'
  finish(finished(result('已到南门')))
  assert.equal(await inFlight, 0)
  assert.equal(await extract(), 0)
  assert.equal(await extract(), 0)
  assert.equal(page.characterById().memories[0].content, '人工修订位置')
  assert.equal(page.memoryExtractions.size, 0)
})

test('H6: extraction only sees complete adjacent pairs, excluding failed, stopped, refused, templated and partial exchanges', async () => {
  const env = sandbox()
  const { page } = turn(env, [], {
    bindingForSession: id => ({ mode: 'character_chat', characterId: 'character', sessionId: id }),
  })
  const session = conversation(env.api, 8)
  page.history.sessions = [session]
  for (let i = 0; i < 8; ++i) {
    session.messages[2 * i].content = 'ask-' + i
    session.messages[2 * i + 1].content = 'answer-' + i
  }
  session.messages[3].status = 'error'
  session.messages[5].status = 'stopped'
  session.messages[7].stopReason = 'refusal'
  session.messages[9].stopReason = 'max_tokens'
  session.messages[11].stopReason = 'tool_use'
  session.archiveJson = JSON.stringify({ session: { messages: [
    { id: session.messages[13].id, fragments: [{ type: 'TEMPLATE_RESPONSE', content: 'template' }] },
  ] } })
  session.messages[15].stopReason = 'end_turn'
  const requests = fakeResponses(env.http, [finished('[]')])
  assert.equal(await page.extractCharacterMemoriesFromSession(page.characterById(), session.id), 0)
  assert.equal(requests.length, 1)
  const text = requests[0].body.messages.at(-1).content
  assert.match(text, /ask-0[\s\S]*answer-0[\s\S]*ask-7[\s\S]*answer-7/)
  assert.doesNotMatch(text, /(?:ask|answer)-[1-6]/)
  session.messages[1].status = 'error'
  session.messages[15].status = 'stopped'
  assert.equal(await page.extractCharacterMemoriesFromSession(page.characterById(), session.id), 0)
  assert.equal(requests.length, 1)
})

test('H6: changed profile or channel discards a pending memory extraction, partial output never triggers fallback', async () => {
  const env = sandbox()
  const { page, session, reply } = turn(env, [], {
    bindingForSession: id => ({ mode: 'character_chat', characterId: 'character', sessionId: id }),
  })
  Object.assign(reply.message, { content: '进入东门', status: 'done', stopReason: 'end_turn' })
  const result = JSON.stringify([{ content: '已经到达东门', category: '状态', slot_key: '位置' }])
  const original = JSON.stringify(page.characterById().memories)
  const requests = fakeResponses(env.http, [
    () => { page.characterById().name = '新名字'; return finished(result) },
    () => { page.settings.attachmentBinding = 'changed'; return finished(result) },
    fragment(result) + event({ error: { message: 'interrupted' } }),
  ])
  const extract = () => page.extractCharacterMemoriesFromSession(page.characterById(), session.id)
  assert.equal(await extract(), 0)
  assert.equal(await extract(), 0)
  page.activeRankAISecret = () => 'synthetic'
  assert.equal(await extract(), 0)
  assert.equal(requests.length, 3)
  assert.equal(JSON.stringify(page.characterById().memories), original)
})

test('ordinary chat sends each current file or fails before inference, including endpoint fallback and image caps', async () => {
  const env = sandbox()
  const a = fixtureAttachment('a')
  const b = fixtureAttachment('b')
  const img = fixtureAttachment('image', { isImage: true, name: 'art.png', mimeType: 'image/png' })
  const requests = fakeResponses(env.http, [finished('成功', 123)])
  const normal = turn(env, [a, b, img])
  await normal.ordinary()
  assert.deepEqual(requests[0].body.messages.at(-1).content.filter(block => block.type === 'file').map(block => block.file_id),
    [a.serverId, b.serverId, img.serverId])
  assert.equal(normal.reply.message.usage.lastRequestInputTokens, 123)
  const missing = fixtureAttachment('missing', { local: false, serverId: null, serverBinding: undefined })
  for (const route of ['ordinary', 'director']) {
    const state = turn(env, [a, missing])
    await assert.rejects(state[route]())
    assert.equal(state.reply.message.failure.kind, 'upload')
    assert.equal(state.reply.message.failure.uploadFiles[0].id, missing.id)
    state.reply.outboundDraft = { text: 'pending question', files: [{ item: a, state: 'ready' }] }
    state.page.restoreFailedAttachmentDraft(state.reply)
    assert.equal(state.page.draft, 'pending question')
    state.page.draft = 'new question'
    state.page.restoreFailedAttachmentDraft(state.reply)
    assert.equal(state.page.draft, 'new question')
  }
  const capped = turn(env, [img, { ...img, id: 'second-image' }])
  const refs = await capped.page.prepareReplyAttachmentMap(context(), capped.session, config, capped.reply)
  assert.throws(() => capped.page.prepareRequestMessages(capped.session, config, capped.reply, refs, new Set(), 1))
  assert.equal(capped.reply.message.failure.uploadFiles[0].id, img.id)
  const unsupported = turn(env, [a])
  await assert.rejects(unsupported.ordinary({ ...config, protocol: 'gemini' }))
  const stale = turn(env, [{ ...a, serverBinding: 'another-account' }])
  await assert.rejects(stale.ordinary())
  const over = turn(env, [{ ...a, size: 50 * MiB + 1 }])
  await assert.rejects(over.ordinary(), /50 MiB/)
  assert.equal(requests.length, 1)
  const rejected = { status: 400, body: JSON.stringify({ error: { message: 'unsupported content type file' } }) }
  const retries = fakeResponses(env.http, [rejected, rejected])
  const fallback = turn(env, [img])
  await assert.rejects(fallback.ordinary())
  assert.equal(fallback.reply.message.failure.kind, 'upload')
  assert.equal(retries.length, 2)
  assert.equal(retries[0].body.messages.at(-1).content[0].file_id, img.serverId)
  assert.equal(retries[1].body.messages.at(-1).content[0].file.file_id, img.serverId)
  assert.equal(env.api.getNativeOpenAIFileCapability(config.baseUrl), 'unsupported')
  const inline = turn(env, [a, img])
  inline.page.attachments.encodeImageDataUrl = async () => 'data:image/png;base64,AQ=='
  inline.page.attachments.readInlineText = async () => 'inline fixture'
  const retry = fakeResponses(env.http, [finished('成功')])
  await inline.ordinary()
  assert.match(JSON.stringify(retry[0].body), /inline fixture/)
  assert.match(JSON.stringify(retry[0].body), /image_url/)
  const excess = turn(env, Array.from({ length: 8 }, (_, i) => fixtureAttachment('t' + i, { size: 200 * 1024 })))
  excess.page.attachments.readInlineText = async () => 'inline fixture'
  await assert.rejects(excess.ordinary())
  assert.equal(excess.reply.message.failure.kind, 'upload')
  assert.equal(retry.length, 1)
})

test('recovery only invalidates references sent on this branch and never retries after any model output', async () => {
  const env = sandbox()
  const a = fixtureAttachment('a')
  const b = fixtureAttachment('b', { serverId: a.serverId })
  const other = fixtureAttachment(a.id, { serverId: a.serverId, serverBinding: 'other-binding' })
  const state = turn(env, [a])
  state.session.messages.push({ ...state.question, id: 'hidden', files: [b, other], selectedChildId: undefined })
  const requests = fakeResponses(env.http, [
    { status: 400, body: JSON.stringify({ error: { message: 'invalid file_id' } }) }, finished('已恢复'),
  ])
  let uploads = 0
  state.page.attachments.upload = async () => { uploads++; return 'new-reference' }
  await state.ordinary()
  assert.equal(uploads, 1)
  assert.equal(requests.length, 2)
  assert.match(JSON.stringify(requests[1].body), /new-reference/)
  assert.equal(state.page.session().messages.at(-1).files[0].serverId, a.serverId)
  assert.equal(state.page.session().messages.at(-1).files[1].serverBinding, 'other-binding')
  const interrupted = turn(env, [a])
  const partial = fakeResponses(env.http, [[fragment('第一段'), event({ error: { message: 'invalid file_id' } })]])
  await assert.rejects(interrupted.ordinary(), err => err.receivedContent)
  assert.equal(partial.length, 1)
  assert.equal(interrupted.reply.message.content, '第一段')
})

test('projected attachments use bound IDs and preserve distinct same-size files, without false footer claims', async () => {
  const env = sandbox()
  const { api } = env
  const session = conversation(api, 6)
  const files = ['A', 'B', 'C', 'D'].map(id => fixtureAttachment(id))
  const unknown = fixtureAttachment('unknown', { size: 0 })
  const image = fixtureAttachment('image', { isImage: true, name: 'hidden-image.png' })
  session.messages[0].files = [files[0], files[1], unknown, image]
  session.messages[2].files = [files[2], files[3]]
  session.messages[6].files = [{ ...files[2], id: 'raw' }]
  session.messages[10].files = [{ ...files[3], id: 'current' }]
  session.compactions = [oldSpan(session, 1, 2)]
  const path = api.visibleMessages(session)
  const projected = api.projectNativeContextItems(session, path.slice(0, -2), path.at(-2).files)
  assert.deepEqual(projected[0].carriedFiles.map(f => f.id), ['A', 'B', 'image'])
  const { page, reply } = turn(env, [], { session: () => session })
  reply.message = path.at(-1)
  const refs = await page.prepareReplyAttachmentMap(context(), session, config, reply)
  const prepared = page.prepareRequestMessages(session, config, reply, refs, new Set(), 0)
  const requests = fakeResponses(env.http, [finished('接续')])
  await reply.client.send(config, prepared, () => {})
  const payload = JSON.stringify(requests[0].body)
  for (const file of files) assert.equal(payload.split(file.serverId).length - 1, 1)
  assert.doesNotMatch(payload, /hidden-image|remote-image|remote-unknown/)
  assert.equal(api.nativeRequestDiagnostics(prepared), 'files=4 images=0 references=4 inline=0 expanded=unknown')
})

test('batch and next-request diagnostics link counts with an ephemeral ID and exclude raw data', async () => {
  const env = sandbox()
  const session = conversation(env.api, 20, 'private-original'.repeat(60))
  session.messages[0].files = [fixtureAttachment('hidden', { name: 'private-name.txt' })]
  const state = turn(env, [])
  const { page } = state
  page.history = { sessions: [session], activeId: session.id }
  const targets = env.api.selectBatchNativeCompactionTargets(session)
  const { left, right } = env.api.splitNativeCompactionTarget(targets[0])
  fakeResponses(env.http, [finished('private-summary'), fragment('raw error', 'length')])
  await page.executeCompaction(context(), session, [left, right], false)
  assert.match(state.notices.at(-1), /1 段保留原文/)
  const current = page.session()
  const reply = { ...state.reply, sessionId: session.id, message: current.messages.at(-1) }
  const prepared = await page.prepareReplyAttachmentMap(context(), current, config, reply)
  page.prepareRequestMessages(current, config, reply, prepared, new Set(), 600)
  const logs = env.logs
  assert.deepEqual(logs.map(row => row[2]), ['Compaction started', 'Compaction block', 'Compaction block', 'Compaction settled', 'Next request'])
  const batches = logs.map(row => /batch=([0-9a-f-]+)/i.exec(row[3])?.[1])
  assert.equal(new Set(batches).size, 1)
  assert.ok(batches[0])
  assert.doesNotMatch(JSON.stringify(logs), /private-|remote-hidden|raw error|simulated|api\.rankai/)
  assert.equal(JSON.stringify(logs).includes(session.id), false)
  assert.match(logs.at(-1)[3], /expanded=unknown/)
  assert.match(logs[1][3], /status=accepted/)
  assert.match(logs[2][3], /status=truncated/)
})

test('H4: draft restart and endpoint changes leave the previous composer isolated and retryable', async () => {
  const env = sandbox()
  const { page, session } = turn(env, [])
  const ctx = context()
  env.fileIo.dirs.add(ctx.filesDir)
  const attachment = fixtureAttachment(randomUUID(), { serverBinding: undefined, serverId: null })
  page.draftFiles = [{ item: attachment, state: 'uploading', error: '' }]
  let finish
  page.attachments.upload = () => new Promise(resolve => { finish = resolve })
  const pending = page.uploadDraftFile(session.id, attachment)
  page.settings.attachmentBinding = 'now-using-another-endpoint'
  finish('obsolete-id')
  await pending
  assert.equal(page.draftFiles[0].state, 'failed')
  assert.equal(page.draftFiles[0].retryable, true)
  assert.equal(attachment.serverId, null)
  const oldAttempt = page.uploadDraftFile(session.id, attachment)
  const oldFinish = finish
  page.settings.attachmentBinding = 'binding'
  const newAttempt = page.uploadDraftFile(session.id, attachment)
  finish('current-id')
  await newAttempt
  oldFinish('obsolete-id')
  await oldAttempt
  assert.equal(page.draftFiles[0].item.serverId, 'current-id')
  assert.equal(page.draftFiles[0].state, 'ready')
  const other = conversation(env.api, 0)
  const storage = new env.api.NativeDraftStorage()
  await storage.save(ctx, [{ sessionId: session.id, text: 'saved text', files: [attachment] }])
  const fresh = pageMethods(env.api, ['loadDrafts', 'restoreDraft'])
  Object.assign(fresh, { history: { sessions: [session, other], activeId: other.id }, drafts: new Map(),
    settings: page.settings, draftStorage: new env.api.NativeDraftStorage(), label: zh => zh,
    toast: assert.fail, session(id) { return this.history.sessions.find(s => s.id === id) } })
  await fresh.loadDrafts(ctx)
  assert.deepEqual([fresh.draft, fresh.draftFiles.length], ['', 0])
  fresh.restoreDraft(session.id)
  assert.deepEqual([fresh.draft, fresh.draftFiles[0].item.serverId], ['saved text', 'current-id'])
})

test('H5: character continuation restores persona, prefix and references, and a file-only director request is serialized', async () => {
  const env = sandbox()
  const file = fixtureAttachment('current')
  const state = turn(env, [file], {
    bindingForSession: () => ({ mode: 'character_chat', characterId: 'character' }),
    extractCharacterMemoriesFromSession: async () => 0,
  })
  const requests = fakeResponses(env.http, [finished('后文'), finished('整理完毕')])
  state.reply.message.content = '前文'
  await state.page.receive(context(), { ...config, prefill: { text: '前文', reasoning: '', thinkingSignature: '' } },
    state.session, state.reply)
  const body = requests[0].body
  assert.match(body.messages[0].content, /严格扮演角色「旅者」/)
  assert.match(body.messages[0].content, /value_16/)
  assert.equal(body.messages.at(-1).content, '前文')
  assert.match(JSON.stringify(body), /remote-current/)
  assert.equal(state.page.session().messages.at(-1).content, '前文后文')
  const director = turn(env, [file])
  director.question.content = ''
  await director.director()
  assert.equal(requests[1].body.messages.at(-1).content[0].file_id, file.serverId)
})

test('H2: asynchronous studio commits publish only durable changes and serialize concurrent edits', async () => {
  const env = sandbox()
  const page = pageMethods(env.api, ['saveStudioSnapshot'])
  const first = env.api.createEmptyStudioSnapshot()
  const notices = []
  let release
  let saves = 0
  Object.assign(page, { studioSnapshot: first, studioWrites: Promise.resolve(), loaded: true, studioReadError: false,
    host: context, refreshSidebarHistory() {}, toast: msg => notices.push(msg), label: zh => zh,
    studioStorage: { save: async () => {
      saves++
      if (saves === 1) await new Promise(resolve => { release = resolve })
      if (saves === 3) throw new Error('disk full')
    } },
  })
  const add = id => page.saveStudioSnapshot(current => ({ ...current, bindings: [...current.bindings, { sessionId: id }] }))
  const a = add('A')
  const b = add('B')
  await later()
  assert.equal(page.studioSnapshot, first)
  assert.equal(saves, 1)
  release()
  assert.equal(await a, true)
  assert.equal(await b, true)
  assert.deepEqual(page.studioSnapshot.bindings.map(link => link.sessionId), ['A', 'B'])
  assert.equal(await add('C'), false)
  assert.deepEqual(page.studioSnapshot.bindings.map(link => link.sessionId), ['A', 'B'])
  assert.equal(await add('D'), true)
  assert.deepEqual(page.studioSnapshot.bindings.map(link => link.sessionId), ['A', 'B', 'D'])
  assert.equal(notices.length, 1)
})

test('legacy upload logs are sanitized before feedback preview and submission', async () => {
  const source = readFileSync(join(native, 'NativeFeedbackService.ets'), 'utf8')
  const historical = [
    { ts: '2026-01-01', level: 'error', source: 'api.upload', message: 'Failure: private-name.txt', detail: 'User content' },
    { ts: '2026-01-01', level: 'error', source: 'api.upload', message: 'POST /files -> HTTP 413', detail: 'size' },
  ]
  const preferences = { getPreferences: async () => ({ get: async () => JSON.stringify(historical) }) }
  const service = {}
  new Function('exports', 'require', transpile(source, 'Feedback'))(service, key => key === '@kit.ArkData' ? { preferences } : {})
  const logs = await service.getNativeFeedbackLogs(context())
  assert.equal(logs.length, 2)
  assert.doesNotMatch(JSON.stringify(logs), /private-name|User content/)
  assert.equal(logs[1].message, historical[1].message)
  assert.equal(logs[1].detail, 'size')
})

test('automatic selector keeps the existing round threshold, reserved tail and per-block rules', () => {
  const { api } = sandbox()
  assert.equal(api.selectAutoNativeCompactionTargets(conversation(api, 19)).length, 0)
  const session = conversation(api, 20)
  const targets = api.selectAutoNativeCompactionTargets(session)
  assert.equal(targets.length, 1)
  assert.deepEqual([targets[0].startRoundNumber, targets[0].endRoundNumber], [1, 12])
  const guard = new api.NativeCompactionCommitGuard(session)
  const span = api.acceptNativeCompactionSummary(targets[0], 'auto', '已抵达城门', 'end_turn')
  const next = guard.commit(session, span, targets[0], false)
  const stats = api.inspectNativeContextStats(next)
  assert.deepEqual([stats.totalRounds, stats.compactedRounds, stats.retainedTailRounds], [20, 12, 8])
  assert.equal(api.selectAutoNativeCompactionTargets(next).length, 0)
  const manual = api.selectBatchNativeCompactionTargets(conversation(api, 60, '汉'.repeat(50000)))
  assert.ok(manual.length > 3)
  assert.equal(manual[0].rounds.length, 2)
  assert.equal(api.splitNativeCompactionTarget(manual[0]), null)
})

test('concurrent workers can publish their own out-of-order blocks while retaining an invalid gap and the user tail', async () => {
  const { api, http } = sandbox()
  let session = conversation(api, 20)
  const target = api.selectBatchNativeCompactionTargets(session)[0]
  const halves = api.splitNativeCompactionTarget(target)
  const first = api.splitNativeCompactionTarget(halves.left)
  const last = api.splitNativeCompactionTarget(halves.right)
  const all = [first.left, first.right, last.left, last.right]
  const guard = new api.NativeCompactionCommitGuard(session)
  const saved = []
  const commits = []
  const responses = [finished('第一段'), async () => { await later(); return finished('第二段') }, finished(''), finished('第四段')]
  const requests = fakeResponses(http, responses)
  const result = await new api.NativeCompactionRunner().runTargets(config, all, 'manual',
    (span, part) => {
      const next = guard.commit(session, span, part, false)
      if (!next) return false
      session = next
      saved.push(span.summary)
      commits.push(session.compactionsUpdatedAt)
      return true
    }, undefined, undefined, undefined, undefined, () => guard.matches(session))
  assert.equal(requests.length, 4)
  assert.deepEqual([result.status, result.succeeded, result.failed], ['partial', 3, 1])
  assert.deepEqual(saved, ['第一段', '第四段', '第二段'])
  assert.ok(commits[0] < commits[1] && commits[1] < commits[2])
  const stats = api.inspectNativeContextStats(session)
  assert.deepEqual([stats.compactedRounds, stats.uncoveredGapRounds, stats.retainedTailRounds], [9, 3, 8])
})

test('hydrated ZIP originals keep their new local IDs across upload, inline fallback and director requests', async () => {
  for (const route of ['ordinary', 'director']) {
    for (const inline of [false, true]) {
      const env = sandbox()
      const archived = fixtureAttachment('archive-id', { name: 'art.png', isImage: true, mimeType: 'image/png',
        local: false, serverId: null, serverBinding: undefined })
      const id = randomUUID()
      let reads = 0
      env.hydrate = async () => { reads++; return { ...archived, local: true, id, archiveId: archived.id } }
      const state = turn(env, [archived])
      state.page.attachments.upload = async () => {
        if (inline) throw new env.api.NativeAttachmentUploadError('unsupported', false, 404, false, undefined, true)
        return 'reuploaded-id'
      }
      state.page.attachments.encodeImageDataUrl = async (_, item) => {
        assert.equal(item.id, id)
        return 'data:image/png;base64,AQ=='
      }
      const requests = fakeResponses(env.http, [finished('已读取')])
      await state[route]()
      assert.equal(reads, 1)
      assert.equal(state.page.session().messages[0].files[0].id, id)
      assert.equal(requests.length, 1)
      const media = requests[0].body.messages.at(-1).content[0]
      if (inline) assert.equal(media.image_url.url, 'data:image/png;base64,AQ==')
      else assert.equal(media.file_id, 'reuploaded-id')
    }
  }
})

test('RankAI repacks large originals, validates actual converted size and releases temporary files', async () => {
  const env = sandbox()
  const { api, fileIo, http } = env
  const { image } = env.load('@kit.ImageKit')
  const ctx = context()
  const attachments = new api.NativeChatAttachments()
  const item = fixtureAttachment(randomUUID(), { name: 'image.png', isImage: true, mimeType: 'image/png', size: 30 * MiB })
  const path = ctx.filesDir + '/nuwa-attachments/' + item.id
  fileIo.dirs.add(dirname(path).replaceAll('\\', '/'))
  const original = { length: item.size }
  fileIo.data.set(path, original)
  let encodedSize = 20 * MiB
  let uploads = 0
  let pixelsReleased = 0
  image.createImageSource = () => ({
    getImageInfo: async () => ({ size: { width: 4096, height: 4096 } }),
    createPixelMap: async () => ({ release: async () => { pixelsReleased++ } }), release: async () => {},
  })
  image.createImagePacker = () => ({
    packToFile: async (_map, fd) => fileIo.data.set(fd, { length: encodedSize }), release: async () => {},
  })
  http.HttpDataType = { STRING: 'str' }
  http.createHttp = () => ({
    request: async (_, opts) => {
      uploads++
      const field = opts.multiFormDataList.at(-1)
      assert.equal(field.contentType, 'image/jpeg')
      assert.match(field.filePath, /\.upload$/)
      assert.equal(fileIo.data.get(field.filePath).length, 20 * MiB)
      return { responseCode: 200, result: JSON.stringify({ id: 'reference' }) }
    },
    destroy() {},
  })
  assert.equal(await attachments.upload(ctx, config, item), 'reference')
  encodedSize++
  await assert.rejects(attachments.upload(ctx, config, item), err => err.kind === 'vision' && err.limit === 20)
  assert.equal(pixelsReleased, 2)
  assert.equal(uploads, 1)
  assert.equal(fileIo.data.size, 1)
  assert.equal(fileIo.data.get(path), original)
})

test('cached and incoming avatar files are reclaimed only before a failed publication', async () => {
  const env = sandbox()
  const { api, fileIo } = env
  const ctx = context()
  const studio = new api.NativeCharacterStudioStorage()
  const original = await studio.load(ctx)
  const page = pageMethods({ ...api, fileIo }, ['restoreStudioPayload', 'saveStudioSnapshot'])
  Object.assign(page, { loaded: true, studioWrites: Promise.resolve(), studioSnapshot: original, studioStorage: studio,
    history: { sessions: [] }, label: zh => zh, host: () => ctx, toast() {},
    refreshSidebarHistory() { throw new Error('UI disposed') },
  })
  const session = conversation(api, 1)
  const source = studioSnapshot(api, session)
  const assets = [{ characterId: source.characters[0].id, ext: 'png', data: 'iVBORw==' }]
  const json = api.exportAllStudioDataJson(source, assets, [session])
  const rename = fileIo.renameSync
  fileIo.renameSync = () => { throw new Error('disk full') }
  assert.equal(await page.restoreStudioPayload(api.importProjectOrWorldbookJson(json)), false)
  assert.equal(fileIo.data.size, 0)
  fileIo.renameSync = rename
  assert.equal(await page.restoreStudioPayload(api.importProjectOrWorldbookJson(json)), true)
  const restored = await new api.NativeCharacterStudioStorage().load(ctx)
  assert.equal(fileIo.data.get(restored.characters[0].avatarUri).toString('base64'), 'iVBORw==')
})

test('full Studio package preserves project lore, order and links after loading only a remapped history index', async () => {
  const { api } = sandbox()
  const local = conversation(api, 1, 'local branch')
  const incoming = conversation(api, 1, 'incoming branch')
  incoming.id = local.id
  local.createdAt -= 500
  const snapshot = studioSnapshot(api, incoming)
  const group = { id: 'project', name: '项目', description: '', characterIds: ['character'], createdAt: 1, updatedAt: 7 }
  snapshot.creationGroups = [group]
  snapshot.bindings = [{ sessionId: incoming.id, mode: 'creation_session', groupId: group.id, createdAt: 9 }]
  snapshot.worldbookEntries = [2, 1].map(id => ({
    id: 'lore-' + id, groupId: group.id, title: '设定' + id, content: '仅导演可见' + id, category: '设定',
    keywords: [], activationMode: 'always', visibilityScope: 'director', allowedCharacterIds: [],
    enabled: true, priority: 75, createdAt: id, updatedAt: id,
  }))
  const payload = api.importProjectOrWorldbookJson(api.exportAllStudioDataJson(snapshot, [], [incoming]))
  const pending = api.importStudioPayloadIntoSnapshot(api.createEmptyStudioSnapshot(), payload)
  assert.deepEqual(pending.worldbookEntries, snapshot.worldbookEntries)
  assert.deepEqual(pending.creationGroups, snapshot.creationGroups)
  const merged = api.mergeChatBackup({ sessions: [local], activeId: local.id }, [incoming]).history
  const ctx = context()
  await new api.NativeChatStorage().saveConversations(ctx, merged)
  const index = await new api.NativeChatStorage().loadConversations(ctx, true)
  const split = index.sessions.find(session => session.id !== local.id)
  assert.equal(split.archiveSessionId, incoming.id)
  const resolved = api.resolveStudioBindings(pending, index.sessions)
  assert.equal(resolved.bindings[0].sessionId, split.id)
  assert.equal(resolved.bindings[0].groupId, group.id)
  assert.equal(resolved.bindings[0].mode, 'creation_session')
  assert.equal(api.resolveStudioBindings(resolved, index.sessions), resolved)
})

test('director stops at a truncated call, stale account changes and interrupted actor output never become successful calls', async () => {
  const env = sandbox()
  const truncated = turn(env, [])
  const first = fakeResponses(env.http, [fragment(invoke, 'length')])
  await truncated.director()
  assert.equal(first.length, 1)
  assert.equal(truncated.reply.message.stopReason, 'max_tokens')
  assert.equal(truncated.reply.message.canPrefill, false)
  assert.equal(truncated.calls.length, 0)
  const switched = turn(env, [])
  const second = fakeResponses(env.http, [() => {
    switched.page.settings.attachmentBinding = 'switched'
    return finished(invoke)
  }])
  await assert.rejects(switched.director(), /账号已切换/)
  assert.equal(second.length, 1)
  assert.equal(switched.calls.length, 0)
  const incomplete = turn(env, [])
  const third = fakeResponses(env.http, [finished(invoke), fragment('不得合成的半截内容', 'length')])
  await assert.rejects(incomplete.director(), /已停止合成/)
  assert.equal(incomplete.calls[0].status, 'error')
  assert.equal(third.length, 2)
})

test('director refuses unknown targets, damaged tags, delayed errors and missing synthesis text', async () => {
  const env = sandbox()
  const afterTag = invoke + '这段文字已经足够长但仍然不能作为一条完整回复的结束标志'
  for (const chunks of [
    [fragment(afterTag), event({ error: { message: 'frame error' } })],
    [finished(invoke.replace('旅者', '不存在的角色'))],
    [finished(invoke + '<call_character name="未知">')],
  ]) {
    const state = turn(env, [])
    const requests = fakeResponses(env.http, [chunks])
    await assert.rejects(state.director())
    assert.equal(requests.length, 1)
    assert.equal(state.calls.length, 0)
  }
  const storage = turn(env, [], { upsertInvocationRecord: async () => false })
  const first = fakeResponses(env.http, [finished(invoke), finished('敲门')])
  await assert.rejects(storage.director(), /未保存/)
  assert.equal(first.length, 2)
  const empty = turn(env, [])
  const second = fakeResponses(env.http, [finished('此前正文' + invoke), finished('敲门'), finished('  ')])
  await assert.rejects(empty.director(), /未收到合成正文/)
  assert.equal(second.length, 3)
})

test('incomplete terminal states and blank replies never enter ordinary or creative replay history', async () => {
  const env = sandbox()
  for (const creative of [false, true]) {
    for (const response of [finished('  '), fragment('无效回答', 'tool_calls'), fragment('无效回答', 'unexpected')]) {
      const state = turn(env, [])
      if (creative) {
        state.page.bindingForSession = () => ({ mode: 'creation_session', groupId: 'project' })
        state.page.projectById = () => ({ id: 'project', name: '试验', description: '', characterIds: ['character'] })
      }
      const requests = fakeResponses(env.http, [response])
      await state.page.receive(context(), { ...config }, state.session, state.reply)
      const saved = state.page.session()
      assert.equal(requests.length, 1)
      assert.equal(saved.messages.at(-1).status, 'error')
      assert.equal(saved.messages.at(-1).failure.kind, 'response')
      assert.equal(env.api.extractNativeContextRounds(saved).length, 0)
    }
  }
})

test('interrupted calls report available usage without becoming valid routing history', () => {
  const { api } = sandbox()
  const session = conversation(api, 3)
  session.messages[3].usage = { inputTokens: 2000, outputTokens: 5 }
  const final = session.messages.at(-1)
  final.usage = { inputTokens: 5000, outputTokens: 40, lastRequestInputTokens: 3000, lastRequestOutputTokens: 20 }
  final.status = 'error'
  const stats = api.inspectNativeContextStats(session)
  assert.equal(stats.totalRounds, 2)
  assert.equal(stats.latestRequestInputTokens, 3000)
  assert.equal(stats.effectiveTokens, 2000)
  const target = api.selectBatchNativeCompactionTargets(conversation(api, 12))[0]
  assert.throws(() => api.acceptNativeCompactionSummary(target, 'auto', '<think>推理内容</think>摘要', 'end_turn'),
    err => err.reason === 'invalid')
})

for (const change of ['id', 'archive', 'metadata']) test('queued saves reject changes to the captured ' + change, async () => {
  const { api, fileIo } = sandbox()
  const storage = new api.NativeChatStorage()
  const ctx = context()
  const row = conversation(api, 1)
  const other = conversation(api, 1)
  const state = { sessions: [row, other], activeId: row.id }
  const id = randomUUID()
  const path = api.backupImagePath(ctx, id)
  const archive = JSON.stringify({ images: [{ blobId: id }] })
  fileIo.data.set(path, Buffer.from('original'))
  row.archiveJson = archive
  await storage.saveConversations(ctx, state)
  const before = new Map(fileIo.data)
  if (change === 'archive') row.archiveJson = undefined
  const queued = storage.saveConversations(ctx, state)
  if (change === 'archive') row.archiveJson = archive
  else if (change === 'id') row.id = other.id
  else row.title += ' changed'
  const result = await queued.then(() => 'committed', err => err.message)
  const index = JSON.parse(fileIo.data.get(ctx.filesDir + '/nuwa-native-history/index.json'))
  assert.equal(new Set(index.sessions.map(s => s.metadata.id)).size, 2, 'published duplicate IDs')
  assert.equal(fileIo.data.has(path), true, 'lost original')
  assert.match(result, /changed before serialization/)
  assert.deepEqual(fileIo.data, before)
})

test('H1: multi-snapshot rollback waits for in-flight renames before removing unpublished files', async () => {
  const { api, fileIo } = sandbox()
  const ctx = context()
  const storage = new api.NativeChatStorage()
  const prior = conversation(api, 1)
  await storage.saveConversations(ctx, { activeId: prior.id, sessions: [prior] })
  const original = new Map(fileIo.data)
  const incoming = Array.from({ length: 9 }, () => conversation(api, 1))
  incoming[1].rootMessageId = 'missing-root-message'
  let renames = 0
  fileIo.rename = async (from, to) => {
    await new Promise(resolve => setTimeout(resolve, 5))
    renames++
    fileIo.renameSync(from, to)
  }
  await assert.rejects(storage.saveConversations(ctx, { activeId: null, sessions: incoming }), /Invalid native conversation/)
  await new Promise(resolve => setTimeout(resolve, 15))
  assert.equal(renames, 1)
  assert.deepEqual(fileIo.data, original)
  const restarted = await new api.NativeChatStorage().loadConversations(ctx, true)
  assert.deepEqual(restarted.sessions.map(s => s.id), [prior.id])
})


test('visible RDB reads can yield to ArkUI and release cursors when frames stop', async () => {
  const callbacks = []
  const timers = new Map()
  let serial = 0
  let fallback = 0
  const page = pageMethods({
    AfterRenderCallback: class { constructor(fn) { this.onIdle = fn } },
    setTimeout(fn, ms) { assert.ok(ms > 0 && ms <= 100); timers.set(++serial, fn); return serial },
    clearTimeout(id) { timers.delete(id) },
    async yieldNativeTurn() { fallback++ },
  }, ['yieldSearchCursor'])
  page.visible = true
  page.getUIContext = () => ({ postFrameCallback: callback => callbacks.push(callback) })
  page.lastSearchFrame = 0
  let returns = 0
  const waiting = page.yieldSearchCursor().then(() => { returns++ })
  const rank = page.yieldSearchCursor()
  const titles = page.yieldSearchCursor()
  assert.equal(rank, titles, 'concurrent loops must share the frame instead of arming new timers')
  assert.equal(callbacks.length, 1)
  assert.equal(timers.size, 1)
  assert.equal(returns, 0)
  callbacks[0].onIdle()
  await Promise.all([waiting, rank, titles])
  assert.equal(returns, 1)
  assert.equal(timers.size, 0)
  page.lastSearchFrame = 0
  const stopped = page.yieldSearchCursor()
  timers.get(serial)()
  await stopped
  callbacks[1].onIdle()
  assert.equal(timers.size, 0)
  page.getUIContext = () => { throw new Error('view is gone') }
  page.lastSearchFrame = 0
  await page.yieldSearchCursor()
  assert.equal(fallback, 1)
  page.visible = false
  await page.yieldSearchCursor()
  assert.equal(fallback, 2)
  assert.equal(timers.size, 0)
})

test('large title shortcuts remain ahead of later body matches without duplicates or stale promotions', async () => {
  const { load } = sandbox()
  const { firstSidebarTitles, filterLargeSidebar, createSidebarRows, SIDEBAR_FIRST_SCREEN } = load('./NativeSidebarHistory')
  const sessions = Array.from({ length: 10000 }, (_, i) => ({
    id: 's' + i, title: i >= 9850 ? '查询标题 ' + i : '章节 ' + i,
    messages: [], updatedAt: i, createdAt: i, unloaded: true,
  }))
  const groups = [
    { key: 'pinned', label: 'Pinned', sessions: sessions.slice(0, 6000) },
    { key: 'old', label: 'Old', sessions: sessions.slice(6000) },
  ]
  const titleGroup = await firstSidebarTitles(groups, '标题', '', 'Matching titles', () => false)
  assert.equal(titleGroup.label, 'Matching titles')
  assert.equal(titleGroup.sessions.length, SIDEBAR_FIRST_SCREEN)
  const expected = titleGroup.sessions.map(s => s.id)
  const hits = new Map([['s0', { sessionId: 's0', messageId: 's0-a', snippet: '正文标题' }],
    ['s9850', { sessionId: 's9850', messageId: 's9850-a', snippet: '正文标题' }]])
  const full = await filterLargeSidebar(groups, '标题', '', hits, () => false, titleGroup)
  const ids = full.flatMap(g => g.sessions.map(s => s.id))
  assert.deepEqual(ids.slice(0, SIDEBAR_FIRST_SCREEN), expected)
  assert.equal(ids[SIDEBAR_FIRST_SCREEN], 's0')
  assert.equal(ids.length, 151)
  assert.equal(new Set(ids).size, 151)
  assert.equal(createSidebarRows(full, 60, hits)[1].session.searchHit.messageId, 's9850-a')
  assert.equal(await firstSidebarTitles(groups, '标题', '', 'Matching titles', () => true), undefined)
  assert.equal(await filterLargeSidebar(groups, '标题', '', hits, () => true, titleGroup), undefined)
})

test('fallback progress never jumps a gap or mutates earlier pages, and stops at the first page', async () => {
  const { load } = sandbox()
  const { NativeSidebarPrefix } = load('./NativeSidebarHistory')
  const sessions = Array.from({ length: 200 }, (_, i) => ({ id: 's' + i, title: '章节 ' + i }))
  const groups = [
    { key: 'a', label: 'a', sessions: sessions.slice(0, 4) },
    { key: 'b', label: 'b', sessions: sessions.slice(4) },
  ]
  const prefix = new NativeSidebarPrefix({ key: 'search-titles', label: 'Titles', sessions: [sessions[5]] })
  const hits = new Map(sessions.map(s => [s.id, { messageId: s.id + '-a', snippet: '正文' }]))
  const ids = groups => groups.flatMap(g => g.sessions.map(s => s.id))
  const first = await prefix.advance(groups, 's2', hits, '正文', '', () => false)
  assert.deepEqual(ids(first), ['s5', 's0', 's1'])
  const next = await prefix.advance(groups, 's8', hits, '正文', '', () => false)
  assert.deepEqual(ids(next), ['s5', 's0', 's1', 's2', 's3', 's4', 's6', 's7'])
  assert.deepEqual(ids(first), ['s5', 's0', 's1'])
  assert.equal(await prefix.advance(groups, 's170', hits, '正文', '', () => true), undefined)
  const last = await prefix.advance(groups, 's90', hits, '正文', '', () => false)
  assert.deepEqual(ids(last).slice(0, 8), ids(next))
  assert.equal(ids(last).length, 60)
  assert.equal(await prefix.advance(groups, 's190', hits, '正文', '', () => false), undefined)
})

test('a page of newly hydrated snippets does not trigger another full directory scan', async () => {
  let removed = false
  const page = pageMethods({
    hydrateSearchPage: async (_, _storage, _q, hits, ids) => {
      for (const id of ids) {
        if (removed) hits.delete(id)
        else hits.set(id, { messageId: id + '-a', snippet: '正文' })
      }
    },
  }, ['loadSidebarPreviews'])
  const ops = []
  Object.assign(page, {
    sidebarQuery: '正文', sidebarRows: [{ session: { id: 's1' } }, { session: { id: 's2' } }],
    searchQueryGen: 7, sidebarSearchHits: new Map([['s2', { deferred: true }]]),
    host: context, refreshSidebarResults: () => ops.push('rescan'), updateSidebarRows: () => ops.push('page'),
  })
  page.loadSidebarPreviews(1)
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(ops, ['page'])
  removed = true
  page.sidebarSearchHits.set('s2', { deferred: true })
  page.loadSidebarPreviews(1)
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(ops, ['page', 'rescan'])
})

test('closing a compact large sidebar cancels the cursor and resumes its query exactly once on return', async () => {
  const active = []
  const page = pageMethods({
    SIDEBAR_SYNC_LIMIT: 8192, SIDEBAR_FIRST_SCREEN: 12,
    sidebarSearchGroups: rows => rows,
    searchHistory: (_ctx, _storage, _index, _groups, query, _limit, cancelled) =>
      new Promise(resolve => active.push({ query, cancelled, resolve })),
  }, ['scheduleSidebarSearch', 'updateSidebarSearchVisibility'])
  Object.assign(page, {
    host: context, drawerOpen: true, sidebarQuery: '标题', sidebarSessions: new Array(300000),
    sidebarFilterGen: 0, searchQueryGen: 0, sidebarSearch: { schedule: run => run(), cancel() {} },
    label: zh => zh, wide: () => false, toast: msg => assert.fail(msg),
    refreshSidebarResults: async () => assert.fail('a cancelled result was published'),
  })
  page.scheduleSidebarSearch()
  assert.equal(active.length, 1)
  page.drawerOpen = false
  page.updateSidebarSearchVisibility(false)
  assert.equal(active[0].cancelled(), true)
  assert.equal(page.sidebarSearching, false)
  assert.equal(page.sidebarSearchSuspended, true)
  assert.equal(page.sidebarQuery, '标题')
  page.scheduleSidebarSearch() // a completed body read changed the directory
  assert.equal(active.length, 1)
  page.drawerOpen = true
  page.updateSidebarSearchVisibility(true)
  page.updateSidebarSearchVisibility(true)
  assert.equal(active.length, 2)
  assert.equal(active[1].query, '标题')
  assert.equal(page.sidebarSearching, true)
  active[0].resolve(new Map())
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(page.sidebarSearching, true)
  page.drawerOpen = false
  page.updateSidebarSearchVisibility(false)
  page.wide = () => true
  page.updateSidebarSearchVisibility(true)
  assert.equal(active.length, 3, 'the persistent desktop sidebar also resumes')
  assert.equal(active[1].cancelled(), true)
  page.sidebarQuery = ''
  page.scheduleSidebarSearch()
  assert.equal(active[2].cancelled(), true)
  assert.equal(page.sidebarSearchSuspended, false)
  active[1].resolve(new Map())
  active[2].resolve(new Map())
  await new Promise(resolve => setImmediate(resolve))
})

test('hiding a large directory releases hits and stops repairs, even across a rapid hide/show', async () => {
  const running = []
  const scheduled = []
  const noop = () => {}
  const page = pageMethods({
    SIDEBAR_SYNC_LIMIT: 8192,
    backfillSearchIndex: (_ctx, _store, _index, rows, hooks) =>
      new Promise(resolve => running.push({ rows, hooks, resolve })),
    setTimeout: run => { scheduled.push(run); return scheduled.length },
    clearTimeout: noop,
  }, ['runSearchIndexBackfill', 'scheduleSearchIndexBackfill', 'onPageHide', 'onPageShow'])
  Object.assign(page, {
    host: context, loaded: true, visible: true, replies: [], history: { sessions: new Array(300000) },
    searchBackfillTimer: -1, searchBackfillRunning: false, deletingSessions: false, sidebarQuery: '旧标题',
    sidebarSearchHits: new Map([['s0', {}]]), filteredSidebarGroups: [{}], sidebarTitleGroup: {},
    proximityShare: { register: noop, unregister: noop }, branchScrollAnchor: { cancel: noop },
    dismissComposerTooltip: noop, clearUploadQuota: noop, sidebarSearch: { cancel: noop },
    hasPendingHistorySave: () => false, cancelHistorySaveRetry: noop, cancelLatestScroll: noop,
    cancelSmoothScroll: noop, cancelPushUpTransition: noop, releaseReplySuspendDelay: noop,
    showPendingAuthorizationSuccess: noop, refreshSidebarHistory: noop, scheduleSidebarDateRefresh: noop,
    syncContinuationState: noop, consumeContinuation: noop, consumeIncomingShares: noop, refreshBalance: noop,
    syncRankChordOnActive: noop, retryHistorySave: noop, trimConversationCache: noop,
  })
  const repair = page.runSearchIndexBackfill()
  assert.equal(running.length, 1)
  assert.equal(running[0].rows.length, 300000)
  page.onPageHide()
  assert.equal(page.sidebarQuery, '旧标题')
  assert.equal(page.sidebarSearchHits.size, 0)
  assert.deepEqual(page.filteredSidebarGroups, [])
  assert.equal(page.sidebarTitleGroup, undefined)
  assert.equal(running[0].hooks.cancelled(), true)
  page.onPageShow()
  assert.equal(scheduled.length, 0, 'do not start a second scan before the previous cursor closes')
  assert.equal(running[0].hooks.cancelled(), true, 'the interrupted pass stays cancelled')
  running[0].resolve()
  await repair
  assert.equal(scheduled.length, 1)
  scheduled.shift()()
  assert.equal(running.length, 2)
  assert.equal(running[1].hooks.cancelled(), false)
  page.onPageHide()
  assert.equal(running[1].hooks.cancelled(), true)
  running[1].resolve()
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(scheduled.length, 0, 'a hidden page cannot schedule more work')
  await page.runSearchIndexBackfill()
  assert.equal(running.length, 2)
  page.onPageShow()
  assert.equal(scheduled.length, 1, 'return to the page resumes repair')
})

test('large search stays pending until the current query publishes its filtered groups', async () => {
  const pending = []
  const page = pageMethods({
    SIDEBAR_SYNC_LIMIT: 8192, SIDEBAR_FIRST_SCREEN: 12,
    sidebarSearchGroups: rows => rows,
    filterLargeSidebar: (groups, query) => new Promise(resolve => pending.push({ query, resolve })),
    searchHistory: async () => new Map(),
  }, ['scheduleSidebarSearch', 'refreshSidebarResults'])
  const published = []
  Object.assign(page, {
    host: context, drawerOpen: true, sidebarQuery: 'original', sidebarSessions: new Array(300000), sidebarRows: [],
    sidebarFilterGen: 0, searchQueryGen: 0, sidebarSearch: { schedule: fn => fn(), cancel() {} },
    label: zh => zh, toast: msg => assert.fail(msg), publishSidebarResults: groups => published.push(groups),
  })
  page.scheduleSidebarSearch()
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(pending[0].query, 'original')
  assert.equal(page.sidebarSearching, true, 'must not display a false no-match page')
  page.sidebarQuery = 'next'
  page.scheduleSidebarSearch()
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(pending[1].query, 'next')
  pending[0].resolve(['stale'])
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(published, [])
  assert.equal(page.sidebarSearching, true)
  pending[1].resolve(['current'])
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(published, [['current']])
  assert.equal(page.sidebarSearching, false)
})

test('the later sidebar query owns the list, stale searches cannot restore an earlier project or preview', async () => {
  const { api, load } = sandbox()
  const inflight = []
  const methods = Object.assign({}, api, load('./NativeSidebarDirectory'), load('./NativeSidebarHistory'), {
    Edge: { Top: 0 },
    searchHistory: (_ctx, _storage, _index, groups, query, limit, cancelled, progress) =>
      new Promise(resolve => inflight.push({ resolve, groups, query, limit, cancelled, progress })),
  })
  const page = pageMethods(methods, ['refreshSidebarHistory', 'refreshSidebarGroups', 'changeSidebarQuery',
    'scheduleSidebarSearch', 'refreshSidebarResults', 'publishSidebarResults', 'updateSidebarRows',
    'projectSessions', 'filteredSidebarProjects', 'sidebarProgressText'])
  const sessions = ['s1', 's2', 's3', 's4'].map((id, i) => ({
    id, title: '会话 ' + i, messages: [], updatedAt: i, createdAt: i, unloaded: true,
  }))
  Object.assign(page, {
    history: { sessions, activeId: null }, studioSnapshot: {
      bindings: [{ sessionId: 's2', mode: 'creation_session', groupId: 'p' }, { sessionId: 's4', mode: 'character_chat' }],
      creationGroups: [{ id: 'p', name: '项目', description: '' }],
    },
    sidebarGroupGen: 0, sidebarFilterGen: 0, searchQueryGen: 0, sidebarLimit: 60, sidebarQuery: '',
    sidebarSearchHits: new Map(), sidebarSearch: { schedule: run => run(), cancel() {} },
    host: context, label: zh => zh, sidebarScroller: { scrollEdge() {} }, toast: msg => assert.fail(msg),
  })
  page.refreshSidebarHistory()
  assert.deepEqual(page.sidebarRows.filter(r => r.session).map(r => r.session.id), ['s3', 's1'])
  page.changeSidebarQuery('原查询')
  page.changeSidebarQuery('新查询')
  assert.equal(inflight.length, 2)
  const [earlier, later] = inflight
  assert.ok(earlier.cancelled())
  assert.equal(later.cancelled(), false)
  assert.equal(later.limit, 60)
  assert.deepEqual(later.groups.flatMap(g => g.sessions.map(s => s.id)), ['s3', 's1', 's2'])
  const hit = id => ({ sessionId: id, messageId: id + '-1', snippet: '命中', roundNum: 1 })
  const current = new Map([['s1', hit('s1')], ['s2', hit('s2')]])
  later.progress(new Map([['s1', hit('s1')]]))
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(page.projectResultsCollapsed, true)
  assert.equal(page.sidebarProgressText(), '正在搜索会话…')
  later.progress(current)
  later.resolve(current)
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(page.sidebarSearching, false)
  assert.equal(page.sidebarProgressText(), '匹配对话 · 1', 'plain result count excludes project hits')
  page.sidebarSearchIncomplete = true
  assert.match(page.sidebarProgressText(), /结果不全/)
  page.sidebarSearchIncomplete = false
  assert.deepEqual(page.filteredSidebarProjects().map(g => g.id), ['p'])
  assert.equal(page.projectResultsCollapsed, true)
  const stale = new Map([['s3', hit('s3')]])
  earlier.progress(stale)
  earlier.resolve(stale)
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(page.sidebarRows.filter(r => r.session).map(r => r.session.id), ['s1'])
  assert.deepEqual(page.filteredSidebarProjects().map(g => g.id), ['p'])
  page.changeSidebarQuery('no project hit')
  assert.equal(page.projectResultsCollapsed, false)
  const revised = inflight.at(-1)
  revised.progress(current)
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(page.filteredSidebarProjects().map(g => g.id), ['p'])
  revised.resolve(new Map())
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(page.filteredSidebarProjects(), [])
  page.changeSidebarQuery('')
  assert.equal(page.sidebarSearchHits.size, 0)
  assert.deepEqual(page.sidebarRows.filter(r => r.session).map(r => r.session.id), ['s3', 's1'])
})



test('project pages bound expanded children without hiding title, body or metadata matches', async () => {
  const { api, load } = sandbox()
  const methods = { ...api, ...load('./NativeSidebarDirectory'), ...load('./NativeSidebarHistory') }
  const page = pageMethods(methods, ['refreshSidebarHistory', 'projectSessions', 'filteredSidebarProjects',
    'projectWindowPage', 'shiftProjectWindow', 'visibleSidebarProjects', 'projectChapters',
    'chapterPageSize', 'visibleProjectChapters', 'openProjectChapter', 'bindingForSession'])
  const sessions = Array.from({length: 93}, (_, i) => ({ id: String(i), title: i === 67 ? 'Rare' : 'normal' }))
  const bindings = sessions.slice(0, -1).map(({id}) => ({
    mode: 'creation_session', sessionId: id, groupId: Number(id) < 68 ? 'p' : 'p' + id,
  }))
  const creationGroups = [{ id: 'p', name: 'main', description: 'atlas' },
    ...bindings.slice(68).map(b => ({ id: b.groupId, name: 'other', description: '' }))]
  let clicked
  Object.assign(page, {
    history: { sessions }, studioSnapshot: {bindings, creationGroups}, sidebarQuery: '',
    sidebarSearchHits: new Map(), projectPages: new Map(), refreshSidebarGroups() {},
    activate(id, message) { clicked = [id, message] },
  })
  page.refreshSidebarHistory()
  const initial = page.sidebarDirectory
  page.refreshSidebarHistory()
  assert.equal(page.sidebarDirectory, initial)
  page.history.sessions = sessions.slice()
  page.refreshSidebarHistory()
  assert.notEqual(page.sidebarDirectory, initial)
  assert.equal(page.sidebarDirectory.bySession, initial.bySession)
  assert.equal(page.visibleSidebarProjects().length, 24)
  page.shiftProjectWindow('', 25, 24, 1)
  assert.deepEqual(page.visibleSidebarProjects().map(g => g.id), ['p91'])
  page.shiftProjectWindow('', 25, 24, -1)
  assert.equal(page.visibleProjectChapters('p').length, 60)
  page.shiftProjectWindow('p', 68, 60, 1)
  assert.equal(page.visibleProjectChapters('p').length, 8)
  page.projectPages.clear()
  const match = async (query, hits) => {
    page.sidebarQuery = query
    page.sidebarSearchHits = new Map(hits)
    page.sidebarProjectMatches = await methods.matchSidebarProjects(creationGroups, page.sidebarProjects,
      query, page.sidebarSearchHits, () => false, async () => {})
  }
  await match('rare', [['45', {messageId: 'answer'}]])
  assert.deepEqual(page.visibleProjectChapters('p').map(s => s.id), ['45', '67'])
  page.openProjectChapter('45')
  assert.deepEqual(clicked, ['45', 'answer'])
  page.openProjectChapter('67')
  assert.deepEqual(clicked, ['67', ''])
  await match('atlas')
  assert.equal(page.projectChapters('p').length, 68)
  assert.equal(page.visibleProjectChapters('p').length, 12)
  page.shiftProjectWindow('p', 68, 12, 1)
  assert.equal(page.visibleProjectChapters('p')[0].id, '12')
  assert.equal(await methods.matchSidebarProjects(creationGroups, page.sidebarProjects, 'rare',
    undefined, () => true, async () => {}), undefined)
  page.studioSnapshot = { ...page.studioSnapshot,
    creationGroups: [{...creationGroups[0], description: 'renamed'}, ...creationGroups.slice(1)] }
  const unchangedDirectory = page.sidebarDirectory
  page.refreshSidebarHistory()
  assert.equal(page.sidebarDirectory, unchangedDirectory)
  assert.deepEqual(page.filteredSidebarProjects(), [])
  const replacement = { mode: 'character_chat', characterId: 'c1', sessionId: '45' }
  page.studioSnapshot = { ...page.studioSnapshot, bindings: [replacement, ...bindings] }
  page.refreshSidebarHistory()
  assert.equal(page.bindingForSession('45'), replacement)
  assert.equal(page.sidebarProjectMatches, null)
  assert.equal(page.projectSessions('p').length, 67)
})

test('normal opens share one validated catalog and see the new digest after an equal-time edit', async () => {
  const { api, fileIo } = sandbox()
  const ctx = context()
  const storage = new api.NativeChatStorage()
  const sessions = Array.from({ length: 20 }, () => conversation(api, 2))
  const state = { sessions, activeId: null }
  await storage.saveConversations(ctx, state)
  const originalRead = fileIo.readText
  let indexes = 0
  let bodies = 0
  fileIo.readText = path => {
    if (path.endsWith('/index.json')) indexes++
    else if (path.endsWith('.json')) bodies++
    return originalRead(path)
  }
  const summaries = await storage.loadConversations(ctx, true)
  assert.equal(summaries.sessions.length, sessions.length)
  assert.equal(indexes, 1)
  assert.equal(bodies, 0)
  for (const s of sessions) {
    const loaded = await storage.loadConversation(ctx, s.id, true, true)
    assert.equal(storage.committedDigest(loaded), storage.snapshotDigest(ctx, s.id))
  }
  assert.equal(indexes, 1)
  assert.equal(bodies, sessions.length)
  const previous = sessions[5]
  const originalDigest = storage.snapshotDigest(ctx, previous.id)
  const messages = previous.messages.slice()
  messages[1] = { ...messages[1], content: '已修改正文' }
  sessions[5] = { ...previous, messages }
  await storage.saveConversations(ctx, state)
  const nextDigest = storage.snapshotDigest(ctx, previous.id)
  assert.notEqual(nextDigest, originalDigest)
  assert.equal(storage.committedDigest(previous), originalDigest)
  const current = await storage.loadConversation(ctx, previous.id, true, true)
  assert.equal(current.messages[1].content, '已修改正文')
  assert.equal(storage.committedDigest(current), nextDigest)
  assert.equal(indexes, 1)
  await storage.loadConversation(ctx, previous.id, false, true)
  assert.equal(indexes, 2)
})

// Optional, separate from ordinary regression runs. Only synthetic catalog metadata is generated.
// The actual storage parser, validation, committed revision map and group/page code run unchanged.
if (process.env.NUWA_CATALOG_SIZE) {
  test('large catalog: validate and page a six-digit snapshot directory without reading bodies', async () => {
    const count = Number(process.env.NUWA_CATALOG_SIZE)
    assert.ok([100000, 300000].includes(count))
    const { api, fileIo, load } = sandbox()
    const { groupLargeSidebar } = load('./NativeSidebarDirectory')
    const { filterLargeSidebar, createSidebarRows } = load('./NativeSidebarHistory')
    const ctx = context()
    const dir = ctx.filesDir + '/nuwa-native-history'
    const file = dir + '/index.json'
    const parts = [Buffer.from('{"version":2,"activeId":null,"sessions":[')]
    const digestOf = i => i.toString(16).padStart(64, '0')
    for (let start = 0; start < count; start += 2500) {
      const block = []
      for (let i = start; i < Math.min(count, start + 2500); i++) {
        const stamp = 1710000000000 + i * 60000
        block.push(JSON.stringify({
          metadata: { id: 'row-' + i, title: i ? '写作记录 ' + i : '唯一标题锚点', createdAt: stamp,
            updatedAt: stamp, rootMessageId: null, messageCount: 0 },
          file: 'session-00000000-0000-0000-0000-' + i.toString(16).padStart(12, '0') + '.json',
          digest: digestOf(i),
        }))
      }
      parts.push(Buffer.from((start ? ',' : '') + block.join(',')))
    }
    parts.push(Buffer.from(']}'))
    fileIo.dirs.add(dir)
    fileIo.data.set(file, Buffer.concat(parts))
    parts.length = 0
    const originalOpen = fileIo.open
    let reads = 0
    let verificationReads = 0
    fileIo.open = (path, flags) => {
      if (flags === fileIo.OpenMode.READ_ONLY) {
        if (path === file) reads++
        else {
          assert.equal(path, file + '.tmp')
          verificationReads++
        }
      }
      return originalOpen(path, flags)
    }
    fileIo.readText = () => assert.fail('large catalogs must not allocate a whole-file string')
    const storage = new api.NativeChatStorage()
    const start = Date.now()
    const state = await storage.loadConversations(ctx, true)
    const readMs = Date.now() - start
    assert.equal(state.sessions.length, count)
    assert.ok(state.sessions.every(s => s.unloaded && s.messages.length === 0))
    for (const id of [0, Math.floor(count / 2), count - 1]) {
      assert.equal(storage.snapshotDigest(ctx, 'row-' + id), digestOf(id))
    }
    const groups = await groupLargeSidebar(state.sessions, () => false)
    const rows = createSidebarRows(groups, 120).filter(row => row.session)
    assert.equal(rows.length, 120)
    assert.ok(rows.every((r, i) => r.session.id === 'row-' + (count - i - 1)))
    const search = await filterLargeSidebar(groups, '唯一标题锚点', '', new Map(), () => false)
    assert.deepEqual(search.flatMap(g => g.sessions.map(s => s.id)), ['row-0'])
    assert.equal(reads, 1)
    console.log(JSON.stringify({ count, bytes: fileIo.data.get(file).length, readMs, totalMs: Date.now() - start,
      peakRssKiB: process.resourceUsage().maxRSS, filesRead: reads }))
    if (process.env.NUWA_CATALOG_SAVE === '1') {
      // The tiny test filesystem normally concatenates for each write. Reserve the output once
      // so repeated copying in the harness cannot dominate a six-digit directory checkpoint.
      const previous = fileIo.data.get(file)
      const out = Buffer.alloc(previous.length + 32)
      const temporary = file + '.tmp'
      let written = 0
      let writes = 0
      fileIo.write = async (fd, input) => {
        assert.equal(fd, temporary)
        assert.equal(fileIo.data.get(file), previous, 'must publish only by renaming a complete index')
        const n = Buffer.from(input).copy(out, written)
        assert.equal(n, input.byteLength)
        written += n
        writes++
        fileIo.data.set(fd, out.subarray(0, written))
        return n
      }
      const priorCatalog = storage.searchCatalog(ctx)
      state.activeId = 'row-' + (count - 1)
      const saveStart = performance.now()
      const saving = storage.saveConversations(ctx, state, [])
      const syncMs = Math.round(performance.now() - saveStart)
      await saving
      const saveMs = Math.round(performance.now() - saveStart)
      const saved = fileIo.data.get(file)
      const marker = ',"sessions":['
      const payload = saved.indexOf(marker)
      assert.ok(payload > 0 && writes > 1)
      assert.equal(saved.subarray(0, payload).toString(), '{"version":2,"activeId":"' + state.activeId + '"')
      assert.ok(previous.subarray(previous.indexOf(marker)).equals(saved.subarray(payload)))
      assert.equal(fileIo.data.has(temporary), false)
      assert.equal(priorCatalog.current(), true)
      assert.equal(reads, 2, 'initial read and one verified source copy')
      assert.equal(verificationReads, 1)
      console.log(JSON.stringify({ count, saveMs, syncMs, bytes: written, writes, filesRead: reads, verificationReads,
        peakRssKiB: process.resourceUsage().maxRSS }))
    }
  })
}

test('small snapshot batches settle before rollback and enforce the mixed-size I/O bound', async () => {
  for (const size of ['tiny', 'large', 'mixed', 'failed']) {
    const { api, fileIo } = sandbox()
    const ctx = context()
    const storage = new api.NativeChatStorage()
    const before = conversation(api, 1)
    await storage.saveConversations(ctx, { activeId: before.id, sessions: [before] })
    const original = new Map(fileIo.data)
    const sessions = Array.from({ length: 31 }, (_, i) => conversation(api, 1,
      size === 'large' || (size === 'mixed' && i % 10 === 9) ? '长'.repeat(2200) : '短'))
    let peak = 0
    let active = 0
    let large = 0
    let activeWithLarge = 0
    let calls = 0
    fileIo.rename = async (from, to) => {
      if (!to.endsWith('/index.json')) {
        const big = fileIo.data.get(from).length > 4096
        const order = ++calls
        active++
        if (big) large++
        peak = Math.max(peak, active)
        if (large) activeWithLarge = Math.max(activeWithLarge, active)
        await new Promise(resolve => setTimeout(resolve, order === 7 ? 0 : 3))
        if (big) large--
        active--
        if (size === 'failed' && order === 7) throw new Error('simulated rename failure')
      }
      fileIo.renameSync(from, to)
    }
    const save = storage.saveConversations(ctx, { activeId: null, sessions })
    if (size === 'failed') {
      await assert.rejects(save, /simulated rename failure/)
      assert.deepEqual(fileIo.data, original)
    } else {
      await save
      const state = await storage.loadConversations(ctx, true)
      assert.deepEqual(state.sessions.map(s => s.id), sessions.map(s => s.id))
    }
    assert.equal(active, 0)
    assert.ok(peak <= 12 && activeWithLarge <= 4)
  }
})


test('large catalogs span arbitrary UTF-8 boundaries, support legacy spacing and roll back a short write', async () => {
  const { api, fileIo } = sandbox()
  const storage = new api.NativeChatStorage()
  const ctx = context()
  const dir = ctx.filesDir + '/nuwa-native-history'
  const file = dir + '/index.json'
  const title = '题目 🧭 "},{"metadata":} 💬 \\" , 《记录》'.repeat(2)
  const rows = Array.from({ length: 7600 }, (_, i) => ({
    metadata: { id: 'test-' + i, title: title + i, createdAt: i, updatedAt: i,
      rootMessageId: 'test-' + i + '-q', messageCount: 2 },
    file: 'session-00000000-0000-0000-0000-' + i.toString(16).padStart(12, '0') + '.json',
    digest: i.toString(16).padStart(64, '0'),
  }))
  const original = { version: 2, activeId: 'test-3', sessions: rows }
  const bytes = Buffer.from(JSON.stringify(original))
  assert.ok(bytes.length > 2 * 1024 * 1024)
  fileIo.dirs.add(dir)
  fileIo.data.set(file, bytes)
  const read = fileIo.read
  const text = fileIo.readText
  let slices = 0
  let whole = 0
  fileIo.read = (fd, out, opts) => {
    slices++
    return read(fd, out, { ...opts, length: Math.min(opts.length, slices < 4 ? 8 : 58001) })
  }
  fileIo.readText = path => { whole++; return text(path) }
  const state = await storage.loadConversations(ctx, true)
  assert.equal(whole, 0)
  assert.ok(slices > 45)
  assert.equal(state.sessions.length, rows.length)
  assert.ok(state.sessions.every((s, i) => s.id === rows[i].metadata.id && s.title === title + i))
  const write = fileIo.write
  let calls = 0
  state.activeId = 'test-12'
  fileIo.write = async (fd, buf) => {
    if (++calls === 7) throw new Error('disk full')
    return write(fd, buf)
  }
  await assert.rejects(storage.saveConversations(ctx, state), /Could not write/)
  assert.equal(fileIo.data.get(file), bytes)
  assert.equal(fileIo.data.has(file + '.tmp'), false)
  fileIo.write = (fd, buf) => write(fd, buf.byteLength > 10000 ? buf.slice(0, 9001) : buf)
  await storage.saveConversations(ctx, state)
  assert.equal(fileIo.data.get(file).toString('utf8'), JSON.stringify({ ...original, activeId: 'test-12' }))
  fileIo.data.set(file, Buffer.from(JSON.stringify(original, null, 1)))
  assert.equal((await storage.loadConversations(ctx, true)).sessions.length, rows.length)
  assert.equal(whole, 1, 'noncanonical JSON should use the original compatibility path')
  const duplicate = rows.at(-1)
  duplicate.metadata.id = rows[2].metadata.id
  fileIo.data.set(file, Buffer.from(JSON.stringify(original)))
  await assert.rejects(storage.loadConversations(ctx, true), /Invalid native conversation index/)
})

/** 构造超过 2 MiB 的 v2 历史目录与单条真实会话快照夹具，用于验证大目录仅改选中项（`activeId`）时的流式字节校验与原子替换。 */
function selectionFixture() {
  const { api, fileIo } = sandbox()
  const storage = new api.NativeChatStorage()
  const ctx = context()
  const dir = ctx.filesDir + '/nuwa-native-history'
  const file = dir + '/index.json'
  const longTitle = '青石街'.repeat(250)
  const records = Array.from({ length: 900 }, (_, i) => ({
    metadata: { id: i === 2 ? '长💡"\\号' : 'test-' + i, title: longTitle + i, createdAt: i, updatedAt: i,
      rootMessageId: null, messageCount: 0 },
    file: 'session-00000000-0000-0000-0000-' + i.toString(16).padStart(12, '0') + '.json',
    digest: i.toString(16).padStart(64, '0'),
  }))
  const body = conversation(api, 1)
  const text = Buffer.from(JSON.stringify(body))
  const row = records.at(-1)
  row.metadata = { id: body.id, title: body.title, createdAt: body.createdAt, updatedAt: body.updatedAt,
    rootMessageId: body.rootMessageId, messageCount: body.messages.length }
  row.digest = createHash('sha256').update(text).digest('hex')
  const document = { version: 2, activeId: records[2].metadata.id, sessions: records }
  const bytes = Buffer.from(JSON.stringify(document))
  assert.ok(bytes.length > 2 * 1024 * 1024)
  fileIo.dirs.add(dir)
  fileIo.data.set(dir + '/' + row.file, text)
  fileIo.data.set(file, bytes)
  return { storage, ctx, file, bytes, body, fileIo, document, dir }
}

test('large selection verifies exact source and temporary bytes for every changed header', async () => {
  const { storage, ctx, file, bytes, fileIo, document } = selectionFixture()
  const state = await storage.loadConversations(ctx, true)
  const catalog = storage.searchCatalog(ctx)
  const open = fileIo.open
  const read = fileIo.read
  const write = fileIo.write
  const steps = []
  const readOffsets = new Map()
  fileIo.open = async (path, flags) => {
    readOffsets.set(path, 0)
    return open(path, flags)
  }
  fileIo.read = async (fd, buf, options) => {
    assert.ok(fd === file || fd === file + '.tmp')
    assert.equal(options?.offset, undefined)
    steps.push(fd)
    assert.ok(buf.byteLength <= 512 * 1024)
    const pos = readOffsets.get(fd) ?? 0
    const count = await read(fd, buf, { ...options, length: Math.min(options.length, pos < 80 ? 7 : 93019) })
    readOffsets.set(fd, pos + count)
    return count
  }
  fileIo.write = (fd, buf) => write(fd, buf.slice(0, 32768))
  const ids = ['test-100', null, document.activeId]
  for (const id of ids) {
    const before = steps.length
    state.activeId = id
    await storage.saveConversations(ctx, state, [])
    assert.ok(steps.slice(before).includes(file), 'selection must read and check the prior catalog')
    assert.ok(steps.slice(before).includes(file + '.tmp'), 'check sealed temporary catalog before publication')
    assert.ok(catalog.current())
    const digest = catalog.digest('test-100')
    assert.ok(digest)
    assert.equal(catalog.matchingId('test-100', digest), 'test-100')
    assert.equal(catalog.matchingId('test-100', digest + 'changed'), undefined)
    assert.equal(catalog.matchingId('missing', digest), undefined)
    assert.equal(fileIo.data.has(file + '.tmp'), false)
    assert.ok(fileIo.data.get(file).equals(Buffer.from(JSON.stringify({ ...document, activeId: id }))))
    const cold = replayStorage(fileIo)
    assert.equal((await cold.storage.loadConversations(ctx, true)).activeId, id)
  }
  assert.ok(fileIo.data.get(file).equals(bytes))
})

test('a corrupt or swapped large selection source blocks fallback saves until the verified bytes are restored', async () => {
  for (const fault of ['header', 'last byte', 'truncated', 'appended', 'read', 'zero', 'replacement']) {
    const { storage, ctx, file, bytes, fileIo } = selectionFixture()
    const state = await storage.loadConversations(ctx, true)
    const prior = storage.searchCatalog(ctx)
    const open = fileIo.open
    const read = fileIo.read
    const stat = fileIo.stat
    const changed = Buffer.from(bytes)
    if (fault === 'header') changed[2] ^= 1
    if (fault === 'last byte') changed[changed.length - 1] ^= 1
    if (fault === 'truncated') fileIo.data.set(file, changed.subarray(0, changed.length - 10))
    else if (fault === 'appended') fileIo.data.set(file, Buffer.concat([changed, Buffer.from(' ')]))
    else fileIo.data.set(file, changed)
    let firstRead = true
    if (fault === 'read' || fault === 'zero') {
      fileIo.open = async (path, flags) => {
        if (path === file) firstRead = true
        return open(path, flags)
      }
      fileIo.read = async (fd, out, options) => {
        assert.equal(options?.offset, undefined)
        if (fd !== file) return read(fd, out, options)
        if (firstRead) {
          firstRead = false
          return read(fd, out, options)
        }
        if (fault === 'read') throw new Error('source read failed')
        return 0
      }
    }
    let seen = false
    if (fault === 'replacement') fileIo.stat = async fd => {
      const source = await stat(fd)
      const ino = seen ? 2n : 1n
      if (fd === file) seen = true
      return { ...source, ino }
    }
    state.activeId = 'test-55'
    const current = fileIo.data.get(file)
    await assert.rejects(storage.saveConversations(ctx, state, []), undefined, fault)
    if (fault !== 'replacement') await assert.rejects(storage.saveConversations(ctx, state), undefined, fault)
    assert.equal(fileIo.data.get(file), current)
    assert.equal(fileIo.data.has(file + '.tmp'), false)
    assert.ok(prior.current())
    fileIo.data.set(file, bytes)
    fileIo.open = open
    fileIo.read = read
    fileIo.stat = stat
    await storage.saveConversations(ctx, state, [])
    assert.equal(JSON.parse(fileIo.data.get(file)).activeId, 'test-55')
  }
})

test('large selection faults before and after publication keep exactly one readable generation', async () => {
  for (const fault of ['write', 'corrupt', 'short', 'fsync', 'close', 'rename', 'directory']) {
    const { storage, ctx, file, bytes, fileIo, dir } = selectionFixture()
    const tmp = file + '.tmp'
    const state = await storage.loadConversations(ctx, true)
    const catalog = storage.searchCatalog(ctx)
    const write = fileIo.write
    const sync = fileIo.fsync
    const close = fileIo.close
    const rename = fileIo.rename
    let calls = 0
    fileIo.write = async (fd, buf) => {
      if (fd === tmp && ++calls === 3) {
        if (fault === 'write') throw new Error('write failed')
        if (fault === 'short') return 0
      }
      return write(fd, buf)
    }
    fileIo.fsync = async fd => {
      if (fd === tmp && fault === 'corrupt') fileIo.data.get(tmp)[1000] ^= 1
      if ((fd === tmp && fault === 'fsync') || (fd === dir && fault === 'directory')) throw new Error('sync failed')
      return sync(fd)
    }
    fileIo.close = async fd => {
      if ((fd.fd ?? fd) === tmp && fault === 'close') throw new Error('close failed')
      return close(fd)
    }
    fileIo.rename = async (src, dst) => {
      if (dst === file && fault === 'rename') throw new Error('rename failed')
      return rename(src, dst)
    }
    const prior = state.activeId
    state.activeId = 'test-128'
    await assert.rejects(storage.saveConversations(ctx, state, []), undefined, fault)
    const published = fault === 'directory'
    assert.equal(catalog.current(), !published)
    if (!published) assert.equal(fileIo.data.get(file), bytes)
    assert.equal(fileIo.data.has(tmp), false)
    const restarted = replayStorage(fileIo)
    assert.equal((await restarted.storage.loadConversations(ctx, true)).activeId, published ? state.activeId : prior)
  }
})

test('a large selection cannot consume or overwrite an edited message with unchanged metadata', async () => {
  const { storage, ctx, file, bytes, fileIo, body } = selectionFixture()
  const state = await storage.loadConversations(ctx, true)
  const live = await storage.loadConversation(ctx, body.id, true)
  state.sessions[state.sessions.length - 1] = live
  live.messages[1].content = '重写本轮'
  state.activeId = 'test-3'
  await assert.rejects(storage.saveConversations(ctx, state, []), /changed session/)
  assert.equal(fileIo.data.get(file), bytes)
  await storage.saveConversations(ctx, state)
  state.activeId = 'test-4'
  await storage.saveConversations(ctx, state, [])
  const restarted = replayStorage(fileIo)
  assert.equal((await restarted.storage.loadConversations(ctx, true)).activeId, 'test-4')
  assert.equal((await restarted.storage.loadConversation(ctx, body.id, true)).messages[1].content, '重写本轮')
})

test('queued large selections share one validated directory and never hide a later nested edit', async () => {
  const { storage, ctx, file, fileIo, body } = selectionFixture()
  const state = await storage.loadConversations(ctx, true)
  const catalog = storage.searchCatalog(ctx)
  const live = await storage.loadConversation(ctx, body.id, true)
  state.sessions[state.sessions.length - 1] = live
  const writes = []
  let waiting
  const firstPublication = new Promise(resolve => { waiting = resolve })
  let release
  const gate = new Promise(resolve => { release = resolve })
  const rename = fileIo.rename
  fileIo.rename = async (from, to) => {
    if (to === file) {
      writes.push(JSON.parse(fileIo.data.get(from)).activeId)
      if (writes.length === 1) {
        waiting()
        await gate
      }
    }
    return rename(from, to)
  }
  const first = storage.saveConversations(ctx, { ...state, activeId: 'test-42' }, [])
  await firstPublication
  const second = storage.saveConversations(ctx, { ...state, activeId: 'test-43' }, [])
  live.messages[1].content = '选中会话保存时改动正文'
  release()
  await first
  await assert.rejects(second, /changed session/)
  assert.deepEqual(writes, ['test-42'])
  assert.ok(catalog.current())
  await storage.saveConversations(ctx, { ...state, activeId: 'test-43' })
  assert.ok(!catalog.current())
  await Promise.all(['test-44', 'test-45', 'test-46'].map(activeId =>
    storage.saveConversations(ctx, { ...state, activeId }, [])))
  assert.deepEqual(writes, ['test-42', 'test-43', 'test-44', 'test-45', 'test-46'])
  const restarted = replayStorage(fileIo)
  assert.equal((await restarted.storage.loadConversations(ctx, true)).activeId, 'test-46')
  assert.equal((await restarted.storage.loadConversation(ctx, body.id, true)).messages[1].content, live.messages[1].content)
})

/** 启动一次暂停在 `index.json` 原子重命名临界点的大目录选中项保存，用于测试并发打开短会话与后续删除的排队栅栏。 */
async function pausedSelection() {
  const fixture = selectionFixture()
  const { storage, ctx, file, fileIo } = fixture
  const state = await storage.loadConversations(ctx, true)
  const rename = fileIo.rename
  let mark, release
  const entered = new Promise(resolve => { mark = resolve })
  const resume = new Promise(resolve => { release = resolve })
  fileIo.rename = async (from, to) => {
    if (to === file) {
      mark()
      await resume
    }
    return rename(from, to)
  }
  const first = storage.saveConversations(ctx, { ...state, activeId: 'test-42' }, [])
  await entered
  return { ...fixture, state, first, release }
}

test('only the first selected short body may overlap a selection, and the next deletion waits for both', async () => {
  const { storage, ctx, fileIo, body, state, first, release } = await pausedSelection()
  const read = fileIo.readText
  let unpin
  const wait = new Promise(resolve => { unpin = resolve })
  let calls = 0
  fileIo.readText = async file => {
    calls++
    if (calls === 1) await wait
    return read(file)
  }
  const open1 = storage.loadSelectedConversation(ctx, body.id)
  const open2 = storage.loadSelectedConversation(ctx, body.id)
  const deletion = storage.saveConversations(ctx, { activeId: null, sessions: state.sessions.slice(0, -1) })
  await later()
  const whileSelecting = calls
  release()
  await first
  await later()
  const whileReading = calls
  unpin()
  assert.equal((await open1).id, body.id)
  assert.equal((await open2).id, body.id)
  await deletion
  assert.equal(whileSelecting, 1, 'the first selected body is independent of index publication')
  assert.equal(whileReading, 1, 'the second request waits for the first read')
  assert.equal(calls, 2)
  await assert.rejects(storage.loadSelectedConversation(ctx, body.id), /missing/)
  assert.equal((await replayStorage(fileIo).storage.loadConversations(ctx, true)).sessions.length, state.sessions.length - 1)
})

test('a queued content change prevents a fast open from reading the superseded body', async () => {
  const { storage, ctx, fileIo, body, state, first, release } = await pausedSelection()
  body.messages[1].content = '最新的正文'
  state.sessions[state.sessions.length - 1] = body
  const update = storage.saveConversations(ctx, state)
  const read = fileIo.readText
  let calls = 0
  fileIo.readText = async file => { calls++; return read(file) }
  const open = storage.loadSelectedConversation(ctx, body.id)
  await later()
  const before = calls
  release()
  await first
  await update
  assert.equal(before, 0)
  assert.equal((await open).messages[1].content, '最新的正文')
})

test('slow bodies, unavailable sizes and ordinary reads stay behind the storage queue', async () => {
  for (const fault of ['large', 'stat', 'normal', 'reload', 'search']) {
    const { storage, ctx, fileIo, body, first, release } = await pausedSelection()
    const stat = fileIo.stat
    const read = fileIo.readText
    let calls = 0
    fileIo.readText = async file => { calls++; return read(file) }
    fileIo.stat = async file => {
      if (String(file).includes('session-')) {
        if (fault === 'large') return { size: 65537 }
        if (fault === 'stat') throw new Error('no size')
      }
      return stat(file)
    }
    const open = fault === 'normal' ? storage.loadConversation(ctx, body.id, true, true) :
      fault === 'reload' ? storage.loadConversation(ctx, body.id, false, true) :
      fault === 'search' ? storage.loadSearchPreview(ctx, body.id) : storage.loadSelectedConversation(ctx, body.id)
    await later()
    const before = calls
    release()
    await first
    assert.equal(before, 0, fault)
    assert.equal((await open).id, body.id)
  }
})

test('an overlapping selected body failure never poisons publication or a later reopen', async () => {
  const { storage, ctx, fileIo, body, first, release } = await pausedSelection()
  const read = fileIo.readText
  let attempts = 0
  fileIo.readText = async file => {
    if (++attempts === 1) throw new Error('read failed')
    return read(file)
  }
  const failed = assert.rejects(storage.loadSelectedConversation(ctx, body.id), /read failed/)
  await later()
  const before = attempts
  release()
  await failed
  await first
  assert.equal(before, 1)
  assert.equal((await storage.loadSelectedConversation(ctx, body.id)).id, body.id)
  assert.equal((await replayStorage(fileIo).storage.loadConversations(ctx, true)).activeId, 'test-42')
})

test('a queued selection cannot grant a foreground read until earlier loads have finished', async () => {
  const { storage, ctx, body, fileIo } = selectionFixture()
  const state = await storage.loadConversations(ctx, true)
  const read = fileIo.readText
  let calls = 0
  let release
  const gate = new Promise(resolve => { release = resolve })
  fileIo.readText = async file => {
    if (++calls === 1) await gate
    return read(file)
  }
  const first = storage.loadConversation(ctx, body.id, true)
  await later()
  const save = storage.saveConversations(ctx, { ...state, activeId: 'test-42' }, [])
  const next = storage.loadSelectedConversation(ctx, body.id)
  await later()
  const before = calls
  release()
  assert.equal((await first).id, body.id)
  await save
  assert.equal((await next).id, body.id)
  assert.equal(before, 1)
  assert.equal(calls, 2)
})

test('opening an immutable snapshot never conceals a failed selection publication', async () => {
  for (const after of [false, true]) {
    const { storage, ctx, fileIo, file, body, dir, document } = selectionFixture()
    const state = await storage.loadConversations(ctx, true)
    const rename = fileIo.rename
    const sync = fileIo.fsync
    let mark, release
    const entered = new Promise(resolve => { mark = resolve })
    const gate = new Promise(resolve => { release = resolve })
    fileIo.rename = async (from, to) => {
      if (to === file) {
        mark()
        await gate
        if (!after) throw new Error('before publication')
      }
      return rename(from, to)
    }
    fileIo.fsync = async fd => {
      if (after && fd === dir) throw new Error('after publication')
      return sync(fd)
    }
    const failed = assert.rejects(storage.saveConversations(ctx, { ...state, activeId: 'test-42' }, []),
      error => after ? error.constructor.name === 'NativeHistoryPublishedError' : error.message === 'before publication')
    await entered
    const read = storage.loadSelectedConversation(ctx, body.id)
    await later()
    release()
    assert.equal((await read).id, body.id)
    await failed
    fileIo.rename = rename
    fileIo.fsync = sync
    const fresh = replayStorage(fileIo).storage
    const reloaded = await fresh.loadConversations(ctx, true)
    assert.equal(reloaded.activeId, after ? 'test-42' : document.activeId)
    assert.equal((await fresh.loadSelectedConversation(ctx, body.id)).id, body.id)
    assert.equal(fileIo.data.has(file + '.tmp'), false)
    await storage.saveConversations(ctx, { ...state, activeId: 'test-43' })
    assert.equal((await replayStorage(fileIo).storage.loadConversations(ctx, true)).activeId, 'test-43')
  }
})

test('selection-only checkpoints validate ordered slots, preserve atomicity and reject a stale directory', async () => {
  const { api, fileIo } = sandbox()
  const storage = new api.NativeChatStorage()
  const ctx = context()
  const file = ctx.filesDir + '/nuwa-native-history/index.json'
  const sessions = Array.from({ length: 520 }, () => conversation(api, 1))
  await storage.saveConversations(ctx, { sessions, activeId: null })
  const state = await storage.loadConversations(ctx, true)
  const initial = storage.searchCatalog(ctx)
  const previous = fileIo.data.get(file)
  state.activeId = sessions.at(-1).id
  const before = fileIo.rename
  fileIo.rename = async (from, to) => {
    if (to === file) throw new Error('interrupted selection')
    return before(from, to)
  }
  await assert.rejects(storage.saveConversations(ctx, state, []), /interrupted selection/)
  assert.equal(fileIo.data.has(file + '.tmp'), false)
  assert.equal(fileIo.data.get(file), previous)
  assert.equal(initial.current(), true)
  fileIo.rename = before
  await storage.saveConversations(ctx, state, [])
  assert.equal(JSON.parse(fileIo.data.get(file)).activeId, state.activeId)
  assert.equal(initial.current(), true)
  const committed = fileIo.data.get(file)
  const save = patch => storage.saveConversations(ctx, { ...state, ...patch }, [])
  const replace = item => [item, ...state.sessions.slice(1)]
  await assert.rejects(save({ activeId: 'missing' }), /Invalid active/)
  await assert.rejects(save({ sessions: replace(state.sessions[3]) }), /Duplicate/)
  await assert.rejects(save({ sessions: replace({ ...state.sessions[0], title: 'missing snapshot' }) }), /reference/)
  await assert.rejects(save({ sessions: replace({ ...state.sessions[0], archiveJson: '{}' }) }), /reference/)
  await assert.rejects(save({ sessions: replace({ ...sessions[0], messages: [] }) }), /changed session/)
  assert.equal(fileIo.data.get(file), committed)
  const reload = storage.loadConversations(ctx, true)
  await assert.rejects(save({ activeId: sessions[1].id }), /stale/)
  assert.equal((await reload).activeId, state.activeId)
  assert.equal(fileIo.data.get(file), committed)
  await save({ sessions: state.sessions.slice().reverse() })
  assert.equal(JSON.parse(fileIo.data.get(file)).sessions[0].metadata.id, sessions.at(-1).id)
})

test('retaining catalog rows never unlinks live files, including reordered appends and a later replacement', async () => {
  const { api, fileIo } = sandbox()
  const storage = new api.NativeChatStorage()
  const ctx = context()
  const root = ctx.filesDir + '/nuwa-native-history/'
  const rows = () => JSON.parse(fileIo.data.get(root + 'index.json').toString('utf8')).sessions
  const snapshots = () => [...fileIo.data.keys()].filter(path => path.startsWith(root + 'session-')).sort()
  const retained = () => rows().map(r => root + r.file).sort()
  const sessions = Array.from({ length: 530 }, () => conversation(api, 1))
  await storage.saveConversations(ctx, { sessions, activeId: sessions[0].id })
  const before = rows()
  const state = await storage.loadConversations(ctx, true)
  const added = conversation(api, 2)
  state.sessions.reverse()
  state.sessions.push(added)
  await storage.saveConversations(ctx, state)
  assert.deepEqual(rows().slice(0, -1), before.slice().reverse())
  assert.deepEqual(snapshots(), retained())
  const changed = await storage.loadConversation(ctx, sessions[2].id, true)
  changed.messages = changed.messages.map(m => ({ ...m, content: '替换后的正文' }))
  const removed = sessions[3].id
  state.sessions = state.sessions.filter(s => s.id !== removed).map(s => s.id === changed.id ? changed : s)
  await storage.saveConversations(ctx, state)
  assert.ok(!fileIo.data.has(root + before[2].file) && !fileIo.data.has(root + before[3].file))
  assert.deepEqual(snapshots(), retained())
  assert.equal((await storage.loadConversation(ctx, changed.id, true)).messages[0].content, '替换后的正文')
  assert.equal(storage.snapshotDigest(ctx, removed), '')
  assert.equal((await storage.loadConversation(ctx, added.id, true)).messages.length, added.messages.length)
})

test('a selection with uncertain directory sync invalidates the old lookup until recovery', async () => {
  const { api, fileIo } = sandbox()
  const ctx = context()
  const storage = new api.NativeChatStorage()
  const sessions = [conversation(api, 2), conversation(api, 2)]
  await storage.saveConversations(ctx, { sessions, activeId: null })
  const prior = storage.searchCatalog(ctx)
  const sync = fileIo.fsync
  fileIo.fsync = async fd => {
    if (fd.endsWith('/nuwa-native-history')) throw new Error('publish state unknown')
    return sync(fd)
  }
  await assert.rejects(storage.saveConversations(ctx, { sessions, activeId: sessions[1].id }, []))
  assert.equal(prior.current(), false)
  assert.equal(storage.searchCatalog(ctx), undefined)
  fileIo.fsync = sync
  const restored = await storage.loadConversations(ctx, true)
  assert.equal(restored.activeId, sessions[1].id)
  for (const session of sessions) {
    assert.equal(storage.snapshotDigest(ctx, session.id), prior.digest(session.id))
    assert.equal((await storage.loadConversation(ctx, session.id, true)).id, session.id)
  }
})

test('active selection preserves the catalog token, body changes and explicit reloads invalidate it', async () => {
  const { api } = sandbox()
  const ctx = context()
  const storage = new api.NativeChatStorage()
  const sessions = [conversation(api, 1), conversation(api, 1)]
  await storage.saveConversations(ctx, { sessions, activeId: null })
  const initial = storage.searchCatalog(ctx)
  assert.equal(initial.size, 2)
  const oldDigest = initial.digest(sessions[0].id)
  assert.ok(oldDigest)
  await storage.saveConversations(ctx, { sessions, activeId: sessions[1].id }, [])
  assert.equal(initial.current(), true)
  assert.equal(storage.searchCatalog(ctx).generation, initial.generation)
  const changed = { ...sessions[0], messages: sessions[0].messages.map(m => ({ ...m, content: '更新' })) }
  await storage.saveConversations(ctx, { sessions: [changed, sessions[1]], activeId: sessions[1].id })
  assert.equal(initial.current(), false)
  const updated = storage.searchCatalog(ctx)
  assert.notEqual(updated.digest(changed.id), oldDigest)
  await storage.loadConversations(ctx, true)
  assert.equal(updated.current(), false)
  assert.equal(storage.searchCatalog(ctx).digest(changed.id), updated.digest(changed.id))
})

/** 基于当前内存 `fileIo` 磁盘镜像克隆全新的沙箱与 `NativeChatStorage` 实例，模拟进程崩溃或冷启动重放。 */
function replayStorage(fileIo) {
  const restarted = sandbox()
  for (const [path, value] of fileIo.data) restarted.fileIo.data.set(path, Buffer.from(value))
  for (const dir of fileIo.dirs) restarted.fileIo.dirs.add(dir)
  return { ...restarted, storage: new restarted.api.NativeChatStorage() }
}

test('legacy salvage never overwrites a catalog or prunes valid snapshots when recovery I/O fails', async () => {
  const { api, fileIo } = sandbox()
  const ctx = context()
  const dir = ctx.filesDir + '/nuwa-native-history'
  const index = dir + '/index.json'
  const sessions = [conversation(api, 1), conversation(api, 2)]
  await new api.NativeChatStorage().saveConversations(ctx, {sessions, activeId: null})
  const failing = dir + '/' + JSON.parse(fileIo.data.get(index)).sessions[1].file
  fileIo.data.set(index, Buffer.from('{'))
  for (const op of ['listFile', 'readText', 'stat']) {
    const replay = replayStorage(fileIo)
    const original = replay.fileIo[op]
    replay.fileIo[op] = async (file, ...args) => {
      if (file === (op === 'listFile' ? dir : failing)) throw new Error('recovery I/O failed')
      return original(file, ...args)
    }
    await assert.rejects(replay.storage.loadConversations(ctx, false), /recovery I\/O failed/)
    assert.deepEqual(replay.fileIo.data, fileIo.data)
  }
  const replay = replayStorage(fileIo)
  const recovered = await replay.storage.loadConversations(ctx, true)
  assert.deepEqual(new Set(recovered.sessions.map(row => row.id)), new Set(sessions.map(row => row.id)))
})

test('persisted SHA-256 values match the v2 byte format across UTF-8 and split-surrogate boundaries', async () => {
  const {api, fileIo} = sandbox()
  const storage = new api.NativeChatStorage()
  const ctx = context()
  const directory = ctx.filesDir + '/nuwa-native-history/'
  const sessions = Array.from({length: 32}, (_, i) => conversation(api, 1, '云☁' + i))
  const row = sessions[0]
  row.messages[0].content = 'marker-boundary'
  const offset = JSON.stringify(row).indexOf('marker-boundary')
  assert.ok(offset > 0 && offset < 65535)
  row.messages[0].content = '字'.repeat(65535 - offset) + '🧭' + '界'.repeat(66000)
  assert.equal(JSON.stringify(row).charCodeAt(65535), '🧭'.charCodeAt(0))
  await storage.saveConversations(ctx, {sessions, activeId: row.id})
  const catalog = JSON.parse(fileIo.data.get(directory + 'index.json'))
  for (const [i, item] of catalog.sessions.entries()) {
    const expected = Buffer.from(JSON.stringify(sessions[i]), 'utf8')
    assert.deepEqual(fileIo.data.get(directory + item.file),expected)
    assert.equal(item.digest, createHash('sha256').update(expected).digest('hex'))
  }
  const restarted = await replayStorage(fileIo).storage.loadConversations(ctx)
  assert.equal(restarted.sessions[0].messages[0].content, row.messages[0].content)
  assert.equal(restarted.sessions.some(s => s.unreadable),false)
})

test('unparseable retained origins cannot authorize pruning an old original during a save or restart', async () => {
  const {api, fileIo} = sandbox()
  const storage = new api.NativeChatStorage()
  const ctx = context()
  const id = randomUUID()
  const path = api.backupImagePath(ctx,id)
  const row = conversation(api,1)
  fileIo.data.set(path,Buffer.from('original'))
  row.archiveJson = JSON.stringify({images:[{blobId:id}]})
  await storage.saveConversations(ctx,{sessions:[row],activeId:row.id})
  row.archiveJson = row.archiveJson.slice(0,-2)
  await storage.saveConversations(ctx,{sessions:[row],activeId:row.id})
  assert.ok(fileIo.data.has(path))
  const replay = replayStorage(fileIo)
  const stat = replay.fileIo.stat
  replay.fileIo.stat = async file => file === path ? {mtime:1} : stat(file)
  await replay.storage.loadConversations(ctx)
  assert.equal(replay.fileIo.data.get(path).toString(),'original')
})

test('cold restart during the very first snapshot batch cannot salvage a partially saved library or legacy migration', async () => {
  for (const legacy of [false, true]) {
    const { api, fileIo } = sandbox()
    const ctx = context()
    const storage = new api.NativeChatStorage()
    const dir = ctx.filesDir + '/nuwa-native-history'
    const transcript = ctx.filesDir + '/nuwa-native-chat.json'
    const sessions = Array.from({ length: 8 }, (_, i) => conversation(api, 1, 'record ' + i))
    const state = { sessions, activeId: sessions[7].id }
    if (legacy) fileIo.data.set(transcript, Buffer.from(JSON.stringify({ version: 1, ...state })))
    const before = new Map(fileIo.data)
    let partial, writes = 0
    fileIo.rename = async (from, to) => {
      fileIo.renameSync(from, to)
      if (to.startsWith(dir + '/session-') && ++writes === 5) {
        partial = replayStorage(fileIo)
        throw new Error('crash after five snapshots')
      }
    }
    const work = legacy ? storage.loadConversations(ctx, true) : storage.saveConversations(ctx, state)
    await assert.rejects(work, /crash after five snapshots/)
    assert.deepEqual(fileIo.data, before)
    assert.equal(partial.fileIo.data.has(dir + '/index.json'), false)
    assert.equal([...partial.fileIo.data.keys()].filter(k => k.startsWith(dir + '/session-')).length, 5)
    const restarted = await partial.storage.loadConversations(ctx, true)
    assert.equal(restarted.activeId, legacy ? state.activeId : null)
    assert.deepEqual(restarted.sessions.map(s => s.id), legacy ? sessions.map(s => s.id) : [])
    assert.equal(partial.fileIo.data.has(dir + '/restore.pending'), false)
    assert.equal([...partial.fileIo.data.keys()].filter(k => k.startsWith(dir + '/session-')).length, legacy ? 8 : 0)
    assert.equal(partial.fileIo.data.has(transcript), false)
  }
})

test('first catalog publication is retained when final marker removal fails', async () => {
  const { api, fileIo, load } = sandbox()
  const ctx = context()
  const storage = new api.NativeChatStorage()
  const dir = ctx.filesDir + '/nuwa-native-history'
  const marker = dir + '/restore.pending'
  const sessions = Array.from({ length: 13 }, () => conversation(api, 1))
  const state = { sessions, activeId: sessions[12].id }
  const unlink = fileIo.unlink
  fileIo.unlink = async path => {
    if (path === marker && fileIo.data.has(dir + '/index.json')) throw new Error('marker cleanup failed')
    await unlink(path)
  }
  await assert.rejects(storage.saveConversations(ctx, state), err => err instanceof load('./NativeFileSystem').NativeHistoryPublishedError)
  assert.ok(fileIo.data.has(marker))
  const replay = replayStorage(fileIo)
  const loaded = await replay.storage.loadConversations(ctx, true)
  assert.equal(loaded.activeId, state.activeId)
  assert.deepEqual(loaded.sessions.map(s => s.id), sessions.map(s => s.id))
  assert.equal(replay.fileIo.data.has(marker), false)
  for (const row of sessions) assert.equal((await replay.storage.loadConversation(ctx, row.id)).id, row.id)
})

test('streaming restore publishes only after reading back the private catalog and matching its exact bytes', async () => {
  for (const fault of ['corrupted', 'read', 'write', 'valid']) {
    const {api, fileIo} = sandbox()
    const storage = new api.NativeChatStorage()
    const ctx = context()
    const index = ctx.filesDir + '/nuwa-native-history/index.json'
    const temp = index + '.tmp'
    const empty = {version:2, activeId:null, sessions:[]}
    const read = fileIo.read
    const write = fileIo.write
    let changed = false, verifiedReads = 0
    fileIo.write = async (fd, bytes) => {
      if (fd === temp && fileIo.data.has(index) && fault === 'write') throw new Error('fault on write')
      return write(fd, bytes)
    }
    fileIo.read = async (fd, output, options) => {
      if (fd !== temp) return read(fd, output, options)
      assert.deepEqual(JSON.parse(fileIo.data.get(index)),empty)
      verifiedReads++
      if (fault === 'read') throw new Error('fault on read')
      const size = await read(fd, output, options)
      if (!changed && fault === 'corrupted') {
        // Keep the JSON valid and every ID, count and path intact.
        const bytes = Buffer.from(output)
        const offset = bytes.indexOf('synthetic-title')
        assert.ok(offset >= 0)
        bytes[offset] = 'x'.charCodeAt(0)
        changed = true
      }
      return size
    }
    const rows = 1068
    const committing = storage.restoreEmptyHistory(ctx, async append => {
      for (let i = 0; i < rows; i++) {
        const row = conversation(api,1,'短')
        row.title = 'synthetic-title-' + i + '🧭'
        await append(row)
        if (i === 559) {
          assert.ok(fileIo.data.get(temp).length > 1024)
          assert.deepEqual(JSON.parse(fileIo.data.get(index)), empty)
        }
      }
      return rows
    })
    if (fault === 'valid') {
      const result = await committing
      assert.equal(result.importedCount,rows)
      assert.ok(verifiedReads >= 2)
      assert.equal(result.history.sessions[0].title,'synthetic-title-0🧭')
      assert.equal(result.history.sessions[rows-1].title,'synthetic-title-1067🧭')
      assert.equal(fileIo.data.has(temp),false)
    } else {
      await assert.rejects(committing, /checksum|fault on read|Could not write/)
      assert.deepEqual([...fileIo.data.keys()],[index])
      assert.deepEqual(JSON.parse(fileIo.data.get(index)),empty)
      if (fault === 'corrupted') assert.equal(changed,true)
    }
  }
})

test('empty restore owns one atomic publication and its bounded writes; concurrent edits and nonempty restores fail', async () => {
  const { api, fileIo } = sandbox()
  const storage = new api.NativeChatStorage()
  const ctx = context()
  const dir = ctx.filesDir + '/nuwa-native-history'
  const marker = dir + '/restore.pending'
  const index = dir + '/index.json'
  const rows = Array.from({ length: 550 }, (_, k) => conversation(api, 1, '答案' + k))
  const publications = []
  let active = 0, peak = 0
  const rename = fileIo.rename
  fileIo.rename = async (from, to) => {
    if (to === index) publications.push(JSON.parse(fileIo.data.get(from)).sessions.length)
    if (to.startsWith(dir + '/session-')) {
      assert.ok(fileIo.data.has(marker))
      assert.equal(JSON.parse(fileIo.data.get(index)).sessions.length, 0)
      active++
      peak = Math.max(peak, active)
      await new Promise(resolve => setImmediate(resolve))
      active--
    }
    await rename(from, to)
  }
  const result = await storage.restoreEmptyHistory(ctx, async append => {
    await assert.rejects(new api.NativeChatStorage().saveConversations(ctx, {activeId: null, sessions: []}), /in progress/)
    await assert.rejects(storage.restoreEmptyHistory(ctx, async () => 0), /in progress/)
    for (const row of rows) await append(row)
    return rows.length
  })
  assert.deepEqual(publications, [0, rows.length])
  assert.equal(active, 0)
  assert.ok(peak > 1 && peak <= 12)
  assert.equal(result.importedCount, rows.length)
  assert.equal(result.history.activeId, null)
  assert.ok(result.history.sessions.every(row => row.unloaded && row.messages.length === 0))
  assert.equal(storage.searchCatalog(ctx).size, rows.length)
  assert.ok(!fileIo.data.has(marker))
  const before = new Map(fileIo.data)
  await assert.rejects(storage.restoreEmptyHistory(ctx, async () => 0), /empty library/)
  const replay = replayStorage(fileIo)
  let invoked = false
  await assert.rejects(replay.storage.restoreEmptyHistory(ctx, async () => { invoked = true }), /empty library/)
  assert.equal(invoked, false)
  assert.deepEqual(replay.fileIo.data, before)
  const reloaded = await replay.storage.loadConversations(ctx, true)
  assert.deepEqual(reloaded.sessions.map(s => s.id), rows.map(s => s.id))
  for (const i of [0, 274, 549]) {
    assert.deepEqual((await replay.storage.loadConversation(ctx, rows[i].id, true)).messages, JSON.parse(JSON.stringify(rows[i].messages)))
  }
})

test('restore restart before publish reclaims only transaction snapshots, staging files and attachment sidecars', async () => {
  const { api, fileIo } = sandbox()
  const ctx = context()
  const storage = new api.NativeChatStorage()
  const dir = ctx.filesDir + '/nuwa-native-history'
  const index = dir + '/index.json'
  const marker = dir + '/restore.pending'
  const other = api.backupImagePath(ctx, randomUUID())
  fileIo.data.set(other, Buffer.from('previous'))
  let interrupted, staged
  await assert.rejects(storage.restoreEmptyHistory(ctx, async (append, nextId) => {
    const id = await api.stageBackupBlob(ctx, 5, write => write(new Uint8Array(buffer('saved'))), nextId)
    staged = api.backupImagePath(ctx, id)
    fileIo.data.set(staged + '.preview', Buffer.from('preview'))
    fileIo.data.set(staged + '.preview.' + randomUUID() + '.tmp', Buffer.from('partial'))
    const first = conversation(api, 1)
    first.archiveJson = JSON.stringify({ source: { blobId: id } })
    await append(first)
    for (let i = 1; i < 12; i++) await append(conversation(api, 1))
    assert.equal([...fileIo.data.keys()].filter(k => k.includes('/session-')).length, 12)
    fileIo.data.set(index + '.tmp', Buffer.from('incomplete index'))
    interrupted = replayStorage(fileIo)
    throw new Error('interrupted feed')
  }), /interrupted feed/)
  assert.deepEqual([...fileIo.data.keys()].sort(), [other, index].sort())
  assert.ok(interrupted.fileIo.data.has(staged))
  for (const invalid of [null, Buffer.from('bad')]) {
    const broken = replayStorage(interrupted.fileIo)
    if (invalid) broken.fileIo.data.set(index, invalid)
    else broken.fileIo.data.delete(index)
    await assert.rejects(broken.storage.loadConversations(ctx, true), /Missing native history restore index|Invalid native conversation index/)
    assert.ok(broken.fileIo.data.has(marker) && broken.fileIo.data.has(staged))
    assert.deepEqual(broken.fileIo.data.get(index), invalid ?? undefined)
  }
  const restarted = await interrupted.storage.loadConversations(ctx, true)
  assert.deepEqual(restarted, {sessions: [], activeId: null})
  assert.deepEqual(interrupted.fileIo.data, fileIo.data)
  assert.equal(fileIo.data.get(other).toString(), 'previous')
})

test('restore validation and snapshot failures leave a retryable empty checkpoint, even when cleanup is interrupted', async () => {
  for (const mode of ['write', 'duplicate', 'unreadable', 'missing', 'empty', 'cleanup']) {
    const { api, fileIo } = sandbox()
    const ctx = context()
    const dir = ctx.filesDir + '/nuwa-native-history'
    const storage = new api.NativeChatStorage()
    const row = conversation(api, 1)
    const rename = fileIo.rename
    if (mode === 'write') fileIo.rename = async (...args) => {
      if (args[1].includes('/session-')) throw new Error('snapshot failure')
      return rename(...args)
    }
    const unlink = fileIo.unlink
    if (mode === 'cleanup') fileIo.unlink = async path => {
      if (path.includes('/session-')) throw new Error('cleanup interrupted')
      return unlink(path)
    }
    await assert.rejects(storage.restoreEmptyHistory(ctx, async append => {
      if (mode === 'empty') return 0
      await append(row)
      if (mode === 'duplicate') await append(row)
      if (mode === 'unreadable') await append({...row, id: 'bad', unreadable: true})
      return mode === 'write' ? 1 : 3
    }))
    assert.equal(fileIo.data.has(dir + '/restore.pending'), mode === 'cleanup')
    const replay = replayStorage(fileIo)
    assert.deepEqual(await replay.storage.loadConversations(ctx, true), { sessions: [], activeId: null })
    assert.deepEqual([...replay.fileIo.data.keys()], [dir + '/index.json'])
    await replay.storage.restoreEmptyHistory(ctx, async append => { await append(row); return 1 })
    assert.equal((await replay.storage.loadConversations(ctx, true)).sessions[0].id, row.id)
  }
})

test('restore after publication retains all bodies and attachments through a failed fsync and process restart', async () => {
  const { api, fileIo } = sandbox()
  const ctx = context()
  const dir = ctx.filesDir + '/nuwa-native-history'
  const index = dir + '/index.json'
  const marker = dir + '/restore.pending'
  const storage = new api.NativeChatStorage()
  const row = conversation(api, 2)
  const sync = fileIo.fsync
  fileIo.fsync = async fd => {
    if (fd === dir && fileIo.data.has(index) && JSON.parse(fileIo.data.get(index)).sessions.length > 0) {
      throw new Error('directory barrier failed')
    }
    return sync(fd)
  }
  let staged
  const merged = await storage.restoreEmptyHistory(ctx, async (append, nextId) => {
    const blob = await api.stageBackupImageWithHeader(ctx,
      {size: 3, consume: write => write(new Uint8Array([1, 2, 3]))}, 1, nextId)
    assert.deepEqual([...blob.header], [1])
    staged = api.backupImagePath(ctx, blob.id)
    row.archiveJson = JSON.stringify({ images: [{ blobId: blob.id }] })
    await append(row)
    return 1
  })
  assert.equal(merged.pendingSync, true)
  assert.equal(merged.importedCount, 1)
  assert.equal(merged.history.sessions[0].id, row.id)
  assert.equal(storage.searchCatalog(ctx), undefined)
  assert.ok(fileIo.data.has(marker) && fileIo.data.has(staged))
  const replay = replayStorage(fileIo)
  assert.equal((await replay.storage.loadConversations(ctx, true)).sessions[0].id, row.id)
  assert.ok(!replay.fileIo.data.has(marker) && replay.fileIo.data.has(staged))
  assert.deepEqual(await replay.storage.loadConversation(ctx, row.id, true), JSON.parse(JSON.stringify(row)))
  fileIo.fsync = sync
  await storage.saveConversations(ctx, merged.history)
  assert.ok(!fileIo.data.has(marker) && fileIo.data.has(staged))
})

test('library preflight refuses a nonempty or unverifiable store without overwriting any legacy data', async () => {
  for (const flavor of ['legacy', 'orphan', 'corrupt', 'metadata read error', 'missing marker read permission']) {
    const { api, fileIo } = sandbox()
    const storage = new api.NativeChatStorage()
    const ctx = context()
    const dir = ctx.filesDir + '/nuwa-native-history'
    const index = dir + '/index.json'
    if (flavor === 'legacy') fileIo.data.set(ctx.filesDir + '/nuwa-native-chat.json', Buffer.from('{}'))
    if (flavor === 'orphan') fileIo.data.set(dir + '/session-' + randomUUID() + '.json', Buffer.from('{}'))
    if (flavor === 'corrupt') fileIo.data.set(index, Buffer.from('invalid'))
    const stat = fileIo.stat
    fileIo.stat = async path => {
      if ((flavor === 'metadata read error' && path === index) ||
          (flavor === 'missing marker read permission' && path === dir + '/restore.pending')) throw new Error('I/O')
      return stat(path)
    }
    let invoked = false
    const before = new Map(fileIo.data)
    await assert.rejects(storage.restoreEmptyHistory(ctx, async () => { invoked = true; return 0 }))
    assert.equal(invoked, false)
    assert.deepEqual(fileIo.data, before)
  }
})

test('catalog I/O errors never trigger an unbounded plaintext fallback or replace the catalog from orphan rows', async () => {
  for (const kind of ['stat', 'read', 'short', 'legacy', 'bad marker']) {
    const { api, fileIo } = sandbox()
    const storage = new api.NativeChatStorage()
    const ctx = context()
    const dir = ctx.filesDir + '/nuwa-native-history'
    const file = dir + '/index.json'
    fileIo.data.set(file, Buffer.alloc(9 * MiB, 32))
    fileIo.data.set(dir + '/session-' + randomUUID() + '.json', Buffer.from(JSON.stringify(conversation(api, 1))))
    if (kind === 'bad marker') fileIo.data.set(dir + '/restore.pending', Buffer.from('*'))
    const readText = fileIo.readText
    let whole = 0
    fileIo.readText = async path => { if (path === file) whole++; return readText(path) }
    const stat = fileIo.stat
    if (kind === 'stat') fileIo.stat = async path => {
      if (path === file) throw new Error('stat failed')
      return stat(path)
    }
    if (kind === 'read') fileIo.read = async () => { throw new Error('read failed') }
    if (kind === 'short') fileIo.read = async () => 0
    const before = new Map(fileIo.data)
    await assert.rejects(storage.loadConversations(ctx, true))
    assert.equal(whole, 0)
    assert.deepEqual(fileIo.data, before)
  }
})

test('export plans keep order, read bodies only when needed, and abort on IO failure or generation changes', async () => {
  const { api, fileIo } = sandbox()
  const ctx = context()
  const storage = new api.NativeChatStorage()
  const sessions = [conversation(api, 1), conversation(api, 1), conversation(api, 2)]
  await storage.saveConversations(ctx, { sessions, activeId: null })
  const rows = (await storage.loadConversations(ctx, true)).sessions
  rows[1].unreadable = true
  const ids = rows.map(row => row.id)
  const read = fileIo.readText
  const reads = []
  fileIo.readText = async file => { reads.push(file); return read(file) }
  const plan = api.prepareHistoryExport(ctx, storage, rows, [ids[2], ids[1], ids[0]])
  assert.equal(plan.skipped, 1)
  assert.deepEqual(plan.sessions.map(s => s.id), [ids[2], ids[0]])
  assert.equal(reads.length, 0)
  assert.ok(plan.checkCurrent())
  assert.equal((await plan.loadBody(ids[0])).id, ids[0])
  assert.equal(reads.length, 1)
  assert.ok(rows.every(row => row.unloaded))
  assert.throws(() => api.prepareHistoryExport(ctx, storage, rows, ids, true), /UNREADABLE/)
  assert.throws(() => api.prepareHistoryExport(ctx, storage, rows, [ids[1]]), /UNREADABLE/)
  assert.throws(() => api.prepareHistoryExport(ctx, storage, rows, ['vanished']), /EXPORT_CHANGED/)
  fileIo.readText = async () => { throw new Error('I/O failed during export') }
  await assert.rejects(plan.loadBody(ids[2]), /UNREADABLE/)
  fileIo.readText = read
  assert.equal(await storage.mergeLoadFits(ctx, 2, MiB), false)
  assert.equal(await storage.mergeLoadFits(ctx, 3, 1), false)
  assert.equal(await storage.mergeLoadFits(ctx, 3, MiB), true)
  sessions[0].messages[0].content += ' edit'
  await storage.saveConversations(ctx, {sessions, activeId: null})
  assert.ok(!plan.checkCurrent())
  await assert.rejects(plan.loadBody(ids[0]), /EXPORT_CHANGED/)
})

test('the actual export and selection actions distinguish success, cancellation, partial export and read failure', async () => {
  const { api, fileIo } = sandbox()
  const ctx = context()
  const storage = new api.NativeChatStorage()
  const sessions = [conversation(api, 1), conversation(api, 2)]
  await storage.saveConversations(ctx, { sessions, activeId: null })
  const history = await storage.loadConversations(ctx, true)
  const events = []
  const page = pageMethods({
    ...api,
    shareSessionsWithSystemPanel: async () => { events.push('shared') },
    exportSessionsAsMarkdown: async (context, rows, viaShare, _locale, loadBody, current, options) => {
      assert.equal(context, ctx)
      assert.ok(current())
      for (const row of rows) assert.equal((await loadBody(row.id)).id, row.id)
      // Markdown 导出在选项对话框确认后按设置构造选项透传（设置缺省 → 默认选项）
      assert.deepEqual(options, { includeThinking: true, includeTimestamps: false })
      if (viaShare) events.push('shared-md')
      return !cancel
    },
  },
    ['exportChatHistory', 'exportSidebarSelection', 'historyExportError', 'showHistoryExportCount', 'currentMarkdownExportOptions'])
  let choice = 1
  let cancel = false
  let optionsConfirmed = 0
  Object.assign(page, {
    loaded: true, storage, history, settings: {locale: 'zh-CN'}, selectedIds: sessions.map(s => s.id),
    toast(message) { events.push(message) }, label(zh) { return zh }, trimConversationCache() {},
    getUIContext: () => ({ getPromptAction: () => ({showDialog: async () => ({index: choice})}) }),
    confirmMarkdownExportOptions: async () => { optionsConfirmed++; return true },
    host: () => ctx, historyWithPartialReplies: () => history, resetSelection() { events.push('cleared') },
    loadHistoryBodies: () => assert.fail('No all-body load during export'),
    backup: {async exportToPicker(context, rows, locale, loadBody, current) {
      assert.equal(context, ctx)
      assert.ok(current())
      for (const row of rows) assert.equal((await loadBody(row.id)).id, row.id)
      return !cancel
    }},
  })
  await page.exportChatHistory()
  assert.deepEqual(events.splice(0), ['已导出 2 个对话'])
  history.sessions[1].unreadable = true
  await page.exportChatHistory()
  assert.deepEqual(events.splice(0), ['已导出 1 个对话，已跳过 1 个无法读取的对话'])
  cancel = true
  await page.exportSidebarSelection()
  assert.deepEqual(events, [])
  assert.equal(optionsConfirmed, 0)
  cancel = false
  await page.exportSidebarSelection()
  assert.deepEqual(events.splice(0), ['已导出 1 个对话，已跳过 1 个无法读取的对话', 'cleared'])
  assert.equal(optionsConfirmed, 0)
  choice = 2
  await page.exportSidebarSelection()
  assert.equal(events.length, 1)
  assert.match(events.pop(), /无法读取/)
  assert.equal(optionsConfirmed, 1)
  fileIo.readText = async () => { throw new Error('Storage unavailable') }
  await page.exportChatHistory()
  assert.equal(events.length, 1)
  assert.match(events.pop(), /未完成导出/)
  assert.equal(page.backupBusy, false)
})

test('archive routing adopts a complete pending publication, leaves small merges intact and rejects a library over budget', async () => {
  const { api, load } = sandbox()
  const ctx = context()
  const storage = new api.NativeChatStorage()
  const page = pageMethods({...api, ...load('./NativeFileSystem')}, ['ensureHistoryMergeFits',
    'importVerifiedArchive', 'adoptHistoryImport', 'historyMergeLimitMessage'])
  const row = conversation(api, 1)
  let verified = 0, small = 0, retried = 0
  const backup = {
    async restoreLargeToEmpty(uri, context, restore, onVerified) {
      if (uri === 'small') return null
      await onVerified()
      verified++
      const merged = await restore(async append => { await append(row); return 1 })
      return { ...merged, pendingSync: true }
    },
    async importFromUri(uri, context, onVerified) {
      await onVerified()
      small++
      return [conversation(api, 1)]
    },
  }
  Object.assign(page, { history: {sessions: [], activeId: null}, storage, backup,
    replies: [], host: () => ctx, historySaveSequence: 1, stopVoice() {}, cancelAllReplies() {},
    loadHistoryBodies() { if (this.history.sessions.length) assert.fail('Unexpected full library load') },
    reconcileStudioLinks: async () => {}, label: zh => zh, scheduleHistorySaveRetry() {retried++} })
  const result = await page.importVerifiedArchive(ctx, 'large')
  assert.equal(verified, 1)
  assert.equal(small, 0)
  await assert.rejects(page.adoptHistoryImport(result), /已导入/)
  assert.equal(retried, 1)
  assert.equal(page.history.sessions[0].id, row.id)
  assert.equal(page.historySaveError, true)
  const committed = page.history
  page.storage = {mergeLoadFits: async () => false}
  await assert.rejects(page.importVerifiedArchive(ctx, 'small'), /MERGE_TOO_LARGE/)
  assert.strictEqual(page.history, committed)
  assert.equal(small, 0)
  page.history = {sessions: [], activeId: null}
  const second = context()
  page.host = () => second
  page.storage = storage
  assert.equal((await page.importVerifiedArchive(second, 'small')).importedCount, 1)
  assert.equal(small, 1)
})

test('web download migration routes by the real merge budget and preserves committed state on transfer failures', async () => {
  const {api, fileIo, load} = sandbox()
  const {migrateDownloadedHistory, loadVerifiedMergeBodies} = load('./NativeMigrationHistory')
  const ctx = context()
  const storage = new api.NativeChatStorage()
  const large = conversation(api, 1), small = conversation(api, 1)
  let loaded = 0
  const backup = {
    async restoreLargeToEmpty(path, host, restore) {
      assert.equal(path, 'large')
      const published = await restore(async append => {await append(large); return 1})
      return {...published, pendingSync: true}
    },
    async importFromUri(path) {
      assert.equal(path, 'small')
      loaded++
      return [small]
    },
  }
  await assert.rejects(migrateDownloadedHistory(ctx, 'large', storage, backup), /暂未确认写盘/)
  const state = await storage.loadConversations(ctx, true)
  assert.deepEqual(state.sessions.map(row=>row.id), [large.id])
  const oversized = {searchCatalog: () => ({size: 300000})}
  await assert.rejects(migrateDownloadedHistory(ctx, 'small', oversized, backup), /MERGE_TOO_LARGE/)
  const stat = fileIo.stat
  for (const lowMemory of [true, false]) {
    load('./NativeDevicePerf').isHarmonyLowPerfDevice = () => lowMemory
    const bytes = (lowMemory ? 16 : 64) * MiB
    assert.equal(api.backupMergeByteLimit(), bytes)
    fileIo.stat = async path => path.includes('/session-') ? {size: bytes + 1} : stat(path)
    await assert.rejects(migrateDownloadedHistory(ctx, 'small', storage, backup), /MERGE_TOO_LARGE/)
  }
  fileIo.stat = stat
  const read = fileIo.readText
  fileIo.readText = async path => {
    if (path.includes('/session-')) throw new Error('snapshot I/O failed')
    return read(path)
  }
  await assert.rejects(migrateDownloadedHistory(ctx, 'small', storage, backup), /snapshot I\/O failed/)
  assert.equal(loaded, 0)
  fileIo.readText = read
  const changed = {
    searchCatalog: () => ({current: () => false}), mergeLoadFits: async () => true,
    loadConversation: () => assert.fail('Stale merge must stop before reading any bodies'),
  }
  await assert.rejects(loadVerifiedMergeBodies(ctx, changed, state.sessions), /changed during merge/)
  assert.equal(await migrateDownloadedHistory(ctx, 'small', storage, backup), 1)
  assert.equal(loaded, 1)
  const reopened = await replayStorage(fileIo).storage.loadConversations(ctx, true)
  assert.deepEqual(new Set(reopened.sessions.map(row=>row.id)), new Set([large.id, small.id]))
})

test('migration return loads at most one selected body among 300000 summaries and retains its retryable identity', async () => {
  const {api} = sandbox()
  const summaries = Array.from({length: 300000}, (_, i) => ({id:'s-'+i, unloaded:true}))
  const end = summaries.length - 1
  const active = {...conversation(api, 1),id:'s-'+end, archiveSessionId:'origin-id'}
  const page = pageMethods(api, ['reloadMigratedHistory'])
  let reads = 0, errors = 0
  const ctx = context()
  Object.assign(page, {history:{sessions:[],activeId:null},host:()=>ctx, storage:{
    async loadConversations(context, onlySummaries) {
      assert.equal(onlySummaries,true)
      const rows = summaries.slice()
      rows[end] = api.unloadedConversation(active)
      return {sessions:rows, activeId: reads === 2 ? null : active.id}
    },
    async loadConversation(context, id, lookup) {
      assert.equal(id,active.id)
      assert.equal(lookup,true)
      if (++reads === 2) throw new Error('active snapshot unavailable')
      return active
    },
  }, rememberCurrentDraft(){},stopVoice(){},closeMessageEditor(){},restoreDraft(){},conversationCache:{confirm(){}},
    reconcileStudioLinks:async()=>{}, restoreAuthorizationSettings(){},retryHistorySave(){}, trimConversationCache(){},
    cancelHistorySaveRetry:()=>assert.fail('The other conversations should remain usable'),toast:()=>errors++,label:zh=>zh})
  await page.reloadMigratedHistory()
  assert.equal(page.history.sessions[end],active)
  await page.reloadMigratedHistory()
  assert.equal(page.history.sessions[end].unreadable,true)
  assert.equal(page.history.sessions[end].archiveSessionId,'origin-id')
  assert.equal(errors,1)
  await page.reloadMigratedHistory()
  assert.equal(reads,2)
  assert.equal(page.history.activeId,null)
})

test('a provisional UI search reads only short, size-bounded, committed bodies', async () => {
  const { api, fileIo } = sandbox()
  const ctx = context()
  const storage = new api.NativeChatStorage()
  const rows = [conversation(api, 1), conversation(api, 5), conversation(api, 1, '大'.repeat(30_000))]
  await storage.saveConversations(ctx, { sessions: rows, activeId: null })
  const read = fileIo.readText
  let calls = 0
  fileIo.readText = async file => { calls++; return read(file) }
  assert.equal((await storage.loadSearchPreview(ctx, rows[0].id)).id, rows[0].id)
  for (const id of [rows[1].id, rows[2].id, 'missing']) assert.equal(await storage.loadSearchPreview(ctx, id), undefined)
  assert.equal(calls, 1)
  assert.equal((await storage.loadConversation(ctx, rows[2].id, true)).messages.at(-1).content.length, 30_000)
})

test('foreground continuation reads only a same-ID snapshot and preserves unloaded rows in a 300k catalog', async () => {
  const { api } = sandbox()
  const page = pageMethods(api, ['continuedHistory'])
  const local = conversation(api, 1)
  const rows = Array.from({ length: 300000 }, (_, i) => ({id: 's-' + i, unloaded: true}))
  rows[123456] = api.unloadedConversation(local)
  const previous = { sessions: rows, activeId: null }
  let reads = 0
  Object.assign(page, {
    host: context, canModifyHistory: () => true, history: previous,
    storage: { async loadConversation(ctx, id, strict) {
      reads++
      assert.equal(id, local.id)
      assert.equal(strict, true)
      return local
    } },
  })
  const incoming = conversation(api, 1)
  const fresh = await page.continuedHistory(incoming)
  assert.equal(fresh.sessions.length, rows.length + 1)
  assert.equal(fresh.activeId, incoming.id)
  assert.equal(fresh.sessions.at(-1), incoming)
  assert.equal(reads, 0)
  const same = await page.continuedHistory(local)
  assert.equal(reads, 1)
  assert.equal(same.sessions[123456], local)
  assert.ok(same.sessions[123455] === rows[123455] && same.sessions.at(-1) === rows.at(-1))
  const fork = await page.continuedHistory({...conversation(api, 1, 'other answer'), id: local.id})
  assert.equal(fork.sessions.length, rows.length + 1)
  assert.notEqual(fork.sessions.at(-1).id, local.id)
  assert.equal(reads, 2)
  assert.equal(previous.sessions.length, 300000)
  assert.ok(previous.sessions[123456].unloaded)
  page.storage.loadConversation = async () => { throw new Error('read failure') }
  await assert.rejects(page.continuedHistory(local), /read failure/)
  assert.equal(page.history, previous)
  const changed = { ...previous, activeId: rows[0].id }
  page.storage.loadConversation = async () => { page.history = changed; return local }
  await assert.rejects(page.continuedHistory(local), /History changed/)
  assert.equal(page.history, changed)
  await assert.rejects(page.continuedHistory({...local, archiveJson: '{}'}), /Invalid transferred/)
})

test('a failed handoff cannot replace the current draft or report success', async () => {
  const { api } = sandbox()
  const notices = []
  const state = { sessions: [], activeId: null }
  const transfer = { session: conversation(api, 1), draftText: 'different draft' }
  const page = pageMethods({...api, takePendingNativeContinuation: () => transfer}, ['consumeContinuation'])
  Object.assign(page, {host: context, canModifyHistory: () => true, history: state,
    label: (zh, en) => en, toast: text => notices.push(text), draft: 'untouched',
    continuedHistory: async () => { throw new Error('disk fault') },
  })
  await page.consumeContinuation()
  assert.equal(page.history, state)
  assert.equal(page.draft, 'untouched')
  assert.equal(notices.length, 1)
  assert.match(notices[0], /Could not continue/)
})

test('deletion plans keep shared originals and draft references, and a 300k library without local files reads no bodies', async () => {
  const {api, fileIo, load} = sandbox()
  const {collectDeletionReferences} = load('./NativeHistoryDeletion')
  const ctx = context()
  const bulk = Array.from({length: 300000}, (_, i) => ({id: 's-' + i, unloaded: true}))
  const noBody = async () => assert.fail('Unexpected body read')
  const current = () => true
  const dry = await collectDeletionReferences(ctx, bulk, new Set(['s-127']), new Map(), noBody, current)
  assert.equal(dry.candidates.size, 0)
  const a = conversation(api, 1), b = conversation(api, 1)
  const shared = fixtureAttachment(randomUUID()), owned = fixtureAttachment(randomUUID())
  const draft = fixtureAttachment(randomUUID()), hidden = fixtureAttachment(randomUUID())
  const sharedImage = randomUUID(), ownedImage = randomUUID()
  fileIo.data.set(api.chatAttachmentDirectory(ctx) + '/' + owned.id, Buffer.from('local'))
  a.messages[0].files = [owned, shared, draft]
  b.messages[0].files = [shared, hidden]
  a.archiveJson = JSON.stringify({images: [{blobId: sharedImage},{blobId: ownedImage}]})
  b.archiveJson = JSON.stringify({images: [{blobId: sharedImage}]})
  const rows = [a,b].map(api.unloadedConversation)
  const drafts = new Map([[a.id, [hidden]], [b.id, [draft]]])
  const deleted = new Set([a.id])
  const reads = []
  const read = async id => {reads.push(id); return id === a.id ? a : b}
  const result = await collectDeletionReferences(ctx, rows, deleted, drafts, read, current)
  assert.deepEqual(reads, [a.id, b.id])
  assert.deepEqual([...result.releasedImages],[ownedImage])
  assert.deepEqual([...result.candidates.keys()].filter(id => !result.retained.has(id)), [owned.id])
  b.archiveJson = JSON.stringify({source:{blobId: sharedImage}}).replace('"blobId":','"blobId" : ')
  const spaced = await collectDeletionReferences(ctx, rows, deleted, drafts, read, current)
  assert.deepEqual([...spaced.releasedImages],[ownedImage])
  assert.deepEqual(api.backupImageIds(b.archiveJson), [sharedImage])
  assert.deepEqual(api.backupImageIds(b.archiveJson.replace('blobId', '\\u0062lobId')), [sharedImage])
  b.archiveJson = '{"images":[{"blobId":"' + sharedImage
  const damaged = await collectDeletionReferences(ctx, rows, deleted, drafts, read, current)
  assert.equal(damaged.releasedImages.size, 0)
  const protectedRefs = await collectDeletionReferences(ctx, [rows[0], {...rows[1], unreadable: true}], deleted,
    drafts, read, current)
  assert.equal(protectedRefs.candidates.size, 0)
  assert.equal(protectedRefs.releasedImages.size, 0)
  await assert.rejects(collectDeletionReferences(ctx, rows, deleted, drafts, async () => {
    throw new Error('I/O failure')
  }, current), /I\/O failure/)
  await assert.rejects(collectDeletionReferences(ctx, rows, deleted, drafts, read, () => false), /changed/)
  fileIo.listFile = async () => { throw new Error('disk fault') }
  await assert.rejects(collectDeletionReferences(ctx, rows, deleted, drafts, read, current), /disk fault/)
})

test('the actual batch deletion uses a single publication and never retries a pre-delete catalog after rename', async () => {
  for (const fault of ['none', 'before', 'after', 'cleanup']) {
    const {api, fileIo, load} = sandbox()
    const ctx = context()
    const directory = ctx.filesDir + '/nuwa-native-history'
    const file = directory + '/index.json'
    const storage = new api.NativeChatStorage()
    const sessions = [conversation(api, 1), conversation(api, 1), conversation(api, 1)]
    const [first, second, keep] = sessions
    const shared = randomUUID(), owned = randomUUID()
    first.archiveJson = JSON.stringify({images: [{blobId: shared},{blobId: owned}]})
    keep.archiveJson = JSON.stringify({images: [{blobId: shared}]})
    for (const id of [shared, owned]) fileIo.data.set(api.backupImagePath(ctx,id), Buffer.from('original'))
    await storage.saveConversations(ctx, {sessions,activeId: null})
    const history = await storage.loadConversations(ctx, true)
    assert.ok(history.sessions.every(row => row.unloaded))
    let publications = 0
    const rename = fileIo.rename
    fileIo.rename = async (from,to) => {
      if (to === file) {
        if (fault === 'before') throw new Error('before publication')
        publications++
      }
      await rename(from,to)
    }
    let injected = false
    fileIo.fsync = async fd => {
      if (fault === 'after' && publications && fd === directory && !injected) {
        injected = true
        throw new Error('directory sync failed')
      }
    }
    const page = pageMethods({...api, ...load('./NativeFileSystem'), ...load('./NativeHistoryDeletion')},
      ['confirmDeleteSessions', 'removeConversations'])
    const notes = []
    Object.assign(page, {
      storage, loaded: true, history, deleteNotice: {mode:'batch',count:2}, deleteSessionIds:[first.id,second.id],
      canModifyHistory:() => true, label: (zh,en) => en, toast: text => notes.push(text), host:() => ctx,
      replies:[], drafts:new Map(), draftItems:() => [], draftHistoryWrites:new Map(),
      unreferencedByHistory:new Map(), removedDraftFiles:new Map(),
      conversationCache:{forget() {}}, searchIndex:{markSessionsDeleted() { if (fault === 'cleanup') throw new Error('cleanup') }},
      studioSnapshot:{bindings:[],invocations:[]}, async persistDrafts(){}, trimConversationCache(){}, cancelReply(){},
      async save() {await storage.saveConversations(ctx,this.history)}, historyWithPartialReplies() {return this.history},
      refreshDeleteNotice(){}, resetSelection(){}, closeDeleteNotice(){}, loadHistoryBodies:() => assert.fail('Loaded whole library'),
    })
    await page.confirmDeleteSessions()
    assert.equal(publications, fault === 'before' ? 0 : 1)
    const replay = replayStorage(fileIo)
    const after = await replay.storage.loadConversations(ctx,true)
    const expected = (fault === 'before' ? sessions : [keep]).map(row => row.id)
    assert.deepEqual(after.sessions.map(row => row.id), expected)
    assert.deepEqual(page.history.sessions.map(row => row.id), expected)
    assert.ok(fileIo.data.has(api.backupImagePath(ctx,shared)))
    assert.equal(fileIo.data.has(api.backupImagePath(ctx,owned)), fault === 'before' || fault === 'after')
    if (fault === 'after' || fault === 'cleanup') assert.match(notes[0], /removed/)
    else if (fault === 'before') assert.match(notes[0], /Unable to delete/)
    else assert.deepEqual(notes, [])
  }
})

test('global memory disable scans unopened bodies without loading the library and publishes once or rolls back', async () => {
  for (const fault of ['none','read','before','stale','after']) {
    const {api, fileIo, load} = sandbox()
    const ctx = context()
    const dir = ctx.filesDir + '/nuwa-native-history'
    const index = dir + '/index.json'
    const storage = new api.NativeChatStorage()
    const sessions = Array.from({length: 20}, (_,i) => {
      const row = conversation(api, 2, 'body ' + i)
      if (i !== 1) row.compactions = [oldSpan(row,1,1)]
      return row
    })
    await storage.saveConversations(ctx, {sessions,activeId:sessions[0].id})
    const history = await storage.loadConversations(ctx, true)
    history.sessions[0] = await storage.loadConversation(ctx,sessions[0].id,true)
    const original = new Map(fileIo.data)
    const notices = []
    let retry = 0, reads = 0, published = 0
    const page = pageMethods({...api, ...load('./NativeFileSystem')},
      ['totalActiveCompactionCount', 'disableAllCompactionsGlobally'])
    Object.assign(page, { storage, history, clearedMemoryCatalog:0, loaded:true, historySaveSequence:0,
      canModifyHistory:()=>true, host:()=>ctx, conversationCache:{confirm(){}}, historyWithPartialReplies:s=>s,
      trimConversationCache(){}, scheduleSearchIndexBackfill(){}, label:(zh,en)=>en, toast:text=>notices.push(text),
      scheduleHistorySaveRetry(){retry++}, loadHistoryBodies:()=>assert.fail('Bulk materialization'),
    })
    assert.equal(page.totalActiveCompactionCount(), -1)
    const read = fileIo.readText
    fileIo.readText = async path => {
      if (path.startsWith(dir + '/session-')) {
        reads++
        if (fault === 'read' && reads === 17) throw new Error('unreadable snapshot')
      }
      return read(path)
    }
    const rename = fileIo.rename
    fileIo.rename = async (from,to) => {
      if (to === index) {
        if (fault === 'before') throw new Error('publish failed')
        published++
      }
      return rename(from,to)
    }
    fileIo.fsync = async fd => {
      if (fault === 'after' && published && fd === dir) throw new Error('after rename')
      if (fault === 'stale' && fd === index + '.tmp') page.history = { ...history,activeId:null }
    }
    await page.disableAllCompactionsGlobally()
    const committed = fault === 'none' || fault === 'after'
    assert.equal(published, committed ? 1 : 0)
    assert.equal(reads, fault === 'read' ? 17 : 19)
    assert.equal(page.history.sessions.filter(row => row.unloaded).length, 19)
    assert.equal(retry,fault === 'after' ? 1 : 0)
    if (fault === 'none') {
      assert.equal(page.totalActiveCompactionCount(),0)
      assert.match(notices[0],/Restored 19/)
    } else if (fault === 'after') {
      assert.match(notices[0],/pending/)
    } else {
      assert.deepEqual(fileIo.data,original)
      assert.match(notices[0],/unchanged/)
    }
    assert.equal(notices.length,1)
    const replay = replayStorage(fileIo)
    const restored = await replay.storage.loadConversations(ctx,false)
    assert.equal(restored.sessions.length,20)
    assert.equal(restored.activeId,sessions[0].id)
    for (let i=0; i<20; i++) {
      const row = restored.sessions[i]
      assert.equal(row.messages[1].content,'body '+i)
      if (i!==1) assert.equal(!!row.compactions[0].disabled, committed)
    }
  }
})

test('fresh timestamps cannot authorize deletion of an original referenced by unopened history', async () => {
  const {api} = sandbox()
  const page = pageMethods(api, ['removeDraftOriginals'])
  const ctx = context()
  const recent = fixtureAttachment(randomUUID(), {createdAt: Date.now()})
  const fresh = fixtureAttachment(randomUUID())
  const shared = fixtureAttachment(randomUUID())
  const checked = fixtureAttachment(randomUUID())
  const stale = fixtureAttachment(randomUUID(), {createdAt: Date.now()})
  const items = [recent, fresh, shared, checked, stale]
  const removed = []
  Object.assign(page, {
    history: {sessions:[{unloaded:true}, {messages:[{files:[shared]}]}]},
    drafts: new Map(), draftFiles:[], attachments:{async remove(context, file){removed.push(file.id)}},
    storage: {searchCatalog: () => ({generation:8})},
    removedDraftFiles:new Map(items.map(file => [file.id,file])),
    newDraftFiles:new Set([fresh.id]), unreferencedByHistory:new Map([[shared.id,8],[checked.id,8],[stale.id,7]]),
  })
  await page.removeDraftOriginals(ctx,items)
  assert.deepEqual(removed,[fresh.id,checked.id])
  assert.equal(page.newDraftFiles.size,0)
  assert.equal(page.unreferencedByHistory.size,0)
})

if (process.env.NUWA_STUDIO_IMPORT_SIZE) {
  test('large studio import: remap and replay all links without changing their order or local membership', () => {
    const count = Number(process.env.NUWA_STUDIO_IMPORT_SIZE)
    const shape = process.env.NUWA_STUDIO_IMPORT_SHAPE || 'local'
    assert.ok(Number.isInteger(count) && count > 0 && count <= 270000)
    assert.ok(['local', 'single', 'twins', 'many'].includes(shape))
    const { api } = sandbox()
    const sessions = []
    const incoming = []
    const original = api.createEmptyStudioSnapshot()
    for (let i = 0; i < count; i++) {
      const id = 's' + i
      const origin = shape === 'local' ? id : shape === 'single' ? 'a' + i : shape === 'twins' ? 'a' + (i >> 1) : 'shared'
      sessions.push({ id, archiveSessionId: origin, createdAt: i })
      incoming.push(studioLink(origin, origin, i))
      if (shape === 'local') original.bindings.push(studioLink(id))
    }
    const payload = studioPackage(incoming)
    const run = (snapshot, local) => {
      const began = performance.now()
      const result = api.importStudioPayloadIntoSnapshot(snapshot, payload, undefined, sessions)
      const elapsed = +(performance.now() - began).toFixed(3)
      assert.equal(result.bindings.length, count)
      for (let i = 0; i < count; i++) {
        const row = result.bindings[i]
        assert.equal(row.sessionId, sessions[i].id)
        if (local) assert.equal(row, original.bindings[i])
        else {
          assert.equal(row.sourceSessionId, sessions[i].archiveSessionId)
          assert.equal(row.sessionCreatedAt, i)
        }
        if (snapshot.bindings.length) assert.equal(row, snapshot.bindings[i])
      }
      return { result, elapsed }
    }
    const first = run(api.createEmptyStudioSnapshot(), false)
    const replay = run(first.result, false)
    const collisions = shape === 'local' ? run(original, true) : undefined
    console.log(JSON.stringify({ shape, count, firstMs: first.elapsed, replayMs: replay.elapsed,
      collisionMs: collisions?.elapsed, heapMiB: Math.round(process.memoryUsage().heapUsed / MiB),
      highWaterKiB: process.resourceUsage().maxRSS }))
  })
}

if (process.env.NUWA_BINDING_SIZE === '300000') {
  test('large studio: preserved membership, search ordering and lookup cost at 270k bindings', async () => {
    const { api, fileIo, load } = sandbox()
    const ctx = context()
    const store = new api.NativeCharacterStudioStorage()
    let snapshot = await store.load(ctx)
    const count = 300000
    const bound = 270000
    const characters = 240
    const projects = 180
    const longProject = 135000
    const time = 1734105600000
    const sessions = Array.from({ length: count }, (_, i) => ({
      id: 'd-' + i, title: '文档' + i + (i === characters + longProject - 1 ? '-TargetChapter' : ''),
      createdAt: time + i, updatedAt: time + i, unloaded: true, rootMessageId: 'q-' + i, messages: [],
    }))
    for (let i = 0; i < characters; i++) {
      snapshot.characters.push({ id: 'c' + i, name: '角色' + i, aliases: [], avatarPreset: 'ink_sword', personality: '',
        persona: '观察员', openingGreeting: '', memories: [], createdAt: time + i, updatedAt: time + i })
    }
    for (let i = 0; i < projects; i++) {
      snapshot.creationGroups.push({ id: 'p' + i, name: '分卷' + i, description: '', characterIds: [],
        createdAt: time + i, updatedAt: time + i })
    }
    const group = i => i < characters + longProject ? 'p0' : 'p' + (1 + (i - characters - longProject) % (projects - 1))
    for (let i = 0; i < bound; i++) {
      snapshot.bindings.push(i < characters
        ? { sessionId: sessions[i].id, characterId: 'c' + i, mode: 'character_chat', createdAt: time + i }
        : { sessionId: sessions[i].id, groupId: group(i), mode: 'creation_session', createdAt: time + i })
    }
    const result = { count, bound, characters, projects, longProject }
    const sample = async (name, run) => {
      const begin = performance.now()
      const answer = await run()
      result[name + 'Ms'] = Math.round((performance.now() - begin) * 1000) / 1000
      return answer
    }
    await sample('save', () => store.save(ctx, snapshot))
    snapshot = undefined
    result.bytes = fileIo.data.get(ctx.filesDir + '/nuwa-character-studio/studio-state.json').byteLength
    snapshot = await sample('read', () => store.load(ctx))
    assert.equal(snapshot.bindings.length, bound)
    const mapped = await sample('resolve', () => api.resolveStudioBindings(snapshot, sessions))
    assert.equal(mapped === snapshot, true)
    const methods = { ...api, ...load('./NativeSidebarDirectory'), ...load('./NativeSidebarHistory') }
    const page = pageMethods(methods, ['refreshSidebarHistory', 'projectSessions', 'filteredSidebarProjects',
      'projectWindowPage', 'shiftProjectWindow', 'visibleSidebarProjects', 'projectChapters', 'openProjectChapter',
      'chapterPageSize', 'visibleProjectChapters',
      'filteredSidebarCharacters', 'isProjectExpanded', 'bindingForSession', 'activeBinding', 'activeCreationGroup',
      'activeCharacter', 'characterById', 'projectById'])
    Object.assign(page, {
      history: { sessions, activeId: 'd-' + (bound - 1) }, studioSnapshot: snapshot, sidebarQuery: '',
      sidebarSearchHits: new Map(), expandedProjectIds: [], refreshSidebarGroups() {}, projectPages: new Map(),
    })
    await sample('partition', () => page.refreshSidebarHistory())
    const inspect = () => {
      assert.equal(page.sidebarSessions.length, count - bound)
      assert.equal(page.sidebarProjects.size, projects)
      assert.equal(page.sidebarProjectChats.length, bound - characters)
      assert.equal(page.projectSessions('p0').length, longProject)
      const seen = new Uint8Array(count)
      for (const [groupId, rows] of page.sidebarProjects) {
        let last = -1
        for (const row of rows) {
          const i = Number(row.id.slice(2))
          assert.ok(i > last && i >= characters && i < bound)
          assert.equal(groupId, group(i))
          assert.equal(seen[i]++, 0)
          last = i
        }
      }
      for (let i = 0; i < page.sidebarSessions.length; i++) {
        assert.equal(page.sidebarSessions[i].id, sessions[bound + i].id)
        assert.equal(seen[bound + i]++, 0)
      }
      for (let i = 0; i < count; i++) assert.equal(seen[i], i < characters ? 0 : 1)
      for (let i = 0; i < page.sidebarProjectChats.length; i++) {
        assert.equal(page.sidebarProjectChats[i].id, sessions[i + characters].id)
      }
    }
    inspect()
    const plain = await sample('groupPlain', () => methods.groupLargeSidebar(page.sidebarSessions, () => false))
    assert.equal(plain.flatMap(g => g.sessions).length, count - bound)
    const groups = methods.sidebarSearchGroups(plain, page.sidebarProjectChats)
    assert.equal(groups.at(-1).sessions.length, bound - characters)
    assert.equal(groups.reduce((size, g) => size + g.sessions.length, 0), count - characters)
    const project = group(bound - 1)
    await sample('activeLookup256', () => {
      for (let i = 0; i < 256; i++) assert.equal(page.activeCreationGroup().id, project)
    })
    page.history.activeId = 'd-299999'
    await sample('plainLookup256', () => {
      for (let i = 0; i < 256; i++) assert.equal(page.activeBinding(), undefined)
    })
    await sample('sameRefresh3', () => {
      for (let i = 0; i < 3; i++) page.refreshSidebarHistory()
    })
    inspect()
    const match = async (query, hits = new Map()) => {
      page.sidebarQuery = query
      page.sidebarSearchHits = hits
      page.sidebarProjectMatches = await methods.matchSidebarProjects(snapshot.creationGroups,
        page.sidebarProjects, query, hits, () => false, async () => {})
      return page.filteredSidebarProjects()
    }
    const visibleChapters = () => page.visibleSidebarProjects().filter(g => page.isProjectExpanded(g.id))
      .reduce((total, g) => total + page.visibleProjectChapters(g.id).length, 0)
    const matches = await sample('rare', () => match('targetchapter'))
    assert.deepEqual(matches.map(g => g.id), ['p0'])
    result.rareExpandedRows = visibleChapters()
    assert.equal(result.rareExpandedRows, 1)
    assert.equal(page.visibleProjectChapters('p0')[0].id, 'd-' + (characters + longProject - 1))
    await sample('negative3', async () => {
      await match('absentmarker')
      for (let i = 0; i < 3; i++) assert.equal(page.filteredSidebarProjects().length, 0)
    })
    const target = 'd-' + (bound - 1)
    await match('absentmarker', new Map([[target, { messageId: 'answer' }]]))
    assert.deepEqual(page.filteredSidebarProjects().map(g => g.id), [project])
    assert.deepEqual(page.visibleProjectChapters(project).map(s => s.id), [target])
    let clicked
    page.activate = (id, message) => { clicked = [id, message] }
    page.openProjectChapter(target)
    assert.deepEqual(clicked, [target, 'answer'])
    const broad = await sample('broad', () => match('文档'))
    assert.equal(broad.length, projects)
    result.broadExpandedRows = visibleChapters()
    assert.equal(result.broadExpandedRows, 24 * 12)
    result.broadTotal = broad.reduce((total, g) => total + page.projectChapters(g.id).length, 0)
    assert.equal(result.broadTotal, bound - characters)
    const shown = new Uint8Array(count)
    for (let offset = 0; offset < broad.length; offset += methods.SIDEBAR_PROJECT_PAGE) {
      const groups = page.visibleSidebarProjects()
      assert.deepEqual(groups, broad.slice(offset, offset + methods.SIDEBAR_PROJECT_PAGE))
      for (const { id } of groups) {
        const all = page.projectChapters(id)
        assert.deepEqual(all, page.projectSessions(id))
        for (let row = 0; row < all.length; row += methods.SIDEBAR_CHAPTER_PAGE) {
          const rows = page.visibleProjectChapters(id)
          assert.deepEqual(rows, all.slice(row, row + methods.SIDEBAR_CHAPTER_PAGE))
          for (const item of rows) assert.equal(shown[Number(item.id.slice(2))]++, 0)
          page.shiftProjectWindow(id, all.length, methods.SIDEBAR_CHAPTER_PAGE, 1)
        }
      }
      page.shiftProjectWindow('', broad.length, methods.SIDEBAR_PROJECT_PAGE, 1)
    }
    for (let i = 0; i < count; i++) assert.equal(shown[i], Number(i >= characters && i < bound))
    page.sidebarQuery = ''
    page.sidebarProjectMatches = null
    const revised = sessions.slice()
    revised[bound - 1] = { ...revised[bound - 1], title: 'Edited chapter' }
    page.history.sessions = revised
    await sample('editRefresh', () => page.refreshSidebarHistory())
    assert.ok(page.projectSessions(project).includes(revised[bound - 1]))
    assert.ok(!page.projectSessions(project).includes(sessions[bound - 1]))
    page.studioSnapshot = { ...snapshot, bindings: snapshot.bindings.slice(0, -1) }
    await sample('removeRefresh', () => page.refreshSidebarHistory())
    assert.equal(page.bindingForSession(sessions[bound - 1].id), undefined)
    assert.equal(page.sidebarSessions.length, count - bound + 1)
    assert.equal(page.sidebarProjectChats.length, bound - characters - 1)
    result.rssKiB = Math.round(process.memoryUsage().rss / 1024)
    result.highWaterKiB = process.resourceUsage().maxRSS
    console.log(JSON.stringify(result))
  })
}
