/**
 * @fileoverview ZIP 容器底层二进制协议解析、Slice-by-4 CRC32 校验与 ZIP32/ZIP64 尾部记录编解码。
 *
 * 模块职责：
 * - 定义统一的底层归档结构异常 `ArchiveError` 及快速失败断言 `invalid`；
 * - 实现预计算 4KiB 查表的 Slice-by-4 IEEE 802.3 CRC32 增量计算函数 `updateCrc32`；
 * - 解析并交叉核验单卷 ZIP32 EOCD 与 ZIP64 EOCD / Locator 中央目录边界及 Extra Field（`0x0001`），并生成导出归档尾部字节。
 *
 * 调用链与依赖：
 * - 上游：`./zipReader.ts`、`./zipWriter.ts`；
 * - 下游：无外部依赖（纯 `Uint8Array` / `DataView` 位运算）。
 *
 * 核心约束：
 * - 支持超过 65,534 条目的大型会话库（通过 ZIP64 扩展条目计数），同时将单归档物理偏移与单条目体积严格限制在 `< 4 GiB`（`0xffffffff`）；
 * - 严格禁止分卷（Multi-disk）归档、重入 ZIP64 扩展块或本地头/中央目录尺寸不一致的畸形包（防 Zip Bomb 与解析歧义攻击）。
 */

/** ZIP 结构损坏或使用了不支持的特性 */
export class ArchiveError extends Error {
  constructor() {
    super('Invalid or unsupported history archive')
    this.name = 'ArchiveError'
  }
}

/** 抛出 `ArchiveError` 中止当前归档解析。 */
export const invalid = (): never => {
  throw new ArchiveError()
}

// Slice-by-4 CRC32 查表：4KB 常量表换取约 3-4 倍校验吞吐提升，结果与逐字节 IEEE 802.3 完全一致。
const crcTable0 = new Uint32Array(256)
const crcTable1 = new Uint32Array(256)
const crcTable2 = new Uint32Array(256)
const crcTable3 = new Uint32Array(256)
for (let i = 0; i < 256; i++) {
  let c = i
  for (let bit = 0; bit < 8; bit++) {
    c = (c >>> 1) ^ (c & 1 ? 0xedb88320 : 0)
  }
  crcTable0[i] = c >>> 0
}
for (let i = 0; i < 256; i++) {
  const t1 = (crcTable0[i] >>> 8) ^ crcTable0[crcTable0[i] & 0xff]
  const t2 = (t1 >>> 8) ^ crcTable0[t1 & 0xff]
  const t3 = (t2 >>> 8) ^ crcTable0[t2 & 0xff]
  crcTable1[i] = t1 >>> 0
  crcTable2[i] = t2 >>> 0
  crcTable3[i] = t3 >>> 0
}

/** 采用 Slice-by-4 查表法增量更新缓冲区的 CRC32 校验值（初始与收尾掩码 `0xffffffff` 由调用方处理）。 */
export const updateCrc32 = (crc: number, chunk: Uint8Array): number => {
  let c = crc
  let i = 0
  const end4 = chunk.length - 3
  while (i < end4) {
    c ^= chunk[i] | (chunk[i + 1] << 8) | (chunk[i + 2] << 16) | (chunk[i + 3] << 24)
    c =
      crcTable3[c & 0xff] ^
      crcTable2[(c >>> 8) & 0xff] ^
      crcTable1[(c >>> 16) & 0xff] ^
      crcTable0[c >>> 24]
    i += 4
  }
  while (i < chunk.length) {
    c = (c >>> 8) ^ crcTable0[(c ^ chunk[i++]) & 0xff]
  }
  return c
}

/** 单归档与单条目 32 位无符号字节上限哨兵值（4 GiB - 1）。 */
export const ZIP_SIZE_LIMIT = 0xffffffff
const ZIP_COUNT_LIMIT = 0xffff

// Only the count needs 64 bits for normal large libraries. Retain the original
// size/offset limits, including when a producer always writes 64-bit fields.
const narrow = (view: DataView, pos: number) => {
  if (pos + 8 > view.byteLength || view.getUint32(pos + 4, true) !== 0) {
    invalid()
  }
  const value = view.getUint32(pos, true)
  return value < ZIP_SIZE_LIMIT ? value : invalid()
}

/** 解析并校验 ZIP Extra Field 中的 ZIP64 扩展信息字段（Header ID `0x0001`），还原真实尺寸与偏移。 */
export const checkExtra = (
  bytes: Uint8Array,
  size: number,
  compressed: number,
  position = 0,
  disk = 0
) => {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  let start = 0
  let found = false
  const wide = size === ZIP_SIZE_LIMIT || compressed === ZIP_SIZE_LIMIT
  while (start < bytes.length) {
    if (start + 4 > bytes.length) {
      invalid()
    }
    const id = view.getUint16(start, true)
    const end = start + 4 + view.getUint16(start + 2, true)
    if (end > bytes.length) {
      invalid()
    }
    if (id === 1) {
      if (found) {
        invalid()
      }
      found = true
      let p = start + 4
      const field = () => {
        if (p + 8 > end) {
          invalid()
        }
        const value = narrow(view, p)
        p += 8
        return value
      }
      // ZIP64 extended information omits fields whose narrow value is present.
      if (size === ZIP_SIZE_LIMIT) {
        size = field()
      }
      if (compressed === ZIP_SIZE_LIMIT) {
        compressed = field()
      }
      if (position === ZIP_SIZE_LIMIT) {
        position = field()
      }
      if (disk === ZIP_COUNT_LIMIT) {
        if (p + 4 > end) {
          invalid()
        }
        disk = view.getUint32(p, true)
        p += 4
      }
      if (p !== end) {
        invalid()
      }
    }
    start = end
  }
  if (
    disk !== 0 ||
    size === ZIP_SIZE_LIMIT ||
    compressed === ZIP_SIZE_LIMIT ||
    position === ZIP_SIZE_LIMIT
  ) {
    invalid()
  }
  return { size, compressed, position, wide }
}

