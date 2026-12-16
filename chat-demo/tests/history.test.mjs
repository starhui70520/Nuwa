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

test('W2 ambiguous sibling paths are kept as separate branches', () => {
  const local = conversation('ambiguous', 1)
  const longer = conversation('ambiguous', 2)
  for (const item of [local, longer]) {
    item.messages.push({ ...item.messages[1], id: 'repeated', selectedChildId: undefined })
  }
  assert.equal(planHistoryMerge(local, longer).kind, 'fork')
})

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
