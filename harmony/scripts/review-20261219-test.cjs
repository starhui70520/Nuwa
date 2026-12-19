'use strict'

/**
 * 模块职责：2026-12-19 HarmonyOS NEXT 复审 7 项修复（FIX-01 至 FIX-07）专项离线回归测试套件。
 * 覆盖内容：
 * - FIX-01：全量/新项目导入遇重复角色 ID 立即抛错不死循环，移除 `characterRemap`/`groupRemap` 死循环条件；
 * - FIX-02：`verbatimRuleDocCache` 按会话、附件标识与内容版本隔离（含内联字节、blobId/crc、本地 size+mtime、无可靠版本跳过复用与主动失效）；
 * - FIX-03：原地重生成在首段前、流式半截落盘与提交后重启三个时间点的持久化一致性与摘要失效提交；
 * - FIX-04：`readLargeIndex` 对 2~8 MiB 非规范 JSON/UTF-8 错误安全回退 `readText`（保留 I/O 与校验和错误），且顺序分块读统一不传 `offset`；
 * - FIX-05：携带角色卡的全量导入丢弃未命中 `characterRemap` 的 `sourceId`，防止越权绑定本地无关角色；
 * - FIX-06：群像重试旧调用记录为 `0` 与 `> 0` 时失败/拒答回滚均精确恢复原调用记录数；
 * - FIX-07：等价世界书重复导入跳过覆写，完整保留本地 `createdAt`、`updatedAt` 与同优先级排序。
 */
const test = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { randomUUID } = require('node:crypto')
const { sandbox, conversation, context, pageMethods, ets } = require('./native-test-runtime.cjs')
const { fixtureAttachment, config } = require('./native-test-turn.cjs')

function makeCard(id, name, extra = {}) {
  return {
    id,
    name,
    aliases: [],
    avatarPreset: 'ink_sword',
    personality: '沉稳',
    persona: '剑客设定',
    openingGreeting: '你好',
    memories: [],
    createdAt: 1000,
    updatedAt: 1000,
    ...extra,
  }
}

function makeArchiveSession(api, sessionId, fileId, label, options = {}) {
  const row = conversation(api, 3)
  row.id = sessionId
  const text = label.repeat(100)
  const file = fixtureAttachment(fileId, {
    name: options.name ?? 'card.txt',
    isImage: false,
    mimeType: 'text/plain',
    size: Buffer.byteLength(text),
    local: false,
    archiveId: options.archiveId,
  })
  row.messages[0].files = [file]
  row.compactions = [{
    id: 'span-' + sessionId,
    startMessageId: row.messages[0].id,
    endMessageId: row.messages[1].id,
    coveredRounds: 1,
    originalTokensEstimate: 1000,
    summaryTokensEstimate: 20,
    title: '记忆',
    summary: '已整理内容',
    createdAt: 1,
    updatedAt: 2,
    source: 'manual',
    docTypes: { [file.id]: 'rule_or_persona' },
  }]
  const exportPath = options.exportPath ?? ('files/' + sessionId + '/card.txt')
  const imageEntry = options.blobId
    ? { path: exportPath, size: file.size, blobId: options.blobId, crc: options.crc }
    : { path: exportPath, size: file.size, bytes: Buffer.from(text).toString('base64'), crc: options.crc }
  row.archiveJson = JSON.stringify({
    session: {
      id: row.id,
      messages: [{
        id: row.messages[0].id,
        fragments: [{
          type: 'FILE',
          files: [{
            id: file.archiveId ?? file.id,
            file_name: file.name,
            file_size: file.size,
            is_image: false,
            export_path: exportPath,
          }],
        }],
      }],
    },
    images: [imageEntry],
  })
  return { row, file, text }
}

test('FIX-01: importStudioPayloadIntoSnapshot throws immediately on duplicate character IDs instead of looping forever', () => {
  const { api } = sandbox()
  const base = api.createEmptyStudioSnapshot()
  const dupIdentical = {
    sourceFormat: 'nuwa_full_backup',
    characters: [makeCard('dup-id', '甲角色'), makeCard('dup-id', '甲角色')],
    groups: [],
    worldbook: [],
  }
  assert.throws(
    () => api.importStudioPayloadIntoSnapshot(base, dupIdentical),
    /项目包包含重复角色标识/,
  )
  const dupDifferent = {
    sourceFormat: 'nuwa_full_backup',
    characters: [makeCard('dup-id', '甲角色'), makeCard('dup-id', '乙角色', { persona: '另一人设' })],
    groups: [],
    worldbook: [],
  }
  assert.throws(
    () => api.importStudioPayloadIntoSnapshot(base, dupDifferent),
    /项目包包含重复角色标识/,
  )
  // Duplicate group IDs in payload.groups also terminate cleanly without hanging.
  const dupGroups = {
    sourceFormat: 'nuwa_full_backup',
    characters: [makeCard('c1', '角色一')],
    groups: [
      { id: 'g-dup', name: '项目一', description: '', characterIds: ['c1'], createdAt: 1, updatedAt: 1 },
      { id: 'g-dup', name: '项目一副本', description: '不同', characterIds: ['c1'], createdAt: 2, updatedAt: 2 },
    ],
    worldbook: [],
  }
  const imported = api.importStudioPayloadIntoSnapshot(base, dupGroups)
  assert.equal(imported.creationGroups.length, 1)
  assert.equal(imported.creationGroups[0].id, 'g-dup')
})

