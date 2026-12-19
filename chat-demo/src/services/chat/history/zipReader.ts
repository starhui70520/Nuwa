/**
 * @fileoverview 低内存流式 ZIP 归档读取器、抗 Zip Bomb 安全校验与优先级重排迭代器。
 *
 * 模块职责：
 * - 基于滑动文件切片窗口（256 KiB）扫描中央目录，紧凑存储 32 位双偏移表（30 万条目仅占约 2.3 MiB 堆内存）；
 * - 严格核对本地文件头、Data Descriptor、路径规范化（防目录穿越/符号链接/非 ASCII 编码歧义）、解压后真实字节数及全量 CRC32；
 * - 支持按调用方声明的协议优先级（`priority`）稳定分组重排乱序重打包的 ZIP 条目，并在单帧预算超时后主动 `yieldToMain` 让出主线程。
 *
 * 调用链与依赖：
 * - 上游：`./importArchive.ts`、文档组件内按需解压读取器；
 * - 下游：`fflate`（`Inflate` / `inflateSync`）、`../../../app/devicePerf.js`、`./zipFormat.js`。
 *
 * 核心约束：
 * - 调用方在迭代 `readArchive` 时必须完整消费（或调用 `skipEntry` 排空）当前条目的 `stream` 后才能推进下一条目，否则视为校验未完成立即抛 `ArchiveError`；
 * - 小体积 Deflate 条目（`<= 64 KiB`）走 `out` 多分配 1 字节的 `inflateSync` 快速通道，既规避流式字典分配，又能即时暴露超出声明大小的膨胀炸弹。
 */
import { Inflate, inflateSync } from 'fflate'
import { isLowPerfDevice, yieldToMain } from '../../../app/devicePerf.js'
import { archiveDirectory, checkExtra, invalid, updateCrc32 } from './zipFormat.js'

export { ArchiveError } from './zipFormat.js'

const READ_CHUNK_BYTES = 256 * 1024
// 低性能设备用较小解压步进降低单帧延迟，常规设备放大步进减少生成器调度开销。
const LOW_PERF_INFLATE_CHUNK_BYTES = 8 * 1024
const NORMAL_INFLATE_CHUNK_BYTES = 16 * 1024
const LOCAL_HEADER_PREFETCH_EXTRA = 64
// 图片拼装成 Blob 时的合并分片上限：既将 JS 堆峰值锁在 256KB 内，又把 Blob 句柄数降低 32 倍。
const BLOB_COALESCE_BYTES = 256 * 1024

/** 本地文件头签名 PK\x03\x04，用于在解析前区分 ZIP 与其他文件。 */
export const isZipFile = async (file: File) => {
  const bytes = new Uint8Array(await file.slice(0, 4).arrayBuffer())
  return (
    bytes.length === 4 &&
    bytes[0] === 0x50 &&
    bytes[1] === 0x4b &&
    bytes[2] === 0x03 &&
    bytes[3] === 0x04
  )
}

const viewOf = (bytes: Uint8Array) => new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)

const utf8FatalDecoder = new TextDecoder('utf-8', { fatal: true })

const readBytes = async (file: File, start: number, length: number) => {
  if (start < 0 || length < 0 || start + length > file.size) {
    invalid()
  }
  if (length === 0) {
    return new Uint8Array(0)
  }
  const bytes = new Uint8Array(await file.slice(start, start + length).arrayBuffer())
  if (bytes.length !== length) {
    invalid()
  }
  return bytes
}

const decodePath = (bytes: Uint8Array, flags: number) => {
  // 非 UTF-8 编码的 ZIP 文件名仅接受 ASCII，确保附件路径解码准确。
  if (!(flags & 0x800)) {
    for (let i = 0; i < bytes.length; i++) {
      if (bytes[i] > 0x7f) {
        invalid()
      }
    }
  }
  let path: string
  try {
    path = utf8FatalDecoder.decode(bytes).normalize('NFC')
  } catch {
    return invalid()
  }
  if (!path || path.includes('\\') || path.includes('\0') || /^[A-Za-z]:/.test(path)) {
    invalid()
  }
  const trimmed = path.endsWith('/') ? path.slice(0, -1) : path
  const parts = trimmed.split('/')
  for (let i = 0; i < parts.length; i++) {
    const part = parts[i]
    if (!part || part === '.' || part === '..') {
      invalid()
    }
  }
  return path
}

