/**
 * @fileoverview 聊天会话全局状态仓库（Zustand `useChatStore`）、LRU 详情缓存管理与历史目录事务编排器。
 *
 * 模块职责：
 * - 维护全局会话摘要列表（`sessions`）、按需懒加载的会话详情 LRU 缓存（`sessionCache`）、当前激活会话（`activeId`）、流式生成控制器（`streaming`）与后台记忆压缩进度（`compacting`）；
 * - 通过 `SessionWrites` 队列异步持久化会话与附件原件，并在页面隐藏/`pagehide`/原生恢复/低内存告警时自动刷盘或收缩缓存；
 * - 统一协调全量历史替换（`replaceHistory`）、增量归档合并（`mergeHistory`）、单条分享导入（`importSingleSession`）、会话分支克隆（`branchSession`）、重命名、置顶、删除与全库维护（`applySessionMaintenance`）。
 *
 * 调用链与依赖：
 * - 上游：`./store.ts`、`./streamReply.ts`、`./compactionCoordinator.ts`、`./backup.ts` 及聊天区/侧边栏 React 组件；
 * - 下游：`./db.js`（IndexedDB v12 与 Android 原生保险库镜像）、`./sessionWrites.js`、`./history/operations.js`、`./drafts.js`、`./branches.js`、`./compaction.js`、`./reply.js`、`../nativeBridge.js`。
 *
 * 核心约束与并发边界：
 * - `historyEpoch` 构成跨异步读取与删除的世代栅栏：任何全量替换或增量合并开始时递增世代号，使所有在途旧 `initChat` / `ensureSessionLoaded` / 排队中的旧世代删除自动失效丢弃；
 * - 当前打开会话、流式生成中、记忆压缩中、待写盘队列未排空（`sessionWrites.has(id)`）及正在删除的会话受保护，绝不被 `trimSessionCache` 淘汰；
 * - 所有涉及暂存表或跨会话目录变更的操作必须经过 `historyOperations.run` 获取跨标签页互斥锁后再执行。
 */
import { setNativeStreamKeepAlive } from '../nativeBridge.js'
import { create } from 'zustand'
import { isLowPerfDevice, onLowMemory } from '../../app/devicePerf.js'
import { showToast } from '../../components/base/toastState.js'
import { translate } from '../../i18n/index.js'
import { clearMdAstCache } from '../markdown/parse.js'
import { cloneSessionAsBranch, getVisibleMessages, normalizeSession } from './branches.js'
import {
  clearCompactionDocTextCache,
  primeCompactionRuleDocCache,
  refreshCompactionEstimates,
} from './compaction.js'
import { compactionDocumentSource } from './compactionAttachments.js'
import * as db from './db.js'
import { clearAllDrafts, clearDraft } from './drafts.js'
import { historyOperations } from './history/operations.js'
import { settleReply } from './reply.js'
import { SessionWrites } from './sessionWrites.js'
import { cancelAllAutoTitleJobs, cancelAutoTitleJob } from './autoTitle.js'
import {
  sameSummary,
  toSessionSummary,
  type AssistantMessage,
  type Session,
  type SessionSummary,
} from './types.js'

/** 保留最近打开的详情；当前会话、生成中及尚未成功保存的会话不淘汰。低性能设备缩减缓存上限降低常驻内存。 */
const SESSION_CACHE_LIMIT = 5
const LOW_PERF_SESSION_CACHE_LIMIT = 2
/** 各会话当前正在执行的后台上下文记忆压缩 `AbortController` 映射表。 */
export const compactionControllers = new Map<string, AbortController>()
/** 允许自动补标题的请求；手动重命名后取消本轮标题写入，包含主动清空标题的情况。 */
export const titleRequests = new Set<AbortController>()

/** 历史归档导入进度快照：`reading` 解压校验暂存阶段与 `merging` 事务合并阶段。 */
export type ImportProgress = {
  phase: 'reading' | 'merging'
  sessions: number
  images: number
  /** 合并事务已经处理的暂存会话数，仅在 `merging` 阶段有意义。 */
  mergedSessions?: number
}

/** 聊天核心 Zustand Store 状态结构。 */
type ChatState = {
  ready: boolean
  vaultCleanupPending: boolean
  initError: boolean
  /** 历史导入或全部删除期间锁定交互，提交成功前仍展示原有记录。 */
  importingHistory: boolean
  importProgress: ImportProgress | null
  /** 仅列表元数据，按 updatedAt 降序；流式消息更新不会改变此数组。 */
  sessions: SessionSummary[]
  sessionCache: Record<string, Session>
  sessionLoadErrors: Record<string, boolean>
  sessionSaveErrors: Record<string, boolean>
  /** null 表示新对话（欢迎页） */
  activeId: string | null
  /** 正在生成回复的会话 */
  streaming: Record<string, AbortController>
  /** 正在后台整理记忆的会话进度 */
  compacting: Record<string, { done: number; total: number }>
}

