/**
 * 模块职责：发送对话请求前的会话附件 `serverId` 准备、历史附件逆序按需补传、压缩块保活附件关联与服务端 `file_id` 失效后的精准解绑重传协调。
 * 调用链与依赖：上游被聊天回复发送主流程调用；下游协同 `attachments.ts`、`api/openaiFiles.ts`、`chat/sessionStore.ts`、`chat/requestFiles.ts`、`chat/compaction.ts` 与 `chat/requestPolicy.ts`。
 * 核心约束：
 * - 任何阶段前后均调用 `assertFileScope(scope)` 与 `assertNotAborted(signal)`，同时对比 `historyEpoch` 防止历史导入/清空期间把旧 `serverId` 写回新库；
 * - 本轮提问（`request.question.files`）附件并行补齐且必须全部成功（或满足 OpenAI 内联兜底条件），否则阻断发送；但用户点击停止生成时仅脱离等待（`Promise.race([uploads, aborted])`），后台上传完成后仍将 `serverId` 写回会话供下次重试直接复用；
 * - 历史轮次与压缩块携带附件（`carriedFiles`）在扣除本轮图片数后受 `MAX_REQUEST_IMAGES` 预算限制，按从新到旧逆序串行补传：普通单文件缺失静默跳过，但遇到 HTTP 401/402 账号级错误立即短路抛出，防止几十张历史图片连续空打 402；
 * - `reuploadInvalidatedFiles` 仅解绑本次实际发送且归属当前 `scope` 的失效 `file_id`，绝不误伤未选中分支或其他账号的文件绑定。
 */
import { resolveAnthropicRoutingMode } from '../api/anthropic.js'
import { ApiError } from '../api/client.js'
import { MAX_GEMINI_INLINE_FILE_BYTES } from '../api/gemini.js'
import {
  canInlineTextFile,
  getActiveFileProviderScope,
  getOpenAIFileCapability,
  isOpenAIFilesEndpointUnsupportedError,
  isServerIdUsableForCurrentScope,
  setOpenAIFileCapability,
} from '../api/openaiFiles.js'
import {
  cancelUpload,
  fileSizeError,
  normalizeImageForUpload,
  uploadAttachment,
  useUploads,
} from '../attachments.js'
import {
  getActiveSecret,
  isUsingDeepSeekAccount,
  isUsingRankAIFree,
  useSettings,
} from '../settings.js'
import {
  deletingSessions,
  get,
  getSession,
  historyEpoch,
  persist,
  loadLocalFileBlob,
  updateSession,
} from './sessionStore.js'
import {
  AttachmentDeliveryError,
  assertFileScope,
  invalidatedFileIds,
  type FileMessages,
} from './requestFiles.js'
import { getContextRounds } from './reply.js'
import { projectContextItems } from './compaction.js'
import { type FileAttachment, type Message } from './types.js'
import { assertNotAborted, type Request } from './providerMessages.js'
import { MAX_REQUEST_IMAGES } from './requestPolicy.js'

