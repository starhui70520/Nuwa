import test from 'node:test'
import assert from 'node:assert/strict'
import { deflateRawSync } from 'node:zlib'
import { attachment, conversation } from './fixtures.mjs'

const db = await import('../src/services/chat/db.ts')
const { useChatStore } = await import('../src/services/chat/store.ts')
const { importHistory, clearHistory } = await import('../src/services/chat/backup.ts')
const { exportArchive } = await import('../src/services/chat/history/exportArchive.ts')
const { archiveFooter, checkExtra } = await import('../src/services/chat/history/zipFormat.ts')
const { readArchive, skipEntry, readEntryText } =
  await import('../src/services/chat/history/zipReader.ts')
const { writeArchive } = await import('../src/services/chat/history/zipWriter.ts')
const { visitIndex } = await import('../src/services/chat/history/sessionIndex.ts')
const { toSessionFile } = await import('../src/services/chat/history/toArchive.ts')
const { INDEX_PATH } = await import('../src/services/chat/history/paths.ts')

const file = (part) => new File([part], 'synthetic.zip')
const text = (s) => new TextEncoder().encode(s)

const checkZip = async (archive) => {
  const names = []
  for await (const entry of readArchive(archive)) {
    await skipEntry(entry)
    names.push(entry.path)
  }
  return names
}

test('65,535 distinct entries round trip with a ZIP64 directory count and bounded file reads', async () => {
  assert.equal(archiveFooter(65534, 0, 0).length, 22)
  assert.equal(archiveFooter(65535, 0, 0).length, 98)
  const count = 65535
  const payload = text('test')
  async function* source() {
    for (let i = 0; i < count; i++) yield { name: 'entries/' + i, blob: payload }
  }
  const result = await writeArchive(source())
  const end = new DataView(await result.slice(-98).arrayBuffer())
  assert.equal(end.getUint32(0, true), 0x06064b50)
  assert.equal(end.getBigUint64(24, true), BigInt(count))
  assert.equal(end.getBigUint64(32, true), BigInt(count))
  assert.equal(end.getUint32(56, true), 0x07064b50)
  assert.equal(end.getBigUint64(64, true), BigInt(result.size - 98))
  let calls = 0
  const limited = {
    size: result.size,
    slice(start, end) {
      calls++
      assert.ok(end - start <= 256 * 1024)
      return result.slice(start, end)
    },
  }
  let seen = 0
  for await (const entry of readArchive(limited)) {
    assert.equal(entry.path, 'entries/' + seen++)
    await skipEntry(entry)
  }
  assert.equal(seen, count)
  assert.ok(calls < 200, 'directory and local records must use independent windows')

  // The last literal ZIP32 count also occurs without a ZIP64 locator.
  let classicReads = 0
  const classic = new Blob([result.slice(0, -98), result.slice(-22)])
  for await (const entry of readArchive(classic)) {
    assert.equal(entry.path, 'entries/' + classicReads++)
    await skipEntry(entry)
  }
  assert.equal(classicReads, count)

  for (const offset of [4, 16, 24, 32, 44, 52, 56, 60, 68, 72, 84, 88, 92]) {
    const tail = new Uint8Array(await result.slice(-98).arrayBuffer())
    tail[offset] ^= 1
    await assert.rejects(checkZip(new Blob([result.slice(0, -98), tail])), { name: 'ArchiveError' })
  }
})

test('ZIP writer keeps collision domains separate and never trusts a caller-supplied ID', async () => {
  const blob = text('body')
  const a = { name: 'manifest.json', blob }
  const b = { name: 'chat_sessions/manifest.json.json', blob, sessionId: 'manifest.json' }
  const c = { name: 'chat_sessions/b.json', blob, sessionId: 'manifest.json' }
  assert.deepEqual(await checkZip(await writeArchive([a, b, c])), [a.name, b.name, c.name])
  await assert.rejects(writeArchive([b, { ...b, sessionId: 'other' }]))
  await assert.rejects(
    writeArchive([
      { name: 'chat_sessions/é.json', blob },
      { name: 'chat_sessions/e\u0301.json', sessionId: 'e\u0301', blob },
    ])
  )
})

