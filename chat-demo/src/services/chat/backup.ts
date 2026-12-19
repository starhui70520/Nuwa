/**
 * 模块职责：会话历史备份导出（全量/单会话/多选批量/自选轮次节选 ZIP 或 Markdown）、增量合并导入入口、全量清空及 iOS iCloud Drive 自动快照备份编排。
 * 调用链与依赖：被 `App.tsx`、侧边栏会话菜单、多选操作栏、设置页「数据管理」及 `migrationBridge.ts` 调用；协调 `sessionStore.ts`、`chat/db.ts`、`history/operations.ts`、`history/exportArchive.ts`、`history/importArchive.ts` 与 `nativeBridge.ts`。
 * 核心约束：
 * - 所有导出任务均排入 `historyOperations.run` 串行队列，快照阶段（`captureExport`）仅驻留当前在途未落盘会话与待写 Blob 引用，其余已持久化会话与大附件均按异步生成器逐条流式读取；
 * - Android 全量/会话 ZIP 导出优先走 `exportArchiveToNativeAndroid` 原生流式分片落盘，彻底避免 WebView 内存拼接大 Blob 引发 OOM；仅完整本机保存（`!snapshot && mode === 'save'`）才包含文档原件与 Nuwa 记忆压缩块，分享归档与自动云备份仅附带图片原件且永不导出任何账号密钥；
 * - `importHistory` 通过 `importRunning` 与 `store.importingHistory` 双重互斥拒绝并发重入，先执行 `checkArchiveFormat` 预检通过后再流式入暂存库合并，预检失败不打断当前在途流式对话；
 * - `maybeAutoBackupToIcloud` 仅在 iOS 原生端开启开关、距离上次成功满 1 小时且内存摘要列表已完整覆盖 IndexedDB 全部持久化记录时才覆写 `deepseek_data-latest.zip`，严防冷启动半截列表覆盖完整云备份。
 */
import { formatDate } from '../../utils/format.js'
import { createId } from '../../utils/id.js'
import { DeepSeekMigration, isNativeAndroid, isNativeIos } from '../nativeBridge.js'
import { useSettings } from '../settings.js'
import { getVisibleMessages } from './branches.js'
import * as db from './db.js'
import { getContextRounds, getReplyText } from './reply.js'
import {
  importPreparedHistory,
  requireHistoryReady,
  pendingSessionSnapshot,
  replaceHistory,
  setImportProgress,
  useChatStore,
} from './sessionStore.js'
import { historyOperations } from './history/operations.js'
import { toSessionSummary, type Message, type Session } from './types.js'

