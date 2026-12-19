'use strict'

/**
 * 模块职责：ZIP32 / ZIP64 备份格式边界、DOCX 文本流式提取、65535/65536 条目临界值、写盘故障原子回滚及 30 万会话超大归档流式读写验证脚本。
 * 调用链与依赖：由 Node 22+ 直接作为脚本运行（`main()`），依赖 Harmony SDK 的 ArkTS `typescript` 转译器与 `./native-test-zlib.cjs`，可选通过 `NUWA_ZIP64_FIXTURES` / `NUWA_ZIP64_EXPORT=1` 对接跨平台 30 万会话压力夹具。
 * 核心约束：
 * 1. 所有真实磁盘落盘操作必须经 `checkedOutput` 强制限制在系统临时目录下的独立 `nuwa-archive-*` 沙箱目录内，退出时在 `finally` 中彻底清理（除非指定 `NUWA_ZIP64_KEEP=1`）并断言零泄漏文件描述符（`files.size === 0`）。
 * 2. 30 万会话级恢复与导出必须保持有界区间读取（单次读取 `<= 256 KiB`，总 I/O 次数 `< 10000`），严禁将整包或全量会话同时驻留内存。
 * 3. ZIP 路径先把反斜杠折成斜杠。`chat_sessions\\s1.json` 可读；`..`、盘符、绝对路径和 NUL 仍然拒绝。
 */
const assert = require('node:assert/strict')
const fs = require('node:fs')
const os = require('node:os')
const path = require('node:path')
const { createHash, randomUUID } = require('node:crypto')
const zlib = require('./native-test-zlib.cjs')
const { finished } = require('node:stream/promises')
const ts = require(process.env.ARK_TYPESCRIPT || path.join(process.env.DEVECO_SDK_HOME,
  'default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'))
const native = path.join(__dirname, '../entry/src/main/ets/native')
const scratch = fs.mkdtempSync(path.join(process.env.NUWA_ZIP64_TEMP || os.tmpdir(), 'nuwa-archive-'))
const context = { filesDir: scratch, cacheDir: scratch }
const files = new Map()
const MiB = 1024 * 1024
const localTime = 1730000000000
const fixtureTime = new Date(localTime).toISOString()
const stats = { reads: 0, writes: 0, maxRead: 0 }
let low = true
let failWrite = ''
let failClose = ''

/** 校验待写入或删除的目标路径严格位于本次运行的临时沙箱目录内，防止越界污染宿主机文件系统。 */
function checkedOutput(file) {
  assert.ok(path.resolve(file).startsWith(scratch + path.sep), 'writes stay in the synthetic sandbox')
  return file
}

function missing(error) {
  if (error.code === 'ENOENT') error.code = 13900002
  throw error
}

const fileIo = {
  OpenMode: { READ_ONLY: 0, WRITE_ONLY: 1, TRUNC: 2, CREATE: 4 },
  async open(name, flags) {
    if (flags & 1) checkedOutput(name)
    try {
      const fd = fs.openSync(name, flags & 1 ? 'w' : 'r')
      files.set(fd, { name, position: 0 })
      return { fd }
    } catch (error) { missing(error) }
  },
  async stat(x) {
    try { return typeof x === 'number' ? fs.fstatSync(x) : fs.statSync(x) } catch (error) { missing(error) }
  },
  lseek(fd, position) { files.get(fd).position = position },
  async read(fd, data) {
    const file = files.get(fd)
    stats.maxRead = Math.max(stats.maxRead, data.byteLength)
    stats.reads++
    const n = fs.readSync(fd, Buffer.from(data), 0, data.byteLength, file.position)
    file.position += n
    return n
  },
  async write(fd, data, opts) {
    stats.writes++
    if (failWrite && files.get(fd).name.endsWith(failWrite)) throw new Error('disk fault')
    return fs.writeSync(fd, Buffer.from(data), 0, opts?.length ?? data.byteLength)
  },
  fsync: async fd => fs.fsyncSync(fd),
  async close({ fd }) {
    const { name } = files.get(fd)
    fs.closeSync(fd)
    files.delete(fd)
    if (name === failClose) throw new Error('close failed')
  },
  mkdir: async name => fs.mkdirSync(checkedOutput(name), { recursive: true }),
  unlink: async name => fs.unlinkSync(checkedOutput(name)),
  rename: async (src, dst) => fs.renameSync(checkedOutput(src), checkedOutput(dst)),
}

