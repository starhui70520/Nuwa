/**
 * 模块职责：统一 HTTP / SSE 流式网关客户端，负责 API Key 探活、Files API 上传/删除、RankAI 免费上下文压缩流与三大协议（OpenAI 兼容 / Google Gemini 原生 / Anthropic 兼容及官方直连）流式对话分发。
 * 调用链与依赖：上游被设置鉴权校验、`attachments.ts`、`compaction.ts` 及聊天回复流调度器调用；下游聚合 `anthropic.ts`、`openai.ts`、`gemini.ts`、`sse.ts`、`parseEvent.ts`、`compactionConsent.ts` 与 `providerSession.ts`。
 * 核心约束：
 * - 所有 `fetch` 强制设置 `redirect: 'error'`，拒绝跨域或网关重定向以防凭据头（`Authorization` / `x-api-key` / `x-dsh-auth-token`）泄漏给第三方源；
 * - 写操作与流式对话入口均通过 `requireActiveSecret` 核验调用方传入密钥与当前生效渠道严格一致，渠道在途变更立即抛 401 中止；
 * - OpenAI 流式请求默认携带 `stream_options.include_usage = true`，仅当旧网关在流开始前明确因该参数返回 400/422 且当前渠道未切换时自动剥离回退一次；
 * - Anthropic / OpenAI / Gemini 流必须在收到协议级显式结束帧（如 `message_stop`、`finish_reason` / `[DONE]`）后才算正常完成，连接提前 EOF 一律归类为 `ApiError('interrupted')`，严禁将半截正文伪装为完整回复；
 * - `streamRankAICompaction` 强制校验 `canSendCompaction(signal)` 用户外发授权，且固定关闭 `thinking` 并开启 `requireExplicitFinish`。
 */
import { sameActiveProvider } from './providerSession.js'
import {
  ANTHROPIC_API_BASE,
  type AnthropicRoutingMode,
  type AnthropicWireMessages,
  buildAnthropicBody,
  officialAnthropicHeaders,
  resolveAnthropicRoutingMode,
  resolveStandardAnthropicBaseUrl,
  standardAnthropicHeaders,
} from './anthropic.js'
import { canSendCompaction } from '../chat/compactionConsent.js'
import { translate, type TranslationMessage } from '../../i18n/index.js'
import { recordAppLog } from '../errorLog.js'
import {
  getActiveSecret,
  isCurrentProvider,
  type ApiProvider,
  type AuthMode,
  isUsingDeepSeekAccount,
  isUsingRankAIFree,
  RANKAI_API_KEY,
  RANKAI_BASE_URL,
  RANKAI_MODEL,
  useSettings,
} from '../settings.js'
import {
  buildGeminiRequestBody,
  DEFAULT_GEMINI_BASE_URL,
  parseGeminiStream,
  resolveGeminiModelsUrl,
  resolveGeminiStreamUrl,
} from './gemini.js'
import { buildOpenAIChatBody, parseOpenAIStream, resolveOpenAIEndpoint } from './openai.js'
import type { OpenAIFileBlockStyle, OpenAISearchMode } from './openaiFiles.js'
import { readMessageEvent } from './parseEvent.js'
import { readServerSentEvents, readStreamPayload } from './sse.js'
import type {
  ApiErrorBody,
  CreateMessageRequest,
  FileObject,
  FilePurpose,
  MessageStreamEvent,
} from './types.js'

/** 构建期 API 地址，默认 https://api.deepseek.com；本地开发支持开发服务器代理 */
export const API_ORIGIN = __API_ORIGIN__
/** Anthropic 兼容接口的前缀 */
const ANTHROPIC_BASE_URL = `${API_ORIGIN}/anthropic/v1`
/** 引用 Files API 上传的图片、调用 Anthropic 兼容 Files API 时必须携带 */
const FILES_BETA = 'files-api-2025-04-14'

export type ApiErrorKind =
  /** 非 2xx 响应 */
  | 'http'
  /** 流中返回的错误帧（如等待生成超时），随后连接关闭 */
  | 'stream'
  /** 请求没有到达服务端（断网、跨域被拦截等） */
  | 'network'
  /** 流在 message_stop 之前结束 */
  | 'interrupted'
  /** 响应不符合协议（如非 SSE 响应） */
  | 'protocol'

