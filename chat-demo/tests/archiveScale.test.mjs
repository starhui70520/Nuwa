/**
 * 模块职责：大规模历史归档（ZIP64 格式边界、流式 JSON 索引解析、Unicode NFC/NFD 路径隔离、多页导入事务回滚与超深消息树非递归导出）压力与安全测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`、Node `zlib` 与子进程 `zip64RoundTrip.mjs`，覆盖 `zipFormat.ts`、`zipReader.ts`、
 * `zipWriter.ts`、`sessionIndex.ts`、`exportArchive.ts`、`toArchive.ts`、`backup.ts`、`db.ts` 与 `store.ts`。
 * 核心约束：
 * 1. 严格校验 ZIP64 扩展头、64 位数据描述符、CRC32 与解压后真实字节数，阻断在合法前缀后夹带超长尾数据的炸弹载荷；
 * 2. `visitIndex` 支持单字节碎片化 UTF-8 流式解析 `conversations.json`，并对任何非合法对象数组的畸形 JSON 立即失败；
 * 3. ZIP 路径强制规范化但保留会话原始 Unicode 键（防止 NFC/NFD 碰撞互相覆盖），路径穿越（`../x`）与非法 ID 一律拒绝；
 * 4. 后期索引条数不匹配、`AbortSignal` 取消或 `QuotaExceededError` 发生时，已分批写入的会话行与 staging 表必须完整回滚。
 */
import test from 'node:test'
import { execFile } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'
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

/** 流式遍历 ZIP 归档并返回全部条目路径列表，用于端到端触发头部与尾部一致性校验。 */
const checkZip = async (archive) => {
  const names = []
  for await (const entry of readArchive(archive)) {
    await skipEntry(entry)
    names.push(entry.path)
  }
  return names
}

/** 通过独立 Node 子进程执行 65,535 条目 ZIP64 边界往返测试与有界窗口读取断言。 */
test('65,535 distinct entries round trip with a ZIP64 directory count and bounded file reads', async () => {
  // Node 24 on Windows intermittently aborts inside the test runner's async_hooks
  // destroy tracking here. Keep both 65,535-entry traversals and every assertion;
  // run them in a plain Node process so this test also reports a child failure.
  const fixture = fileURLToPath(new URL('./zip64RoundTrip.mjs', import.meta.url))
  const { stdout } = await promisify(execFile)(process.execPath, ['--import', 'tsx', fixture])
  assert.deepEqual(JSON.parse(stdout), { seen: 65535, classicReads: 65535, rejected: 13 })
})

/** 验证 ZIP 写入器隔离清单与会话路径命名空间，并拒绝重复路径或 NFC 等价碰撞条目。 */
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

/** 验证手工构造的 ZIP64 Extra Field 在尺寸、偏移、磁盘号、CRC 与文件名发生任意单比特篡改时均抛出 `ArchiveError`。 */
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

/** 验证带签名的或无签名的 64 位 Data Descriptor 必须与中央目录及 ZIP64 Locator 完全一致，且拒绝未启用 ZIP64 的 4GiB 伪造文件。 */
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

/** 验证 Deflate 压缩流在解压字节数超出声明大小或 CRC 不匹配时立即报错，防止隐藏尾随数据。 */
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

/** 验证逐字节拆分的 UTF-8 流式会话索引解析器正确处理多字节字符、转义引号与嵌套括号，并拒绝全部畸形数组语法。 */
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

/** 验证非法会话 ID 导出拦截、置顶状态与空会话保留，以及同 ID 分叉内容二次导入自动生成 `D分支·` 副本。 */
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

/** 验证重复导入未变更归档时复用未变摘要引用，同时准确同步其他标签页发生的重命名、删除与新增会话。 */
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

/** 验证归档文件路径 NFC 归一化不影响会话原始分解态 Unicode 主键与图片附件还原，且拒绝 NFC 等价双会话同包冲突。 */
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

/** 验证 384 会话大批量导入中途遇到索引计数不符、用户中止或存储配额耗尽时，主表与暂存表均零残留回滚。 */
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

/** 验证 9,000 轮（18,000 节点）逆序深层消息树采用迭代遍历无栈溢出导出，并在存在重复消息 ID 时明确报错。 */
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
