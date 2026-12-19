/**
 * @fileoverview 历史归档（ZIP）流式校验与暂存导入服务。
 *
 * 模块职责：
 * - 校验导出归档的 ZIP 容器合法性、`manifest.json` 存在性及导出格式版本兼容性；
 * - 按优先级流式遍历会话 JSON、`chat_session_index.json` 与附件原件，分批写入 IndexedDB 暂存表（`sessionsStaging` / `filesStaging`）；
 * - 嗅探附件头部魔数补齐图片 MIME，并对跨会话共享的同 ID 附件做逐块字节一致性核验。
 *
 * 调用链与依赖：
 * - 上游：`services/chat/backup.ts`（`importHistory` / `importHistoryFromBytes`）；
 * - 下游：`zipReader.ts`（流式解压与 CRC32 校验）、`schema.ts`（结构化白名单校验）、`toLocal.ts`（归档结构转本地会话树）、`sessionIndex.ts`（流式索引扫描）、`../db.js`（暂存表批量写入）。
 *
 * 核心约束与事务边界：
 * - 全程仅写入 `*Staging` 暂存对象仓库，绝不在读取与解压阶段长持 IndexedDB 写事务，确保失败或中止时正式会话零污染；
 * - 附件单文件硬上限 64 MiB，会话 JSON 单文件上限 64 MiB，`manifest.json` 上限 64 KiB；
 * - 低性能设备自动缩小会话与图片刷盘批次（`STAGING_BATCH_SIZE` / `IMAGE_BATCH_BYTES`），控制峰值内存占用。
 */
import { isLowPerfDevice } from '../../../app/devicePerf.js'
import * as db from '../db.js'
import { BackupError, fail } from './errors.js'
import { sameFileContents } from './merge.js'
import { visitIndex } from './sessionIndex.js'
import { INDEX_PATH, MANIFEST_PATH, USER_PATH, parseSessionPath, sessionFilesDir } from './paths.js'
import { checkManifest, readSessionFile } from './schema.js'
import { toLocalSession } from './toLocal.js'
import {
  ArchiveError,
  isZipFile,
  readArchive,
  readEntry,
  readEntryText,
  skipEntry,
  type ArchiveEntry,
} from './zipReader.js'

/** 从原件前 16 字节补充图片 MIME（零对象分配）；无法识别时为空字符串，图片身份仍由归档的 is_image 决定。 */
const imageType = (bytes: Uint8Array): string => {
  const len = bytes.length
  if (len >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return 'image/jpeg'
  }
  if (
    len >= 8 &&
    bytes[0] === 0x89 &&
    bytes[1] === 0x50 &&
    bytes[2] === 0x4e &&
    bytes[3] === 0x47 &&
    bytes[4] === 0x0d &&
    bytes[5] === 0x0a &&
    bytes[6] === 0x1a &&
    bytes[7] === 0x0a
  ) {
    return 'image/png'
  }
  if (
    len >= 6 &&
    bytes[0] === 0x47 &&
    bytes[1] === 0x49 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x38 &&
    (bytes[4] === 0x37 || bytes[4] === 0x39) &&
    bytes[5] === 0x61
  ) {
    return 'image/gif'
  }
  if (
    len >= 12 &&
    bytes[0] === 0x52 &&
    bytes[1] === 0x49 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x46 &&
    bytes[8] === 0x57 &&
    bytes[9] === 0x45 &&
    bytes[10] === 0x42 &&
    bytes[11] === 0x50
  ) {
    return 'image/webp'
  }
  if (len >= 2 && bytes[0] === 0x42 && bytes[1] === 0x4d) {
    return 'image/bmp'
  }
  if (
    len >= 4 &&
    ((bytes[0] === 0x49 && bytes[1] === 0x49 && bytes[2] === 0x2a && bytes[3] === 0x00) ||
      (bytes[0] === 0x4d && bytes[1] === 0x4d && bytes[2] === 0x00 && bytes[3] === 0x2a))
  ) {
    return 'image/tiff'
  }
  if (
    len >= 12 &&
    bytes[4] === 0x66 &&
    bytes[5] === 0x74 &&
    bytes[6] === 0x79 &&
    bytes[7] === 0x70 &&
    bytes[8] === 0x61 &&
    bytes[9] === 0x76 &&
    bytes[10] === 0x69 &&
    (bytes[11] === 0x66 || bytes[11] === 0x73)
  ) {
    return 'image/avif'
  }
  return ''
}

