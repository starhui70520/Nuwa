/**
 * 模块职责：历史会话标准 ZIP 备份归档（Format v3）的低内存流式打包引擎，同时提供 Web/iOS `Blob` 流式拼装与 Android 原生桥接分片直写落盘双通道。
 * 调用链与依赖：被 `chat/backup.ts` 动态按需导入（`await import('./history/exportArchive.js')`）；下游依赖 `chat/db.ts`、`history/toArchive.ts`、`history/paths.ts`、`history/zipWriter.ts`、`devicePerf.ts` 与 `nativeBridge.ts`。
 * 核心约束：
 * - 归档条目顺序严格遵循导入器流式校验契约：`manifest.json` -> `chat_sessions/<id>.json` -> `chat_session_index.json` -> 图片/附件原件；不写出任何 `user.json` 或账号凭据；
 * - 低内存流式不变量：`archiveIndex` 按行增量编码 JSON 数组字节片，不在 JS 堆中同时驻留全量索引对象数组与整串 JSON；附件在会话遍历阶段仅通过 `db.hasFile` 检查主键存在性并分配去重路径（同名异 ID 自动加 `~2_` 前缀消歧），实际原件 `Blob` 仅在末尾写出阶段逐个加载；
 * - Android 原生导出（`exportArchiveToNativeAndroid`）文本按 `192K` 字符分片（切分点自动回退半个 UTF-16 高位代理项 `0xd800..0xdbff` 防截断 Emoji）、二进制按 `384 KiB`（对应 `512 KiB` Base64）分片写入原生 ZipOutputStream，异常时在 `finally` 中确保调用 `exportZipAbort` 清理临时文件。
 */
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
const archiveOriginals = (fullBackup: boolean, pending?: ReadonlyMap<string, Blob>) => {
  const available = new Map<string, boolean>()
  const refs = new Map<string, string>()
  const encodeSession = async (session: Session) => {
    for (const message of session.messages) {
      if (message.role !== 'user') {
        continue
      }
      for (const file of message.files) {
        if ((file.isImage || fullBackup) && !available.has(file.id)) {
          available.set(file.id, pending?.has(file.id) || (await db.hasFile(file.id)))
        }
      }
    }
    return toSessionFile(
      session,
      ({ id, name, isImage }) => {
        if ((!isImage && !fullBackup) || !available.get(id)) {
          return null
        }
        const base = imagePath(session.id, id, name)
        let path = base
        // 不改动消息中的原始文件名和文件 ID，只对 ZIP 内同名、不同内容的条目消歧。
        for (let suffix = 2; refs.has(path) && refs.get(path) !== id; suffix++) {
          const leaf = base.lastIndexOf('/') + 1
          path = base.slice(0, leaf) + '~' + suffix + '_' + base.slice(leaf)
        }
        refs.set(path, id)
        return path
      },
      fullBackup
    )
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
  pending?: ReadonlyMap<string, Blob>,
  fullBackup = false
): Promise<{ savedPath?: string }> => {
  const { exportId } = await DeepSeekMigration.exportZipBegin({ name: fileName, mode })
  let finished = false
  try {
    const manifest: Manifest = { export_format_version: EXPORT_FORMAT_VERSION }
    await writeNativeTextEntry(exportId, MANIFEST_PATH, JSON.stringify(manifest))

    const index = archiveIndex()
    const images = archiveOriginals(fullBackup, pending)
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
 * 仅完整本机备份写出本地文档和记忆正文。其他导出仍只附图片原件。
 */
export const exportArchive = async (
  sessions: Iterable<Session> | AsyncIterable<Session>,
  pending?: ReadonlyMap<string, Blob>,
  fullBackup = false
): Promise<Blob> => {
  const manifest: Manifest = { export_format_version: EXPORT_FORMAT_VERSION }
  async function* entries() {
    yield { name: MANIFEST_PATH, blob: json(manifest) }
    const images = archiveOriginals(fullBackup, pending)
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