export { BackupError } from './history/errors.js'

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
const captureExport = (
  selected?: ReadonlySet<string>,
  sessions = useChatStore.getState().sessions
) => {
  const { sessionCache, streaming, compacting } = useChatStore.getState()
  // The store replaces its summary array on edits. Keeping that snapshot avoids
  // building a second 300k-key directory for every full export.
  const summaries = selected ? sessions.filter((row) => selected.has(row.id)) : sessions
  const cached = new Map<string, Session>()
  const originals = new Map<string, Blob>()
  const snapshot = (id: string) => {
    const pending = pendingSessionSnapshot(id)
    // 仅保留本页未写完的版本。普通缓存可能在另一页编辑或删除后过期。
    const local = pending || Object.hasOwn(streaming, id) || Object.hasOwn(compacting, id)
    const session = local && Object.hasOwn(sessionCache, id) ? sessionCache[id] : pending?.session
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
    return summary && cached.has(id)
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
  return historyOperations.run(async () => {
    const source = captureExport(new Set([sessionId]))
    const merged = await source.readSession(sessionId)
    const { exportArchive } = await import('./history/exportArchive.js')
    const now = new Date()
    const blob = await exportArchive([merged], source.originals)
    const safeTitle = sanitizeExportTitle(merged.title)
    return { name: `nuwa-${safeTitle}-${formatDate(now)}.zip`, blob }
  })
}

/** 导出文件的投递目标模式：`share` 调起系统分享面板，`save` 直接保存至本机下载/文档目录。 */
export type ExportDestination = 'share' | 'save'

/** 导出文件格式：`zip` 为可再导入的无损 Nuwa/DeepSeek 归档，`md` 为可直接阅读与编辑的 Markdown 文档。 */
export type ExportFormat = 'zip' | 'md'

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

const writeSessionList = async (
  snapshot: Pick<ReturnType<typeof captureExport>, 'readSessions' | 'originals'> | undefined,
  fileName: string,
  mode: ExportDestination
): Promise<{ savedPath?: string }> => {
  const source = snapshot ?? (await captureCompleteHistory())
  if (isNativeAndroid()) {
    const { exportArchiveToNativeAndroid } = await import('./history/exportArchive.js')
    return exportArchiveToNativeAndroid(
      source.readSessions(),
      fileName,
      mode,
      source.originals,
      !snapshot && mode === 'save'
    )
  }
  const { exportArchive } = await import('./history/exportArchive.js')
  const blob = await exportArchive(
    source.readSessions(),
    source.originals,
    !snapshot && mode === 'save'
  )
  return saveExportArchive(fileName, blob, mode)
}

const writeMarkdownList = async (
  snapshot: Pick<ReturnType<typeof captureExport>, 'readSessions'> | undefined,
  fileName: string,
  mode: ExportDestination
): Promise<{ savedPath?: string }> => {
  const source = snapshot ?? (await captureCompleteHistory())
  const parts: string[] = []
  for await (const session of source.readSessions()) {
    if (parts.length > 0) {
      parts.push('\n\n---\n\n')
    }
    parts.push(formatSessionAsMarkdown(session).trimEnd())
  }
  if (parts.length > 0) {
    parts.push('\n')
  }
  const blob = new Blob(parts, { type: 'text/markdown;charset=utf-8' })
  return saveExportArchive(fileName, blob, mode)
}

/** 导出全部历史对话（支持 ZIP 无损归档与 Markdown 可读文档；Android ZIP 走原生流式落盘彻底规避 OOM） */
export const exportAndSaveHistory = (
  mode: ExportDestination = 'save',
  format: ExportFormat = 'zip'
): Promise<{ savedPath?: string }> => {
  const now = new Date()
  if (format === 'md') {
    const fileName = `nuwa-history-${formatDate(now)}.md`
    return historyOperations.run(() => writeMarkdownList(undefined, fileName, mode))
  }
  const fileName = backupFileName(now)
  return historyOperations.run(() => writeSessionList(undefined, fileName, mode))
}

/** 导出单个会话（支持 ZIP 无损归档与 Markdown 文档） */
export const exportAndSaveSession = (
  sessionId: string,
  mode: ExportDestination = 'save',
  format: ExportFormat = 'zip'
): Promise<{ savedPath?: string }> => {
  return historyOperations.run(async () => {
    const source = captureExport(new Set([sessionId]))
    const summary = source.summaries[0]
    const safeTitle = sanitizeExportTitle(summary?.title ?? '')
    const stamp = formatDate(new Date())
    if (format === 'md') {
      return writeMarkdownList(source, `nuwa-${safeTitle}-${stamp}.md`, mode)
    }
    const fileName = `nuwa-${safeTitle}-${stamp}.zip`
    return writeSessionList(source, fileName, mode)
  })
}

/** 批量导出多选的若干会话为一个标准 ZIP 归档或合并 Markdown 文档 */
export const exportAndSaveSessions = (
  sessionIds: string[],
  mode: ExportDestination = 'save',
  format: ExportFormat = 'zip'
): Promise<{ savedPath?: string }> => {
  if (sessionIds.length === 1) {
    return exportAndSaveSession(sessionIds[0], mode, format)
  }
  const selected = new Set(sessionIds)
  return historyOperations.run(async () => {
    const source = captureExport(selected)
    const stamp = formatDate(new Date())
    if (format === 'md') {
      return writeMarkdownList(source, `nuwa-selected-${source.summaries.length}-${stamp}.md`, mode)
    }
    const fileName = `nuwa-selected-${source.summaries.length}-${stamp}.zip`
    return writeSessionList(source, fileName, mode)
  })
}

/** 从指定会话中按勾选的轮次索引（0-based）构造一条独立可再导入的节选会话 */
export const buildFilteredSession = (
  session: Session,
  selectedRoundIndexes: ReadonlySet<number>
): Session | null => {
  const visible = getVisibleMessages(session)
  const rounds = getContextRounds(visible, true)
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
  const rounds = getContextRounds(visible, true)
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
    const thinkingParts = reply.blocks
      .filter((block): block is Extract<typeof block, { type: 'thinking' }> => block.type === 'thinking')
      .map((block) => block.thinking.trim())
      .filter(Boolean)
    if (thinkingParts.length > 0) {
      lines.push('<details>', '<summary>深度思考</summary>', '', thinkingParts.join('\n\n'), '', '</details>', '')
    }
    const replyText = getReplyText(reply).trim()
    if (replyText) {
      lines.push(replyText, '')
    }
    lines.push('---', '')
  }
  return lines.join('\n')
}