/** 聊天会话全局状态 Store 实例。 */
export const useChatStore = create<ChatState>(() => ({
  ready: false,
  vaultCleanupPending: false,
  initError: false,
  importingHistory: false,
  importProgress: null,
  sessions: [],
  sessionCache: {},
  sessionLoadErrors: {},
  sessionSaveErrors: {},
  activeId: null,
  streaming: {},
  compacting: {},
}))

/** 更新历史导入进度状态（传入 `null` 清除进度条）。 */
export const setImportProgress = (importProgress: ImportProgress | null) => {
  set({ importProgress })
}

/** `useChatStore` 状态快捷读取器与写入器。 */
export const { getState: get, setState: set } = useChatStore

/** 按「置顶时间戳降序 -> 最近更新时间降序」返回排序后的会话摘要新数组。 */
export const sortSessions = (sessions: SessionSummary[]) =>
  [...sessions].sort((a, b) => {
    const pinA = a.pinnedAt ?? 0
    const pinB = b.pinnedAt ?? 0
    if (pinA !== pinB) {
      return pinB - pinA
    }
    return b.updatedAt - a.updatedAt
  })

/** 从内存 `sessionCache` 安全读取已加载的会话详情（使用 `Object.hasOwn` 防原型键碰撞）。 */
export const getSession = (id: string) => {
  const cache = get().sessionCache
  return Object.hasOwn(cache, id) ? cache[id] : undefined
}

/** 获取指定会话当前正在运行的流式回复 `AbortController`（未在生成时返回 `undefined`）。 */
export const getStreamController = (id: string) => {
  const streams = get().streaming
  return Object.hasOwn(streams, id) ? streams[id] : undefined
}

const sessionAccess = new Map<string, number>()
let replacingHistory = false
/** 当前正处于单会话删除流程中的会话 ID 集合（期间暂停写盘并拒绝修改）。 */
export const deletingSessions = new Set<string>()
const scheduledDeletes = new Set<string>()
/** 各活跃流式会话的帧缓冲立即刷盘回调表（供切后台 / `pagehide` 同步落盘调用）。 */
export const streamFlushes = new Map<string, () => void>()
let accessSequence = 0
/** 历史目录全局世代计数器：全量替换或归档合并时递增以作废在途异步读取与排队旧删除。 */
export let historyEpoch = 0
let initTask: Promise<void> | undefined
const sessionLoads = new Map<string, { promise: Promise<void> }>()

/** 刷新指定会话在 LRU 淘汰队列中的最近访问序号。 */
export const touchSession = (id: string) => sessionAccess.set(id, ++accessSequence)

/** 按设备性能上限淘汰最久未访问且无活跃流/待写任务的非当前会话详情缓存。 */
export const trimSessionCache = (limitOverride?: number) => {
  const state = get()
  const limit =
    limitOverride ?? (isLowPerfDevice() ? LOW_PERF_SESSION_CACHE_LIMIT : SESSION_CACHE_LIMIT)
  const ids = Object.keys(state.sessionCache)
  if (ids.length <= limit) {
    return
  }
  const removable = ids
    .filter(
      (id) =>
        id !== state.activeId &&
        !Object.hasOwn(state.streaming, id) &&
        !sessionWrites.has(id) &&
        !Object.hasOwn(state.compacting, id) &&
        !deletingSessions.has(id)
    )
    .sort((a, b) => (sessionAccess.get(a) ?? 0) - (sessionAccess.get(b) ?? 0))
  const evicted = new Set(removable.slice(0, ids.length - limit))
  for (const id of evicted) {
    sessionAccess.delete(id)
  }
  if (evicted.size > 0) {
    set({
      sessionCache: Object.fromEntries(
        Object.entries(state.sessionCache).filter(([id]) => !evicted.has(id))
      ),
    })
  }
}

/** 不可变更新内存中已加载的会话详情，并在摘要字段变化时同步重排侧边栏摘要列表。 */
export const updateSession = (id: string, update: (session: Session) => Session) =>
  set((state) => {
    const previous = Object.hasOwn(state.sessionCache, id) ? state.sessionCache[id] : undefined
    if (!previous) {
      return state
    }
    const session = update(previous)
    if (session === previous) {
      return state
    }
    return {
      sessionCache: { ...state.sessionCache, [id]: session },
      sessions: sameSummary(previous, session)
        ? state.sessions
        : sortSessions(
            state.sessions.map((summary) =>
              summary.id === id ? toSessionSummary(session) : summary
            )
          ),
    }
  })

