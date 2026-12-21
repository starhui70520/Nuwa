/**
 * 模块职责：会话记忆整理（Compaction）并发调度器与状态持久化协调层，负责自动/手动批量压缩任务编排、超长块二分拆分重试、软停用/恢复、跨会话交接草稿生成及全局维护操作。
 * 调用链与依赖：被发送前自动压缩钩子、上下文状态管理弹窗（`ContextStatusModal`）与设置页「数据管理」调用；协调 `compaction.ts`、`compactionConsent.ts`、`compactionAttachments.ts`、`sessionStore.ts`、`drafts.ts` 与 `chat/db.ts`。
 * 核心约束：
 * - 同一会话同时仅允许一个整理批次（`compactionControllers` 互斥），且在会话删除中或历史导入中拒绝启动；
 * - `<= 3` 块常规整理严格串行执行以保证后一块 100% 衔接前一块最新摘要；`> 3` 块超长导入历史先串行完成首块开篇核心设定锚点，随后启动最多 3 路并发 Worker 追赶，每完成一块立即通过 `isCurrentCompactionTarget` 校验分支/记忆未发生并发变更后原子更新并落盘；
 * - 仅在服务端明确返回输入超长（HTTP 413 或带 `context_length_exceeded` 语义的 400/422）且新子块序列化字节数严格小于父块（`bytes < parentBytes`）时允许二分拆分或剥离既有摘要重试；其余网络/配额/服务端故障立即触发熔断（`circuitBroken = true`）中止整批后续派发，并记录 `compactionReport` 暂停自动压缩直到用户手动补齐。
 */
import { mayAutoCompact, watchCompactionConsent } from './compactionConsent.js'
import { translate } from '../../i18n/index.js'
import { createId } from '../../utils/id.js'
import { ApiError } from '../api/client.js'
import { recordAppLog } from '../errorLog.js'
import { setAutoCompactEnabled, useSettings } from '../settings.js'
import { getVisibleMessages } from './branches.js'
import * as db from './db.js'
import {
  applySessionMaintenance,
  compactionControllers,
  deletingSessions,
  get,
  getSession,
  persist,
  loadLocalFileBlob,
  syncStreamKeepAlive,
  set,
  trimSessionCache,
  updateSession,
} from './sessionStore.js'
import { setDraftText } from './drafts.js'
import {
  buildSessionHandoffText,
  CompactionRejected,
  estimateWrappedSummary,
  isCurrentCompactionTarget,
  retryCompactionTargets,
  disableAllCompactions,
  disableCompactionSpan,
  enableDisabledCompactions,
  estimateTextTokens,
  generateCompactionSpan,
  inspectContextStats,
  primeCompactionRuleDocCache,
  resolveRecentPreviousSummaries,
  selectAutoCompactionTargets,
  selectBatchCompactionTargets,
  selectCompactionTarget,
  splitCompactionTarget,
  upsertCompactionSpan,
  type CompactionOutcome,
  type CompactionTarget,
} from './compaction.js'
import {
  type CompactionSpan,
  type CompactionFailure,
  type CompactionSource,
  type Message,
  type Session,
} from './types.js'
import { compactionDocumentSource } from './compactionAttachments.js'

const BATCH_COMPACT_CONCURRENCY = 3

/** 413 已说明请求过大。400/422 还需明确指出输入超长，其他参数错误不能触发更多代付请求。 */
const isCompactionChunkTooLargeError = (
  error: unknown
): error is ApiError & { status: 400 | 413 | 422 } =>
  error instanceof ApiError &&
  error.kind === 'http' &&
  (error.status === 413 ||
    ((error.status === 400 || error.status === 422) &&
      /context[_ -]length[_ -]exceeded|(?:input|prompt|request|context)(?: length)? (?:is )?too (?:long|large)|(?:input|prompt|context).{0,60}exceeds? (?:the )?(?:max|limit)|maximum context length is \d+|(?:输入|提示词|上下文).{0,20}(?:过长|超出限制|超过上限)/i.test(
        error.message
      )))

