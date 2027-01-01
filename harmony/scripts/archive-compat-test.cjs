'use strict'

/**
 * 模块职责：对话归档导出与导入跨版本/跨平台兼容性测试套件，验证不完整归档元数据容错、树冲突分叉、超集合并、原始文档附件保留/分享剥离、压缩跨度校验及 Web/Android v3 互通。
 * 调用链与依赖：通过 `node:test` 执行，依赖 `./native-test-runtime.cjs` 与 `./native-test-zlib.cjs` 加载 `NativeBackupZip`、`NativeChatBackup`、`NativeChatAttachments` 等生产 ArkTS 模块；在设置 `NUWA_INTEROP` 时额外读取外部跨端 ZIP 夹具。
 * 核心约束：
 * 1. 全量设备备份必须保留原始文档二进制与 `nuwa_exclude_from_memory` 标记，而系统分享导出（单会话/多会话）必须剥离 `_files/` 原件与服务端绑定 ID。
 * 2. 损坏或越界的 `export_path`、字节大小不符及中途中断均不得向历史库发布半截附件数据。
 */
const test = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync, writeFileSync } = require('node:fs')
const { join } = require('node:path')
const { randomUUID } = require('node:crypto')
const { sandbox, conversation, context } = require('./native-test-runtime.cjs')
const zlib = require('./native-test-zlib.cjs')
const original = Buffer.from('Document original 🔖\n')
const pathOf = id => 'chat_sessions/' + id + '.json'
const history = row => ({ sessions: [row], activeId: row.id })
const doc = id => ({ id: id ?? randomUUID(), name: 'note.txt', size: original.byteLength, mimeType: 'text/plain',
  isImage: false, purpose: 'file-extract', createdAt: 1700000000000, serverId: null, local: true, excludeFromMemory: true })
/** 创建挂载了内存随机读写 `fileIo` 与 `zlib` CRC32/DEFLATE 适配器的归档测试沙箱。 */
function archiveEnv() {
  const env = sandbox({ '@kit.BasicServicesKit': { zlib },
    '@kit.ArkData': { uniformTypeDescriptor: { getUniformDataTypeByFilenameExtension: ext => ext,
      getTypeDescriptor: ext => ({ mimeTypes: ext === '.txt' ? ['text/plain'] : [] }) }},
    './NativeChatSources': null,
    './NativeToolTimeline': { buildArchivedNativeTimeline: () => ({ steps: [] }) } })
  Object.assign(env.api, env.load('./NativeBackupZip'))
  const files = env.load('@kit.CoreFileKit')
  files.statfs = { getFreeSize: async () => Number.MAX_SAFE_INTEGER }
  const offsets = new Map()
  env.fileIo.lseek = (fd, offset) => offsets.set(fd, offset)
  env.fileIo.read = async (fd, output, options) => {
    const offset = options?.offset ?? offsets.get(fd) ?? 0
    const count = env.fileIo.readSync(fd, output, { ...options, offset })
    offsets.set(fd, offset + count)
    return count
  }
  env.fileIo.write = async (fd, bytes, options) =>
    env.fileIo.writeSync(fd, Buffer.from(bytes).subarray(0, options?.length))
  env.load('@kit.BasicServicesKit').zlib = {
    ...zlib, createChecksum: async () => ({ crc32: async (previous, bytes) => {
      assert.equal(previous, 0) // small fixture
      return env.api.backupZipChecksum(new Uint8Array(bytes))
    }})
  }
  return env
}
function span(row, count = 1) {
  return { id: randomUUID(), startMessageId: row.messages[0].id, endMessageId: row.messages[2*count - 1].id,
    coveredRounds: count, title: '林场', summary: '林场笔记', keywords: ['林场笔记','Project Pine'], createdAt: row.createdAt,
    updatedAt: row.createdAt, originalTokensEstimate: 150, summaryTokensEstimate: 29, source: 'auto' }
}
/** 解包导出 ZIP 字节流并提取目标会话 JSON、文档元数据列表及原地重打包辅助函数。 */
async function contents(api, bytes, row) {
  const entries = await api.readBackupZip(bytes)
  const session = entries.find(entry => entry.name === pathOf(row.id))
  const raw = JSON.parse(Buffer.from(session.data).toString())
  const docs = raw.messages.flatMap(m => m.fragments.flatMap(f => f.files ?? []))
  return { entries, raw, docs, repack: () => {
    session.data = Buffer.from(JSON.stringify(raw))
    return api.writeBackupZip(entries)
  }}
}