type ReadBytes = (start: number, length: number) => Promise<Uint8Array>
const viewOf = (bytes: Uint8Array) => new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)

/** 读取并交叉核验单卷 ZIP 末尾的 EOCD（含 ZIP64 Locator 与 ZIP64 EOCD），在分配目录数组前确认条目总数、中央目录偏移与大小。 */
export const archiveDirectory = async (length: number, read: ReadBytes) => {
  if (length < 22 || length >= ZIP_SIZE_LIMIT) {
    invalid()
  }
  const tailStart = Math.max(0, length - 22 - 0xffff)
  const tail = viewOf(await read(tailStart, length - tailStart))
  let end = tail.byteLength - 22
  while (
    end >= 0 &&
    (tail.getUint32(end, true) !== 0x06054b50 ||
      end + 22 + tail.getUint16(end + 20, true) !== tail.byteLength)
  ) {
    end--
  }
  if (end < 0 || tail.getUint16(end + 4, true) !== 0 || tail.getUint16(end + 6, true) !== 0) {
    invalid()
  }
  const here = tail.getUint16(end + 8, true)
  let count = tail.getUint16(end + 10, true)
  let size = tail.getUint32(end + 12, true)
  let offset = tail.getUint32(end + 16, true)
  let boundary = tailStart + end
  if (here !== count) {
    invalid()
  }
  // A classic writer may have exactly 65,535 entries without a locator.
  // The complete central directory walk below checks that literal count.
  if (size === ZIP_SIZE_LIMIT || offset === ZIP_SIZE_LIMIT || offset + size !== boundary) {
    const locator = viewOf(await read(boundary - 20, 20))
    if (
      locator.getUint32(0, true) !== 0x07064b50 ||
      locator.getUint32(4, true) !== 0 ||
      locator.getUint32(16, true) !== 1
    ) {
      invalid()
    }
    const position = narrow(locator, 8)
    if (position + 56 > boundary - 20) {
      invalid()
    }
    const wide = viewOf(await read(position, 56))
    if (
      wide.getUint32(0, true) !== 0x06064b50 ||
      position + 12 + narrow(wide, 4) !== boundary - 20 ||
      wide.getUint32(16, true) !== 0 ||
      wide.getUint32(20, true) !== 0 ||
      narrow(wide, 24) !== narrow(wide, 32)
    ) {
      invalid()
    }
    const exact = (value: number, sentinel: number, pos: number) => {
      const fromWide = narrow(wide, pos)
      return value === sentinel || value === fromWide ? fromWide : invalid()
    }
    count = exact(count, ZIP_COUNT_LIMIT, 32)
    size = exact(size, ZIP_SIZE_LIMIT, 40)
    offset = exact(offset, ZIP_SIZE_LIMIT, 48)
    boundary = position
  }
  // One nonempty path in both the local and central headers per entry.
  if (offset + size !== boundary || count * 47 > size || count * 31 > offset) {
    invalid()
  }
  return { count, offset, size }
}

/** 生成 ZIP 文件尾部记录：条目数 `<= 65534` 时输出标准 22 字节 ZIP32 EOCD，超出时前置 76 字节 ZIP64 EOCD 与 Locator。 */
export const archiveFooter = (count: number, size: number, offset: number): Uint8Array => {
  const end = count >= ZIP_COUNT_LIMIT ? 76 : 0
  const bytes = new Uint8Array(end + 22)
  const v = viewOf(bytes)
  if (end) {
    v.setUint32(0, 0x06064b50, true)
    v.setUint32(4, 44, true)
    v.setUint16(12, 45, true)
    v.setUint16(14, 45, true)
    v.setUint32(24, count, true)
    v.setUint32(32, count, true)
    v.setUint32(40, size, true)
    v.setUint32(48, offset, true)
    v.setUint32(56, 0x07064b50, true)
    v.setUint32(64, offset + size, true)
    v.setUint32(72, 1, true)
  }
  v.setUint32(end, 0x06054b50, true)
  v.setUint16(end + 8, Math.min(count, ZIP_COUNT_LIMIT), true)
  v.setUint16(end + 10, Math.min(count, ZIP_COUNT_LIMIT), true)
  v.setUint32(end + 12, size, true)
  v.setUint32(end + 16, offset, true)
  return bytes
}
