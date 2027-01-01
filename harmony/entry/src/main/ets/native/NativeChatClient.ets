/**
 * 模块职责：HarmonyOS 原生多协议大模型流式对话 HTTP 客户端（`NativeChatClient`），统一封装 OpenAI Chat Completions、DeepSeek 账号/兼容 Anthropic Messages、Anthropic 官方 Claude `/v1/messages` 及 Google Gemini `streamGenerateContent` 四种流式协议的请求序列化、能力协商缓存、图像裁剪与错误语义归类。
 * 调用链与依赖：
 * - 上游：由 `pages/NativeChat.ets`（主对话流、标题生成、历史摘要压缩）与 `NativeCharacterVision.ets`（AI 识图建卡）调用；
 * - 下游：依赖 `@kit.NetworkKit`（`http.requestInStream`）、`./NativeStreamLifecycle`（SSE 帧生命周期状态机）、`./NativeReplyStream`、`./NativeAnthropicApi`、`./NativeApiCredential`、`./NativeWireImages`、`./NativeReadLinks` 与 `./NativeReplyPrefill`。
 * 核心约束：
 * 1. 单客户端单在途流互斥：每次 `send()` 启动前自动 `cancel()` 上一任流式请求并递增 `operation` 代数；在 `onClose` 中确保 `request.destroy()` 释放底层 socket；
 * 2. 凭据脱敏与传输边界：带密钥或账号令牌的远程请求强制 HTTPS 且 `maxRedirects: 0`；无密钥局域网 OpenAI 请求强制 `usingProxy: false` 直连；构造 `NativeModelError` 时必须调用 `redactCredentials` 将错误文本中的 `apiKey`/`accountToken` 掩码为 `••••` 并截断至 240 字符；
 * 3. 协议自适应降级缓存：按端点与模型缓存 OpenAI 文件块风格（`deepseek-flat` / `openai-nested` / `unsupported`）、联网搜索工具形态及 `thinking` 字段支持度（RankAI 负缓存 TTL 2 分钟，其余端点 10 分钟）；当第三方 OpenAI 网关在未吐字前拒绝 `stream_options.include_usage`（HTTP 400/422）时自动透明重试无 `stream_options` 请求；
 * 4. 请求图片硬上限：`limitNativeRequestImages` 从最新用户消息向前倒序保留最多 `600` 张图片，被裁掉全部图片的空文本消息自动补占位符 `'[图片]'` 保持轮次合法。
 */
import { normalizedNativeOutputTokens } from './NativeOutputTokens';
import { NativeFileOrigin, NativeRejectedImage, NativeWireImages } from './NativeWireImages';
import {
  buildNativeClaudeRequest, NativeAnthropicMode, NativeClaudeRequest, resolveNativeAnthropicEndpoint,
  resolveNativeAnthropicMode, setOfficialAnthropicHeaders,
} from './NativeAnthropicApi';
import { url } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { http } from '@kit.NetworkKit';
import { allowsKeylessNativeApi } from './NativeApiCredential';
import { NativeReadLink } from './NativeReadLinks';
import { nativeReplyPrefillBlocks, NativePrefillBlock } from './NativeReplyPrefill';
import type { NativeModelErrorKind, NativeReplyOutcome, ReplyDeltaCallback } from './NativeReplyStream';
import { NativeStreamLifecycle } from './NativeStreamLifecycle';
import type { NativeStreamFailure, NativeStreamObserver } from './NativeStreamLifecycle';

export type { NativeModelErrorKind, NativeReplyOutcome };

/** OpenAI 兼容协议中引用已上传文件 ID 的两种 JSON 结构风格（DeepSeek 扁平 `file_id` vs OpenAI 嵌套 `file.file_id`）。 */
export type NativeOpenAIFileBlockStyle = 'deepseek-flat' | 'openai-nested';
/** 端点对 OpenAI 文件内容块的支持能力状态。 */
export type NativeOpenAIFileCapability = 'unknown' | NativeOpenAIFileBlockStyle | 'unsupported';
/** OpenAI 兼容协议下的联网搜索参数注入方式。 */
export type NativeOpenAISearchMode = 'deepseek-tools' | 'openai-web-search-options' | 'none';

/** 单条消息关联的已上传文件、内联 DataURL 图片或内联纯文本附件引用。 */
export interface NativeChatFileRef {
  serverId: string;
  isImage: boolean;
  dataUrl?: string;
  inlineText?: string;
  name?: string;
}

/** 发送至 `NativeChatClient` 的协议无关标准化历史/当前消息结构。 */
export interface NativeChatMessage {
  role: string;
  content: string;
  files?: NativeChatFileRef[];
  /** 与 `files` 下标一一对应的内部来源追踪元数据，仅用于定位被服务端拒绝的图片，绝不序列化进请求体。 */
  fileOrigins?: NativeFileOrigin[];
  readLinks?: NativeReadLink[];
  prefillBlocks?: NativePrefillBlock[];
}

/** 续写（Continue / Prefill）场景下附加在消息末尾的助手前缀文本、思考链与签名块。 */
export interface NativeReplyPrefill {
  text: string;
  reasoning: string;
  thinkingSignature: string;
  blocks?: NativePrefillBlock[];
}

/** Google Gemini 官方默认 API 根地址。 */
export const DEFAULT_GEMINI_BASE_URL: string = 'https://generativelanguage.googleapis.com';
/** Google Gemini 默认模型名称。 */
export const DEFAULT_GEMINI_MODEL: string = 'gemini-flash-latest';

/** 单次模型对话流式请求的完整路由、鉴权、系统提示词与扩展功能开关配置。 */
export interface NativeChatConfig {
  baseUrl: string;
  apiKey: string;
  model: string;
  /** Omitted protocol preserves the original OpenAI-compatible transport. */
  protocol?: 'openai' | 'anthropic' | 'gemini';
  /** OAuth token for the official DeepSeek App account endpoint; never used as an API key. */
  accountToken?: string;
  /** 渠道身份。`deepseek-account` / `rankai-free` 即使地址异常也按 DeepSeek 扩展网关处理。 */
  authMode?: string;
  system?: string;
  thinking?: boolean;
  search?: boolean;
  /** An external search already ran, or a role chat has not enabled network tools. */
  suppressNativeTools?: boolean;
  prefill?: NativeReplyPrefill;
  omitExtended?: boolean;
  /** A sponsored operation can require a single attempt even on compatibility errors. */
  allowUsageFallback?: boolean;
  requestTitle?: boolean;
  openAIFileBlockStyle?: NativeOpenAIFileBlockStyle;
  openAISearchMode?: NativeOpenAISearchMode;
  openAIIncludeThinking?: boolean;
  geminiIncludeThinking?: boolean;
  geminiEnableSearch?: boolean;
  maxOutputTokens?: number;
}

interface OpenAIImageUrl {
  url: string;
}

interface OpenAIFileRefNested {
  file_id: string;
}

interface OpenAIContentPart {
  type: 'text' | 'image_url' | 'file';
  text?: string;
  image_url?: OpenAIImageUrl;
  file_id?: string;
  file?: OpenAIFileRefNested;
}

interface OpenAIChatMessage {
  role: string;
  content: string | OpenAIContentPart[];
}

interface OpenAIThinkingOption {
  type: 'enabled' | 'disabled';
}

interface OpenAIWebSearchOptions {
}

interface OpenAIStreamOptions {
  include_usage: boolean;
}