/** 统一接口层异常类型：封装错误分类 `kind`、HTTP 状态码、可选上游错误码 `errorCode` 及多语言结构化消息 `localMessage`。 */
export class ApiError extends Error {
  readonly localMessage?: TranslationMessage
  readonly errorCode?: string

  constructor(
    readonly kind: ApiErrorKind,
    message: string | TranslationMessage,
    readonly status?: number,
    errorCode?: string
  ) {
    super(typeof message === 'string' ? message : translate(message.key, message.params))
    this.name = 'ApiError'
    this.localMessage = typeof message === 'string' ? undefined : message
    this.errorCode = errorCode
  }
}

const isErrorBody = (value: unknown): value is ApiErrorBody =>
  typeof value === 'object' &&
  value !== null &&
  'error' in value &&
  typeof (value as ApiErrorBody).error?.message === 'string'

const readErrorResponse = async (
  response: Response,
  kind: 'http' | 'protocol' = 'http',
  fallback = response.statusText
): Promise<ApiError> => {
  const text = await response.text().catch(() => '')
  let message = text || fallback
  let errorCode: string | undefined
  try {
    const parsed: unknown = JSON.parse(text)
    const body: unknown = Array.isArray(parsed) ? parsed[0] : parsed
    if (isErrorBody(body)) {
      message = body.error.message
      const maybeCode = (body.error as { code?: unknown }).code
      if (typeof maybeCode === 'string' && maybeCode.trim()) {
        errorCode = maybeCode.trim()
      }
    }
  } catch {
    // 非 JSON 响应体直接展示原文
  }
  return new ApiError(kind, message, response.status, errorCode)
}

/** 发起带 `redirect: 'error'` 安全约束的底层 HTTP 请求，自动将网络断连与非 2xx 响应转换为 `ApiError` 并写入诊断日志。 */
export const request = async (url: string, init: RequestInit): Promise<Response> => {
  let response: Response
  try {
    response = await fetch(url, { ...init, redirect: 'error' })
  } catch (error) {
    if (init.signal?.aborted) {
      throw error
    }
    const msg = error instanceof Error ? error.message : String(error)
    recordAppLog('error', 'api.network', `${init.method || 'GET'} request failed`)
    throw new ApiError('network', msg)
  }
  if (!response.ok) {
    const apiErr = await readErrorResponse(response)
    recordAppLog('error', 'api.http', `${init.method || 'GET'} HTTP ${response.status}`)
    throw apiErr
  }
  return response
}

/** 校验传入的凭据是否仍为当前全局生效且世代未过期的活跃密钥，防止异步竞态下跨账号误发请求。 */
const requireActiveSecret = (provided: string) => {
  const state = useSettings.getState()
  const secret = getActiveSecret(state)
  if (
    !secret ||
    secret !== provided ||
    !isCurrentProvider(state)
  ) {
    throw new ApiError(
      'http',
      {
        key:
          state.authMode === 'rankai-free'
            ? 'rankAIManagedKeyUnavailable'
            : 'attachmentScopeChanged',
      },
      401
    )
  }
}

const anthropicHeaders = (
  secret: string,
  beta: boolean,
  useAccountToken = false,
  mode: AnthropicRoutingMode = 'deepseek_ext'
): Record<string, string> => ({
  ...(useAccountToken
    ? { 'x-dsh-auth-token': secret }
    : mode === 'official'
      ? officialAnthropicHeaders(secret)
      : mode === 'standard_proxy'
        ? standardAnthropicHeaders(secret)
        : { 'x-api-key': secret }),
  // Files API 和通过 file_id 引用图片时必传；纯文本聊天或内联 base64 图片无需携带。
  ...(beta ? { 'anthropic-beta': FILES_BETA } : {}),
})