test('incomplete local archive metadata neither blocks unrelated imports nor silently loses originals on export', () => {
  const { api } = archiveEnv()
  const incoming = conversation(api, 2)
  for (const value of [{ images: [{ blobId: 'old' }] }, { session: null, images: [] },
    { session: { id: 'old', messages: [] } }, { session: { id: 'old', messages: {} }, images: [] }]) {
    const existing = conversation(api, 1)
    assert.notEqual(existing.id, incoming.id)
    existing.archiveJson = JSON.stringify(value)
    const saved = JSON.stringify(existing)
    const merged = api.mergeChatBackup(history(existing), [incoming])
    assert.equal(merged.importedCount, 1)
    assert.equal(merged.history.activeId, existing.id)
    assert.equal(JSON.stringify(merged.history.sessions[0]), saved)
    assert.equal(api.mergeChatBackup(merged.history, [incoming]).importedCount, 0)
    assert.throws(() => api.encodeChatBackup([existing]), /会话或索引无效/)
  }
})

test('archive header collision keeps the malformed local record and the imported branch across replay', async () => {
  const { api } = archiveEnv()
  const local = conversation(api, 1)
  const longer = conversation(api, 2)
  longer.id = local.id
  const [incoming] = await api.decodeChatBackup(api.encodeChatBackup([longer]))
  local.archiveJson = JSON.stringify({ images: [{ blobId: 'old' }] })
  const before = JSON.stringify(local)
  const applied = api.mergeChatBackup(history(local), [incoming])
  assert.equal(applied.importedCount, 1)
  assert.equal(applied.history.sessions.length, 2)
  assert.equal(JSON.stringify(applied.history.sessions[0]), before)
  assert.notEqual(applied.history.sessions[1].id, local.id)
  assert.equal(applied.history.sessions[1].messages.length, 4)
  assert.equal(api.mergeChatBackup(applied.history, [incoming]).importedCount, 0)
})

test('archive header collision cannot claim a matching tree when required metadata is missing', async () => {
  const { api } = archiveEnv()
  const [incoming] = await api.decodeChatBackup(api.encodeChatBackup([conversation(api, 1)]))
  const local = { ...incoming, archiveJson: JSON.stringify({ session: { id: incoming.id, messages: [] } }) }
  const result = api.mergeChatBackup(history(local), [incoming])
  assert.equal(result.importedCount, 1)
  assert.equal(result.history.sessions.length, 2)
  assert.equal(result.history.sessions[0].archiveJson, local.archiveJson)
  assert.equal(api.mergeChatBackup(result.history, [incoming]).importedCount, 0)
})

test('superset merge remaps local assistant metadata and compaction even without attachments', () => {
  const { api } = archiveEnv()
  const local = conversation(api, 1)
  const incoming = conversation(api, 2)
  incoming.id = local.id
  const metadata = { billingSource: 'personal', creationStage: 'director', usage: { inputTokens: 11 },
    recalledMemory: [{ source: 'test', title: '林场' }] }
  Object.assign(local.messages[1], metadata)
  local.compactions = [span(local)]
  local.autoCompact = false
  incoming.autoCompact = true
  const result = api.mergeChatBackup(history(local), [incoming])
  const merged = result.history.sessions[0]
  assert.equal(merged.messages.length, 4)
  for (const [key, value] of Object.entries(metadata)) assert.deepEqual(merged.messages[1][key], value, key)
  assert.equal(merged.compactions[0].endMessageId, incoming.messages[1].id)
  assert.equal(merged.autoCompact, false)
  assert.equal(api.mergeChatBackup(result.history, [incoming]).importedCount, 0)
  assert.equal(incoming.messages[1].usage, undefined)
})

test('full backup includes original documents, restores no server IDs, retains opt-outs and keeps documents out of previews', async () => {
  const { api } = archiveEnv()
  const row = conversation(api, 2)
  row.autoCompact = false
  const file = doc()
  file.serverId = 'server-only'
  file.serverBinding = 'binding-only'
  row.messages[0].files = [file]
  const bytes = api.encodeChatBackup([row], new Map([[file.id, original]]))
  const { docs, entries, raw } = await contents(api,bytes,row)
  assert.ok(docs[0].export_path?.startsWith('chat_sessions/' + row.id + '_files/'))
  assert.equal(docs[0].nuwa_exclude_from_memory, true)
  assert.deepEqual(Buffer.from(entries.find(e => e.name === docs[0].export_path).data), original)
  assert.equal(raw.nuwa_auto_compact, false)
  assert.doesNotMatch(JSON.stringify(raw), /server-only|binding-only/)
  const [restored] = await api.decodeChatBackup(bytes)
  const copy = restored.messages[0].files[0]
  assert.deepEqual([copy.excludeFromMemory, copy.isImage, copy.serverId, copy.local], [true,false,null,false])
  assert.equal(restored.autoCompact, false)
  assert.equal(api.importedAttachmentPreview(restored, copy), '')
  const second = await contents(api,api.encodeChatBackup([restored]),row)
  assert.deepEqual(Buffer.from(second.entries.find(e => e.name === second.docs[0].export_path).data), original)
})