test('ZIP64 entry fields keep size, offset, disk, CRC and name checks', async () => {
  const name = text('chat_sessions/条目.json')
  const payload = text('正文')
  const legacy = await writeArchive([{ name: new TextDecoder().decode(name), blob: payload }])
  const raw = new Uint8Array(await legacy.arrayBuffer())
  const dir = 30 + name.length + payload.length
  const local = raw.slice(0, 30 + name.length)
  const central = raw.slice(dir, -22)
  const h = new DataView(local.buffer)
  const c = new DataView(central.buffer)
  h.setUint16(4, 45, true)
  h.setUint32(18, 0xffffffff, true)
  h.setUint32(22, 0xffffffff, true)
  h.setUint16(28, 20, true)
  c.setUint16(6, 45, true)
  c.setUint32(20, 0xffffffff, true)
  c.setUint32(24, 0xffffffff, true)
  c.setUint16(30, 32, true)
  c.setUint16(34, 0xffff, true)
  c.setUint32(42, 0xffffffff, true)
  const extra = (n) => {
    const bytes = new Uint8Array(n)
    const v = new DataView(bytes.buffer)
    v.setUint16(0, 1, true)
    v.setUint16(2, n - 4, true)
    v.setUint32(4, payload.length, true)
    v.setUint32(12, payload.length, true)
    return bytes
  }
  const a = extra(20)
  const b = extra(32)
  const footer = archiveFooter(1, central.length + b.length, dir + a.length)
  const packageZip = () => new Blob([local, a, payload, central, b, footer])
  assert.deepEqual(await checkZip(packageZip()), ['chat_sessions/条目.json'])
  for (const [part, byte] of [
    [a, 4],
    [a, 8],
    [b, 16],
    [b, 24],
    [b, 28],
    [payload, 0],
    [local, 31],
    [central, 8],
    [central, 10],
    [central, 16],
  ]) {
    part[byte] ^= 1
    await assert.rejects(checkZip(packageZip()), { name: 'ArchiveError' })
    part[byte] ^= 1
  }
  assert.throws(() => checkExtra(new Uint8Array([...a, ...a]), 0xffffffff, 0xffffffff))
  await assert.rejects(writeArchive([{ name: '../x', blob: payload }]))
  await assert.rejects(
    writeArchive([
      { name: 'e\u0301', blob: payload },
      { name: 'é', blob: payload },
    ])
  )
})

test('ZIP64 locators, forced fields and 64-bit data descriptors must agree', async () => {
  const body = text('small')
  const src = await writeArchive([{ name: 'x', blob: body }])
  const raw = new Uint8Array(await src.arrayBuffer())
  const local = raw.slice(0, 31)
  const central = raw.slice(31 + body.length, -22)
  const extra = new Uint8Array(20)
  const h = new DataView(local.buffer)
  const c = new DataView(central.buffer)
  const ext = new DataView(extra.buffer)
  const trailer = new Uint8Array(24)
  const desc = new DataView(trailer.buffer)
  h.setUint16(4, 45, true)
  h.setUint16(6, 0x808, true)
  h.setUint32(14, 0, true)
  h.setUint32(18, 0xffffffff, true)
  h.setUint32(22, 0xffffffff, true)
  h.setUint16(28, 20, true)
  c.setUint16(6, 45, true)
  c.setUint16(8, 0x808, true)
  ext.setUint16(0, 1, true)
  ext.setUint16(2, 16, true)
  desc.setUint32(0, 0x08074b50, true)
  desc.setUint32(4, c.getUint32(16, true), true)
  desc.setUint32(8, body.length, true)
  desc.setUint32(16, body.length, true)
  for (const descriptor of [trailer, trailer.subarray(4)]) {
    const offset = local.length + extra.length + body.length + descriptor.length
    const end = archiveFooter(65535, central.length, offset)
    const view = new DataView(end.buffer)
    view.setUint32(24, 1, true)
    view.setUint32(32, 1, true)
    view.setUint32(88, 0xffffffff, true)
    view.setUint32(92, 0xffffffff, true)
    const zip = () => new Blob([local, extra, body, descriptor, central, end])
    assert.deepEqual(await checkZip(zip()), ['x'])
    for (const pos of [4, 8, 12, 16, 20]) {
      trailer[pos] ^= 1
      await assert.rejects(checkZip(zip()), { name: 'ArchiveError' })
      trailer[pos] ^= 1
    }
  }
  await assert.rejects(
    checkZip({
      size: 2 ** 32,
      slice() {
        throw Error('unexpected read')
      },
    }),
    { name: 'ArchiveError' }
  )
})