/** 把补传得到的 serverId 与归属渠道写回会话里所有引用同一附件的消息（编辑、重新生成会共用附件） */
const saveServerIds = (sessionId: string, serverIds: Map<string, string>, scope: string) => {
  if (
    serverIds.size === 0 ||
    scope !== getActiveFileProviderScope() ||
    deletingSessions.has(sessionId)
  ) {
    return
  }
  const bindFile = (file: FileAttachment): FileAttachment => {
    const id = serverIds.get(file.id)
    if (!id) {
      return file
    }
    const task = useUploads.getState().tasks[file.id]
    const expiresAt =
      task?.status === 'done' && task.serverId === id && task.serverIdScope === scope
        ? task.expiresAt
        : undefined
    if (
      file.serverId === id &&
      file.serverIdScope === scope &&
      (expiresAt === undefined || expiresAt === file.expiresAt)
    ) {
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

/** 判断当前请求是否走 OpenAI 兼容协议（RankAI 免费模式或自定义 OpenAI 兼容 API Key 模式）。 */
export const isOpenAIProtocolActive = () =>
  isUsingRankAIFree() ||
  (!isUsingDeepSeekAccount() && useSettings.getState().apiProtocol === 'openai')

/** 判断当前请求是否走 Google Gemini 原生协议。 */
export const isGeminiProtocolActive = () =>
  !isUsingRankAIFree() &&
  !isUsingDeepSeekAccount() &&
  useSettings.getState().apiProtocol === 'gemini'

/** 判断当前请求是否走第三方标准 Anthropic 代理（不注入 `/anthropic`，优先使用标准内联 Base64 投递多模态）。 */
export const isStandardAnthropicProxyActive = () => {
  if (isUsingRankAIFree() || isUsingDeepSeekAccount()) {
    return false
  }
  const state = useSettings.getState()
  return (
    state.apiProtocol === 'anthropic' &&
    resolveAnthropicRoutingMode(state.apiBaseUrl, state.authMode) === 'standard_proxy'
  )
}

const canStandardAnthropicInlineFile = (file: FileAttachment): boolean =>
  file.isImage ||
  file.mimeType === 'application/pdf' ||
  /\.pdf$/i.test(file.name) ||
  canInlineTextFile(file.name, file.size)

/**
 * 判断本页轮的标准 Anthropic 附件是否能在单次 Base64/文本内联预算内全部送达。
 * 图片按实际归一化后的字节估算；任一 PDF/图片超剩余预算或缺失原件即返回 false，转由 Files API 上传。
 */
const standardAnthropicFilesFitInline = async (
  sessionId: string,
  files: FileAttachment[],
  signal: AbortSignal
): Promise<boolean> => {
  let remainingBytes = MAX_GEMINI_INLINE_FILE_BYTES
  for (const file of files) {
    assertNotAborted(signal)
    const isPdf = !file.isImage && (file.mimeType === 'application/pdf' || /\.pdf$/i.test(file.name))
    if (!file.isImage && !isPdf) {
      if (canInlineTextFile(file.name, file.size)) {
        continue
      }
      return false
    }
    let size = file.size
    if (file.isImage) {
      const blob = await loadLocalFileBlob(sessionId, file.id)
      if (!blob || blob.size <= 0) {
        return false
      }
      size = (await normalizeImageForUpload(blob, file.name)).size
    }
    if (size <= 0 || size > remainingBytes) {
      return false
    }
    remainingBytes -= size
  }
  return true
}

/**
 * 附件的服务端 id：归属当前渠道且已有直接用；正在上传的等待同一任务；否则读取本地原件补传。
 * 本地也没有原件（例如旧归档中只有元数据的文档）时返回 null，该附件只展示、不进入请求。
 */
const ensureServerId = async (
  sessionId: string,
  apiKey: string,
  file: FileAttachment,
  currentScope: string
): Promise<string | null> => {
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
    ...request,
    history: request.history.map(pick),
    question: pick(request.question),
  }
}

/**
 * 发送前补齐附件的 serverId。
 * - 本轮提问的附件并行补齐，任一失败则整体失败，已成功的照常写回，重试时复用成功结果；
 * - 历史轮次（仅进入上下文的）中没有 serverId 的附件，多为导入的图片：从最新的消息往前逐张补传，
 *   失败静默跳过，该附件不进入本次请求，下次发送时再试。
 */
export const prepareFiles = async (
  sessionId: string,
  request: Request,
  signal: AbortSignal,
  scope: string,
  retryIds?: ReadonlySet<string>
) => {
  assertFileScope(scope)
  const epoch = historyEpoch
  // 服务端判定 file_id 失效时会清掉会话里的 serverId，先用最新消息替换请求快照，
  // 否则快照里仍是旧 id，补传会直接复用它。
  request = refreshRequest(sessionId, request)
  // 旧归档有时只带文件名。查询原件的 Blob 元数据，不展开内容，也不把未知大小视作小文档。
  const missingSize = (file: FileAttachment) =>
    !file.isImage && !(Number.isFinite(file.size) && file.size > 0)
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
            ? {
                ...item,
                files: item.files.map((file) =>
                  missingSize(file) && sizes.has(file.id)
                    ? { ...file, size: sizes.get(file.id) ?? file.size }
                    : file
                ),
              }
            : item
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
  const standardAnthropicProxy = isStandardAnthropicProxyActive()
  if (
    standardAnthropicProxy &&
    !retryIds?.size &&
    request.question.files.every(canStandardAnthropicInlineFile) &&
    await standardAnthropicFilesFitInline(sessionId, request.question.files, signal)
  ) {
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

  // OpenAI 未知第三方端点：图片保持走通用 base64 image_url，仅文档按需探测 /files；
  // 标准第三方 Anthropic 代理：图片、PDF 与可内联文本直走标准 base64 / 文本内联，仅其余二进制文档按需尝试 /v1/files。
  const questionFilesToUpload = openAIActive
    ? request.question.files.filter((file) =>
        openAICap === 'unknown' ? !file.isImage || retryIds?.has(file.id) : true
      )
    : standardAnthropicProxy
      ? request.question.files.filter(
          (file) => !canInlineTextFile(file.name, file.size) || Boolean(retryIds?.has(file.id))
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
  if (
    !retryIds &&
    openAIActive &&
    getOpenAIFileCapability() !== 'deepseek-flat' &&
    getOpenAIFileCapability() !== 'openai-nested'
  ) {
    return serverIds.size > 0 ? refreshRequest(sessionId, request) : request
  }

  const pending = new Map<string, FileAttachment>()
  let imageBudget = Math.max(
    0,
    MAX_REQUEST_IMAGES - request.question.files.filter((file) => file.isImage).length
  )
  const projected = projectContextItems(
    request.history,
    getSession(sessionId)?.compactions,
    request.question.files
  )
  for (const item of projected.toReversed()) {
    const files = item.type === 'round' ? item.user.files : (item.carriedFiles ?? [])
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
  return serverIds.size > 0 ? refreshRequest(sessionId, request) : request
}

/**
 * 当服务端返回 `file_id` 失效（过期/不存在）时，精准清除本次实际发送且匹配失效目标的会话附件绑定以便自动触发重传自愈。
 */
export const reuploadInvalidatedFiles = (
  sessionId: string,
  messages: FileMessages,
  sentFiles: FileAttachment[],
  scope: string,
  error: unknown
): { localIds: Set<string>; targets: Set<string> } | undefined => {
  if (scope !== getActiveFileProviderScope()) {
    return
  }
  const targets = invalidatedFileIds(messages, error)
  const affected = new Set(
    sentFiles.filter(
      (file) => file.serverIdScope === scope && file.serverId && targets.has(file.serverId)
    )
  )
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
  return { localIds, targets }
}