test('import validates nonempty anchored spans against actual rounds and branches', async () => {
  const { api } = archiveEnv()
  const row = conversation(api, 4)
  row.compactions = [span(row,2)]
  const {raw, repack} = await contents(api,api.encodeChatBackup([row]),row)
  const good = raw.nuwa_compactions[0]
  delete good.updatedAt
  raw.messages[6].parent_id = 2 // sibling of the second round
  const corrupt = [{ endMessageId:'999' }, { endMessageId:'3' }, { summary:' ' }, { coveredRounds:1 },
    { startMessageId:'3', endMessageId:'8' }, { startMessageId:'5', endMessageId:'2' }, { createdAt:1.5 }]
  for (const overrides of corrupt) raw.nuwa_compactions.push({ ...good, id: randomUUID(), ...overrides })
  const [restored] = await api.decodeChatBackup(repack())
  assert.deepEqual(restored.compactions.map(m => m.id), [good.id])
  assert.equal(restored.compactions[0].updatedAt, good.createdAt)
})

test('an initial assistant greeting survives a chat round trip', async () => {
  const { api } = archiveEnv()
  const row = conversation(api, 1)
  const greeting = api.createConversationMessage('assistant','林场欢迎你。','',row.createdAt-1,'done')
  greeting.selectedChildId = row.rootMessageId
  row.messages[0].parentId = greeting.id
  row.messages.unshift(greeting)
  row.rootMessageId = greeting.id
  const [restored] = await api.decodeChatBackup(api.encodeChatBackup([row]))
  assert.deepEqual(api.visibleMessages(restored).map(m => m.content),[greeting.content,'问0',row.messages.at(-1).content])
})

test('document bytes stay in full device backup and are stripped from both share modes even after restore', async () => {
  const { api, fileIo, load } = archiveEnv()
  const ctx = context()
  const target = ctx.filesDir + '/picked.zip'
  fileIo.dirs.add(ctx.filesDir)
  fileIo.data.set(target, Buffer.alloc(0))
  load('@kit.CoreFileKit').picker = { DocumentSaveOptions: class {}, DocumentViewPicker: class {
    async save() { return [target] }
  }}
  const row = conversation(api, 2)
  const file = doc()
  row.messages[0].files = [file]
  fileIo.data.set(new api.NativeChatAttachments().originalPath(ctx, file), original)
  const service = new api.NativeChatBackup()
  await service.exportToPicker(ctx,[row])
  const full = fileIo.data.get(target)
  const {docs, entries} = await contents(api,full,row)
  assert.deepEqual(Buffer.from(entries.find(e => e.name === docs[0].export_path).data),original)
  const [restored] = await service.importFromUri(target,ctx)
  const restoredFile = restored.messages[0].files[0]
  const hydrated = await api.hydrateImportedAttachment(ctx,restored,restoredFile)
  assert.equal(hydrated.excludeFromMemory,true)
  assert.equal(hydrated.mimeType,'text/plain')
  assert.deepEqual(fileIo.data.get(new api.NativeChatAttachments().originalPath(ctx,hydrated)),original)
  const share = ctx.filesDir + '/share.zip'
  for (const variant of [row,restored]) {
    await service.exportSessionsToPath(ctx,[variant],share)
    const result = await contents(api,fileIo.data.get(share),row)
    assert.equal(result.docs[0].export_path,null)
    assert.equal(result.entries.some(e => e.name.includes('_files/')),false)
    await service.exportSessionToPath(ctx,variant,share)
    assert.equal((await contents(api,fileIo.data.get(share),row)).docs[0].export_path,null)
  }
  assert.equal([...fileIo.data.keys()].some(k => k.includes('.part') || k.endsWith('.tmp')),false)
})

test('document ownership, missing originals, size mismatch and interruption never publish partial bytes',async () => {
  const { api, fileIo } = archiveEnv()
  const ctx = context()
  const row = conversation(api,2)
  const file = doc()
  row.messages[0].files = [file]
  const bytes = api.encodeChatBackup([row],new Map([[file.id,original]]))
  const service = new api.NativeChatBackup()
  const src = ctx.filesDir + '/source.zip'
  for (const prepare of [
    fixture => fixture.entries.splice(fixture.entries.findIndex(e => e.name === fixture.docs[0].export_path),1),
    fixture => { fixture.docs[0].file_size++ },
    fixture => { fixture.docs[0].export_path = 'chat_sessions/another_files/note.txt' },
    fixture => { fixture.docs[0].export_path = 'chat_sessions/' + row.id + '_files/other/note.txt' },
    fixture => { fixture.docs[0].export_path = 'chat_sessions/' + row.id + '_files/../note.txt' },
  ]) {
    const fixture = await contents(api,bytes,row)
    prepare(fixture)
    fileIo.data.set(src, Buffer.from(fixture.repack()))
    await assert.rejects(service.importFromUri(src,ctx), /无效|不符|原件/)
    assert.deepEqual([...fileIo.data.keys()],[src])
  }
  fileIo.data.set(src, Buffer.from(bytes))
  await assert.rejects(service.importFromUri(src,ctx, async () => { throw new Error('interrupted') }),/interrupted/)
  assert.deepEqual([...fileIo.data.keys()],[src])
  assert.equal((await service.importFromUri(src,ctx)).length,1)
})