type Entry = {
  path: string
  wide: boolean
  name: Uint8Array
  flags: number
  method: number
  crc: number
  compressedSize: number
  size: number
  offset: number
}

/** Separate windows keep headers, payloads and data descriptors in one physical read. */
const windowReader = (file: File) => {
  let buffer = new Uint8Array(0)
  let base = 0
  return async (start: number, length: number) => {
    if (start < 0 || length < 0 || start + length > file.size) {
      invalid()
    }
    if (start < base || start + length > base + buffer.length) {
      base = start
      buffer = await readBytes(
        file,
        base,
        Math.min(file.size - base, Math.max(READ_CHUNK_BYTES, length))
      )
    }
    return buffer.subarray(start - base, start - base + length)
  }
}

type ReadWindow = ReturnType<typeof windowReader>

const centralEntry = async (read: ReadWindow, cursor: number, limit: number, localEnd: number) => {
  if (cursor + 46 > limit) {
    invalid()
  }
  const view = viewOf(await read(cursor, 46))
  if (view.getUint32(0, true) !== 0x02014b50) {
    invalid()
  }
  const flags = view.getUint16(8, true)
  const method = view.getUint16(10, true)
  const nameLength = view.getUint16(28, true)
  const extraLength = view.getUint16(30, true)
  const next = cursor + 46 + nameLength + extraLength + view.getUint16(32, true)
  const externalAttr = view.getUint32(38, true)
  if (
    next > limit ||
    flags & ~0x80e ||
    (method !== 0 && method !== 8) ||
    ((externalAttr >>> 16) & 0xf000) === 0xa000
  ) {
    invalid()
  }
  const name = await read(cursor + 46, nameLength)
  const path = decodePath(name, flags)
  const { size, compressed, position, wide } = checkExtra(
    await read(cursor + 46 + nameLength, extraLength),
    view.getUint32(24, true),
    view.getUint32(20, true),
    view.getUint32(42, true),
    view.getUint16(34, true)
  )
  if (
    (method === 0 && compressed !== size) ||
    position + 30 + nameLength + compressed > localEnd ||
    (path.endsWith('/') && size !== 0)
  ) {
    invalid()
  }
  return {
    next,
    path,
    name,
    flags,
    method,
    crc: view.getUint32(16, true),
    compressedSize: compressed,
    size,
    offset: position,
    wide,
  }
}

// Keep just two 32-bit offsets per entry. A 300k directory then costs 2.3 MiB
// after the temporary path uniqueness check, without retaining any filename views.
/** 归档解析的资源配额、按需过滤与逻辑消费优先级配置。 */
export type ArchiveLimits = {
  maxEntries: number
  maxUncompressedBytes: number
  maxEntryBytes: number
  /** 仅用于文档内的指定组件。归档导入须读取全部条目，以验证各条目的 CRC。 */
  select?: (path: string) => boolean
  /** 协议处理优先级，0–255。物理边界和校验仍按文件中的实际位置计算。 */
  priority?: (path: string) => number
}

