import { yieldToMain } from '../../../app/devicePerf.js'
import { parseSessionPath } from './paths.js'
import { archiveFooter, updateCrc32, ZIP_SIZE_LIMIT } from './zipFormat.js'

const CHUNK = 256 * 1024
const encoder = new TextEncoder()
const decoder = new TextDecoder()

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
 * Group tiny records into browser-backed Blob parts. Retain neither one handle per
 * session nor an accumulating JS byte array for the local data, index or directory.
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

  attach(blob: Blob) {
    if (this.size + blob.size >= ZIP_SIZE_LIMIT) {
      throw new ArchiveLimitError()
    }
    this.flush()
    this.parts.push(blob)
    this.size += blob.size
  }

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