/** 在完整 URL 的 `pathname` 上安全追加路径段并合并可选查询参数，绝不破坏原有 `?query`。 */
export const appendUrlPath = (
  baseUrl: string,
  suffix: string,
  query?: Record<string, string>
): string => {
  const normalizedSuffix = suffix.startsWith('/') ? suffix : `/${suffix}`
  try {
    const url = new URL(baseUrl)
    url.pathname = `${url.pathname.replace(/\/+$/, '')}${normalizedSuffix}`
    if (query) {
      for (const [key, value] of Object.entries(query)) {
        url.searchParams.set(key, value)
      }
    }
    return url.toString()
  } catch {
    const search = query ? `?${new URLSearchParams(query).toString()}` : ''
    return `${baseUrl.replace(/\/+$/, '')}${normalizedSuffix}${search}`
  }
}

/** 剥离 Base URL 末尾的 `/v1` 或 `/anthropic/v1` 等协议版本后缀，保留原始主机路径前缀与查询参数。 */
export const getBaseOrigin = (base = useSettings.getState().apiBaseUrl): string => {
  const raw = base.trim()
  if (!raw) {
    return API_ORIGIN
  }
  try {
    const url = new URL(raw)
    const stripped = url.pathname
      .replace(/\/+$/, '')
      .replace(/\/(?:v1|anthropic(?:\/v1(?:\/(?:messages|files|models))?)?)$/i, '')
    url.pathname = stripped || '/'
    return url.toString()
  } catch {
    return raw.replace(/\/+$/, '').replace(/\/(v1|anthropic(?:\/v1)?)$/i, '')
  }
}

/** 用 GET /models 校验 API Key（不产生费用）；第三方中转若未开放 /models（404/405）则放行 */
export const verifyApiKey = async (
  apiKey: string,
  signal?: AbortSignal,
  provider: ApiProvider & { authMode?: AuthMode } = useSettings.getState()
): Promise<void> => {
  const cleanKey = apiKey.trim()
  if (!/^[\x21-\x7e]+$/.test(cleanKey)) {
    throw new ApiError('protocol', { key: 'apiKeyInvalidFormat' })
  }
  const { apiProtocol, apiBaseUrl } = provider
  const trimmedBaseUrl = apiBaseUrl.trim()
  if (!trimmedBaseUrl || /[\r\n\t]/.test(trimmedBaseUrl) || trimmedBaseUrl.includes('#')) {
    throw new ApiError('protocol', { key: 'apiBaseUrlInvalid' })
  }
  let target: URL
  try {
    target = new URL(trimmedBaseUrl)
  } catch {
    throw new ApiError('protocol', { key: 'apiBaseUrlInvalid' })
  }
  if (
    !['https:', 'http:'].includes(target.protocol) ||
    !target.hostname ||
    target.username ||
    target.password ||
    target.hash
  ) {
    throw new ApiError('protocol', { key: 'apiBaseUrlInvalid' })
  }
  const anthropicMode =
    apiProtocol === 'anthropic'
      ? resolveAnthropicRoutingMode(trimmedBaseUrl, provider.authMode)
      : null
  const url =
    anthropicMode === 'official'
      ? appendUrlPath(ANTHROPIC_API_BASE, '/models')
      : anthropicMode === 'standard_proxy'
        ? appendUrlPath(resolveStandardAnthropicBaseUrl(trimmedBaseUrl), '/models')
        : apiProtocol === 'gemini'
          ? resolveGeminiModelsUrl(trimmedBaseUrl || DEFAULT_GEMINI_BASE_URL)
          : apiProtocol === 'openai'
            ? resolveOpenAIEndpoint(trimmedBaseUrl || API_ORIGIN, 'models')
            : appendUrlPath(getBaseOrigin(trimmedBaseUrl), '/models')
  const headers: Record<string, string> =
    anthropicMode === 'official'
      ? officialAnthropicHeaders(cleanKey)
      : anthropicMode === 'standard_proxy'
        ? standardAnthropicHeaders(cleanKey)
        : apiProtocol === 'gemini'
          ? { 'x-goog-api-key': cleanKey }
          : { Authorization: `Bearer ${cleanKey}` }
  try {
    await request(url, {
      method: 'GET',
      headers,
      signal,
    })
  } catch (error) {
    if (
      apiProtocol === 'gemini' &&
      error instanceof ApiError &&
      error.status === 400 &&
      /API_KEY_INVALID|API key not valid/i.test(error.message)
    ) {
      throw new ApiError('http', error.message, 401)
    }
    if (
      (apiProtocol === 'openai' ||
        apiProtocol === 'gemini' ||
        (apiProtocol === 'anthropic' && anthropicMode !== 'official')) &&
      error instanceof ApiError &&
      (error.status === 404 || error.status === 405)
    ) {
      return
    }
    throw error
  }
}

