/**
 * @fileoverview 多协议流式回复核心引擎：附件补传、发送前自动压缩、零延迟记忆回溯、1M 长上下文自适应降级与流式帧合并调度。
 *
 * 模块职责：
 * - 在发包前补齐缺失/跨渠道失效附件的 `serverId`（`prepareFiles`），按需执行已授权的发送前自动区块压缩（`compactSession`）与纯本地专名记忆回溯（`recallRelevantHistory`）；
 * - 适配 Anthropic / OpenAI / Gemini 三大协议构建请求消息，主动或被动在 32K 扩展模式与 1M 长上下文模式间带迟滞切换（`sessionsRequiring1M`）；
 * - 消费 SSE 流式事件，前台按 `requestAnimationFrame`（低性能设备 48ms 定时器合并、后台立即刷出）节流更新内存状态，收尾时统一落盘并刷新账户余额；
 * - 针对未吐出正文前的协议参数不兼容（Gemini/OpenAI 思考与搜索字段、OpenAI 文件块格式、图片超限、损坏历史图、失效 `file_id`）执行有界确定性降级重放。
 *
 * 调用链与依赖：
 * - 上游：`./store.ts`（`sendMessage`、`regenerateReply`、`editMessage`、`continueReply`、`retryUpload`）；
 * - 下游：`../api/client.js`（`streamMessage`）、`./attachmentDelivery.js`、`./compactionCoordinator.js`、`./compaction.js`、`./providerMessages.js`、`./reply.js`、`./requestFiles.js`、`./requestPolicy.js`、`./sessionStore.js`。
 *
 * 核心约束与计费安全边界：
 * - 计费安全铁律：一旦模型 HTTP POST 发出后发生网络断连、切后台中断或已收到任何流式内容块（`receivedContent = true`），绝不自动静默重发第二次请求，统一落为 `error` 或 `stopped` 由用户决定是否重试；
 * - 活跃渠道监听器（`watchActiveProvider`）在用户中途切换账号或 API Key 时立即 abort 当前流，且 `assertFileScope` 严禁跨渠道混用 `file_id`；
 * - 流式期间不逐帧写 IndexedDB，仅在页面隐藏（`bindChatPersistence` 触发 `streamFlushes`）或 `finally` 收尾时执行 `persist(sessionId)`，规避大对话高频写事务超时。
 */