/** 读取并解析 ZIP 条目中的 JSON，超出单条目字节阈值或语法损坏时抛出标准化 `BackupError`。 */
const readJson = async (entry: ArchiveEntry): Promise<unknown> => {
  const limit = entry.path === MANIFEST_PATH ? 64 * 1024 : 64 * 1024 * 1024
  if (entry.size > limit) {
    fail('backupIncomplete')
  }
  const text = await readEntryText(entry)
  try {
    return JSON.parse(text)
  } catch {
    return fail('backupInvalidJson')
  }
}

/** 匹配会话专属附件目录前缀 `chat_sessions/{sessionId}_files/` 并捕获规范化后的会话 ID。 */
const SESSION_FILES_DIR_PATTERN = /^chat_sessions\/([^/]+)_files\//

/**
 * 检查 ZIP 格式、必需的 manifest 条目及格式版本。支持重新打包后条目顺序变化。
 * 校验失败时保留正在生成的回答和现有暂存数据。
 */
export const checkArchiveFormat = async (file: File, signal?: AbortSignal) => {
  if (!(await isZipFile(file))) {
    fail('backupUnrecognized')
  }
  const entries = readArchive(file, signal, {
    maxEntries: 1_000_000,
    maxEntryBytes: 512 * 1024 * 1024,
    maxUncompressedBytes: 0xffffffff,
    priority: (path) => {
      if (path === MANIFEST_PATH) {
        return 0
      }
      if (path === USER_PATH) {
        return 1
      }
      if (parseSessionPath(path) !== null) {
        return 2
      }
      return path === INDEX_PATH ? 3 : 4
    },
  })
  try {
    const first = await entries.next()
    if (first.done || first.value.path !== MANIFEST_PATH) {
      return fail('backupUnrecognized')
    }
    checkManifest(await readJson(first.value))
    // Resume this iterator only after local writes have drained. Rebuilding a
    // 300k-name directory a second time doubles preflight work and GC pressure.
    return { entries, signal }
  } catch (error) {
    throw error instanceof ArchiveError ? new BackupError('backupIncomplete') : error
  }
}

/**
 * 校验 manifest 后继续读取会话、索引与原件，也支持条目按会话与图片交错排列。
 * 调用方负责清空暂存。返回正式合并每页最多可读的会话数。
 */
