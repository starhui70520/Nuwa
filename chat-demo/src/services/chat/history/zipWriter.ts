/**
 * @fileoverview 浏览器端低堆内存占用流式 ZIP 归档写入器（STORE 无压缩直通封装）。
 *
 * 模块职责：
 * - 将会话 JSON 字节流与附件原件 `Blob` 组装为标准兼容的 ZIP（含自动切换 ZIP64 尾部目录），用于 Web 与 iOS 端历史导出；
 * - 通过 `ArchiveParts` 将零碎小记录聚合为 256 KiB 浏览器托管 `Blob` 分片，大附件直接零拷贝挂载原 `Blob` 引用；
 * - 使用 64 分桶集合对导出路径精确去重，防止大库扩容触发 V8 老生代双倍内存尖峰。
 *
 * 调用链与依赖：
 * - 上游：`./exportArchive.ts`（`exportArchive`）；
 * - 下游：`../../../app/devicePerf.js`（`yieldToMain`）、`./paths.js`、`./zipFormat.js`。
 *
 * 核心约束：
 * - 统一采用 STORE（Method 0）并在 Local Header 与 Central Directory 中前置写入精确大小与 CRC32，确保所有顺序流式解压器均无需回溯 Data Descriptor；
 * - 总归档尺寸逼近 `ZIP_SIZE_LIMIT`（4 GiB - 1）或单路径 UTF-8 超过 65,535 字节时立即抛出 `ArchiveLimitError`。
 */
import { yieldToMain } from '../../../app/devicePerf.js'
import { parseSessionPath } from './paths.js'
import { archiveFooter, updateCrc32, ZIP_SIZE_LIMIT } from './zipFormat.js'

const CHUNK = 256 * 1024
const encoder = new TextEncoder()
const decoder = new TextDecoder()

/** 导出归档体积或单条目路径长度超出 ZIP 协议支持上限时抛出的专用异常。 */
export class ArchiveLimitError extends Error {
  constructor() {
    super('History archive exceeds the supported ZIP size')
    this.name = 'ArchiveLimitError'
  }
}

const invalid = (): never => {
  throw new Error('Invalid history archive entry')
}

/** 与读取端保持相同路径规则，成品必须能再次导入。 */
const entryName = (name: string) => {
  const normalized = name.normalize('NFC')
  if (
    !normalized ||
    normalized.includes('\\') ||
    normalized.includes('\0') ||
    /^[A-Za-z]:/.test(normalized) ||
    normalized.split('/').some((part) => !part || part === '.' || part === '..')
  ) {
    invalid()
  }
  const bytes = encoder.encode(normalized)
  if (bytes.length > 0xffff) {
    throw new ArchiveLimitError()
  }
  if (decoder.decode(bytes) !== normalized) {
    invalid()
  }
  return { normalized, bytes }
}

/**
 * 分块聚合器：将高频零碎字节拷贝入固定 256 KiB 缓冲区后刷入浏览器托管的 `Blob` 列表，
 * 既避免每条会话产生独立 Blink Blob 句柄，又不在 JS 堆中保留全量字节数组。
 */
export class ArchiveParts {
  private readonly parts: Blob[] = []
  private readonly buffer = new Uint8Array(CHUNK)
  private used = 0
  size = 0

  private flush() {
    if (!this.used) {
      return
    }
    this.parts.push(new Blob([this.buffer.subarray(0, this.used)]))
    this.used = 0
  }

  /** 追加一段内存字节，超出总容量上限时抛 `ArchiveLimitError`，填满 256 KiB 自动刷入分片。 */
  append(bytes: Uint8Array) {
    if (this.size + bytes.length >= ZIP_SIZE_LIMIT) {
      throw new ArchiveLimitError()
    }
    for (let i = 0; i < bytes.length; ) {
      const n = Math.min(CHUNK - this.used, bytes.length - i)
      this.buffer.set(bytes.subarray(i, i + n), this.used)
      this.used += n
      if (this.used === CHUNK) {
        this.flush()
      }
      i += n
    }
    this.size += bytes.length
  }

  /** 刷出当前缓冲区并零拷贝挂载外部大体积 `Blob`（如图片原件或中央目录）。 */
  attach(blob: Blob) {
    if (this.size + blob.size >= ZIP_SIZE_LIMIT) {
      throw new ArchiveLimitError()
    }
    this.flush()
    this.parts.push(blob)
    this.size += blob.size
  }