const kits = {
  '@kit.ArkTS': { util: {
    TextEncoder: class { encodeInto(text) { return new TextEncoder().encode(text) } },
    TextDecoder: { create(label, opts) {
      const decoder = new TextDecoder(label, opts)
      return { decodeToString: (bytes, options) => decoder.decode(bytes, options) }
    } },
    Base64Helper: class {
      encodeToStringSync(data) { return Buffer.from(data).toString('base64') }
      decodeSync(text) { return Uint8Array.from(Buffer.from(text, 'base64')) }
    },
    generateRandomUUID: () => randomUUID(),
  }, url: { URL: { parseURL: text => new URL(text) } } },
  '@kit.BasicServicesKit': { zlib },
  '@kit.CoreFileKit': { fileIo, statfs: { getFreeSize: async () => Number.MAX_SAFE_INTEGER } },
  '@kit.CryptoArchitectureKit': { cryptoFramework: { createMd() {
    const hash = createHash('sha256')
    return { updateSync: ({ data }) => hash.update(data), digestSync: () => ({ data: hash.digest() }) }
  } } },
  './NativeDevicePerf': { isHarmonyLowPerfDevice: () => low, yieldNativeTurn: async () => {}, onHarmonyLowMemory: () => () => {} },
  './NativeChatAttachments': {
    NativeChatAttachments: class {
      originalPath(context, file) { return path.join(context.filesDir, file.id) }
    }, attachmentMime: () => 'image/png', attachmentPurpose: () => 'image',
    fileAttachmentRasterMime: async () => 'image/png',
  },
  './NativeToolTimeline': { buildArchivedNativeTimeline: () => ({ steps: [] }) },
  './NativeAvifPreview': { NATIVE_AVIF_PREVIEW_SUFFIX: '.preview' },
  './NativeReadLinks': {}, './NativeChatSources': {}, './NativeReplyNotice': {}, './NativeReplyPrefill': {},
}

function load(id) {
  if (kits[id]) return kits[id]
  assert.match(id, /^\.\/Native\w+$/)
  const text = fs.readFileSync(path.join(native, id + '.ets'), 'utf8')
  const compiled = ts.transpileModule(text, {
    fileName: id + '.ts', reportDiagnostics: true,
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
  })
  assert.deepEqual((compiled.diagnostics || []).map(d => ts.flattenDiagnosticMessageText(d.messageText, '\n')), [])
  const exports = {}
  kits[id] = exports
  new Function('exports', 'require', compiled.outputText)(exports, load)
  return exports
}

const zip = load('./NativeBackupZip')
const backup = load('./NativeChatBackup')
const { NativeHistoryPublishedError } = load('./NativeFileSystem')
const service = new backup.NativeChatBackup()
const bytes = zip.backupUtf8
const jsonEntry = (name, obj) => ({ name, data: bytes(JSON.stringify(obj)) })
const row = (id, unloaded = false) => ({
  id, title: '目录 ' + id, createdAt: localTime, updatedAt: localTime, rootMessageId: unloaded ? null : '1',
  unloaded, messages: unloaded ? [] : [
    { role: 'user', content: '问' + id, id: '1', parentId: null, selectedChildId: '2', createdAt: localTime },
    { role: 'assistant', content: '答' + id, id: '2', parentId: '1', createdAt: localTime, status: 'done' },
  ],
})

function memoryStats() {
  const memory = process.memoryUsage()
  return { rssMiB: Math.round(memory.rss / MiB), peakRssMiB: Math.round(process.resourceUsage().maxRSS / 1024),
    heapUsedMiB: Math.round(memory.heapUsed / MiB), externalMiB: Math.round(memory.external / MiB) }
}


