/**
 * 模块职责：会话延迟写入队列（SessionWrites）、跨标签页归档合并缓存失效、消息重编号与分叉检测、附件字节级碰撞去重、原生保险库（SessionVault）防幽灵复活及 `postMessage` 迁移桥安全边界测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`、`idb` 与 Node `zlib`，覆盖 `db.ts`、`store.ts`、`sessionWrites.ts`、
 * `compaction.ts`、`toArchive.ts`、`schema.ts`、`toLocal.ts`、`merge.ts`、`migrationBridge.ts` 与 `drafts.ts`。
 * 核心约束：
 * 1. `SessionWrites` 在落盘失败后必须保留最新会话体与历次累积的全部附件 Blob，并在任何合并事务（`flushForMerge`）前强制重刷成功；
 * 2. 附件 ID 碰撞合并时逐字节比对（含比对期间并发篡改防护），字节不同则重分配新文件 ID 或触发会话分叉（`fork`），绝不覆盖既有会话的原件；
 * 3. 原生 `SessionVault` 删除失败或遇到旧版静默插件时，必须在本地持久化待清理墓碑（pending vault cleanup），杜绝冷启动时已删对话从保险库幽灵复活；
 * 4. `window.postMessage` 迁移桥严格校验同源 `origin`、`event.source === window` 与合法 UUID `requestId`，且仅回传脱敏后的固定错误分类码。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { crc32, deflateSync } from 'node:zlib'
import { openDB } from 'idb'
import { attachment, conversation, memory, native } from './fixtures.mjs'

const db = await import('../src/services/chat/db.ts')
const store = await import('../src/services/chat/store.ts')
const { SessionWrites } = await import('../src/services/chat/sessionWrites.ts')
const { projectContextItems } = await import('../src/services/chat/compaction.ts')
const { toSessionFile } = await import('../src/services/chat/history/toArchive.ts')
const { readSessionFile } = await import('../src/services/chat/history/schema.ts')
const { toLocalSession } = await import('../src/services/chat/history/toLocal.ts')
const { planHistoryMerge } = await import('../src/services/chat/history/merge.ts')
const { receiveZipMessage } = await import('../src/services/chat/migrationBridge.ts')
const { BackupError } = await import('../src/services/chat/history/errors.ts')
const { getDraft, setDraftText, clearDraft } = await import('../src/services/chat/drafts.ts')

const roundTrip = (value) =>
  toLocalSession(readSessionFile(JSON.parse(JSON.stringify(toSessionFile(value, () => null)))))
    .session
const tick = () => new Promise((resolve) => setImmediate(resolve))

/** 验证单次 IndexedDB 写入配额失败的脏会话即使在内存详情缓存被清空后，仍会在无关归档合并前自动重试落盘。 */
test('W1 failed write is retried before an unrelated merge, even with no detail cache', async () => {
  const id = 'dirty'
  await db.saveSession(conversation(id, 1))
  const dirty = conversation(id, 2)
  store.useChatStore.setState({ ready: true, sessionCache: { [id]: dirty } })
  let attempts = 0
  const original = IDBObjectStore.prototype.put
  IDBObjectStore.prototype.put = function (...args) {
    if (this.name === 'sessions' && ++attempts === 1) {
      throw new DOMException('test failure', 'QuotaExceededError')
    }
    return original.apply(this, args)
  }
  try {
    store.renameSession(id, 'latest')
    await tick()
    store.useChatStore.setState({ sessionCache: {} })
    await store.mergeHistory(() => db.addStagingSession(conversation('other', 1)))
    const cold = await openDB('chat-demo')
    const saved = await cold.get('sessions', id)
    cold.close()
    assert.equal(saved.title, 'latest')
    assert.equal(saved.messages.length, 4)
    assert.ok(attempts >= 2)
  } finally {
    IDBObjectStore.prototype.put = original
  }
})

