/**
 * 模块职责：OpenAI 兼容渠道能力自适应探测与缓存管理，涵盖 Files API 归属隔离（`serverIdScope`）、文件块格式协商、搜索参数降级、思考字段兼容性缓存与小体积纯文本文件内联兜底。
 * 调用链与依赖：被 `attachments.ts`、`chat/drafts.ts`、`chat/attachmentDelivery.ts`、`chat/compactionAttachments.ts` 与发送重试策略层调用；订阅 `settings.ts` 在渠道/密钥/模型变更时自动清空内存能力缓存。
 * 核心约束：
 * - `serverId` 必须通过 `isServerIdUsableForCurrentScope` 严格校验 `serverIdScope === getActiveFileProviderScope()` 且未过期；任何历史无归属标记或跨账号/跨中转站的 `file_id` 一律禁止跨渠道复用；
 * - 负向能力缓存（`unsupported` / 搜索 `none` / 思考不支持）均设有限 TTL（RankAI 域名 2 分钟，其余端点 10 分钟），防止服务端临时故障或升级后永久锁定降级态；
 * - `readInlineTextFile` 仅内联白名单扩展名、`<= 200 KiB` 且不含 NUL（`\0`）字节的真实 UTF-8 文本文件，并对文件名中的引号、尖括号与换行转义以防破坏 `<attached_file>` XML 边界。
 */
import { shortHash } from './credentialTag.js'
import {
  getActiveSecret,
  isUsingDeepSeekAccount,
  isUsingRankAIFree,
  RANKAI_BASE_URL,
  useSettings,
} from '../settings.js'
import { ApiError } from './client.js'
import { getFileErrorCode, getUploadErrorInfo } from './errors.js'
import { decodePlainTextStrict, normalizePlainTextFileForUpload } from './plainText.js'

const getFileExt = (name: string) => {
  const dot = name.lastIndexOf('.')
  return dot > 0 ? name.slice(dot + 1).toLowerCase() : ''
}

/** OpenAI 兼容网关在 `messages[].content` 中引用 `file_id` 的两种 JSON 结构风格。 */
export type OpenAIFileBlockStyle = 'deepseek-flat' | 'openai-nested'
/** 当前 OpenAI 兼容端点对 Files API 的探测状态（未知待探测 / 已确认的块风格 / 不支持）。 */
export type OpenAIFileCapability = 'unknown' | OpenAIFileBlockStyle | 'unsupported'
/** OpenAI 兼容端点启用联网搜索时的请求字段模式。 */
export type OpenAISearchMode = 'deepseek-tools' | 'openai-web-search-options' | 'none'

const DEFAULT_API_ORIGIN = 'https://api.deepseek.com'
const RANKAI_UNSUPPORTED_TTL_MS = 2 * 60 * 1000
const DEFAULT_UNSUPPORTED_TTL_MS = 10 * 60 * 1000
/** 无 Files API 端点允许直接读取并内联进用户提示词的纯文本/代码文件最大字节数（200 KiB）。 */
export const MAX_INLINE_TEXT_FILE_BYTES = 200 * 1024

const INLINE_TEXT_EXTS = new Set([
  'txt',
  'md',
  'markdown',
  'csv',
  'tsv',
  'json',
  'jsonl',
  'yaml',
  'yml',
  'xml',
  'html',
  'htm',
  'css',
  'scss',
  'less',
  'js',
  'mjs',
  'cjs',
  'jsx',
  'ts',
  'tsx',
  'py',
  'java',
  'kt',
  'kts',
  'swift',
  'c',
  'h',
  'cc',
  'cpp',
  'hpp',
  'cs',
  'go',
  'rs',
  'rb',
  'php',
  'sh',
  'bash',
  'zsh',
  'sql',
  'ini',
  'conf',
  'cfg',
  'env',
  'log',
  'toml',
  'tex',
  'vue',
  'svelte',
  'dart',
  'ets',
  'gradle',
  'properties',
  'r',
  'lua',
  'pl',
  'scala',
  'groovy',
])