/**
 * 上传附件（有效期沿用服务端配置）：
 * - OpenAI 兼容 / RankAI 模式：POST /v1/files（Authorization: Bearer，purpose 必填且须排在 file 之前，图片传 user_data）；
 * - DeepSeek 账号 / Anthropic 兼容模式：POST /anthropic/v1/files（purpose 为 null 时不传该字段）。
 */
export const uploadFile = async (
  apiKey: string,
  file: File,
  purpose: FilePurpose | null,
  signal?: AbortSignal
): Promise<FileObject> => {
  requireActiveSecret(apiKey)
  const useRankAIFree = isUsingRankAIFree()
  const useAccount = isUsingDeepSeekAccount()
  const settingsState = useSettings.getState()
  const { apiProtocol, apiBaseUrl } = settingsState
  const useOpenAI = useRankAIFree || (!useAccount && apiProtocol === 'openai')
  const anthropicMode: AnthropicRoutingMode = useAccount
    ? 'deepseek_ext'
    : resolveAnthropicRoutingMode(apiBaseUrl, settingsState.authMode)
  const omitAnthropicPurpose =
    !useOpenAI && !useAccount && apiProtocol === 'anthropic' && anthropicMode !== 'deepseek_ext'

  const form = new FormData()
  const effectivePurpose: FilePurpose | null = useOpenAI ? (purpose ?? 'user_data') : purpose
  if (effectivePurpose && !omitAnthropicPurpose) {
    form.append('purpose', effectivePurpose)
  }
  form.append('file', file)

  if (useOpenAI) {
    const endpoint = resolveOpenAIEndpoint(
      useRankAIFree ? RANKAI_BASE_URL : apiBaseUrl || API_ORIGIN,
      'files'
    )
    const response = await request(endpoint, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${apiKey}`,
      },
      body: form,
      signal,
    })
    let data: Partial<FileObject> | null = null
    try {
      data = (await response.json()) as Partial<FileObject>
    } catch {
      throw new ApiError('protocol', 'Invalid JSON response from /files endpoint')
    }
    if (!data || typeof data.id !== 'string' || !data.id.trim()) {
      throw new ApiError('protocol', 'Missing file id in /files response')
    }
    return data as FileObject
  }

  const base = useAccount
    ? ANTHROPIC_BASE_URL
    : anthropicMode === 'official'
      ? ANTHROPIC_API_BASE
      : anthropicMode === 'standard_proxy'
        ? resolveStandardAnthropicBaseUrl(apiBaseUrl)
        : appendUrlPath(getBaseOrigin(apiBaseUrl), '/anthropic/v1')
  const response = await request(appendUrlPath(base, '/files'), {
    method: 'POST',
    headers: anthropicHeaders(apiKey, true, useAccount, anthropicMode),
    body: form,
    signal,
  })
  return (await response.json()) as FileObject
}

/** 删除已上传文件（自动按当前协议路由到 OpenAI /files、官方/标准 /v1/files 或 DeepSeek /anthropic/v1/files） */
export const deleteFile = async (apiKey: string, fileId: string): Promise<void> => {
  requireActiveSecret(apiKey)
  const useRankAIFree = isUsingRankAIFree()
  const useAccount = isUsingDeepSeekAccount()
  const settingsState = useSettings.getState()
  const { apiProtocol, apiBaseUrl } = settingsState
  const anthropicMode: AnthropicRoutingMode = useAccount
    ? 'deepseek_ext'
    : resolveAnthropicRoutingMode(apiBaseUrl, settingsState.authMode)
  if (useRankAIFree || (!useAccount && apiProtocol === 'openai')) {
    const endpoint = resolveOpenAIEndpoint(
      useRankAIFree ? RANKAI_BASE_URL : apiBaseUrl || API_ORIGIN,
      'files'
    )
    await request(appendUrlPath(endpoint, `/${encodeURIComponent(fileId)}`), {
      method: 'DELETE',
      headers: {
        Authorization: `Bearer ${apiKey}`,
      },
    })
    return
  }
  const base = useAccount
    ? ANTHROPIC_BASE_URL
    : anthropicMode === 'official'
      ? ANTHROPIC_API_BASE
      : anthropicMode === 'standard_proxy'
        ? resolveStandardAnthropicBaseUrl(apiBaseUrl)
        : appendUrlPath(getBaseOrigin(apiBaseUrl), '/anthropic/v1')
  await request(appendUrlPath(base, `/files/${encodeURIComponent(fileId)}`), {
    method: 'DELETE',
    headers: anthropicHeaders(apiKey, true, useAccount, anthropicMode),
  })
}

const hasFile = (messages: AnthropicWireMessages) =>
  messages.some(
    (message) =>
      message.role === 'user' &&
      typeof message.content !== 'string' &&
      message.content.some(
        (block) =>
          (block.type === 'image' || block.type === 'document') && block.source.type === 'file'
      )
  )

/** 只在单次聊天中观察已经转换、即将序列化的协议字段。不包含请求头。 */
export type ChatWireRequest =
  | { protocol: 'openai'; body: ReturnType<typeof buildOpenAIChatBody> }
  | { protocol: 'gemini'; body: ReturnType<typeof buildGeminiRequestBody> }
  | {
      protocol: 'anthropic'
      body: CreateMessageRequest | ReturnType<typeof buildAnthropicBody>
      official: boolean
      mode: AnthropicRoutingMode
    }

type ObserveRequest = (request: ChatWireRequest) => void

/** 发起 OpenAI 兼容协议（含 DeepSeek / RankAI）SSE 流式对话，内置 `include_usage` 兼容性单次回退与流中断检测。 */
async function* streamOpenAICompatible(
  endpoint: string,
  apiKey: string,
  body: CreateMessageRequest,
  signal: AbortSignal,
  options?: {
    includeThinking?: boolean
    requireExplicitFinish?: boolean
    onRequest?: ObserveRequest
    onInputSize?: (bytes: number) => void
    fileBlockStyle?: OpenAIFileBlockStyle
    searchMode?: OpenAISearchMode
  }
): AsyncGenerator<MessageStreamEvent> {
  const owner = useSettings.getState()
  const post = (includeUsage: boolean) => {
    const outgoing = buildOpenAIChatBody(body, {
      includeUsage,
      includeThinking: options?.includeThinking ?? false,
      fileBlockStyle: options?.fileBlockStyle ?? 'deepseek-flat',
      searchMode: options?.searchMode ?? 'none',
    })
    options?.onRequest?.({ protocol: 'openai', body: outgoing })
    const serialized = JSON.stringify(outgoing)
    options?.onInputSize?.(new TextEncoder().encode(serialized).byteLength)
    return request(endpoint, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${apiKey}`,
        'Content-Type': 'application/json',
        Accept: 'text/event-stream',
      },
      body: serialized,
      signal,
    })
  }
  // 兼容旧网关，只在明确拒绝用量参数且尚未开始流式响应时回退一次。
  const includeUsage = !options?.requireExplicitFinish
  const response = await post(includeUsage).catch((error: unknown) => {
    const current = useSettings.getState()
    if (
      !includeUsage ||
      signal.aborted ||
      !(error instanceof ApiError) ||
      (error.status !== 400 && error.status !== 422) ||
      !/stream_options|include_usage/i.test(error.message) ||
      !/unsupported|not supported|not allowed|unknown|unrecognized|unexpected|extra|不支持|未知/i.test(
        error.message
      ) ||
      !sameActiveProvider(owner, current)
    ) {
      throw error
    }
    requireActiveSecret(apiKey)
    return post(false)
  })
  const contentType = response.headers.get('Content-Type') ?? ''
  if (!response.body || !contentType.includes('text/event-stream')) {
    const protocolErr = await readErrorResponse(response, 'protocol', '')
    recordAppLog('error', 'api.stream', 'OpenAI non-SSE response')
    throw protocolErr
  }
  try {
    yield* parseOpenAIStream(
      response.body,
      signal,
      (message) => {
        recordAppLog('error', 'api.stream', 'OpenAI stream error')
        return new ApiError('stream', message)
      },
      options?.requireExplicitFinish
    )
  } catch (error) {
    if (signal.aborted || error instanceof ApiError) {
      throw error
    }
    recordAppLog('error', 'api.stream', 'OpenAI stream read failed')
    throw new ApiError('interrupted', '')
  }
}

