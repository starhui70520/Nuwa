'use strict'

// Run with Node 22+ and the ArkTS TypeScript distribution from the Harmony SDK.
// Production code runs in memory. No network sockets, device storage or credentials are used.
const assert = require('node:assert/strict')
const { test } = require('node:test')
const { readFileSync } = require('node:fs')
const { join, basename, dirname } = require('node:path')
const { createHash, randomUUID } = require('node:crypto')
const ts = require(process.env.ARK_TYPESCRIPT || join(process.env.DEVECO_SDK_HOME,
  'default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'))
const ets = join(__dirname, '../entry/src/main/ets')
const native = join(ets, 'native')
const MiB = 1024 * 1024
const context = () => ({ filesDir: '/sandbox/' + randomUUID() })
const buffer = value => new TextEncoder().encode(value).buffer
const noEntry = () => Object.assign(new Error('missing'), { code: 13900002 })

function memoryStorage() {
  const data = new Map()
  const dirs = new Set()
  const io = {
    data, dirs, OpenMode: { READ_ONLY: 0, WRITE_ONLY: 1, CREATE: 2, TRUNC: 4, DIR: 8 },
    mkdir: async path => { dirs.add(path) },
    openSync(path, flags) {
      if (flags & 8) return { fd: path }
      if (flags & 2) {
        assert.ok(dirs.has(dirname(path).replaceAll('\\', '/')), 'mkdir must complete before open')
        data.set(path, Buffer.alloc(0))
      }
      if (!data.has(path)) throw noEntry()
      return { fd: path, name: basename(path) }
    },
    statSync(path) {
      if (!data.has(path)) throw noEntry()
      return { size: data.get(path).length, isFile: () => true }
    },
    readSync(fd, output) { return data.get(fd).copy(Buffer.from(output)) },
    writeSync(fd, input) {
      const bytes = Buffer.from(input)
      data.set(fd, Buffer.concat([data.get(fd), bytes]))
      return bytes.length
    },
    closeSync() {},
    fsyncSync() {},
    renameSync(from, to) { data.set(to, data.get(from)); data.delete(from) },
    async unlink(file) { data.delete(file) },
    async readText(file) { if (!data.has(file)) throw noEntry(); return data.get(file).toString('utf8') },
    async listFile(dir) { return [...data.keys()].filter(file => file.startsWith(dir + '/')).map(file => basename(file)) },
  }
  for (const fn of ['open', 'read', 'write', 'close', 'fsync', 'rename', 'stat']) {
    io[fn] = async (...args) => io[fn + 'Sync'](...args)
  }
  return io
}

const util = {
  TextEncoder: class { encodeInto(s) { return new TextEncoder().encode(s) } },
  TextDecoder: { create(encoding, options) {
    const decoder = new TextDecoder(encoding, options)
    return { decodeToString: (bytes, opt) => decoder.decode(bytes, opt) }
  } },
  generateRandomUUID: () => randomUUID(),
  Base64Helper: class {
    encodeToStringSync(bytes) { return Buffer.from(bytes).toString('base64') }
    decodeSync(text) { return new Uint8Array(Buffer.from(text, 'base64')) }
  },
}
const cryptoFramework = { createMd() {
  const hash = createHash('sha256')
  return { updateSync: ({ data }) => hash.update(data), digestSync: () => ({ data: hash.digest() }) }
} }

function transpile(source, name) {
  const compiled = ts.transpileModule(source, {
    fileName: name + '.ts', reportDiagnostics: true,
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
  })
  assert.deepEqual((compiled.diagnostics ?? []).map(d => ts.flattenDiagnosticMessageText(d.messageText, '\n')), [])
  return compiled.outputText
}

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