const describeCompactionError = (error: unknown): { status?: number; message: string } => {
  if (error instanceof CompactionRejected) {
    const message = {
      truncated: 'compactRejectedTruncated',
      empty: 'compactRejectedEmpty',
      noGain: 'compactRejectedNoGain',
      format: 'compactRejectedFormat',
      changed: 'compactRejectedChanged',
      request: 'compactMemoryFailed',
      cancelled: 'compactMemoryAborted',
    } as const
    return { message: translate(message[error.reason]) }
  }
  if (error instanceof ApiError) {
    if (error.status === 401 || error.status === 402) {
      return {
        status: error.status,
        message: translate('compactErrorQuota', { status: error.status }),
      }
    }
    if (error.status === 429) {
      return { status: 429, message: translate('compactErrorRateLimit') }
    }
    if (isCompactionChunkTooLargeError(error)) {
      return {
        status: error.status,
        message: translate('compactErrorTooLarge', { status: error.status }),
      }
    }
    if (error.status !== undefined && error.status >= 500) {
      return {
        status: error.status,
        message: translate('compactErrorServerBusy', { status: error.status }),
      }
    }
    if (error.kind === 'network') {
      return { message: translate('compactErrorNetwork') }
    }
    if (error.status === 408 || error.kind === 'interrupted' || error.kind === 'stream') {
      return { status: error.status, message: translate('compactErrorInterrupted') }
    }
    return { status: error.status, message: translate('compactMemoryFailed') }
  }
  return {
    message: translate('compactMemoryFailed'),
  }
}

/** 中止指定会话正在进行的批量记忆整理（已完成的块保留落盘） */
export const stopCompaction = (sessionId: string): void => {
  compactionControllers.get(sessionId)?.abort()
}

/** 预热会话活跃规则文档原文缓存（无规则分类时零异步开销），供交接文本、冷启动统计与手动压缩前口径使用。 */
export const warmSessionRuleDocs = (
  sessionId: string,
  visible: Message[],
  compactions: CompactionSpan[] | undefined,
  signal?: AbortSignal
): Promise<void> =>
  primeCompactionRuleDocCache(
    visible,
    compactions,
    (file, maxChars) =>
      compactionDocumentSource(
        file,
        () => loadLocalFileBlob(sessionId, file.id),
        signal,
        maxChars
      ),
    signal
  )

/**
 * 触发非破坏性记忆整理：
 * - auto / manual 均支持超长历史全空洞扫描 + 3 路并发追赶（每块完成立即落盘并更新进度）；
 * - 请求失败或连接中断时停止后续派发，保留已成功的摘要和未覆盖范围供用户主动续压。
 * - 只有明确拒绝过长的输入时才允许拆分或缩短请求。
 * - 确认替换后，仅清理被成功块完全覆盖、且未人工编辑的停用记忆。
 * - 传入 externalSignal 时与当前发送请求的停止按钮联动，停止回复会同步中止整理。
 */