  /** 刷出残余缓冲区并封装为最终指定 MIME 类型的总 `Blob`。 */
  finish(type = ''): Blob {
    this.flush()
    return new Blob(this.parts, { type })
  }
}

type Source = { name: string; blob: Blob | Uint8Array; sessionId?: string }

/**
 * 用完整的规范路径判重。会话文件固定前后缀可省去，ID 相等时直接保留列表中的字符串。
 * 其余路径单独存放，避免和同名 ID 冲突。CRC 只选择分桶，不能代替精确比较。
 * 拆小集合可避免 26 万项之后单次扩容时旧表和新表同时占用低内存浏览器的老生代。
 */
const archiveNames = () => {
  const buckets = Array.from({ length: 64 }, () => new Set<string>())
  return (path: string, bytes: Uint8Array, sessionId?: string) => {
    const id = parseSessionPath(path)
    const key = id !== null && id === sessionId ? sessionId : (id ?? path)
    const bucket = buckets[(id === null ? 0 : 32) + (updateCrc32(0xffffffff, bytes) & 31)]
    if (bucket.has(key)) {
      invalid()
    }
    bucket.add(key)
  }
}

const checksum = async (blob: Blob) => {
  let crc = 0xffffffff
  for (let start = 0; start < blob.size; start += CHUNK) {
    const end = Math.min(start + CHUNK, blob.size)
    const bytes = new Uint8Array(await blob.slice(start, end).arrayBuffer())
    if (bytes.length !== end - start) {
      invalid()
    }
    crc = updateCrc32(crc, bytes)
  }
  return crc
}

// STORE with known sizes and CRC in both headers also works with sequential
// readers that can't skip descriptors on uncompressed entries.
const header = (central: boolean, length: number, crc: number, size: number, offset: number) => {
  const bytes = new Uint8Array(central ? 46 : 30)
  const view = new DataView(bytes.buffer)
  view.setUint32(0, central ? 0x02014b50 : 0x04034b50, true)
  if (central) {
    view.setUint16(4, 20, true)
    view.setUint32(42, offset, true)
  }
  const base = central ? 6 : 4
  view.setUint16(base, 20, true)
  view.setUint16(base + 2, 0x800, true)
  view.setUint16(base + 8, 0x21, true) // 1980-01-01
  view.setUint32(base + 10, crc, true)
  view.setUint32(base + 14, size, true)
  view.setUint32(base + 18, size, true)
  view.setUint16(base + 22, length, true)
  return bytes
}

/**
 * 流式消费同步或异步条目源并打包生成标准 `application/zip` Blob；每 16ms 自动让出主线程以防界面卡顿。
 */
export const writeArchive = async (
  entries: Iterable<Source> | AsyncIterable<Source>
): Promise<Blob> => {
  const data = new ArchiveParts()
  const directory = new ArchiveParts()
  const checkName = archiveNames()
  let count = 0
  let lastYield = Date.now()
  for await (const { name, blob, sessionId } of entries) {
    const { normalized, bytes } = entryName(name)
    checkName(normalized, bytes, sessionId)
    count++
    const offset = data.size
    const size = blob instanceof Uint8Array ? blob.byteLength : blob.size
    const footerSize = count >= 0xffff ? 98 : 22
    if (size + offset + directory.size + 76 + 2 * bytes.length + footerSize >= ZIP_SIZE_LIMIT) {
      throw new ArchiveLimitError()
    }
    const payload =
      blob instanceof Uint8Array || size >= CHUNK ? blob : new Uint8Array(await blob.arrayBuffer())
    if (payload instanceof Uint8Array && payload.byteLength !== size) {
      invalid()
    }
    const running =
      payload instanceof Uint8Array ? updateCrc32(0xffffffff, payload) : await checksum(payload)
    const crc = (running ^ 0xffffffff) >>> 0
    data.append(header(false, bytes.length, crc, size, offset))
    data.append(bytes)
    if (payload instanceof Uint8Array) {
      data.append(payload)
    } else {
      data.attach(payload)
    }
    directory.append(header(true, bytes.length, crc, size, offset))
    directory.append(bytes)
    if (Date.now() - lastYield >= 16) {
      await yieldToMain()
      lastYield = Date.now()
    }
  }
  const footer = archiveFooter(count, directory.size, data.size)
  data.attach(directory.finish())
  data.append(footer)
  return data.finish('application/zip')
}