interface ChatRequestBody {
  stream_options?: OpenAIStreamOptions;
  model: string;
  messages: OpenAIChatMessage[];
  stream: boolean;
  max_tokens?: number;
  /** DeepSeek 兼容网关的 Chat Prefix Completion 开关：仅当末尾为续写助手前缀时置 true。 */
  prefix?: boolean;
  thinking?: OpenAIThinkingOption;
  tools?: AnthropicTool[];
  web_search_options?: OpenAIWebSearchOptions;
}

interface GeminiInlineData {
  mimeType: string;
  data: string;
}

interface GeminiPart {
  text?: string;
  thought?: boolean;
  inlineData?: GeminiInlineData;
}

interface GeminiContent {
  role?: 'user' | 'model';
  parts?: GeminiPart[];
}

interface GeminiThinkingConfig {
  includeThoughts: boolean;
}

interface GeminiGenerationConfig {
  thinkingConfig?: GeminiThinkingConfig;
  maxOutputTokens?: number;
}

interface GeminiGoogleSearchTool {
}

interface GeminiTool {
  google_search: GeminiGoogleSearchTool;
}

interface GeminiRequestBody {
  contents: GeminiContent[];
  systemInstruction?: GeminiContent;
  generationConfig?: GeminiGenerationConfig;
  tools?: GeminiTool[];
}

interface AnthropicThinking {
  type: 'enabled' | 'disabled';
}

interface AnthropicSafetyCheck {
  level: 'high' | 'low';
}

interface AnthropicTool {
  type: 'deepseek_read_url' | 'deepseek_web_search';
  name: 'deepseek_read_url' | 'deepseek_web_search';
}

interface AnthropicFileSource {
  type: 'file' | 'base64';
  file_id?: string;
  media_type?: string;
  data?: string;
}

interface AnthropicContentBlock {
  type: 'text' | 'image' | 'document' | 'thinking';
  thinking?: string;
  signature?: string;
  source?: AnthropicFileSource;
  text?: string;
}

interface AnthropicReadLinkInput {
  action: 'read_link';
  url: string;
}

interface AnthropicReadLinkCall {
  type: 'server_tool_use';
  id: string;
  name: 'deepseek_read_url';
  input: AnthropicReadLinkInput;
  kind: 'read_link';
}

interface AnthropicReadLinkDocumentSource {
  type: 'text';
  media_type: 'text/plain';
  data: string;
}

interface AnthropicReadLinkDocument {
  type: 'document';
  source: AnthropicReadLinkDocumentSource;
  title: string | null;
}

interface AnthropicReadLinkContent {
  type: 'web_fetch_result';
  url: string;
  content: AnthropicReadLinkDocument;
  published_at: string | null;
}

interface AnthropicReadLinkResult {
  type: 'web_fetch_tool_result';
  tool_use_id: string;
  kind: 'read_link';
  content: AnthropicReadLinkContent;
  signature: string;
}

type AnthropicBlock = AnthropicContentBlock | AnthropicReadLinkCall | AnthropicReadLinkResult;

interface AnthropicChatMessage {
  role: string;
  content: string | AnthropicBlock[];
}

interface AnthropicRequestBody {
  model: string;
  system: string;
  messages: AnthropicChatMessage[];
  stream: boolean;
  max_tokens?: number;
  thinking: AnthropicThinking;
  safety_check: AnthropicSafetyCheck;
  tools?: AnthropicTool[];
  title?: AnthropicTitle;
}

interface AnthropicTitle {
  enabled: boolean;
}

export const DEEPSEEK_ACCOUNT_ORIGIN: string = 'https://api.deepseek.com';
const DEFAULT_DEEPSEEK_SYSTEM: string = '该助手为DeepSeek，由深度求索公司创造。';
/**
 * 续写（Continue / Prefill）在模型协议要求“末尾必须是用户轮次”时追加的合成用户指令：
 * 标准 Anthropic 思考模式禁止 assistant prefill 结尾，OpenAI 兼容端点与 Gemini 也需要明确的续写引导轮。
 */
export const NATIVE_CONTINUATION_PROMPT: string =
  'Continue seamlessly from the exact point where your previous response stopped. Do not repeat any text already written, and do not add any preamble.';
const RANKAI_UNSUPPORTED_TTL_MS: number = 2 * 60 * 1000;
const DEFAULT_UNSUPPORTED_TTL_MS: number = 10 * 60 * 1000;

interface CachedFileCapability {
  capability: NativeOpenAIFileCapability;
  expiresAt: number;
}

interface CachedSearchMode {
  mode: NativeOpenAISearchMode;
  expiresAt: number;
}

const openAIFileCapCache: Map<string, CachedFileCapability> = new Map<string, CachedFileCapability>();
const openAISearchModeCache: Map<string, CachedSearchMode> = new Map<string, CachedSearchMode>();
const openAIThinkingUnsupportedCache: Map<string, number> = new Map<string, number>();