test('FIX-02: verbatimRuleDocCache isolates by session + attachment + content version across forward, reverse, replace, local mtime, unversioned and invalidation paths', async () => {
  const env = sandbox({ './NativeReadLinks': undefined, './NativeToolTimeline': undefined, './NativeChatSources': undefined })
  const { api } = env
  const ctx = context()
  const sharedFileId = '21111111-aaaa-4aaa-9aaa-111111111111'
  api.clearNativeCompactionDocTextCache()

  const a = makeArchiveSession(api, 'session-A', sharedFileId, 'A')
  const b = makeArchiveSession(api, 'session-B', sharedFileId, 'B')
  const readLog = []

  // Forward order: prime A -> project A -> prime B -> project B
  await api.primeNativeCompactionRuleDocCache(a.row, async (f) => {
    readLog.push('A')
    return api.readImportedCompactionDocumentResult(ctx, a.row, f, 16000)
  })
  const wireA1 = JSON.stringify(api.projectNativeContextItems(a.row))
  assert.equal(wireA1.includes(a.text), true)
  assert.equal(wireA1.includes(b.text), false)

  // Before priming B, B must NOT bleed A's cached text!
  const wireBBeforePrime = JSON.stringify(api.projectNativeContextItems(b.row))
  assert.equal(wireBBeforePrime.includes(a.text), false)
  assert.equal(wireBBeforePrime.includes(b.text), false)

  await api.primeNativeCompactionRuleDocCache(b.row, async (f) => {
    readLog.push('B')
    return api.readImportedCompactionDocumentResult(ctx, b.row, f, 16000)
  })
  const wireB1 = JSON.stringify(api.projectNativeContextItems(b.row))
  assert.equal(wireB1.includes(b.text), true)
  assert.equal(wireB1.includes(a.text), false)
  assert.deepEqual(readLog, ['A', 'B'])

  // Reverse order projection + handoff + stats must remain isolated!
  const wireAReverse = JSON.stringify(api.projectNativeContextItems(a.row))
  assert.equal(wireAReverse.includes(a.text), true)
  assert.equal(wireAReverse.includes(b.text), false)
  const handoffA = api.buildNativeSessionHandoffText(a.row)
  const handoffB = api.buildNativeSessionHandoffText(b.row)
  assert.equal(handoffA.includes(a.text) && !handoffA.includes(b.text), true)
  assert.equal(handoffB.includes(b.text) && !handoffB.includes(a.text), true)
  const statsA = api.inspectNativeContextStats(a.row)
  const statsB = api.inspectNativeContextStats(b.row)
  assert.ok(statsA.estimatedProjectedTokens > 0 && statsB.estimatedProjectedTokens > 0)

  // Re-priming unchanged archive hits reliable inline version cache (no duplicate read).
  await api.primeNativeCompactionRuleDocCache(a.row, async (f) => {
    readLog.push('A-again')
    return api.readImportedCompactionDocumentResult(ctx, a.row, f, 16000)
  })
  assert.deepEqual(readLog, ['A', 'B'])

  // Same-session replacement: exact same session.id, file.id, name, size, export_path, only bytes replaced A -> C!
  const cText = 'C'.repeat(100)
  const parsedA = JSON.parse(a.row.archiveJson)
  parsedA.images[0].bytes = Buffer.from(cText).toString('base64')
  a.row.archiveJson = JSON.stringify(parsedA)
  // Even BEFORE re-priming, old cached text A must NOT be served for replaced archiveJson!
  assert.equal(JSON.stringify(api.projectNativeContextItems(a.row)).includes(a.text), false)
  await api.primeNativeCompactionRuleDocCache(a.row, async (f) => {
    readLog.push('A-replaced')
    return api.readImportedCompactionDocumentResult(ctx, a.row, f, 16000)
  })
  assert.deepEqual(readLog, ['A', 'B', 'A-replaced'])
  const wireAC = JSON.stringify(api.projectNativeContextItems(a.row))
  assert.equal(wireAC.includes(cText), true)
  assert.equal(wireAC.includes(a.text), false)
  // B is completely unaffected!
  assert.equal(JSON.stringify(api.projectNativeContextItems(b.row)).includes(b.text), true)

  // Explicit per-session invalidation purges A without disturbing B.
  api.invalidateNativeCompactionDocTextCache(a.row.id)
  assert.equal(JSON.stringify(api.projectNativeContextItems(a.row)).includes(cText), false)
  assert.equal(JSON.stringify(api.projectNativeContextItems(b.row)).includes(b.text), true)

  // Local attachment with size+mtime version: reuses when mtime unchanged, re-reads when mtime changes, skips reuse if no mtime.
  const attachments = new api.NativeChatAttachments()
  const localRow = conversation(api, 3)
  localRow.id = 'session-local'
  const localV1 = 'L'.repeat(100)
  const localV2 = 'M'.repeat(100)
  const localFile = fixtureAttachment(randomUUID(), {
    name: 'local-rule.txt', isImage: false, mimeType: 'text/plain', size: 100, local: true,
  })
  localRow.messages[0].files = [localFile]
  localRow.compactions = [{
    id: 'span-local', startMessageId: localRow.messages[0].id, endMessageId: localRow.messages[1].id,
    coveredRounds: 1, originalTokensEstimate: 1000, summaryTokensEstimate: 20, title: '记忆', summary: '内容',
    createdAt: 1, updatedAt: 2, source: 'manual', docTypes: { [localFile.id]: 'rule_or_persona' },
  }]
  const localPath = attachments.originalPath(ctx, localFile)
  env.fileIo.data.set(localPath, Buffer.from(localV1))
  let currentMtime = 1000
  const baseStatSync = env.fileIo.statSync
  env.fileIo.statSync = (p) => {
    const st = baseStatSync(p)
    return p === localPath && currentMtime !== undefined ? { ...st, mtime: currentMtime } : st
  }
  env.fileIo.stat = async (p) => env.fileIo.statSync(p)
  let localReads = 0
  const localReader = (f) => {
    localReads++
    return attachments.readTextForCompactionDetailed(ctx, f, api.MAX_COMPACTION_DOC_SOURCE_CHARS)
  }
  const localVersion = (f) => attachments.localAttachmentContentVersion(ctx, f)

  await api.primeNativeCompactionRuleDocCache(localRow, localReader, undefined, [], localVersion)
  assert.equal(localReads, 1)
  assert.equal(JSON.stringify(api.projectNativeContextItems(localRow)).includes(localV1), true)

  // Unchanged mtime -> cache hit (no extra read).
  await api.primeNativeCompactionRuleDocCache(localRow, localReader, undefined, [], localVersion)
  assert.equal(localReads, 1)

  // Same size, modified mtime & content -> cache miss -> re-reads v2.
  env.fileIo.data.set(localPath, Buffer.from(localV2))
  currentMtime = 2000
  await api.primeNativeCompactionRuleDocCache(localRow, localReader, undefined, [], localVersion)
  assert.equal(localReads, 2)
  const wireLocalV2 = JSON.stringify(api.projectNativeContextItems(localRow))
  assert.equal(wireLocalV2.includes(localV2), true)
  assert.equal(wireLocalV2.includes(localV1), false)

  // No reliable version (mtime undefined) -> must skip cross-call cache reuse and re-read on every prime.
  currentMtime = undefined
  await api.primeNativeCompactionRuleDocCache(localRow, localReader, undefined, [], localVersion)
  assert.equal(localReads, 3)
  await api.primeNativeCompactionRuleDocCache(localRow, localReader, undefined, [], localVersion)
  assert.equal(localReads, 4)
})