export const importArchive = async (
  source: File | Awaited<ReturnType<typeof checkArchiveFormat>>,
  onProgress?: (progress: { sessions: number; images: number }) => void,
  requestSignal?: AbortSignal
): Promise<number> => {
  const { entries, signal } =
    'entries' in source ? source : await checkArchiveFormat(source, requestSignal)
  const lowPerf = isLowPerfDevice()
  // The same lookup detects duplicate files, missing IDs and repeated index entries.
  // A value of -1 marks a row already matched to its message count.
  const imported = new Map<string, number>()
  // ZIP filenames are NFC. Database keys and index IDs keep their original string.
  const normalizedAliases = new Set<string>()
  const ownsImagePath = (path: string) => {
    const id = SESSION_FILES_DIR_PATTERN.exec(path)?.[1]
    return id !== undefined && (imported.has(id) || normalizedAliases.has(id))
  }
  const sessionsWithImages = new Set<string>()
  const images = new Map<string, string>()
  /** 已保存的原件：文件 ID → MIME。同一图片出现在多个会话目录时只保存一次。 */
  const stored = new Map<string, string>()
  const sizes = new Map<string, number>()
  let index = false
  let currentSessionId: string | undefined
  let currentSessionDir = ''
  const stagingBatch: Awaited<ReturnType<typeof toLocalSession>>['session'][] = []
  const STAGING_BATCH_SIZE = lowPerf ? 64 : 192
  const STAGING_BATCH_BYTES = lowPerf ? 256 * 1024 : 1024 * 1024
  let stagedBytes = 0
  let largest = 1
  const imageBatch: db.StoredFile[] = []
  let imageBatchBytes = 0
  const IMAGE_BATCH_COUNT = lowPerf ? 8 : 16
  const IMAGE_BATCH_BYTES = lowPerf ? 3 * 1024 * 1024 : 8 * 1024 * 1024
  let lastProgressAt = 0

  const emitProgress = (force = false) => {
    if (!onProgress) {
      return
    }
    const now = Date.now()
    if (force || now - lastProgressAt >= 100) {
      lastProgressAt = now
      onProgress({ sessions: imported.size, images: stored.size })
    }
  }

  const flushSessions = async () => {
    if (stagingBatch.length === 0) {
      return
    }
    const batch = stagingBatch.splice(0, stagingBatch.length)
    await db.addStagingSessions(batch)
    stagedBytes = 0
    emitProgress()
  }

  const flushImages = async () => {
    if (imageBatch.length === 0) {
      return
    }
    const batch = imageBatch.splice(0, imageBatch.length)
    imageBatchBytes = 0
    await db.saveStagingFiles(batch)
    emitProgress()
  }

  const saveImage = async (entry: ArchiveEntry, id: string) => {
    if (entry.size > 64 * 1024 * 1024) {
      fail('backupInvalidFiles')
    }
    let detectedType = ''
    const blob = await readEntry(entry, (head) => {
      detectedType = imageType(head)
      return detectedType
    })
    if (stored.has(id)) {
      const first =
        imageBatch.find((file) => file.id === id)?.blob ?? (await db.loadStagingFile(id))
      if (!first || !(await sameFileContents(first, blob, signal))) {
        fail('backupInvalidFiles')
      }
      return
    }
    stored.set(id, detectedType)
    sizes.set(id, blob.size)
    imageBatch.push({ id, blob })
    imageBatchBytes += entry.size
    if (imageBatch.length >= IMAGE_BATCH_COUNT || imageBatchBytes >= IMAGE_BATCH_BYTES) {
      await flushImages()
    } else {
      emitProgress()
    }
  }

  try {
    for await (const entry of entries) {
      const { path } = entry
      const sessionId = parseSessionPath(path)
      if (path === USER_PATH && !index && imported.size === 0) {
        // 账号信息（已脱敏）不导入；文件可能缺失。
        await skipEntry(entry)
      } else if (
        /(?:^|\/)\.DS_Store$/.test(path) ||
        (path.startsWith('__MACOSX/') && /\/\._[^/]+$/.test(path))
      ) {
        // Finder 资源分支仍参与大小、边界和 CRC 校验。
        await skipEntry(entry)
      } else if (path === 'yejian_meta.json' || path.startsWith('yejian/')) {
        // 兼容第三方衍生客户端（如夜笺）附带的扩展元数据/配置条目，导入时跳过。
        await skipEntry(entry)
      } else if (sessionId !== null && !index) {
        const local = toLocalSession(readSessionFile(await readJson(entry)))
        const id = local.session.id
        if (id.normalize('NFC') !== sessionId || imported.has(id)) {
          fail('backupIncomplete')
        }
        if (id !== sessionId) {
          normalizedAliases.add(sessionId)
        }
        imported.set(id, local.session.messages.length)
        currentSessionId = id
        currentSessionDir = sessionFilesDir(id)
        if (local.images.size > 0) {
          sessionsWithImages.add(id)
          for (const [imagePath, id] of local.images) {
            images.set(imagePath, id)
          }
        }
        stagedBytes += entry.size
        largest = Math.max(largest, entry.size)
        stagingBatch.push(local.session)
        if (stagingBatch.length >= STAGING_BATCH_SIZE || stagedBytes >= STAGING_BATCH_BYTES) {
          await flushSessions()
        }
      } else if (path === INDEX_PATH && !index) {
        await flushSessions()
        let rows = 0
        await visitIndex(entry, ({ id, message_count }) => {
          if (imported.get(id) !== message_count) {
            fail('backupIncomplete')
          }
          imported.set(id, -1)
          rows++
        })
        if (rows !== imported.size) {
          fail('backupIncomplete')
        }
        index = true
      } else if (
        index
          ? ownsImagePath(path)
          : currentSessionId !== undefined && path.startsWith(currentSessionDir)
      ) {
        await flushSessions()
        // 没有被引用的条目不保存，引用了但缺失的图片只展示文件名。
        const id = images.get(path)
        await (id === undefined ? skipEntry(entry) : saveImage(entry, id))
      } else {
        fail('backupIncomplete')
      }
    }
    await flushSessions()
    await flushImages()
    emitProgress(true)
  } catch (error) {
    throw error instanceof ArchiveError ? new BackupError('backupIncomplete') : error
  }
  if (!index) {
    fail('backupIncomplete')
  }
  await db.updateStagingFileTypes(stored, sessionsWithImages, signal, sizes)
  // The commit will read staged rows in a different order. Size pages against
  // the largest decoded source record, never just the average.
  return Math.max(1, Math.min(STAGING_BATCH_SIZE, Math.floor(STAGING_BATCH_BYTES / largest)))
}