test('merge never attaches an unrelated session original or resurrects a document server binding by name alone', async () => {
  const { api } = archiveEnv()
  const row = conversation(api,1)
  const duplicate = conversation(api,1)
  const file = doc()
  row.messages[0].files = [file]
  duplicate.messages[0].files = [{ ...file,local:false }]
  const [restored, empty] = await api.decodeChatBackup(api.encodeChatBackup([row,duplicate],new Map([[file.id,original]])))
  const merged = api.mergeChatBackup(history(restored),[empty]).history
  assert.equal(JSON.parse(merged.sessions[1].archiveJson).images.length,0)
  const next = conversation(api,2)
  next.id = row.id
  next.messages[0].files = [{ ...doc(),local:false }]
  const result = api.mergeChatBackup(history(row),[next]).history.sessions[0]
  assert.equal(result.messages[0].files[0].id,next.messages[0].files[0].id)
  assert.equal(result.messages[0].files[0].local,false)
})

test('legacy Android exclusion survives hydration and is exported with the portable name', async () => {
  const { api } = archiveEnv()
  const row = conversation(api,1)
  const file = doc()
  row.messages[0].files = [file]
  const fixture = await contents(api,api.encodeChatBackup([row],new Map([[file.id,original]])),row)
  delete fixture.docs[0].nuwa_exclude_from_memory
  fixture.docs[0].exclude_from_memory = true
  const [stored] = await api.decodeChatBackup(fixture.repack())
  assert.equal(stored.messages[0].files[0].excludeFromMemory,true)
  const exported = await contents(api,api.encodeChatBackup([stored]),row)
  assert.equal(exported.docs[0].nuwa_exclude_from_memory,true)
})

if (process.env.NUWA_INTEROP) {
  const dir = process.env.NUWA_INTEROP
  const fixtures = new Map([['web-full', process.env.NUWA_WEB_FIXTURE], ['android-full', process.env.NUWA_ANDROID_FIXTURE]])
  for (const filename of ['v3','legacy','bad-span','missing', ...[...fixtures.keys()].filter(key => fixtures.get(key))]) {
    test('portable v3 interop ' + filename,async () => {
      const {api} = archiveEnv()
      const bytes = Uint8Array.from(readFileSync(fixtures.get(filename) ?? join(dir,filename+'.zip')))
      if (filename === 'missing') return assert.rejects(api.decodeChatBackup(bytes), /原件/)
      const [row] = await api.decodeChatBackup(bytes)
      assert.equal(row.messages.length,8)
      const doc = row.messages[0].files.find(f => !f.isImage)
      assert.equal(doc.excludeFromMemory,filename !== 'legacy')
      assert.equal(doc.local,false)
      assert.equal(doc.serverId,null)
      assert.equal(row.compactions?.length ?? 0, ['v3','web-full','android-full'].includes(filename) ? 1 : 0)
      if (row.compactions?.length) {
        assert.equal(row.compactions[0].startMessageId,row.messages[0].id)
        assert.equal(row.compactions[0].endMessageId,row.messages[3].id)
        assert.deepEqual(row.compactions[0].keywords,['林场笔记','Project Pine'])
      }
      const exported = api.encodeChatBackup([row])
      const { docs, entries,raw } = await contents(api,exported,row)
      const output = docs.find(file => !file.is_image)
      if (filename === 'legacy') assert.equal(output.export_path,null)
      else {
        const data = entries.find(e => e.name === output.export_path)
        assert.match(Buffer.from(data.data).toString(), /PINE-91/)
        assert.equal(output.nuwa_exclude_from_memory,true)
      }
      if (row.compactions?.length) {
        assert.equal(raw.nuwa_compactions[0].startMessageId,'1')
        assert.equal(raw.nuwa_compactions[0].endMessageId,'4')
      }
      if (filename === 'v3' && process.env.NUWA_HARMONY_OUTPUT) writeFileSync(process.env.NUWA_HARMONY_OUTPUT,exported)
      const [again] = await api.decodeChatBackup(exported)
      assert.equal(api.mergeChatBackup(history(row),[again]).importedCount,0)
    })
  }
}