function normalizeHostName(rawUrl: string): string {
  const trimmed = rawUrl.trim();
  if (!trimmed) {
    return 'api.deepseek.com';
  }
  try {
    return url.URL.parseURL(trimmed).hostname.toLowerCase();
  } catch {
    return trimmed.replace(/^https?:\/\//i, '').split('/')[0].split(':')[0].toLowerCase();
  }
}

function normalizeEndpointCacheKey(rawUrl: string): string {
  const trimmed = rawUrl.trim().replace(/\/+$/, '');
  if (!trimmed) {
    return DEEPSEEK_ACCOUNT_ORIGIN;
  }
  try {
    const parsed = url.URL.parseURL(trimmed);
    const path = parsed.pathname.replace(/\/+$/, '').replace(/\/(?:chat\/completions|files|models)$/i, '');
    return `${parsed.origin.toLowerCase()}${path}`;
  } catch {
    return trimmed.toLowerCase();
  }
}

/** 判断目标 URL 主机是否为 DeepSeek 官方 `api.deepseek.com`。 */
export function isDeepSeekOfficialNativeHost(rawUrl: string): boolean {
  return normalizeHostName(rawUrl) === 'api.deepseek.com';
}

/** 判断目标 URL 主机是否为 RankAI 官方或其子域名。 */
export function isRankAINativeHost(rawUrl: string): boolean {
  const host = normalizeHostName(rawUrl);
  return host === 'rankai.rankchord.com' || host.endsWith('.rankai.rankchord.com');
}

/** 判断目标 URL 主机是否为 OpenAI 官方 `api.openai.com` 或 `.openai.com`。 */
export function isOpenAIOfficialNativeHost(rawUrl: string): boolean {
  const host = normalizeHostName(rawUrl);
  return host === 'api.openai.com' || host.endsWith('.openai.com');
}

/**
 * 判断 OpenAI 兼容端点是否支持 DeepSeek 系 `prefix: true` 前缀补全。
 * 仅 DeepSeek 官方与 RankAI 扩展网关声明支持该扩展字段；其余第三方 OpenAI 兼容端点不得上送该字段，
 * 应改用追加合成 `user` 续写轮次，避免被严格网关以未知参数拒绝。
 */
export function supportsNativeOpenAIPrefixCompletion(baseUrl: string): boolean {
  return isDeepSeekOfficialNativeHost(baseUrl) || isRankAINativeHost(baseUrl);
}

/** 查询指定 Base URL 缓存的 OpenAI 文件内容块能力（DeepSeek/RankAI 默认 `deepseek-flat`，其余未探测端点返回 `unknown`）。 */
export function getNativeOpenAIFileCapability(baseUrl: string): NativeOpenAIFileCapability {
  const key = normalizeEndpointCacheKey(baseUrl);
  const cached = openAIFileCapCache.get(key);
  if (cached) {
    if (cached.expiresAt === 0 || Date.now() < cached.expiresAt) {
      return cached.capability;
    }
    openAIFileCapCache.delete(key);
  }
  if (isDeepSeekOfficialNativeHost(baseUrl) || isRankAINativeHost(baseUrl)) {
    return 'deepseek-flat';
  }
  return 'unknown';
}

/** 更新指定端点的 OpenAI 文件内容块支持能力缓存（`unsupported` 带过期时间以允许服务端后续恢复）。 */
export function setNativeOpenAIFileCapability(baseUrl: string, capability: NativeOpenAIFileCapability): void {
  const key = normalizeEndpointCacheKey(baseUrl);
  if (capability === 'unknown') {
    openAIFileCapCache.delete(key);
    return;
  }
  const expiresAt = capability === 'unsupported'
    ? Date.now() + (isRankAINativeHost(baseUrl) ? RANKAI_UNSUPPORTED_TTL_MS : DEFAULT_UNSUPPORTED_TTL_MS)
    : 0;
  openAIFileCapCache.set(key, { capability, expiresAt });
}

/** 清除单个端点或全局的 OpenAI 文件能力探测缓存。 */
export function clearNativeOpenAIFileCapability(baseUrl?: string): void {
  if (baseUrl) {
    openAIFileCapCache.delete(normalizeEndpointCacheKey(baseUrl));
    return;
  }
  openAIFileCapCache.clear();
}

function modelCacheKey(baseUrl: string, model: string): string {
  return `${normalizeEndpointCacheKey(baseUrl)}::${model.trim().toLowerCase()}`;
}

/** 查询指定端点与模型当前应采用的 OpenAI 联网搜索参数模式。 */
export function getNativeOpenAISearchMode(baseUrl: string, model: string): NativeOpenAISearchMode {
  const key = modelCacheKey(baseUrl, model);
  const cached = openAISearchModeCache.get(key);
  if (cached) {
    if (cached.expiresAt === 0 || Date.now() < cached.expiresAt) {
      return cached.mode;
    }
    openAISearchModeCache.delete(key);
  }
  if (isDeepSeekOfficialNativeHost(baseUrl) || isRankAINativeHost(baseUrl)) {
    return 'deepseek-tools';
  }
  if (isOpenAIOfficialNativeHost(baseUrl)) {
    return 'openai-web-search-options';
  }
  return model.trim().toLowerCase().includes('deepseek') ? 'deepseek-tools' : 'openai-web-search-options';
}

/** 写入指定端点与模型的 OpenAI 联网搜索模式缓存（降级为 `none` 时附带 TTL）。 */
export function setNativeOpenAISearchMode(baseUrl: string, model: string, mode: NativeOpenAISearchMode): void {
  const key = modelCacheKey(baseUrl, model);
  const expiresAt = mode === 'none'
    ? Date.now() + (isRankAINativeHost(baseUrl) ? RANKAI_UNSUPPORTED_TTL_MS : DEFAULT_UNSUPPORTED_TTL_MS)
    : 0;
  openAISearchModeCache.set(key, { mode, expiresAt });
}

/** 当服务端报 schema 错误拒绝当前联网搜索参数时，计算下一个尚未尝试的兼容回退模式。 */
export function nextNativeOpenAISearchFallback(current: NativeOpenAISearchMode, tried: Set<NativeOpenAISearchMode>,
  baseUrl: string): NativeOpenAISearchMode {
  if (current === 'deepseek-tools' && !tried.has('openai-web-search-options') && !isDeepSeekOfficialNativeHost(baseUrl)) {
    return 'openai-web-search-options';
  }
  if (current === 'openai-web-search-options' && !tried.has('deepseek-tools') && !isOpenAIOfficialNativeHost(baseUrl)) {
    return 'deepseek-tools';
  }
  return 'none';
}

/** 判断在 OpenAI 协议请求体中是否应附带 DeepSeek 扩展的 `thinking: { type }` 字段。 */
export function shouldIncludeNativeOpenAIThinking(baseUrl: string, model: string): boolean {
  if (!isDeepSeekOfficialNativeHost(baseUrl) && !isRankAINativeHost(baseUrl)) {
    return false;
  }
  const key = modelCacheKey(baseUrl, model);
  const exp = openAIThinkingUnsupportedCache.get(key);
  if (exp !== undefined) {
    if (Date.now() < exp) {
      return false;
    }
    openAIThinkingUnsupportedCache.delete(key);
  }
  return true;
}

/** 标记该端点与模型在 TTL 窗口内不支持 OpenAI `thinking` 顶层扩展字段。 */
export function markNativeOpenAIThinkingUnsupported(baseUrl: string, model: string): void {
  const exp = Date.now() + (isRankAINativeHost(baseUrl) ? RANKAI_UNSUPPORTED_TTL_MS : DEFAULT_UNSUPPORTED_TTL_MS);
  openAIThinkingUnsupportedCache.set(modelCacheKey(baseUrl, model), exp);
}

/** 单次模型对话上下文最多携带的图片总数上限。 */
export const MAX_NATIVE_REQUEST_IMAGES: number = 600;

/**
 * 从最近一轮用户消息向前倒序统计并裁剪超限历史图片，保留非图片附件与并行 `fileOrigins` 对齐；未超限时零拷贝原样返回。
 */
export function limitNativeRequestImages(messages: NativeChatMessage[],
  maxImages: number = MAX_NATIVE_REQUEST_IMAGES): NativeChatMessage[] {
  let remaining = Math.max(0, maxImages);
  let changed = false;
  const result: NativeChatMessage[] = new Array<NativeChatMessage>(messages.length);
  for (let i = messages.length - 1; i >= 0; i--) {
    const message = messages[i];
    if (message.role !== 'user' || !message.files || message.files.length === 0) {
      result[i] = message;
      continue;
    }
    const kept: NativeChatFileRef[] = [];
    const origins: NativeFileOrigin[] = [];
    const sources = message.fileOrigins?.length === message.files.length ? message.fileOrigins : undefined;
    let droppedInMessage = false;
    for (let j = message.files.length - 1; j >= 0; j--) {
      const file = message.files[j];
      if (file.isImage) {
        if (remaining > 0) {
          remaining -= 1;
          kept.push(file);
          if (sources) origins.push(sources[j]);
        } else {
          droppedInMessage = true;
          changed = true;
        }
      } else {
        kept.push(file);
        if (sources) origins.push(sources[j]);
      }
    }
    if (!droppedInMessage) {
      result[i] = message;
    } else {
      kept.reverse();
      const content = message.content || (kept.length === 0 ? '[图片]' : '');
      result[i] = {
        role: message.role,
        content: content,
        files: kept,
        fileOrigins: sources ? origins.reverse() : undefined,
        readLinks: message.readLinks,
        prefillBlocks: message.prefillBlocks,
      };
    }
  }
  return changed ? result : messages;
}

/**
 * 经过凭据脱敏与服务端错误文本特征识别的结构化模型调用异常：
 * 自动归类上下文超长、失效 `file_id`、被拒单图索引、图片数量上限以及搜索/思考/文件块 schema 不兼容标记，驱动上层自动降级重试。
 */
export class NativeModelError extends Error {
  readonly kind: NativeModelErrorKind;
  readonly status: number;
  readonly receivedContent: boolean;
  readonly inputLimit: boolean;
  readonly invalidFile: boolean;
  readonly fileIds: string[];
  readonly rejectedImage?: NativeRejectedImage;
  readonly receivedEvent: boolean;
  readonly notSent: boolean;
  readonly replayUnsafe: boolean;
  readonly maxImagesLimit: number;
  readonly sentImageCount: number;
  readonly searchParamRejected: boolean;
  readonly geminiSearchQuotaRejected: boolean;
  readonly thinkingParamRejected: boolean;
  readonly fileBlockRejected: boolean;
  readonly modelFileUnsupported: boolean;

  constructor(message: string, status: number, receivedContent: boolean, apiKey: string, accountToken: string,
    kind: NativeModelErrorKind = status === 0 ? 'network' : 'http',
    wire?: NativeWireImages, receivedEvent: boolean = false, notSent: boolean = false, replayUnsafe: boolean = false) {
    super(redactCredentials(message, apiKey, accountToken));
    this.kind = kind;
    this.status = status;
    this.receivedContent = receivedContent;
    this.inputLimit = /user input too long.*exceeds max 32768 tokens/i.test(message);
    this.invalidFile = (status === 400 || status === 422) && /file_ids? do(?:es)? not exist or (?:are|is) not created under your account|file data not found for file_id|(?:\.source)?\.?file_id[:\s]+invalid file_id|invalid file_id/i.test(message);
    this.fileIds = this.invalidFile ? Array.from(new Set(message.match(/file-(?:api|rk)-[\w-]+|\bfile-[a-zA-Z0-9_-]{12,}\b/g) ?? [])) : [];
    this.receivedEvent = receivedEvent;
    this.notSent = notSent;
    this.replayUnsafe = replayUnsafe;
    this.rejectedImage = kind === 'http' ? wire?.rejection(message, status) : undefined;
    const tooMany = /Too many images:\s*max\s+(\d+)\s+images/i.exec(message);
    const parsedMax = tooMany ? Number.parseInt(tooMany[1], 10) : -1;
    this.sentImageCount = wire?.imageCount() ?? 0;
    this.maxImagesLimit = Number.isFinite(parsedMax) && parsedMax > 0 ? parsedMax : -1;
    const isClientSchemaErr = status === 400 || status === 422;
    this.searchParamRejected = isClientSchemaErr && !this.invalidFile &&
      /deepseek_web_search|deepseek_read_url|web_search_options|google_search|googleSearch|search grounding|grounding is not supported|Tool use with function calling is unsupported|web_search.*not supported|(?:invalid|unknown|unsupported|unrecognized|unexpected).*(?:tool|web_search)|(?:tools?|web_search_options).*(?:not supported|not allowed|not permitted|extra_forbidden|invalid|unknown)|does not support.*(?:tools?|web_search|search)|not supported.*search/i.test(message);
    this.geminiSearchQuotaRejected = status === 429 && /exceeded your current quota|RESOURCE_EXHAUSTED/i.test(message);
    this.thinkingParamRejected = isClientSchemaErr &&
      /(?:unknown|unrecognized|unexpected|invalid|unsupported).*(?:parameter|field|property).*thinking|thinking.*(?:not supported|not allowed|not permitted|extra_forbidden|unknown|invalid|unsupported)|extra_forbidden.*thinking|thinkingConfig|thinking_config|includeThoughts|include_thoughts|thought summaries|Thinking is not supported/i.test(message);
    this.modelFileUnsupported = isClientSchemaErr &&
      /model.*does not support.*(?:file|document|attachment)|only.*deepseek-flash.*file|deepseek-flash.*file/i.test(message);
    this.fileBlockRejected = isClientSchemaErr && !this.invalidFile &&
      /(?:unsupported|invalid|unknown|unexpected|unrecognized).*(?:content.*type|type.*file|file_id|block)|does not support.*(?:file|document|multimodal)|missing required.*file|expected.*(?:object|string).*file|file.*field required/i.test(message);
  }
}

function hasPrefillContent(prefill: NativeReplyPrefill, thinking: boolean): boolean {
  return !!prefill.text.trim() || (thinking && !!prefill.reasoning.trim());
}

/**
 * 判断当前配置是否走标准第三方 Anthropic 兼容代理（非 DeepSeek/RankAI 扩展网关、非官方直连）：
 * 该路径优先把图片/PDF/纯文本作为 `/v1/messages` 标准内联内容发送，而不强制依赖 `/v1/files`。
 */
export function isStandardNativeAnthropicProxy(config: NativeChatConfig): boolean {
  if (config.accountToken?.trim() || config.protocol !== 'anthropic') return false;
  return resolveNativeAnthropicMode(config.baseUrl, config.accountToken, config.authMode) === 'standard_proxy';
}

function anthropicPrefillContent(prefill: NativeReplyPrefill, thinking: boolean): AnthropicContentBlock[] {
  const content: AnthropicContentBlock[] = [];
  if (prefill.blocks === undefined) {
    if (!hasPrefillContent(prefill, thinking)) return content;
    if (thinking && prefill.reasoning.trim()) {
      content.push({ type: 'thinking', thinking: prefill.reasoning, signature: prefill.thinkingSignature });
    }
    if (prefill.text) content.push({ type: 'text', text: prefill.text });
    return content;
  }

  let text: AnthropicContentBlock | undefined;
  for (const block of prefill.blocks) {
    if (block.type === 'thinking' && !block.text.trim()) continue;
    if (block.type === 'text') {
      if (text) {
        text.text = (text.text ?? '') + block.text;
      } else {
        const previous = content[content.length - 1];
        text = { type: 'text', text: (previous?.type === 'text' ? '\n\n' : '') + block.text };
        content.push(text);
      }
    } else {
      text = undefined;
      if (thinking && block.type === 'thinking') {
        content.push({ type: 'thinking', thinking: block.text, signature: block.signature ?? '' });
      }
    }
  }
  const hasContent = content.some((block: AnthropicContentBlock): boolean =>
    !!block.text?.trim() || !!block.thinking?.trim());
  return hasContent ? content.filter((block: AnthropicContentBlock): boolean => block.type !== 'text' || block.text !== '') : [];
}

interface StandardAnthropicPrefill {
  signedBlocks: AnthropicContentBlock[];
  fallbackText: string;
}

/**
 * 构造标准 Anthropic 续写前缀：只有全部非空 thinking 块都带有真实非空 signature 且 thinking 已开启时，
 * 才按标准 assistant content blocks 发送 `thinking + signature + text`；否则安全回退为纯文本前缀并关闭 thinking。
 */
function standardAnthropicPrefill(prefill: NativeReplyPrefill | undefined,
  thinkingRequested: boolean): StandardAnthropicPrefill {
  const result: StandardAnthropicPrefill = { signedBlocks: [], fallbackText: '' };
  if (!prefill) return result;
  const blocks: NativePrefillBlock[] = prefill.blocks ??
    nativeReplyPrefillBlocks(prefill.text, prefill.reasoning, prefill.thinkingSignature);
  const thinkingBlocks: AnthropicContentBlock[] = [];
  const textParts: string[] = [];
  const fallbackThinkingParts: string[] = [];
  let compatible = true;
  let hadNonEmptyThinking = false;
  for (const block of blocks) {
    if (block.type === 'thinking') {
      if (!block.text.trim()) continue;
      hadNonEmptyThinking = true;
      fallbackThinkingParts.push(block.text.trim());
      const signature = typeof block.signature === 'string' ? block.signature : '';
      if (!signature.trim()) {
        compatible = false;
        continue;
      }
      thinkingBlocks.push({ type: 'thinking', thinking: block.text, signature: signature });
    } else if (block.type === 'text') {
      if (block.text !== '') textParts.push(block.text);
    } else {
      compatible = false;
    }
  }
  if (thinkingRequested && compatible && hadNonEmptyThinking && thinkingBlocks.length > 0) {
    result.signedBlocks = thinkingBlocks.slice();
    const text = textParts.join('');
    if (text) result.signedBlocks.push({ type: 'text', text: text });
    return result;
  }
  let fallback = textParts.join('');
  if (!fallback && blocks.length === 0) fallback = prefill.text;
  if (!fallback && fallbackThinkingParts.length > 0) {
    fallback = '<thinking>\n' + fallbackThinkingParts.join('\n\n') + '\n</thinking>';
  }
  if (!fallback && prefill.blocks === undefined) fallback = prefill.text;
  result.fallbackText = fallback;
  return result;
}

/**
 * 判断 DeepSeek 账号或 DeepSeek 扩展网关是否需开启扩展模式（高安全级别、`deepseek_read_url`/`deepseek_web_search` 工具与自动标题）。
 * 官方直连与标准代理不注入这些私有字段。
 */
export function usesExtendedNativeRequest(config: NativeChatConfig, messages: NativeChatMessage[]): boolean {
  if (config.omitExtended) return false;
  const anthropicMode = resolveNativeAnthropicMode(config.baseUrl, config.accountToken, config.authMode);
  if (!config.accountToken && (config.protocol !== 'anthropic' || anthropicMode !== 'deepseek_ext')) {
    return false;
  }
  const prompt = messages[messages.length - 1];
  return !(prompt?.files?.some((file: NativeChatFileRef): boolean => !file.isImage) &&
    !config.search && !/https?:\/\//i.test(prompt.content));
}

/** 将错误文本中可能回显的 `apiKey` 与 `accountToken` 替换为掩码并限制最大长度，防止敏感凭据写入 UI 或反馈日志。 */
function redactCredentials(message: string, apiKey: string, accountToken: string): string {
  let safeMessage = message;
  if (apiKey) {
    safeMessage = safeMessage.split(apiKey).join('••••');
  }
  if (accountToken) {
    safeMessage = safeMessage.split(accountToken).join('••••');
  }
  return safeMessage.slice(0, 240);
}

/** 校验并规范化 Google Gemini SSE 流式生成端点 URL（强制 HTTPS，默认版本 `/v1beta`，拼接 `:streamGenerateContent?alt=sse`）。 */
function resolveGeminiStreamEndpoint(baseUrl: string, model: string): string {
  let endpoint: url.URL;
  try {
    endpoint = url.URL.parseURL(baseUrl.trim());
  } catch {
    throw new Error('请输入有效的服务器地址');
  }
  if ((endpoint.protocol !== 'https:' && endpoint.protocol !== 'http:') ||
    !endpoint.hostname || endpoint.username || endpoint.password || endpoint.hash) {
    throw new Error('请输入不含账号、密码或片段的 HTTP 或 HTTPS 地址');
  }
  if (endpoint.protocol !== 'https:') {
    throw new Error('Google Gemini 服务地址必须使用 HTTPS');
  }
  let geminiBase = endpoint.pathname
    .replace(/\/+$/, '')
    .replace(/\/models\/[^/]+:(?:streamGenerateContent|generateContent)$/i, '')
    .replace(/\/models$/i, '')
    .replace(/\/+$/, '');
  if (!/\/v1(?:beta|alpha)?$/i.test(geminiBase)) {
    geminiBase = `${geminiBase}/v1beta`;
  }
  const cleanModel = model.trim().replace(/^models\//i, '');
  endpoint.pathname = `${geminiBase}/models/${encodeURIComponent(cleanModel)}:streamGenerateContent`;
  const href = endpoint.href;
  return `${href}${href.includes('?') ? '&' : '?'}alt=sse`;
}

function parseDataUrlInlineData(dataUrl: string): GeminiInlineData | null {
  const match = /^data:([^;,]+);base64,(.+)$/i.exec(dataUrl.trim());
  if (!match || !match[1] || !match[2]) {
    return null;
  }
  return { mimeType: match[1].trim(), data: match[2].trim() };
}

/**
 * 对齐底层协议序列化器的真实发送能力，校验单个 `NativeChatFileRef` 在当前渠道协议下是否具备可发送的 `serverId`、`dataUrl` 或 `inlineText`。
 */
export function canSendNativeFileRef(config: NativeChatConfig, file: NativeChatFileRef): boolean {
  const hasServerId = !!file.serverId?.trim();
  const hasInlineData = !!file.dataUrl && parseDataUrlInlineData(file.dataUrl) !== null;
  if (config.accountToken || config.protocol === 'anthropic') {
    if (hasServerId) return true;
    const standardAnthropic = !config.accountToken && config.protocol === 'anthropic' &&
      resolveNativeAnthropicMode(config.baseUrl, config.accountToken, config.authMode) !== 'deepseek_ext';
    if (standardAnthropic) return hasInlineData || !!file.inlineText?.trim();
    return file.isImage && hasInlineData;
  }
  if (config.protocol === 'gemini') {
    return file.dataUrl ? hasInlineData : !!file.inlineText?.trim();
  }
  return hasServerId || (file.isImage ? hasInlineData : !!file.inlineText?.trim());
}

function appendGeminiContent(contents: GeminiContent[], role: 'user' | 'model', parts: GeminiPart[]): void {
  if (!parts.length) {
    return;
  }
  const last = contents.length > 0 ? contents[contents.length - 1] : undefined;
  if (last && last.role === role && last.parts) {
    for (const part of parts) {
      last.parts.push(part);
    }
    return;
  }
  contents.push({ role: role, parts: parts.slice() });
}

/** 校验并规范化 OpenAI Chat Completions 端点 URL（携带密钥时强制 HTTPS，自动补齐 `/v1/chat/completions` 或 `/chat/completions`）。 */
function resolveChatEndpoint(baseUrl: string, authenticated: boolean): string {
  let endpoint: url.URL;
  try {
    endpoint = url.URL.parseURL(baseUrl.trim());
  } catch {
    throw new Error('请输入有效的服务器地址');
  }
  if ((endpoint.protocol !== 'https:' && endpoint.protocol !== 'http:') ||
    !endpoint.hostname || endpoint.username || endpoint.password || endpoint.hash) {
    throw new Error('请输入不含账号、密码或片段的 HTTP 或 HTTPS 地址');
  }
  if (authenticated && endpoint.protocol !== 'https:') {
    throw new Error('使用 API 密钥时，服务器地址必须使用 HTTPS');
  }
  const path = endpoint.pathname.replace(/\/+$/, '');
  if (!path.endsWith('/chat/completions')) {
    endpoint.pathname = `${path || '/v1'}/chat/completions`;
  } else {
    endpoint.pathname = path;
  }
  return endpoint.href;
}

interface AssistantTextRange {
  start: number;
  end: number;
}

function historicalAssistantRanges(message: NativeChatMessage): AssistantTextRange[] | undefined {
  if (!message.prefillBlocks) return undefined;
  const ranges: AssistantTextRange[] = [];
  let offset = 0;
  let range: AssistantTextRange | undefined;
  for (const block of message.prefillBlocks) {
    if (block.type !== 'text') {
      range = undefined;
      continue;
    }
    if (!message.content.startsWith(block.text, offset)) return undefined;
    if (!range) {
      range = { start: offset, end: offset };
      ranges.push(range);
    }
    offset += block.text.length;
    range.end = offset;
  }
  return offset === message.content.length ? ranges : undefined;
}

function appendHistoricalText(blocks: AnthropicBlock[], text: string): void {
  const previous = blocks[blocks.length - 1];
  blocks.push({ type: 'text', text: (previous?.type === 'text' ? '\n\n' : '') + text });
}

function appendReadLink(blocks: AnthropicBlock[], link: NativeReadLink): void {
  const call: AnthropicReadLinkCall = {
    type: 'server_tool_use', id: link.id, name: 'deepseek_read_url', kind: 'read_link',
    input: { action: 'read_link', url: link.url },
  };
  const result: AnthropicReadLinkResult = {
    type: 'web_fetch_tool_result', tool_use_id: link.id, kind: 'read_link', signature: link.signature,
    content: {
      type: 'web_fetch_result', url: link.url, published_at: null,
      content: { type: 'document', title: link.title, source: { type: 'text', media_type: 'text/plain', data: '' } },
    },
  };
  blocks.push(call, result);
}

/** 将历史助手消息中的文本区间与 `deepseek_read_url` 网页阅读工具调用/结果记录按偏移还原为 Anthropic 内容块序列。 */
function historicalAssistantBlocks(message: NativeChatMessage, links: NativeReadLink[]): AnthropicBlock[] | undefined {
  const ordered = historicalAssistantRanges(message);
  if (!ordered && !links.length) return undefined;
  const ranges: AssistantTextRange[] = ordered ?? [{ start: 0, end: message.content.length }];
  const blocks: AnthropicBlock[] = [];
  let nextLink = 0;
  for (const range of ranges) {
    let start = range.start;
    while (nextLink < links.length && links[nextLink].offset <= range.end) {
      const link = links[nextLink++];
      if (link.offset > start) appendHistoricalText(blocks, message.content.slice(start, link.offset));
      appendReadLink(blocks, link);
      start = link.offset;
    }
    if (start < range.end || range.start === range.end) {
      appendHistoricalText(blocks, message.content.slice(start, range.end));
    }
  }
  while (nextLink < links.length) appendReadLink(blocks, links[nextLink++]);
  return blocks.filter((block: AnthropicBlock): boolean => block.type !== 'text' || block.text !== '');
}

function openAIAssistantText(blocks: AnthropicBlock[]): string {
  const text: string[] = [];
  for (const block of blocks) {
    if (block.type === 'text' && block.text !== undefined) text.push(block.text);
  }
  return text.join('\n');
}

/** 将单条标准化 `NativeChatMessage` 序列化为 Anthropic `messages` 元素，并向 `NativeWireImages` 登记在线图片位置。 */
function anthropicMessage(message: NativeChatMessage, wire: NativeWireImages,
  allowInlineAttachments: boolean = false): AnthropicChatMessage {
  if (message.role === 'assistant') {
    return { role: 'assistant', content: historicalAssistantBlocks(message, message.readLinks ?? []) ?? message.content };
  }
  if (!message.files?.length || message.role !== 'user') {
    return { role: message.role, content: message.content };
  }
  const blocks: AnthropicContentBlock[] = [];
  const inlineTexts: string[] = [];
  for (let i = 0; i < message.files.length; i++) {
    const file = message.files[i];
    const origin = message.fileOrigins?.length === message.files.length ? message.fileOrigins[i] : undefined;
    if (!file.serverId && file.dataUrl) {
      const inlineData = parseDataUrlInlineData(file.dataUrl);
      if (inlineData) {
        if (file.isImage) {
          blocks.push({
            type: 'image',
            source: { type: 'base64', media_type: inlineData.mimeType, data: inlineData.data },
          });
          wire.register(blocks[blocks.length - 1], origin);
          continue;
        }
        if (allowInlineAttachments && inlineData.mimeType.trim().toLowerCase() === 'application/pdf') {
          blocks.push({
            type: 'document',
            source: { type: 'base64', media_type: 'application/pdf', data: inlineData.data },
          });
          continue;
        }
      }
    }
    if (file.serverId) {
      blocks.push({
        type: file.isImage ? 'image' : 'document',
        source: { type: 'file', file_id: file.serverId },
      });
      if (file.isImage) wire.register(blocks[blocks.length - 1], origin);
    } else if (allowInlineAttachments && !file.isImage && file.inlineText) {
      inlineTexts.push(file.inlineText);
    }
  }
  const combinedText = inlineTexts.length > 0
    ? (message.content ? `${inlineTexts.join('\n\n')}\n\n${message.content}` : inlineTexts.join('\n\n'))
    : message.content;
  if (combinedText) {
    blocks.push({ type: 'text', text: combinedText });
  }
  return { role: message.role, content: blocks.length > 0 ? blocks : combinedText };
}

/**
 * 多协议流式大模型对话客户端：管理活跃 SSE 连接生命周期、OpenAI `include_usage` 兼容性回退以及增量文本/事件/标题回调分发。
 */
export class NativeChatClient {
  private operation: number = 0;
  private active?: NativeStreamLifecycle;

  /** 递增操作代数并立即中止当前在途的 SSE 流式 HTTP 请求。 */
  cancel(): void {
    this.operation++;
    this.active?.cancel();
  }

  /**
   * 发起单轮流式模型请求；若第三方 OpenAI 兼容网关因不支持 `stream_options.include_usage` 在吐字前返回 400/422，自动剥离该字段透明重试一次。
   */
  async send(config: NativeChatConfig, messages: NativeChatMessage[],
    onDelta: ReplyDeltaCallback,
    onAnthropicEvent?: (data: string, outcome: NativeReplyOutcome) => void,
    onTitle?: (title: string) => void): Promise<NativeReplyOutcome> {
    this.cancel();
    const operation = this.operation;
    try {
      return await this.sendOnce(config, messages, true, onDelta, onAnthropicEvent, onTitle);
    } catch (error) {
      if (operation === this.operation && config.allowUsageFallback !== false &&
        !config.accountToken && (config.protocol ?? 'openai') === 'openai' &&
        error instanceof NativeModelError && error.kind === 'http' && !error.receivedContent &&
        !error.receivedEvent && !error.replayUnsafe && !error.rejectedImage &&
        (error.status === 400 || error.status === 422) && /\b(?:stream_options|include_usage)\b/i.test(error.message) &&
        /unsupported|not supported|not allowed|not permitted|unknown|unrecognized|unexpected|invalid|extra_forbidden|extra inputs|不支持|无法识别/i.test(error.message)) {
        return this.sendOnce(config, messages, false, onDelta, onAnthropicEvent, onTitle);
      }
      throw error instanceof Error ? error : new Error('模型请求失败');
    }
  }

  /** 执行单次底层协议端点解析、请求体构造、图片坐标捕获与 `http.requestInStream` 流式传输。 */
  private async sendOnce(config: NativeChatConfig, messages: NativeChatMessage[], includeUsage: boolean,
    onDelta: ReplyDeltaCallback,
    onAnthropicEvent?: (data: string, outcome: NativeReplyOutcome) => void,
    onTitle?: (title: string) => void): Promise<NativeReplyOutcome> {
    const apiKey = config.apiKey.trim();
    const accountToken = config.accountToken?.trim() ?? '';
    const protocol: 'openai' | 'anthropic' | 'gemini' = accountToken ? 'anthropic' : (config.protocol ?? 'openai');
    const model = (accountToken ? 'deepseek-flash' : config.model).trim();
    if (!model) {
      throw new Error('请输入模型名称');
    }
    const anthropicMode: NativeAnthropicMode | '' = protocol === 'anthropic'
      ? resolveNativeAnthropicMode(accountToken ? DEEPSEEK_ACCOUNT_ORIGIN : config.baseUrl, accountToken, config.authMode)
      : '';
    const standardAnthropic = anthropicMode === 'official' || anthropicMode === 'standard_proxy';
    const endpoint = accountToken
      ? `${DEEPSEEK_ACCOUNT_ORIGIN}/anthropic/v1/messages`
      : protocol === 'anthropic'
        ? resolveNativeAnthropicEndpoint(config.baseUrl, 'messages', accountToken, config.authMode)
      : protocol === 'gemini'
        ? resolveGeminiStreamEndpoint(config.baseUrl, model)
      : resolveChatEndpoint(config.baseUrl, !!apiKey);
    if (!apiKey && !accountToken && !allowsKeylessNativeApi(config.baseUrl, protocol)) {
      throw new Error('请输入 API Key');
    }
    if (/[\r\n]/.test(apiKey)) {
      throw new Error('API 密钥中不能包含换行');
    }
    if (accountToken.includes('\n') || accountToken.includes('\r')) {
      throw new Error('账号令牌中不能包含换行');
    }
    const headers: Record<string, string> = {
      'content-type': 'application/json',
      'accept': 'text/event-stream',
    };
    if (accountToken) {
      headers['x-dsh-auth-token'] = accountToken;
    } else if (apiKey) {
      if (standardAnthropic) setOfficialAnthropicHeaders(headers, apiKey);
      else if (protocol === 'anthropic') headers['x-api-key'] = apiKey;
      else if (protocol === 'gemini') headers['x-goog-api-key'] = apiKey;
      else headers['authorization'] = `Bearer ${apiKey}`;
    }
    const wire = new NativeWireImages(protocol === 'gemini');
    const clampedMaxOut = normalizedNativeOutputTokens(config.maxOutputTokens);
    let body: ChatRequestBody | AnthropicRequestBody | GeminiRequestBody | NativeClaudeRequest<AnthropicChatMessage>;
    if (standardAnthropic) {
      const turns: AnthropicChatMessage[] = [];
      for (const message of messages) {
        if (message.role === 'user') {
          if (message.files?.some((file: NativeChatFileRef): boolean => !!file.serverId)) {
            headers['anthropic-beta'] = 'files-api-2025-04-14';
          }
          turns.push(anthropicMessage(message, wire, true));
        } else if (message.role === 'assistant' && message.content) {
          // Carry the text, never a tool invocation or signature belonging to a different provider.
          turns.push({ role: 'assistant', content: message.content });
        }
      }
      const prefillInfo = standardAnthropicPrefill(config.prefill, config.thinking === true);
      let thinkingEnabled = config.thinking === true;
      let standardPrefillSent = false;
      if (prefillInfo.signedBlocks.length > 0) {
        turns.push({ role: 'assistant', content: prefillInfo.signedBlocks });
        standardPrefillSent = true;
      } else if (prefillInfo.fallbackText) {
        turns.push({ role: 'assistant', content: prefillInfo.fallbackText });
        // Plain-text prefill stays incompatible with extended thinking; never send unsigned thinking blocks.
        thinkingEnabled = false;
        standardPrefillSent = true;
      }
      // FL-04：标准 Anthropic 开启 Extended Thinking 时禁止以 assistant 轮次收尾（否则 HTTP 400）。
      // 对齐 Web `buildAnthropicBody`，凡已写入续写前缀，一律在其后追加合成 user 续写指令轮。
      if (standardPrefillSent) {
        turns.push({ role: 'user', content: [{ type: 'text', text: NATIVE_CONTINUATION_PROMPT }] });
      }
      body = buildNativeClaudeRequest<AnthropicChatMessage>(model, turns, config.system,
        thinkingEnabled, config.search === true && !config.omitExtended && !config.suppressNativeTools, clampedMaxOut);
    } else if (protocol === 'anthropic') {
      const tools: AnthropicTool[] = [
        { type: 'deepseek_read_url', name: 'deepseek_read_url' },
      ];
      if (config.search) {
        tools.push({ type: 'deepseek_web_search', name: 'deepseek_web_search' });
      }
      if (messages.some((message: NativeChatMessage): boolean => message.role === 'user' && !!message.files?.length)) {
        headers['anthropic-beta'] = 'files-api-2025-04-14';
      }
      const extended = usesExtendedNativeRequest(config, messages);
      const anthropicMessages = messages.map<AnthropicChatMessage>((message: NativeChatMessage): AnthropicChatMessage =>
        anthropicMessage(message, wire));
      const prefill = config.prefill;
      const blocks = prefill ? anthropicPrefillContent(prefill, config.thinking === true) : [];
      if (blocks.length) anthropicMessages.push({ role: 'assistant', content: blocks });
      const dsBody: AnthropicRequestBody = {
        model: model,
        system: config.system ?? DEFAULT_DEEPSEEK_SYSTEM,
        messages: anthropicMessages,
        stream: true,
        thinking: { type: config.thinking ? 'enabled' : 'disabled' },
        safety_check: { level: extended ? 'high' : 'low' },
        tools: extended && !config.suppressNativeTools ? tools : undefined,
        title: extended && config.requestTitle ? { enabled: true } : undefined,
      };
      if (clampedMaxOut !== undefined) dsBody.max_tokens = clampedMaxOut;
      body = dsBody;
    } else if (protocol === 'gemini') {
      const contents: GeminiContent[] = [];
      for (const message of messages) {
        if (message.role === 'user') {
          const parts: GeminiPart[] = [];
          const inlineTexts: string[] = [];
          const files = message.files ?? [];
          const origins = message.fileOrigins?.length === files.length ? message.fileOrigins : undefined;
          for (let i = 0; i < files.length; i++) {
            const file = files[i];
            if (file.dataUrl) {
              const inlineData = parseDataUrlInlineData(file.dataUrl);
              if (inlineData) {
                parts.push({ inlineData: inlineData });
                if (file.isImage) wire.register(parts[parts.length - 1], origins?.[i]);
              }
            } else if (file.inlineText) {
              inlineTexts.push(file.inlineText);
            }
          }
          const combinedText = inlineTexts.length > 0
            ? (message.content ? `${inlineTexts.join('\n\n')}\n\n${message.content}` : inlineTexts.join('\n\n'))
            : message.content;
          if (combinedText) {
            parts.push({ text: combinedText });
          }
          appendGeminiContent(contents, 'user', parts);
        } else if (message.role === 'assistant') {
          const blocks = historicalAssistantBlocks(message, message.readLinks ?? []);
          const text = blocks ? openAIAssistantText(blocks) : message.content;
          if (text) {
            appendGeminiContent(contents, 'model', [{ text: text }]);
          }
        }
      }
      const prefill = config.prefill;
      if (prefill) {
        const text = prefill.blocks === undefined ?
          (hasPrefillContent(prefill, config.thinking === true) ? prefill.text : '') :
          openAIAssistantText(anthropicPrefillContent(prefill, config.thinking === true));
        if (text) {
          appendGeminiContent(contents, 'model', [{ text: text }]);
          // FL-06：Gemini generateContent 要求 contents 以 user 轮次结尾，model 前缀后必须追加续写引导轮。
          appendGeminiContent(contents, 'user', [{ text: NATIVE_CONTINUATION_PROMPT }]);
        }
      }
      const geminiBody: GeminiRequestBody = {
        contents: contents,
      };
      if (config.system && config.system.trim()) {
        geminiBody.systemInstruction = { parts: [{ text: config.system.trim() }] };
      }
      const includeThinking = config.geminiIncludeThinking !== undefined
        ? config.geminiIncludeThinking
        : (config.thinking === true);
      if (includeThinking || clampedMaxOut !== undefined) {
        const genCfg: GeminiGenerationConfig = {};
        if (includeThinking) {
          const thinkingCfg: GeminiThinkingConfig = { includeThoughts: true };
          genCfg.thinkingConfig = thinkingCfg;
        }
        if (clampedMaxOut !== undefined) {
          genCfg.maxOutputTokens = clampedMaxOut;
        }
        geminiBody.generationConfig = genCfg;
      }
      const enableSearch = !config.suppressNativeTools && (config.geminiEnableSearch ?? config.search === true);
      if (enableSearch) {
        const searchTool: GeminiGoogleSearchTool = {};
        geminiBody.tools = [{ google_search: searchTool }];
      }
      body = geminiBody;
    } else {
      const openAIMessages: OpenAIChatMessage[] = [];
      const system = config.system ?? DEFAULT_DEEPSEEK_SYSTEM;
      const fileStyle: NativeOpenAIFileBlockStyle = config.openAIFileBlockStyle ?? 'deepseek-flat';
      if (system.trim()) {
        openAIMessages.push({ role: 'system', content: system });
      }
      for (const message of messages) {
        if (message.role === 'user') {
          const mediaParts: OpenAIContentPart[] = [];
          const inlineTexts: string[] = [];
          const files = message.files ?? [];
          const origins = message.fileOrigins?.length === files.length ? message.fileOrigins : undefined;
          for (let i = 0; i < files.length; i++) {
            const file = files[i];
            if (file.serverId) {
              if (fileStyle === 'openai-nested') {
                const nested: OpenAIFileRefNested = { file_id: file.serverId };
                mediaParts.push({ type: 'file', file: nested });
              } else {
                mediaParts.push({ type: 'file', file_id: file.serverId });
              }
              if (file.isImage) wire.register(mediaParts[mediaParts.length - 1], origins?.[i]);
            } else if (file.isImage && file.dataUrl) {
              const imgUrl: OpenAIImageUrl = { url: file.dataUrl };
              mediaParts.push({ type: 'image_url', image_url: imgUrl });
              wire.register(mediaParts[mediaParts.length - 1], origins?.[i]);
            } else if (file.inlineText) {
              inlineTexts.push(file.inlineText);
            }
          }
          const combinedText = inlineTexts.length > 0
            ? (message.content ? `${inlineTexts.join('\n\n')}\n\n${message.content}` : inlineTexts.join('\n\n'))
            : message.content;
          if (mediaParts.length > 0) {
            const parts: OpenAIContentPart[] = mediaParts.slice();
            if (combinedText) {
              parts.push({ type: 'text', text: combinedText });
            }
            openAIMessages.push({ role: 'user', content: parts });
          } else if (combinedText) {
            openAIMessages.push({ role: 'user', content: combinedText });
          }
        } else if (message.role === 'assistant') {
          const blocks = historicalAssistantBlocks(message, message.readLinks ?? []);
          const text = blocks ? openAIAssistantText(blocks) : message.content;
          if (text) {
            openAIMessages.push({ role: 'assistant', content: text });
          }
        }
      }
      const prefill = config.prefill;
      let trailingAssistantPrefill = false;
      if (prefill) {
        const text = prefill.blocks === undefined ?
          (hasPrefillContent(prefill, config.thinking === true) ? prefill.text : '') :
          openAIAssistantText(anthropicPrefillContent(prefill, config.thinking === true));
        if (text) {
          openAIMessages.push({ role: 'assistant', content: text });
          trailingAssistantPrefill = true;
        }
      }
      // FL-05：DeepSeek 兼容网关使用 `prefix: true` 原生前缀补全；其余 OpenAI 兼容端点不能以 assistant 结尾，
      // 改为在前缀后追加合成 user 续写轮次（仍保留 assistant 前缀供模型无缝衔接）。
      const openAIPrefixMode = trailingAssistantPrefill && supportsNativeOpenAIPrefixCompletion(config.baseUrl);
      if (trailingAssistantPrefill && !openAIPrefixMode) {
        openAIMessages.push({ role: 'user', content: NATIVE_CONTINUATION_PROMPT });
      }
      const includeThinking = config.openAIIncludeThinking !== undefined
        ? config.openAIIncludeThinking
        : (isRankAINativeHost(config.baseUrl) || isDeepSeekOfficialNativeHost(config.baseUrl));
      const searchMode: NativeOpenAISearchMode = config.suppressNativeTools ? 'none' : config.openAISearchMode ?? 'none';
      const chatBody: ChatRequestBody = {
        model: model,
        messages: openAIMessages,
        stream: true,
      };
      if (clampedMaxOut !== undefined) chatBody.max_tokens = clampedMaxOut;
      if (openAIPrefixMode) chatBody.prefix = true;
      if (includeUsage) chatBody.stream_options = { include_usage: true };
      if (includeThinking) {
        const thinkingOption: OpenAIThinkingOption = { type: config.thinking ? 'enabled' : 'disabled' };
        chatBody.thinking = thinkingOption;
      }
      if (searchMode === 'deepseek-tools') {
        const searchTools: AnthropicTool[] = [
          { type: 'deepseek_read_url', name: 'deepseek_read_url' },
          { type: 'deepseek_web_search', name: 'deepseek_web_search' },
        ];
        chatBody.tools = searchTools;
      } else if (searchMode === 'openai-web-search-options') {
        const opts: OpenAIWebSearchOptions = {};
        chatBody.web_search_options = opts;
      }
      body = chatBody;
    }
    if (protocol === 'gemini') {
      const rows = (body as GeminiRequestBody).contents;
      for (let i = 0; i < rows.length; i++) wire.capture(i, rows[i].parts);
    } else if (protocol === 'anthropic') {
      const rows = (body as AnthropicRequestBody | NativeClaudeRequest<AnthropicChatMessage>).messages;
      for (let i = 0; i < rows.length; i++) wire.capture(i, rows[i].content);
    } else {
      const rows = (body as ChatRequestBody).messages;
      for (let i = 0; i < rows.length; i++) wire.capture(i, rows[i].content);
    }
    wire.releaseParts();
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.POST,
      header: headers,
      extraData: JSON.stringify(body),
      usingCache: false,
      usingProxy: apiKey || accountToken ? undefined : false,
      maxRedirects: 0,
      connectTimeout: 15000,
      readTimeout: 600000,
    };
    const request = http.createHttp();
    return new Promise<NativeReplyOutcome>((resolve, reject) => {
      const observer: NativeStreamObserver = {
        onDelta,
        onEvent: onAnthropicEvent,
        onTitle: config.requestTitle ? onTitle : undefined,
        onClose: (outcome: NativeReplyOutcome, failure?: NativeStreamFailure): void => {
          this.active = undefined;
          try {
            request.destroy();
          } catch {
            // Destruction can race with the system closing the connection.
          }
          if (failure) {
            reject(new NativeModelError(failure.message, failure.status, failure.receivedContent, apiKey, accountToken,
              failure.kind, wire, failure.receivedEvent, failure.notSent, failure.replayUnsafe));
          } else {
            resolve(outcome);
          }
        },
      };
      const stream = new NativeStreamLifecycle(protocol, observer);
      this.active = stream;
      try {
        request.on('headersReceive', (headers: Object): void => stream.headers(headers));
        request.on('dataReceive', (bytes: ArrayBuffer): void => stream.data(bytes));
        request.requestInStream(endpoint, options).then((status: number): void => stream.finish(status),
          (error: BusinessError): void => stream.disconnect(error.code, error.message));
      } catch (error) {
        stream.failedToStart((error as BusinessError)?.code ?? 0);
      }
    });
  }
}