/** 快速更新指定会话中的某条助手回复消息（优先命中末尾最新消息，保留原树节点连接关系）。 */
export const updateReply = (sessionId: string, reply: AssistantMessage) =>
  updateSession(sessionId, (session) => {
    const messages = session.messages
    const lastIndex = messages.length - 1
    if (lastIndex >= 0 && messages[lastIndex].id === reply.id) {
      const target = messages[lastIndex]
      const nextMessages = messages.slice()
      nextMessages[lastIndex] = {
        ...reply,
        parentId: target.parentId,
        selectedChildId: target.selectedChildId,
      }
      return { ...session, messages: nextMessages }
    }
    let found = -1
    for (let i = lastIndex - 1; i >= 0; i--) {
      if (messages[i].id === reply.id) {
        found = i
        break
      }
    }
    if (found < 0) {
      return session
    }
    const target = messages[found]
    const nextMessages = messages.slice()
    nextMessages[found] = {
      ...reply,
      parentId: target.parentId,
      selectedChildId: target.selectedChildId,
    }
    return { ...session, messages: nextMessages }
  })

/** 全局按会话合并的异步 IndexedDB 持久化与附件写盘队列实例。 */
export const sessionWrites = new SessionWrites(
  db.saveSession,
  (id) => replacingHistory || deletingSessions.has(id),
  (id, failed) => {
    set((state) => {
      if (!failed && !Object.hasOwn(state.sessionSaveErrors, id)) {
        return state
      }
      return {
        sessionSaveErrors: failed
          ? { ...state.sessionSaveErrors, [id]: true }
          : Object.fromEntries(
              Object.entries(state.sessionSaveErrors).filter(([key]) => key !== id)
            ),
      }
    })
    if (!failed) {
      trimSessionCache()
    }
  },
  db.reportStorageError('save session')
)

/** 将内存中指定会话的当前快照及新增附件原件推入后台持久化写盘队列。 */
export const persist = (sessionId: string, files?: db.StoredFile[]) => {
  const session = getSession(sessionId)
  if (session) {
    sessionWrites.enqueue(session, files)
  }
}

/** 立即触发所有写盘失败或待重试会话的重新落盘。 */
export const retrySaveSessions = () => {
  if (!get().importingHistory) {
    sessionWrites.retryAll()
  }
}

/** 读取指定会话尚未完成 IndexedDB 落盘的内存快照（含待写附件 `Blob`）。 */
export const pendingSessionSnapshot = (id: string) => sessionWrites.snapshot(id)

/** 与主库同样按全局附件 ID 查找，写入失败或仍在提交的原件也可以预览。 */
export const loadMessageFile = async (id: string) => sessionWrites.findFile(id) ?? db.loadFile(id)

/** 离开前先合并尚未绘制的增量；切回前台时自动重试未保存成功的会话。 */
export const bindChatPersistence = () => {
  const save = () => {
    if (get().importingHistory) {
      return
    }
    for (const [id, flush] of streamFlushes) {
      flush()
      persist(id)
    }
    sessionWrites.retryAll()
    db.flushPendingVaultMirrors()
  }
  const onResume = retrySaveSessions
  const onVisibilityChange = () => {
    if (document.visibilityState === 'hidden') {
      save()
    } else if (document.visibilityState === 'visible') {
      onResume()
    }
  }
  const offLowMemory = onLowMemory(() => {
    clearMdAstCache()
    clearCompactionDocTextCache()
    trimSessionCache(1)
  })
  document.addEventListener('visibilitychange', onVisibilityChange)
  window.addEventListener('pagehide', save)
  window.addEventListener('dsapp:native-resume', onResume)
  return () => {
    offLowMemory()
    document.removeEventListener('visibilitychange', onVisibilityChange)
    window.removeEventListener('pagehide', save)
    window.removeEventListener('dsapp:native-resume', onResume)
  }
}

/** 仍在生成中的回复（页面关闭或导出时未结束）按「已停止」处理 */
const settleInterrupted = (session: Session): Session => {
  if (
    !session.messages.some(
      (m) => m.role === 'assistant' && (m.status === 'pending' || m.status === 'streaming')
    )
  ) {
    return session
  }
  return {
    ...session,
    messages: session.messages.map((m) =>
      m.role === 'assistant' && (m.status === 'pending' || m.status === 'streaming')
        ? settleReply(m, 'stopped', session.updatedAt)
        : m
    ),
  }
}