test('a metadata-only refresh fills missing spans and opt-outs without replacing local edits or duplicate rows', async () => {
  const { api } = archiveEnv()
  const source = conversation(api, 4)
  const file = doc()
  source.messages[0].files = [file]
  source.autoCompact = false
  source.compactions = [span(source,2)]
  const full = api.encodeChatBackup([source],new Map([[file.id,original]]))
  const { raw, docs, repack } = await contents(api,full,source)
  delete raw.nuwa_compactions
  delete raw.nuwa_auto_compact
  delete docs[0].nuwa_exclude_from_memory
  docs[0].export_path = null
  const [legacy] = await api.decodeChatBackup(repack())
  const [incoming] = await api.decodeChatBackup(full)
  legacy.title = 'local title'
  const firstId = legacy.messages[0].id
  const result = api.mergeChatBackup(history(legacy), [incoming])
  assert.equal(result.importedCount,1)
  const [updated] = result.history.sessions
  assert.equal(result.history.sessions.length,1)
  assert.equal(updated.title,legacy.title)
  assert.equal(updated.messages[0].id,firstId)
  assert.equal(updated.messages[0].files[0].excludeFromMemory,true)
  assert.equal(updated.autoCompact,false)
  assert.equal(updated.compactions?.[0].startMessageId,firstId)
  assert.equal(updated.compactions?.[0].endMessageId,updated.messages[3].id)
  assert.equal(api.mergeChatBackup(result.history,[incoming]).importedCount,0)
  assert.equal(api.mergeChatBackup(result.history,[legacy]).importedCount,0)
  assert.equal(api.mergeChatBackup(history(incoming),[legacy]).history.sessions[0].autoCompact,false)
  assert.equal(legacy.messages[0].files[0].excludeFromMemory,false)
})

test('verified document bytes repair a legacy zero size and retain the original on re-export', async () => {
  const { api } = archiveEnv()
  const row = conversation(api, 1)
  const file = doc()
  row.messages[0].files = [file]
  const fixture = await contents(api,api.encodeChatBackup([row],new Map([[file.id, original]])),row)
  fixture.docs[0].file_size = 0
  const [restored] = await api.decodeChatBackup(fixture.repack())
  assert.equal(restored.messages[0].files[0].size, original.length)
  const copy = await contents(api,api.encodeChatBackup([restored]), row)
  assert.equal(copy.docs[0].file_size, original.length)
  assert.deepEqual(Buffer.from(copy.entries.find(e => e.name === copy.docs[0].export_path).data), original)
})

