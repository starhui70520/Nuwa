import { formatDate } from '../../utils/format.js'
import { createId } from '../../utils/id.js'
import { DeepSeekMigration, isNativeAndroid, isNativeIos } from '../nativeBridge.js'
import { useSettings } from '../settings.js'
import { getVisibleMessages } from './branches.js'
import * as db from './db.js'
import { getContextRounds, getReplyText } from './reply.js'
import {
  mergeHistory,
  pendingSessionSnapshot,
  replaceHistory,
  setImportProgress,
  useChatStore,
} from './store.js'
import { toSessionSummary, type Message, type Session } from './types.js'

export { BackupError } from './history/errors.js'

// 导入、导出与全部删除串行处理，避免读取归档时数据被清空或两个替换事务交错。
let backupQueue: Promise<unknown> = Promise.resolve()

const enqueueBackup = <T>(run: () => Promise<T>): Promise<T> => {
  const task = backupQueue.then(() =>
    typeof navigator !== 'undefined' && navigator.locks
      ? navigator.locks.request('nuwa-history-staging', run)
      : run()
  )
  backupQueue = task.catch(() => {})
  return task
}

const backupFileName = (date: Date) => `deepseek_data-${formatDate(date)}.zip`

const sanitizeExportTitle = (title: string): string => {
  const cleaned = title
    .replace(/[\\/:*?"<>|\r\n\t]+/g, ' ')
    .trim()
    .replace(/\s+/g, '_')
    .slice(0, 32)
  return cleaned || 'session'
}

/** 只保留已加载的会话与待写 Blob 的引用。已落盘的原件仍分两阶段按需读取。 */
const captureExport = (selected?: ReadonlySet<string>) => {
  const { sessions, sessionCache } = useChatStore.getState()
  // The store replaces its summary array on edits. Keeping that snapshot avoids
  // building a second 300k-key directory for every full export.
  const summaries = selected ? sessions.filter((row) => selected.has(row.id)) : sessions
  const cached = new Map<string, Session>()
  const originals = new Map<string, Blob>()
  const snapshot = (id: string) => {
    const pending = pendingSessionSnapshot(id)
    const session = Object.hasOwn(sessionCache, id) ? sessionCache[id] : pending?.session
    if (session) {
      cached.set(id, session)
    }
    for (const file of pending?.files ?? []) {
      originals.set(file.id, file.blob)
    }
  }
  if (selected) {
    for (const id of selected) {
      snapshot(id)
    }
  } else {
    for (const summary of summaries) {
      snapshot(summary.id)
    }
  }
  const readSession = async (
    id: string,
    summary = summaries.find((row) => row.id === id)
  ): Promise<Session> => {
    const session = cached.get(id) ?? (await db.loadSession(id))
    if (!session) {
      throw new Error('History session disappeared during export')
    }
    return summary
      ? { ...session, ...toSessionSummary(summary), pinnedAt: summary.pinnedAt }
      : session
  }
  async function* readSessions(): AsyncGenerator<Session> {
    if (selected && selected.size !== summaries.length) {
      throw new Error('Selected session disappeared during export')
    }
    for (const summary of summaries) {
      yield await readSession(summary.id, summary)
    }
  }
  return { summaries, originals, readSession, readSessions }
}

/** 导出单个会话及其图片为标准 ZIP 归档，可再次导入到任意端。 */
export const exportSession = (sessionId: string): Promise<{ name: string; blob: Blob }> => {
  const source = captureExport(new Set([sessionId]))
  return enqueueBackup(async () => {
    const merged = await source.readSession(sessionId)
    const { exportArchive } = await import('./history/exportArchive.js')
    const now = new Date()
    const blob = await exportArchive([merged], source.originals)
    const safeTitle = sanitizeExportTitle(merged.title)
    return { name: `nuwa-${safeTitle}-${formatDate(now)}.zip`, blob }
  })
}

export type ExportDestination = 'share' | 'save'

/** 跨端保存或分享导出的文件（Android 支持系统分享 / 写入 Download/Nuwa，iOS 支持系统分享 / 文件保存，Web 支持分享或下载）。 */
export const saveExportArchive = async (
  name: string,
  blob: Blob,
  mode: ExportDestination = 'save'
): Promise<{ savedPath?: string }> => {
  if (isNativeIos() || isNativeAndroid()) {
    const res = await DeepSeekMigration.saveFileToDocuments({
      name,
      data: await blobToBase64(blob),
      mode,
    })
    return { savedPath: res?.savedPath }
  }
  const mime = name.toLowerCase().endsWith('.md')
    ? 'text/markdown;charset=utf-8'
    : 'application/zip'
  if (
    mode === 'share' &&
    typeof navigator !== 'undefined' &&
    typeof navigator.share === 'function'
  ) {
    const file = new File([blob], name, { type: mime })
    if (typeof navigator.canShare !== 'function' || navigator.canShare({ files: [file] })) {
      await navigator.share({ files: [file], title: name })
      return {}
    }
  }
  const url = URL.createObjectURL(blob)
  const link = document.createElement('a')
  link.href = url
  link.download = name
  link.click()
  setTimeout(() => URL.revokeObjectURL(url), 10_000)
  return {}
}

const exportSessionList = (
  source: Pick<ReturnType<typeof captureExport>, 'readSessions' | 'originals'>,
  fileName: string,
  mode: ExportDestination
): Promise<{ savedPath?: string }> =>
  enqueueBackup(async () => {
    if (isNativeAndroid()) {
      const { exportArchiveToNativeAndroid } = await import('./history/exportArchive.js')
      return exportArchiveToNativeAndroid(source.readSessions(), fileName, mode, source.originals)
    }
    const { exportArchive } = await import('./history/exportArchive.js')
    const blob = await exportArchive(source.readSessions(), source.originals)
    return saveExportArchive(fileName, blob, mode)
  })

/** 导出全部历史对话（Android 走原生流式落盘彻底规避 OOM 闪退；iOS/Web 沿用 Blob 保存/分享） */
export const exportAndSaveHistory = (
  mode: ExportDestination = 'save'
): Promise<{ savedPath?: string }> => {
  const fileName = backupFileName(new Date())
  return exportSessionList(captureExport(), fileName, mode)
}

/** 导出单个会话（Android 走原生流式落盘零 OOM） */
export const exportAndSaveSession = (
  sessionId: string,
  mode: ExportDestination = 'save'
): Promise<{ savedPath?: string }> => {
  const source = captureExport(new Set([sessionId]))
  const summary = source.summaries[0]
  const safeTitle = sanitizeExportTitle(summary?.title ?? '')
  const fileName = `nuwa-${safeTitle}-${formatDate(new Date())}.zip`
  return exportSessionList(source, fileName, mode)
}

/** 批量导出多选的若干会话为一个标准 ZIP 归档 */
export const exportAndSaveSessions = (
  sessionIds: string[],
  mode: ExportDestination = 'save'
): Promise<{ savedPath?: string }> => {
  if (sessionIds.length === 1) {
    return exportAndSaveSession(sessionIds[0], mode)
  }
  const source = captureExport(new Set(sessionIds))
  const fileName = `nuwa-selected-${source.summaries.length}-${formatDate(new Date())}.zip`
  return exportSessionList(source, fileName, mode)
}

/** 从指定会话中按勾选的轮次索引（0-based）构造一条独立可再导入的节选会话 */
export const buildFilteredSession = (
  session: Session,
  selectedRoundIndexes: ReadonlySet<number>
): Session | null => {
  const visible = getVisibleMessages(session)
  const rounds = getContextRounds(visible)
  const picked: Message[] = []
  for (let i = 0; i < rounds.length; i++) {
    if (!selectedRoundIndexes.has(i)) {
      continue
    }
    const [user, reply] = rounds[i]
    picked.push({ ...user }, { ...reply })
  }
  if (picked.length === 0) {
    return null
  }
  const linked: Message[] = picked.map((msg, index) => ({
    ...msg,
    parentId: index === 0 ? null : picked[index - 1].id,
    selectedChildId: index + 1 < picked.length ? picked[index + 1].id : undefined,
  }))
  const baseTitle = session.title.trim() || '未命名对话'
  return {
    id: createId(),
    title: `${baseTitle}（节选）`,
    createdAt: linked[0].createdAt,
    updatedAt: linked[linked.length - 1].createdAt,
    rootMessageId: linked[0].id,
    messages: linked,
  }
}

/** 将会话（或节选会话）格式化为易读 Markdown 文本 */
export const formatSessionAsMarkdown = (session: Session): string => {
  const visible = getVisibleMessages(session)
  const rounds = getContextRounds(visible)
  const title = session.title.trim() || '未命名对话'
  const lines: string[] = [
    `# ${title}`,
    '',
    `> 导出时间：${new Date().toLocaleString()} · 共 ${rounds.length} 轮对话`,
    '',
  ]
  for (let i = 0; i < rounds.length; i++) {
    const [user, reply] = rounds[i]
    lines.push(`## 第 ${i + 1} 轮`, '')
    const attachNames = user.files.map((f) => f.name).filter(Boolean)
    lines.push('**我：**', '')
    if (attachNames.length > 0) {
      lines.push(`*附件：${attachNames.join('、')}*`, '')
    }
    if (user.content.trim()) {
      lines.push(user.content.trim(), '')
    }
    lines.push('**助手：**', '')
    const replyText = getReplyText(reply).trim()
    if (replyText) {
      lines.push(replyText, '')
    }
    lines.push('---', '')
  }
  return lines.join('\n')
}

/** 导出当前会话中用户自选的若干轮对话（支持 Markdown 文本或可重新导入的标准 ZIP 归档） */
export const exportAndSaveSelectedRounds = async (
  sessionId: string,
  selectedRoundIndexes: ReadonlySet<number>,
  format: 'zip' | 'md',
  mode: ExportDestination = 'save'
): Promise<{ savedPath?: string }> => {
  const source = captureExport(new Set([sessionId]))
  const merged = await source.readSession(sessionId)
  const filtered = buildFilteredSession(merged, selectedRoundIndexes)
  if (!filtered) {
    throw new Error('No messages selected for export')
  }
  const safeTitle = sanitizeExportTitle(merged.title)
  const stamp = formatDate(new Date())
  if (format === 'md') {
    const markdown = formatSessionAsMarkdown(filtered)
    const blob = new Blob([markdown], { type: 'text/markdown;charset=utf-8' })
    return saveExportArchive(`nuwa-${safeTitle}-selected-${stamp}.md`, blob, mode)
  }
  const targetSession: Session = filtered
  async function* readFiltered(): AsyncGenerator<Session> {
    yield targetSession
  }
  return exportSessionList(
    { readSessions: readFiltered, originals: source.originals },
    `nuwa-${safeTitle}-selected-${stamp}.zip`,
    mode
  )
}

/** 导出为历史会话导出格式的 ZIP，可再次导入。 */
const buildHistoryArchive = async (source: ReturnType<typeof captureExport>) => {
  const { exportArchive } = await import('./history/exportArchive.js')
  const now = new Date()
  const blob = await exportArchive(source.readSessions(), source.originals)
  return { name: backupFileName(now), blob }
}

export const exportHistory = (): Promise<{ name: string; blob: Blob }> => {
  const source = captureExport()
  return enqueueBackup(() => buildHistoryArchive(source))
}

let importRunning = false

/**
 * 增量合并导入：先检查 ZIP 格式与版本，校验失败时保留正在生成的回答；
 * 通过后从 ZIP 流式写入暂存，成功按 ID 合并进本地会话与图片原件。返回本次导入的会话数。
 * 已有导入进行中时直接拒绝重复排队，避免误操作连续触发两次导入。
 */
export const importHistory = (file: File, signal?: AbortSignal): Promise<number> => {
  if (importRunning || useChatStore.getState().importingHistory) {
    return Promise.reject(new Error('History import is already in progress'))
  }
  importRunning = true
  return enqueueBackup(async () => {
    const { checkArchiveFormat, importArchive } = await import('./history/importArchive.js')
    const archive = await checkArchiveFormat(file, signal)
    signal?.throwIfAborted()
    return mergeHistory(
      () =>
        importArchive(archive, (progress) => setImportProgress({ phase: 'reading', ...progress })),
      signal
    )
  }).finally(() => {
    // Web Locks 也可能在进入回调之前失败，此时仍须释放本页的导入标志。
    importRunning = false
  })
}

/** 供桌面端 Tauri / 移动端 Capacitor / 浏览器插件直接传入 ZIP 字节流完成导入 */
export const importHistoryFromBytes = (
  data: Uint8Array | ArrayBuffer,
  name = 'deepseek_data.zip'
): Promise<number> => {
  const part: BlobPart =
    data instanceof Uint8Array
      ? data.byteOffset === 0 &&
        data.byteLength === data.buffer.byteLength &&
        data.buffer instanceof ArrayBuffer
        ? data.buffer
        : data.slice()
      : data
  return importHistory(new File([part], name, { type: 'application/zip' }))
}

/** 确认删除后调用：以空历史原子替换全部本地会话与附件，保留 API Key 和其他设置。 */
export const clearHistory = (): Promise<void> =>
  enqueueBackup(async () => {
    await replaceHistory(async () => {})
  })

const ICLOUD_BACKUP_NAME = 'deepseek_data-latest.zip'
let lastIcloudBackupAt = 0
let icloudBackup: Promise<void> | undefined

const blobToBase64 = async (blob: Blob): Promise<string> => {
  const bytes = new Uint8Array(await blob.arrayBuffer())
  let binary = ''
  for (let i = 0; i < bytes.length; i += 0x8000) {
    binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  }
  return btoa(binary)
}

/**
 * iCloud 自动备份（iOS）：开启后每次进入应用且距上次超过 1 小时，把最新快照
 * 覆盖写入 ubiquity container（iCloud Drive Documents 目录，随系统自动同步到云端）。
 * 未开通 iCloud entitlement 时静默跳过。
 */
const canAutoBackup = () => {
  const { ready, initError, importingHistory, sessions } = useChatStore.getState()
  return (
    isNativeIos() &&
    useSettings.getState().icloudAutoBackup &&
    ready &&
    !initError &&
    !importingHistory &&
    sessions.length > 0
  )
}

export const maybeAutoBackupToIcloud = (): Promise<void> => {
  if (!canAutoBackup() || Date.now() - lastIcloudBackupAt < 60 * 60 * 1000) {
    return Promise.resolve()
  }
  return (icloudBackup ??= enqueueBackup(async () => {
    if (
      !canAutoBackup() ||
      !(await DeepSeekMigration.icloudStatus()).available ||
      !canAutoBackup()
    ) {
      return
    }
    const source = captureExport()
    // 单条导入也可能让界面先于完整列表就绪，不能用部分列表覆盖唯一的云端快照。
    const durable = await db.loadSessionSummaries()
    const capturedIds = new Set<string>()
    for (const row of source.summaries) {
      capturedIds.add(row.id)
    }
    if (durable.some((item) => !capturedIds.has(item.id))) {
      return
    }
    capturedIds.clear()
    const { blob } = await buildHistoryArchive(source)
    const data = await blobToBase64(blob)
    if (!canAutoBackup()) {
      return
    }
    await DeepSeekMigration.icloudBackupNow({ name: ICLOUD_BACKUP_NAME, data })
    lastIcloudBackupAt = Date.now()
  })
    .catch(() => {
      // 冷启动、归档读取或原生写入失败均保留旧备份，不阻止后续重试。
    })
    .finally(() => {
      icloudBackup = undefined
    }))
}