test('FIX-03: in-place replaceReply keeps COMPLETE durable on disk before first chunk and mid-stream, and commits new reply + disables stale compaction on success', async () => {
  const env = sandbox({ './NativeReadLinks': undefined, './NativeToolTimeline': undefined, './NativeChatSources': undefined })
  const { api } = env
  const ctx = context()
  const session = conversation(api, 1)
  const original = session.messages[1]
  Object.assign(original, { role: 'assistant', content: 'COMPLETE', status: 'done', stopReason: 'end_turn' })
  session.compactions = [{
    id: 'span-tail',
    startMessageId: session.messages[0].id,
    endMessageId: original.id,
    coveredRounds: 1,
    originalTokensEstimate: 500,
    summaryTokensEstimate: 40,
    title: '记忆',
    summary: '旧回复摘要',
    createdAt: 1,
    updatedAt: 2,
    source: 'manual',
  }]
  const storage = new api.NativeChatStorage()
  await storage.saveConversations(ctx, { sessions: [session], activeId: session.id })

  const beforeChunkGate = Promise.withResolvers()
  const midStreamGate = Promise.withResolvers()
  const writes = []
  const page = pageMethods({
    ...api,
    recallNativeRelevantHistory: () => undefined,
    nativeAutomaticCompactionEnabled: () => false,
    canRequestNativeModel: () => true,
    resolveNativeBillingSource: () => 'fixture',
  }, ['replaceReply', 'historyWithPartialReplies', 'streamMessage', 'receive', 'save'])

  Object.assign(page, {
    loaded: true,
    history: { sessions: [session], activeId: session.id },
    replies: [],
    settings: { attachmentBinding: 'binding' },
    rcSession: null,
    status: '',
    compactToolsOpen: false,
    studioSnapshot: api.createEmptyStudioSnapshot(),
    studioReadError: false,
    messages: () => [session.messages[0], original],
    canModifyHistory: () => true,
    reply: () => undefined,
    characterOpeningReply: () => false,
    requestConfig: () => ({ ...config }),
    isUsingRankAIFree: () => false,
    host: () => ctx,
    syncReplyKeepAlive() {},
    wide: () => true,
    jumpToNewestMessages() {},
    storage,
    historySaveSequence: 0,
    historyWritesPending: 0,
    historyFullSaveSequence: 0,
    conversationCache: { confirm() {} },
    hasPendingHistorySave: () => false,
    trimConversationCache() {},
    acknowledgeSentDrafts() {},
    cancelHistorySaveRetry() {},
    scheduleHistorySaveRetry() { throw new Error('save failed') },
    searchIndex: { indexSessionIncremental() {} },
    bindingForSession: () => undefined,
    characterById: () => undefined,
    projectById: () => undefined,
    session: (id) => page.history.sessions.find((s) => s.id === id),
    deletingSessionIds: new Set(),
    studioActiveTurnPrefix: new Map(),
    cancelStreamCheckpoint() {},
    queueBalanceRefresh() {},
    toast() {},
    requestReply: async (_ctx, _cfg, _row, reply) => {
      await beforeChunkGate.promise
      reply.message.content = 'HALF_STREAM_DRAFT'
      await page.save(ctx, true)
      await midStreamGate.promise
      reply.message.content = 'NEW_COMPLETE_REPLY'
      reply.message.stopReason = 'end_turn'
    },
  })
  const realSave = page.save.bind(page)
  page.save = (...args) => { const p = realSave(...args); writes.push(p); return p }

  assert.equal(page.replaceReply(session, original), true)
  const completion = page.replies[0].completion

  // Timepoint 1: before first chunk -> disk still holds COMPLETE (status='done')!
  await writes[0]
  const reopenedBeforeChunk = (await new api.NativeChatStorage().loadConversations(ctx)).sessions[0]
  assert.equal(reopenedBeforeChunk.messages[1].status, 'done')
  assert.equal(reopenedBeforeChunk.messages[1].content, 'COMPLETE')
  assert.equal(reopenedBeforeChunk.compactions[0].disabled, undefined)

  // Timepoint 2: mid-stream after checkpoint save -> UI draft holds HALF_STREAM_DRAFT, disk STILL holds COMPLETE!
  beforeChunkGate.resolve()
  while (writes.length < 2) await new Promise((r) => setImmediate(r))
  await writes[1]
  assert.equal(page.replies[0].message.content, 'HALF_STREAM_DRAFT')
  const reopenedMidStream = (await new api.NativeChatStorage().loadConversations(ctx)).sessions[0]
  assert.equal(reopenedMidStream.messages[1].status, 'done')
  assert.equal(reopenedMidStream.messages[1].content, 'COMPLETE')
  assert.equal(reopenedMidStream.compactions[0].disabled, undefined)

  // Timepoint 3: after successful commit -> disk holds NEW_COMPLETE_REPLY and stale tail compaction is disabled!
  midStreamGate.resolve()
  await completion
  await Promise.all(writes)
  const reopenedCommitted = (await new api.NativeChatStorage().loadConversations(ctx)).sessions[0]
  assert.equal(reopenedCommitted.messages[1].status, 'done')
  assert.equal(reopenedCommitted.messages[1].content, 'NEW_COMPLETE_REPLY')
  assert.equal(reopenedCommitted.compactions[0].disabled, true)
})