const readDirectory = async (file: File, signal?: AbortSignal, limits?: ArchiveLimits) => {
  const { count, offset, size } = await archiveDirectory(file.size, (start, length) =>
    readBytes(file, start, length)
  )
  const read = windowReader(file)
  if (limits && count > limits.maxEntries) {
    invalid()
  }
  const ranks = limits?.priority ? new Uint8Array(count) : null
  let uncompressed = 0
  const limit = offset + size
  const paths = new Set<string>()
  let capacity = Math.min(count, 8192)
  let central = new Uint32Array(capacity)
  let local = new Uint32Array(capacity)
  let cursor = offset
  let lastYield = Date.now()
  let sorted = true
  for (let index = 0; index < count; index++) {
    if ((index & 0xff) === 0) {
      if (Date.now() - lastYield >= 16) {
        await yieldToMain()
        lastYield = Date.now()
      }
      signal?.throwIfAborted()
    }
    const entry = await centralEntry(read, cursor, limit, offset)
    uncompressed += entry.size
    if (limits && (entry.size > limits.maxEntryBytes || uncompressed > limits.maxUncompressedBytes)) {
      invalid()
    }
    const path = entry.path.endsWith('/') ? entry.path.slice(0, -1) : entry.path
    if (paths.has(path)) {
      invalid()
    }
    paths.add(path)
    if (index === capacity) {
      capacity = Math.min(count, capacity * 2)
      const newCentral = new Uint32Array(capacity)
      const newLocal = new Uint32Array(capacity)
      newCentral.set(central)
      newLocal.set(local)
      central = newCentral
      local = newLocal
    }
    central[index] = cursor
    local[index] = entry.offset
    if (ranks && limits?.priority) {
      ranks[index] = limits.priority(entry.path)
    }
    if (index && entry.offset <= local[index - 1]) {
      sorted = false
    }
    cursor = entry.next
  }
  paths.clear()
  if (cursor !== limit) {
    invalid()
  }
  const order = sorted ? null : new Uint32Array(count)
  if (order) {
    for (let i = 0; i < count; i++) {
      order[i] = i
    }
    order.sort((a, b) => local[a] - local[b])
    for (let i = 1; i < count; i++) {
      if (local[order[i - 1]] === local[order[i]]) {
        invalid()
      }
    }
  }
  const index = (i: number) => order?.[i] ?? i
  let logicalOrder: Uint32Array | undefined
  if (ranks) {
    // 通常导出即为协议顺序，仅对重打包、图片交错的归档按优先级稳定分组。
    const starts = new Uint32Array(256)
    let monotonic = true
    for (let i = 0; i < count; i++) {
      const rank = ranks[index(i)]
      starts[rank]++
      if (i && rank < ranks[index(i - 1)]) {
        monotonic = false
      }
    }
    if (!monotonic) {
      logicalOrder = new Uint32Array(count)
      let position = 0
      for (let rank = 0; rank < starts.length; rank++) {
        const groupSize = starts[rank]
        starts[rank] = position
        position += groupSize
      }
      for (let i = 0; i < count; i++) {
        logicalOrder[starts[ranks[index(i)]]++] = i
      }
    }
  }
  const get = async (logicalIndex: number) => {
    const i = logicalOrder?.[logicalIndex] ?? logicalIndex
    const n = index(i)
    const entry = await centralEntry(read, central[n], limit, offset)
    if (entry.offset !== local[n] || entry.next !== (central[n + 1] ?? limit)) {
      invalid()
    }
    return { entry, boundary: i + 1 < count ? local[index(i + 1)] : offset }
  }
  return { count, get }
}

const readEntryOffset = async (read: ReadWindow, entry: Entry, boundary: number) => {
  if (entry.offset + 30 > boundary) {
    invalid()
  }
  // 合并预读本地文件头 + 文件名 + 常见长度扩展区，绝大部分条目只需 1 次文件切片 IPC。
  const prefetchLen = Math.min(
    boundary - entry.offset,
    30 + entry.name.length + LOCAL_HEADER_PREFETCH_EXTRA
  )
  const head = await read(entry.offset, prefetchLen)
  const view = viewOf(head)
  const nameLength = view.getUint16(26, true)
  const extraLength = view.getUint16(28, true)
  const start = entry.offset + 30 + nameLength + extraLength
  const end = start + entry.compressedSize
  if (
    view.getUint32(0, true) !== 0x04034b50 ||
    view.getUint16(6, true) !== entry.flags ||
    view.getUint16(8, true) !== entry.method ||
    nameLength !== entry.name.length ||
    end > boundary
  ) {
    invalid()
  }
  const hasDescriptor = (entry.flags & 8) !== 0
  const localCrc = view.getUint32(14, true)
  const metaLen = nameLength + extraLength
  const metadata =
    30 + metaLen <= head.length
      ? head.subarray(30, 30 + metaLen)
      : await read(entry.offset + 30, metaLen)
  for (let i = 0; i < entry.name.length; i++) {
    if (entry.name[i] !== metadata[i]) {
      invalid()
    }
  }
  const local = checkExtra(
    metadata.subarray(nameLength),
    view.getUint32(22, true),
    view.getUint32(18, true)
  )
  if (
    (localCrc !== entry.crc && (!hasDescriptor || localCrc !== 0)) ||
    (local.compressed !== entry.compressedSize && (!hasDescriptor || local.compressed !== 0)) ||
    (local.size !== entry.size && (!hasDescriptor || local.size !== 0))
  ) {
    invalid()
  }
  if (hasDescriptor) {
    const wide = local.wide || entry.wide
    const bytes = wide ? 20 : 12
    if (end + bytes > boundary) {
      invalid()
    }
    const descriptor = viewOf(await read(end, Math.min(bytes + 4, boundary - end)))
    const matches = (shift: number) =>
      shift + bytes <= descriptor.byteLength &&
      descriptor.getUint32(shift, true) === entry.crc &&
      descriptor.getUint32(shift + 4, true) === entry.compressedSize &&
      descriptor.getUint32(shift + (wide ? 12 : 8), true) === entry.size &&
      (!wide ||
        (descriptor.getUint32(shift + 8, true) === 0 &&
          descriptor.getUint32(shift + 16, true) === 0))
    // Without a signature an actual CRC can itself equal the optional signature.
    if (!matches(0) && !(descriptor.getUint32(0, true) === 0x08074b50 && matches(4))) {
      invalid()
    }
  }
  return start
}