/** 验证 ZIP32 中央目录损坏、CRC 校验、乱序条目、路径穿越拦截、重复文件名与写入器中断保护。 */
async function testDirectory() {
  const small = zip.writeBackupZip([jsonEntry('manifest.json', { export_format_version: 3 }), jsonEntry('a', { n: 1 })])
  const dir = new DataView(small.buffer).getUint32(small.length - 6, true)
  const damagedCentral = small.slice()
  damagedCentral[dir] ^= 1
  await assert.rejects(zip.readBackupZip(damagedCentral))
  const changedPayload = small.slice()
  changedPayload[30 + 'manifest.json'.length + 1] ^= 1
  await assert.rejects(zip.readBackupZip(changedPayload))
  const wrongOrder = small.slice()
  const firstLength = 46 + 'manifest.json'.length
  const last = small.length - 22
  wrongOrder.set(small.slice(dir + firstLength, last), dir)
  wrongOrder.set(small.slice(dir, dir + firstLength), dir + 47)
  assert.deepEqual((await zip.readBackupZip(wrongOrder)).map(e => e.name), ['manifest.json', 'a'])
  assert.equal((await zip.readBackupZip(small.slice(0, dir))).length, 2)
  await assert.rejects(zip.readBackupZip(small.slice(0, dir - 1)))
  await assert.rejects(zip.readBackupZip(small.slice(0, dir - 15)))
  const junk = new Uint8Array(128 * 1024 + small.length)
  junk.set(small)
  assert.equal((await zip.readBackupZip(junk)).length, 2)
  const preamble = new Uint8Array(small.length + 6)
  preamble.set(bytes('prefix'))
  preamble.set(small, 6)
  assert.equal((await zip.readBackupZip(preamble)).length, 2)
  const changed = small.slice()
  const archive = await zip.openBackupZip(zip.memoryBackupInput(changed))
  changed[dir + 16] ^= 1
  await assert.rejects(archive.read(async () => {}))
  for (const unsafe of ['../x', 'a/../x', '/absolute', 'c:/x', 'a\\..\\x', 'a\0b']) {
    assert.throws(() => zip.writeBackupZip([jsonEntry(unsafe, {})]))
  }
  const windowsPath = zip.writeBackupZip([jsonEntry('chat_sessions\\s1.json', { n: 1 })])
  assert.deepEqual((await zip.readBackupZip(windowsPath)).map(entry => entry.name), ['chat_sessions/s1.json'])
  assert.throws(() => zip.writeBackupZip([jsonEntry('é', {}), jsonEntry('e\u0301', {})]))
  const unreadable = { size: small.length, read: async () => small.slice(0, 10) }
  await assert.rejects(zip.openBackupZip(unreadable))
  await assert.rejects(zip.openBackupZip({ ...unreadable, size: 0xffffffff }))
  await assert.rejects(zip.openBackupZip(zip.memoryBackupInput(small), small.length - 1))
  const badFields = [[8, 1], [10, 99], [34, 1]]
  for (const [offset, value] of badFields) {
    const bad = small.slice()
    new DataView(bad.buffer).setUint16(dir + offset, value, true)
    await assert.rejects(zip.readBackupZip(bad))
  }
  const duplicate = zip.writeBackupZip([jsonEntry('a', {}), jsonEntry('b', {})])
  const second = new DataView(duplicate.buffer).getUint32(duplicate.length - 6, true) + 47
  duplicate[second + 46] = 97
  await assert.rejects(zip.readBackupZip(duplicate))
  const huge = small.slice()
  const hv = new DataView(huge.buffer)
  hv.setUint16(dir + 10, 8, true)
  hv.setUint32(dir + 24, 65 * MiB, true)
  await assert.rejects(zip.openBackupZip(zip.memoryBackupInput(huge), 64 * MiB), /64 MB/)
  hv.setUint32(dir + 24, 0xfffffffe, true)
  await assert.rejects(zip.openBackupZip(zip.memoryBackupInput(huge)), /4 GiB/)
  let writes = 0
  const failed = new zip.NativeBackupZipWriter(async () => { if (++writes === 2) throw new Error('interrupted') })
  await assert.rejects(failed.addJson('fail', { hello: true }), /interrupted/)
  await assert.rejects(failed.finish())
  const defaultOut = []
  const inline = new zip.NativeBackupZipWriter(async chunk => defaultOut.push(Buffer.from(chunk)))
  await inline.addJson('small.json', { text: '你好' })
  await inline.finish()
  assert.equal((await zip.readBackupZip(Uint8Array.from(Buffer.concat(defaultOut)))).length, 1)
  await assert.rejects(inline.finish())
  console.log('PASS ZIP32, path checks, changed metadata, CRC, short reads, budget, descriptor, failed append')
}