test('FIX-04: readLargeIndex falls back to readText for 2..8 MiB non-canonical JSON/UTF-8, preserves I/O errors, and omits ReadOptions.offset in sequential reads', async () => {
  const { api, fileIo } = sandbox()
  const storage = new api.NativeChatStorage()
  const ctx = context()
  const dir = ctx.filesDir + '/nuwa-native-history'
  const file = dir + '/index.json'
  fileIo.dirs.add(dir)

  // Build a > 2 MiB and <= 8 MiB pretty-printed catalog whose titles ALSO contain canonical delimiters.
  const rows = Array.from({ length: 4500 }, (_, i) => ({
    metadata: {
      id: 'item-' + i,
      title: '非规范标题 ,"sessions":[ },{"metadata": ' + '甲'.repeat(60) + i,
      createdAt: i,
      updatedAt: i,
      rootMessageId: null,
      messageCount: 0,
    },
    file: 'session-00000000-0000-0000-0000-' + i.toString(16).padStart(12, '0') + '.json',
    digest: i.toString(16).padStart(64, '0'),
  }))
  const doc = { version: 2, activeId: 'item-1', sessions: rows }
  const prettyBytes = Buffer.from(JSON.stringify(doc, null, 2))
  assert.ok(prettyBytes.length > 2 * 1024 * 1024 && prettyBytes.length <= 8 * 1024 * 1024)
  fileIo.data.set(file, prettyBytes)

  const baseRead = fileIo.read
  const baseReadText = fileIo.readText
  let readTextCalls = 0
  let sawOffsetArg = false
  fileIo.read = (fd, out, opts) => {
    if (opts && opts.offset !== undefined) sawOffsetArg = true
    return baseRead(fd, out, opts)
  }
  fileIo.readText = (p) => { readTextCalls++; return baseReadText(p) }

  // Must cleanly fall back to readText rather than throwing SyntaxError from readLargeIndex!
  const loaded = await storage.loadConversations(ctx, true)
  assert.equal(sawOffsetArg, false, 'readLargeIndex must omit ReadOptions.offset for sequential reads')
  assert.equal(readTextCalls, 1, 'non-canonical 2..8 MiB index must fall back to readText')
  assert.equal(loaded.sessions.length, rows.length)
  assert.equal(loaded.activeId, 'item-1')

  // Invalid UTF-8 in 2..8 MiB file also falls back cleanly instead of throwing uncaught TextDecoder error.
  const badUtf8 = Buffer.alloc(prettyBytes.length, 0x20)
  badUtf8[0] = 0x7b
  badUtf8[10] = 0xff
  badUtf8[11] = 0xfe
  fileIo.data.set(file, badUtf8)
  await assert.rejects(storage.loadConversations(ctx, true), /Invalid native conversation index/)
  assert.equal(readTextCalls, 2)

  // Real I/O error inside readLargeIndex must NOT be swallowed or fall back to readText!
  const canonicalBytes = Buffer.from(JSON.stringify(doc))
  assert.ok(canonicalBytes.length > 2 * 1024 * 1024)
  fileIo.data.set(file, canonicalBytes)
  fileIo.read = async () => { throw new Error('simulated disk EIO') }
  await assert.rejects(storage.loadConversations(ctx, true), /simulated disk EIO/)
  assert.equal(readTextCalls, 2, 'I/O errors must not trigger readText fallback')

  // Verify NativeCatalogPayload.readVerified also omits offset across multi-chunk replaceHeader!
  fileIo.read = (fd, out, opts) => {
    if (opts && opts.offset !== undefined) sawOffsetArg = true
    return baseRead(fd, out, opts)
  }
  const canonicalState = await storage.loadConversations(ctx, true)
  canonicalState.activeId = 'item-2'
  await storage.saveConversations(ctx, canonicalState, [])
  assert.equal(sawOffsetArg, false, 'NativeCatalogPayload.readVerified must omit ReadOptions.offset')
  assert.equal(JSON.parse(fileIo.data.get(file).toString('utf8')).activeId, 'item-2')

  // Verify misleading comment in NativeCharacterStudioStorage.ets was fixed.
  const studioStorageSource = readFileSync(join(ets, 'native/NativeCharacterStudioStorage.ets'), 'utf8')
  assert.doesNotMatch(studioStorageSource, /因为 `ReadOptions\.offset` 相对当前文件指针/)
})