/** 发起 Google Gemini 原生 `streamGenerateContent?alt=sse` 流式对话并转换为统一 `MessageStreamEvent` 序列。 */
async function* streamGeminiCompatible(
  endpoint: string,
  apiKey: string,
  body: CreateMessageRequest,
  signal: AbortSignal,
  options?: {
    enableThinking?: boolean
    enableSearch?: boolean
    onRequest?: ObserveRequest
  }
): AsyncGenerator<MessageStreamEvent> {
  const outgoing = buildGeminiRequestBody(body, {
    enableThinking: options?.enableThinking ?? false,
    enableSearch: options?.enableSearch ?? false,
  })
  options?.onRequest?.({ protocol: 'gemini', body: outgoing })
  const response = await request(endpoint, {
    method: 'POST',
    headers: {
      'x-goog-api-key': apiKey,
      'Content-Type': 'application/json',
      Accept: 'text/event-stream',
    },
    body: JSON.stringify(outgoing),
    signal,
  })
  const contentType = response.headers.get('Content-Type') ?? ''
  if (!response.body || !contentType.includes('text/event-stream')) {
    const protocolErr = await readErrorResponse(response, 'protocol', '')
    recordAppLog('error', 'api.stream', 'Gemini non-SSE response')
    throw protocolErr
  }
  try {
    yield* parseGeminiStream(response.body, signal, (message) => {
      recordAppLog('error', 'api.stream', 'Gemini stream error')
      return new ApiError('stream', message)
    })
  } catch (error) {
    if (signal.aborted || error instanceof ApiError) {
      throw error
    }
    recordAppLog('error', 'api.stream', 'Gemini stream read failed')
    throw new ApiError('interrupted', '')
  }
}