/** 流式产出的单个归档文件条目：包含规范化 NFC 路径、声明解压字节数与分块字节流。 */
export type ArchiveEntry = {
  path: string
  size: number
  stream: AsyncIterable<Uint8Array>
}

/**
 * 按条目在文件中的物理顺序逐条、逐块解压，跳过目录条目。
 * 调用方必须消费完当前条目的数据，再请求下一个条目。
 */
export async function* readArchive(
  file: File,
  signal?: AbortSignal,
  limits?: ArchiveLimits
): AsyncGenerator<ArchiveEntry> {
  const directory = await readDirectory(file, signal, limits)
  const read = windowReader(file)
  const lowPerf = isLowPerfDevice()
  const inflateChunkBytes = lowPerf ? LOW_PERF_INFLATE_CHUNK_BYTES : NORMAL_INFLATE_CHUNK_BYTES
  const yieldBudgetMs = lowPerf ? 12 : 20
  let lastYieldAt = Date.now()
  for (let index = 0; index < directory.count; index++) {
    signal?.throwIfAborted()
    const { entry, boundary } = await directory.get(index)
    const start = await readEntryOffset(read, entry, boundary)
    if (limits?.select && !limits.select(entry.path)) {
      continue
    }
    if ((index & 0xff) === 0 && Date.now() - lastYieldAt >= yieldBudgetMs) {
      await yieldToMain()
      lastYieldAt = Date.now()
    }
    let completed = false
    const stream = async function* (): AsyncGenerator<Uint8Array> {
      if (
        entry.method === 8 &&
        entry.size <= 64 * 1024 &&
        entry.compressedSize <= inflateChunkBytes
      ) {
        // Avoid allocating a streaming dictionary for each of 300k tiny chats.
        // One spare byte exposes output beyond the declared size even when the
        // inflater truncates its return value to fit the caller's buffer.
        if (!entry.compressedSize) {
          invalid()
        }
        const encoded = await read(start, entry.compressedSize)
        let decoded: Uint8Array
        try {
          decoded = inflateSync(encoded, { out: new Uint8Array(entry.size + 1) })
        } catch {
          return invalid()
        }
        if (
          decoded.length !== entry.size ||
          (updateCrc32(0xffffffff, decoded) ^ 0xffffffff) >>> 0 !== entry.crc
        ) {
          invalid()
        }
        yield decoded
        if (Date.now() - lastYieldAt >= yieldBudgetMs) {
          await yieldToMain()
          lastYieldAt = Date.now()
        }
        completed = true
        return
      }
      let written = 0
      let crc = 0xffffffff
      const pending: Uint8Array[] = []
      const append = (chunk: Uint8Array) => {
        written += chunk.length
        if (written > entry.size) {
          invalid()
        }
        crc = updateCrc32(crc, chunk)
        if (chunk.length) {
          pending.push(chunk)
        }
      }
      const inflate = entry.method === 8 ? new Inflate(append) : null
      for (let offset = 0; offset < entry.compressedSize; offset += READ_CHUNK_BYTES) {
        signal?.throwIfAborted()
        const chunk = await read(
          start + offset,
          Math.min(READ_CHUNK_BYTES, entry.compressedSize - offset)
        )
        if (!inflate) {
          append(chunk)
          for (let i = 0; i < pending.length; i++) {
            yield pending[i]
          }
          pending.length = 0
          if (Date.now() - lastYieldAt >= yieldBudgetMs) {
            await yieldToMain()
            lastYieldAt = Date.now()
          }
          continue
        }
        for (let cursor = 0; cursor < chunk.length; cursor += inflateChunkBytes) {
          const end = Math.min(cursor + inflateChunkBytes, chunk.length)
          signal?.throwIfAborted()
          try {
            inflate.push(chunk.subarray(cursor, end), offset + end === entry.compressedSize)
          } catch {
            invalid()
          }
          // yield 暂停解压，等待调用方完成异步写入；不缓存整个条目。
          for (let i = 0; i < pending.length; i++) {
            yield pending[i]
          }
          pending.length = 0
          if (Date.now() - lastYieldAt >= yieldBudgetMs) {
            await yieldToMain()
            lastYieldAt = Date.now()
          }
        }
      }
      if (written !== entry.size || (crc ^ 0xffffffff) >>> 0 !== entry.crc) {
        invalid()
      }
      completed = true
    }
    const item = { path: entry.path, size: entry.size, stream: stream() }
    if (entry.path.endsWith('/')) {
      await skipEntry(item)
    } else {
      yield item
    }
    if (!completed) {
      invalid()
    }
  }
}