/** 手动重试 Android 原生保险库中尚未确认完成的会话删除清理任务。 */
export const retryNativeCleanup = async () => {
  await db.retryVaultCleanup()
  const pending = db.hasPendingVaultCleanup()
  set({ vaultCleanupPending: pending })
  showToast(pending ? { key: 'vaultCleanupPending', type: 'error' } : { key: 'historyDeleted' })
}

/** 初始化聊天目录：加载全部会话摘要、检测原生保险库待清理状态，并在跨页锁保护下异步清理遗留暂存区。 */
export const initChat = (): Promise<void> => {
  if (get().ready) {
    return Promise.resolve()
  }
  if (initTask) {
    return initTask
  }
  const epoch = historyEpoch
  set({ initError: false })
  initTask = (async () => {
    try {
      const summaries = await db.loadSessionSummaries()
      if (epoch === historyEpoch) {
        // 不能在其他标签页写入时清暂存。旧版浏览器缺少跨页锁，留到下一次显式导入。
        if (typeof navigator !== 'undefined' && navigator.locks) {
          void historyOperations
            .run(db.clearStaging)
            .catch(db.reportStorageError('clear abandoned staging'))
        }
        set({
          ready: true,
          sessions: sortSessions(summaries),
          vaultCleanupPending: db.hasPendingVaultCleanup(),
        })
      }
    } catch (error) {
      if (epoch === historyEpoch) {
        set({ initError: true })
        db.reportStorageError('read local sessions')(error)
      }
    } finally {
      if (epoch === historyEpoch) {
        initTask = undefined
      }
    }
  })()
  return initTask
}

/** 同一会话合并并发读取；切换只改变 activeId，旧请求不会把界面切回去。 */
const ensureSessionLoaded = (id: string): Promise<void> => {
  if (getSession(id)) {
    return Promise.resolve()
  }
  const pending = sessionLoads.get(id)
  if (pending) {
    return pending.promise
  }
  const epoch = historyEpoch
  set((state) => ({ sessionLoadErrors: { ...state.sessionLoadErrors, [id]: false } }))
  const load = { promise: Promise.resolve() }
  sessionLoads.set(id, load)
  load.promise = (async () => {
    try {
      const stored = await db.loadSession(id)
      if (epoch !== historyEpoch || sessionLoads.get(id) !== load) {
        return
      }
      const summary = get().sessions.find((session) => session.id === id)
      if (!summary) {
        return
      }
      if (!stored) {
        throw new Error(`Session ${id} is missing from local storage`)
      }
      const settled = refreshCompactionEstimates(settleInterrupted(normalizeSession(stored)))
      // 冷启动/刷新后先预热规则原文锚定缓存，保证状态栏与手动压缩 before 即计入 anchorTokens，
      // 不会出现冷启动漏算、压缩后 after 突然计入的“不降反升”错觉（FL-29）。
      await primeCompactionRuleDocCache(
        getVisibleMessages(settled),
        settled.compactions,
        (file, maxChars) =>
          compactionDocumentSource(
            file,
            () => loadLocalFileBlob(id, file.id),
            undefined,
            maxChars
          )
      )
      if (epoch !== historyEpoch || sessionLoads.get(id) !== load) {
        return
      }
      // 读取期间可能已在列表重命名或取消置顶，显式同步 summary.pinnedAt 防止 delete 后的旧置顶字段被展开复活。
      let session: Session = sameSummary(settled, summary)
        ? settled
        : { ...settled, ...summary, pinnedAt: summary.pinnedAt }
      if (session !== settled && session.pinnedAt === undefined) {
        delete session.pinnedAt
      }
      touchSession(id)
      set((state) => ({ sessionCache: { ...state.sessionCache, [id]: session } }))
      if (session !== stored) {
        persist(id)
      }
      trimSessionCache()
    } catch (error) {
      if (epoch === historyEpoch && sessionLoads.get(id) === load) {
        set((state) => ({ sessionLoadErrors: { ...state.sessionLoadErrors, [id]: true } }))
        db.reportStorageError('read session')(error)
      }
    } finally {
      if (sessionLoads.get(id) === load) {
        sessionLoads.delete(id)
      }
    }
  })()
  return load.promise
}

/** 等所有回复的收尾（落盘）完成 */
const waitForIdle = (sessionId?: string) =>
  new Promise<void>((resolve) => {
    const isIdle = (state: ChatState) =>
      sessionId === undefined
        ? Object.keys(state.streaming).length === 0 && Object.keys(state.compacting).length === 0
        : !Object.hasOwn(state.streaming, sessionId) && !Object.hasOwn(state.compacting, sessionId)
    if (isIdle(get())) {
      resolve()
      return
    }
    const unsubscribe = useChatStore.subscribe((state) => {
      if (isIdle(state)) {
        unsubscribe()
        resolve()
      }
    })
  })