/** 验证串行写入队列在连续瞬态故障下合并最新会话快照并完整保留多批次入队的全部附件原件。 */
test('W1 serial writes retain the latest body and all attachment originals across failures', async () => {
  let release
  const first = new Promise((resolve) => {
    release = resolve
  })
  let attempts = 0
  const writes = new SessionWrites(
    async (value, files) => {
      if (++attempts === 1) await first
      if (attempts <= 2) throw new Error('transient')
      await db.saveSession(value, files)
    },
    () => false,
    () => {},
    () => {}
  )
  writes.enqueue(conversation('queued', 1), [{ id: 'first', blob: new Blob(['a']) }])
  writes.enqueue(conversation('queued', 2), [{ id: 'second', blob: new Blob(['b']) }])
  release()
  await assert.rejects(writes.flushForMerge(), /Unsaved/)
  assert.equal(await writes.file('queued', 'first').text(), 'a')
  assert.equal(await writes.file('queued', 'second').text(), 'b')
  await writes.flushForMerge()
  assert.equal(writes.has('queued'), false)
  assert.equal((await db.loadSession('queued')).messages.length, 4)
  assert.equal(await (await db.loadFile('first')).text(), 'a')
  assert.equal(await (await db.loadFile('second')).text(), 'b')
})

/** 验证另一标签页已提前合入的归档在本标签页触发零新增合并时，自动淘汰过期详情缓存且无损保留正在输入的草稿。 */
test('an archive already applied in a second tab invalidates stale detail without losing drafts', async () => {
  const id = 'other-tab'
  const old = conversation(id, 1)
  const updated = conversation(id, 3)
  const inactive = conversation('other-tab-inactive', 1)
  await db.saveSession(old)
  await db.saveSession(inactive)
  store.useChatStore.setState({
    activeId: id, ready: true, sessions: await db.loadSessionSummaries(),
    sessionCache: { [id]: old, [inactive.id]: inactive },
  })
  setDraftText(id, 'still typing')
  setDraftText(inactive.id, 'hidden draft')
  await db.saveSession(updated)
  await db.saveSession(conversation(inactive.id, 4))
  const imported = await store.mergeHistory(() => db.addStagingSession(roundTrip(updated)))
  assert.equal(imported, 0)
  await db.loadSession(id)
  assert.equal(store.useChatStore.getState().sessionCache[id]?.messages.length, 6)
  assert.equal(store.useChatStore.getState().sessionCache[inactive.id], undefined)
  assert.equal(getDraft(id).text, 'still typing')
  assert.equal(getDraft(inactive.id).text, 'hidden draft')
  store.renameSession(id, 'updated after import')
  await db.loadSession(id)
  assert.equal((await db.loadSession(id)).messages.length, 6)
  clearDraft(id)
  clearDraft(inactive.id)
  store.newChat()
})

/** 验证归档导入重编号消息 ID 时同步更新启用与已停用的压缩记忆起止锚点及消息级 `usage` 统计。 */
test('W2 archive renumbering preserves active and disabled memories, including colliding IDs', async () => {
  const local = conversation('tree', 20)
  local.compactions = [memory(1, 10), { ...memory(11, 13), disabled: true }]
  local.messages[0].id = '32'
  local.rootMessageId = '32'
  local.messages[1].parentId = '32'
  local.compactions[0].startMessageId = '32'
  local.messages[1].usage = { input_tokens: 125 }
  await db.saveSession(local)
  await db.addStagingSession(roundTrip(conversation('tree', 21)))
  const result = await db.mergeStaging()
  assert.equal(result.importedCount, 1)
  const merged = await db.loadSession('tree')
  assert.equal(merged.compactions[0].startMessageId, '1')
  assert.equal(merged.compactions[1].endMessageId, '26')
  assert.equal(merged.messages[1].usage.input_tokens, 125)
  const projection = projectContextItems(merged.messages, merged.compactions)
  assert.equal(projection.filter((item) => item.type === 'compaction').length, 1)
  assert.equal(projection.filter((item) => item.type === 'round').length, 11)
})

/** 合并阶段按暂存批次报告真实进度，避免大归档写库时界面长期停在静态文案。 */
test('history merge reports bounded progress for each staging batch', async () => {
  await db.addStagingSession(roundTrip(conversation('progress-a', 1)))
  await db.addStagingSession(roundTrip(conversation('progress-b', 1)))
  await db.addStagingSession(roundTrip(conversation('progress-c', 1)))
  const events = []
  const result = await db.mergeStaging(1, undefined, [], (progress) => events.push(progress))
  assert.equal(result.importedCount, 3)
  assert.deepEqual(events.map(({ done, total }) => [done, total]), [
    [1, 3],
    [2, 3],
    [3, 3],
  ])
})