test('FIX-05: importStudioPayloadIntoSnapshot drops unresolved character IDs when payload includes characters', () => {
  const { api } = sandbox()
  const localX = makeCard('char-x', '本地机密角色X')
  const snapshot = {
    ...api.createEmptyStudioSnapshot(),
    characters: [localX],
  }
  const incoming = {
    sourceFormat: 'nuwa_full_backup',
    characters: [makeCard('char-y', '导入角色Y')],
    groups: [{
      id: 'group-y',
      name: '外来剧组',
      description: '测试隔离',
      characterIds: ['char-y', 'char-x', 'missing-z'],
      createdAt: 100,
      updatedAt: 100,
    }],
    worldbook: [{
      id: 'lore-y',
      groupId: 'group-y',
      title: '机密设定',
      category: '秘密',
      content: '仅限导入角色Y可见',
      keywords: ['秘密'],
      activationMode: 'always',
      visibilityScope: 'specific',
      allowedCharacterIds: ['char-y', 'char-x', 'missing-z'],
      priority: 80,
      enabled: true,
      createdAt: 100,
      updatedAt: 100,
    }],
  }
  const result = api.importStudioPayloadIntoSnapshot(snapshot, incoming)
  const importedGroup = result.creationGroups.find((g) => g.id === 'group-y')
  const importedLore = result.worldbookEntries.find((w) => w.id === 'lore-y')
  assert.ok(importedGroup)
  assert.ok(importedLore)
  assert.deepEqual(importedGroup.characterIds, ['char-y'])
  assert.deepEqual(importedLore.allowedCharacterIds, ['char-y'])
})

