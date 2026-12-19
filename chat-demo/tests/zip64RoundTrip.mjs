/**
 * 模块职责：ZIP32 / ZIP64 65,535 条目边界往返读写与尾部结构篡改拒绝的独立子进程校验脚本。
 * 调用链与依赖：上游由 `archiveScale.test.mjs` 通过 `child_process.execFile`（规避 Windows 下 Node 24 测试运行器 `async_hooks` 偶发崩溃）独立拉起；
 * 下游直接测试 `zipFormat.ts`（`archiveFooter`）、`zipWriter.ts`（`writeArchive`）与 `zipReader.ts`（`readArchive` / `skipEntry`）。
 * 核心约束：
 * 1. 验证 65,534 条目使用 22 字节经典 EOCD，65,535 条目自动升级为 98 字节 ZIP64 EOCD + Locator + EOCD 复合尾部；
 * 2. 读取 65,535 条目时单次 `Blob.slice` 窗口绝不超过 256 KiB 且总读取次数小于 200 次，证明中央目录与本地文件头采用独立分块窗口；
 * 3. 对 ZIP64 尾部 13 处关键偏移翻转比特均须抛出 `ArchiveError`，最终将统计 JSON 输出至 stdout 供父测试断言。
 */
// Standalone fixture for the ZIP32/ZIP64 boundary. Run via archiveScale.test.mjs.
import assert from 'node:assert/strict'
import './fixtures.mjs'

const { archiveFooter } = await import('../src/services/chat/history/zipFormat.ts')
const { readArchive, skipEntry } = await import('../src/services/chat/history/zipReader.ts')
const { writeArchive } = await import('../src/services/chat/history/zipWriter.ts')
const text = (s) => new TextEncoder().encode(s)
/** 流式遍历并跳过归档内所有条目，用于触发完整结构与校验和验证。 */
const consume = async (archive) => {
  for await (const entry of readArchive(archive)) await skipEntry(entry)
}

assert.equal(archiveFooter(65534, 0, 0).length, 22)
assert.equal(archiveFooter(65535, 0, 0).length, 98)
const count = 65535
const payload = text('test')
/** 按需逐条生成 65,535 个小型测试条目的异步生成器，避免一次性构造大数组。 */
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

let rejected = 0
for (const offset of [4, 16, 24, 32, 44, 52, 56, 60, 68, 72, 84, 88, 92]) {
  const tail = new Uint8Array(await result.slice(-98).arrayBuffer())
  tail[offset] ^= 1
  await assert.rejects(consume(new Blob([result.slice(0, -98), tail])), { name: 'ArchiveError' })
  rejected++
}
process.stdout.write(JSON.stringify({ seen, classicReads, rejected }))
