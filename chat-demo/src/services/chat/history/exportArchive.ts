import { yieldToMain } from '../../../app/devicePerf.js'
import { DeepSeekMigration } from '../../nativeBridge.js'
import * as db from '../db.js'
import type { Session } from '../types.js'
import { EXPORT_FORMAT_VERSION, type Manifest, type SessionIndexEntry } from './format.js'
import { INDEX_PATH, MANIFEST_PATH, imagePath, sessionPath } from './paths.js'
import { toIndexEntry, toSessionFile } from './toArchive.js'
import { ArchiveParts, writeArchive } from './zipWriter.js'

const encoder = new TextEncoder()
const json = (value: unknown) => encoder.encode(JSON.stringify(value))

// Emit the index at the end of the sessions, without holding the full object
// array and its JSON string together. Only the current row is serialized in JS.
const archiveIndex = () => {
  const parts = new ArchiveParts()
  let first = true
  parts.append(encoder.encode('['))
  return {
    add: (row: SessionIndexEntry) => {
      parts.append(encoder.encode((first ? '' : ',') + JSON.stringify(row)))
      first = false
    },
    finish: () => {
      parts.append(encoder.encode(']'))
      return parts.finish('application/json')
    },
  }
}

/** 单次写入原生桥接的文本分片（字符数）与二进制分片（字节数，384KB -> 512KB Base64） */
const NATIVE_TEXT_CHUNK_CHARS = 192 * 1024
const NATIVE_BINARY_CHUNK_BYTES = 384 * 1024

const bytesToBase64 = (bytes: Uint8Array): string => {
  let binary = ''
  for (let i = 0; i < bytes.length; i += 0x8000) {
    binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  }
  return btoa(binary)
}

const writeNativeTextEntry = async (
  exportId: string,
  entryName: string,
  text: string
): Promise<void> => {
  await DeepSeekMigration.exportZipOpenEntry({ exportId, entryName, compress: true })
  for (let offset = 0; offset < text.length; ) {
    let end = Math.min(text.length, offset + NATIVE_TEXT_CHUNK_CHARS)
    if (end < text.length && (text.charCodeAt(end - 1) & 0xfc00) === 0xd800) {
      end--
    }
    await DeepSeekMigration.exportZipWriteChunk({ exportId, dataUtf8: text.slice(offset, end) })
    offset = end
  }
  await DeepSeekMigration.exportZipCloseEntry({ exportId })
}

const writeNativeBlobEntry = async (
  exportId: string,
  entryName: string,
  blob: Blob,
  compress = false
): Promise<void> => {
  await DeepSeekMigration.exportZipOpenEntry({ exportId, entryName, compress })
  for (let offset = 0; offset < blob.size; offset += NATIVE_BINARY_CHUNK_BYTES) {
    const slice = blob.slice(offset, offset + NATIVE_BINARY_CHUNK_BYTES)
    const bytes = new Uint8Array(await slice.arrayBuffer())
    if (bytes.length > 0) {
      await DeepSeekMigration.exportZipWriteChunk({
        exportId,
        dataBase64: bytesToBase64(bytes),
      })
    }
  }
  await DeepSeekMigration.exportZipCloseEntry({ exportId })
}

/** 先登记归档中的图片路径，再逐张输出。待写原件直接复用快照，其余图片仅在写入时读取。 */
const archiveImages = (pending?: ReadonlyMap<string, Blob>) => {
  const available = new Map<string, boolean>()
  const refs = new Map<string, string>()
  const encodeSession = async (session: Session) => {
    for (const message of session.messages) {
      if (message.role !== 'user') {
        continue
      }
      for (const file of message.files) {
        if (file.isImage && !available.has(file.id)) {
          available.set(file.id, pending?.has(file.id) || (await db.hasFile(file.id)))
        }
      }
    }
    return toSessionFile(session, ({ id, name, isImage }) => {
      if (!isImage || !available.get(id)) {
        return null
      }
      const path = imagePath(session.id, id, name)
      if (refs.has(path) && refs.get(path) !== id) {
        throw new Error('Conflicting archive image paths')
      }
      refs.set(path, id)
      return path
    })
  }
  async function* entries() {
    for (const [path, id] of refs) {
      const blob = pending?.get(id) ?? (await db.loadFile(id))
      if (!blob) {
        throw new Error('Image disappeared during export')
      }
      yield { name: path, blob }
    }
  }
  return { encodeSession, entries }
}

/** Android 原生流式 ZIP 导出，逐条写入会话 JSON，按 384 KiB 分片写入图片。 */
export const exportArchiveToNativeAndroid = async (
  sessions: Iterable<Session> | AsyncIterable<Session>,
  fileName: string,
  mode: 'save' | 'share',
  pending?: ReadonlyMap<string, Blob>
): Promise<{ savedPath?: string }> => {
  const { exportId } = await DeepSeekMigration.exportZipBegin({ name: fileName, mode })
  let finished = false
  try {
    const manifest: Manifest = { export_format_version: EXPORT_FORMAT_VERSION }
    await writeNativeTextEntry(exportId, MANIFEST_PATH, JSON.stringify(manifest))

    const index = archiveIndex()
    const images = archiveImages(pending)
    let sessionCount = 0

    for await (const session of sessions) {
      const data = await images.encodeSession(session)
      await writeNativeTextEntry(exportId, sessionPath(session.id), JSON.stringify(data))
      index.add(toIndexEntry(data))
      sessionCount += 1
      if (sessionCount % 4 === 0) {
        await yieldToMain()
      }
    }

    await writeNativeBlobEntry(exportId, INDEX_PATH, index.finish(), true)

    let imageCount = 0
    for await (const { name, blob } of images.entries()) {
      await writeNativeBlobEntry(exportId, name, blob, false)
      if (++imageCount % 4 === 0) {
        await yieldToMain()
      }
    }

    const res = await DeepSeekMigration.exportZipFinish({ exportId })
    finished = true
    return { savedPath: res?.savedPath }
  } finally {
    if (!finished) {
      await DeepSeekMigration.exportZipAbort({ exportId }).catch(() => {})
    }
  }
}

/**
 * 按导出格式生成 ZIP（Web / iOS 路径）：manifest → 全部会话 JSON → index → 全部图片。没有账号信息，不写 user.json。
 * 只写出本地有原件的图片，每个会话目录各写一份；其他附件只有元数据。
 */
export const exportArchive = async (
  sessions: Iterable<Session> | AsyncIterable<Session>,
  pending?: ReadonlyMap<string, Blob>
): Promise<Blob> => {
  const manifest: Manifest = { export_format_version: EXPORT_FORMAT_VERSION }
  async function* entries() {
    yield { name: MANIFEST_PATH, blob: json(manifest) }
    const images = archiveImages(pending)
    const index = archiveIndex()
    for await (const session of sessions) {
      const data = await images.encodeSession(session)
      index.add(toIndexEntry(data))
      yield { name: sessionPath(session.id), sessionId: session.id, blob: json(data) }
    }
    yield { name: INDEX_PATH, blob: index.finish() }
    yield* images.entries()
  }
  return writeArchive(entries())
}