/**
 * 替换历史对话：先写入暂存，成功后原子替换旧记录；写入为空即删除全部会话与附件。
 * 期间停止生成并禁止修改会话；失败时清除暂存，保留原有记录。
 */
export const replaceHistory = (write: () => Promise<void>): Promise<number> =>
  historyOperations.run(() => replaceStagedHistory(write))

const replaceStagedHistory = async (write: () => Promise<void>): Promise<number> => {
  if (get().importingHistory) {
    throw new Error('History replacement is already in progress')
  }
  replacingHistory = true
  set({ importingHistory: true })
  try {
    for (const controller of compactionControllers.values()) {
      controller.abort()
    }
    for (const controller of Object.values(get().streaming)) {
      controller.abort()
    }
    // 已开始的单条删除先同步到内存，避免本次替换失败后列表残留已被删除的记录。
    historyEpoch += 1
    initTask = undefined
    sessionLoads.clear()
    await waitForIdle()
    await sessionWrites.waitForWrites()
    await db.clearStaging()
    let summaries: SessionSummary[]
    try {
      await write()
      summaries = await db.commitStaging()
    } catch (error) {
      await db.clearStaging().catch(db.reportStorageError('clear unfinished history replacement'))
      throw error
    }
    sessionAccess.clear()
    sessionWrites.discard()
    clearAllDrafts()
    clearCompactionDocTextCache()
    set({
      ready: true,
      initError: false,
      sessions: sortSessions(summaries),
      vaultCleanupPending: db.hasPendingVaultCleanup(),
      sessionCache: {},
      sessionLoadErrors: {},
      sessionSaveErrors: {},
      activeId: null,
    })
    return summaries.length
  } finally {
    replacingHistory = false
    set({ importingHistory: false })
    retrySaveSessions()
    const { activeId, ready } = get()
    // 替换失败时恢复被取消的详情读取，原有记录继续可用。
    if (activeId !== null) {
      void ensureSessionLoaded(activeId)
    } else if (!ready) {
      void initChat()
    }
  }
}

type StageHistory = () => Promise<void> | Promise<number>

/** 增量合并历史对话：先写入暂存，成功后按会话 ID 合并进本地记录，保留已有对话。 */
export const mergeHistory = (write: StageHistory, signal?: AbortSignal): Promise<number> =>
  historyOperations.run(() => mergeStagedHistory(write, signal))

/** 串行校验归档，格式无效时不打断正在生成的回复。 */
export const importPreparedHistory = (prepare: () => Promise<StageHistory>, signal?: AbortSignal) =>
  historyOperations.run(async () => mergeStagedHistory(await prepare(), signal))

const mergeStagedHistory = async (write: StageHistory, signal?: AbortSignal): Promise<number> => {
  if (get().importingHistory) {
    throw new Error('History import is already in progress')
  }
  set({ importingHistory: true, importProgress: { phase: 'reading', sessions: 0, images: 0 } })
  try {
    for (const controller of compactionControllers.values()) {
      controller.abort()
    }
    for (const controller of Object.values(get().streaming)) {
      controller.abort()
    }
    historyEpoch += 1
    initTask = undefined
    sessionLoads.clear()
    await waitForIdle()
    await sessionWrites.flushForMerge()
    await db.clearStaging()
    let result: Awaited<ReturnType<typeof db.mergeStaging>>
    try {
      const pageSize = await write()
      const current = get().importProgress
      set({
        importProgress: {
          phase: 'merging',
          sessions: current?.sessions ?? 0,
          images: current?.images ?? 0,
          mergedSessions: 0,
        },
      })
      result = await db.mergeStaging(pageSize ?? 1, signal, get().sessions, ({ done, total }) => {
        const currentProgress = get().importProgress
        if (currentProgress?.phase !== 'merging') {
          return
        }
        set({
          importProgress: {
            ...currentProgress,
            sessions: total > 0 ? total : currentProgress.sessions,
            mergedSessions: Math.min(done, total || done),
          },
        })
      })
    } catch (error) {
      await db.clearStaging().catch(db.reportStorageError('clear unfinished history merge'))
      throw error
    }
    // 其他标签页可能已提交同一归档。即使本次全部跳过，当前详情也可能落后于主库。
    // 本页待写版本已在合并前交齐，草稿独立保存。重新打开当前详情时一并读取最新正文。
    sessionAccess.clear()
    clearCompactionDocTextCache()
    set((state) => ({
      ready: true,
      initError: false,
      sessions: sortSessions(result.summaries),
      activeId: result.summaries.some((summary) => summary.id === state.activeId)
        ? state.activeId
        : null,
      sessionCache: {},
      sessionLoadErrors: {},
    }))
    return result.importedCount
  } finally {
    set({ importingHistory: false, importProgress: null })
    retrySaveSessions()
    const { activeId, ready } = get()
    if (activeId !== null) {
      void ensureSessionLoaded(activeId)
    } else if (!ready) {
      void initChat()
    }
  }
}

