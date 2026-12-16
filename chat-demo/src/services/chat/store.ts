import { unzipSync } from 'fflate'
import { create } from 'zustand'
import { isLowPerfDevice, onLowMemory } from '../../app/devicePerf.js'
import { showToast } from '../../components/base/toastState.js'
import { translate } from '../../i18n/index.js'
import { clearMdAstCache } from '../markdown/parse.js'
import { createId } from '../../utils/id.js'
import { refreshBalanceAfterReply } from '../api/balance.js'
import { ApiError, streamMessage } from '../api/client.js'
import {
  DEFAULT_GEMINI_MODEL,
  inferGeminiMimeType,
  isGeminiNativeBinaryMime,
  isGeminiSearchRejectedError,
  isGeminiThinkingRejectedError,
  MAX_GEMINI_INLINE_FILE_BYTES,
} from '../api/gemini.js'
import {
  canInlineTextFile,
  getActiveFileProviderScope,
  getActiveOpenAIBaseUrl,
  getOpenAIFileCapability,
  getOpenAISearchMode,
  isDeepSeekOfficialHost,
  isOpenAIFileBlockRejectedError,
  isOpenAIFilesEndpointUnsupportedError,
  isOpenAIModelFileUnsupportedError,
  isOpenAISearchParamRejectedError,
  isOpenAIThinkingParamRejectedError,
  isServerIdUsableForCurrentScope,
  markOpenAIThinkingUnsupported,
  nextOpenAISearchFallback,
  readInlineTextFile,
  setOpenAIFileCapability,
  setOpenAISearchMode,
  shouldIncludeOpenAIThinking,
  type OpenAIFileBlockStyle,
  type OpenAISearchMode,
} from '../api/openaiFiles.js'
import type {
  ChatModel,
  CreateMessageRequest,
  InlineDataBlockParam,
  InlineImageBlockParam,
  MessageParam,
  OpenAIFileBlockParam,
} from '../api/types.js'
import { isRetryableApiError } from '../api/errors.js'
import {
  blobToDataUrl,
  cancelUpload,
  describeUploadFailure,
  normalizeImageForUpload,
  uploadAttachment,
  fileSizeError,
  validateFiles,
  useUploads,
} from '../attachments.js'
import { recordAppLog } from '../errorLog.js'
import { setNativeStreamKeepAlive } from '../nativeBridge.js'
import {
  getActiveSecret,
  isUsingDeepSeekAccount,
  isUsingRankAIFree,
  RANKAI_MODEL,
  setAutoCompactEnabled,
  useSettings,
} from '../settings.js'
import { isBillingSupportedSettings } from './billing.js'
import {
  appendBranch,
  cloneSessionAsBranch,
  getVisibleMessages,
  normalizeSession,
  selectVersion,
} from './branches.js'
import * as db from './db.js'
import { SessionWrites } from './sessionWrites.js'
import {
  clearAllDrafts,
  clearDraft,
  clearSentDraft,
  getDraft,
  prepareDraftMessage,
  restoreUnsentDraft,
  setDraftText,
} from './drafts.js'
import {
  AttachmentDeliveryError,
  assertCurrentFileBlocks,
  assertFileScope,
  countMediaBlocks,
  invalidatedFileIds,
  resolveBadHistoryImageIds,
} from './requestFiles.js'
import { createLatestReminder } from './latestReminder.js'
import {
  applyEvent,
  canContinueReply,
  getReplyText,
  settleReply,
  toRequestMessages,
  type RequestHistoryItem,
  getContextRounds,
} from './reply.js'
import {
  buildSessionHandoffText,
  CompactionRejected,
  estimateWrappedSummary,
  isCurrentCompactionTarget,
  measuredInputTokens,
  refreshCompactionEstimates,
  retryCompactionTargets,
  disableAllCompactions,
  disableCompactionSpan,
  enableDisabledCompactions,
  estimateTextTokens,
  extractPlainTextFromWordXml,
  generateCompactionSpan,
  inspectContextStats,
  MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE,
  projectContextItems,
  recallRelevantHistory,
  resolveRecentPreviousSummaries,
  selectAutoCompactionTargets,
  selectBatchCompactionTargets,
  selectCompactionTarget,
  shouldRelease1MMode,
  splitCompactionTarget,
  toCompactionMessagePair,
  upsertCompactionSpan,
  type CompactionOutcome,
  type CompactionTarget,
} from './compaction.js'
import {
  toSessionSummary,
  type AssistantMessage,
  type CompactionFailure,
  type CompactionSource,
  type CompactionSpan,
  type FileAttachment,
  type Message,
  type Session,
  type SessionSummary,
  type UserMessage,
} from './types.js'

/** deepseek-flash 同时支持深度思考与图片输入 */
const MODEL: ChatModel = 'deepseek-flash'
/** 所有生成请求统一携带的助手身份说明 */
const SYSTEM_PROMPT = '该助手为DeepSeek，由深度求索公司创造。'
/** 保留最近打开的详情；当前会话、生成中及尚未成功保存的会话不淘汰。低性能设备缩减缓存上限降低常驻内存。 */
const SESSION_CACHE_LIMIT = 5
const LOW_PERF_SESSION_CACHE_LIMIT = 2
const LOW_PERF_STREAM_COALESCE_MS = 48
/** 安全审核默认 high（走扩展模式）；走 1M 长上下文通道时降为 low（官方默认审查），避免触发 32K 上限 */
const SAFETY_CHECK_HIGH = { level: 'high' } as const
const SAFETY_CHECK_LOW = { level: 'low' } as const
/** 服务端判定 file_id 失效后，重新补传并重发的最多次数（不含首次请求） */
const FILE_RETRY_LIMIT = 2
/** 退避基数，第 n 次重试等待 2^n 倍；连续失败达到上限就放弃，把原始报错展示出来 */
const FILE_RETRY_BASE_DELAY = 1000
/** 已触达 DeepSeek 32K 扩展工具上限的会话集合，后续未开搜索时直走 1M 通道，避免每轮白撞 400 与破坏前缀缓存 */
const sessionsRequiring1M = new Set<string>()
/** 预估上下文达到该 Token 阈值且未开搜索/无链接时，直接省去扩展工具与标题字段走 1M 通道，避免冷启首轮白撞 32K 400 */
const PROACTIVE_1M_CONTEXT_TOKENS = 31_000

/**
 * 扩展工具会触发服务端 32K 输入上限；仅在需要时声明：
 * - 开启智能搜索时声明搜索 + 读链接；
 * - 未开搜索但未走 1M 降级时，仅在消息或上下文中出现网址（或非文档普通对话）时声明读链接。
 */
const serverTools = (search: boolean, allowExtended: boolean): CreateMessageRequest['tools'] => {
  if (!allowExtended) {
    return []
  }
  const tools: CreateMessageRequest['tools'] = [
    { type: 'deepseek_read_url', name: 'deepseek_read_url' },
  ]
  if (search) {
    tools.push({ type: 'deepseek_web_search', name: 'deepseek_web_search' })
  }
  return tools
}

const is32kInputLimitError = (error: unknown): boolean =>
  error instanceof ApiError &&
  /user input too long.*exceeds max 32768 tokens/i.test(error.message)

// 只记录能精确定位的历史块。旧版全局名单没有账号和会话信息，不能继续据此跳过附件。
const MAX_STORED_REJECTED_IMAGES = 500
const MAX_SKIPPED_BAD_IMAGES = 60

const rejectedImageIds = (session: Session | undefined, scope: string) =>
  new Set(session?.excludedHistoryImages?.filter((entry) => entry.scope === scope).map((entry) => entry.serverId))

export const restoreExcludedImages = (sessionId: string) => {
  if (get().importingHistory || deletingSessions.has(sessionId) || getStreamController(sessionId)) {
    return
  }
  updateSession(sessionId, (session) => ({ ...session, excludedHistoryImages: undefined }))
  persist(sessionId)
}

const parseUnsupportedImageError = (
  error: unknown
): { messageIndex: number; blockIndex: number } | null => {
  if (!(error instanceof ApiError)) {
    return null
  }
  const match =
    /messages\.(\d+)\.content\.(\d+):.*(?:unsupported image|invalid image|image is too large|too large to process)/i.exec(
      error.message
    )
  if (!match) {
    return null
  }
  return {
    messageIndex: Number.parseInt(match[1], 10),
    blockIndex: Number.parseInt(match[2], 10),
  }
}

/** 服务端单次请求允许携带的最大图片数；超出时仅在请求中裁剪最早的历史图片，本地记录完整保留。 */
const MAX_REQUEST_IMAGES = 600

const parseTooManyImagesLimit = (error: unknown): number | null => {
  if (!(error instanceof ApiError)) {
    return null
  }
  const match = /Too many images:\s*max\s+(\d+)\s+images/i.exec(error.message)
  if (!match) {
    return null
  }
  const parsed = Number.parseInt(match[1], 10)
  return Number.isFinite(parsed) && parsed > 0 ? parsed : null
}

/** 从最新消息往前保留最多 maxImages 张图片，超出的更早历史图片在请求中省略（不改动本地数据）。 */
const limitRequestImages = (
  messages: MessageParam[],
  maxImages = MAX_REQUEST_IMAGES
): MessageParam[] => {
  let remaining = Math.max(0, maxImages)
  let changed = false
  const result = new Array<MessageParam>(messages.length)
  for (let i = messages.length - 1; i >= 0; i--) {
    const message = messages[i]
    if (message.role !== 'user' || typeof message.content === 'string') {
      result[i] = message
      continue
    }
    const kept: typeof message.content = []
    let droppedInMessage = false
    for (let j = message.content.length - 1; j >= 0; j--) {
      const block = message.content[j]
      if (block.type === 'image') {
        if (remaining > 0) {
          remaining -= 1
          kept.push(block)
        } else {
          droppedInMessage = true
          changed = true
        }
      } else {
        kept.push(block)
      }
    }
    if (!droppedInMessage) {
      result[i] = message
    } else {
      kept.reverse()
      result[i] = {
        ...message,
        content: kept.length > 0 ? kept : [{ type: 'text', text: '[图片]' }],
      }
    }
  }
  return changed ? result : messages
}

const stripRejectedImages = (
  messages: MessageParam[],
  rejectedIds: ReadonlySet<string>
): MessageParam[] => {
  if (rejectedIds.size === 0) {
    return messages
  }
  const current = messages.findLast((message) => message.role === 'user')
  return messages.map((message) => {
    if (message === current || message.role !== 'user' || typeof message.content === 'string') {
      return message
    }
    const filtered = message.content.filter(
      (block) => !(block.type === 'image' && rejectedIds.has(block.source.file_id))
    )
    if (filtered.length === message.content.length) {
      return message
    }
    return {
      ...message,
      content: filtered.length > 0 ? filtered : [{ type: 'text', text: '[图片]' }],
    }
  })
}

/** 允许自动补标题的请求；手动重命名后取消本轮标题写入，包含主动清空标题的情况。 */
const titleRequests = new Set<AbortController>()

export type ImportProgress = {
  phase: 'reading' | 'merging'
  sessions: number
  images: number
}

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

export const setImportProgress = (importProgress: ImportProgress | null) => {
  set({ importProgress })
}

const { getState: get, setState: set } = useChatStore

const sortSessions = (sessions: SessionSummary[]) =>
  [...sessions].sort((a, b) => {
    const pinA = a.pinnedAt ?? 0
    const pinB = b.pinnedAt ?? 0
    if (pinA !== pinB) {
      return pinB - pinA
    }
    return b.updatedAt - a.updatedAt
  })