import { resolveAnthropicRoutingMode } from '../api/anthropic.js'
import { watchActiveProvider } from '../api/providerSession.js'
import { mayAutoCompact } from './compactionConsent.js'
import { isLowPerfDevice } from '../../app/devicePerf.js'
import { showToast } from '../../components/base/toastState.js'
import { translate } from '../../i18n/index.js'
import { createId } from '../../utils/id.js'
import { refreshBalanceAfterReply } from '../api/balance.js'
import { ApiError, type ChatWireRequest, streamMessage } from '../api/client.js'
import {
  DEFAULT_GEMINI_MODEL,
  isGeminiSearchRejectedError,
  isGeminiThinkingRejectedError,
} from '../api/gemini.js'
import {
  canInlineTextFile,
  getActiveFileProviderScope,
  getActiveOpenAIBaseUrl,
  getOpenAIFileCapability,
  getOpenAISearchMode,
  isDeepSeekOfficialHost,
  isOpenAIFileBlockRejectedError,
  isOpenAIModelFileUnsupportedError,
  isOpenAISearchParamRejectedError,
  isOpenAIThinkingParamRejectedError,
  markOpenAIThinkingUnsupported,
  nextOpenAISearchFallback,
  setOpenAIFileCapability,
  setOpenAISearchMode,
  shouldIncludeOpenAIThinking,
  type OpenAIFileBlockStyle,
  type OpenAISearchMode,
} from '../api/openaiFiles.js'
import type { MessageParam } from '../api/types.js'
import { accumulateContinuationUsage } from '../api/usage.js'
import { isRetryableApiError } from '../api/errors.js'
import { describeUploadFailure } from '../attachments.js'
import { recordAppLog } from '../errorLog.js'
import {
  effectiveAutoGenerateTitle,
  getActiveSecret,
  isUsingDeepSeekAccount,
  isUsingRankAIFree,
  RANKAI_MODEL,
  useSettings,
} from '../settings.js'
import { cancelAutoTitleJob, scheduleAsyncSessionTitle } from './autoTitle.js'
import {
  get,
  getSession,
  isSessionDeleting,
  discardRolledBackSession,
  loadLocalFileBlob,
  persist,
  syncStreamKeepAlive,
  set,
  streamFlushes,
  titleRequests,
  updateReply,
  updateSession,
} from './sessionStore.js'
import {
  AttachmentDeliveryError,
  assertCurrentFileBlocks,
  assertFileScope,
  countMediaBlocks,
  resolveBadHistoryImageIds,
  sentFileIds,
} from './requestFiles.js'
import { createLatestReminder } from './latestReminder.js'
import { applyEvent, settleReply, toRequestMessages, type RequestHistoryItem } from './reply.js'
import {
  measuredInputTokens,
  estimateTextTokens,
  inspectContextStats,
  primeCompactionRuleDocCache,
  projectContextItems,
  recallRelevantHistory,
  selectCompactionTarget,
  shouldRelease1MMode,
  toCompactionMessagePair,
} from './compaction.js'
import { compactionDocumentSource } from './compactionAttachments.js'
import {
  type AssistantMessage,
  type FileAttachment,
  type ReplyBlock,
  type UserMessage,
} from './types.js'
import {
  assertNotAborted,
  buildGeminiRequestMessages,
  buildOpenAIRequestMessages,
  buildStandardAnthropicRequestMessages,
  type Request,
} from './providerMessages.js'
import { compactSession } from './compactionCoordinator.js'
import { getDraft } from './drafts.js'
import {
  MODEL,
  PROACTIVE_1M_CONTEXT_TOKENS,
  serverTools,
  is32kInputLimitError,
  MAX_SKIPPED_BAD_IMAGES,
  countRequestImages,
  parseUnsupportedImageError,
  MAX_REQUEST_IMAGES,
  parseTooManyImagesLimit,
  limitRequestImages,
  stripRejectedImages,
} from './requestPolicy.js'
import {
  isOpenAIProtocolActive,
  isGeminiProtocolActive,
  isStandardAnthropicProxyActive,
  prepareFiles,
  reuploadInvalidatedFiles,
} from './attachmentDelivery.js'

/** 所有生成请求统一携带的助手身份说明 */
const SYSTEM_PROMPT = '该助手为DeepSeek，由深度求索公司创造。'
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

/**
 * 请求并消费流：先补齐附件的 serverId，再发请求；流式增量按动画帧刷新内存，完成、失败或停止后落盘。
 * 补传失败时回复记为 upload 错误，可重试。
 * 服务端判定 file_id 失效时重新补传后重发，退避重试且次数有上限，超过则按原始报错收尾。
 * 计费安全：模型 POST 发出后若遇网络异常或切后台断连，绝不静默重发第二次，统一报错由用户主动决定是否重试。
 */