/** 验证 DOCX XML 实体提取截断、UTF-8 BOM JSON 解码、流式 `readBackupIndex` 边界与低内存单会话体积上限。 */
async function testTextBoundaries() {
  const docx = zip.writeBackupZip([
    { name: 'word/media/sample.bin', data: new Uint8Array(MiB) },
    { name: 'word/document.xml', data: bytes('<w:p><w:t>项目 &amp; 文档</w:t></w:p>' + ' '.repeat(600000) + 'ignored') },
  ])
  assert.equal(await zip.extractDocxPlainTextFromZipBytes(docx, 600000), '项目 & 文档')
  docx[160] ^= 1
  assert.equal(await zip.extractDocxPlainTextFromZipBytes(docx), null)
  const sample = { id: 'd-7', inserted_at: fixtureTime, updated_at: fixtureTime, messages: [] }
  for (const json of [sample, [sample], { sessions: [sample] }]) {
    const restored = await backup.decodeChatBackup(bytes('\ufeff' + JSON.stringify(json)))
    assert.equal(restored.length, 1)
    assert.equal(restored[0].id, 'd-7')
  }
  const { readBackupIndex } = load('./NativeBackupIndex')
  const checkIndex = (text, count = 1) => {
    const data = bytes(text)
    return readBackupIndex({ size: data.length, consume: async callback => {
      for (const value of data) await callback(Uint8Array.of(value))
    } }, count)
  }
  const value = { id: '甲🌠乙', message_count: 2, nested: [{ x: '\\"[}{{]' }] }
  assert.equal((await checkIndex(JSON.stringify([value]))).get(value.id), 2)
  for (const invalid of ['', '{}', '[,]', '[{}]', '[]', JSON.stringify([value]) + '{}',
    '[' + JSON.stringify(value) + ',]', '[' + JSON.stringify(value)]) {
    await assert.rejects(checkIndex(invalid))
  }
  await assert.rejects(checkIndex(JSON.stringify([value, value]), 2))
  const oversized = zip.writeBackupZip([jsonEntry('chat_sessions/big.json', { text: 'x' })])
  const view = new DataView(oversized.buffer)
  const dir = view.getUint32(oversized.length - 6, true)
  view.setUint16(dir + 10, 8, true)
  view.setUint32(dir + 24, 17 * MiB, true)
  await assert.rejects(backup.decodeChatBackup(oversized), /16 MB/)
  console.log('PASS XML prefix, direct JSON shapes, UTF-8 boundaries and malformed indexes, low-memory single-chat limit')
}

/** 验证 65534 / 65535 / 65536 条目数在经典 ZIP 与 ZIP64 EOCD/Locator 之间的切换及尾部字段篡改检测。 */
async function testCounts() {
  const empty = new Uint8Array(0)
  const input = Array.from({ length: 65536 }, (_, index) => ({ name: 'chat/' + index, data: empty }))
  for (const count of [65534, 65535, 65536]) {
    const data = zip.writeBackupZip(input.slice(0, count))
    const view = new DataView(data.buffer)
    assert.equal(view.getUint16(data.length - 12, true), Math.min(65535, count))
    const reader = await zip.openBackupZip(zip.memoryBackupInput(data))
    assert.equal(reader.count, count)
    if (count === 65534) continue
    const end = data.length - 98
    assert.equal(view.getUint32(end, true), 0x06064b50)
    assert.equal(view.getBigUint64(end + 32, true), BigInt(count))
    assert.equal(view.getBigUint64(end + 64, true), BigInt(end))
    const classic = new Uint8Array(data.length - 76)
    classic.set(data.subarray(0, end))
    classic.set(data.subarray(end + 76), end)
    if (count === 65535) {
      assert.equal((await zip.openBackupZip(zip.memoryBackupInput(classic))).count, 65535)
    } else {
      await assert.rejects(zip.openBackupZip(zip.memoryBackupInput(classic)))
    }
    let seen = 0
    await reader.read(async entry => {
      assert.equal(entry.name, 'chat/' + seen++)
      assert.equal(entry.size, 0)
    })
    assert.equal(seen, count)
    for (const offset of [0, 4, 14, 16, 20, 24, 28, 32, 36, 40, 44, 48, 52, 56, 60, 64, 68, 72, 80, 82, 84, 86, 88, 92]) {
      data[end + offset] ^= 1
      await assert.rejects(zip.openBackupZip(zip.memoryBackupInput(data)), 'mutated footer offset ' + offset)
      data[end + offset] ^= 1
    }
    const comment = new Uint8Array(data.length + 65535)
    comment.set(data)
    comment.set([255, 255], data.length - 2)
    assert.equal((await zip.openBackupZip(zip.memoryBackupInput(comment))).count, count)
  }
  console.log('PASS 65534 / 65535 / 65536 boundaries, locator, disk fields, directory/count consistency, longest comment')
}