/** 验证含重复或歧义兄弟节点的分支历史无法线性扩展时安全退化为独立分叉（`fork`）。 */
test('W2 ambiguous sibling paths are kept as separate branches', () => {
  const local = conversation('ambiguous', 1)
  const longer = conversation('ambiguous', 2)
  for (const item of [local, longer]) {
    item.messages.push({ ...item.messages[1], id: 'repeated', selectedChildId: undefined })
  }
  assert.equal(planHistoryMerge(local, longer).kind, 'fork')
})

/** 生成指定红色通道像素值的最小合法 1x1 PNG Blob，用于构造同尺寸不同字节内容的碰撞测试图像。 */
function png(red) {
  const uint = (n) => {
    const bytes = Buffer.alloc(4)
    bytes.writeUInt32BE(n)
    return bytes
  }
  const chunk = (name, data) => {
    const payload = Buffer.concat([Buffer.from(name), data])
    return Buffer.concat([uint(data.length), payload, uint(crc32(payload))])
  }
  return new Blob(
    [
      Buffer.from('89504e470d0a1a0a', 'hex'),
      chunk('IHDR', Buffer.concat([uint(1), uint(1), Buffer.from([8, 2, 0, 0, 0])])),
      chunk('IDAT', deflateSync(Buffer.from([0, red, 0, 0]), { level: 0 })),
      chunk('IEND', Buffer.alloc(0)),
    ],
    { type: 'image/png' }
  )
}
const bytes = async (blob) => Buffer.from(await blob.arrayBuffer())

/** 遍历相同字节、不同字节、导入包缺原件与本地缺原件四种场景，验证重复导入、增量扩展与字节冲突自动分叉的不变量。 */
for (const kind of ['shared', 'different', 'missing', 'missing-local']) {
  test('W3 repeat and extend an imported branch with a ' + kind + ' original', async () => {
    const localImage = png(10)
    const incoming = kind === 'missing' ? undefined : kind === 'different' ? png(30) : png(10)
    const file = attachment('source-' + kind, localImage.size)
    const id = 'branch-' + kind
    const owner = conversation('owner-' + kind, 2, { file })
    await db.saveSession(owner, kind === 'missing-local' ? [] : [{ id: file.id, blob: localImage }])
    const merge = async (count, blob = incoming) => {
      await db.addStagingSession(roundTrip(conversation(id, count, { file })))
      if (blob) await db.saveStagingFiles([{ id: file.id, blob }])
      return db.mergeStaging()
    }
    assert.equal((await merge(2)).importedCount, 1)
    const branch = await db.loadSession(id)
    const localId = branch.messages[0].files[0].id
    if (kind === 'shared') assert.equal(localId, file.id)
    else assert.notEqual(localId, file.id)
    if (incoming) assert.deepEqual(await bytes(await db.loadFile(localId)), await bytes(incoming))
    else assert.equal(await db.loadFile(localId), undefined)
    branch.compactions = [{ ...memory(1, 1, 'my edits'), startMessageId: '1', endMessageId: '2' }]
    await db.saveSession(branch)
    assert.equal((await merge(2)).importedCount, 0)
    assert.equal((await merge(3)).importedCount, 1)
    assert.equal((await merge(3)).importedCount, 0)
    const extended = await db.loadSession(id)
    assert.equal(extended.messages.length, 6)
    assert.equal(extended.compactions[0].summary, 'my edits')
    assert.equal(extended.messages[0].files[0].id, localId)
    assert.equal(extended.title, id)
    await db.addStagingSession(roundTrip(extended))
    if (incoming) await db.saveStagingFiles([{ id: localId, blob: incoming }])
    assert.equal((await db.mergeStaging()).importedCount, 0, 'the local re-export also matches')
    if (kind === 'different') {
      const result = await merge(4, localImage)
      assert.equal(result.changedSessionIds.length, 2, 'different bytes must fork on extension')
      assert.equal((await db.loadSession(id)).messages.length, 6)
      assert.deepEqual(await bytes(await db.loadFile(localId)), await bytes(incoming))
    }
    if (kind === 'missing-local') assert.equal(await db.loadFile(file.id), undefined)
    else assert.deepEqual(await bytes(await db.loadFile(file.id)), await bytes(localImage))
  })
}