/** 读出整个文本条目：直接流式 UTF-8 解码，跳过中间 Blob 包装与 Storage IPC 往返。 */
export const readEntryText = async (entry: ArchiveEntry): Promise<string> => {
  const decoder = new TextDecoder('utf-8', { fatal: true })
  const parts: string[] = []
  for await (const chunk of entry.stream) {
    parts.push(decoder.decode(chunk, { stream: true }))
  }
  const tail = decoder.decode()
  if (tail) {
    parts.push(tail)
  }
  return parts.length === 1 ? parts[0] : parts.join('')
}

/** 读出整个二进制条目：按 256KB 合并后封入 Blob，避免每 8KB 产生一个 Blink Blob 句柄，同时顺带嗅探前 16 字节。 */
export const readEntry = async (
  entry: ArchiveEntry,
  resolveType?: (head: Uint8Array) => string
): Promise<Blob> => {
  const parts: Blob[] = []
  const head = resolveType ? new Uint8Array(16) : null
  let headLen = 0
  const staging = new Uint8Array(Math.min(BLOB_COALESCE_BYTES, Math.max(entry.size, 1)))
  let stagingUsed = 0

  const flushStaging = () => {
    if (stagingUsed > 0) {
      parts.push(new Blob([staging.subarray(0, stagingUsed)]))
      stagingUsed = 0
    }
  }

  for await (const chunk of entry.stream) {
    if (head && headLen < 16) {
      const copyLen = Math.min(16 - headLen, chunk.length)
      head.set(chunk.subarray(0, copyLen), headLen)
      headLen += copyLen
    }
    if (chunk.length >= staging.length) {
      flushStaging()
      parts.push(new Blob([chunk as Uint8Array<ArrayBuffer>]))
      continue
    }
    if (stagingUsed + chunk.length > staging.length) {
      flushStaging()
    }
    staging.set(chunk, stagingUsed)
    stagingUsed += chunk.length
  }
  flushStaging()
  const type = resolveType && head ? resolveType(head.subarray(0, headLen)) : ''
  return parts.length === 1 && !type ? parts[0] : new Blob(parts, type ? { type } : undefined)
}

/** 不需要的条目也要读完，以校验大小与 CRC。 */
export const skipEntry = async (entry: ArchiveEntry): Promise<void> => {
  const reader = entry.stream[Symbol.asyncIterator]()
  while (!(await reader.next()).done) {
    // 丢弃数据。
  }
}