/** 验证按需懒加载导出、缺失或尺寸篡改图片拦截、代数变更中止及 `.part`/`.index`/`.central` 写故障原子性。 */
async function testOutput() {
  const destination = path.join(scratch, 'current.zip')
  const sessions = [row('d-1', true), row('d-2')]
  let loaded = 0
  const load = async id => { loaded++; return row(id) }
  await service.exportSessionsToPath(context, sessions, destination, 'zh-CN', load)
  assert.equal(loaded, 1)
  const original = fs.readFileSync(destination)
  assert.equal(await service.restoreLargeToEmpty(destination, context, () => assert.fail('small archive')), null)
  const actual = await service.importFromUri(destination, context)
  assert.deepEqual(actual.map(s => [s.id, s.messages.length]), [['d-1', 2], ['d-2', 2]])
  const again = await service.importFromUri(destination, context)
  assert.notEqual(again[0], actual[0])
  assert.equal(backup.mergeChatBackup({ sessions: actual, activeId: null }, again).importedCount, 0)
  const exportWith = (loadBody, current) => service.exportSessionsToPath(context, sessions, destination, 'zh-CN', loadBody, current)
  await assert.rejects(exportWith(), /UNREADABLE/)
  await assert.rejects(exportWith(async () => row('wrong')), /UNREADABLE/)
  await assert.rejects(exportWith(async () => { throw new Error('snapshot failure') }), /snapshot failure/)
  let epoch = 3
  await assert.rejects(exportWith(load, () => --epoch >= 0), /EXPORT_CHANGED/)
  const photo = row('photo')
  photo.messages[0].files = [
    { id: 'local-photo', name: 'one.png', local: true, size: 3, isImage: true, createdAt: localTime },
  ]
  const photoPath = path.join(scratch, 'local-photo')
  await assert.rejects(service.exportSessionsToPath(context, [photo], destination), /本地附件原件/)
  fs.writeFileSync(photoPath, 'wrong-size')
  await assert.rejects(service.exportSessionsToPath(context, [photo], destination), /大小无效/)
  fs.writeFileSync(photoPath, 'png')
  const photoZip = path.join(scratch, 'photo.zip')
  await service.exportSessionsToPath(context, [photo], photoZip)
  const decoded = await backup.decodeChatBackup(Uint8Array.from(fs.readFileSync(photoZip)))
  assert.equal(JSON.parse(decoded[0].archiveJson).images[0].bytes, Buffer.from('png').toString('base64'))
  assert.deepEqual(fs.readFileSync(destination), original)
  const damaged = { ...row('broken'), archiveJson: 'invalid json' }
  await assert.rejects(service.exportSessionsToPath(context, [damaged], destination))
  for (const target of ['.part', '.index', '.central']) {
    failWrite = target
    await assert.rejects(exportWith(load), /disk fault/)
    failWrite = ''
    assert.deepEqual(fs.readFileSync(destination), original)
    assert.equal(fs.readdirSync(scratch).filter(name => name.includes('.part')).length, 0)
  }
  assert.equal(files.size, 0)
  console.log('PASS lazy loading, missing or resized images, incomplete input, write faults on ZIP/index/directory, generation check, original IDs, idempotent retry')
}