test('private full backups remap fixed snapshots, tolerate corrupt rows, honor newer clears and scrub ordinary shares', async () => {
  const { api, fileIo, load } = archiveEnv()
  const ctx = context()
  const row = conversation(api, 3)
  const source = doc()
  source.excludeFromMemory = false
  source.archiveId = 'wire-file-id'
  row.messages[0].files = [source]
  row.compactions = [span(row, 2)]
  const base = { enabled: true, edited: false, sourceMessageIds: [], sourceFileIds: [], updatedAt: row.updatedAt }
  row.fixedMemories = [
    { ...base, id: 'a', kind: 'message', text: 'only body', sourceMessageIds: [row.messages[1].id] },
    { ...base, id: 'b', kind: 'summary', text: 'summary snapshot', sourceMessageIds: [row.messages[0].id, row.messages[3].id],
      sourceSpanId: row.compactions[0].id },
    { ...base, id: 'c', kind: 'rule', text: 'PRIVATE_RULE', sourceMessageIds: [row.messages[0].id], sourceFileIds: [source.archiveId] },
    { ...base, id: 'd', kind: 'manual', text: 'PRIVATE_EDIT', edited: true },
  ]
  row.fixedMemoriesUpdatedAt = row.updatedAt + 2
  const target = ctx.filesDir + '/private.zip'
  fileIo.dirs.add(ctx.filesDir)
  fileIo.data.set(target, Buffer.alloc(0))
  load('@kit.CoreFileKit').picker = { DocumentSaveOptions: class {}, DocumentViewPicker: class {
    async save() { return [target] }
  }}
  fileIo.data.set(new api.NativeChatAttachments().originalPath(ctx, source), original)
  const backup = new api.NativeChatBackup()
  await backup.exportToPicker(ctx, [row], 'en-US', undefined, undefined, true)
  const bytes = fileIo.data.get(target)
  const { raw, repack } = await contents(api, bytes, row)
  if (process.env.NUWA_FIXED_OUTPUT) writeFileSync(process.env.NUWA_FIXED_OUTPUT, bytes)
  assert.deepEqual(raw.nuwa_fixed_memories.map(item => item.sourceMessageIds), [['2'], ['1','4'], ['1'], []])
  assert.deepEqual(raw.nuwa_fixed_memories[2].sourceFileIds, ['wire-file-id'])
  assert.equal(raw.nuwa_fixed_memories_updated_at, row.fixedMemoriesUpdatedAt)
  assert.equal(raw.nuwa_compactions[0].summary, row.compactions[0].summary)
  const [restored] = await api.decodeChatBackup(bytes)
  assert.deepEqual(JSON.parse(JSON.stringify(restored.fixedMemories)), raw.nuwa_fixed_memories)
  for (const variant of [row, restored]) {
    const share = ctx.filesDir + '/share-private-test.zip'
    await backup.exportSessionsToPath(ctx, [variant], share)
    const outgoing = await contents(api, fileIo.data.get(share), variant)
    assert.doesNotMatch(JSON.stringify(outgoing.raw), /nuwa_compactions|林场笔记|nuwa_fixed_memories|PRIVATE_EDIT|PRIVATE_RULE/)
    fileIo.data.set(target, Buffer.alloc(0)) // Mock picker supplies a newly created empty file.
    await backup.exportToPicker(ctx, [variant])
    const subset = await contents(api, fileIo.data.get(target), variant)
    assert.doesNotMatch(JSON.stringify(subset.raw), /nuwa_compactions|林场笔记|nuwa_fixed_memories|PRIVATE_EDIT|PRIVATE_RULE/)
  }
  raw.nuwa_fixed_memories.push({ ...raw.nuwa_fixed_memories[0], id: 'bad', sourceMessageIds: ['999999'] })
  raw.nuwa_fixed_memories[0].unexpected = 'discard me'
  const [checked] = await api.decodeChatBackup(repack())
  assert.equal(checked.fixedMemories.length, 4)
  assert.equal(checked.fixedMemories[0].unexpected, undefined)
  const cleared = api.setConversationFixedMemories(row, [], row.fixedMemoriesUpdatedAt + 10)
  const retained = api.mergeChatBackup(history(cleared), [restored]).history.sessions[0]
  assert.deepEqual(retained.fixedMemories, [])
  const exportedClear = api.encodeChatBackup([cleared], new Map([[source.id, original]]))
  const [clearImported] = await api.decodeChatBackup(exportedClear)
  assert.deepEqual(clearImported.fixedMemories, [])
  const overwritten = api.mergeChatBackup(history(restored), [clearImported]).history.sessions[0]
  assert.deepEqual(overwritten.fixedMemories, [])
  assert.equal(overwritten.fixedMemoriesUpdatedAt, cleared.fixedMemoriesUpdatedAt)
})

test('edited reply thinking stays private, including when sharing a re-imported ZIP', async () => {
  const { api, fileIo, load } = archiveEnv()
  const ctx = context()
  fileIo.dirs.add(ctx.filesDir)
  const row = conversation(api, 1, 'PRIVATE_DRAFT')
  row.messages[1].reasoning = 'PRIVATE_THOUGHT'
  const edit = load('./NativeReplyEdit')
  const changed = edit.applyNativeReplyEdit(row, edit.nativeReplyEditScope(row, row.messages[1].id), 'PUBLIC_RESULT')
  const [loaded] = await api.decodeChatBackup(api.encodeChatBackup([changed]))
  assert.equal(loaded.messages[1].reasoning, 'PRIVATE_THOUGHT')
  assert.equal(loaded.messages[1].replyEdit.original, 'PRIVATE_DRAFT')
  for (const source of [changed, loaded, api.buildFilteredConversationForRounds(loaded, [0], 'en-US')]) {
    const path = ctx.filesDir + '/shared.zip'
    await new api.NativeChatBackup().exportSessionsToPath(ctx, [source], path)
    const { raw } = await contents(api, fileIo.data.get(path), source)
    assert.doesNotMatch(JSON.stringify(raw), /PRIVATE_THOUGHT|PRIVATE_DRAFT|original/)
    assert.deepEqual(raw.messages[1].fragments, [{ type: 'RESPONSE', content: 'PUBLIC_RESULT' }])
    const [publicCopy] = await api.decodeChatBackup(fileIo.data.get(path))
    if (source === loaded) {
      for (const [local, imported] of [[publicCopy, loaded], [loaded, publicCopy]]) {
        const merged = api.mergeChatBackup(history(local), [imported]).history.sessions[0]
        assert.equal(merged.messages[1].reasoning, 'PRIVATE_THOUGHT')
        assert.equal(merged.messages[1].replyEdit.original, 'PRIVATE_DRAFT')
        const [roundTrip] = await api.decodeChatBackup(api.encodeChatBackup([merged]))
        assert.equal(roundTrip.messages[1].reasoning, 'PRIVATE_THOUGHT')
      }
    }
  }
})