export const compactSession = async (
  sessionId: string,
  source: CompactionSource = 'manual',
  externalSignal?: AbortSignal,
  historyOverride?: Message[],
  purgeDisabled = false,
  retryOnly = false,
  approvedScope?: string
): Promise<CompactionOutcome> => {
  if (
    compactionControllers.has(sessionId) ||
    deletingSessions.has(sessionId) ||
    get().importingHistory
  ) {
    return { status: 'busy', succeeded: 0, failed: 0, total: 0 }
  }
  const session = get().sessionCache[sessionId]
  if (!session) {
    return { status: 'empty', succeeded: 0, failed: 0, total: 0 }
  }
  const branch = getVisibleMessages(session)
  const visible = historyOverride ?? branch
  const pendingRetryTargets = session.compactionReport?.failures.length
    ? retryCompactionTargets(visible, session)
    : []
  if (
    session.compactionReport?.failures.length &&
    visible.some((item) => item.id === session.compactionReport?.endMessageId) &&
    pendingRetryTargets.length === 0
  ) {
    updateSession(sessionId, (item) =>
      item.compactionReport?.failures.length
        ? {
            ...item,
            compactionReport: { ...item.compactionReport, failures: [] },
          }
        : item
    )
    persist(sessionId)
  }
  if (
    source === 'auto' &&
    (!mayAutoCompact() ||
      !useSettings.getState().autoCompactEnabled ||
      session.autoCompact !== true ||
      session.autoCompactNeedsConsent ||
      pendingRetryTargets.length > 0 ||
      selectCompactionTarget(visible, session.compactions, 'auto', session.compactionsUpdatedAt) ===
        null)
  ) {
    return { status: 'empty', succeeded: 0, failed: 0, total: 0 }
  }
  const initialTargets = retryOnly
    ? pendingRetryTargets
    : source === 'auto'
      ? selectAutoCompactionTargets(visible, session.compactions, session.compactionsUpdatedAt)
      : selectBatchCompactionTargets(visible, session.compactions)
  if (initialTargets.length === 0) {
    return { status: 'empty', succeeded: 0, failed: 0, total: 0 }
  }

  const controller = new AbortController()
  const onExternalAbort = () => controller.abort()
  if (externalSignal) {
    if (externalSignal.aborted) {
      return { status: 'aborted', succeeded: 0, failed: 0, total: initialTargets.length }
    }
    externalSignal.addEventListener('abort', onExternalAbort, { once: true })
  }
  const releaseConsent = watchCompactionConsent(
    controller,
    source === 'manual' ? approvedScope : undefined
  )
  if (controller.signal.aborted) {
    releaseConsent()
    externalSignal?.removeEventListener('abort', onExternalAbort)
    return { status: 'aborted', succeeded: 0, failed: 0, total: initialTargets.length }
  }
  compactionControllers.set(sessionId, controller)

  const queue: CompactionTarget[] = [...initialTargets]
  const parentBytes = new WeakMap<CompactionTarget, number>()
  let completed = 0
  let succeeded = 0
  let failed = 0
  let total = initialTargets.length
  let circuitBroken = false
  let sourceChanged = false
  const batchId = createId()
  // 手动/自动压缩前先预热活跃规则原文缓存，确保压缩前预算与状态栏口径已包含 anchorTokens（FL-29）。
  await warmSessionRuleDocs(sessionId, visible, session.compactions, controller.signal)
  if (controller.signal.aborted) {
    releaseConsent()
    externalSignal?.removeEventListener('abort', onExternalAbort)
    compactionControllers.delete(sessionId)
    return { status: 'aborted', succeeded: 0, failed: 0, total: initialTargets.length }
  }
  const before = inspectContextStats(visible, session.compactions, session.compactionsUpdatedAt)
  let expectedSpans = session.compactions
  const unresolved = new Map<CompactionTarget, CompactionFailure['reason']>(
    initialTargets.map((target) => [target, 'cancelled'])
  )
  recordAppLog(
    'info',
    'chat.compaction',
    JSON.stringify({
      event: 'start',
      batch: batchId,
      source,
      retryOnly,
      total,
      estimatedHistory: before.estimatedProjectedTokens,
    })
  )
  const errorBox: { first: { status?: number; message: string } | null } = { first: null }

  const updateProgress = () => {
    set((state) => ({
      compacting: { ...state.compacting, [sessionId]: { done: completed, total } },
    }))
  }
  updateProgress()
  syncStreamKeepAlive()

  try {
    const processNextTarget = async (rawTarget: CompactionTarget): Promise<void> => {
      if (controller.signal.aborted) {
        return
      }
      const liveSpans = purgeDisabled
        ? get().sessionCache[sessionId]?.compactions?.filter((item) => !item.disabled)
        : get().sessionCache[sessionId]?.compactions
      const livePrev = rawTarget.strippedPreviousSummaries
        ? []
        : resolveRecentPreviousSummaries(visible, liveSpans, rawTarget.startRoundNumber - 1)
      const target: CompactionTarget = { ...rawTarget, previousSummaries: livePrev }
      let inputBytes = 0
      try {
        const span = await generateCompactionSpan(
          target,
          source,
          controller.signal,
          (file, maxChars) =>
            compactionDocumentSource(
              file,
              () => loadLocalFileBlob(sessionId, file.id),
              controller.signal,
              maxChars
            ),
          (bytes) => {
            // 子块可能追加新摘要或文档。最终序列化的输入必须严格小于被拒请求。
            const limit = parentBytes.get(rawTarget)
            if (limit !== undefined && bytes >= limit) {
              throw new CompactionRejected('request')
            }
            inputBytes = bytes
          }
        )
        if (controller.signal.aborted || !get().sessionCache[sessionId] || get().importingHistory) {
          return
        }
        const current = getSession(sessionId)
        if (
          !current ||
          !isCurrentCompactionTarget(
            target,
            getVisibleMessages(current),
            branch,
            current,
            expectedSpans
          )
        ) {
          sourceChanged = true
          controller.abort()
          return
        }
        const replacedMessageIds = purgeDisabled
          ? new Set(target.rounds.flatMap(([user, answer]) => [user.id, answer.id]))
          : undefined
        updateSession(sessionId, (latest) => {
          const next = upsertCompactionSpan(latest, span, { replacedMessageIds })
          expectedSpans = next.compactions
          return next
        })
        unresolved.delete(rawTarget)
        persist(sessionId)
        recordAppLog(
          'info',
          'chat.compaction',
          JSON.stringify({
            event: 'accepted',
            batch: batchId,
            start: target.startRoundNumber,
            end: target.endRoundNumber,
            original: target.originalTokensEstimate,
            summary: span.summaryTokensEstimate,
            wrapped: estimateWrappedSummary(span, target),
            attempts: 1,
          })
        )
        succeeded += 1
      } catch (error) {
        if (controller.signal.aborted) {
          return
        }
        const tooLarge = isCompactionChunkTooLargeError(error)
        if (tooLarge && inputBytes > 0) {
          const parts = splitCompactionTarget(target)
          if (parts) {
            unresolved.delete(rawTarget)
            for (const part of parts) {
              parentBytes.set(part, inputBytes)
              unresolved.set(part, 'cancelled')
            }
            queue.unshift(parts[0], parts[1])
            total += 1
            updateProgress()
            return
          }
          if (!target.strippedPreviousSummaries && target.previousSummaries.length > 0) {
            const stripped = { ...target, previousSummaries: [], strippedPreviousSummaries: true }
            parentBytes.set(stripped, inputBytes)
            unresolved.delete(rawTarget)
            unresolved.set(stripped, 'cancelled')
            queue.unshift(stripped)
            return
          }
        }
        failed += 1
        const info = describeCompactionError(error)
        const reason = error instanceof CompactionRejected ? error.reason : 'request'
        unresolved.set(rawTarget, reason)
        // 已明确结束但摘要不合格，保留该段原文。其他请求失败的计费结果不明，停止整批派发。
        const halt = !tooLarge && !(error instanceof CompactionRejected)
        if (halt || !errorBox.first) {
          errorBox.first = info
        }
        if (halt) {
          circuitBroken = true
          controller.abort()
        }
        recordAppLog(
          halt ? 'error' : 'warn',
          'chat.compaction',
          JSON.stringify({
            event: halt ? 'halt' : 'retained',
            batch: batchId,
            start: target.startRoundNumber,
            end: target.endRoundNumber,
            reason,
            status: info.status,
            attempts: inputBytes > 0 ? 1 : 0,
          })
        )
      }
      completed += 1
      if (!controller.signal.aborted) {
        updateProgress()
      }
    }

    const runWorker = async () => {
      while (!controller.signal.aborted) {
        const nextTarget = queue.shift()
        if (!nextTarget) {
          break
        }
        await processNextTarget(nextTarget)
      }
    }

    if (initialTargets.length <= 3) {
      // 常规对话（<= 3 块）：严格串行执行，确保后一块 100% 拿到前一块最新摘要，消除跨块记忆断层
      await runWorker()
    } else {
      // 超长历史批量导入（> 3 块）：若首块包含第 1 轮，先完成首段开篇人设/世界观锚点，再 3 路并发追赶
      while (!controller.signal.aborted && queue[0]?.startRoundNumber === 1) {
        const opening = queue.shift()
        if (!opening) {
          break
        }
        await processNextTarget(opening)
        if (succeeded > 0) {
          break
        }
      }
      const workerCount = Math.min(BATCH_COMPACT_CONCURRENCY, Math.max(1, queue.length))
      await Promise.all(Array.from({ length: workerCount }, () => runWorker()))
    }

    const userAborted = controller.signal.aborted && !circuitBroken && !sourceChanged
    const failures: CompactionFailure[] = Array.from(unresolved, ([target, reason]) => ({
      startMessageId: target.startMessageId,
      endMessageId: target.endMessageId,
      reason: reason === 'cancelled' && sourceChanged ? 'changed' : reason,
    }))
    const latest = getSession(sessionId)
    if (latest && !get().importingHistory && !deletingSessions.has(sessionId)) {
      const after = inspectContextStats(visible, latest.compactions, latest.compactionsUpdatedAt)
      const report = {
        id: batchId,
        before: before.estimatedProjectedTokens,
        after: after.estimatedProjectedTokens,
        total,
        succeeded,
        failures,
        endMessageId: visible.at(-1)?.id ?? initialTargets[0].endMessageId,
      }
      if (getVisibleMessages(latest).some((message) => message.id === report.endMessageId)) {
        updateSession(sessionId, (item) => ({ ...item, compactionReport: report }))
        persist(sessionId)
      }
      recordAppLog(
        'info',
        'chat.compaction',
        JSON.stringify({
          event: 'end',
          batch: batchId,
          total,
          succeeded,
          retained: failures.length,
          before: report.before,
          after: report.after,
          rawRounds: after.uncompactedCount,
          coveredRounds: after.totalRounds - after.uncompactedCount,
          userAborted,
        })
      )
    }
    if (userAborted) {
      return { status: 'aborted', succeeded, failed, total }
    }
    if (succeeded > 0 && failures.length === 0) {
      return { status: 'success', succeeded, failed: 0, total }
    }
    if (succeeded > 0) {
      return {
        status: 'partial',
        succeeded,
        failed: Math.max(failed, total - succeeded),
        total,
        errorCode: errorBox.first?.status,
        errorMessage: errorBox.first?.message,
      }
    }
    return {
      status: 'failed',
      succeeded: 0,
      failed: Math.max(failed, total),
      total,
      errorCode: errorBox.first?.status,
      errorMessage: errorBox.first?.message,
    }
  } finally {
    releaseConsent()
    externalSignal?.removeEventListener('abort', onExternalAbort)
    compactionControllers.delete(sessionId)
    set((state) => ({
      compacting: Object.fromEntries(
        Object.entries(state.compacting).filter(([id]) => id !== sessionId)
      ),
    }))
    syncStreamKeepAlive()
  }
}