export const streamReply = async (
  sessionId: string,
  initial: AssistantMessage,
  request: Request,
  restoreDraft?: () => boolean | undefined,
  options?: { draftKey?: string | null; ephemeralSession?: boolean }
) => {
  const scope = getActiveFileProviderScope()
  let sentFiles: FileAttachment[] = []
  let pendingRepair: { localIds: Set<string>; targets: Set<string>; error: ApiError } | undefined
  const controller = new AbortController()
  const releaseProvider = watchActiveProvider(controller)
  const wantsAutoTitle = !getSession(sessionId)?.title && effectiveAutoGenerateTitle()
  if (wantsAutoTitle) {
    titleRequests.add(controller)
  }
  let inlineTitleApplied = false
  let parallelTitleStarted = false
  let lastResolvedModel = MODEL
  const questionTextForTitle =
    request.question.content.trim() ||
    request.question.files
      .map((file) => file.name.trim())
      .filter(Boolean)
      .join(', ')
  set((state) => ({ streaming: { ...state.streaming, [sessionId]: controller } }))
  syncStreamKeepAlive()
  let reply = initial
  /**
   * 续写前首段已结算的 Token 用量：仅当本次请求确实携带前缀（`request.prefix`）时作为多段累计基线，
   * 任何后续失败或空用量都不得清零；普通发送/重新生成/整轮重试绝不把旧回复用量累加进来。
   */
  const baseUsage = request.prefix ? (request.prefix.usage ?? initial.usage) : undefined
  /** 本次请求自身回报的 Token 用量，仅用于与 baseUsage 合并，避免请求未发出时把基线重复累加。 */
  let requestUsage: AssistantMessage['usage']
  let rolledBackUnsentTurn = false
  let frame = 0
  let flushTimer: ReturnType<typeof setTimeout> | null = null
  let dropExtendedFor1M = !initial.search && sessionsRequiring1M.has(sessionId)
  const rejectedImages = new Set<string>()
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
  /** 预热活跃记忆块中规则文档的原文缓存；必须早于任何上下文投影、自动压缩判定与附件补传。 */
  const warmRuleDocs = (
    history: Parameters<typeof primeCompactionRuleDocCache>[0],
    compactions: Parameters<typeof primeCompactionRuleDocCache>[1]
  ) =>
    primeCompactionRuleDocCache(
      history,
      compactions,
      (file, maxChars) =>
        compactionDocumentSource(
          file,
          () => loadLocalFileBlob(sessionId, file.id),
          controller.signal,
          maxChars
        ),
      controller.signal
    )

  try {
    let fileRetries = 0
    for (;;) {
      /** 附件补齐前出错属于上传失败，请求还没有发出 */
      let preparing = true
      let receivedContent = false
      const wire: { request?: ChatWireRequest } = {}
      let originalMessages: MessageParam[] = []
      let sentOpenAIFileBlocks = false
      let activeOpenAIFileStyle: OpenAIFileBlockStyle = 'deepseek-flat'
      let activeOpenAISearchMode: OpenAISearchMode = 'none'
      let activeOpenAIIncludeThinking = false
      let activeResolvedModel = MODEL
      try {
        // 冷启动/刷新后缓存为空时先恢复规则原文：附件补传与自动压缩判定都依赖它来排除应锚定的规则文档并计入锚定 Token。
        await warmRuleDocs(request.history, getSession(sessionId)?.compactions)
        assertNotAborted(controller.signal)
        let prepared: Request =
          cachedPrepared ??
          (await prepareFiles(
            sessionId,
            request,
            controller.signal,
            scope,
            pendingRepair?.localIds
          ))
        assertFileScope(scope)
        const firstPrepared = !cachedPrepared && !pendingRepair
        cachedPrepared = prepared
        // 附件就绪后获取本轮信息；关闭日期与环境上下文时不注入任何时间/地点提醒。
        const settingsNow = useSettings.getState()
        const latestReminder = !settingsNow.includeTimeContext
          ? undefined
          : prepared.prefix
            ? prepared.prefix.latestReminder
            : (reply.latestReminder ?? createLatestReminder(settingsNow))
        let needsReplyMetaPersist = false
        if (firstPrepared) {
          reply = { ...reply, latestReminder }
          needsReplyMetaPersist = true
        }
        const currentSession = get().sessionCache[sessionId]
        const initialCompactions = currentSession?.compactions
        const autoCompactEnabled =
          mayAutoCompact() &&
          useSettings.getState().autoCompactEnabled &&
          currentSession?.autoCompact === true &&
          !currentSession.autoCompactNeedsConsent
        let autoCompactionRan = false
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
          autoCompactionRan = true
          const outcome = await compactSession(
            sessionId,
            'auto',
            controller.signal,
            prepared.history
          )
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
        if (autoCompactionRan) {
          // 自动压缩可能新增/改写文档分类：重新预热并把新晋进入 carriedFiles 的参考附件补齐 serverId，避免发包时被静默丢弃。
          await warmRuleDocs(prepared.history, sessionCompactions)
          assertNotAborted(controller.signal)
          assertFileScope(scope)
          prepared = await prepareFiles(sessionId, prepared, controller.signal, scope)
          cachedPrepared = prepared
        }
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
        // 续写沿用前缀回复已落定的 recalledMemory.blockText 复原问题前缀，保证上下文不失忆且 Prefix Cache 字节一致（FL-07）。
        const recalledBlockText = prepared.prefix
          ? prepared.prefix.recalledMemory?.blockText
          : recalled?.blockText
        const requestQuestion: UserMessage = recalledBlockText
          ? {
              ...prepared.question,
              content: `${recalledBlockText}\n\n${prepared.question.content}`,
            }
          : prepared.question
        const requestForSend: Request = {
          ...prepared,
          question: requestQuestion,
          latestReminder,
          includeTimeContext: settingsNow.includeTimeContext,
        }
        const projectedContext = projectContextItems(
          prepared.history,
          sessionCompactions,
          prepared.question.files
        )
        sentFiles = [
          ...prepared.question.files,
          ...projectedContext.flatMap((item) =>
            item.type === 'round' ? item.user.files : (item.carriedFiles ?? [])
          ),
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
        const standardAnthropicProxyMode = isStandardAnthropicProxyActive()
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
        } else if (standardAnthropicProxyMode) {
          const built = await buildStandardAnthropicRequestMessages(
            sessionId,
            requestForSend,
            controller.signal,
            imageCap,
            sessionCompactions,
            initial.thinking ?? false
          )
          originalMessages = built.messages
          messages = stripRejectedImages(originalMessages, rejectedImages, originalMessages)
          inlineTextCount = built.inlineTextCount
        } else {
          originalMessages = toRequestMessages(
            prepared.history,
            requestQuestion,
            prepared.prefix,
            initial.thinking ?? false,
            latestReminder,
            projectedHistory,
            settingsNow.includeTimeContext
          )
          const limited = limitRequestImages(originalMessages, imageCap)
          messages = stripRejectedImages(limited, rejectedImages, originalMessages)
          assertCurrentFileBlocks(messages, prepared.question.files)
        }
        assertNotAborted(controller.signal)
        assertFileScope(scope)
        const omittedByCompaction = projectedContext.reduce(
          (total, item) => total + (item.type === 'compaction' ? (item.omittedFiles ?? 0) : 0),
          0
        )
        const omittedHistoryFiles =
          omittedByCompaction +
          Math.max(0, sentFiles.length - countMediaBlocks(messages) - inlineTextCount)
        reply = { ...reply, omittedHistoryFiles: omittedHistoryFiles || undefined }
        sentMessages = messages
        const configuredModel = useSettings.getState().apiModel.trim()
        const resolvedModel = isUsingDeepSeekAccount()
          ? MODEL
          : isUsingRankAIFree()
            ? RANKAI_MODEL
            : configuredModel || initial.model || (geminiMode ? DEFAULT_GEMINI_MODEL : MODEL)
        activeResolvedModel = resolvedModel
        lastResolvedModel = resolvedModel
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
          firstPrepared &&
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
        const activeGeminiThinking =
          geminiMode && Boolean(initial.thinking) && !geminiDisableThinking
        const settings = useSettings.getState()
        const anthropicMode =
          settings.authMode === 'api-key' && settings.apiProtocol === 'anthropic'
            ? resolveAnthropicRoutingMode(settings.apiBaseUrl, settings.authMode)
            : null
        const omitDeepSeekSystemPrompt =
          geminiMode || (anthropicMode !== null && anthropicMode !== 'deepseek_ext')
        const report = latestSession?.compactionReport
        const batchId =
          report && prepared.history.some((item) => item.id === report.endMessageId)
            ? report.id
            : undefined
        const requestContext = {
          id: createId(),
          revision: statsFor1M.revision,
          historyEstimate: statsFor1M.estimatedProjectedTokens,
          batchId,
        }
        requestUsage = undefined
        reply = { ...reply, requestContext, usage: baseUsage }
        recordAppLog(
          'info',
          'chat.request',
          JSON.stringify({
            event: 'start',
            request: requestContext.id,
            batch: batchId,
            estimatedHistory: requestContext.historyEstimate,
            currentFiles: prepared.question.files.length,
            carried: sentFiles.length + omittedByCompaction - omittedHistoryFiles,
            omittedHistoryFiles,
            expandedTokens: null,
          })
        )
        preparing = false
        if (
          wantsAutoTitle &&
          !parallelTitleStarted &&
          !isUsingDeepSeekAccount() &&
          questionTextForTitle &&
          effectiveAutoGenerateTitle() &&
          !getSession(sessionId)?.title
        ) {
          parallelTitleStarted = true
          void scheduleAsyncSessionTitle({
            sessionId,
            question: questionTextForTitle,
            model: resolvedModel,
            getSession,
            updateSession,
            persist,
            isImporting: () => get().importingHistory,
            isDeleted: isSessionDeleting,
          })
        }
        const events = streamMessage(
          getActiveSecret(),
          {
            model: resolvedModel,
            system: omitDeepSeekSystemPrompt ? '' : SYSTEM_PROMPT,
            messages,
            thinking: { type: initial.thinking ? 'enabled' : 'disabled' },
            safety_check: omitExtended ? SAFETY_CHECK_LOW : SAFETY_CHECK_HIGH,
            ...(tools.length > 0 ? { tools } : {}),
            ...(!omitExtended && titleRequests.has(controller) ? { title: { enabled: true } } : {}),
            ...(settings.maxOutputTokens ? { max_tokens: settings.maxOutputTokens } : {}),
          },
          controller.signal,
          {
            fileBlockStyle: activeOpenAIFileStyle,
            searchMode: activeOpenAISearchMode,
            includeThinking: activeOpenAIIncludeThinking,
            geminiSearch: activeGeminiSearch,
            geminiThinking: activeGeminiThinking,
            onRequest: (outgoing) => {
              // 补传没有替换任何失效引用时，在实际 POST 之前保留原错误并终止。
              if (pendingRepair && outgoing.protocol !== 'gemini') {
                const current = sentFileIds(outgoing.body.messages)
                if ([...pendingRepair.targets].every((id) => current.has(id))) {
                  throw pendingRepair.error
                }
                pendingRepair = undefined
              }
              wire.request = outgoing
            },
          }
        )
        const blockIndexes = new Map<number, number>()
        // 记录本次请求开始前已存在的正文块：续写时用于识别末尾连续文本块中属于前一段的部分（FL-54）。
        const priorTextBlocks = new Set<ReplyBlock>()
        for (const block of reply.blocks) {
          if (block.type === 'text') {
            priorTextBlocks.add(block)
          }
        }
        for await (const event of events) {
          assertNotAborted(controller.signal)
          if (
            !receivedContent &&
            (event.type === 'content_block_start' || event.type === 'content_block_delta')
          ) {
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
            (event.delta.stop_reason === 'end_turn' ||
              event.delta.stop_reason === 'max_tokens' ||
              event.delta.stop_reason === 'pause_turn' ||
              event.delta.stop_reason === 'stop_sequence') &&
            event.delta.title?.trim() &&
            titleRequests.has(controller) &&
            !controller.signal.aborted &&
            !get().importingHistory
          ) {
            const title = event.delta.title.trim()
            updateSession(sessionId, (session) => (session.title ? session : { ...session, title }))
            titleRequests.delete(controller)
            inlineTitleApplied = true
          }
          const applied = applyEvent(
            baseUsage !== undefined ? { ...reply, usage: requestUsage } : reply,
            event,
            Date.now(),
            blockIndexes,
            { priorTextBlocks }
          )
          requestUsage = applied.usage
          reply =
            baseUsage !== undefined
              ? { ...applied, usage: accumulateContinuationUsage(baseUsage, requestUsage) }
              : applied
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
        if (
          preparing ||
          error instanceof AttachmentDeliveryError ||
          (error instanceof ApiError && error.localMessage?.key === 'attachmentScopeChanged')
        ) {
          let draftRestored = false
          if (restoreDraft && !get().importingHistory) {
            const draftKey = options?.draftKey === undefined ? sessionId : options.draftKey
            const existingDraft = getDraft(draftKey)
            const draftWasEmpty =
              !existingDraft.text &&
              existingDraft.attachments.length === 0 &&
              !existingDraft.pendingPhotos?.length
            const restored = restoreDraft()
            const afterDraft = getDraft(draftKey)
            draftRestored =
              restored === true ||
              (restored === undefined &&
                draftWasEmpty &&
                (Boolean(afterDraft.text) || afterDraft.attachments.length > 0))
          }
          const failureNotice = describeUploadFailure(error)
          if (error instanceof AttachmentDeliveryError && draftRestored) {
            rolledBackUnsentTurn = true
            showToast({ ...failureNotice, type: 'error' })
            updateSession(sessionId, (session) => {
              const removedIds = new Set([request.question.id, initial.id])
              const questionNode = session.messages.find((item) => item.id === request.question.id)
              const parentId = questionNode?.parentId ?? null
              const remaining = session.messages.filter((item) => !removedIds.has(item.id))
              const fallbackChildId =
                parentId !== null
                  ? remaining.findLast((item) => item.parentId === parentId)?.id
                  : undefined
              const cleanedMessages =
                parentId !== null
                  ? remaining.map((item) =>
                      item.id === parentId && item.selectedChildId === request.question.id
                        ? { ...item, selectedChildId: fallbackChildId }
                        : item
                    )
                  : remaining
              const rootMessageId =
                session.rootMessageId === request.question.id
                  ? (cleanedMessages.findLast((item) => item.parentId === null)?.id ?? null)
                  : session.rootMessageId
              return {
                ...session,
                messages: cleanedMessages,
                ...(rootMessageId !== undefined ? { rootMessageId } : {}),
              }
            })
            if (
              options?.ephemeralSession &&
              getSession(sessionId)?.messages.length === 0
            ) {
              await discardRolledBackSession(
                sessionId,
                request.question.files.map((file) => file.id)
              )
            } else {
              // 既有会话的发送前快照已先入写队列；回滚仅改内存时刷新会复活未发送提问与 pending 占位，必须覆盖写回清理后的版本。
              persist(sessionId)
            }
            break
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
            localMessage: failureNotice,
            retryable: isRetryableApiError(error),
            ...(request.prefix ? { isContinuation: true } : {}),
          })
          break
        }
        const sent = wire.request
        if (!sent && pendingRepair && error === pendingRepair.error) {
          const { kind, message, status, localMessage } = pendingRepair.error
          reply = settleReply(reply, 'error', Date.now(), { kind, message, status, localMessage })
          break
        }
        // 以实际发送的协议字段为准，服务端仅提及未发送的参数不能触发重发。
        if (!receivedContent && sent?.protocol === 'gemini') {
          if (sent.body.generationConfig?.thinkingConfig && isGeminiThinkingRejectedError(error)) {
            geminiDisableThinking = true
            continue
          }
          if (sent.body.tools?.length && isGeminiSearchRejectedError(error)) {
            geminiDisableSearch = true
            continue
          }
        }
        // OpenAI 兼容端点拒绝搜索工具或 thinking 扩展字段时，自动切换格式或剥离降级重试，避免中断对话。
        if (!receivedContent && sent?.protocol === 'openai') {
          if (
            (sent.body.tools?.length || sent.body.web_search_options) &&
            isOpenAISearchParamRejectedError(error, activeOpenAISearchMode)
          ) {
            triedOpenAISearchModes.add(activeOpenAISearchMode)
            const nextMode = nextOpenAISearchFallback(
              activeOpenAISearchMode,
              triedOpenAISearchModes
            )
            if (nextMode === 'none') {
              setOpenAISearchMode('none', activeResolvedModel)
            }
            openAISearchModeOverride = nextMode
            continue
          }
          if (sent.body.thinking && isOpenAIThinkingParamRejectedError(error)) {
            markOpenAIThinkingUnsupported(activeResolvedModel)
            openAIDisableThinking = true
            continue
          }
        }
        // OpenAI 兼容端点拒绝 file 内容块时：先在第三方网关上自适应切换平铺/嵌套格式重试一次，
        // 仍不支持则降级为 image_url / 纯文本内联或给出明确中文引导。
        if (
          !receivedContent &&
          sent?.protocol === 'openai' &&
          sentFileIds(sent.body.messages).size > 0
        ) {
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
        const sentExtensions =
          (sent?.protocol === 'openai' && sent.body.tools?.length) ||
          (sent?.protocol === 'anthropic' &&
            sent.mode === 'deepseek_ext' &&
            (sent.body.tools?.length || ('title' in sent.body && sent.body.title?.enabled)))
        if (!receivedContent && sentExtensions && is32kInputLimitError(error)) {
          dropExtendedFor1M = true
          sessionsRequiring1M.add(sessionId)
          continue
        }
        // 若服务端返回更严格的图片数上限（如 Too many images: max N images），按上限裁剪历史旧图后自动重试。
        const reportedImageCap = !receivedContent ? parseTooManyImagesLimit(error) : null
        if (reportedImageCap !== null && reportedImageCap < imageCap) {
          if (request.question.files.filter((file) => file.isImage).length > reportedImageCap) {
            restoreDraft?.()
          } else if (countRequestImages(sentMessages, sentFiles) > reportedImageCap) {
            imageCap = reportedImageCap
            continue
          }
        }
        const badImage =
          !receivedContent && sent?.protocol === 'anthropic'
            ? parseUnsupportedImageError(error)
            : null
        if (badImage && sent?.protocol === 'anthropic') {
          const resolved = resolveBadHistoryImageIds(
            originalMessages,
            badImage.messageIndex,
            badImage.blockIndex,
            sent.body.messages
          )
          if (
            resolved.key &&
            !rejectedImages.has(resolved.key) &&
            rejectedImages.size < MAX_SKIPPED_BAD_IMAGES
          ) {
            rejectedImages.add(resolved.key)
            continue
          }
          if (resolved.isCurrentTurn) {
            restoreDraft?.()
          }
          reply = settleReply(reply, 'error', Date.now(), {
            kind: 'protocol',
            message: '',
            localMessage: {
              key: resolved.isCurrentTurn ? 'replyUnsupportedImage' : 'attachmentUnknownImage',
            },
          })
          break
        }
        // 收到内容后绝不自动重放。重试集合只包含最终消息的实际引用。
        const repair =
          fileRetries < FILE_RETRY_LIMIT && !receivedContent && sent && sent.protocol !== 'gemini'
            ? reuploadInvalidatedFiles(sessionId, sent.body.messages, sentFiles, scope, error)
            : undefined
        if (repair && error instanceof ApiError) {
          pendingRepair = { ...repair, error }
          cachedPrepared = null
          await waitForRetry(fileRetries++, controller.signal)
          if (controller.signal.aborted) {
            reply = settleReply(reply, 'stopped', Date.now())
            break
          }
          continue
        }
        // 计费安全：模型 POST 已发出后若网络中断或切后台失败，无法确认服务端是否已受理，
        // 绝不自动静默重发第二次；统一落为错误状态由用户决定是否手动重试。
        if (error instanceof ApiError) {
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
    const stillCurrent = releaseProvider()
    // 多段续写：累计各段 Token 与费用，同时保留最后一段自身的上下文输入量用于占比展示（FL-13）。
    if (baseUsage !== undefined || requestUsage !== undefined) {
      reply = { ...reply, usage: accumulateContinuationUsage(baseUsage, requestUsage) }
    }
    if (reply.requestContext) {
      recordAppLog(
        'info',
        'chat.request',
        JSON.stringify({
          event: 'end',
          request: reply.requestContext.id,
          batch: reply.requestContext.batchId,
          status: reply.status,
          measuredInput: measuredInputTokens(reply.usage) ?? null,
        })
      )
    }
    titleRequests.delete(controller)
    streamFlushes.delete(sessionId)
    cancelScheduledFlush()
    if (!rolledBackUnsentTurn) {
      updateReply(sessionId, reply)
    }
    set((state) => ({
      streaming: Object.fromEntries(
        Object.entries(state.streaming).filter(([id]) => id !== sessionId)
      ),
    }))
    syncStreamKeepAlive()
    // 已回滚并撤销的新会话不再写回空记录，避免幽灵会话与无人引用的附件原件。
    if (rolledBackUnsentTurn) {
      cancelAutoTitleJob(sessionId)
    } else {
      persist(sessionId)
    }
    if (
      stillCurrent &&
      wantsAutoTitle &&
      !parallelTitleStarted &&
      !inlineTitleApplied &&
      !rolledBackUnsentTurn &&
      reply.status === 'done' &&
      reply.stopReason !== 'refusal' &&
      !controller.signal.aborted &&
      !get().importingHistory &&
      effectiveAutoGenerateTitle() &&
      !getSession(sessionId)?.title &&
      questionTextForTitle
    ) {
      void scheduleAsyncSessionTitle({
        sessionId,
        question: questionTextForTitle,
        model: lastResolvedModel,
        getSession,
        updateSession,
        persist,
        isImporting: () => get().importingHistory,
        isDeleted: isSessionDeleting,
      })
    }
    if (stillCurrent) {
      refreshBalanceAfterReply()
    }
  }
}