/** 确保本地历史目录已成功初始化，若读取失败则抛出明确异常阻断后续写入或导出。 */
export const requireHistoryReady = async (): Promise<void> => {
  await initChat()
  if (!get().ready || get().initError) {
    throw new Error('Cannot read the local history directory')
  }
}

const publishSession = (session: Session) => {
  touchSession(session.id)
  set((state) => ({
    sessions: sortSessions([toSessionSummary(session), ...state.sessions]),
    sessionCache: { ...state.sessionCache, [session.id]: session },
    activeId: session.id,
  }))
  trimSessionCache()
}

/** 分享链接只新增记录。目录初始化失败、主键冲突或提交失败时保持原有列表。 */
export const importSingleSession = (session: Session): Promise<void> =>
  historyOperations.run(async () => {
    await requireHistoryReady()
    await db.insertSession(session)
    publishSession(session)
  })

/** 切换到新对话欢迎页（`activeId = null`）；已在欢迎页时根据选项决定是否提示。 */
export const newChat = (options?: { silentIfAlreadyNew?: boolean }): boolean => {
  if (get().importingHistory) {
    return false
  }
  if (get().activeId === null) {
    if (!options?.silentIfAlreadyNew) {
      showToast({ key: 'alreadyInNewChat' })
    }
    return false
  }
  set({ activeId: null })
  trimSessionCache()
  return true
}

/** 切换当前激活会话并触发详情按需懒加载。 */
export const selectSession = (id: string) => {
  if (!get().importingHistory && get().sessions.some((session) => session.id === id)) {
    touchSession(id)
    set({ activeId: id })
    void ensureSessionLoaded(id)
    trimSessionCache()
  }
}

/**
 * 为指定会话创建一个完全独立的副本分支（含完整历史消息树与已整理记忆，附件按引用计数零拷贝共享）：
 * 即使该会话尚未打开也可直接从 IndexedDB 读取并分支，创建后自动切换至新分支，原对话 100% 保持原样。
 */
export const branchSession = (id: string): Promise<Session | null> => {
  const epoch = historyEpoch
  return historyOperations.run(async () => {
    if (epoch !== historyEpoch || deletingSessions.has(id)) {
      return null
    }
    await requireHistoryReady()
    const pending = sessionWrites.snapshot(id)
    const source = getSession(id) ?? pending?.session ?? (await db.loadSession(id))
    if (!source || deletingSessions.has(id) || !get().sessions.some((row) => row.id === id)) {
      return null
    }
    const existingTitles = new Set(get().sessions.map((item) => item.title))
    const branched = cloneSessionAsBranch(source, existingTitles, {
      untitledFallback: translate('untitledChat'),
      branchSuffix: translate('sessionBranchSuffix'),
    })
    // 已落盘的源会话必须仍存在。未落盘的分支与原件一起写入。
    if (!(await db.insertSession(branched, pending?.files, pending ? undefined : id))) {
      return null
    }
    publishSession(branched)
    return branched
  })
}

/** 查询指定会话当前是否正处于删除流程中。 */
export const isSessionDeleting = (id: string): boolean => deletingSessions.has(id)

/** 重命名会话标题；若该会话正在流式生成首轮回答，同时取消服务端自动标题覆盖。 */
export const renameSession = (id: string, title: string) => {
  if (get().importingHistory || deletingSessions.has(id)) {
    return
  }
  cancelAutoTitleJob(id)
  const controller = getStreamController(id)
  if (controller) {
    titleRequests.delete(controller)
  }
  if (getSession(id)) {
    updateSession(id, (session) => ({ ...session, title }))
    persist(id)
  } else {
    set((state) => ({
      sessions: state.sessions.map((session) =>
        session.id === id ? { ...session, title } : session
      ),
    }))
    void db.renameSession(id, title).catch(db.reportStorageError('rename session'))
  }
}