test('FIX-06: group-creation retry rollback restores exact invocation count for both 0 and >0 previous records', async () => {
  for (const initialCount of [0, 2]) {
    const env = sandbox({ './NativeReadLinks': undefined, './NativeToolTimeline': undefined, './NativeChatSources': undefined })
    const { api } = env
    const ctx = context()
    const session = conversation(api, 1)
    const original = session.messages[1]
    Object.assign(original, { role: 'assistant', content: 'COMPLETE', status: 'done', stopReason: 'end_turn' })
    const otherRecord = {
      id: 'inv-other', assistantMessageId: 'other-msg', sessionId: session.id, characterId: 'c0',
      characterName: '旁白', avatarPreset: 'ink_sword', injectedKnowledge: '', promptToCharacter: 'p',
      characterReply: 'r', recalledMemoriesUsed: 0, triggeredLoreTitles: [], status: 'done', seqOrder: 0,
      createdAt: 1, elapsedMs: 1,
    }
    const priorRecords = Array.from({ length: initialCount }, (_, idx) => ({
      id: 'inv-prev-' + idx, assistantMessageId: original.id, sessionId: session.id, characterId: 'c' + idx,
      characterName: '角色' + idx, avatarPreset: 'ink_sword', injectedKnowledge: '', promptToCharacter: '旧提示',
      characterReply: '旧台词' + idx, recalledMemoriesUsed: 0, triggeredLoreTitles: [], status: 'done',
      seqOrder: idx, createdAt: 10 + idx, elapsedMs: 5,
    }))
    const studioWrites = []
    const storage = new api.NativeChatStorage()
    await storage.saveConversations(ctx, { sessions: [session], activeId: session.id })

    const page = pageMethods({
      ...api,
      recallNativeRelevantHistory: () => undefined,
      nativeAutomaticCompactionEnabled: () => false,
      canRequestNativeModel: () => true,
      resolveNativeBillingSource: () => 'fixture',
    }, ['replaceReply', 'historyWithPartialReplies', 'streamMessage', 'receive', 'save', 'upsertInvocationRecord'])

    Object.assign(page, {
      loaded: true,
      history: { sessions: [session], activeId: session.id },
      replies: [],
      settings: { attachmentBinding: 'binding' },
      rcSession: null,
      status: '',
      compactToolsOpen: false,
      studioSnapshot: { ...api.createEmptyStudioSnapshot(), invocations: [...priorRecords, otherRecord] },
      studioReadError: false,
      messages: () => [session.messages[0], original],
      canModifyHistory: () => true,
      reply: () => undefined,
      characterOpeningReply: () => false,
      requestConfig: () => ({ ...config }),
      isUsingRankAIFree: () => false,
      host: () => ctx,
      syncReplyKeepAlive() {},
      wide: () => true,
      jumpToNewestMessages() {},
      storage,
      historySaveSequence: 0,
      historyWritesPending: 0,
      historyFullSaveSequence: 0,
      conversationCache: { confirm() {} },
      hasPendingHistorySave: () => false,
      trimConversationCache() {},
      acknowledgeSentDrafts() {},
      cancelHistorySaveRetry() {},
      scheduleHistorySaveRetry() { throw new Error('save failed') },
      searchIndex: { indexSessionIncremental() {} },
      bindingForSession: () => ({ mode: 'creation_session', groupId: 'group' }),
      projectById: () => ({ id: 'group' }),
      session: (id) => page.history.sessions.find((s) => s.id === id),
      deletingSessionIds: new Set(),
      studioActiveTurnPrefix: new Map(),
      cancelStreamCheckpoint() {},
      queueBalanceRefresh() {},
      toast() {},
      saveStudioSnapshot: async (apply) => {
        const next = apply(page.studioSnapshot)
        if (next) {
          page.studioSnapshot = next
          studioWrites.push(next.invocations.map((item) => item.id))
        }
        return true
      },
      runCreationDirectorTurn: async (_ctx, _cfg, row, reply) => {
        await directorGate.promise
        await page.upsertInvocationRecord({
          id: 'inv-new-discarded', assistantMessageId: reply.message.id, sessionId: row.id,
          characterId: 'c-new', characterName: '新角色', avatarPreset: 'ink_sword',
          injectedKnowledge: '', promptToCharacter: 'speak', characterReply: 'DISCARDED',
          recalledMemoriesUsed: 0, triggeredLoreTitles: [], status: 'done', seqOrder: 0,
          createdAt: 99, elapsedMs: 3,
        }, reply)
        reply.message.stopReason = 'refusal'
      },
    })

    const directorGate = Promise.withResolvers()
    assert.equal(page.replaceReply(session, original), true)
    assert.deepEqual(
      page.replies[0].invocationRetrySnapshot.map((r) => r.id),
      priorRecords.map((r) => r.id),
    )
    // Crash-safe staged commit: neither pre-delete nor unverified Stage-2 actor writes touch disk before synthesis commits.
    assert.equal(studioWrites.length, 0)

    directorGate.resolve()
    await page.replies[0].completion
    assert.equal(studioWrites.length, 0)
    const forMsg = page.studioSnapshot.invocations.filter((r) => r.assistantMessageId === original.id)
    assert.equal(forMsg.length, initialCount)
    assert.deepEqual(forMsg.map((r) => r.id), priorRecords.map((r) => r.id))
    assert.equal(page.studioSnapshot.invocations.some((r) => r.id === 'inv-other'), true)
    assert.equal(page.session(session.id).messages[1].content, 'COMPLETE')
  }
})