const moduleFactories = new Map()
function sandbox() {
  const fileIo = memoryStorage()
  const logs = []
  const http = { createHttp: () => assert.fail('Unexpected HTTP request'), RequestMethod: { POST: 'POST' } }
  const kits = {
    '@kit.ArkTS': { util, url: { URL: { parseURL: value => new URL(value) } } },
    '@kit.CoreFileKit': { fileIo }, '@kit.CryptoArchitectureKit': { cryptoFramework },
    '@kit.NetworkKit': { http }, '@kit.BasicServicesKit': { BusinessError: Error },
    '@kit.ImageKit': { image: {} }, '@kit.ArkData': {}, '@kit.AbilityKit': {},
    './NativeFeedbackService': { recordNativeFeedbackLog: async (...args) => { logs.push(args.slice(1)) } },
    './NativeDevicePerf': { isHarmonyLowPerfDevice: () => false, yieldNativeTurn: async () => {} },
    './NativeAvifPreview': { NATIVE_AVIF_PREVIEW_SUFFIX: '.preview', writeNativeAvifPreview: async () => {} },
    './NativeToolTimeline': {}, './NativeChatSources': {}, './NativeReadLinks': {}, './NativeBackupZip': {},
  }
  const load = spec => {
    if (kits[spec]) return kits[spec]
    assert.match(spec, /^\.\/Native\w+$/)
    const exports = {}
    kits[spec] = exports
    if (!moduleFactories.has(spec)) {
      const source = readFileSync(join(native, spec + '.ets'), 'utf8')
      moduleFactories.set(spec, new Function('exports', 'require', transpile(source, basename(spec))))
    }
    moduleFactories.get(spec)(exports, load)
    return exports
  }
  const api = {}
  for (const name of ['NativeRequestUsage', 'NativeConversation', 'NativeBackupFiles', 'NativeChatStorage', 'NativeChatBackup', 'NativeDraftStorage',
    'NativeChatClient', 'NativeChatAttachments', 'NativeCharacterStudio', 'NativeCharacterStudioStorage',
    'NativeContextCompaction', 'NativeFeedbackService']) Object.assign(api, load('./' + name))
  return { api, fileIo, http, logs, load }
}

const pageFile = join(ets, 'pages/NativeChat.ets')
const pageSource = ts.createSourceFile(pageFile, readFileSync(pageFile, 'utf8'), ts.ScriptTarget.Latest, true, ts.ScriptKind.ETS)
// Declarative ArkUI builders require hvigor. Validate each selected non-UI method separately below.
const pageStruct = pageSource.statements.find(item => item.name?.getText(pageSource) === 'NativeChat')
function pageMethods(api, names) {
  const methods = names.map(name => {
    const method = pageStruct.members.find(m => ts.isMethodDeclaration(m) && m.name?.getText(pageSource) === name)
    assert.ok(method, 'Missing method ' + name)
    return method.getText(pageSource)
  })
  const js = transpile('class Page {\n' + methods.join('\n') + '\n}', 'NativeChatMethods')
  const Page = new Function(...Object.keys(api), js + '\nreturn Page')(...Object.values(api))
  return new Page()
}

function conversation(api, count, answer = '城门已开启。'.repeat(60)) {
  const session = api.createConversation(1700000000000)
  for (let i = 0; i < count; i++) {
    const q = api.createConversationMessage('user', '问' + i, '', session.createdAt + i * 2)
    const a = api.createConversationMessage('assistant', answer, '', session.createdAt + i * 2 + 1, 'done')
    const last = session.messages.at(-1)
    if (last) last.selectedChildId = q.id
    else session.rootMessageId = q.id
    q.parentId = last?.id ?? null
    q.selectedChildId = a.id
    a.parentId = q.id
    session.messages.push(q, a)
  }
  return session
}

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

function studioSnapshot(api, chat) {
  const now = chat.createdAt
  let snapshot = api.upsertCharacterInSnapshot(api.createEmptyStudioSnapshot(), {
    id: 'character', name: '旅者', aliases: [], avatarPreset: 'ink_sword', personality: '',
    persona: '观察员', openingGreeting: '', memories: [], createdAt: now, updatedAt: now,
  })
  snapshot.bindings.push({ sessionId: chat.id, mode: 'character_chat', characterId: 'character', createdAt: now })
  for (let i = 1; i <= 16; i++) {
    snapshot = api.upsertMemoryInSnapshot(snapshot, {
      id: 'm' + i, characterId: 'character', category: '状态', slotKey: 'slot' + i, content: 'value_' + i,
      keywords: [], isPinned: false, createdAt: now + i, updatedAt: now + i, sourceSessionId: chat.id,
    })
  }
  return snapshot
}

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