/** 用户手动编辑某条剧情记忆摘要内容，自动标记 editedByUser 防止后续覆盖 */
export const updateCompactionSummary = (
  sessionId: string,
  spanId: string,
  summary: string,
  title?: string
): void => {
  if (get().importingHistory) {
    return
  }
  const cleaned = summary.trim()
  if (!cleaned) {
    return
  }
  const now = Date.now()
  updateSession(sessionId, (session) => {
    const list = session.compactions
    if (!list) {
      return session
    }
    return {
      ...session,
      compactionsUpdatedAt: now,
      compactions: list.map((span) =>
        span.id === spanId
          ? {
              ...span,
              title: title?.trim() || span.title,
              summary: cleaned,
              summaryTokensEstimate: estimateTextTokens(cleaned),
              editedByUser: true,
              updatedAt: now,
            }
          : span
      ),
    }
  })
  persist(sessionId)
}

/** 软停用某条剧情记忆折叠（仅标记不使用，不真删除，原对话恢复进入上下文且随时可重新启用） */
export const deleteCompactionSpan = (sessionId: string, spanId: string): void => {
  if (get().importingHistory) {
    return
  }
  updateSession(sessionId, (session) => disableCompactionSpan(session, spanId))
  persist(sessionId)
}

/** 软停用单个会话的全部启用记忆块（不真删除、重启不丢失；同时暂停本会话自动压缩） */
export const clearSessionCompactions = (sessionId: string): number => {
  if (get().importingHistory) {
    return 0
  }
  stopCompaction(sessionId)
  const activeCount =
    get().sessionCache[sessionId]?.compactions?.filter((span) => !span.disabled).length ?? 0
  if (activeCount === 0) {
    return 0
  }
  updateSession(sessionId, (session) => disableAllCompactions(session))
  persist(sessionId)
  return activeCount
}