/**
 * 所有上下文压缩请求统一走内置 RankAI 免费接口（关闭深度思考），不消耗用户自有额度。
 */
export async function* streamRankAICompaction(
  body: CreateMessageRequest,
  signal: AbortSignal,
  onInputSize?: (bytes: number) => void
): AsyncGenerator<MessageStreamEvent> {
  if (!canSendCompaction(signal)) {
    throw new ApiError('http', { key: 'platformCompactionNotice' }, 403)
  }
  const endpoint = resolveOpenAIEndpoint(RANKAI_BASE_URL, 'chat/completions')
  yield* streamOpenAICompatible(
    endpoint,
    RANKAI_API_KEY,
    {
      ...body,
      model: RANKAI_MODEL,
      thinking: { type: 'disabled' },
    },
    signal,
    { includeThinking: true, searchMode: 'none', requireExplicitFinish: true, onInputSize }
  )
}

/**
 * 发送流式对话请求，支持 RankAI 免费额度、OpenAI 兼容协议、Google Gemini 原生协议与 Anthropic 兼容协议。
 */
export async function* streamMessage(
  apiKey: string,
  body: CreateMessageRequest,
  signal: AbortSignal,
  options?: {
    fileBlockStyle?: OpenAIFileBlockStyle
    searchMode?: OpenAISearchMode
    includeThinking?: boolean
    geminiSearch?: boolean
    geminiThinking?: boolean
    onRequest?: ObserveRequest
  }
): AsyncGenerator<MessageStreamEvent> {
  requireActiveSecret(apiKey)
  const useRankAIFree = isUsingRankAIFree()
  if (useRankAIFree) {
    const endpoint = resolveOpenAIEndpoint(RANKAI_BASE_URL, 'chat/completions')
    yield* streamOpenAICompatible(endpoint, apiKey, { ...body, model: body.model || RANKAI_MODEL }, signal, {
      onRequest: options?.onRequest,
      includeThinking: options?.includeThinking ?? true,
      fileBlockStyle: options?.fileBlockStyle ?? 'deepseek-flat',
      searchMode: options?.searchMode ?? 'none',
    })
    return
  }

  const useAccount = isUsingDeepSeekAccount()
  const settingsState = useSettings.getState()
  const { apiProtocol, apiBaseUrl } = settingsState
  if (!useAccount && apiProtocol === 'gemini') {
    const endpoint = resolveGeminiStreamUrl(apiBaseUrl || DEFAULT_GEMINI_BASE_URL, body.model)
    yield* streamGeminiCompatible(endpoint, apiKey, body, signal, {
      onRequest: options?.onRequest,
      enableThinking: options?.geminiThinking ?? body.thinking?.type === 'enabled',
      enableSearch: options?.geminiSearch ?? false,
    })
    return
  }
  if (!useAccount && apiProtocol === 'openai') {
    const endpoint = resolveOpenAIEndpoint(apiBaseUrl || API_ORIGIN, 'chat/completions')
    const defaultThinking =
      endpoint.toLowerCase().includes('rankai.rankchord.com') ||
      endpoint.toLowerCase().includes('api.deepseek.com')
    yield* streamOpenAICompatible(endpoint, apiKey, body, signal, {
      onRequest: options?.onRequest,
      includeThinking: options?.includeThinking ?? defaultThinking,
      fileBlockStyle: options?.fileBlockStyle ?? 'deepseek-flat',
      searchMode: options?.searchMode ?? 'none',
    })
    return
  }

  const anthropicMode: AnthropicRoutingMode = useAccount
    ? 'deepseek_ext'
    : resolveAnthropicRoutingMode(apiBaseUrl, settingsState.authMode)
  const official = anthropicMode === 'official'
  const useStandardBody = anthropicMode === 'official' || anthropicMode === 'standard_proxy'
  const anthropicUrl = official
    ? appendUrlPath(ANTHROPIC_API_BASE, '/messages')
    : useAccount
      ? appendUrlPath(ANTHROPIC_BASE_URL, '/messages')
      : anthropicMode === 'standard_proxy'
        ? appendUrlPath(resolveStandardAnthropicBaseUrl(apiBaseUrl), '/messages')
        : appendUrlPath(getBaseOrigin(apiBaseUrl), '/anthropic/v1/messages')
  const outgoing = useStandardBody ? buildAnthropicBody(body) : { ...body, stream: true }
  options?.onRequest?.({ protocol: 'anthropic', body: outgoing, official, mode: anthropicMode })
  const response = await request(anthropicUrl, {
    method: 'POST',
    headers: {
      ...anthropicHeaders(apiKey, hasFile(outgoing.messages), useAccount, anthropicMode),
      'Content-Type': 'application/json',
      Accept: 'text/event-stream',
    },
    body: JSON.stringify(outgoing),
    signal,
  })
  const contentType = response.headers.get('Content-Type') ?? ''
  if (!response.body || !contentType.includes('text/event-stream')) {
    const protocolErr = await readErrorResponse(response, 'protocol', '')
    recordAppLog('error', 'api.stream', 'Anthropic non-SSE response')
    throw protocolErr
  }
  let stopped = false
  try {
    for await (const frame of readServerSentEvents(response.body, signal, () => stopped)) {
      const payload = readStreamPayload(frame, (message) => {
        recordAppLog('error', 'api.stream', 'Anthropic stream error')
        return new ApiError('stream', message)
      })
      if (stopped) {
        continue
      }
      const event = readMessageEvent(payload)
      if (!event) {
        continue
      }
      if (event.type === 'message_stop') {
        stopped = true
      } else {
        yield event
      }
    }
    if (stopped) {
      yield { type: 'message_stop' }
      return
    }
  } catch (error) {
    if (signal.aborted || error instanceof ApiError) {
      throw error
    }
    recordAppLog('error', 'api.stream', 'Anthropic stream read failed')
    throw new ApiError('interrupted', '')
  }
  recordAppLog('error', 'api.stream', 'Anthropic stream interrupted before message_stop')
  // 服务端没有提供错误内容时保持为空，由展示层映射为统一中断提示。
  throw new ApiError('interrupted', '')
}