function sampledBackup(number, mismatch = false) {
  const all = [jsonEntry('manifest.json', { export_format_version: 3 })]
  const rows = []
  const images = []
  for (let i = 0; i < number; i++) {
    const id = 'branch-' + i
    const fields = { id, title: '嵌套字符 🌠 [' + i + '] } " \\', inserted_at: fixtureTime, updated_at: fixtureTime, pinned: false }
    const messages = []
    if (i < 2) {
      const name = 'chat_sessions/' + id + '_files/one.png'
      const data = bytes('synthetic image ' + i)
      images.push({ name, data })
      messages.push({ role: 'USER', id: 1, parent_id: null, inserted_at: fixtureTime, fragments: [
        { type: 'FILE', files: [{ id: 'same', file_name: 'one.png', file_size: data.length,
          inserted_at: fixtureTime, export_path: name, is_image: true }] },
      ] })
    }
    rows.push({ ...fields, message_count: i === number - 1 && mismatch ? 1 : messages.length })
    all.push(jsonEntry('chat_sessions/' + id + '.json', { ...fields, messages }))
  }
  return zip.writeBackupZip([...all, jsonEntry('chat_session_index.json', rows), ...images])
}

/** 验证超合并上限归档拒绝、会话数失配回滚、已发布与未发布附件暂存文件所有权保留规则。 */
async function testRollback() {
  const fixture = path.join(scratch, 'images.zip')
  const images = path.join(scratch, 'nuwa-history-images')
  const retained = () => fs.existsSync(images) ? fs.readdirSync(images).length : 0
  const total = backup.backupMergeSessionLimit() + 1
  const restore = action => service.restoreLargeToEmpty(fixture, context, action)
  fs.writeFileSync(fixture, sampledBackup(total, true))
  let verified = false
  await assert.rejects(service.importFromUri(fixture, context, async () => { verified = true }), /MERGE_TOO_LARGE/)
  assert.equal(verified, false)
  let passed = 0
  await assert.rejects(restore(feed => feed(async () => { passed++ })), /无效/)
  assert.equal(passed, total - 1)
  assert.equal(retained(), 0)
  fs.writeFileSync(fixture, sampledBackup(total))
  await assert.rejects(restore(feed => feed(async () => { throw new Error('staging failure') })), /staging failure/)
  assert.equal(retained(), 0)
  const publish = async feed => {
    const assigned = new Set()
    const count = await feed(async session => {
      const source = JSON.parse(session.archiveJson)
      if (source.images.length) {
        const id = source.images[0].blobId
        assert.ok(assigned.has(id))
        assert.equal(fs.readFileSync(path.join(images, id), 'utf8'), 'synthetic image ' + session.id.slice(7))
      }
    }, () => { const id = randomUUID(); assigned.add(id); return id })
    assert.equal(count, total)
    assert.equal(assigned.size, 2)
    return { importedCount: count, history: { sessions: [], activeId: null } }
  }
  await assert.rejects(restore(async feed => {
    await publish(feed)
    throw new NativeHistoryPublishedError()
  }), NativeHistoryPublishedError)
  assert.equal(retained(), 2)
  failClose = fixture
  await assert.rejects(restore(async feed => {
    await publish(feed)
    throw new NativeHistoryPublishedError()
  }), NativeHistoryPublishedError)
  assert.equal(retained(), 4)
  const result = await restore(publish)
  failClose = ''
  assert.equal(result.pendingSync, true)
  assert.equal(retained(), 6)
  fs.writeFileSync(fixture, sampledBackup(3))
  failClose = fixture
  await assert.rejects(service.importFromUri(fixture, context), /close failed/)
  failClose = ''
  assert.equal(retained(), 6)
  const initial = await backup.commitChatBackup(context, { sessions: [], activeId: null },
    await service.importFromUri(fixture, context), async () => {})
  const replay = await backup.commitChatBackup(context, initial.history,
    await service.importFromUri(fixture, context), async () => {})
  assert.equal(initial.importedCount, 3)
  assert.equal(replay.importedCount, 0)
  assert.equal(retained(), 8)
  for (const session of replay.history.sessions.slice(0, 2)) {
    const image = JSON.parse(session.archiveJson).images[0]
    assert.equal(fs.readFileSync(path.join(images, image.blobId), 'utf8'), 'synthetic image ' + session.id.slice(7))
  }
  console.log('PASS early nonempty rejection, per-session images after bodies, late count mismatch, staged rollback, published ownership')
}

