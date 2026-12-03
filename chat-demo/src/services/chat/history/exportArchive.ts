import { yieldToMain } from '../../../app/devicePerf.js'
import { DeepSeekMigration } from '../../nativeBridge.js'
import * as db from '../db.js'
import type { Session } from '../types.js'
import { EXPORT_FORMAT_VERSION, type Manifest, type SessionIndexEntry } from './format.js'
import { INDEX_PATH, MANIFEST_PATH, imagePath, sessionPath } from './paths.js'
import { toIndexEntry, toSessionFile } from './toArchive.js'
import { writeArchive } from './zipWriter.js'

const json = (value: unknown) => new Blob([JSON.stringify(value)], { type: 'application/json' })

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
  for (let offset = 0; offset < text.length; offset += NATIVE_TEXT_CHUNK_CHARS) {
    await DeepSeekMigration.exportZipWriteChunk({
      exportId,
      dataUtf8: text.slice(offset, offset + NATIVE_TEXT_CHUNK_CHARS),
    })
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

/**
 * Android 原生零 OOM 流式 ZIP 导出：
 * - 第一阶段仅用 db.hasFile(id) 判断本地原件是否存在（0 字节 Blob 读入内存），逐条写入会话 JSON 并立即释放；
 * - 第二阶段按需逐张读取图片原件，按 384KB 分片流式写入 Android 原生 ZipOutputStream，峰值内存恒定 < 2MB。
 */
export const exportArchiveToNativeAndroid = async (
  sessions: Iterable<Session> | AsyncIterable<Session>,
  fileName: string,
  mode: 'save' | 'share'
): Promise<{ savedPath?: string }> => {
  const { exportId } = await DeepSeekMigration.exportZipBegin({ name: fileName, mode })
  let finished = false
  try {
    const manifest: Manifest = { export_format_version: EXPORT_FORMAT_VERSION }
    await writeNativeTextEntry(exportId, MANIFEST_PATH, JSON.stringify(manifest))

    const index: SessionIndexEntry[] = []
    const fileExistsCache = new Map<string, boolean>()
    const imageRefs: Array<{ path: string; fileId: string }> = []
    const seenImagePaths = new Set<string>()
    let sessionCount = 0

    for await (const session of sessions) {
      for (const message of session.messages) {
        if (message.role !== 'user') {
          continue
        }
        for (const file of message.files) {
          if (file.isImage && !fileExistsCache.has(file.id)) {
            fileExistsCache.set(file.id, await db.hasFile(file.id))
          }
        }
      }
      const data = toSessionFile(session, ({ id, name, isImage }) => {
        if (!isImage || !fileExistsCache.get(id)) {
          return null
        }
        const path = imagePath(session.id, id, name)
        if (!seenImagePaths.has(path)) {
          seenImagePaths.add(path)
          imageRefs.push({ path, fileId: id })
        }
        return path
      })
      await writeNativeTextEntry(exportId, sessionPath(session.id), JSON.stringify(data))
      index.push(toIndexEntry(data))
      sessionCount += 1
      if (sessionCount % 4 === 0) {
        await yieldToMain()
      }
    }

    await writeNativeTextEntry(exportId, INDEX_PATH, JSON.stringify(index))

    for (let i = 0; i < imageRefs.length; i++) {
      const ref = imageRefs[i]
      const blob = await db.loadFile(ref.fileId)
      if (blob && blob.size > 0) {
        await writeNativeBlobEntry(exportId, ref.path, blob, false)
      }
      if ((i + 1) % 4 === 0) {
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
  sessions: Iterable<Session> | AsyncIterable<Session>
): Promise<Blob> => {
  const manifest: Manifest = { export_format_version: EXPORT_FORMAT_VERSION }
  const entries = [{ name: MANIFEST_PATH, blob: json(manifest) }]
  const imageRefs: Array<{ path: string; fileId: string }> = []
  const seenImagePaths = new Set<string>()
  const index: SessionIndexEntry[] = []
  const fileExistsCache = new Map<string, boolean>()

  for await (const session of sessions) {
    for (const message of session.messages) {
      if (message.role === 'user') {
        for (const file of message.files) {
          if (file.isImage && !fileExistsCache.has(file.id)) {
            fileExistsCache.set(file.id, await db.hasFile(file.id))
          }
        }
      }
    }
    const data = toSessionFile(session, ({ id, name, isImage }) => {
      if (!isImage || !fileExistsCache.get(id)) {
        return null
      }
      const path = imagePath(session.id, id, name)
      if (!seenImagePaths.has(path)) {
        seenImagePaths.add(path)
        imageRefs.push({ path, fileId: id })
      }
      return path
    })
    entries.push({ name: sessionPath(session.id), blob: json(data) })
    index.push(toIndexEntry(data))
  }
  entries.push({ name: INDEX_PATH, blob: json(index) })

  const imageEntries: { name: string; blob: Blob }[] = []
  for (const ref of imageRefs) {
    const blob = await db.loadFile(ref.fileId)
    if (blob) {
      imageEntries.push({ name: ref.path, blob })
    }
  }
  return writeArchive(entries.concat(imageEntries))
}