test('deflated bodies cannot hide extra decoded bytes beyond size and CRC', async () => {
  const body = text('abc')
  const raw = new Uint8Array(await (await writeArchive([{ name: 'x', blob: body }])).arrayBuffer())
  const directory = 31 + body.length
  const local = raw.slice(0, 31)
  const central = raw.slice(directory, -22)
  const h = new DataView(local.buffer)
  const c = new DataView(central.buffer)
  h.setUint16(8, 8, true)
  c.setUint16(10, 8, true)
  const make = (data) => {
    const bytes = deflateRawSync(data)
    h.setUint32(18, bytes.length, true)
    c.setUint32(20, bytes.length, true)
    return new Blob([
      local,
      bytes,
      central,
      archiveFooter(1, central.length, local.length + bytes.length),
    ])
  }
  assert.equal(c.getUint32(16, true), 0x352441c2) // CRC32("abc")
  assert.deepEqual(await checkZip(make(body)), ['x'])
  await assert.rejects(checkZip(make(text('abc' + 'x'.repeat(70000)))), { name: 'ArchiveError' })
})

test('streamed index handles split UTF-8, escapes, nested fields and rejects malformed arrays', async () => {
  const ts = '2024-01-02T03:04:05.000Z'
  const item = {
    id: 'scale-10',
    title: '中"华}山\\{🍉',
    pinned: true,
    message_count: 0,
    inserted_at: ts,
    updated_at: ts,
    extra: [{ a: '}]' }],
  }
  const object = JSON.stringify(item)
  const rows = async (input) => {
    const values = []
    const stream = async function* () {
      for (const n of text(input)) yield new Uint8Array([n])
    }
    await visitIndex({ stream: stream() }, (value) => values.push(value))
    return values
  }
  const parsed = await rows(' \t[\n' + object + ',' + object + '\r]\n')
  assert.equal(parsed.length, 2)
  assert.equal(parsed[1].title, item.title)
  assert.deepEqual(await rows('[]'), [])
  for (const broken of [
    '',
    '{}',
    '[,]',
    '[' + object + ',]',
    '[' + object + object + ']',
    '[' + object,
    '[true]',
    '[{}]',
    '[] []',
    '[]!',
    '[' + object.slice(0, -2) + ']',
  ]) {
    await assert.rejects(rows(broken))
  }
})

test('legacy string IDs, pins and an empty chat survive repeat import and conflicting forks', async () => {
  await clearHistory()
  for (const id of ['', '..', 'missing/file', 'a\\b', 'bad\0name', '\ud800']) {
    await assert.rejects(exportArchive([conversation(id, 1)]), { key: 'backupIncomplete' })
  }
  const a = { ...conversation('scale-10', 2), pinnedAt: 123456789 }
  const b = conversation('scale-108', 0)
  const zip = file(await exportArchive([a, b]))
  assert.equal(await importHistory(zip), 2)
  assert.equal((await db.loadSession(a.id)).pinnedAt, a.pinnedAt)
  assert.equal((await db.loadSession(b.id)).messages.length, 0)
  assert.equal(await importHistory(zip), 0)
  const other = file(await exportArchive([conversation(a.id, 2, { text: 'changed' })]))
  assert.equal(await importHistory(other), 1)
  assert.equal(await importHistory(other), 0)
  const summaries = await db.loadSessionSummaries()
  assert.equal(summaries.length, 3)
  assert.equal(summaries.filter((s) => s.title.startsWith('D分支·')).length, 1)
  await clearHistory()
})