const getSession = (id: string) => {
  const cache = get().sessionCache
  return Object.hasOwn(cache, id) ? cache[id] : undefined
}

const getStreamController = (id: string) => {
  const streams = get().streaming
  return Object.hasOwn(streams, id) ? streams[id] : undefined
}

const sameSummary = (a: SessionSummary, b: SessionSummary) =>
  a.title === b.title &&
  a.createdAt === b.createdAt &&
  a.updatedAt === b.updatedAt &&
  a.pinnedAt === b.pinnedAt

const sessionAccess = new Map<string, number>()
let replacingHistory = false
const deletingSessions = new Set<string>()
const deletionTasks = new Set<Promise<boolean>>()
const streamFlushes = new Map<string, () => void>()
let accessSequence = 0
let historyEpoch = 0
let initTask: Promise<void> | undefined
const sessionLoads = new Map<string, { promise: Promise<void> }>()

const touchSession = (id: string) => sessionAccess.set(id, ++accessSequence)

const trimSessionCache = (limitOverride?: number) => {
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

const updateSession = (id: string, update: (session: Session) => Session) =>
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

const updateReply = (sessionId: string, reply: AssistantMessage) =>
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

const sessionWrites = new SessionWrites(
  db.saveSession,
  (id) => replacingHistory || deletingSessions.has(id),
  (id, failed) => {
    set((state) => {
      if (!failed && !Object.hasOwn(state.sessionSaveErrors, id)) {
        return state
      }
      return { sessionSaveErrors: failed
        ? { ...state.sessionSaveErrors, [id]: true }
        : Object.fromEntries(Object.entries(state.sessionSaveErrors).filter(([key]) => key !== id)) }
    })
    if (!failed) {
      trimSessionCache()
    }
  },
  db.reportStorageError('save session')
)

const persist = (sessionId: string, files?: db.StoredFile[]) => {
  const session = getSession(sessionId)
  if (session) {
    sessionWrites.enqueue(session, files)
  }
}

export const retrySaveSessions = () => {
  if (!get().importingHistory) {
    sessionWrites.retryAll()
  }
}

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

/** 按当前开关创建回复：深度思考对应 thinking，智能搜索控制 deepseek_web_search。 */
const createReply = (): AssistantMessage => {
  const { thinking, search } = useSettings.getState()
  const settings = useSettings.getState()
  const resolvedModel = isUsingRankAIFree(settings)
    ? RANKAI_MODEL
    : isUsingDeepSeekAccount(settings)
      ? MODEL
      : settings.apiModel.trim() || MODEL
  const billingSource: AssistantMessage['billingSource'] = isUsingRankAIFree(settings)
    ? 'rankai'
    : isBillingSupportedSettings(settings)
      ? 'deepseek'
      : undefined
  return {
    id: createId(),
    role: 'assistant',
    createdAt: Date.now(),
    model: resolvedModel,
    thinking,
    search,
    prefix: true,
    status: 'pending',
    blocks: [],
    ...(billingSource ? { billingSource } : {}),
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

export const retryNativeCleanup = async () => {
  await db.retryVaultCleanup()
  const pending = db.hasPendingVaultCleanup()
  set({ vaultCleanupPending: pending })
  showToast(pending ? { key: 'vaultCleanupPending', type: 'error' } : { key: 'historyDeleted' })
}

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
        set({ ready: true, sessions: sortSessions(summaries), vaultCleanupPending: db.hasPendingVaultCleanup() })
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
      // 读取期间可能已在列表重命名，保留最新元数据，不能让旧读取覆盖它。
      const session = sameSummary(settled, summary) ? settled : { ...settled, ...summary }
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
export const replaceHistory = async (write: () => Promise<void>): Promise<number> => {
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
    await Promise.all(deletionTasks)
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

/**
 * 增量合并历史对话：先写入暂存，成功后按会话 ID 合并进本地记录，保留已有对话。
 */
export const mergeHistory = async (write: () => Promise<void>): Promise<number> => {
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
    await Promise.all(deletionTasks)
    historyEpoch += 1
    initTask = undefined
    sessionLoads.clear()
    await waitForIdle()
    await sessionWrites.flushForMerge()
    await db.clearStaging()
    let result: Awaited<ReturnType<typeof db.mergeStaging>>
    try {
      await write()
      const current = get().importProgress
      set({
        importProgress: {
          phase: 'merging',
          sessions: current?.sessions ?? 0,
          images: current?.images ?? 0,
        },
      })
      result = await db.mergeStaging()
    } catch (error) {
      await db.clearStaging().catch(db.reportStorageError('clear unfinished history merge'))
      throw error
    }
    // 其他标签页可能已提交同一归档。即使本次全部跳过，当前详情也可能落后于主库。
    // 本页待写版本已在合并前交齐，草稿独立保存。重新打开当前详情时一并读取最新正文。
    sessionAccess.clear()
    set((state) => ({
      ready: true,
      initError: false,
      sessions: sortSessions(result.summaries),
      activeId: result.summaries.some((summary) => summary.id === state.activeId) ? state.activeId : null,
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

export const importSingleSession = async (session: Session): Promise<void> => {
  if (get().importingHistory) {
    throw new Error('History import is already in progress')
  }
  await db.saveSession(session)
  touchSession(session.id)
  set((state) => ({
    ready: true,
    initError: false,
    sessions: sortSessions([
      toSessionSummary(session),
      ...state.sessions.filter((item) => item.id !== session.id),
    ]),
    sessionCache: { ...state.sessionCache, [session.id]: session },
    activeId: session.id,
  }))
  trimSessionCache()
}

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
export const branchSession = async (id: string): Promise<Session | null> => {
  if (get().importingHistory || deletingSessions.has(id)) {
    return null
  }
  const epoch = historyEpoch
  const pending = sessionWrites.snapshot(id)
  const source = getSession(id) ?? pending?.session ?? (await db.loadSession(id))
  if (!source || epoch !== historyEpoch || get().importingHistory || deletingSessions.has(id)) {
    return null
  }
  const existingTitles = new Set(get().sessions.map((item) => item.title))
  const branched = cloneSessionAsBranch(source, existingTitles, {
    untitledFallback: translate('untitledChat'),
    branchSuffix: translate('sessionBranchSuffix'),
  })
  // 分支依赖的未落盘原件必须与副本一起提交，否则删除源会话会丢失唯一的 Blob。
  await db.saveSession(branched, pending?.files)
  if (epoch !== historyEpoch || get().importingHistory) {
    return null
  }
  touchSession(branched.id)
  set((state) => ({
    sessions: sortSessions([toSessionSummary(branched), ...state.sessions]),
    sessionCache: { ...state.sessionCache, [branched.id]: branched },
    activeId: branched.id,
  }))
  trimSessionCache()
  return branched
}

export const renameSession = (id: string, title: string) => {
  if (get().importingHistory || deletingSessions.has(id)) {
    return
  }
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

export const setSessionsPinned = (ids: string[], pinned: boolean) => {
  if (get().importingHistory || ids.length === 0) {
    return
  }
  const baseTime = Date.now()
  ids.forEach((id, index) => {
    if (deletingSessions.has(id)) {
      return
    }
    const nextPinnedAt = pinned ? baseTime + (ids.length - index) : undefined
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
  })
}

/**
 * 删除会话；本地原件仅在没有其他会话引用时清理。远端文件不删：导入、编辑、重新生成都会复用同一个附件，
 * 同一服务端文件可能被多个会话引用，不维护引用计数。
 */
export const removeSession = (id: string): Promise<boolean> => {
  const task = removeSessionData(id).finally(() => deletionTasks.delete(task))
  deletionTasks.add(task)
  return task
}

const removeSessionData = async (id: string): Promise<boolean> => {
  if (get().importingHistory || deletingSessions.has(id)) {
    return false
  }
  const epoch = historyEpoch
  deletingSessions.add(id)
  try {
    getStreamController(id)?.abort()
    stopCompaction(id)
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

export const stopReply = (sessionId: string) => getStreamController(sessionId)?.abort()

/**
 * 提交指定会话的最新草稿；null 表示新建会话。
 * 同步接收成功才清空草稿，附件原件由会话接管；保存失败仍通过保存入口重试。
 */
export const sendMessage = (targetSessionId: string | null) => {
  if (get().importingHistory || !get().ready) {
    return false
  }
  const draft = getDraft(targetSessionId)
  const validation = validateFiles(draft.attachments.map((item) => item.file), 0)
  if (validation) {
    showToast({ ...validation, type: 'error' })
    return false
  }
  const prepared = prepareDraftMessage(draft, useUploads.getState().tasks)
  if (!prepared) {
    return false
  }
  const { text, files } = prepared
  const now = Date.now()
  let sessionId = targetSessionId
  if (
    sessionId !== null &&
    (deletingSessions.has(sessionId) || getStreamController(sessionId) || !getSession(sessionId))
  ) {
    return false
  }
  if (sessionId === null) {
    const session: Session = {
      id: createId(),
      title: '',
      createdAt: now,
      updatedAt: now,
      messages: [],
      rootMessageId: null,
    }
    sessionId = session.id
    touchSession(session.id)
    set((state) => ({
      sessions: sortSessions([toSessionSummary(session), ...state.sessions]),
      sessionCache: { ...state.sessionCache, [session.id]: session },
      activeId: session.id,
    }))
  }
  const current = getSession(sessionId)
  if (!current) {
    return false
  }
  const history = getVisibleMessages(current)
  const question: UserMessage = {
    id: createId(),
    role: 'user',
    content: text,
    files: files.map(({ id, serverId, serverIdScope, expiresAt, name, size, isImage, mimeType }) => ({
      id,
      serverId,
      ...(serverIdScope ? { serverIdScope } : {}),
      expiresAt,
      name,
      size,
      isImage,
      mimeType,
    })),
    createdAt: now,
  }
  const reply = createReply()
  updateSession(sessionId, (session) => ({
    ...appendBranch(session, history.at(-1)?.id ?? null, [question, reply]),
    updatedAt: now,
  }))
  persist(sessionId, files.map(({ id, blob }) => ({ id, blob })))
  clearSentDraft(targetSessionId)
  const submittedId = sessionId
  void streamReply(sessionId, reply, { history, question }, () => restoreUnsentDraft(submittedId, draft))
  return true
}

/** 重新生成当前路径上的回答：在原问题下新增版本，不覆盖旧回答和后续对话。 */
export const regenerateReply = (sessionId: string, messageId?: string) => {
  if (get().importingHistory || deletingSessions.has(sessionId)) {
    return
  }
  const session = getSession(sessionId)
  if (!session || getStreamController(sessionId)) {
    return
  }
  const path = getVisibleMessages(session)
  const index =
    messageId === undefined ? path.length - 1 : path.findIndex((m) => m.id === messageId)
  const question = path[index - 1]
  if (question?.role !== 'user' || path[index]?.role !== 'assistant') {
    return
  }
  const history = path.slice(0, index - 1)
  const reply = createReply()
  updateSession(sessionId, (s) => ({
    ...appendBranch(s, question.id, [reply]),
    updatedAt: Date.now(),
  }))
  persist(sessionId)
  void streamReply(sessionId, reply, { history, question })
}

/** 编辑提问后新增同父版本，保留原文件；旧问题的所有回答与后续对话仍可切回。 */
export const editMessage = (sessionId: string, messageId: string, content: string): boolean => {
  if (get().importingHistory || deletingSessions.has(sessionId)) {
    return false
  }
  const session = getSession(sessionId)
  if (!session || getStreamController(sessionId)) {
    return false
  }
  const path = getVisibleMessages(session)
  const index = path.findIndex((message) => message.id === messageId)
  const previous = path[index]
  const text = content.trim()
  if (previous?.role !== 'user' || (!text && previous.files.length === 0)) {
    return false
  }
  const question: UserMessage = {
    id: createId(),
    role: 'user',
    content: text,
    files: previous.files,
    createdAt: Date.now(),
  }
  const reply = createReply()
  updateSession(sessionId, (s) => ({
    ...appendBranch(s, path[index - 1]?.id ?? null, [question, reply]),
    updatedAt: Date.now(),
  }))
  persist(sessionId)
  void streamReply(sessionId, reply, { history: path.slice(0, index), question })
  return true
}

export const selectMessageVersion = (sessionId: string, messageId: string) => {
  if (get().importingHistory || deletingSessions.has(sessionId)) {
    return
  }
  if (getStreamController(sessionId)) {
    return
  }
  updateSession(sessionId, (session) => selectVersion(session, messageId))
  persist(sessionId)
}

/** 继续最后一条未完成的回答：保留原消息与开关，仅将新流的内容追加到原块之后。 */
export const continueReply = (sessionId: string, messageId: string) => {
  if (get().importingHistory || deletingSessions.has(sessionId)) {
    return
  }
  const session = getSession(sessionId)
  if (!session || getStreamController(sessionId)) {
    return
  }
  const path = getVisibleMessages(session)
  const question = path.at(-2)
  const previous = path.at(-1)
  if (
    question?.role !== 'user' ||
    previous?.role !== 'assistant' ||
    previous.id !== messageId ||
    !canContinueReply(previous)
  ) {
    return
  }
  const { thinking, search } = useSettings.getState()
  const reply: AssistantMessage = {
    ...previous,
    // 未记录请求配置的回复，续写时使用默认模型和当前开关。
    model: previous.model ?? MODEL,
    thinking: previous.thinking ?? thinking,
    search: previous.search ?? search,
    status: 'pending',
    stopReason: undefined,
    stopDetails: undefined,
    usage: undefined,
    requestContext: undefined,
    error: undefined,
  }
  updateReply(sessionId, reply)
  updateSession(sessionId, (s) => ({ ...s, updatedAt: Date.now() }))
  persist(sessionId)
  void streamReply(sessionId, reply, { history: path.slice(0, -2), question, prefix: previous })
}

/** 附件补传失败后重试：保留原回答位置，重新补传并请求 */
export const retryUpload = (sessionId: string, messageId: string) => {
  if (get().importingHistory || deletingSessions.has(sessionId)) {
    return
  }
  const session = getSession(sessionId)
  if (!session || getStreamController(sessionId)) {
    return
  }
  const path = getVisibleMessages(session)
  const index = path.findIndex((message) => message.id === messageId)
  const question = path[index - 1]
  const previous = path[index]
  if (
    question?.role !== 'user' ||
    previous?.role !== 'assistant' ||
    previous.error?.kind !== 'upload'
  ) {
    return
  }
  const reply: AssistantMessage = { ...previous, status: 'pending', error: undefined }
  updateReply(sessionId, reply)
  persist(sessionId)
  void streamReply(sessionId, reply, { history: path.slice(0, index - 1), question })
}

type Request = { history: Message[]; question: UserMessage; prefix?: AssistantMessage }

/** 把补传得到的 serverId 与归属渠道写回会话里所有引用同一附件的消息（编辑、重新生成会共用附件） */
const saveServerIds = (sessionId: string, serverIds: Map<string, string>, scope: string) => {
  if (serverIds.size === 0 || scope !== getActiveFileProviderScope() || deletingSessions.has(sessionId)) {
    return
  }
  const bindFile = (file: FileAttachment): FileAttachment => {
    const id = serverIds.get(file.id)
    if (!id) {
      return file
    }
    const task = useUploads.getState().tasks[file.id]
    const expiresAt = task?.status === 'done' && task.serverId === id && task.serverIdScope === scope
      ? task.expiresAt : undefined
    if (file.serverId === id && file.serverIdScope === scope &&
      (expiresAt === undefined || expiresAt === file.expiresAt)) {
      return file
    }
    return { ...file, serverId: id, serverIdScope: scope, expiresAt }
  }
  updateSession(sessionId, (session) => ({
    ...session,
    messages: session.messages.map((message) =>
      message.role === 'user' && message.files.some((file) => serverIds.has(file.id))
        ? {
            ...message,
            files: message.files.map(bindFile),
          }
        : message
    ),
  }))
  persist(sessionId)
}

const MAX_OPENAI_INLINE_IMAGES = 16
const MAX_OPENAI_INLINE_IMAGE_BYTES = 20 * 1024 * 1024

const assertNotAborted = (signal: AbortSignal) => {
  if (signal.aborted) {
    const reason = (signal as AbortSignal & { reason?: unknown }).reason
    throw reason !== undefined
      ? reason
      : typeof DOMException === 'function'
        ? new DOMException('The operation was aborted.', 'AbortError')
        : new Error('Aborted')
  }
}

const isOpenAIProtocolActive = () =>
  isUsingRankAIFree() || (!isUsingDeepSeekAccount() && useSettings.getState().apiProtocol === 'openai')

const isGeminiProtocolActive = () =>
  !isUsingRankAIFree() &&
  !isUsingDeepSeekAccount() &&
  useSettings.getState().apiProtocol === 'gemini'

const buildGeminiInlineBlock = async (
  sessionId: string,
  file: FileAttachment,
  remainingBytes: { value: number }
): Promise<InlineDataBlockParam | null> => {
  const blob = await loadLocalFileBlob(sessionId, file.id)
  if (!blob || blob.size === 0) {
    return null
  }
  const sourceBlob = file.isImage ? await normalizeImageForUpload(blob, file.name) : blob
  if (sourceBlob.size === 0 || sourceBlob.size > remainingBytes.value) {
    return null
  }
  const dataUrl = await blobToDataUrl(sourceBlob)
  const comma = dataUrl.indexOf(',')
  if (comma < 0) {
    return null
  }
  const base64 = dataUrl.slice(comma + 1)
  if (!base64) {
    return null
  }
  remainingBytes.value -= sourceBlob.size
  return {
    type: 'inline_data',
    mime_type: inferGeminiMimeType(sourceBlob.type || file.mimeType || '', file.name),
    data: base64,
  }
}

const buildGeminiUserTurn = async (
  sessionId: string,
  user: UserMessage,
  textContent: string,
  signal: AbortSignal,
  budget: { remainingImages: number; remainingBytes: { value: number }; inlineTextCount: number },
  isHistory: boolean
): Promise<{ blocks: InlineDataBlockParam[]; text: string }> => {
  const blocks: InlineDataBlockParam[] = []
  const inlineTextParts: string[] = []
  const skippedNames: string[] = []

  for (const file of user.files) {
    assertNotAborted(signal)
    if (file.isImage) {
      if (budget.remainingImages <= 0) {
        if (!isHistory) {
          throw new AttachmentDeliveryError(file, 'limit')
        }
        continue
      }
      const block = await buildGeminiInlineBlock(sessionId, file, budget.remainingBytes)
      if (block) {
        blocks.push(block)
        budget.remainingImages -= 1
      } else if (!isHistory) {
        throw new AttachmentDeliveryError(file, 'image')
      }
      continue
    }
    const blob = await loadLocalFileBlob(sessionId, file.id)
    if (blob && canInlineTextFile(file.name, blob.size)) {
      const inlineText = await readInlineTextFile(blob, file.name)
      if (inlineText) {
        inlineTextParts.push(inlineText)
        budget.inlineTextCount += 1
        continue
      }
    }
    if (isGeminiNativeBinaryMime(file.mimeType || '', file.name)) {
      const block = await buildGeminiInlineBlock(sessionId, file, budget.remainingBytes)
      if (block) {
        blocks.push(block)
        continue
      }
    }
    if (!isHistory) {
      throw new AttachmentDeliveryError(file, blob ? 'unsupported' : 'missing')
    }
    skippedNames.push(file.name)
  }

  const combinedTextParts = [...inlineTextParts, ...(textContent ? [textContent] : [])]
  let finalText = combinedTextParts.join('\n\n')
  if (!finalText && blocks.length === 0 && skippedNames.length > 0) {
    finalText = skippedNames.map((name) => `[附件: ${name}]`).join(' ')
  }
  return { blocks, text: finalText }
}

export const buildGeminiRequestMessages = async (
  sessionId: string,
  request: Request,
  signal: AbortSignal,
  imageCap: number,
  compactions?: CompactionSpan[]
): Promise<{ messages: MessageParam[]; inlineTextCount: number }> => {
  const projected = projectContextItems(request.history, compactions, request.question.files)
  const budget = {
    remainingImages: Math.min(MAX_OPENAI_INLINE_IMAGES, Math.max(0, imageCap)),
    remainingBytes: { value: MAX_GEMINI_INLINE_FILE_BYTES },
    inlineTextCount: 0,
  }

  const currentTurn = await buildGeminiUserTurn(
    sessionId,
    request.question,
    request.question.content,
    signal,
    budget,
    false
  )

  const historyTurnsByItem = new Map<number, { blocks: InlineDataBlockParam[]; text: string }>()
  for (let i = projected.length - 1; i >= 0; i--) {
    const item = projected[i]
    if (item.type === 'compaction') {
      if (!item.carriedFiles?.length) {
        continue
      }
      const [userMem] = toCompactionMessagePair(item.span, item.carriedFiles)
      const memText = typeof userMem.content === 'string' ? userMem.content : ''
      const syntheticUser: UserMessage = {
        id: `compact-${item.span.id}`,
        role: 'user',
        content: memText,
        files: item.carriedFiles,
        createdAt: item.span.updatedAt,
      }
      const built = await buildGeminiUserTurn(sessionId, syntheticUser, memText, signal, budget, true)
      historyTurnsByItem.set(i, built)
      continue
    }
    const { user, reply } = item
    const recalledPrefix = reply.recalledMemory?.blockText
    const userText = recalledPrefix ? `${recalledPrefix}\n\n${user.content}` : user.content
    const built = await buildGeminiUserTurn(sessionId, user, userText, signal, budget, true)
    historyTurnsByItem.set(i, built)
  }

  const messages: MessageParam[] = []
  for (let i = 0; i < projected.length; i++) {
    const item = projected[i]
    if (item.type === 'compaction') {
      const [userMem, assistantAck] = toCompactionMessagePair(item.span, item.carriedFiles)
      const built = historyTurnsByItem.get(i)
      if (built && (built.blocks.length > 0 || built.text !== userMem.content)) {
        messages.push(
          {
            role: 'user',
            content: [...built.blocks, ...(built.text ? [{ type: 'text' as const, text: built.text }] : [])],
          },
          assistantAck
        )
      } else {
        messages.push(userMem, assistantAck)
      }
      continue
    }
    const { reply } = item
    const built = historyTurnsByItem.get(i)
    if (!built || (!built.text && built.blocks.length === 0)) {
      continue
    }
    messages.push({
      role: 'user',
      content:
        built.blocks.length > 0
          ? [...built.blocks, ...(built.text ? [{ type: 'text' as const, text: built.text }] : [])]
          : built.text,
    })
    messages.push({
      role: 'assistant',
      content: [{ type: 'text', text: getReplyText(reply) }],
    })
  }
  messages.push({
    role: 'user',
    content:
      currentTurn.blocks.length > 0
        ? [
            ...currentTurn.blocks,
            ...(currentTurn.text ? [{ type: 'text' as const, text: currentTurn.text }] : []),
          ]
        : currentTurn.text,
  })
  return { messages, inlineTextCount: budget.inlineTextCount }
}

const loadLocalFileBlob = async (sessionId: string, fileId: string): Promise<Blob | null> => {
  return sessionWrites.file(sessionId, fileId) ?? (await db.loadFile(fileId)) ?? null
}

const readAttachmentTextForCompaction = async (
  sessionId: string,
  file: FileAttachment,
  maxChars = MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE
): Promise<string | null> => {
  if (file.isImage || maxChars <= 0) {return null}
  const blob = await loadLocalFileBlob(sessionId, file.id)
  if (!blob || blob.size <= 0) {return null}
  const dot = file.name.lastIndexOf('.')
  const ext = dot >= 0 && dot < file.name.length - 1 ? file.name.slice(dot + 1).toLowerCase() : ''
  try {
    if (ext === 'docx') {
      if (blob.size > 12 * 1024 * 1024) {return null}
      const bytes = new Uint8Array(await blob.arrayBuffer())
      const unzipped = unzipSync(bytes, {
        filter: (entry) => entry.name.replace(/\\/g, '/').replace(/^\/+/, '').toLowerCase() === 'word/document.xml',
      })
      const xmlBytes = Object.values(unzipped)[0]
      if (!xmlBytes || xmlBytes.length === 0) {return null}
      const capped = xmlBytes.length > 512 * 1024 ? xmlBytes.subarray(0, 512 * 1024) : xmlBytes
      const xml = new TextDecoder('utf-8', { fatal: false }).decode(capped)
      return extractPlainTextFromWordXml(xml, maxChars)
    }
    const byteCap = Math.min(64 * 1024, Math.max(4_096, maxChars * 4))
    const probeBytes = new Uint8Array(await blob.slice(0, Math.min(blob.size, 4_096)).arrayBuffer())
    if (probeBytes.length === 0) {return null}
    for (let i = 0; i < probeBytes.length; i++) {
      if (probeBytes[i] === 0) {return null}
    }
    if (!canInlineTextFile(file.name, Math.min(blob.size, byteCap)) && blob.size > byteCap) {return null}
    let rawText: string
    if (blob.size <= byteCap) {
      rawText = await blob.text()
    } else {
      const headLen = Math.floor((byteCap * 7) / 10)
      const tailLen = byteCap - headLen
      const headStr = await blob.slice(0, headLen).text()
      const tailStr = await blob.slice(Math.max(0, blob.size - tailLen)).text()
      rawText = `${headStr}\n...[中间内容已省略，原文件共 ${Math.round(blob.size / 1024)}KB]...\n${tailStr}`
    }
    const trimmed = rawText.trim()
    if (!trimmed) {return null}
    return trimmed.length <= maxChars ? trimmed : `${trimmed.slice(0, maxChars)}\n...[已截断]`
  } catch {
    return null
  }
}

const buildOpenAIImageBlock = async (
  sessionId: string,
  file: FileAttachment
): Promise<InlineImageBlockParam | null> => {
  if (!file.isImage) {
    return null
  }
  const blob = await loadLocalFileBlob(sessionId, file.id)
  if (!blob || blob.size === 0) {
    return null
  }
  const normalized = await normalizeImageForUpload(blob, file.name)
  if (normalized.size === 0 || normalized.size > MAX_OPENAI_INLINE_IMAGE_BYTES) {
    return null
  }
  const url = await blobToDataUrl(normalized)
  return url ? { type: 'image_url', image_url: { url } } : null
}

type OpenAIUserBlock = InlineImageBlockParam | OpenAIFileBlockParam

const buildOpenAIUserTurn = async (
  sessionId: string,
  user: UserMessage,
  textContent: string,
  signal: AbortSignal,
  imageBudget: { totalRemaining: number; inlineRemaining: number; inlineTextCount: number },
  options: { allowFileBlocks: boolean; forceInlineImages: boolean; isHistory: boolean }
): Promise<{
  blocks: OpenAIUserBlock[]
  text: string
  usedFileBlock: boolean
}> => {
  const blocks: OpenAIUserBlock[] = []
  const inlineTextParts: string[] = []
  const skippedBinaryNames: string[] = []
  let usedFileBlock = false

  for (const file of user.files) {
    assertNotAborted(signal)
    if (file.isImage) {
      if (imageBudget.totalRemaining <= 0) {
        if (!options.isHistory) {
          throw new AttachmentDeliveryError(file, 'limit')
        }
        continue
      }
      if (
        options.allowFileBlocks &&
        !options.forceInlineImages &&
        isServerIdUsableForCurrentScope(file.serverId, file.serverIdScope, file.expiresAt) &&
        file.serverId
      ) {
        blocks.push({ type: 'file', file_id: file.serverId })
        imageBudget.totalRemaining -= 1
        usedFileBlock = true
        continue
      }
      if (imageBudget.inlineRemaining <= 0) {
        if (!options.isHistory) {
          throw new AttachmentDeliveryError(file, 'limit')
        }
        continue
      }
      const imgBlock = await buildOpenAIImageBlock(sessionId, file)
      if (imgBlock) {
        blocks.push(imgBlock)
        imageBudget.totalRemaining -= 1
        imageBudget.inlineRemaining -= 1
      } else if (!options.isHistory) {
        throw new AttachmentDeliveryError(file, 'image')
      }
      continue
    }

    // 非图片文档：支持 Files API 且有当前渠道有效 serverId 时直接用 file_id 引用
    if (
      options.allowFileBlocks &&
      isServerIdUsableForCurrentScope(file.serverId, file.serverIdScope, file.expiresAt) &&
      file.serverId
    ) {
      blocks.push({ type: 'file', file_id: file.serverId })
      usedFileBlock = true
      continue
    }

    // 降级兜底：纯文本/代码小文件自动内联进消息正文；二进制历史附件安全跳过不触发 400
    const blob = await loadLocalFileBlob(sessionId, file.id)
    if (blob) {
      const inlineText = await readInlineTextFile(blob, file.name)
      if (inlineText) {
        inlineTextParts.push(inlineText)
        imageBudget.inlineTextCount += 1
        continue
      }
    }
    if (!options.isHistory) {
      throw new AttachmentDeliveryError(file, blob ? 'unsupported' : 'missing')
    }
    skippedBinaryNames.push(file.name)
  }

  const combinedTextParts = [...inlineTextParts, ...(textContent ? [textContent] : [])]
  let finalText = combinedTextParts.join('\n\n')
  if (!finalText && blocks.length === 0 && skippedBinaryNames.length > 0) {
    finalText = skippedBinaryNames.map((name) => `[附件: ${name}]`).join(' ')
  }
  return { blocks, text: finalText, usedFileBlock }
}

export const buildOpenAIRequestMessages = async (
  sessionId: string,
  request: Request,
  signal: AbortSignal,
  imageCap: number,
  compactions?: CompactionSpan[],
  options?: { allowFileBlocks?: boolean; forceInlineImages?: boolean }
): Promise<{ messages: MessageParam[]; usedFileBlocks: boolean; inlineTextCount: number }> => {
  const allowFileBlocks = options?.allowFileBlocks ?? true
  const forceInlineImages = options?.forceInlineImages ?? false
  const projected = projectContextItems(request.history, compactions, request.question.files)
  const totalImageCap = Math.max(0, imageCap)
  const imageBudget = {
    totalRemaining: totalImageCap,
    inlineRemaining: Math.min(MAX_OPENAI_INLINE_IMAGES, totalImageCap),
    inlineTextCount: 0,
  }
  let usedFileBlocks = false

  const currentTurn = await buildOpenAIUserTurn(
    sessionId,
    request.question,
    request.question.content,
    signal,
    imageBudget,
    { allowFileBlocks, forceInlineImages, isHistory: false }
  )
  usedFileBlocks ||= currentTurn.usedFileBlock

  const historyTurnsByItem = new Map<number, { blocks: OpenAIUserBlock[]; text: string }>()
  for (let i = projected.length - 1; i >= 0; i--) {
    const item = projected[i]
    if (item.type === 'compaction') {
      if (!item.carriedFiles?.length) {
        continue
      }
      const [userMem] = toCompactionMessagePair(item.span, item.carriedFiles)
      const memText = typeof userMem.content === 'string' ? userMem.content : ''
      const syntheticUser: UserMessage = {
        id: `compact-${item.span.id}`,
        role: 'user',
        content: memText,
        files: item.carriedFiles,
        createdAt: item.span.updatedAt,
      }
      const built = await buildOpenAIUserTurn(sessionId, syntheticUser, memText, signal, imageBudget, {
        allowFileBlocks,
        forceInlineImages,
        isHistory: true,
      })
      usedFileBlocks ||= built.usedFileBlock
      historyTurnsByItem.set(i, { blocks: built.blocks, text: built.text })
      continue
    }
    const { user, reply } = item
    const recalledPrefix = reply.recalledMemory?.blockText
    const userText = recalledPrefix ? `${recalledPrefix}\n\n${user.content}` : user.content
    const built = await buildOpenAIUserTurn(sessionId, user, userText, signal, imageBudget, {
      allowFileBlocks,
      forceInlineImages,
      isHistory: true,
    })
    usedFileBlocks ||= built.usedFileBlock
    historyTurnsByItem.set(i, { blocks: built.blocks, text: built.text })
  }

  const messages: MessageParam[] = []
  for (let i = 0; i < projected.length; i++) {
    const item = projected[i]
    if (item.type === 'compaction') {
      const [userMem, assistantAck] = toCompactionMessagePair(item.span, item.carriedFiles)
      const built = historyTurnsByItem.get(i)
      if (built && (built.blocks.length > 0 || built.text !== userMem.content)) {
        messages.push(
          {
            role: 'user',
            content:
              built.blocks.length > 0
                ? [...built.blocks, ...(built.text ? [{ type: 'text' as const, text: built.text }] : [])]
                : built.text,
          },
          assistantAck
        )
      } else {
        messages.push(userMem, assistantAck)
      }
      continue
    }
    const { reply } = item
    const built = historyTurnsByItem.get(i)
    if (!built || (!built.text && built.blocks.length === 0)) {
      continue
    }
    messages.push({
      role: 'user',
      content:
        built.blocks.length > 0
          ? [...built.blocks, ...(built.text ? [{ type: 'text' as const, text: built.text }] : [])]
          : built.text,
    })
    messages.push({
      role: 'assistant',
      content: [{ type: 'text', text: getReplyText(reply) }],
    })
  }
  messages.push({
    role: 'user',
    content:
      currentTurn.blocks.length > 0
        ? [
            ...currentTurn.blocks,
            ...(currentTurn.text ? [{ type: 'text' as const, text: currentTurn.text }] : []),
          ]
        : currentTurn.text,
  })
  if (request.prefix?.prefix) {
    const prefixText = getReplyText(request.prefix)
    if (prefixText.trim()) {
      messages.push({
        role: 'assistant',
        content: [{ type: 'text', text: prefixText }],
      })
    }
  }
  return { messages, usedFileBlocks, inlineTextCount: imageBudget.inlineTextCount }
}

/**
 * 附件的服务端 id：归属当前渠道且已有直接用；正在上传的等待同一任务；否则读取本地原件补传。
 * 本地也没有原件（导入的文档附件只有元数据）时返回 null，该附件只展示、不进入请求。
 */
const ensureServerId = async (sessionId: string, apiKey: string, file: FileAttachment, currentScope: string): Promise<string | null> => {
  assertFileScope(currentScope)
  if (isServerIdUsableForCurrentScope(file.serverId, file.serverIdScope, file.expiresAt)) {
    return file.serverId
  }
  const task = useUploads.getState().tasks[file.id]
  if (
    task?.status === 'done' &&
    task.serverId &&
    isServerIdUsableForCurrentScope(task.serverId, task.serverIdScope, task.expiresAt)
  ) {
    return task.serverId
  }
  const blob = await loadLocalFileBlob(sessionId, file.id)
  assertFileScope(currentScope)
  if (!blob) {
    return null
  }
  // 跨渠道补传前若任务表残留了旧渠道结果，先清掉旧任务再上传到当前渠道
  if (task && task.status === 'done' && task.serverIdScope && task.serverIdScope !== currentScope) {
    cancelUpload(file.id)
  }
  const uploadedId = await uploadAttachment(apiKey, file.id, blob, file.name, file.isImage)
  assertFileScope(currentScope)
  return uploadedId || null
}

/** 用会话里的最新消息替换请求快照：重传前会重置附件的 serverId，快照必须跟着更新 */
const refreshRequest = (sessionId: string, request: Request): Request => {
  const session = getSession(sessionId)
  if (!session) {
    return request
  }
  const byId = new Map(session.messages.map((message) => [message.id, message]))
  const pick = <T extends Message>(message: T): T =>
    (byId.get(message.id) as T | undefined) ?? message
  return {
    history: request.history.map(pick),
    question: pick(request.question),
    prefix: request.prefix,
  }
}

/**
 * 发送前补齐附件的 serverId。
 * - 本轮提问的附件并行补齐，任一失败则整体失败，已成功的照常写回，重试时复用成功结果；
 * - 历史轮次（仅进入上下文的）中没有 serverId 的附件，多为导入的图片：从最新的消息往前逐张补传，
 *   失败静默跳过，该附件不进入本次请求，下次发送时再试。
 */
const prepareFiles = async (
  sessionId: string, request: Request, signal: AbortSignal, scope: string, retryIds?: ReadonlySet<string>
) => {
  assertFileScope(scope)
  const epoch = historyEpoch
  // 服务端判定 file_id 失效时会清掉会话里的 serverId，先用最新消息替换请求快照，
  // 否则快照里仍是旧 id，补传会直接复用它。
  request = refreshRequest(sessionId, request)
  // 旧归档有时只带文件名。查询原件的 Blob 元数据，不展开内容，也不把未知大小视作小文档。
  const missingSize = (file: FileAttachment) => !file.isImage && !(Number.isFinite(file.size) && file.size > 0)
  const unknown = new Set<string>()
  for (const [user] of getContextRounds(request.history)) {
    for (const file of user.files) {
      if (missingSize(file)) {
        unknown.add(file.id)
      }
    }
  }
  for (const file of request.question.files) {
    if (missingSize(file)) {
      unknown.add(file.id)
    }
  }
  if (unknown.size) {
    const sizes = new Map<string, number>()
    for (const id of unknown) {
      assertNotAborted(signal)
      const blob = await loadLocalFileBlob(sessionId, id)
      if (blob?.size) {
        sizes.set(id, blob.size)
      }
    }
    assertNotAborted(signal)
    assertFileScope(scope)
    if (sizes.size && epoch === historyEpoch) {
      updateSession(sessionId, (session) => ({
        ...session,
        messages: session.messages.map((item) =>
          item.role === 'user' && item.files.some((file) => sizes.has(file.id) && missingSize(file))
            ? { ...item, files: item.files.map((file) => missingSize(file) && sizes.has(file.id)
              ? { ...file, size: sizes.get(file.id) ?? file.size } : file) } : item
        ),
      }))
      request = refreshRequest(sessionId, request)
    }
  }
  for (const file of request.question.files) {
    if (missingSize(file)) {
      throw new AttachmentDeliveryError(file, 'missing')
    }
    const validation = fileSizeError(file.name, file.isImage, file.size)
    if (validation) {
      throw new ApiError('protocol', validation, 413)
    }
  }
  if (isGeminiProtocolActive()) {
    // Google Gemini 原生协议通过 inlineData / 纯文本内联发送附件，无需走 /files 上传
    return request
  }
  const openAIActive = isOpenAIProtocolActive()
  const openAICap = openAIActive ? getOpenAIFileCapability() : null
  // OpenAI 端点已确认不支持 /files 时跳过服务端上传；
  // 图片走 image_url、纯文本小文件内联兜底，但若本轮提问带二进制文档则明确提示不支持，避免静默丢失。
  if (openAIActive && openAICap === 'unsupported') {
    const unsupportedDoc = request.question.files.find(
      (file) => !file.isImage && !canInlineTextFile(file.name, file.size)
    )
    if (unsupportedDoc) {
      throw new AttachmentDeliveryError(unsupportedDoc, 'unsupported')
    }
    return request
  }
  const apiKey = getActiveSecret()
  const serverIds = new Map<string, string>()
  // 停止生成立即生效；上传本身不取消（输入框与其他消息可能共用同一任务），完成后照常写回 serverId
  const aborted = new Promise<never>((_, reject) => {
    signal.addEventListener('abort', () => reject(signal.reason), { once: true })
  })

  // OpenAI 未知第三方端点：图片保持走通用 base64 image_url，仅文档按需探测 /files
  const questionFilesToUpload = openAIActive
    ? request.question.files.filter((file) =>
        openAICap === 'unknown' ? !file.isImage || retryIds?.has(file.id) : true
      )
    : request.question.files

  const uploads = Promise.allSettled(
    questionFilesToUpload.map(async (file) => {
      try {
        const serverId = await ensureServerId(sessionId, apiKey, file, scope)
        if (serverId) {
          serverIds.set(file.id, serverId)
        } else if (!openAIActive || retryIds?.has(file.id)) {
          throw new AttachmentDeliveryError(file, 'missing')
        }
      } catch (error) {
        if (openAIActive && isOpenAIFilesEndpointUnsupportedError(error)) {
          setOpenAIFileCapability('unsupported')
          if (file.isImage || canInlineTextFile(file.name, file.size)) {
            return
          }
          throw new AttachmentDeliveryError(file, 'unsupported')
        }
        throw error
      }
    })
  )
  void uploads.then(() => {
    if (epoch === historyEpoch && !get().importingHistory) {
      saveServerIds(sessionId, serverIds, scope)
    }
  })
  const results = await Promise.race([uploads, aborted])
  assertFileScope(scope)
  const failed = results.find((result) => result.status === 'rejected')
  if (failed) {
    throw failed.reason
  }

  // OpenAI 端点若刚降级为 unsupported 或尚未确认支持 Files API，不盲目补传历史附件
  if (!retryIds && openAIActive && getOpenAIFileCapability() !== 'deepseek-flat' && getOpenAIFileCapability() !== 'openai-nested') {
    const session = getSession(sessionId)
    const resolve = <T extends Message>(message: T): T =>
      (session?.messages.find((m) => m.id === message.id) as T | undefined) ?? message
    return {
      history: request.history.map(resolve),
      question: resolve(request.question),
      prefix: request.prefix,
    }
  }

  const pending = new Map<string, FileAttachment>()
  let imageBudget = Math.max(
    0,
    MAX_REQUEST_IMAGES - request.question.files.filter((file) => file.isImage).length
  )
  const projected = projectContextItems(request.history, getSession(sessionId)?.compactions, request.question.files)
  for (const item of projected.toReversed()) {
    const files = item.type === 'round' ? item.user.files : item.carriedFiles ?? []
    for (const file of files.toReversed()) {
      if (retryIds && !retryIds.has(file.id)) {
        continue
      }
      if (file.isImage) {
        if (imageBudget <= 0) {
          continue
        }
        imageBudget -= 1
      }
      if (
        !isServerIdUsableForCurrentScope(file.serverId, file.serverIdScope, file.expiresAt) &&
        !serverIds.has(file.id) &&
        !pending.has(file.id)
      ) {
        pending.set(file.id, file)
      }
    }
  }
  for (const file of pending.values()) {
    assertNotAborted(signal)
    if (openAIActive && getOpenAIFileCapability() === 'unsupported') {
      break
    }
    try {
      const serverId = await Promise.race([ensureServerId(sessionId, apiKey, file, scope), aborted])
      if (serverId) {
        serverIds.set(file.id, serverId)
        saveServerIds(sessionId, new Map([[file.id, serverId]]), scope)
      } else if (retryIds?.has(file.id)) {
        throw new AttachmentDeliveryError(file, 'missing')
      }
    } catch (error) {
      assertNotAborted(signal)
      assertFileScope(scope)
      if (retryIds?.has(file.id)) {
        throw error
      }
      // 余额不足（402）或鉴权失效（401）属于账号级硬错误，立即短路终止历史附件补传，
      // 避免几十张历史附件连续空打 /files 402 并把旧渠道 file_id 串发进 /messages 引发 422。
      if (error instanceof ApiError && (error.status === 401 || error.status === 402)) {
        throw error
      }
    }
  }

  // 用补齐后的会话重新取历史与提问，保证请求里都是当前渠道有效的 serverId
  const session = getSession(sessionId)
  const resolve = <T extends Message>(message: T): T =>
    (session?.messages.find((m) => m.id === message.id) as T | undefined) ?? message
  return {
    history: request.history.map(resolve),
    question: resolve(request.question),
    prefix: request.prefix,
  }
}

// 仅清除本次实际投递、且归属本次账号的文件绑定。历史未选中的分支不能引发补传。
const reuploadInvalidatedFiles = (
  sessionId: string, messages: MessageParam[], sentFiles: FileAttachment[], scope: string, error: unknown
): Set<string> | undefined => {
  if (scope !== getActiveFileProviderScope()) {
    return
  }
  const targets = invalidatedFileIds(messages, error)
  const affected = new Set(sentFiles.filter((file) =>
    file.serverIdScope === scope && file.serverId && targets.has(file.serverId)
  ))
  if (!affected.size) {
    return
  }
  const localIds = new Set<string>()
  updateSession(sessionId, (session) => ({
    ...session,
    messages: session.messages.map((message) => {
      if (message.role !== 'user' || !message.files.some((file) => affected.has(file))) {
        return message
      }
      const files = message.files.map((file) => {
        if (!affected.has(file)) {
          return file
        }
        localIds.add(file.id)
        return { ...file, serverId: null, serverIdScope: undefined, expiresAt: undefined }
      })
      return { ...message, files }
    }),
  }))
  if (!localIds.size) {
    return
  }
  localIds.forEach(cancelUpload)
  persist(sessionId)
  return localIds
}

/** 重传前的退避等待；停止生成时立即返回，由调用方按已停止收尾 */
const waitForRetry = (attempt: number, signal: AbortSignal) =>
  new Promise<void>((resolve) => {
    function onAbort() {
      clearTimeout(timer)
      resolve()
    }
    const timer = setTimeout(
      () => {
        signal.removeEventListener('abort', onAbort)
        resolve()
      },
      FILE_RETRY_BASE_DELAY * 2 ** attempt
    )
    signal.addEventListener('abort', onAbort, { once: true })
  })

let streamKeepAliveActive = false

const syncStreamKeepAlive = () => {
  const state = get()
  const active =
    Object.keys(state.streaming).length > 0 || Object.keys(state.compacting).length > 0
  if (active === streamKeepAliveActive) {
    return
  }
  streamKeepAliveActive = active
  setNativeStreamKeepAlive(active)
}

/**
 * 请求并消费流：先补齐附件的 serverId，再发请求；流式增量按动画帧刷新内存，完成、失败或停止后落盘。
 * 补传失败时回复记为 upload 错误，可重试。
 * 服务端判定 file_id 失效时重新补传后重发，退避重试且次数有上限，超过则按原始报错收尾。
 * 计费安全：模型 POST 发出后若遇网络异常或切后台断连，绝不静默重发第二次，统一报错由用户主动决定是否重试。
 */
const streamReply = async (
  sessionId: string, initial: AssistantMessage, request: Request, restoreDraft?: () => void
) => {
  const scope = getActiveFileProviderScope()
  let sentFiles: FileAttachment[] = []
  let retryIds: Set<string> | undefined
  const controller = new AbortController()
  if (!getSession(sessionId)?.title) {
    titleRequests.add(controller)
  }
  set((state) => ({ streaming: { ...state.streaming, [sessionId]: controller } }))
  syncStreamKeepAlive()
  let reply = initial
  let frame = 0
  let flushTimer: ReturnType<typeof setTimeout> | null = null
  let dropExtendedFor1M = !initial.search && sessionsRequiring1M.has(sessionId)
  let skippedBadImages = 0
  let imageCap = MAX_REQUEST_IMAGES
  let sentMessages: MessageParam[] = []
  let cachedPrepared: Request | null = null
  let openAIFileStyleOverride: OpenAIFileBlockStyle | null = null
  let openAIFormatRetried = false
  let openAIForceInlineFallback = false
  let openAISearchModeOverride: OpenAISearchMode | null = null
  const triedOpenAISearchModes = new Set<OpenAISearchMode>()
  let openAIDisableThinking = false
  let geminiDisableThinking = false
  let geminiDisableSearch = false
  const cancelScheduledFlush = () => {
    if (frame) {
      cancelAnimationFrame(frame)
      frame = 0
    }
    if (flushTimer !== null) {
      clearTimeout(flushTimer)
      flushTimer = null
    }
  }
  const flush = () => {
    cancelScheduledFlush()
    updateReply(sessionId, reply)
  }
  streamFlushes.set(sessionId, flush)

  try {
    for (let attempt = 0; ; attempt += 1) {
      /** 附件补齐前出错属于上传失败，请求还没有发出 */
      let preparing = true
      let receivedContent = false
      let sentOpenAIFileBlocks = false
      let activeOpenAIFileStyle: OpenAIFileBlockStyle = 'deepseek-flat'
      let activeOpenAISearchMode: OpenAISearchMode = 'none'
      let activeOpenAIIncludeThinking = false
      let activeResolvedModel = MODEL
      try {
        const prepared: Request =
          cachedPrepared ?? (await prepareFiles(sessionId, request, controller.signal, scope, retryIds))
        assertFileScope(scope)
        const firstPrepared = !cachedPrepared && !retryIds
        cachedPrepared = prepared
        // 附件就绪后获取本轮信息；续写沿用原回答快照，重新生成的快照独立保存。
        const latestReminder = prepared.prefix
          ? prepared.prefix.latestReminder
          : createLatestReminder(useSettings.getState())
        let needsReplyMetaPersist = false
        if (firstPrepared) {
          reply = { ...reply, latestReminder }
          needsReplyMetaPersist = true
        }
        const currentSession = get().sessionCache[sessionId]
        const initialCompactions = currentSession?.compactions
        const autoCompactEnabled =
          useSettings.getState().autoCompactEnabled && currentSession?.autoCompact === true
        // 发送前检查：仅当全局总开关与当前会话均主动开启自动压缩，且上下文达到阈值时，才在回复气泡内自动分块整理。
        if (
          firstPrepared &&
          !prepared.prefix &&
          autoCompactEnabled &&
          selectCompactionTarget(
            prepared.history,
            initialCompactions,
            'auto',
            currentSession?.compactionsUpdatedAt
          ) !== null
        ) {
          const outcome = await compactSession(sessionId, 'auto', controller.signal, prepared.history)
          assertNotAborted(controller.signal)
          if (outcome.status === 'failed') {
            showToast({
              key: 'compactMemoryFailedDetail',
              params: { reason: outcome.errorMessage || translate('compactMemoryFailed') },
              type: 'error',
            })
          } else if (outcome.status === 'partial') {
            showToast({
              key: 'compactMemoryPartial',
              params: {
                succeeded: outcome.succeeded,
                total: outcome.total,
                reason: outcome.errorMessage || translate('compactMemoryFailed'),
              },
              type: 'error',
            })
          }
        }
        const latestSession = get().sessionCache[sessionId]
        const sessionCompactions = latestSession?.compactions
        // V1 纯本地 0 延迟记忆回溯：仅对当前请求在 Zone 4 临时注入，不修改本地原消息，不破坏 Prefix Cache
        const recalled = prepared.prefix
          ? null
          : recallRelevantHistory(prepared.question.content, prepared.history, sessionCompactions)
        if (firstPrepared && recalled) {
          reply = {
            ...reply,
            recalledMemory: {
              roundNumbers: recalled.roundNumbers,
              spanTitles: recalled.spanTitles,
              blockText: recalled.blockText,
            },
          }
          needsReplyMetaPersist = true
        }
        if (needsReplyMetaPersist) {
          // 合并 latestReminder 与 recalledMemory 更新，减少超大对话单轮连续写盘引发 IndexedDB 超时。
          updateReply(sessionId, reply)
        }
        const requestQuestion: UserMessage = recalled
          ? {
              ...prepared.question,
              content: `${recalled.blockText}\n\n${prepared.question.content}`,
            }
          : prepared.question
        const requestForSend: Request = recalled
          ? { ...prepared, question: requestQuestion }
          : prepared
        const projectedContext = projectContextItems(prepared.history, sessionCompactions, prepared.question.files)
        sentFiles = [
          ...prepared.question.files,
          ...projectedContext.flatMap((item) => item.type === 'round' ? item.user.files : item.carriedFiles ?? []),
        ]
        const projectedHistory: RequestHistoryItem[] = projectedContext.map((item) =>
          item.type === 'compaction'
            ? {
                type: 'compaction',
                pair: toCompactionMessagePair(item.span, item.carriedFiles),
                carriedFiles: item.carriedFiles,
              }
            : item
        )
        const geminiMode = isGeminiProtocolActive()
        const openAIMode = isOpenAIProtocolActive()
        const currentOpenAICap = openAIMode ? getOpenAIFileCapability() : 'unsupported'
        activeOpenAIFileStyle =
          openAIFileStyleOverride ??
          (currentOpenAICap === 'openai-nested' ? 'openai-nested' : 'deepseek-flat')
        const allowOpenAIFileBlocks =
          openAIMode && !openAIForceInlineFallback && currentOpenAICap !== 'unsupported'
        let messages: MessageParam[]
        let inlineTextCount = 0
        if (geminiMode) {
          const built = await buildGeminiRequestMessages(
            sessionId,
            requestForSend,
            controller.signal,
            imageCap,
            sessionCompactions
          )
          messages = built.messages
          inlineTextCount = built.inlineTextCount
        } else if (openAIMode) {
          const built = await buildOpenAIRequestMessages(
            sessionId,
            requestForSend,
            controller.signal,
            imageCap,
            sessionCompactions,
            {
              allowFileBlocks: allowOpenAIFileBlocks,
              forceInlineImages: openAIForceInlineFallback,
            }
          )
          messages = built.messages
          sentOpenAIFileBlocks = built.usedFileBlocks
          inlineTextCount = built.inlineTextCount
        } else {
          messages = limitRequestImages(
            stripRejectedImages(
              toRequestMessages(
                prepared.history,
                requestQuestion,
                prepared.prefix,
                initial.thinking ?? false,
                latestReminder,
                projectedHistory
              ),
              rejectedImageIds(latestSession, scope)
            ),
            imageCap
          )
          assertCurrentFileBlocks(messages, prepared.question.files)
        }
        assertNotAborted(controller.signal)
        assertFileScope(scope)
        const omittedHistoryFiles = Math.max(0, sentFiles.length - countMediaBlocks(messages) - inlineTextCount)
        reply = { ...reply, omittedHistoryFiles: omittedHistoryFiles || undefined }
        sentMessages = messages
        const configuredModel = useSettings.getState().apiModel.trim()
        const resolvedModel = isUsingDeepSeekAccount()
          ? MODEL
          : isUsingRankAIFree()
            ? RANKAI_MODEL
            : configuredModel || initial.model || (geminiMode ? DEFAULT_GEMINI_MODEL : MODEL)
        activeResolvedModel = resolvedModel
        // 服务端只要收到 tools 或 title.enabled 就会把用户输入上限降到 32,768 tokens；
        // 有文档附件或上下文已接近 32K 且未开搜索、未带网址时直接走 1M 通道，其他场景命中 32K 上限再降级。
        const hasUrlInQuestion = /https?:\/\//i.test(prepared.question.content)
        const statsFor1M = inspectContextStats(
          prepared.history,
          sessionCompactions,
          latestSession?.compactionsUpdatedAt
        )
        const questionTokensFor1M = estimateTextTokens(requestQuestion.content)
        if (
          dropExtendedFor1M &&
          !initial.search &&
          !hasUrlInQuestion &&
          shouldRelease1MMode(statsFor1M.effectiveTokens, questionTokensFor1M, projectedContext)
        ) {
          dropExtendedFor1M = false
          sessionsRequiring1M.delete(sessionId)
        }
        const exceeds32kProactively =
          !dropExtendedFor1M &&
          !initial.search &&
          !hasUrlInQuestion &&
          statsFor1M.effectiveTokens + questionTokensFor1M >= PROACTIVE_1M_CONTEXT_TOKENS
        if (exceeds32kProactively) {
          dropExtendedFor1M = true
          sessionsRequiring1M.add(sessionId)
        }
        const omitExtended =
          dropExtendedFor1M ||
          (!initial.search &&
            prepared.question.files.some((file) => !file.isImage) &&
            !hasUrlInQuestion)
        const tools = serverTools(initial.search ?? false, !omitExtended) ?? []
        activeOpenAISearchMode =
          openAIMode && initial.search && !dropExtendedFor1M
            ? (openAISearchModeOverride ?? getOpenAISearchMode(resolvedModel))
            : 'none'
        activeOpenAIIncludeThinking =
          openAIMode && !openAIDisableThinking && shouldIncludeOpenAIThinking(resolvedModel)
        const activeGeminiSearch = geminiMode && Boolean(initial.search) && !geminiDisableSearch
        const activeGeminiThinking = geminiMode && Boolean(initial.thinking) && !geminiDisableThinking
        const report = latestSession?.compactionReport
        const batchId = report && prepared.history.some((item) => item.id === report.endMessageId)
          ? report.id : undefined
        const requestContext = {
          id: createId(), revision: statsFor1M.revision,
          historyEstimate: statsFor1M.estimatedProjectedTokens, batchId,
        }
        reply = { ...reply, requestContext, usage: undefined }
        recordAppLog('info', 'chat.request', JSON.stringify({
          event: 'start', request: requestContext.id, batch: batchId,
          estimatedHistory: requestContext.historyEstimate,
          currentFiles: prepared.question.files.length,
          carried: sentFiles.length - omittedHistoryFiles, omittedHistoryFiles,
          expandedTokens: null,
        }))
        preparing = false
        const events = streamMessage(
          getActiveSecret(),
          {
            model: resolvedModel,
            system: SYSTEM_PROMPT,
            messages,
            thinking: { type: initial.thinking ? 'enabled' : 'disabled' },
            safety_check: omitExtended ? SAFETY_CHECK_LOW : SAFETY_CHECK_HIGH,
            ...(tools.length > 0 ? { tools } : {}),
            ...(!omitExtended && titleRequests.has(controller) ? { title: { enabled: true } } : {}),
          },
          controller.signal,
          {
            fileBlockStyle: activeOpenAIFileStyle,
            searchMode: activeOpenAISearchMode,
            includeThinking: activeOpenAIIncludeThinking,
            geminiSearch: activeGeminiSearch,
            geminiThinking: activeGeminiThinking,
          }
        )
        const blockIndexes = new Map<number, number>()
        for await (const event of events) {
          if (!receivedContent && (event.type === 'content_block_start' || event.type === 'content_block_delta')) {
            receivedContent = true
            if (openAIMode && sentOpenAIFileBlocks) {
              setOpenAIFileCapability(activeOpenAIFileStyle)
            }
            if (openAIMode && activeOpenAISearchMode !== 'none') {
              setOpenAISearchMode(activeOpenAISearchMode, resolvedModel)
            }
          }
          if (
            event.type === 'message_delta' &&
            (event.delta.stop_reason === 'end_turn' || event.delta.stop_reason === 'max_tokens') &&
            event.delta.title?.trim() &&
            titleRequests.has(controller) &&
            !controller.signal.aborted &&
            !get().importingHistory
          ) {
            const title = event.delta.title.trim()
            updateSession(sessionId, (session) => (session.title ? session : { ...session, title }))
            titleRequests.delete(controller)
          }
          reply = applyEvent(reply, event, Date.now(), blockIndexes)
          if (document.visibilityState === 'hidden') {
            flush()
          } else if (isLowPerfDevice()) {
            if (flushTimer === null) {
              flushTimer = setTimeout(flush, LOW_PERF_STREAM_COALESCE_MS)
            }
          } else {
            frame ||= requestAnimationFrame(flush)
          }
        }
        reply = settleReply(reply, 'done', Date.now())
        break
      } catch (error) {
        if (controller.signal.aborted) {
          reply = settleReply(reply, 'stopped', Date.now())
          break
        }
        if (preparing || error instanceof AttachmentDeliveryError ||
          (error instanceof ApiError && error.localMessage?.key === 'attachmentScopeChanged')) {
          if (request.question.files.length && !get().importingHistory) {
            restoreDraft?.()
          }
          const status = error instanceof ApiError ? error.status : undefined
          const rawMessage =
            error instanceof Error
              ? error.message.trim().slice(0, 300)
              : String(error).trim().slice(0, 300)
          reply = settleReply(reply, 'error', Date.now(), {
            kind: 'upload',
            message: rawMessage,
            ...(status === undefined ? {} : { status }),
            localMessage: describeUploadFailure(error),
            retryable: isRetryableApiError(error),
          })
          break
        }
        // Google Gemini 端点若当前模型不支持 thinkingConfig 或 google_search 工具，自动剥离并重试一次
        if (!receivedContent && isGeminiProtocolActive()) {
          if (initial.thinking && !geminiDisableThinking && isGeminiThinkingRejectedError(error)) {
            geminiDisableThinking = true
            continue
          }
          if (initial.search && !geminiDisableSearch && isGeminiSearchRejectedError(error)) {
            geminiDisableSearch = true
            continue
          }
        }
        // OpenAI 兼容端点拒绝搜索工具或 thinking 扩展字段时，自动切换格式或剥离降级重试，避免中断对话。
        if (!receivedContent && isOpenAIProtocolActive()) {
          if (activeOpenAISearchMode !== 'none' && isOpenAISearchParamRejectedError(error)) {
            triedOpenAISearchModes.add(activeOpenAISearchMode)
            const nextMode = nextOpenAISearchFallback(activeOpenAISearchMode, triedOpenAISearchModes)
            if (nextMode === 'none') {
              setOpenAISearchMode('none', activeResolvedModel)
            }
            openAISearchModeOverride = nextMode
            continue
          }
          if (
            activeOpenAIIncludeThinking &&
            !openAIDisableThinking &&
            isOpenAIThinkingParamRejectedError(error)
          ) {
            markOpenAIThinkingUnsupported(activeResolvedModel)
            openAIDisableThinking = true
            continue
          }
        }
        // OpenAI 兼容端点拒绝 file 内容块时：先在第三方网关上自适应切换平铺/嵌套格式重试一次，
        // 仍不支持则降级为 image_url / 纯文本内联或给出明确中文引导。
        if (!receivedContent && sentOpenAIFileBlocks && isOpenAIProtocolActive()) {
          if (isOpenAIModelFileUnsupportedError(error) && error instanceof ApiError) {
            restoreDraft?.()
            reply = settleReply(reply, 'error', Date.now(), {
              kind: error.kind,
              message: error.message,
              status: error.status,
              localMessage: { key: 'uploadOpenAIModelUnsupported' },
            })
            break
          }
          if (isOpenAIFileBlockRejectedError(error)) {
            if (
              !openAIFormatRetried &&
              activeOpenAIFileStyle === 'deepseek-flat' &&
              !isDeepSeekOfficialHost(getActiveOpenAIBaseUrl())
            ) {
              openAIFormatRetried = true
              openAIFileStyleOverride = 'openai-nested'
              continue
            }
            setOpenAIFileCapability('unsupported')
            const currentHasUnsupportedBinary = (cachedPrepared?.question.files ?? []).some(
              (file) => !file.isImage && !canInlineTextFile(file.name, file.size)
            )
            if (!openAIForceInlineFallback && !currentHasUnsupportedBinary) {
              openAIForceInlineFallback = true
              continue
            }
            if (error instanceof ApiError) {
              restoreDraft?.()
              reply = settleReply(reply, 'error', Date.now(), {
                kind: error.kind,
                message: error.message,
                status: error.status,
                localMessage: {
                  key: isDeepSeekOfficialHost(getActiveOpenAIBaseUrl())
                    ? 'uploadOpenAIModelUnsupported'
                    : 'uploadOpenAIFilesUnsupported',
                },
              })
              break
            }
          }
        }
        // 扩展参数（tools / title）触发服务端 32K 限流时，自动剥离并重试一次以使用 1M 上下文，同时记住该会话避免后续每轮白撞 400。
        if (!receivedContent && !dropExtendedFor1M && is32kInputLimitError(error)) {
          dropExtendedFor1M = true
          sessionsRequiring1M.add(sessionId)
          continue
        }
        // 若服务端返回更严格的图片数上限（如 Too many images: max N images），按上限裁剪历史旧图后自动重试。
        const reportedImageCap = !receivedContent ? parseTooManyImagesLimit(error) : null
        if (reportedImageCap !== null && reportedImageCap < imageCap) {
          imageCap = reportedImageCap
          continue
        }
        const badImage = !receivedContent && !isOpenAIProtocolActive() && !isGeminiProtocolActive()
          ? parseUnsupportedImageError(error) : null
        if (badImage) {
          const resolved = resolveBadHistoryImageIds(sentMessages, badImage.messageIndex, badImage.blockIndex)
          const already = rejectedImageIds(getSession(sessionId), scope)
          const id = resolved.ids[0]
          if (id && !already.has(id) && skippedBadImages < MAX_SKIPPED_BAD_IMAGES) {
            updateSession(sessionId, (session) => ({
              ...session,
              excludedHistoryImages: [...(session.excludedHistoryImages ?? []), { scope, serverId: id }]
                .slice(-MAX_STORED_REJECTED_IMAGES),
            }))
            skippedBadImages += 1
            continue
          }
          if (resolved.isCurrentTurn) {
            restoreDraft?.()
          }
          reply = settleReply(reply, 'error', Date.now(), {
            kind: 'protocol', message: '',
            localMessage: { key: resolved.isCurrentTurn ? 'replyUnsupportedImage' : 'attachmentUnknownImage' },
          })
          break
        }
        // 收到内容后绝不自动重放。重试集合只包含最终消息的实际引用。
        retryIds = attempt < FILE_RETRY_LIMIT && !receivedContent
          ? reuploadInvalidatedFiles(sessionId, sentMessages, sentFiles, scope, error) : undefined
        if (retryIds) {
          cachedPrepared = null
          await waitForRetry(attempt, controller.signal)
          if (controller.signal.aborted) {
            reply = settleReply(reply, 'stopped', Date.now())
            break
          }
          continue
        }
        // 计费安全：模型 POST 已发出后若网络中断或切后台失败，无法确认服务端是否已受理，
        // 绝不自动静默重发第二次；统一落为错误状态由用户决定是否手动重试。
        if (error instanceof ApiError && error.kind === 'interrupted' && reply.stopReason) {
          // 已收到 message_delta 的结束原因，只是缺了结尾的 message_stop
          reply = settleReply(reply, 'done', Date.now())
        } else if (error instanceof ApiError) {
          reply = settleReply(reply, 'error', Date.now(), {
            kind: error.kind,
            message: error.message,
            status: error.status,
            localMessage: error.localMessage,
          })
        } else {
          reply = settleReply(reply, 'error', Date.now(), {
            kind: 'protocol',
            message: error instanceof Error ? error.message : String(error),
          })
        }
        break
      }
    }
  } finally {
    if (reply.requestContext) {
      recordAppLog('info', 'chat.request', JSON.stringify({
        event: 'end', request: reply.requestContext.id,
        batch: reply.requestContext.batchId, status: reply.status,
        measuredInput: measuredInputTokens(reply.usage) ?? null,
      }))
    }
    titleRequests.delete(controller)
    streamFlushes.delete(sessionId)
    cancelScheduledFlush()
    updateReply(sessionId, reply)
    set((state) => ({
      streaming: Object.fromEntries(
        Object.entries(state.streaming).filter(([id]) => id !== sessionId)
      ),
    }))
    syncStreamKeepAlive()
    persist(sessionId)
    refreshBalanceAfterReply()
  }
}

const compactionControllers = new Map<string, AbortController>()
const BATCH_COMPACT_CONCURRENCY = 3
const COMPACTION_TRANSIENT_MAX_RETRIES = 2
const COMPACTION_RETRY_DELAYS_MS = [1500, 3500] as const
const COMPACTION_429_COOLDOWN_MS = [2500, 5000] as const

const sleepWithSignal = (ms: number, signal: AbortSignal): Promise<void> => {
  if (ms <= 0 || signal.aborted) {
    return Promise.resolve()
  }
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      signal.removeEventListener('abort', onAbort)
      resolve()
    }, ms)
    const onAbort = () => {
      clearTimeout(timer)
      resolve()
    }
    signal.addEventListener('abort', onAbort, { once: true })
  })
}

const isCompactionCircuitBreakerError = (error: unknown): number | null => {
  if (error instanceof ApiError && (error.status === 401 || error.status === 402)) {
    return error.status
  }
  return null
}

const isCompactionChunkTooLargeError = (error: unknown): number | null => {
  if (error instanceof ApiError && (error.status === 400 || error.status === 413)) {
    return error.status
  }
  return null
}

const isCompactionTransientError = (error: unknown): { retryable: boolean; isRateLimit: boolean } => {
  if (!(error instanceof ApiError)) {
    return { retryable: false, isRateLimit: false }
  }
  if (error.status === 429) {
    return { retryable: true, isRateLimit: true }
  }
  if (error.status !== undefined && error.status >= 500 && error.status < 600) {
    return { retryable: true, isRateLimit: false }
  }
  if (error.kind === 'network' || error.kind === 'interrupted' || error.kind === 'stream') {
    return { retryable: true, isRateLimit: false }
  }
  return { retryable: false, isRateLimit: false }
}

const describeCompactionError = (error: unknown): { status?: number; message: string } => {
  if (error instanceof CompactionRejected) {
    const message = {
      truncated: 'compactRejectedTruncated', empty: 'compactRejectedEmpty',
      noGain: 'compactRejectedNoGain', changed: 'compactRejectedChanged',
      request: 'compactMemoryFailed', cancelled: 'compactMemoryAborted',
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
    if (error.status === 400 || error.status === 413) {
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
    if (error.kind === 'interrupted') {
      return { message: translate('compactErrorInterrupted') }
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

/**
 * 触发非破坏性记忆整理：
 * - auto / manual 均支持超长历史全空洞扫描 + 3 路并发追赶（每块完成立即落盘并更新进度）；
 * - 命中内置免费整理接口 HTTP 401/402 时立即全局熔断，避免刷爆报错日志；
 * - 命中 HTTP 429 / 5xx / 网络波动时对免费整理请求有限退避重试（绝不重试用户自有付费模型）；
 * - 命中 HTTP 400 / 413 超长单块时自动对半拆分重试；
 * - 确认替换后，仅清理被成功块完全覆盖、且未人工编辑的停用记忆。
 * - 传入 externalSignal 时与当前发送请求的停止按钮联动，停止回复会同步中止整理。
 */
export const compactSession = async (
  sessionId: string,
  source: CompactionSource = 'manual',
  externalSignal?: AbortSignal,
  historyOverride?: Message[],
  purgeDisabled = false,
  retryOnly = false
): Promise<CompactionOutcome> => {
  if (compactionControllers.has(sessionId) || deletingSessions.has(sessionId) || get().importingHistory) {
    return { status: 'busy', succeeded: 0, failed: 0, total: 0 }
  }
  const session = get().sessionCache[sessionId]
  if (!session) {
    return { status: 'empty', succeeded: 0, failed: 0, total: 0 }
  }
  const branch = getVisibleMessages(session)
  const visible = historyOverride ?? branch
  if (
    source === 'auto' &&
    (!useSettings.getState().autoCompactEnabled ||
      session.autoCompact !== true ||
      selectCompactionTarget(visible, session.compactions, 'auto', session.compactionsUpdatedAt) ===
        null)
  ) {
    return { status: 'empty', succeeded: 0, failed: 0, total: 0 }
  }
  const initialTargets = retryOnly
    ? retryCompactionTargets(visible, session)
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
  compactionControllers.set(sessionId, controller)

  const queue: CompactionTarget[] = [...initialTargets]
  let completed = 0
  let succeeded = 0
  let failed = 0
  let total = initialTargets.length
  let circuitBroken = false
  let sourceChanged = false
  let cooldownUntil = 0
  const batchId = createId()
  const before = inspectContextStats(visible, session.compactions, session.compactionsUpdatedAt)
  let expectedSpans = session.compactions
  const unresolved = new Map<CompactionTarget, CompactionFailure['reason']>(
    initialTargets.map((target) => [target, 'cancelled'])
  )
  recordAppLog('info', 'chat.compaction', JSON.stringify({
    event: 'start', batch: batchId, source, retryOnly, total, estimatedHistory: before.estimatedProjectedTokens,
  }))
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
      let handledBySplit = false
      let chunkSucceeded = false
      let lastError: unknown = null
      let attempts = 0

      const liveSpans = purgeDisabled
        ? get().sessionCache[sessionId]?.compactions?.filter((item) => !item.disabled)
        : get().sessionCache[sessionId]?.compactions
      const livePrev = rawTarget.strippedPreviousSummaries
        ? []
        : resolveRecentPreviousSummaries(visible, liveSpans, rawTarget.startRoundNumber - 1)
      const target: CompactionTarget = { ...rawTarget, previousSummaries: livePrev }

      for (let attempt = 0; attempt <= COMPACTION_TRANSIENT_MAX_RETRIES; attempt++) {
        if (controller.signal.aborted) {
          break
        }
        const waitMs = cooldownUntil - Date.now()
        if (waitMs > 0) {
          await sleepWithSignal(waitMs, controller.signal)
          if (controller.signal.aborted) {
            break
          }
        }
        try {
          attempts += 1
          const span = await generateCompactionSpan(target, source, controller.signal, (file) =>
            readAttachmentTextForCompaction(sessionId, file)
          )
          if (
            controller.signal.aborted ||
            !get().sessionCache[sessionId] ||
            get().importingHistory
          ) {
            return
          }
          const current = getSession(sessionId)
          if (!current || !isCurrentCompactionTarget(target, getVisibleMessages(current), branch, current, expectedSpans)) {
            sourceChanged = true
            controller.abort()
            return
          }
          const replacedMessageIds = purgeDisabled
            ? new Set(target.rounds.flatMap(([user, answer]) => [user.id, answer.id])) : undefined
          updateSession(sessionId, (latest) => {
            const next = upsertCompactionSpan(latest, span, { replacedMessageIds })
            expectedSpans = next.compactions
            return next
          })
          unresolved.delete(rawTarget)
          persist(sessionId)
          recordAppLog('info', 'chat.compaction', JSON.stringify({
            event: 'accepted', batch: batchId, start: target.startRoundNumber, end: target.endRoundNumber,
            original: target.originalTokensEstimate, summary: span.summaryTokensEstimate,
            wrapped: estimateWrappedSummary(span, target), attempts,
          }))
          succeeded += 1
          chunkSucceeded = true
          break
        } catch (error) {
          if (controller.signal.aborted) {
            break
          }
          lastError = error

          // 1. 401/402 额度/鉴权失败：立刻全局熔断，只记 1 条日志，停止剩余并发请求
          const breakerStatus = isCompactionCircuitBreakerError(error)
          if (breakerStatus !== null) {
            const info = describeCompactionError(error)
            if (!errorBox.first) {
              errorBox.first = info
            }
            if (!circuitBroken) {
              circuitBroken = true
              recordAppLog('error', 'chat.compaction', JSON.stringify({
                event: 'halt', batch: batchId, status: breakerStatus,
              }))
              controller.abort()
            }
            break
          }

          // 2. 400/413 单块超窗：若可拆分则自动对半重排入队，或去掉历史前置摘要重试
          const tooLargeStatus = isCompactionChunkTooLargeError(error)
          if (tooLargeStatus !== null) {
            const parts = splitCompactionTarget(target)
            if (parts) {
              unresolved.delete(rawTarget)
              for (const part of parts) {
                unresolved.set(part, 'cancelled')
              }
              queue.unshift(parts[0], parts[1])
              total += 1
              handledBySplit = true
              updateProgress()
              break
            }
            if (!target.strippedPreviousSummaries && target.previousSummaries.length > 0) {
              const stripped = { ...target, previousSummaries: [], strippedPreviousSummaries: true }
              unresolved.delete(rawTarget)
              unresolved.set(stripped, 'cancelled')
              queue.unshift(stripped)
              handledBySplit = true
              break
            }
            break
          }

          // 3. 429 / 5xx / 网络瞬断：有限退避重试（429 同步放慢全体并发节奏）
          const transient = isCompactionTransientError(error)
          if (transient.retryable && attempt < COMPACTION_TRANSIENT_MAX_RETRIES) {
            const delay = transient.isRateLimit
              ? COMPACTION_429_COOLDOWN_MS[attempt] ?? 5000
              : COMPACTION_RETRY_DELAYS_MS[attempt] ?? 3500
            if (transient.isRateLimit) {
              cooldownUntil = Math.max(cooldownUntil, Date.now() + delay)
            }
            await sleepWithSignal(delay, controller.signal)
            continue
          }

          break
        }
      }

      if (handledBySplit) {
        return
      }
      if (!chunkSucceeded && !controller.signal.aborted && lastError !== null) {
        failed += 1
        const info = describeCompactionError(lastError)
        if (!errorBox.first) {
          errorBox.first = info
        }
        const reason = lastError instanceof CompactionRejected ? lastError.reason : 'request'
        unresolved.set(rawTarget, reason)
        recordAppLog('warn', 'chat.compaction', JSON.stringify({
          event: 'retained', batch: batchId, start: target.startRoundNumber, end: target.endRoundNumber,
          reason, status: info.status, attempts,
        }))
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
        if (!opening) {break}
        await processNextTarget(opening)
        if (succeeded > 0) {break}
      }
      const workerCount = Math.min(BATCH_COMPACT_CONCURRENCY, Math.max(1, queue.length))
      await Promise.all(Array.from({ length: workerCount }, () => runWorker()))
    }

    const userAborted = controller.signal.aborted && !circuitBroken && !sourceChanged
    const failures: CompactionFailure[] = Array.from(unresolved, ([target, reason]) => ({
      startMessageId: target.startMessageId,
      endMessageId: target.endMessageId,
      reason: reason !== 'cancelled' ? reason : sourceChanged ? 'changed' : circuitBroken ? 'request' : reason,
    }))
    const latest = getSession(sessionId)
    if (latest && !get().importingHistory && !deletingSessions.has(sessionId)) {
      const after = inspectContextStats(visible, latest.compactions, latest.compactionsUpdatedAt)
      const report = {
        id: batchId, before: before.estimatedProjectedTokens, after: after.estimatedProjectedTokens,
        total, succeeded, failures, endMessageId: visible.at(-1)?.id ?? initialTargets[0].endMessageId,
      }
      if (getVisibleMessages(latest).some((message) => message.id === report.endMessageId)) {
        updateSession(sessionId, (item) => ({ ...item, compactionReport: report }))
        persist(sessionId)
      }
      recordAppLog('info', 'chat.compaction', JSON.stringify({
        event: 'end', batch: batchId, total, succeeded, retained: failures.length,
        before: report.before, after: report.after, rawRounds: after.uncompactedCount,
        coveredRounds: after.totalRounds - after.uncompactedCount, userAborted,
      }))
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
export const startHandoffSession = (sessionId: string): boolean => {
  if (get().importingHistory) {
    return false
  }
  const session = get().sessionCache[sessionId]
  if (!session) {
    return false
  }
  const visible = getVisibleMessages(session)
  const handoffText = buildSessionHandoffText(visible, session.compactions)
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
    Boolean(session.autoCompact) === enabled ? session : { ...session, autoCompact: enabled }
  )
  persist(sessionId)
}

// 列表级操作也要更新尚未落盘的快照，否则稍后的写入重试会把停用状态撤回。
const updateAllCompactions = async (update: (session: Session) => Session | null): Promise<number> => {
  if (get().importingHistory) {
    return 0
  }
  setAutoCompactEnabled(false)
  for (const controller of compactionControllers.values()) {
    controller.abort()
  }
  sessionWrites.transformPending(update)
  set((state) => {
    let changed = false
    const nextCache = { ...state.sessionCache }
    for (const [id, session] of Object.entries(state.sessionCache)) {
      const next = update(session)
      if (next) {
        nextCache[id] = next
        changed = true
      }
    }
    return changed ? { sessionCache: nextCache } : state
  })
  const updatedIds = await db.bulkUpdateSessions(update)
  return updatedIds.length
}

/** 全局关闭所有会话的自动上下文压缩（含所有未加载进内存的历史会话） */
export const disableAllAutoCompact = () =>
  updateAllCompactions((session) => session.autoCompact ? { ...session, autoCompact: false } : null)

/** 停用历史记忆并关闭自动压缩，保留原始聊天记录及可恢复的记忆。 */
export const clearAllHistoryCompactions = () => {
  const now = Date.now()
  return updateAllCompactions((session) => {
    const next = disableAllCompactions(session, now)
    return next === session ? null : next
  })
}

export const inspectAllSessionsCompaction = () => db.inspectAllSessionsCompaction()