/** 切换单个会话的置顶/取消置顶状态并持久化。 */
export const togglePinSession = (id: string) => {
  if (get().importingHistory || deletingSessions.has(id)) {
    return
  }
  const summary = get().sessions.find((session) => session.id === id)
  if (!summary) {
    return
  }
  const nextPinnedAt = summary.pinnedAt ? undefined : Date.now()
  if (getSession(id)) {
    updateSession(id, (session) => {
      const next: Session = { ...session }
      if (nextPinnedAt) {
        next.pinnedAt = nextPinnedAt
      } else {
        delete next.pinnedAt
      }
      return next
    })
    persist(id)
  } else {
    set((state) => ({
      sessions: sortSessions(
        state.sessions.map((session) => {
          if (session.id !== id) {
            return session
          }
          const next: SessionSummary = { ...session }
          if (nextPinnedAt) {
            next.pinnedAt = nextPinnedAt
          } else {
            delete next.pinnedAt
          }
          return next
        })
      ),
    }))
    void db.setSessionPinned(id, nextPinnedAt).catch(db.reportStorageError('pin session'))
  }
}

/** 批量置顶或取消置顶多个会话（单次合并状态提交与单一 IDB 写事务，按传入顺序递减偏移时间戳以保持相对顺序稳定）。 */
export const setSessionsPinned = (ids: string[], pinned: boolean) => {
  if (get().importingHistory || ids.length === 0) {
    return
  }
  const baseTime = Date.now()
  const targetUpdates = new Map<string, number | undefined>()
  ids.forEach((id, index) => {
    if (!deletingSessions.has(id)) {
      targetUpdates.set(id, pinned ? baseTime + (ids.length - index) : undefined)
    }
  })
  if (targetUpdates.size === 0) {
    return
  }
  const loadedToPersist: string[] = []
  const unloadedToPersist = new Map<string, number | undefined>()
  set((state) => {
    let nextCache = state.sessionCache
    let cacheChanged = false
    for (const [id, nextPinnedAt] of targetUpdates) {
      const cached = state.sessionCache[id]
      if (cached) {
        if (!cacheChanged) {
          nextCache = { ...state.sessionCache }
          cacheChanged = true
        }
        const nextSession: Session = { ...cached }
        if (nextPinnedAt) {
          nextSession.pinnedAt = nextPinnedAt
        } else {
          delete nextSession.pinnedAt
        }
        nextCache[id] = nextSession
        loadedToPersist.push(id)
      } else {
        unloadedToPersist.set(id, nextPinnedAt)
      }
    }
    const nextSessions = sortSessions(
      state.sessions.map((summary) => {
        if (!targetUpdates.has(summary.id)) {
          return summary
        }
        const nextPinnedAt = targetUpdates.get(summary.id)
        const nextSummary: SessionSummary = { ...summary }
        if (nextPinnedAt) {
          nextSummary.pinnedAt = nextPinnedAt
        } else {
          delete nextSummary.pinnedAt
        }
        return nextSummary
      })
    )
    return cacheChanged
      ? { sessionCache: nextCache, sessions: nextSessions }
      : { sessions: nextSessions }
  })
  for (const id of loadedToPersist) {
    persist(id)
  }
  if (unloadedToPersist.size > 0) {
    void db.setSessionsPinnedBatch(unloadedToPersist).catch(db.reportStorageError('pin session'))
  }
}

/**
 * 删除会话；本地原件仅在没有其他会话引用时清理。远端文件不删：导入、编辑、重新生成都会复用同一个附件，
 * 同一服务端文件可能被多个会话引用，不维护引用计数。
 */
export const removeSession = (id: string): Promise<boolean> => {
  if (get().importingHistory || scheduledDeletes.has(id)) {
    return Promise.resolve(false)
  }
  const epoch = historyEpoch
  scheduledDeletes.add(id)
  // 删除和导出必须跨标签排队。排队期间若历史已被替换，不能删掉新导入的同名会话。
  return historyOperations
    .run(async () => epoch === historyEpoch && removeSessionData(id))
    .finally(() => scheduledDeletes.delete(id))
}