test('identical sibling messages recover private fields only for a one-to-one revision match', async () => {
  const { api } = archiveEnv()
  const row = conversation(api, 1, '同一句回复')
  const a = row.messages[1]
  row.messages.push({ ...a, id: randomUUID() }, { ...a, id: randomUUID() })
  a.replyEdit = { edited_at: 1700000111111, original: 'first-A' }
  a.reasoning = 'thought-A'
  row.messages[2].replyEdit = { edited_at: 1700000222222, original: 'first-B' }
  row.messages[2].reasoning = 'thought-B'
  const visible = structuredClone(row)
  for (const m of visible.messages.slice(1)) {
    if (m.replyEdit) delete m.replyEdit.original
    m.reasoning = ''
  }
  const [first, second] = visible.messages.slice(1)
  visible.messages.splice(1, 2, second, first)
  const merged = api.mergeChatBackup(history(visible), [row]).history.sessions[0]
  assert.deepEqual(merged.messages.slice(1).map(m => [m.replyEdit?.original, m.reasoning]),
    [['first-B','thought-B'], ['first-A','thought-A'], [undefined,'']])
  const superset = api.appendBranch(visible, second.id, [
    api.createConversationMessage('user','继续',''), api.createConversationMessage('assistant','好','',Date.now(),'done')])
  const upgraded = api.mergeChatBackup(history(row), [superset]).history.sessions[0]
  assert.equal(upgraded.messages.length, 6)
  assert.deepEqual(upgraded.messages.slice(1,4).map(m => [m.replyEdit?.original, m.reasoning]),
    [['first-B','thought-B'], ['first-A','thought-A'], [undefined,'']])
  const ambiguous = structuredClone(visible)
  ambiguous.messages[1].replyEdit.edited_at = ambiguous.messages[2].replyEdit.edited_at
  for (const m of ambiguous.messages.slice(1)) m.id = randomUUID()
  const skipped = api.mergeChatBackup(history(ambiguous), [row]).history.sessions[0]
  assert.equal(skipped.messages.filter(m => m.replyEdit?.original || m.reasoning).length, 0)
})

test('external source cards and provider tags survive ZIP import, storage and re-export without query credentials', async () => {
  const { api, load } = archiveEnv()
  const ctx = context()
  const row = conversation(api, 2, '引用 [citation:1]')
  const credential = { apiKey: 'SEARCH_SECRET', provider: 'custom', endpoint: 'https://tools.invalid/find' }
  const sources = load('./NativeSearchTools').parseNativeSearchResults(JSON.stringify({
    results: [{ title: '例子 🐉', url: 'https://source.invalid/1', snippet: '文献摘要' }],
  }), credential)
  Object.assign(row.messages[1], { search: true, searchProvider: 'custom', sources })
  Object.assign(row.messages[3], { search: true, searchProvider: 'brave', sources })
  const [loaded] = await api.decodeChatBackup(api.encodeChatBackup([row]))
  await new api.NativeChatStorage().saveConversations(ctx, history(loaded))
  const cold = await new api.NativeChatStorage().loadSelectedConversation(ctx, loaded.id)
  assert.equal(cold.messages[1].searchProvider, 'custom')
  assert.equal(cold.messages[3].searchProvider, 'brave')
  assert.equal(cold.messages[1].sources[0].snippet, '文献摘要')
  for (const source of [row, loaded, cold, api.buildFilteredConversationForRounds(cold, [0], 'zh-CN')]) {
    const { raw } = await contents(api, api.encodeChatBackup([source]), source)
    assert.doesNotMatch(JSON.stringify(raw), /tools\.invalid|SEARCH_SECRET/)
    const tools = raw.messages[1].fragments.filter(m => m.type === 'TOOL_SEARCH')
    assert.equal(tools.length, 1)
    assert.equal(tools[0].nuwa_search_provider, 'custom')
    assert.deepEqual(tools[0].queries, [])
    assert.equal(tools[0].results[0].url, 'https://source.invalid/1')
    assert.equal(tools[0].results[0].title, '例子 🐉')
  }
})