test('FIX-07: re-importing equivalent worldbook entries preserves local createdAt, updatedAt and same-priority order', () => {
  const { api } = sandbox()
  const mkLore = (id, title, createdAt, updatedAt, content = '规则正文-' + id) => ({
    id,
    groupId: 'g1',
    title,
    category: '世界观',
    content,
    keywords: ['城门'],
    activationMode: 'keyword',
    visibilityScope: 'all',
    allowedCharacterIds: [],
    priority: 50,
    enabled: true,
    createdAt,
    updatedAt,
  })
  const local = {
    ...api.createEmptyStudioSnapshot(),
    creationGroups: [{ id: 'g1', name: '项目', description: '', characterIds: [], createdAt: 10, updatedAt: 10 }],
    worldbookEntries: [
      mkLore('w3', '词条三', 300, 3000),
      mkLore('w2', '词条二', 200, 2000),
      mkLore('w1', '词条一', 100, 1000),
    ],
  }
  const incoming = {
    sourceFormat: 'nuwa_full_backup',
    characters: [],
    groups: [{ id: 'g1', name: '项目', description: '', characterIds: [], createdAt: 999, updatedAt: 999 }],
    worldbook: [
      mkLore('w1', '词条一', 9001, 99001),
      mkLore('w2', '词条二', 9002, 99002),
      mkLore('w3', '词条三', 9003, 99003),
    ],
  }
  const next = api.importStudioPayloadIntoSnapshot(local, incoming)
  assert.deepEqual(next.worldbookEntries.map((w) => w.id), ['w3', 'w2', 'w1'])
  assert.deepEqual(next.worldbookEntries.map((w) => w.createdAt), [300, 200, 100])
  assert.deepEqual(next.worldbookEntries.map((w) => w.updatedAt), [3000, 2000, 1000])

  // Different content with colliding ID still derives an alternateId without touching the local entry.
  const modified = {
    ...incoming,
    worldbook: [mkLore('w2', '词条二', 9002, 99002, '已被改写的新内容')],
  }
  const withDerived = api.importStudioPayloadIntoSnapshot(next, modified)
  assert.equal(withDerived.worldbookEntries.length, 4)
  const localW2 = withDerived.worldbookEntries.find((w) => w.id === 'w2')
  assert.equal(localW2.content, '规则正文-w2')
  assert.equal(localW2.createdAt, 200)
  assert.equal(localW2.updatedAt, 2000)
  assert.equal(withDerived.worldbookEntries.some((w) => w.id !== 'w2' && w.content === '已被改写的新内容'), true)
})