/** 新建会话在附件投递失败并回滚至空会话时撤销幽灵会话，并回收本轮已写入且不再被任何会话引用的原件 Blob。 */
export const discardRolledBackSession = async (
  id: string,
  candidateFileIds: readonly string[]
): Promise<boolean> => {
  const session = getSession(id)
  if (!session || session.messages.length > 0) {
    return false
  }
  deletingSessions.add(id)
  sessionLoads.delete(id)
  try {
    set((state) => ({
      sessions: state.sessions.filter((item) => item.id !== id),
      sessionCache: Object.fromEntries(Object.entries(state.sessionCache).filter(([key]) => key !== id)),
      sessionLoadErrors: Object.fromEntries(
        Object.entries(state.sessionLoadErrors).filter(([key]) => key !== id)
      ),
      sessionSaveErrors: Object.fromEntries(
        Object.entries(state.sessionSaveErrors).filter(([key]) => key !== id)
      ),
      activeId: state.activeId === id ? null : state.activeId,
    }))
    sessionAccess.delete(id)
    // 先丢弃待写快照并暂停重试，等在途事务结束后再次清掉失败重试定时器，避免空会话被延迟写回。
    sessionWrites.discard(id)
    await sessionWrites.waitForWrites(id)
    sessionWrites.discard(id)
    await db.deleteSession(id, candidateFileIds)
    set((state) => ({
      sessionSaveErrors: Object.fromEntries(
        Object.entries(state.sessionSaveErrors).filter(([key]) => key !== id)
      ),
    }))
    return true
  } catch (error) {
    db.reportStorageError('discard rolled back session')(error)
    return false
  } finally {
    deletingSessions.delete(id)
  }
}

const removeSessionData = async (id: string): Promise<boolean> => {
  if (get().importingHistory || deletingSessions.has(id)) {
    return false
  }
  const epoch = historyEpoch
  deletingSessions.add(id)
  try {
    cancelAutoTitleJob(id)
    getStreamController(id)?.abort()
    compactionControllers.get(id)?.abort()
    // 等本会话的流收尾，避免删除之后又被收尾保存写回来。
    await waitForIdle(id)
    await sessionWrites.waitForWrites(id)
    if (epoch !== historyEpoch) {
      return false
    }
    await db.deleteSession(id)
    if (epoch !== historyEpoch) {
      return true
    }
    sessionLoads.delete(id)
    sessionAccess.delete(id)
    sessionWrites.discard(id)
    clearDraft(id)
    if (db.hasPendingVaultCleanup()) {
      showToast({ key: 'vaultCleanupPending', type: 'error' })
    }
    set((state) => ({
      sessions: state.sessions.filter((session) => session.id !== id),
      vaultCleanupPending: db.hasPendingVaultCleanup(),
      sessionCache: Object.fromEntries(
        Object.entries(state.sessionCache).filter(([key]) => key !== id)
      ),
      sessionLoadErrors: Object.fromEntries(
        Object.entries(state.sessionLoadErrors).filter(([key]) => key !== id)
      ),
      sessionSaveErrors: Object.fromEntries(
        Object.entries(state.sessionSaveErrors).filter(([key]) => key !== id)
      ),
      activeId: state.activeId === id ? null : state.activeId,
    }))
    clearCompactionDocTextCache()
    return true
  } catch (error) {
    db.reportStorageError('delete session')(error)
    return false
  } finally {
    deletingSessions.delete(id)
    // 删除失败时保留会话，并保存停止生成后的最新状态。
    if (getSession(id)) {
      persist(id)
    }
  }
}

/** 暂停本页后台写入，递增 `historyEpoch` 作废在途旧懒加载读取；主库提交后统一变更缓存和待写快照。 */
export const applySessionMaintenance = (update: (session: Session) => Session | null) =>
  historyOperations.run(async () => {
    replacingHistory = true
    try {
      cancelAllAutoTitleJobs()
      historyEpoch += 1
      sessionLoads.clear()
      await sessionWrites.waitForWrites()
      const changed = await db.bulkUpdateSessions(update)
      sessionWrites.transformPending(update)
      set((state) => {
        const nextCache = { ...state.sessionCache }
        for (const [id, session] of Object.entries(nextCache)) {
          nextCache[id] = update(session) ?? session
        }
        return { sessionCache: nextCache }
      })
      return changed.length
    } finally {
      replacingHistory = false
      retrySaveSessions()
      const { activeId, sessionCache } = get()
      if (activeId !== null && !sessionCache[activeId]) {
        void ensureSessionLoaded(activeId)
      }
    }
  })

/** 优先从待写盘内存队列读取本会话附件原件 `Blob`，未命中时回落读取 IndexedDB `files` 表。 */
export const loadLocalFileBlob = async (
  sessionId: string,
  fileId: string
): Promise<Blob | null> => {
  return sessionWrites.file(sessionId, fileId) ?? (await db.loadFile(fileId)) ?? null
}

let streamKeepAliveActive = false

/** 根据当前是否有活跃流式回复或后台记忆压缩任务，幂等同步原生壳后台保活防休眠开关。 */
export const syncStreamKeepAlive = () => {
  const state = get()
  const active = Object.keys(state.streaming).length > 0 || Object.keys(state.compacting).length > 0
  if (active === streamKeepAliveActive) {
    return
  }
  streamKeepAliveActive = active
  setNativeStreamKeepAlive(active)
}