test('repeat imports reuse unchanged summaries but observe edits, additions and deletes from other tabs', async () => {
  await clearHistory()
  const a = conversation('a', 1)
  const b = conversation('b', 1)
  const z = { ...conversation('z', 2), pinnedAt: 234 }
  const archive = file(await exportArchive([z, b, a]))
  assert.equal(await importHistory(archive), 3)
  const prior = useChatStore.getState().sessions
  const ids = prior.map((s) => s.id)
  assert.equal(ids[0], z.id)
  const old = new Map(prior.map((s) => [s.id, s]))
  // Simulate changes in another tab while the current UI has an older snapshot.
  await db.saveSession({ ...(await db.loadSession(a.id)), title: 'renamed' })
  await db.deleteSession(b.id)
  await db.saveSession(conversation('c', 1))
  assert.equal(await importHistory(file(await exportArchive([a, z]))), 0)
  const next = new Map(useChatStore.getState().sessions.map((s) => [s.id, s]))
  assert.equal(next.get(z.id), old.get(z.id))
  assert.notEqual(next.get(a.id), old.get(a.id))
  assert.equal(next.get(a.id).title, 'renamed')
  assert.equal(next.has(b.id), false)
  assert.equal(next.get('c').title, 'c')
  assert.deepEqual(
    prior.map((s) => s.id),
    ids
  )
  await clearHistory()
})

test('NFC file paths keep raw Unicode session keys and attachment references', async () => {
  await clearHistory()
  const id = '对话-e\u0301-🌏'
  const picture = attachment('photo')
  const session = conversation(id, 1, { file: picture })
  const original = new Blob([new Uint8Array([255, 216, 255])])
  const archive = file(await exportArchive([session], new Map([[picture.id, original]])))
  assert.equal(await importHistory(archive), 1)
  assert.equal(await importHistory(archive), 0)
  const local = await db.loadSession(id)
  assert.equal(local.id, id)
  assert.equal(local.messages[0].files[0].mimeType, 'image/jpeg')
  assert.equal((await db.loadFile(picture.id)).size, 3)
  assert.equal(await db.loadSession(id.normalize('NFC')), undefined)
  await assert.rejects(exportArchive([session, conversation(id.normalize('NFC'), 0)]))
  await clearHistory()
})

test('a late index mismatch, abort and quota error roll back all changed rows and staging', async () => {
  await clearHistory()
  const old = conversation('original', 1)
  await db.saveSession(old)
  const archive = file(
    await exportArchive(Array.from({ length: 384 }, (_, i) => conversation('row-' + i, 1)))
  )
  const items = []
  for await (const entry of readArchive(archive)) {
    const content = await readEntryText(entry)
    if (entry.path === INDEX_PATH) {
      const rows = JSON.parse(content)
      rows.at(-1).message_count++
      items.push({ name: entry.path, blob: text(JSON.stringify(rows)) })
    } else items.push({ name: entry.path, blob: text(content) })
  }
  await assert.rejects(importHistory(file(await writeArchive(items))), { key: 'backupIncomplete' })
  const verify = async () => {
    const summaries = await db.loadSessionSummaries()
    assert.deepEqual(
      summaries.map((s) => s.id),
      ['original']
    )
    assert.equal((await db.mergeStaging()).importedCount, 0)
  }
  await verify()
  for (const mode of ['abort', 'quota']) {
    const controller = new AbortController()
    const base = IDBObjectStore.prototype.add
    let written = 0
    IDBObjectStore.prototype.add = function (...args) {
      if (this.name === 'sessions' && ++written === 200) {
        if (mode === 'abort') queueMicrotask(() => controller.abort())
        else throw new DOMException('full', 'QuotaExceededError')
      }
      return base.apply(this, args)
    }
    try {
      await assert.rejects(importHistory(archive, controller.signal), {
        name: mode === 'abort' ? 'AbortError' : 'QuotaExceededError',
      })
    } finally {
      IDBObjectStore.prototype.add = base
    }
    assert.ok(written >= 200)
    await verify()
  }
  assert.equal(await importHistory(archive), 384)
  await clearHistory()
})

test('deep reversed trees export iteratively without collapsing duplicate message IDs', () => {
  const deep = conversation('deep', 9000)
  deep.messages.reverse()
  const exported = toSessionFile(deep, () => null)
  assert.equal(exported.messages.length, 18000)
  assert.equal(exported.current_message_id, 18000)
  assert.equal(exported.messages.at(-1).parent_id, 17999)
  deep.messages.push(deep.messages.at(-1))
  assert.throws(() => toSessionFile(deep, () => null), { key: 'backupInvalidBranches' })
})