/** 流式消费并校验 30 万会话规模的外部或自产 ZIP64 归档，断言读取次数、单块大小与内存占用有界。 */
async function consumeLarge(filename, kind, expected) {
  const before = performance.now()
  const calls = stats.reads
  let messages = 0
  let seen = 0
  let first
  let last
  const result = await service.restoreLargeToEmpty(filename, context, async feed => {
    const count = await feed(async session => {
      assert.equal(session.unloaded, undefined)
      if (kind === 'swift') {
        const serial = (seen + 1).toString(16).padStart(12, '0')
        assert.equal(session.id, '00000000-0000-0000-0000-' + serial)
        assert.equal(session.messages[0].content, 'Q' + seen)
      } else if (kind === 'ark') {
        assert.equal(session.id, 'd-' + seen)
        assert.equal(session.messages[0].content, '问d-' + seen)
      } else {
        assert.match(session.id, /^scale-[0-9]+$/)
        if (kind === 'pairs') assert.equal(session.messages.length, 2)
      }
      messages += session.messages.length
      first ??= session.id
      last = session.id
      seen++
    })
    assert.equal(count, seen)
    return { importedCount: count, history: { sessions: [], activeId: null } }
  })
  assert.equal(result.importedCount, 300000)
  assert.equal(messages, expected)
  assert.ok(stats.reads - calls < 10000, 'bounded range reads')
  assert.ok(stats.maxRead <= 256 * 1024)
  console.log(JSON.stringify({ stage: 'read', kind, sessions: seen, messages, first, last, bytes: fs.statSync(filename).size,
    reads: stats.reads - calls, elapsedMs: Math.round(performance.now() - before), ...memoryStats() }))
}

/** 流式生成 30 万会话（60 万条消息）的 ZIP64 备份并执行完整回读校验。 */
async function exportLarge() {
  const file = path.join(scratch, 'harmony300k.zip')
  const source = Array.from({ length: 300000 }, (_, i) => ({ id: 'd-' + i, unloaded: true }))
  const before = performance.now()
  const calls = stats.writes
  let counter = 0
  await service.exportSessionsToPath(context, source, file, 'zh-CN', async id => {
    assert.equal(id, 'd-' + counter++)
    return row(id)
  })
  assert.equal(counter, source.length)
  assert.ok(stats.writes - calls < 10000)
  console.log(JSON.stringify({ stage: 'export', sessions: counter, messages: counter * 2, bytes: fs.statSync(file).size,
    writes: stats.writes - calls, elapsedMs: Math.round(performance.now() - before), ...memoryStats() }))
  source.length = 0
  await consumeLarge(file, 'ark', 600000)
  if (process.env.NUWA_ZIP64_KEEP === '1') {
    console.log('Kept generated fixture ' + file)
  }
}

/** 按顺序执行全部 ZIP32/ZIP64 单元与规模化验证用例。 */
async function main() {
  await testDirectory()
  await testTextBoundaries()
  await testOutput()
  await testRollback()
  await testCounts()
  low = process.env.NUWA_ZIP64_LOW_MEMORY === '1'
  console.log(JSON.stringify({ node: process.version, flags: process.execArgv, lowMemory: low, ...memoryStats() }))
  const root = process.env.NUWA_ZIP64_FIXTURES
  if (root) {
    await consumeLarge(path.join(root, 'swift300k.zip'), 'swift', 600000)
    await consumeLarge(path.join(root, 'android-pairs300k.zip'), 'pairs', 600000)
    await consumeLarge(path.join(root, 'android-archive300k.zip'), 'mixed', 300000)
    const wrapped = path.join(root, 'legacy-count300k.zip')
    if (fs.existsSync(wrapped)) {
      await assert.rejects(service.restoreLargeToEmpty(wrapped, context, () => assert.fail('mismatching legacy count')))
    }
  }
  if (process.env.NUWA_ZIP64_EXPORT === '1') await exportLarge()
  assert.equal(files.size, 0)
  console.log('PASS Harmony archive tests')
}

main().catch(error => { console.error(error); process.exitCode = 1 }).finally(() => {
  if (process.env.NUWA_ZIP64_KEEP === '1') {
    console.log('Scratch ' + scratch)
    return
  }
  assert.ok(path.basename(scratch).startsWith('nuwa-archive-'))
  for (const item of fs.readdirSync(scratch, { withFileTypes: true })) {
    const file = checkedOutput(path.join(scratch, item.name))
    if (item.isDirectory()) {
      for (const entry of fs.readdirSync(file)) fs.unlinkSync(checkedOutput(path.join(file, entry)))
      fs.rmdirSync(file)
    } else fs.unlinkSync(file)
  }
  fs.rmdirSync(scratch)
})