/** 验证字节比对异步间隙若原文件被并发替换，新导入会话不得借用已被篡改的旧文件 ID。 */
test('W3 same-size original replaced during the byte check cannot be borrowed by a new session', async (t) => {
  const original = png(10)
  const replacement = png(30)
  const file = attachment('changing-source', original.size)
  await db.saveSession(conversation('changing-a', 1, { file }), [{ id: file.id, blob: original }])
  await db.addStagingSession(roundTrip(conversation('changing-b', 1, { file })))
  await db.saveStagingFiles([{ id: file.id, blob: original }])
  const read = Blob.prototype.arrayBuffer
  let changed = false
  t.mock.method(Blob.prototype, 'arrayBuffer', async function () {
    if (!changed) {
      changed = true
      await db.saveFiles([{ id: file.id, blob: replacement }])
    }
    return read.call(this)
  })
  await db.mergeStaging()
  assert.equal(changed, true)
  const localId = (await db.loadSession('changing-b')).messages[0].files[0].id
  assert.notEqual(localId, file.id)
  assert.deepEqual(await bytes(await db.loadFile(localId)), await bytes(original))
  assert.deepEqual(await bytes(await db.loadFile(file.id)), await bytes(replacement))
})

/** 验证被跳过的重复会话绝不篡改既有附件原件，且同 ID 不同内容的附件仅为新会话重写独立文件引用。 */
test('W3 skipped history never replaces originals. Accepted collisions only rewrite imported references', async () => {
  const old = png(10)
  const next = png(30)
  assert.equal(old.size, next.size)
  const file = attachment('collision', old.size)
  const local = conversation('local', 1, { file })
  await db.saveSession(local, [{ id: file.id, blob: old }])
  await db.addStagingSession(roundTrip(local))
  await db.saveStagingFiles([
    { id: file.id, blob: next },
    { id: 'orphan', blob: next },
  ])
  assert.equal((await db.mergeStaging()).importedCount, 0)
  assert.deepEqual(await bytes(await db.loadFile(file.id)), await bytes(old))
  assert.equal(await db.loadFile('orphan'), undefined)
  await db.addStagingSession(conversation('other-file', 1, { file }))
  await db.saveStagingFiles([{ id: file.id, blob: next }])
  await db.mergeStaging()
  const newId = (await db.loadSession('other-file')).messages[0].files[0].id
  assert.notEqual(newId, file.id)
  assert.deepEqual(await bytes(await db.loadFile(newId)), await bytes(next))
  await db.deleteSession('other-file')
  assert.equal(await db.loadFile(newId), undefined)
  assert.deepEqual(await bytes(await db.loadFile(file.id)), await bytes(old))
})

/** 验证 `loadSessionSummaries` 自动修复缺失或悬空的摘要索引行，且批量更新原子同步主表与摘要表。 */
test('partial and stale indexes are repaired, bulk writes update references atomically', async () => {
  const conn = await openDB('chat-demo')
  await conn.delete('sessionSummaries', 'dirty')
  await conn.put('sessionSummaries', { id: 'stale', fileIds: [] })
  const summaryIds = (await db.loadSessionSummaries()).map((s) => s.id)
  assert.equal(summaryIds.includes('dirty'), true)
  assert.equal(summaryIds.includes('stale'), false)
  await db.bulkUpdateSessions((value) =>
    value.id === 'dirty' ? { ...value, title: 'changed' } : null
  )
  assert.equal((await conn.get('sessionSummaries', 'dirty')).title, 'changed')
  conn.close()
})