type CapabilityEntry = {
  capability: OpenAIFileCapability
  expiresAt: number | null
}

const capabilityCache = new Map<string, CapabilityEntry>()
type SearchCapabilityEntry = {
  mode: OpenAISearchMode
  expiresAt: number | null
}
const searchCapabilityCache = new Map<string, SearchCapabilityEntry>()
const thinkingUnsupportedCache = new Map<string, number>()

useSettings.subscribe((state, prev) => {
  if (
    state.apiBaseUrl !== prev.apiBaseUrl ||
    state.apiKey !== prev.apiKey ||
    state.apiProtocol !== prev.apiProtocol ||
    state.authMode !== prev.authMode ||
    state.apiModel !== prev.apiModel
  ) {
    capabilityCache.clear()
    searchCapabilityCache.clear()
    thinkingUnsupportedCache.clear()
  }
})

const normalizeHost = (rawUrl: string): string => {
  const trimmed = rawUrl.trim()
  if (!trimmed) {
    return 'api.deepseek.com'
  }
  try {
    return new URL(trimmed).hostname.toLowerCase()
  } catch {
    return trimmed
      .replace(/^https?:\/\//i, '')
      .split('/')[0]
      .split(':')[0]
      .toLowerCase()
  }
}

const normalizeCacheKey = (rawUrl: string): string => {
  const trimmed = rawUrl.trim().replace(/\/+$/, '')
  if (!trimmed) {
    return DEFAULT_API_ORIGIN
  }
  try {
    const parsed = new URL(trimmed)
    const pathname = parsed.pathname
      .replace(/\/+$/, '')
      .replace(/\/(chat\/completions|files|models)$/i, '')
    return `${parsed.origin.toLowerCase()}${pathname}`
  } catch {
    return trimmed.toLowerCase()
  }
}

/** 判断给定 Base URL 是否为 DeepSeek 官方域名（`api.deepseek.com`）。 */
export const isDeepSeekOfficialHost = (rawUrl: string): boolean =>
  normalizeHost(rawUrl) === 'api.deepseek.com'

/** 判断给定 Base URL 是否为 RankAI 官方及子域名（`rankai.rankchord.com`）。 */
export const isRankAIHost = (rawUrl: string): boolean => {
  const host = normalizeHost(rawUrl)
  return host === 'rankai.rankchord.com' || host.endsWith('.rankai.rankchord.com')
}

/** 判断给定 Base URL 是否为 OpenAI 官方域名（`api.openai.com` 或其子域）。 */
export const isOpenAIOfficialHost = (rawUrl: string): boolean => {
  const host = normalizeHost(rawUrl)
  return host === 'api.openai.com' || host.endsWith('.openai.com')
}

/** 获取当前生效的 OpenAI 兼容渠道基础 URL（RankAI 免费模式固定返回 `RANKAI_BASE_URL`）。 */
export const getActiveOpenAIBaseUrl = (): string => {
  if (isUsingRankAIFree()) {
    return RANKAI_BASE_URL
  }
  return useSettings.getState().apiBaseUrl.trim() || DEFAULT_API_ORIGIN
}

/**
 * 标识当前附件上传归属的后端与账号范围（不含明文密钥），
 * 防止切换账号或第三方中转站后把旧渠道的 file_id 串发给新接口。
 */
export const getActiveFileProviderScope = (): string => {
  if (isUsingDeepSeekAccount()) {
    return `deepseek-account:${shortHash(getActiveSecret())}`
  }
  if (isUsingRankAIFree()) {
    return `rankai-free:${shortHash(String(useSettings.getState().rcUser?.id))}:${shortHash(getActiveSecret())}`
  }
  const { apiProtocol, apiBaseUrl } = useSettings.getState()
  const baseKey = normalizeCacheKey(apiBaseUrl || DEFAULT_API_ORIGIN)
  const secretHash = shortHash(getActiveSecret())
  return `api-key:${apiProtocol}:${baseKey}:${secretHash}`
}

/** 判断附件已保存的 serverId 是否归属于当前生效的渠道与账号。 */
export const isServerIdUsableForCurrentScope = (
  serverId: string | null,
  serverIdScope?: string,
  expiresAt?: number
): boolean => {
  if (!serverId?.trim() || (expiresAt !== undefined && expiresAt <= Date.now())) {
    return false
  }
  const currentScope = getActiveFileProviderScope()
  if (serverIdScope) {
    return serverIdScope === currentScope
  }
  // 无账号绑定的历史 ID 不能跨账号猜测复用，改由本地原件补传。
  return false
}

/** 读取指定 OpenAI 兼容端点的 Files API 能力状态（优先命中未过期缓存，DeepSeek/RankAI 默认 `deepseek-flat`）。 */
export const getOpenAIFileCapability = (baseUrl = getActiveOpenAIBaseUrl()): OpenAIFileCapability => {
  const key = normalizeCacheKey(baseUrl)
  const cached = capabilityCache.get(key)
  if (cached) {
    if (cached.expiresAt === null || Date.now() < cached.expiresAt) {
      return cached.capability
    }
    capabilityCache.delete(key)
  }
  if (isDeepSeekOfficialHost(baseUrl) || isRankAIHost(baseUrl)) {
    return 'deepseek-flat'
  }
  return 'unknown'
}

/** 记录指定 OpenAI 兼容端点的 Files API 能力状态（`unsupported` 自动附带过期 TTL）。 */
export const setOpenAIFileCapability = (
  capability: OpenAIFileCapability,
  baseUrl = getActiveOpenAIBaseUrl()
): void => {
  const key = normalizeCacheKey(baseUrl)
  if (capability === 'unknown') {
    capabilityCache.delete(key)
    return
  }
  const expiresAt =
    capability === 'unsupported'
      ? Date.now() + (isRankAIHost(baseUrl) ? RANKAI_UNSUPPORTED_TTL_MS : DEFAULT_UNSUPPORTED_TTL_MS)
      : null
  capabilityCache.set(key, { capability, expiresAt })
}

/** 清空指定端点或全部端点的 Files API 能力探测缓存（供用户手动点击重试上传时调用）。 */
export const clearOpenAIFileCapability = (baseUrl?: string): void => {
  if (baseUrl) {
    capabilityCache.delete(normalizeCacheKey(baseUrl))
    return
  }
  capabilityCache.clear()
}

/** 判断 POST /files 错误是否表明该端点本身未实现或不支持 OpenAI Files API */
export const isOpenAIFilesEndpointUnsupportedError = (error: unknown): boolean => {
  if (
    !(error instanceof ApiError) ||
    error.localMessage ||
    error.status === 413 ||
    getFileErrorCode(error) ||
    getUploadErrorInfo(error)
  ) {
    return false
  }
  if (error.status === 404 || error.status === 405 || error.status === 501) {
    return true
  }
  if (error.kind === 'protocol') {
    return true
  }
  if (error.status === 400 || error.status === 422) {
    return /not implemented|unsupported endpoint|unknown endpoint|no route|invalid url|purpose.*(not supported|invalid|unknown)/i.test(
      error.message
    )
  }
  return false
}

/** 判断模型明确拒绝文件解析（如 DeepSeek 官方端点仍使用不支持文件的模型名） */
export const isOpenAIModelFileUnsupportedError = (error: unknown): boolean => {
  if (!(error instanceof ApiError) || (error.status !== 400 && error.status !== 422)) {
    return false
  }
  return /model.*does not support.*(file|document|attachment)|only.*deepseek-flash.*file|deepseek-flash.*file/i.test(
    error.message
  )
}

/** 判断 /chat/completions 返回的 400/422 是因不识别 content 中的 type="file" 块格式或不支持文件块 */
export const isOpenAIFileBlockRejectedError = (error: unknown): boolean => {
  if (!(error instanceof ApiError) || (error.status !== 400 && error.status !== 422)) {
    return false
  }
  if (getFileErrorCode(error)) {
    return false
  }
  return /(unsupported|invalid|unknown|unexpected|unrecognized).*(content.*type|type.*file|file_id|block)|does not support.*(file|document|multimodal)|missing required.*file|expected.*(object|string).*file|file.*field required/i.test(
    error.message
  )
}

const modelScopeKey = (baseUrl: string, model: string): string =>
  `${normalizeCacheKey(baseUrl)}::${model.trim().toLowerCase()}`

/**
 * 解析当前 OpenAI 端点与模型开启「智能搜索」时优先使用的协议风格：
 * - DeepSeek 官方 / *.rankai.rankchord.com：默认走 DeepSeek 标的 tools（deepseek_web_search + deepseek_read_url）
 * - OpenAI 官方：默认走 web_search_options: {}
 * - 其他未知第三方网关：若模型名含 deepseek 则先探测 deepseek-tools，否则先探测 web_search_options，被 400 拒绝时自动剥离降级。
 */
export const getOpenAISearchMode = (
  model: string,
  baseUrl = getActiveOpenAIBaseUrl()
): OpenAISearchMode => {
  const key = modelScopeKey(baseUrl, model)
  const cached = searchCapabilityCache.get(key)
  if (cached) {
    if (cached.expiresAt === null || Date.now() < cached.expiresAt) {
      return cached.mode
    }
    searchCapabilityCache.delete(key)
  }
  if (isDeepSeekOfficialHost(baseUrl) || isRankAIHost(baseUrl)) {
    return 'deepseek-tools'
  }
  if (isOpenAIOfficialHost(baseUrl)) {
    return 'openai-web-search-options'
  }
  return model.trim().toLowerCase().includes('deepseek')
    ? 'deepseek-tools'
    : 'openai-web-search-options'
}

/** 缓存指定端点与模型组合实际可用的 OpenAI 搜索参数模式（`none` 带自动过期 TTL）。 */
export const setOpenAISearchMode = (
  mode: OpenAISearchMode,
  model: string,
  baseUrl = getActiveOpenAIBaseUrl()
): void => {
  const key = modelScopeKey(baseUrl, model)
  const expiresAt =
    mode === 'none'
      ? Date.now() + (isRankAIHost(baseUrl) ? RANKAI_UNSUPPORTED_TTL_MS : DEFAULT_UNSUPPORTED_TTL_MS)
      : null
  searchCapabilityCache.set(key, { mode, expiresAt })
}

/** 计算 OpenAI 搜索工具被 400 拒绝后的下一个降级候选格式 */
export const nextOpenAISearchFallback = (
  current: OpenAISearchMode,
  tried: ReadonlySet<OpenAISearchMode>,
  baseUrl = getActiveOpenAIBaseUrl()
): OpenAISearchMode => {
  if (current === 'deepseek-tools' && !tried.has('openai-web-search-options') && !isDeepSeekOfficialHost(baseUrl)) {
    return 'openai-web-search-options'
  }
  if (current === 'openai-web-search-options' && !tried.has('deepseek-tools') && !isOpenAIOfficialHost(baseUrl)) {
    return 'deepseek-tools'
  }
  return 'none'
}

/** 判断 OpenAI 端点是否应携带 DeepSeek 风格的 thinking: { type: enabled | disabled } 参数 */
export const shouldIncludeOpenAIThinking = (
  model: string,
  baseUrl = getActiveOpenAIBaseUrl()
): boolean => {
  if (!isDeepSeekOfficialHost(baseUrl) && !isRankAIHost(baseUrl)) {
    return false
  }
  const key = modelScopeKey(baseUrl, model)
  const expiresAt = thinkingUnsupportedCache.get(key)
  if (expiresAt !== undefined) {
    if (Date.now() < expiresAt) {
      return false
    }
    thinkingUnsupportedCache.delete(key)
  }
  return true
}

/** 标记指定端点与模型组合暂不支持 DeepSeek 风格 `thinking` 参数（写入带 TTL 负缓存）。 */
export const markOpenAIThinkingUnsupported = (
  model: string,
  baseUrl = getActiveOpenAIBaseUrl()
): void => {
  thinkingUnsupportedCache.set(
    modelScopeKey(baseUrl, model),
    Date.now() + (isRankAIHost(baseUrl) ? RANKAI_UNSUPPORTED_TTL_MS : DEFAULT_UNSUPPORTED_TTL_MS)
  )
}

/** 判断 400/422 错误是因服务端或当前模型不接受搜索工具/web_search_options 参数 */
export const isOpenAISearchParamRejectedError = (
  error: unknown,
  mode?: OpenAISearchMode
): boolean => {
  if (!(error instanceof ApiError) || (error.status !== 400 && error.status !== 422)) {
    return false
  }
  if (getFileErrorCode(error)) {
    return false
  }
  if (
    mode === 'none' ||
    (mode === 'deepseek-tools' && /web_search_options/i.test(error.message)) ||
    (mode === 'openai-web-search-options' &&
      !/web_search_options/i.test(error.message) &&
      /deepseek_web_search|deepseek_read_url|\btools?\b/i.test(error.message))
  ) {
    return false
  }
  return /deepseek_web_search|deepseek_read_url|web_search_options|web_search.*not supported|(?:invalid|unknown|unsupported|unrecognized|unexpected).*(?:tool|web_search)|(?:tools?|web_search_options).*(?:not supported|not allowed|not permitted|extra_forbidden|invalid|unknown)|does not support.*(?:tools?|web_search|search)|not supported.*search/i.test(
    error.message
  )
}

/** 判断 400/422 错误是因服务端或当前模型不接受 DeepSeek 风格的 thinking 字段 */
export const isOpenAIThinkingParamRejectedError = (error: unknown): boolean => {
  if (!(error instanceof ApiError) || (error.status !== 400 && error.status !== 422)) {
    return false
  }
  return /(?:unknown|unrecognized|unexpected|invalid|unsupported).*(?:parameter|field|property).*thinking|thinking.*(?:not supported|not allowed|not permitted|extra_forbidden|unknown|invalid|unsupported)|extra_forbidden.*thinking/i.test(
    error.message
  )
}

/** 判断文件是否满足纯文本内联兜底的扩展名白名单与体积上限（`0 < size <= 200 KiB`）。 */
export const canInlineTextFile = (name: string, size: number): boolean =>
  size > 0 && size <= MAX_INLINE_TEXT_FILE_BYTES && INLINE_TEXT_EXTS.has(getFileExt(name))

/** 将经严格校验的纯文本 `Blob` 归一化为用于 `/files` 重试的 UTF-8 `File`（绝不修改原件）。 */
export const normalizePlainTextForUpload = (blob: Blob, name: string): Promise<File | null> =>
  normalizePlainTextFileForUpload(blob, name, INLINE_TEXT_EXTS)

/** 读取纯文本/代码小文件用于无 Files API 端点的内联兜底；支持 UTF-8 / UTF-16 / UTF-32 / GB18030 并拦截二进制魔数与控制字符。 */
export const readInlineTextFile = async (blob: Blob, name: string): Promise<string | null> => {
  if (!canInlineTextFile(name, blob.size)) {
    return null
  }
  try {
    const bytes = new Uint8Array(await blob.arrayBuffer())
    const text = decodePlainTextStrict(bytes, true)
    if (!text) {
      return null
    }
    const safeName = name.replace(/["\r\n<>]/g, '_')
    return `<attached_file name="${safeName}">\n${text}\n</attached_file>`
  } catch {
    return null
  }
}