test('FIX-08: imported sessions with colliding message IDs isolate invocations, crash-safe retry keeps old rows on disk until commit, and handoff waits for rule priming', async () => {
  const { api, fileIo } = sandbox({ './NativeReadLinks': undefined, './NativeToolTimeline': undefined, './NativeChatSources': undefined })
  const ctx = context()
  const imported = api.mergeChatBackup({ sessions: [], activeId: null },
    await api.decodeChatBackup(api.encodeChatBackup([
      conversation(api, 1, 'COMPLETE'),
      conversation(api, 1, 'CHAT_B'),
    ]))).history.sessions
  const chatA = imported.find((r) => r.messages[1].content === 'COMPLETE')
  const chatB = imported.find((r) => r.messages[1].content === 'CHAT_B')
  assert.equal(chatA.messages[1].id, chatB.messages[1].id)
  chatA.messages[1].stopReason = 'end_turn'
  const snapshot = {
    ...api.createEmptyStudioSnapshot(),
    invocations: [{
      id: 'inv-a', assistantMessageId: chatA.messages[1].id, sessionId: chatA.id, characterId: 'c1',
      characterName: '旅者', avatarPreset: 'ink_sword', injectedKnowledge: '', status: 'done',
      promptToCharacter: 'p', characterReply: 'A_ACTOR', recalledMemoriesUsed: 0,
      triggeredLoreTitles: [], seqOrder: 0, createdAt: 10, elapsedMs: 1,
    }],
  }
  const storage = new api.NativeChatStorage()
  const studioStorage = new api.NativeCharacterStudioStorage()
  await studioStorage.load(ctx)
  await studioStorage.save(ctx, snapshot)
  await storage.saveConversations(ctx, { sessions: [chatA, chatB], activeId: chatB.id })
  const page = pageMethods({
    ...api, canRequestNativeModel: () => true, resolveNativeBillingSource: () => 'fixture',
    recallNativeRelevantHistory: () => undefined, nativeAutomaticCompactionEnabled: () => false,
  }, ['replaceReply', 'receive', 'save', 'historyWithPartialReplies', 'streamMessage', 'saveStudioSnapshot', 'invocationsForMessage'])
  Object.assign(page, {
    storage, studioStorage, studioSnapshot: snapshot, studioWrites: Promise.resolve(), studioReadError: false,
    history: { sessions: [chatA, chatB], activeId: chatB.id }, loaded: true, replies: [], liveInvocations: [],
    host: () => ctx, settings: { attachmentBinding: 'fixture' }, historySaveSequence: 0, historyWritesPending: 0,
    historyFullSaveSequence: 0, conversationCache: { confirm() {} }, hasPendingHistorySave: () => false,
    trimConversationCache() {}, acknowledgeSentDrafts() {}, cancelHistorySaveRetry() {}, scheduleHistorySaveRetry() {},
    searchIndex: { indexSessionIncremental() {} }, session: (id = page.history.activeId) => page.history.sessions.find((r) => r.id === id),
    messages: () => api.visibleMessages(page.session()), canModifyHistory: () => true, reply: () => undefined,
    characterOpeningReply: () => false, requestConfig: () => ({ ...config }), isUsingRankAIFree: () => false,
    wide: () => true, syncReplyKeepAlive() {}, jumpToNewestMessages() {}, deletingSessionIds: new Set(),
    studioActiveTurnPrefix: new Map(), cancelStreamCheckpoint() {}, queueBalanceRefresh() {}, toast() {}, label: (zh) => zh,
    bindingForSession: () => undefined,
    requestReply: async (_ctx, _cfg, _chat, reply) => { reply.message.content = 'NEW_B'; reply.message.stopReason = 'end_turn' },
  })
  // B 不得看到 A 的调用卡片，重试 B 也不得删除 A 的调用记录。
  assert.deepEqual(page.invocationsForMessage(chatB.messages[1].id), [])
  assert.equal(page.replaceReply(chatB, chatB.messages[1]), true)
  await page.replies[0].completion
  await page.studioWrites
  const reloadedStudio = await new api.NativeCharacterStudioStorage().load(ctx)
  assert.deepEqual(reloadedStudio.invocations.map((r) => r.characterReply), ['A_ACTOR'])

  // 接力操作必须等待正在进行的规则原件预热完成后再构造文本。
  const handoffChat = conversation(api, 3)
  const rawRule = 'SYNTHETIC_RULE_'.repeat(8)
  const file = fixtureAttachment(randomUUID(), { size: rawRule.length, name: 'rules.txt' })
  handoffChat.messages[0].files = [file]
  handoffChat.compactions = [{
    id: 'memory', startMessageId: handoffChat.messages[0].id, endMessageId: handoffChat.messages[1].id,
    coveredRounds: 1, originalTokensEstimate: 1000, summaryTokensEstimate: 20, title: '记忆', summary: 'SUMMARY_ONLY',
    createdAt: 1, updatedAt: 2, source: 'manual', docTypes: { [file.id]: 'rule_or_persona' },
  }]
  const attachments = new api.NativeChatAttachments()
  const rulePath = attachments.originalPath(ctx, file)
  fileIo.data.set(rulePath, Buffer.from(rawRule))
  const entered = Promise.withResolvers()
  const allowRead = Promise.withResolvers()
  const origRead = fileIo.read
  fileIo.read = async (fd, ...args) => {
    if (fd === rulePath) { entered.resolve(); await allowRead.promise }
    return origRead(fd, ...args)
  }
  let copied = ''
  let priming
  const handoffPage = pageMethods({
    ...api, pasteboard: { createData: (_, data) => data, getSystemPasteboard: () => ({ setData: (v) => { copied = v } }) },
  }, ['primeActiveContextRuleDocs', 'openContextSheet', 'copySessionHandoff', 'startSessionHandoffNewChat'])
  const origPrime = handoffPage.primeActiveContextRuleDocs.bind(handoffPage)
  Object.assign(handoffPage, {
    settings: { attachmentBinding: 'fixture' }, history: { activeId: handoffChat.id, sessions: [handoffChat] },
    host: () => ctx, attachments, session: () => (handoffPage.history.activeId === handoffChat.id ? handoffChat : undefined),
    anchorPrimeToken: 0, contextAnchorRevision: 0, dismissComposerTooltip() {},
    getUIContext: () => ({ getFocusController: () => ({ clearFocus() {} }) }),
    activate(id) { handoffPage.history.activeId = id }, rememberCurrentDraft() {}, scheduleDraftSave() {},
    syncContinuationState() {}, toast() {}, label: (zh) => zh,
    primeActiveContextRuleDocs() { return (priming = origPrime()) },
  })
  handoffPage.openContextSheet()
  await entered.promise
  const copyDone = handoffPage.copySessionHandoff()
  allowRead.resolve()
  await Promise.all([priming, copyDone])
  assert.equal(copied.includes('SUMMARY_ONLY'), true)
  assert.equal(copied.includes(rawRule), true)
})