const config = { baseUrl: 'https://api.rankai.rankchord.com/v1', model: 'fixture', apiKey: 'simulated', protocol: 'openai' }
const event = value => 'data: ' + (typeof value === 'string' ? value : JSON.stringify(value)) + '\r\n\r\n'
const fragment = (text, finish, input = 0) => event({ choices: [{ delta: { content: text }, finish_reason: finish }],
  usage: input ? { prompt_tokens: input, completion_tokens: 5, prompt_cache_hit_tokens: 3 } : undefined })
const finished = (text, input = 0) => fragment(text, 'stop', input) + event('[DONE]')
const later = () => new Promise(resolve => setImmediate(resolve))
const prompt = [{ role: 'user', content: 'fixture' }]

// The real request serializer and SSE reader use simulated in-memory responses.
function fakeResponses(http, responses) {
  const requests = []
  http.createHttp = () => {
    const callbacks = {}
    return {
      on(key, callback) { callbacks[key] = callback },
      destroy() { this.destroyed = true },
      async requestInStream(url, options) {
        this.body = JSON.parse(options.extraData)
        requests.push(this)
        assert.ok(responses.length, 'Unexpected replay')
        const response = responses.shift()
        const status = response?.status ?? 200
        callbacks.headersReceive({ 'Status-Line': 'HTTP/2 ' + status, 'Content-Type': 'text/event-stream; charset=UTF-8' })
        for (const chunk of (Array.isArray(response) ? response : [response])) {
          const bytes = typeof chunk === 'function' ? await chunk(this) : chunk
          if (typeof bytes === 'string') {
            const encoded = buffer(bytes)
            callbacks.dataReceive(encoded.slice(0, 11))
            callbacks.dataReceive(encoded.slice(11, -1))
            callbacks.dataReceive(encoded.slice(-1))
          } else if (bytes?.body) callbacks.dataReceive(buffer(bytes.body))
        }
        return status
      },
    }
  }
  return requests
}

function fixtureAttachment(id, options = {}) {
  return { id, name: 'reference.txt', size: 128, isImage: false, mimeType: 'text/plain', purpose: 'user_data',
    createdAt: 1700000000000, local: true, serverBinding: 'binding', serverId: 'remote-' + id, ...options }
}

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