/** 一键重新启用会话内所有被软停用的记忆块（持久保存，跨重启/低端机杀后台依然秒恢复） */
export const restoreDisabledCompactions = (sessionId: string): number => {
  if (get().importingHistory) {
    return 0
  }
  const disabledCount =
    get().sessionCache[sessionId]?.compactions?.filter((span) => span.disabled).length ?? 0
  if (disabledCount === 0) {
    return 0
  }
  stopCompaction(sessionId)
  updateSession(sessionId, (session) => enableDisabledCompactions(session))
  persist(sessionId)
  return disabledCount
}

/** 将当前对话的整理记忆与近期原文衔接填入新对话草稿并切换至新对话（0 费用，原对话完整保留） */
export const startHandoffSession = async (sessionId: string): Promise<boolean> => {
  if (get().importingHistory) {
    return false
  }
  const session = get().sessionCache[sessionId]
  if (!session) {
    return false
  }
  // 交接文本必须包含活跃规则原文锚定；先预热缓存再按最新会话状态同步组装（FL-28）。
  await warmSessionRuleDocs(sessionId, getVisibleMessages(session), session.compactions)
  const latest = get().sessionCache[sessionId]
  if (!latest) {
    return false
  }
  const handoffText = buildSessionHandoffText(getVisibleMessages(latest), latest.compactions)
  if (!handoffText) {
    return false
  }
  setDraftText(null, handoffText)
  set({ activeId: null })
  trimSessionCache()
  return true
}