/** 验证原生 `SessionVault` 清理报错或旧壳静默返回时保留待清理标记，阻止冷启动从保险库恢复已删除或已清空的会话。 */
test('W6 cleanup failure and old silent plugins cannot restore deleted chats after a cold reload', async () => {
  native.enabled = true
  try {
    const item = conversation('vault', 1)
    await db.saveSession(item)
    db.flushPendingVaultMirrors()
    await tick()
    assert.equal(native.files.has(item.id), true)
    native.failure = 'legacy'
    await db.deleteSession(item.id)
    assert.equal(db.hasPendingVaultCleanup(), true)
    const cold = await import('../src/services/chat/db.ts?cold')
    assert.equal(await cold.loadSession(item.id), undefined)
    assert.equal(
      (await cold.loadSessionSummaries()).some((s) => s.id === item.id),
      false
    )
    native.failure = 'error'
    native.files.set('vault-only', JSON.stringify(conversation('vault-only', 1)))
    await db.clearStaging()
    await db.commitStaging()
    const again = await import('../src/services/chat/db.ts?again')
    assert.deepEqual(await again.loadSessionSummaries(), [])
    assert.equal(await again.loadSession('vault-only'), undefined)
    assert.equal(again.hasPendingVaultCleanup(), true)
    native.failure = 'none'
    await again.retryVaultCleanup()
    assert.equal(again.hasPendingVaultCleanup(), false)
    assert.equal(native.files.size, 0)
    native.files.set('valid', JSON.stringify(conversation('valid', 1)))
    assert.deepEqual(
      (await again.loadSessionSummaries()).map((s) => s.id),
      ['valid']
    )
  } finally {
    native.enabled = false
  }
})

/** 验证 `receiveZipMessage` 严格校验消息来源与 UUID 请求号、仅在落库完成后回复一次，并将内部异常映射为安全错误枚举。 */
test('migration replies once after commit and exports only safe error categories', async () => {
  const results = []
  const origin = 'http://localhost:8090'
  const requestId = crypto.randomUUID()
  globalThis.window = { location: { origin }, postMessage: (...args) => results.push(args) }
  const event = {
    source: window,
    origin,
    data: { type: 'dsapp:import-zip', payload: new Uint8Array(1), requestId },
  }
  try {
    const probe = { ...event, data: { type: 'dsapp:import-probe', requestId } }
    const neverImport = async () => assert.fail('probe must not open an archive')
    await receiveZipMessage({ ...probe, source: {} }, neverImport)
    await receiveZipMessage({ ...probe, data: { ...probe.data, requestId: 'invalid' } }, neverImport)
    assert.equal(results.length, 0)
    await receiveZipMessage(probe, neverImport)
    assert.deepEqual(results.shift(), [{ type: 'dsapp:import-ready', requestId }, origin])
    let release
    const pending = receiveZipMessage(
      event,
      () =>
        new Promise((resolve) => {
          release = resolve
        })
    )
    assert.equal(results.length, 0)
    release(0)
    await pending
    assert.deepEqual(results.shift(), [
      { type: 'dsapp:import-result', ok: true, requestId, importedCount: 0 },
      origin,
    ])
    for (const [error, reason] of [
      [new BackupError('backupInvalidJson'), 'invalid-archive'],
      [new DOMException('private', 'QuotaExceededError'), 'storage-full'],
      [new Error('History import is already in progress'), 'busy'],
      [new Error('private'), 'import-failed'],
    ]) {
      await receiveZipMessage(event, async () => {
        throw error
      })
      assert.deepEqual(results.shift(), [
        { type: 'dsapp:import-result', requestId, ok: false, reason },
        origin,
      ])
    }
    let count = 0
    const record = async () => ++count
    await receiveZipMessage({ ...event, source: {} }, record)
    await receiveZipMessage({ ...event, origin: 'https://elsewhere.invalid' }, record)
    await receiveZipMessage({ ...event, data: { ...event.data, requestId: undefined } }, record)
    assert.equal(count, 1)
    assert.equal(results.length, 0)
  } finally {
    delete globalThis.window
  }
})

/** 验证挂起写入队列执行 `transformPending` 批量停用压缩记忆时不会丢失已入队的附件原件。 */
test('pending snapshot follows bulk memory changes without losing original files', async () => {
  const session = conversation('disable-pending', 3)
  session.autoCompact = true
  session.compactions = [memory(1, 2)]
  let paused = true
  const writes = new SessionWrites(
    db.saveSession,
    () => paused,
    () => {},
    () => {}
  )
  writes.enqueue(session, [{ id: 'disable-pending-file', blob: new Blob(['kept']) }])
  const { disableAllCompactions } = await import('../src/services/chat/compaction.ts')
  writes.transformPending((item) => disableAllCompactions(item))
  paused = false
  await writes.flushForMerge()
  const saved = await db.loadSession(session.id)
  assert.equal(saved.autoCompact, false)
  assert.equal(saved.compactions[0].disabled, true)
  assert.equal(await (await db.loadFile('disable-pending-file')).text(), 'kept')
})