test('aborting compaction wakes pending reads, retry delays and live HTTP immediately', async () => {
  const { api, http } = sandbox()
  const session = conversation(api, 20)
  const [target] = api.selectBatchNativeCompactionTargets(session)
  target.rounds[0].question.files = [fixtureAttachment('doc')]
  for (const stage of ['read', 'live', 'retry']) {
    const pending = () => new Promise(() => {})
    const requests = fakeResponses(http, [stage === 'live' ? pending : { status: 429, body: '{}' }])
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

function turn(env, files, extra = {}) {
  const { api } = env
  const session = conversation(api, 1)
  const [question, message] = session.messages
  question.content = '本轮问题'
  question.files = files
  Object.assign(message, { content: '', status: 'pending' })
  const reply = { message, sessionId: session.id, stopped: false, client: new api.NativeChatClient(),
    attachmentBinding: 'binding', uploadingIds: [] }
  class Collector { apply() { return false } }
  const page = pageMethods({ ...api, util, RANKAI_BASE_URL: config.baseUrl, RANKAI_MODEL: config.model,
    NativeChatSources: Collector, NativeToolTimeline: Collector,
    NativeReadLinkCollector: Collector, isOfficialNativeReadLinkRoute: () => false, hydrateImportedAttachment: env.hydrate ?? (async () => undefined),
  }, [
    'runCreationDirectorTurn', 'prepareReplyAttachmentMap', 'prepareOpenAIInlineFallbacks', 'prepareOpenAIReplyFiles',
    'prepareReplyFiles', 'prepareReplyFile', 'updatePreparedAttachment', 'prepareRequestMessages', 'buildPreparedMessages',
    'collectActiveHistoryFiles', 'attachmentRequestError', 'attachmentValidationMessage', 'applyReplyOutcome', 'stopReply',
    'requestReply', 'invalidateReplyFiles', 'restoreFailedAttachmentDraft', 'restoreDraft', 'canContinue',
    'receive', 'streamMessage', 'uploadDraftFile', 'replaceDraftFile', 'draftItems', 'updateDraftItems',
    'completedStudioHistory', 'extractCharacterMemoriesFromSession', 'executeCompaction', 'syncActiveCompactionProgress', 'compactionFailureLabel',
  ])
  const calls = []
  const notices = []
  const group = { id: 'project', name: '试验', description: '', characterIds: ['character'] }
  Object.assign(page, {
    attachments: { readInlineText: async () => null, encodeBinaryDataUrl: async () => null, encodeImageDataUrl: async () => null,
      upload: async () => { throw new Error('Unavailable') }, readTextForCompaction: async () => null },
    settings: { attachmentBinding: 'binding' }, studioSnapshot: studioSnapshot(api, session),
    studioActiveTurnPrefix: new Map(), liveInvocations: [], deletingSessionIds: new Set(), memoryExtractions: new Map(),
    sessionsRequiring1M: new Set(), nextCompactionBatch: new Map(), compactionRunners: new Map(), compactionProgress: new Map(),
    history: { sessions: [session], activeId: session.id }, session() { return this.history.sessions[0] },
    reply() { return reply }, activeBinding: () => ({ mode: 'creation_session' }), messages() { return api.visibleMessages(this.session()) },
    requestConfig: () => ({ ...config }), compactionRequestConfig: () => ({ ...config }), activeRankAISecret: () => '',
    characterById() { return this.studioSnapshot.characters[0] }, projectCast() { return this.studioSnapshot.characters },
    label: zh => zh, toast: message => notices.push(message), paintLiveReplies() {}, scheduleStreamCheckpoint() {},
    host: context, save() {}, loadRejectedHistoryImages: async () => {}, historyImageRejections: () => new Set(),
    waitForFileRetry: async () => {}, upsertInvocationRecord: async record => { calls.push(record); return true },
    saveStudioSnapshot: async function (update) {
      const saved = update(this.studioSnapshot)
      if (saved) this.studioSnapshot = saved
      return !!saved
    },
    drafts: new Map(), draftFiles: [], draft: '', scheduleDraftSave() {}, draftUploadAttempts: new Map(),
    replies: [reply], cancelStreamCheckpoint() {}, syncReplyKeepAlive() {}, queueBalanceRefresh() {}, bindingForSession: () => null,
    ...extra,
  })
  const director = (base = config) => page.runCreationDirectorTurn(context(), { ...base }, session, reply, group)
  const ordinary = (base = config) => page.requestReply(context(), { ...base }, session, reply)
  return { page, session, question, reply, calls, notices, director, ordinary }
}

const invoke = '<call_character name="旅者"><knowledge>已到城门</knowledge><prompt>打算做什么</prompt></call_character>'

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
  const { page, session, reply } = turn(env, [])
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
  const { page } = turn(env, [])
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
  const { page, session, reply } = turn(env, [])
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
    'projectSessions', 'filteredSidebarProjects'])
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
  later.progress(current)
  later.resolve(current)
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(page.sidebarSearching, false)
  assert.deepEqual(page.filteredSidebarProjects().map(g => g.id), ['p'])
  const stale = new Map([['s3', hit('s3')]])
  earlier.progress(stale)
  earlier.resolve(stale)
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(page.sidebarRows.filter(r => r.session).map(r => r.session.id), ['s1'])
  assert.deepEqual(page.filteredSidebarProjects().map(g => g.id), ['p'])
  page.changeSidebarQuery('')
  assert.equal(page.sidebarSearchHits.size, 0)
  assert.deepEqual(page.sidebarRows.filter(r => r.session).map(r => r.session.id), ['s3', 's1'])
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
    const originalRead = fileIo.readText
    let reads = 0
    fileIo.readText = path => {
      assert.equal(path, file)
      reads++
      return originalRead(path)
    }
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
  })
}