/** 将多条会话合并格式化为单份可读 Markdown 文档（会话间以 `---` 分隔）。 */
export const formatSessionsAsMarkdown = (sessions: readonly Session[]): string =>
  sessions.length === 0
    ? ''
    : `${sessions.map((session) => formatSessionAsMarkdown(session).trimEnd()).join('\n\n---\n\n')}\n`

/** 导出当前会话中用户自选的若干轮对话（支持 Markdown 文本或可重新导入的标准 ZIP 归档） */
export const exportAndSaveSelectedRounds = async (
  sessionId: string,
  selectedRoundIndexes: ReadonlySet<number>,
  format: 'zip' | 'md',
  mode: ExportDestination = 'save'
): Promise<{ savedPath?: string }> => {
  const selected = new Set(selectedRoundIndexes)
  return historyOperations.run(async () => {
    const source = captureExport(new Set([sessionId]))
    const merged = await source.readSession(sessionId)
    const filtered = buildFilteredSession(merged, selected)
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
    return writeSessionList(
      { readSessions: readFiltered, originals: source.originals },
      `nuwa-${safeTitle}-selected-${stamp}.zip`,
      mode
    )
  })
}

/** 导出为历史会话导出格式的 ZIP，可再次导入。 */
const buildHistoryArchive = async (
  source: ReturnType<typeof captureExport>,
  fullBackup = false
) => {
  const { exportArchive } = await import('./history/exportArchive.js')
  const now = new Date()
  const blob = await exportArchive(source.readSessions(), source.originals, fullBackup)
  return { name: backupFileName(now), blob }
}

const captureCompleteHistory = async () => {
  await requireHistoryReady()
  const durable = await db.loadSessionSummaries()
  const { sessions, streaming, compacting } = useChatStore.getState()
  const remaining = new Set(durable.map((row) => row.id))
  const rows = sessions.filter(
    ({ id }) =>
      remaining.delete(id) ||
      pendingSessionSnapshot(id) ||
      Object.hasOwn(streaming, id) ||
      Object.hasOwn(compacting, id)
  )
  // 保持本页列表顺序，同时合入本页启动后其他标签新增的记录。
  if (remaining.size) {
    for (const row of durable) {
      if (remaining.has(row.id)) {
        rows.push(row)
      }
    }
  }
  return captureExport(undefined, rows)
}

/** 导出完整本机备份（包含全部会话、记忆压缩摘要、本地图片及文档原件）并返回文件名与 ZIP Blob。 */
export const exportHistory = (): Promise<{ name: string; blob: Blob }> =>
  historyOperations.run(async () => buildHistoryArchive(await captureCompleteHistory(), true))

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
  return importPreparedHistory(async () => {
    const { checkArchiveFormat, importArchive } = await import('./history/importArchive.js')
    const archive = await checkArchiveFormat(file, signal)
    signal?.throwIfAborted()
    return () =>
      importArchive(archive, (progress) => setImportProgress({ phase: 'reading', ...progress }))
  }, signal).finally(() => {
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
export const clearHistory = async (): Promise<void> => {
  await replaceHistory(async () => {})
}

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

/** 按条件触发 iOS iCloud Drive 静默自动快照备份（单飞互斥，1 小时节流，异常静默吞掉不打扰用户）。 */
export const maybeAutoBackupToIcloud = (): Promise<void> => {
  if (!canAutoBackup() || Date.now() - lastIcloudBackupAt < 60 * 60 * 1000) {
    return Promise.resolve()
  }
  return (icloudBackup ??= historyOperations
    .run(async () => {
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