test('reply edits expose only attribution in public ZIPs and preserve the first draft across private re-imports', async () => {
  const { api, fileIo, load } = archiveEnv()
  const edit = load('./NativeReplyEdit')
  const ctx = context()
  const row = conversation(api, 2, '本轮回答')
  const target = row.messages[1]
  target.content = 'FIRST_PRIVATE_DRAFT'
  const changed = edit.applyNativeReplyEdit(row, edit.nativeReplyEditScope(row, target.id), '修改正文', 1700000010000)
  const bytes = api.encodeChatBackup([changed])
  if (process.env.NUWA_EDIT_OUTPUT) writeFileSync(process.env.NUWA_EDIT_OUTPUT, bytes)
  const { raw, repack } = await contents(api, bytes, row)
  const meta = { edited_at: 1700000010000, original: target.content }
  assert.deepEqual(raw.messages[1].nuwa_reply_edit, meta)
  assert.deepEqual(raw.messages[1].fragments, [{ type: 'RESPONSE', content: '修改正文' }])
  const [imported] = await api.decodeChatBackup(bytes)
  assert.deepEqual(imported.messages[1].replyEdit, meta)
  const backup = new api.NativeChatBackup()
  fileIo.dirs.add(ctx.filesDir)
  for (const source of [changed, imported, api.buildFilteredConversationForRounds(imported, [0], 'en-US')]) {
    const path = ctx.filesDir + '/public.zip'
    await backup.exportSessionsToPath(ctx, [source], path)
    const shared = fileIo.data.get(path)
    const { raw: out } = await contents(api, shared, source)
    assert.doesNotMatch(JSON.stringify(out), /FIRST_PRIVATE_DRAFT|original/)
    assert.deepEqual(out.messages[1].nuwa_reply_edit, { edited_at: meta.edited_at })
    const [publicCopy] = await api.decodeChatBackup(shared)
    assert.deepEqual(publicCopy.messages[1].replyEdit, { edited_at: meta.edited_at })
    if (source === imported) {
      const upgraded = api.mergeChatBackup(history(publicCopy), [imported]).history.sessions[0]
      assert.deepEqual(upgraded.messages[1].replyEdit, meta)
      assert.deepEqual(api.mergeChatBackup(history(imported), [publicCopy]).history.sessions[0].messages[1].replyEdit, meta)
    }
  }
  const restored = edit.applyNativeReplyEdit(imported, edit.nativeReplyEditScope(imported, '2'), target.content)
  const after = await contents(api, api.encodeChatBackup([restored]), restored)
  assert.equal(after.raw.messages[1].nuwa_reply_edit, undefined)
  assert.equal(after.raw.messages[1].fragments[0].content, target.content)
  raw.messages[0].nuwa_reply_edit = meta
  raw.messages[1].nuwa_reply_edit = { ...meta, original: 'x'.repeat(32769), ignored: 'must not escape' }
  raw.messages[3].nuwa_reply_edit = { edited_at: -8, original: 'bad' }
  const [bad] = await api.decodeChatBackup(repack())
  assert.equal(bad.messages[0].replyEdit, undefined)
  assert.deepEqual(bad.messages[1].replyEdit, { edited_at: meta.edited_at })
  assert.equal(bad.messages[3].replyEdit, undefined)
  const cleaned = (await contents(api, api.encodeChatBackup([bad]), bad)).raw.messages
  assert.deepEqual(cleaned.map(m => m.nuwa_reply_edit), [undefined, { edited_at: meta.edited_at }, undefined, undefined])
  assert.doesNotMatch(JSON.stringify(cleaned), /must not escape|"bad"|xxx/)
})

if (process.env.NUWA_FIXED_FIXTURE) {
  test('portable fixed memories retain all four kinds and original media through a foreign backup round trip', async () => {
    const { api } = archiveEnv()
    const bytes = Uint8Array.from(readFileSync(process.env.NUWA_FIXED_FIXTURE))
    const [source] = await api.decodeChatBackup(bytes)
    const before = await contents(api, bytes, source)
    assert.deepEqual(source.fixedMemories.map(item => item.kind).sort(), ['manual', 'message', 'rule', 'summary'])
    assert.deepEqual(JSON.parse(JSON.stringify(source.fixedMemories)), before.raw.nuwa_fixed_memories)
    assert.equal(source.fixedMemoriesUpdatedAt, before.raw.nuwa_fixed_memories_updated_at)
    const imported = api.mergeChatBackup({ sessions: [], activeId: null }, [source]).history.sessions[0]
    const output = api.encodeChatBackup([imported])
    const [restored] = await api.decodeChatBackup(output)
    const after = await contents(api, output, restored)
    assert.deepEqual(after.raw.nuwa_fixed_memories, before.raw.nuwa_fixed_memories)
    assert.equal(after.raw.nuwa_fixed_memories_updated_at, before.raw.nuwa_fixed_memories_updated_at)
    assert.deepEqual(restored.fixedMemories, source.fixedMemories)
    assert.equal(after.docs.length, before.docs.length)
    for (const file of before.docs) {
      const copy = after.docs.find(item => item.id === file.id)
      const originalBytes = before.entries.find(entry => entry.name === file.export_path).data
      const copiedBytes = after.entries.find(entry => entry.name === copy.export_path).data
      assert.deepEqual(Buffer.from(copiedBytes), Buffer.from(originalBytes))
    }
    if (process.env.NUWA_FIXED_ROUNDTRIP) writeFileSync(process.env.NUWA_FIXED_ROUNDTRIP, output)
  })
}