/** 验证单事务内任一附件克隆失败（`DataCloneError`）时，同批其余附件、会话正文与摘要索引全部原子回滚。 */
test('a failed file write aborts every original, the body and the index together', async () => {
  const before = conversation('atomic-failure', 1)
  await db.saveSession(before)
  const originals = [
    { id: 'first-atomic', blob: new Blob(['discard']) },
    { id: 'invalid', blob: () => 0 },
  ]
  await assert.rejects(db.saveSession(conversation(before.id, 3), originals), {
    name: 'DataCloneError',
  })
  assert.equal(await db.loadFile('first-atomic'), undefined)
  assert.equal((await db.loadSession(before.id)).messages.length, 2)
  const cold = await openDB('chat-demo')
  assert.equal((await cold.get('sessionSummaries', before.id)).updatedAt, before.updatedAt)
  cold.close()
})

/** RG-28：增量导入遇到附件 ID 碰撞而改号时，同步重写分类映射键与 rule_replace 目标；旧归档键仍可凭 archiveSourceId 查找。 */
test('RG-28 colliding attachment IDs rewrite compaction docTypes and rule_replace targets', async () => {
  const { cacheCompactionDocText, clearCompactionDocTextCache } = await import(
    '../src/services/chat/compaction.ts'
  )
  const docs = [
    { ...attachment('rule-old'), name: 'old.md', mimeType: 'text/markdown', isImage: false },
    { ...attachment('rule-new'), name: 'new.md', mimeType: 'text/markdown', isImage: false },
    { ...attachment('ref-doc'), name: 'ref.md', mimeType: 'text/markdown', isImage: false },
  ]
  const owner = conversation('resumer-doc-owner', 1)
  owner.messages[0].files = docs.map((file) => ({ ...file, id: file.id + '-local' }))
  const localSources = new Set(owner.messages[0].files.map((file) => file.id))
  // 让本地摘要占用完全相同的原始 ID，迫使导入端为碰撞的附件分配新 ID。
  owner.messages[0].files = docs.map((file) => ({ ...file }))
  await db.saveSession(owner)
  assert.ok(localSources.size === 3)
  const incoming = conversation('resumer-doc-import', 2)
  incoming.messages[0].files = docs.map((file) => ({ ...file }))
  incoming.compactions = [
    {
      ...memory(1, 2, '规则记忆'),
      docTypes: {
        'rule-old': 'rule_or_persona',
        'rule-new': 'rule_replace:rule-old',
        'ref-doc': 'reference',
      },
    },
  ]
  await db.addStagingSession(incoming)
  await db.saveStagingFiles(
    docs.map((file) => ({ id: file.id, blob: new Blob(['imported:' + file.id]) }))
  )
  const result = await db.mergeStaging()
  assert.equal(result.importedCount, 1)
  const merged = await db.loadSession(incoming.id)
  const mapped = Object.fromEntries(
    merged.messages[0].files.map((file) => [file.archiveSourceId, file.id])
  )
  for (const file of docs) {
    assert.ok(mapped[file.id])
    assert.notEqual(mapped[file.id], file.id)
  }
  assert.deepEqual(merged.compactions[0].docTypes, {
    [mapped['rule-old']]: 'rule_or_persona',
    [mapped['rule-new']]: `rule_replace:${mapped['rule-old']}`,
    [mapped['ref-doc']]: 'reference',
  })

  // 旧归档记录仍以改号前的键保存分类时，compaction 通过 archiveSourceId 继续识别规则原文锚定。
  const ruleText = '这是一份必须逐字保留的全局写作规则。'.repeat(4)
  clearCompactionDocTextCache()
  cacheCompactionDocText(mapped['rule-old'], ruleText)
  try {
    const legacySpan = {
      ...merged.compactions[0],
      docTypes: { 'rule-old': 'rule_or_persona' },
    }
    const projection = projectContextItems(merged.messages, [legacySpan])
    assert.equal(projection[0].type, 'compaction')
    assert.equal(projection[0].span.title, '全局规则与设定原文锚定')
    assert.ok(projection[0].span.summary.includes(ruleText))
  } finally {
    clearCompactionDocTextCache()
  }
})