/** 设置当前会话是否开启发送前自动上下文压缩（默认关闭；显式开启时同步打开全局允许开关） */
export const setSessionAutoCompact = (sessionId: string, enabled: boolean): void => {
  if (get().importingHistory) {
    return
  }
  if (enabled && !useSettings.getState().autoCompactEnabled) {
    setAutoCompactEnabled(true)
  }
  updateSession(sessionId, (session) =>
    Boolean(session.autoCompact) === enabled && !session.autoCompactNeedsConsent
      ? session
      : { ...session, autoCompact: enabled, autoCompactNeedsConsent: undefined }
  )
  persist(sessionId)
}

// 列表级操作也要更新尚未落盘的快照，否则稍后的写入重试会把停用状态撤回。
const updateAllCompactions = async (
  update: (session: Session) => Session | null
): Promise<number> => {
  if (get().importingHistory) {
    return 0
  }
  for (const controller of compactionControllers.values()) {
    controller.abort()
  }
  const changed = await applySessionMaintenance(update)
  setAutoCompactEnabled(false)
  return changed
}

/** 全局关闭所有会话的自动上下文压缩（含所有未加载进内存的历史会话） */
export const disableAllAutoCompact = () =>
  updateAllCompactions((session) =>
    session.autoCompact ? { ...session, autoCompact: false } : null
  )

/** 停用历史记忆并关闭自动压缩，保留原始聊天记录及可恢复的记忆。 */
export const clearAllHistoryCompactions = () => {
  const now = Date.now()
  return updateAllCompactions((session) => {
    const next = disableAllCompactions(session, now)
    return next === session ? null : next
  })
}

/** 扫描全库所有本地会话，返回启用了自动压缩与包含有效压缩记忆块的会话数量统计。 */
export const inspectAllSessionsCompaction = () => db.inspectAllSessionsCompaction()
