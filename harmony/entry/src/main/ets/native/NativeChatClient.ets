import { url, util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { http } from '@kit.NetworkKit';
import { allowsKeylessNativeApi } from './NativeApiCredential';
import type { NativeMessageUsage } from './NativeRequestUsage';
import { NativeReadLink } from './NativeReadLinks';
import { NativePrefillBlock } from './NativeReplyPrefill';

export type NativeOpenAIFileBlockStyle = 'deepseek-flat' | 'openai-nested';
export type NativeOpenAIFileCapability = 'unknown' | NativeOpenAIFileBlockStyle | 'unsupported';
export type NativeOpenAISearchMode = 'deepseek-tools' | 'openai-web-search-options' | 'none';

export interface NativeChatFileRef {
  serverId: string;
  isImage: boolean;
  dataUrl?: string;
  inlineText?: string;
  name?: string;
}

export interface NativeChatMessage {
  role: string;
  content: string;
  files?: NativeChatFileRef[];
  readLinks?: NativeReadLink[];
  prefillBlocks?: NativePrefillBlock[];
}

export interface NativeReplyOutcome {
  stopReason: string;
  canPrefill: boolean;
  thinkingSignature: string;
  prefillBlocks?: NativePrefillBlock[];
  title?: string;
  usage?: NativeMessageUsage;
}

export interface NativeReplyPrefill {
  text: string;
  reasoning: string;
  thinkingSignature: string;
  blocks?: NativePrefillBlock[];
}

type ReplyDeltaCallback = (content: string, reasoning: string, outcome?: NativeReplyOutcome) => void;

export const DEFAULT_GEMINI_BASE_URL: string = 'https://generativelanguage.googleapis.com';
export const DEFAULT_GEMINI_MODEL: string = 'gemini-flash-latest';

export interface NativeChatConfig {
  baseUrl: string;
  apiKey: string;
  model: string;
  /** Omitted protocol preserves the original OpenAI-compatible transport. */
  protocol?: 'openai' | 'anthropic' | 'gemini';
  /** OAuth token for the official DeepSeek App account endpoint; never used as an API key. */
  accountToken?: string;
  system?: string;
  thinking?: boolean;
  search?: boolean;
  prefill?: NativeReplyPrefill;
  omitExtended?: boolean;
  requestTitle?: boolean;
  openAIFileBlockStyle?: NativeOpenAIFileBlockStyle;
  openAISearchMode?: NativeOpenAISearchMode;
  openAIIncludeThinking?: boolean;
  geminiIncludeThinking?: boolean;
  geminiEnableSearch?: boolean;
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

interface ChatRequestBody {
  model: string;
  messages: OpenAIChatMessage[];
  stream: boolean;
  thinking?: OpenAIThinkingOption;
  tools?: AnthropicTool[];
  web_search_options?: OpenAIWebSearchOptions;
}

interface OpenAISearchSourceItem {
  url?: string;
  title?: string | null;
  snippet?: string | null;
  content?: string | null;
  site_name?: string | null;
  site_icon?: string | null;
  favicon?: string | null;
  page_age?: string | null;
  published_at?: string | null;
  date?: string | null;
}

interface OpenAIServerToolAction {
  type?: string;
  action?: string;
  queries?: string[];
  query?: string;
  url?: string;
  pattern?: string;
}

interface OpenAIServerToolCall {
  index?: number;
  id?: string;
  type?: string;
  name?: string;
  kind?: string;
  status?: string;
  action?: OpenAIServerToolAction;
  queries?: string[];
  query?: string;
  url?: string;
  sources?: OpenAISearchSourceItem[];
  results?: OpenAISearchSourceItem[];
}

interface OpenAIServerToolEvent {
  type?: string;
  status?: string;
  kind?: string;
  call?: OpenAIServerToolCall;
  sources?: OpenAISearchSourceItem[];
  results?: OpenAISearchSourceItem[];
}

interface OpenAIUrlCitation {
  url?: string;
  title?: string | null;
}

interface OpenAIAnnotation {
  url?: string;
  title?: string | null;
  url_citation?: OpenAIUrlCitation;
}

interface ChatDelta {
  content?: string | null;
  reasoning_content?: string | null;
  reasoning?: string | null;
  server_tool_calls?: OpenAIServerToolCall[];
  annotations?: OpenAIAnnotation[];
}

interface ChatChoice {
  finish_reason?: string | null;
  delta?: ChatDelta;
  server_tool_event?: OpenAIServerToolEvent;
}

interface ChatError {
  message?: string;
}

interface OpenAIPromptTokensDetails {
  cached_tokens?: number;
}

interface OpenAIChunkUsage {
  prompt_tokens?: number;
  completion_tokens?: number;
  prompt_cache_hit_tokens?: number;
  prompt_tokens_details?: OpenAIPromptTokensDetails;
}

interface ChatChunk {
  choices?: ChatChoice[];
  error?: ChatError;
  message?: string;
  usage?: OpenAIChunkUsage;
  server_tool_event?: OpenAIServerToolEvent;
  server_tool_calls?: OpenAIServerToolCall[];
  search_results?: Array<string | OpenAISearchSourceItem>;
  citations?: Array<string | OpenAISearchSourceItem>;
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

interface GeminiGroundingWeb {
  uri?: string;
  title?: string;
}

interface GeminiGroundingChunk {
  web?: GeminiGroundingWeb;
}

interface GeminiGroundingMetadata {
  webSearchQueries?: string[];
  groundingChunks?: GeminiGroundingChunk[];
}

interface GeminiCandidate {
  content?: GeminiContent;
  finishReason?: string;
  groundingMetadata?: GeminiGroundingMetadata;
}

interface GeminiPromptFeedback {
  blockReason?: string;
}

interface GeminiErrorBody {
  message?: string;
  status?: string;
  code?: number;
}

interface GeminiUsageMetadata {
  promptTokenCount?: number;
  candidatesTokenCount?: number;
  thoughtsTokenCount?: number;
  cachedContentTokenCount?: number;
}

interface GeminiResponseChunk {
  candidates?: GeminiCandidate[];
  promptFeedback?: GeminiPromptFeedback;
  error?: GeminiErrorBody;
  message?: string;
  usageMetadata?: GeminiUsageMetadata;
}

interface SyntheticThinkingBlock {
  type: 'thinking';
  thinking: string;
  signature: string;
}

interface SyntheticThinkingDelta {
  type: 'thinking_delta';
  thinking: string;
}

interface SyntheticSearchInput {
  action: 'search';
  queries: string[];
}

interface SyntheticSearchCallBlock {
  type: 'server_tool_use';
  id: string;
  name: 'deepseek_web_search';
  kind: 'search';
  input: SyntheticSearchInput;
}

interface SyntheticSearchResultItem {
  type: 'web_search_result';
  url: string;
  title: string;
  snippet: string | null;
  site_name: string | null;
  site_icon: string | null;
  page_age: string | null;
}

interface SyntheticSearchResultBlock {
  type: 'web_search_tool_result';
  tool_use_id: string;
  kind: 'search';
  content: SyntheticSearchResultItem[];
}

interface SyntheticStartEvent {
  type: 'content_block_start';
  index: number;
  content_block: SyntheticThinkingBlock | SyntheticSearchCallBlock | SyntheticSearchResultBlock;
}

interface SyntheticDeltaEvent {
  type: 'content_block_delta';
  index: number;
  delta: SyntheticThinkingDelta;
}

interface SyntheticStopEvent {
  type: 'content_block_stop';
  index: number;
}

interface SyntheticMessageStopEvent {
  type: 'message_stop';
}

interface AnthropicEventDelta {
  type?: string;
  text?: string;
  thinking?: string;
  signature?: string;
  stop_reason?: string | null;
  title?: string;
  partial_json?: string;
  citation?: AnthropicCitation;
}

interface AnthropicEventError {
  message?: string;
}

interface AnthropicStartedBlock {
  type?: string;
  text?: string;
  thinking?: string;
  signature?: string;
  id?: string;
  name?: string;
  kind?: string;
  input?: AnthropicToolInput;
  content?: Object;
  tool_use_id?: string;
}

interface OpenAnthropicBlock {
  kind: string;
  prefillIndex: number;
}

interface AnthropicToolInput {
  action?: string;
  queries?: string[];
  url?: string;
  pattern?: string;
}

interface AnthropicFetchResultBlock {
  type?: string;
  error_code?: string;
  url?: string;
  content?: AnthropicFetchDocument;
  published_at?: string | null;
}

interface AnthropicFetchDocument {
  title?: string | null;
}

interface AnthropicCitation {
  type?: string;
  url?: string;
  title?: string | null;
}

interface AnthropicUsage {
  input_tokens?: number;
  cache_creation_input_tokens?: number;
  cache_read_input_tokens?: number;
  output_tokens?: number;
}

interface AnthropicStartedMessage {
  usage?: AnthropicUsage;
}

interface AnthropicDeltaEvent {
  type?: string;
  index?: number;
  delta?: AnthropicEventDelta;
  content_block?: AnthropicStartedBlock;
  error?: AnthropicEventError;
  message?: Object;
  usage?: AnthropicUsage;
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
  thinking: AnthropicThinking;
  safety_check: AnthropicSafetyCheck;
  tools?: AnthropicTool[];
  title?: AnthropicTitle;
}

interface AnthropicTitle {
  enabled: boolean;
}

const DEEPSEEK_ACCOUNT_ORIGIN: string = 'https://api.deepseek.com';
const DEFAULT_DEEPSEEK_SYSTEM: string = '该助手为DeepSeek，由深度求索公司创造。';
const MAX_ERROR_BODY_BYTES: number = 8192;
const MAX_BYTES_AWAITING_HEADERS: number = 1024 * 1024;
const ANTHROPIC_STOP_REASONS: Set<string> = new Set<string>(['end_turn', 'max_tokens', 'tool_use', 'refusal']);
const ANTHROPIC_SEARCH_KINDS: Set<string> = new Set<string>(['search', 'deep_search', 'image_search', 'deep_image_search']);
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

export function isDeepSeekOfficialNativeHost(rawUrl: string): boolean {
  return normalizeHostName(rawUrl) === 'api.deepseek.com';
}

export function isRankAINativeHost(rawUrl: string): boolean {
  const host = normalizeHostName(rawUrl);
  return host === 'rankai.rankchord.com' || host.endsWith('.rankai.rankchord.com');
}

export function isOpenAIOfficialNativeHost(rawUrl: string): boolean {
  const host = normalizeHostName(rawUrl);
  return host === 'api.openai.com' || host.endsWith('.openai.com');
}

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

export function setNativeOpenAISearchMode(baseUrl: string, model: string, mode: NativeOpenAISearchMode): void {
  const key = modelCacheKey(baseUrl, model);
  const expiresAt = mode === 'none'
    ? Date.now() + (isRankAINativeHost(baseUrl) ? RANKAI_UNSUPPORTED_TTL_MS : DEFAULT_UNSUPPORTED_TTL_MS)
    : 0;
  openAISearchModeCache.set(key, { mode, expiresAt });
}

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

export function markNativeOpenAIThinkingUnsupported(baseUrl: string, model: string): void {
  const exp = Date.now() + (isRankAINativeHost(baseUrl) ? RANKAI_UNSUPPORTED_TTL_MS : DEFAULT_UNSUPPORTED_TTL_MS);
  openAIThinkingUnsupportedCache.set(modelCacheKey(baseUrl, model), exp);
}

export type NativeModelErrorKind = 'http' | 'stream' | 'network' | 'interrupted' | 'protocol';

export const MAX_NATIVE_REQUEST_IMAGES: number = 600;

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
    let droppedInMessage = false;
    for (let j = message.files.length - 1; j >= 0; j--) {
      const file = message.files[j];
      if (file.isImage) {
        if (remaining > 0) {
          remaining -= 1;
          kept.push(file);
        } else {
          droppedInMessage = true;
          changed = true;
        }
      } else {
        kept.push(file);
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
        readLinks: message.readLinks,
        prefillBlocks: message.prefillBlocks,
      };
    }
  }
  return changed ? result : messages;
}

export class NativeModelError extends Error {
  readonly kind: NativeModelErrorKind;
  readonly status: number;
  readonly receivedContent: boolean;
  readonly inputLimit: boolean;
  readonly invalidFile: boolean;
  readonly fileIds: string[];
  readonly imageMessageIndex: number;
  readonly imageBlockIndex: number;
  readonly maxImagesLimit: number;
  readonly searchParamRejected: boolean;
  readonly geminiSearchQuotaRejected: boolean;
  readonly thinkingParamRejected: boolean;
  readonly fileBlockRejected: boolean;
  readonly modelFileUnsupported: boolean;

  constructor(message: string, status: number, receivedContent: boolean, apiKey: string, accountToken: string,
    kind: NativeModelErrorKind = status === 0 ? 'network' : 'http') {
    super(redactCredentials(message, apiKey, accountToken));
    this.kind = kind;
    this.status = status;
    this.receivedContent = receivedContent;
    this.inputLimit = /user input too long.*exceeds max 32768 tokens/i.test(message);
    this.invalidFile = (status === 400 || status === 422) && /file_ids? do(?:es)? not exist or (?:are|is) not created under your account|file data not found for file_id|(?:\.source)?\.?file_id[:\s]+invalid file_id|invalid file_id/i.test(message);
    this.fileIds = this.invalidFile ? Array.from(new Set(message.match(/file-(?:api|rk)-[\w-]+|\bfile-[a-zA-Z0-9_-]{12,}\b/g) ?? [])) : [];
    const image = /messages\.(\d+)\.content\.(\d+):.*(?:unsupported image|invalid image|image is too large|too large to process)/i.exec(message);
    this.imageMessageIndex = image ? Number(image[1]) : -1;
    this.imageBlockIndex = image ? Number(image[2]) : -1;
    const tooMany = /Too many images:\s*max\s+(\d+)\s+images/i.exec(message);
    const parsedMax = tooMany ? Number.parseInt(tooMany[1], 10) : -1;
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

class ChatStreamError extends Error {
  readonly kind: NativeModelErrorKind;

  constructor(kind: NativeModelErrorKind, message: string) {
    super(message);
    this.kind = kind;
  }
}

function hasPrefillContent(prefill: NativeReplyPrefill, thinking: boolean): boolean {
  return !!prefill.text.trim() || (thinking && !!prefill.reasoning.trim());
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

export function usesExtendedNativeRequest(config: NativeChatConfig, messages: NativeChatMessage[]): boolean {
  if (config.omitExtended || (!config.accountToken && config.protocol !== 'anthropic')) {
    return false;
  }
  const prompt = messages[messages.length - 1];
  return !(prompt?.files?.some((file: NativeChatFileRef): boolean => !file.isImage) &&
    !config.search && !/https?:\/\//i.test(prompt.content));
}

function httpErrorMessage(bytes: Uint8Array, fallback: string): string {
  const response = util.TextDecoder.create('utf-8').decodeToString(bytes).trim();
  try {
    const parsed: Object = JSON.parse(response) as Object;
    const body: ChatChunk | undefined = Array.isArray(parsed)
      ? (parsed as ChatChunk[])[0]
      : (parsed as ChatChunk);
    const message = body?.error?.message ?? body?.message;
    if (typeof message === 'string' && message.trim()) {
      return message;
    }
  } catch {
    // Plain text error bodies from compatible providers are meaningful as well.
  }
  return response || fallback;
}

function successfulStatus(status: number): boolean {
  return status >= 200 && status < 300;
}

interface StreamResponseHead {
  status: number;
  stream: boolean;
  interim: boolean;
}

function streamResponseHead(header: Object): StreamResponseHead {
  const fields = header as Record<string, string>;
  let status = 0;
  let stream = false;
  let interim = false;
  for (const key of Object.keys(fields)) {
    const name = key.toLowerCase();
    if (name === 'content-type') {
      stream = typeof fields[key] === 'string' && fields[key].split(';')[0].trim().toLowerCase() === 'text/event-stream';
      continue;
    }
    // NetStack inserts the HTTP status line as a key. Some versions report it as Status-Line instead.
    const line = name === 'status-line' ? fields[key] : key;
    const match = /^HTTP\/[\d.]+\s+(\d{3})\b/i.exec(line);
    if (!match) continue;
    const code = Number(match[1]);
    if (code < 200 || /\bconnection established\b/i.test(line)) {
      interim = true;
    } else {
      status = code;
    }
  }
  return { status, stream, interim: interim && !status };
}

function isRecord(value: Object | null | undefined): boolean {
  return !!value && typeof value === 'object' && !Array.isArray(value);
}

function nullableString(value?: string | null): boolean {
  return value == null || typeof value === 'string';
}

function validAnthropicToolInput(input?: AnthropicToolInput): boolean {
  if (!input || !isRecord(input)) return false;
  switch (input.action) {
    case 'search':
      return Array.isArray(input.queries) && input.queries.every((query: string): boolean => typeof query === 'string');
    case 'open_page':
    case 'read_link':
      return typeof input.url === 'string';
    case 'find_in_page':
      return typeof input.url === 'string' && typeof input.pattern === 'string';
    default:
      // The timeline also handles input_json_delta when a provider starts with an empty input object.
      return Object.keys(input).length === 0;
  }
}

function validAnthropicFetchResult(content?: Object): boolean {
  if (!isRecord(content)) return false;
  const result = content as AnthropicFetchResultBlock;
  if (result.type === 'web_fetch_tool_result_error') return typeof result.error_code === 'string';
  return result.type === 'web_fetch_result' && typeof result.url === 'string' &&
    isRecord(result.content) && nullableString(result.content?.title) && nullableString(result.published_at);
}

function validAnthropicStart(block: AnthropicStartedBlock): boolean {
  if (!isRecord(block)) return false;
  switch (block.type) {
    case 'text': return typeof block.text === 'string';
    case 'thinking': return typeof block.thinking === 'string';
    case 'tool_use': return true;
    case 'server_tool_use':
      return typeof block.id === 'string' &&
        (block.kind === 'read_link' || ANTHROPIC_SEARCH_KINDS.has(block.kind ?? '')) &&
        (block.name === 'deepseek_web_search' || block.name === 'deepseek_read_url') &&
        validAnthropicToolInput(block.input);
    case 'web_search_tool_result':
      return typeof block.tool_use_id === 'string' && ANTHROPIC_SEARCH_KINDS.has(block.kind ?? '') &&
        Array.isArray(block.content);
    case 'web_fetch_tool_result':
      return typeof block.tool_use_id === 'string' && (block.kind === 'read_link' || block.kind === 'deep_search') &&
        validAnthropicFetchResult(block.content);
    default: return false;
  }
}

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

function resolveAnthropicEndpoint(baseUrl: string): string {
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
    throw new Error('Anthropic 兼容服务地址必须使用 HTTPS');
  }
  let path = endpoint.pathname.replace(/\/+$/, '');
  if (!path.endsWith('/anthropic/v1/messages')) {
    path = `${path.replace(/\/(?:anthropic(?:\/v1)?|v1)$/i, '')}/anthropic/v1/messages`;
  }
  endpoint.pathname = path;
  return endpoint.href;
}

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

// Check against the actual protocol serializer, after all fallbacks and image trimming.
export function canSendNativeFileRef(config: NativeChatConfig, file: NativeChatFileRef): boolean {
  const hasServerId = !!file.serverId?.trim();
  const hasInlineData = !!file.dataUrl && parseDataUrlInlineData(file.dataUrl) !== null;
  if (config.accountToken || config.protocol === 'anthropic') {
    return hasServerId || (file.isImage && hasInlineData);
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

class ChatStream {
  private readonly decoder: util.TextDecoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
  private readonly lineBreak: RegExp = /\r\n|\r|\n/g;
  private firstText: boolean = true;
  private pendingLine: string = '';
  private eventName: string = '';
  private dataLines: string[] = [];
  private readonly openBlocks = new Map<number, OpenAnthropicBlock>();
  private readonly prefillBlocks: NativePrefillBlock[] = [];
  private done: boolean = false;
  receivedContent: boolean = false;
  private outcome: NativeReplyOutcome = { stopReason: '', canPrefill: true, thinkingSignature: '' };
  private readonly onDelta: ReplyDeltaCallback;
  private readonly protocol: 'openai' | 'anthropic' | 'gemini';
  private readonly onAnthropicEvent?: (data: string, outcome: NativeReplyOutcome) => void;
  private readonly onTitle?: (title: string) => void;
  private geminiNextBlockIndex: number = 0;
  private geminiThinkingBlockIndex: number = -1;
  private geminiSearchCount: number = 0;
  private readonly geminiEmittedQueries: Set<string> = new Set<string>();
  private readonly geminiEmittedSourceUrls: Set<string> = new Set<string>();
  private openAINextBlockIndex: number = 0;
  private openAIThinkingBlockIndex: number = -1;
  private openAISyntheticToolSeq: number = 0;
  private openAIEmittedSynthetic: boolean = false;
  private readonly openAISeenToolUseIds: Set<string> = new Set<string>();
  private readonly openAIEmittedToolResultIds: Set<string> = new Set<string>();
  private readonly openAIFallbackSources: SyntheticSearchResultItem[] = [];
  private readonly openAIFallbackIndexByUrl: Map<string, number> = new Map<string, number>();
  private readonly openAICollectedAnnotations: SyntheticSearchResultItem[] = [];

  constructor(onDelta: ReplyDeltaCallback,
    protocol: 'openai' | 'anthropic' | 'gemini' = 'openai', onAnthropicEvent?: (data: string, outcome: NativeReplyOutcome) => void,
    onTitle?: (title: string) => void) {
    this.onAnthropicEvent = onAnthropicEvent;
    this.onTitle = onTitle;
    this.onDelta = onDelta;
    this.protocol = protocol;
  }

  push(bytes: ArrayBuffer): void {
    this.appendText(this.decoder.decodeToString(new Uint8Array(bytes), { stream: true }));
  }

  end(): NativeReplyOutcome {
    this.appendText(this.decoder.decodeToString(new Uint8Array(0), { stream: false }));
    if (this.pendingLine.endsWith('\r')) {
      this.readLine(this.pendingLine.slice(0, -1));
      this.pendingLine = '';
    } else if (this.pendingLine) {
      this.readLine(this.pendingLine);
      this.pendingLine = '';
    }
    if (this.dataLines.length && !this.done) {
      const lines = this.dataLines;
      const eventName = this.eventName;
      this.dataLines = [];
      this.eventName = '';
      this.dispatch(lines.join('\n'), eventName);
    }
    // EOF alone is not a finish marker. Keep partial output visible, but never
    // publish it as a completed reply, memory extraction or compression.
    if (!this.done && !this.outcome.stopReason) {
      throw new ChatStreamError('interrupted', '');
    }
    if (!this.done && this.protocol === 'gemini') this.finishGemini();
    if (!this.done && this.protocol === 'openai') this.finishOpenAI();
    return this.currentOutcome();
  }

  currentOutcome(): NativeReplyOutcome {
    const current: NativeReplyOutcome = {
      stopReason: this.outcome.stopReason,
      canPrefill: this.outcome.canPrefill,
      thinkingSignature: this.outcome.thinkingSignature,
      prefillBlocks: this.outcome.stopReason === 'refusal' ? [] : this.prefillBlocks.slice(),
      title: this.outcome.title,
      usage: this.outcome.usage
        ? {
            inputTokens: this.outcome.usage.inputTokens,
            outputTokens: this.outcome.usage.outputTokens,
            cachedInputTokens: this.outcome.usage.cachedInputTokens,
          }
        : undefined,
    };
    return current;
  }

  private recordUsage(inputTokens: number, outputTokens: number, cachedInputTokens?: number): void {
    const prevInput = this.outcome.usage?.inputTokens ?? 0;
    const prevOutput = this.outcome.usage?.outputTokens ?? 0;
    const prevCached = this.outcome.usage?.cachedInputTokens;
    const nextInput = Number.isSafeInteger(inputTokens) && inputTokens > 0 ? inputTokens : prevInput;
    const nextOutput = Number.isSafeInteger(outputTokens) && outputTokens > 0 ? outputTokens : prevOutput;
    const hasValidCached = cachedInputTokens !== undefined && Number.isSafeInteger(cachedInputTokens) && cachedInputTokens >= 0;
    const nextCached: number | undefined = hasValidCached && (cachedInputTokens > 0 || nextInput > 0)
      ? cachedInputTokens
      : prevCached;
    if (nextInput > 0 || nextOutput > 0 || (nextCached !== undefined && nextCached > 0)) {
      this.outcome.usage = {
        inputTokens: nextInput,
        outputTokens: nextOutput,
        cachedInputTokens: nextCached,
      };
    }
  }

  private emitAnthropicEvent(data: string): void {
    this.onAnthropicEvent?.(data, this.currentOutcome());
  }

  private closeOpenAIThinkingBlock(): void {
    if (this.openAIThinkingBlockIndex < 0) {
      return;
    }
    const stopEvent: SyntheticStopEvent = {
      type: 'content_block_stop',
      index: this.openAIThinkingBlockIndex,
    };
    this.openAIThinkingBlockIndex = -1;
    this.emitAnthropicEvent(JSON.stringify(stopEvent));
  }

  private parseOpenAISourceEntry(raw: string | OpenAISearchSourceItem): SyntheticSearchResultItem | null {
    if (typeof raw === 'string') {
      const trimmed = raw.trim();
      if (!/^https?:\/\//i.test(trimmed)) return null;
      return {
        type: 'web_search_result',
        url: trimmed,
        title: trimmed,
        snippet: null,
        site_name: null,
        site_icon: null,
        page_age: null,
      };
    }
    const urlStr = typeof raw.url === 'string' ? raw.url.trim() : '';
    if (!urlStr) return null;
    const titleStr = typeof raw.title === 'string' && raw.title.trim() ? raw.title.trim() : urlStr;
    const snippetRaw = typeof raw.snippet === 'string' && raw.snippet.trim()
      ? raw.snippet.trim()
      : (typeof raw.content === 'string' && raw.content.trim() ? raw.content.trim() : null);
    const siteNameRaw = typeof raw.site_name === 'string' && raw.site_name.trim() ? raw.site_name.trim() : null;
    const siteIconRaw = typeof raw.site_icon === 'string' && raw.site_icon.trim()
      ? raw.site_icon.trim()
      : (typeof raw.favicon === 'string' && raw.favicon.trim() ? raw.favicon.trim() : null);
    const pageAgeRaw = typeof raw.page_age === 'string' && raw.page_age.trim()
      ? raw.page_age.trim()
      : (typeof raw.published_at === 'string' && raw.published_at.trim()
        ? raw.published_at.trim()
        : (typeof raw.date === 'string' && raw.date.trim() ? raw.date.trim() : null));
    return {
      type: 'web_search_result',
      url: urlStr,
      title: titleStr,
      snippet: snippetRaw,
      site_name: siteNameRaw,
      site_icon: siteIconRaw,
      page_age: pageAgeRaw,
    };
  }

  private recordOpenAIFallbackSource(item: SyntheticSearchResultItem): void {
    const existingIdx = this.openAIFallbackIndexByUrl.get(item.url);
    if (existingIdx !== undefined) {
      const prev = this.openAIFallbackSources[existingIdx];
      this.openAIFallbackSources[existingIdx] = {
        type: 'web_search_result',
        url: prev.url,
        title: prev.title === prev.url && item.title ? item.title : prev.title,
        snippet: prev.snippet ?? item.snippet,
        site_name: prev.site_name ?? item.site_name,
        site_icon: prev.site_icon ?? item.site_icon,
        page_age: prev.page_age ?? item.page_age,
      };
      return;
    }
    this.openAIFallbackIndexByUrl.set(item.url, this.openAIFallbackSources.length);
    this.openAIFallbackSources.push(item);
  }

  private emitOpenAISearchPair(callId: string, queries: string[], items: SyntheticSearchResultItem[], emitResult: boolean): void {
    this.receivedContent = true;
    this.closeOpenAIThinkingBlock();
    if (!this.openAISeenToolUseIds.has(callId)) {
      this.openAISeenToolUseIds.add(callId);
      const callIndex = this.openAINextBlockIndex++;
      const searchInput: SyntheticSearchInput = { action: 'search', queries: queries };
      const callBlock: SyntheticSearchCallBlock = {
        type: 'server_tool_use',
        id: callId,
        name: 'deepseek_web_search',
        kind: 'search',
        input: searchInput,
      };
      const callStart: SyntheticStartEvent = { type: 'content_block_start', index: callIndex, content_block: callBlock };
      const callStop: SyntheticStopEvent = { type: 'content_block_stop', index: callIndex };
      this.openAIEmittedSynthetic = true;
      this.emitAnthropicEvent(JSON.stringify(callStart));
      this.emitAnthropicEvent(JSON.stringify(callStop));
    }
    if (emitResult && !this.openAIEmittedToolResultIds.has(callId)) {
      this.openAIEmittedToolResultIds.add(callId);
      const resultIndex = this.openAINextBlockIndex++;
      const resultBlock: SyntheticSearchResultBlock = {
        type: 'web_search_tool_result',
        tool_use_id: callId,
        kind: 'search',
        content: items,
      };
      const resultStart: SyntheticStartEvent = { type: 'content_block_start', index: resultIndex, content_block: resultBlock };
      const resultStop: SyntheticStopEvent = { type: 'content_block_stop', index: resultIndex };
      this.openAIEmittedSynthetic = true;
      this.emitAnthropicEvent(JSON.stringify(resultStart));
      this.emitAnthropicEvent(JSON.stringify(resultStop));
    }
  }

  private handleOpenAIServerToolEvent(ev: OpenAIServerToolEvent | undefined, directCall: OpenAIServerToolCall | undefined,
    forceComplete: boolean): void {
    const call: OpenAIServerToolCall | undefined = directCall ?? ev?.call;
    if (!call) return;
    const explicitId = typeof call.id === 'string' ? call.id.trim() : '';
    const callIdx = typeof call.index === 'number' && call.index >= 0 ? Math.floor(call.index) : -1;
    const toolId = explicitId || (callIdx >= 0 ? `srvtoolu_oai_${callIdx}` : `srvtoolu_oai_${this.openAISyntheticToolSeq++}`);
    const actionType = ((call.action?.type ?? call.action?.action ?? '')).toLowerCase();
    if (actionType === 'read_link' || actionType === 'open_page' || actionType === 'find_in_page' ||
      call.name === 'deepseek_read_url' || call.type === 'deepseek_read_url') {
      return;
    }
    const queries: string[] = [];
    const rawQueries = call.action?.queries ?? call.queries ?? [];
    for (const q of rawQueries) {
      if (typeof q === 'string' && q.trim() && !queries.includes(q.trim())) {
        queries.push(q.trim());
      }
    }
    const singleQuery = call.action?.query ?? call.query;
    if (typeof singleQuery === 'string' && singleQuery.trim() && !queries.includes(singleQuery.trim())) {
      queries.push(singleQuery.trim());
    }
    const rawSources = call.sources ?? call.results ?? ev?.sources ?? ev?.results;
    const evType = typeof ev?.type === 'string' ? ev.type.toLowerCase() : '';
    const effectiveComplete = forceComplete || evType === 'call_completed';
    const rawStatus = (typeof call.status === 'string' && call.status.trim()
      ? call.status.trim()
      : (typeof ev?.status === 'string' ? ev.status.trim() : '')).toLowerCase();
    const status = !rawStatus && effectiveComplete ? 'completed' : rawStatus;
    const parsedItems: SyntheticSearchResultItem[] = [];
    if (Array.isArray(rawSources)) {
      for (const entry of rawSources) {
        const parsed = this.parseOpenAISourceEntry(entry);
        if (parsed) parsedItems.push(parsed);
      }
    }
    const shouldEmitResult = status === 'completed' || status === 'failed' || parsedItems.length > 0;
    this.emitOpenAISearchPair(toolId, queries, parsedItems, shouldEmitResult);
  }

  private finishOpenAI(): void {
    this.closeOpenAIThinkingBlock();
    if (this.openAIEmittedToolResultIds.size === 0) {
      if (this.openAIFallbackSources.length === 0 && this.openAICollectedAnnotations.length > 0) {
        for (const ann of this.openAICollectedAnnotations) {
          this.recordOpenAIFallbackSource(ann);
        }
      }
      if (this.openAIFallbackSources.length > 0) {
        const synthId = `srvtoolu_oai_synth_${this.openAISyntheticToolSeq++}`;
        this.emitOpenAISearchPair(synthId, [], this.openAIFallbackSources.slice(), true);
      }
    }
    if (this.openAIEmittedSynthetic) {
      const stopMsg: SyntheticMessageStopEvent = { type: 'message_stop' };
      this.emitAnthropicEvent(JSON.stringify(stopMsg));
    }
    this.done = true;
    if (!this.outcome.stopReason) this.outcome.stopReason = 'end_turn';
  }

  private closeGeminiThinkingBlock(): void {
    if (this.geminiThinkingBlockIndex < 0) {
      return;
    }
    const stopEvent: SyntheticStopEvent = {
      type: 'content_block_stop',
      index: this.geminiThinkingBlockIndex,
    };
    this.geminiThinkingBlockIndex = -1;
    this.emitAnthropicEvent(JSON.stringify(stopEvent));
  }

  private finishGemini(): void {
    this.closeGeminiThinkingBlock();
    const stopMsg: SyntheticMessageStopEvent = { type: 'message_stop' };
    this.emitAnthropicEvent(JSON.stringify(stopMsg));
    this.finishOpenAI();
  }

  private appendOpenAIPrefill(type: 'text' | 'thinking', text: string): void {
    if (!text) return;
    const index = this.prefillBlocks.length - 1;
    const previous = this.prefillBlocks[index];
    if (previous?.type === type) {
      this.prefillBlocks[index] = { type, text: previous.text + text, signature: previous.signature };
    } else {
      this.prefillBlocks.push({ type, text, signature: type === 'thinking' ? '' : undefined });
    }
  }

  completed(): boolean {
    return this.done;
  }

  // Match the Web client's SSE framing, including a CRLF split across chunks.
  private appendText(text: string): void {
    if (this.firstText && text) {
      text = text.replace(/^\uFEFF/, '');
      this.firstText = false;
    }
    this.pendingLine += text;
    let lineStart = 0;
    this.lineBreak.lastIndex = 0;
    let match = this.lineBreak.exec(this.pendingLine);
    while (match && !this.done) {
      if (match[0] === '\r' && this.lineBreak.lastIndex === this.pendingLine.length) {
        break;
      }
      this.readLine(this.pendingLine.slice(lineStart, match.index));
      lineStart = this.lineBreak.lastIndex;
      match = this.lineBreak.exec(this.pendingLine);
    }
    this.pendingLine = this.done ? '' : this.pendingLine.slice(lineStart);
  }

  private readLine(line: string): void {
    if (!line) {
      const lines = this.dataLines;
      const eventName = this.eventName;
      this.dataLines = [];
      this.eventName = '';
      if (lines.length) {
        this.dispatch(lines.join('\n'), eventName);
      }
      return;
    }
    const colon = line.indexOf(':');
    const field = colon < 0 ? line : line.slice(0, colon);
    let value = colon < 0 ? '' : line.slice(colon + 1);
    if (value.startsWith(' ')) {
      value = value.slice(1);
    }
    if (field === 'data') {
      this.dataLines.push(value);
    } else if (field === 'event') {
      this.eventName = value;
    }
  }

  private dispatch(data: string, eventName: string): void {
    if (this.protocol === 'anthropic') {
      this.dispatchAnthropic(data, eventName);
      return;
    }
    if (this.protocol === 'gemini') {
      this.dispatchGemini(data, eventName);
      return;
    }
    if (data.trim() === '[DONE]') {
      this.finishOpenAI();
      return;
    }
    let chunk: ChatChunk;
    try {
      chunk = JSON.parse(data) as ChatChunk;
    } catch {
      if (eventName === 'error') {
        throw new ChatStreamError('stream', data || '服务端报告了流式错误');
      }
      if (!data.trim() || eventName === 'ping') return;
      throw new ChatStreamError('protocol', '无法读取模型回复');
    }
    if (!isRecord(chunk)) {
      throw new ChatStreamError('protocol', '无法读取模型回复');
    }
    if (chunk.error || eventName === 'error') {
      const message = chunk.error?.message ?? chunk.message;
      throw new ChatStreamError('stream', typeof message === 'string' && message ? message : '服务端报告了流式错误');
    }
    if (chunk.usage) {
      const cachedRaw = chunk.usage.prompt_tokens_details?.cached_tokens ?? chunk.usage.prompt_cache_hit_tokens;
      const cached = typeof cachedRaw === 'number' && cachedRaw > 0 ? cachedRaw : undefined;
      this.recordUsage(chunk.usage.prompt_tokens ?? 0, chunk.usage.completion_tokens ?? 0, cached);
    }
    if (chunk.server_tool_event) {
      this.handleOpenAIServerToolEvent(chunk.server_tool_event, undefined, false);
    }
    if (Array.isArray(chunk.server_tool_calls)) {
      for (const call of chunk.server_tool_calls) {
        this.handleOpenAIServerToolEvent(undefined, call, true);
      }
    }
    if (Array.isArray(chunk.search_results)) {
      for (const entry of chunk.search_results) {
        const parsed = this.parseOpenAISourceEntry(entry);
        if (parsed) this.recordOpenAIFallbackSource(parsed);
      }
    }
    if (Array.isArray(chunk.citations)) {
      for (const entry of chunk.citations) {
        const parsed = this.parseOpenAISourceEntry(entry);
        if (parsed) this.recordOpenAIFallbackSource(parsed);
      }
    }
    const choice = chunk.choices?.[0];
    if (choice?.server_tool_event) {
      this.handleOpenAIServerToolEvent(choice.server_tool_event, undefined, false);
    }
    const finish = choice?.finish_reason;
    if (finish) {
      this.outcome.stopReason = finish === 'length' || finish === 'max_tokens' ? 'max_tokens' :
        finish === 'content_filter' || finish === 'refusal' ? 'refusal' :
        finish === 'tool_calls' || finish === 'function_call' ? 'tool_use' :
        finish === 'stop' || finish === 'end_turn' ? 'end_turn' : 'unknown';
    }
    const delta = choice?.delta;
    const serverCalls = delta?.server_tool_calls;
    if (Array.isArray(serverCalls)) {
      for (const call of serverCalls) {
        this.handleOpenAIServerToolEvent(undefined, call, true);
      }
    }
    const annotations = delta?.annotations;
    if (Array.isArray(annotations)) {
      for (const ann of annotations) {
        const u = (ann.url_citation?.url ?? ann.url ?? '').trim();
        if (u) {
          const t = (ann.url_citation?.title ?? ann.title ?? '').trim() || u;
          this.openAICollectedAnnotations.push({
            type: 'web_search_result',
            url: u,
            title: t,
            snippet: null,
            site_name: null,
            site_icon: null,
            page_age: null,
          });
        }
      }
    }
    const content = typeof delta?.content === 'string' ? delta.content : '';
    const reasoningValue = delta?.reasoning_content ?? delta?.reasoning;
    const reasoning = typeof reasoningValue === 'string' ? reasoningValue : '';
    if (reasoning) {
      if (this.openAIThinkingBlockIndex < 0) {
        this.openAIThinkingBlockIndex = this.openAINextBlockIndex++;
        const startBlock: SyntheticThinkingBlock = { type: 'thinking', thinking: '', signature: '' };
        const startEvent: SyntheticStartEvent = {
          type: 'content_block_start',
          index: this.openAIThinkingBlockIndex,
          content_block: startBlock,
        };
        this.openAIEmittedSynthetic = true;
        this.emitAnthropicEvent(JSON.stringify(startEvent));
      }
      const deltaPayload: SyntheticThinkingDelta = { type: 'thinking_delta', thinking: reasoning };
      const deltaEvent: SyntheticDeltaEvent = {
        type: 'content_block_delta',
        index: this.openAIThinkingBlockIndex,
        delta: deltaPayload,
      };
      this.emitAnthropicEvent(JSON.stringify(deltaEvent));
    }
    if (content) {
      this.closeOpenAIThinkingBlock();
    }
    if (content || reasoning) {
      this.receivedContent = true;
      this.appendOpenAIPrefill('thinking', reasoning);
      this.appendOpenAIPrefill('text', content);
      this.onDelta(content, reasoning, this.currentOutcome());
    }
  }

  private dispatchGemini(data: string, eventName: string): void {
    if (data.trim() === '[DONE]') {
      this.finishGemini();
      return;
    }
    let chunk: GeminiResponseChunk;
    try {
      chunk = JSON.parse(data) as GeminiResponseChunk;
    } catch {
      if (eventName === 'error') {
        throw new ChatStreamError('stream', data || '服务端报告了流式错误');
      }
      if (!data.trim() || eventName === 'ping') return;
      throw new ChatStreamError('protocol', '无法读取模型回复');
    }
    if (!isRecord(chunk)) {
      throw new ChatStreamError('protocol', '无法读取模型回复');
    }
    if (chunk.error || eventName === 'error') {
      const message = chunk.error?.message ?? chunk.message;
      throw new ChatStreamError('stream', typeof message === 'string' && message ? message : '服务端报告了流式错误');
    }
    if (chunk.usageMetadata) {
      const cand = chunk.usageMetadata.candidatesTokenCount ?? 0;
      const thought = chunk.usageMetadata.thoughtsTokenCount ?? 0;
      const cachedRaw = chunk.usageMetadata.cachedContentTokenCount;
      const cached = typeof cachedRaw === 'number' && cachedRaw > 0 ? cachedRaw : undefined;
      this.recordUsage(
        chunk.usageMetadata.promptTokenCount ?? 0,
        cand + thought,
        cached
      );
    }
    if (chunk.promptFeedback?.blockReason && (!chunk.candidates || chunk.candidates.length === 0)) {
      this.outcome.stopReason = 'refusal';
      this.onDelta('', '', this.currentOutcome());
      return;
    }
    const candidate = chunk.candidates?.[0];
    if (!candidate) {
      return;
    }
    const parts = candidate.content?.parts ?? [];
    for (const part of parts) {
      if (typeof part.text !== 'string' || !part.text) {
        continue;
      }
      if (part.thought === true) {
        this.receivedContent = true;
        if (this.geminiThinkingBlockIndex < 0) {
          this.geminiThinkingBlockIndex = this.geminiNextBlockIndex++;
          const startBlock: SyntheticThinkingBlock = { type: 'thinking', thinking: '', signature: '' };
          const startEvent: SyntheticStartEvent = {
            type: 'content_block_start',
            index: this.geminiThinkingBlockIndex,
            content_block: startBlock,
          };
          this.emitAnthropicEvent(JSON.stringify(startEvent));
        }
        const deltaPayload: SyntheticThinkingDelta = { type: 'thinking_delta', thinking: part.text };
        const deltaEvent: SyntheticDeltaEvent = {
          type: 'content_block_delta',
          index: this.geminiThinkingBlockIndex,
          delta: deltaPayload,
        };
        this.emitAnthropicEvent(JSON.stringify(deltaEvent));
        this.appendOpenAIPrefill('thinking', part.text);
        this.onDelta('', part.text, this.currentOutcome());
      } else {
        this.closeGeminiThinkingBlock();
        this.receivedContent = true;
        this.appendOpenAIPrefill('text', part.text);
        this.onDelta(part.text, '', this.currentOutcome());
      }
    }
    const grounding = candidate.groundingMetadata;
    if (grounding) {
      const newQueries: string[] = [];
      for (const query of grounding.webSearchQueries ?? []) {
        const trimmed = typeof query === 'string' ? query.trim() : '';
        if (trimmed && !this.geminiEmittedQueries.has(trimmed)) {
          this.geminiEmittedQueries.add(trimmed);
          newQueries.push(trimmed);
        }
      }
      const newResults: SyntheticSearchResultItem[] = [];
      for (const item of grounding.groundingChunks ?? []) {
        const uri = typeof item.web?.uri === 'string' ? item.web.uri.trim() : '';
        if (!uri || !/^https?:\/\//i.test(uri) || this.geminiEmittedSourceUrls.has(uri)) {
          continue;
        }
        this.geminiEmittedSourceUrls.add(uri);
        const title = typeof item.web?.title === 'string' && item.web.title.trim() ? item.web.title.trim() : uri;
        newResults.push({
          type: 'web_search_result',
          url: uri,
          title: title,
          snippet: null,
          site_name: null,
          site_icon: null,
          page_age: null,
        });
      }
      if (newQueries.length > 0 || newResults.length > 0) {
        this.closeGeminiThinkingBlock();
        this.geminiSearchCount += 1;
        const callId = `gemini-search-${this.geminiSearchCount}`;
        const callIndex = this.geminiNextBlockIndex++;
        const searchInput: SyntheticSearchInput = {
          action: 'search',
          queries: newQueries.length > 0 ? newQueries : ['Google Search'],
        };
        const callBlock: SyntheticSearchCallBlock = {
          type: 'server_tool_use',
          id: callId,
          name: 'deepseek_web_search',
          kind: 'search',
          input: searchInput,
        };
        const callStart: SyntheticStartEvent = {
          type: 'content_block_start',
          index: callIndex,
          content_block: callBlock,
        };
        const callStop: SyntheticStopEvent = { type: 'content_block_stop', index: callIndex };
        this.emitAnthropicEvent(JSON.stringify(callStart));
        this.emitAnthropicEvent(JSON.stringify(callStop));

        const resultIndex = this.geminiNextBlockIndex++;
        const resultBlock: SyntheticSearchResultBlock = {
          type: 'web_search_tool_result',
          tool_use_id: callId,
          kind: 'search',
          content: newResults,
        };
        const resultStart: SyntheticStartEvent = {
          type: 'content_block_start',
          index: resultIndex,
          content_block: resultBlock,
        };
        const resultStop: SyntheticStopEvent = { type: 'content_block_stop', index: resultIndex };
        this.emitAnthropicEvent(JSON.stringify(resultStart));
        this.emitAnthropicEvent(JSON.stringify(resultStop));
      }
    }
    const finish = candidate.finishReason;
    if (finish) {
      if (finish === 'MAX_TOKENS') {
        this.outcome.stopReason = 'max_tokens';
      } else if (finish === 'SAFETY' || finish === 'RECITATION' || finish === 'BLOCKLIST' ||
        finish === 'PROHIBITED_CONTENT' || finish === 'SPII' || finish === 'IMAGE_SAFETY') {
        this.outcome.stopReason = 'refusal';
        this.onDelta('', '', this.currentOutcome());
      } else {
        this.outcome.stopReason = finish === 'STOP' ? 'end_turn' : 'unknown';
      }
    }
  }

  private dispatchAnthropic(data: string, eventName: string): void {
    let event: AnthropicDeltaEvent;
    try {
      event = JSON.parse(data) as AnthropicDeltaEvent;
    } catch {
      if (eventName === 'error') throw new ChatStreamError('stream', data);
      if (!data.trim() || eventName === 'ping') return;
      throw new ChatStreamError('protocol', '无法读取模型回复');
    }
    if (typeof event?.error?.message === 'string') {
      throw new ChatStreamError('stream', event.error.message);
    }
    if (eventName === 'error') {
      throw new ChatStreamError('stream', data);
    }
    if (!isRecord(event)) return;
    if (event.type === 'error') {
      throw new ChatStreamError('stream',
        typeof event.message === 'string' && event.message ? event.message : '服务端报告了流式错误');
    }
    if (event.type === 'message_stop') {
      this.done = true;
      this.openBlocks.clear();
      this.emitAnthropicEvent(data);
      return;
    }
    const delta = event.delta;
    if (event.type === 'message_delta') {
      if (event.usage) {
        const cacheRead = event.usage.cache_read_input_tokens;
        const inTok = (event.usage.input_tokens ?? 0) +
          (event.usage.cache_creation_input_tokens ?? 0) +
          (cacheRead ?? 0);
        this.recordUsage(inTok, event.usage.output_tokens ?? 0, cacheRead);
      }
      const reason = delta?.stop_reason;
      if (typeof reason === 'string' && ANTHROPIC_STOP_REASONS.has(reason)) {
        this.outcome.stopReason = reason;
        if (!this.outcome.title && (reason === 'end_turn' || reason === 'max_tokens') &&
          typeof delta?.title === 'string') {
          const title = delta.title.trim();
          if (title) {
            this.outcome.title = title;
            this.onTitle?.(title);
          }
        }
        this.emitAnthropicEvent(data);
      }
      return;
    }
    if (event.type === 'message_start') {
      if (isRecord(event.message)) {
        const started = event.message as AnthropicStartedMessage;
        if (started.usage) {
          const cacheRead = started.usage.cache_read_input_tokens;
          const inTok = (started.usage.input_tokens ?? 0) +
            (started.usage.cache_creation_input_tokens ?? 0) +
            (cacheRead ?? 0);
          this.recordUsage(inTok, started.usage.output_tokens ?? 0, cacheRead);
        }
        this.emitAnthropicEvent(data);
      }
      return;
    }
    const index = event.index ?? -1;
    if (!Number.isSafeInteger(index) || index < 0) return;
    switch (event.type) {
      case 'content_block_start': {
        const block = event.content_block;
        if (block && validAnthropicStart(block)) {
          this.startAnthropicBlock(index, block, data);
        }
        break;
      }
      case 'content_block_delta':
        if (delta) this.applyAnthropicDelta(index, delta, data);
        break;
      case 'content_block_stop':
        if (this.openBlocks.delete(index)) this.emitAnthropicEvent(data);
        break;
    }
  }

  private startAnthropicBlock(index: number, block: AnthropicStartedBlock, data: string): void {
    this.receivedContent = true;
    const open: OpenAnthropicBlock = { kind: block.type ?? '', prefillIndex: -1 };
    if (block.type === 'thinking') {
      this.outcome.thinkingSignature = typeof block.signature === 'string' ? block.signature : '';
      open.prefillIndex = this.prefillBlocks.length;
      this.prefillBlocks.push({ type: 'thinking', text: block.thinking ?? '', signature: this.outcome.thinkingSignature });
    } else if (block.type === 'text') {
      open.prefillIndex = this.prefillBlocks.length;
      this.prefillBlocks.push({ type: 'text', text: block.text ?? '' });
    } else {
      this.outcome.canPrefill = false;
      if (block.type !== 'tool_use') this.prefillBlocks.push({ type: 'separator', text: '' });
    }
    this.openBlocks.set(index, open);
    this.emitAnthropicEvent(data);
    if (block.type === 'text') {
      if (block.text) this.onDelta(block.text, '');
    } else if (block.type === 'thinking') {
      if (block.thinking) this.onDelta('', block.thinking);
    }
  }

  private applyAnthropicDelta(index: number, delta: AnthropicEventDelta, data: string): void {
    const open = this.openBlocks.get(index);
    if (!open) return;
    if (open.kind === 'text') {
      if (delta.type === 'text_delta' && typeof delta.text === 'string') {
        const previous = this.prefillBlocks[open.prefillIndex];
        this.prefillBlocks[open.prefillIndex] = { type: 'text', text: previous.text + delta.text };
        this.emitAnthropicEvent(data);
        if (delta.text) this.onDelta(delta.text, '');
      } else if (delta.type === 'citations_delta' && delta.citation?.type === 'web_search_result_location' &&
        typeof delta.citation.url === 'string' &&
        nullableString(delta.citation.title)) {
        this.emitAnthropicEvent(data);
      }
    } else if (open.kind === 'thinking') {
      const previous = this.prefillBlocks[open.prefillIndex];
      if (delta.type === 'thinking_delta' && typeof delta.thinking === 'string') {
        this.prefillBlocks[open.prefillIndex] = {
          type: 'thinking', text: previous.text + delta.thinking, signature: previous.signature,
        };
        this.emitAnthropicEvent(data);
        if (delta.thinking) this.onDelta('', delta.thinking);
      } else if (delta.type === 'signature_delta' && typeof delta.signature === 'string') {
        this.outcome.thinkingSignature += delta.signature;
        this.prefillBlocks[open.prefillIndex] = {
          type: 'thinking', text: previous.text, signature: (previous.signature ?? '') + delta.signature,
        };
        this.emitAnthropicEvent(data);
      }
    } else if (open.kind === 'server_tool_use' && delta.type === 'input_json_delta' && typeof delta.partial_json === 'string') {
      this.emitAnthropicEvent(data);
    }
  }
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

function anthropicMessage(message: NativeChatMessage): AnthropicChatMessage {
  if (message.role === 'assistant') {
    return { role: 'assistant', content: historicalAssistantBlocks(message, message.readLinks ?? []) ?? message.content };
  }
  if (!message.files?.length || message.role !== 'user') {
    return { role: message.role, content: message.content };
  }
  const blocks: AnthropicContentBlock[] = [];
  for (const file of message.files) {
    if (file.isImage && !file.serverId && file.dataUrl) {
      const inlineData = parseDataUrlInlineData(file.dataUrl);
      if (inlineData) {
        blocks.push({
          type: 'image',
          source: { type: 'base64', media_type: inlineData.mimeType, data: inlineData.data },
        });
        continue;
      }
    }
    if (file.serverId) {
      blocks.push({
        type: file.isImage ? 'image' : 'document',
        source: { type: 'file', file_id: file.serverId },
      });
    }
  }
  if (message.content) {
    blocks.push({ type: 'text', text: message.content });
  }
  return { role: message.role, content: blocks.length > 0 ? blocks : message.content };
}

export class NativeChatClient {
  private settleRequest?: (error?: Error | NativeModelError) => void;

  cancel(): void {
    this.settleRequest?.();
  }

  async send(config: NativeChatConfig, messages: NativeChatMessage[],
    onDelta: ReplyDeltaCallback,
    onAnthropicEvent?: (data: string, outcome: NativeReplyOutcome) => void,
    onTitle?: (title: string) => void): Promise<NativeReplyOutcome> {
    this.cancel();
    const apiKey = config.apiKey.trim();
    const accountToken = config.accountToken?.trim() ?? '';
    const protocol: 'openai' | 'anthropic' | 'gemini' = accountToken ? 'anthropic' : (config.protocol ?? 'openai');
    const model = (accountToken ? 'deepseek-flash' : config.model).trim();
    if (!model) {
      throw new Error('请输入模型名称');
    }
    const endpoint = accountToken
      ? `${DEEPSEEK_ACCOUNT_ORIGIN}/anthropic/v1/messages`
      : protocol === 'anthropic'
        ? resolveAnthropicEndpoint(config.baseUrl)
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
      if (protocol === 'anthropic') headers['x-api-key'] = apiKey;
      else if (protocol === 'gemini') headers['x-goog-api-key'] = apiKey;
      else headers['authorization'] = `Bearer ${apiKey}`;
    }
    let body: ChatRequestBody | AnthropicRequestBody | GeminiRequestBody;
    if (protocol === 'anthropic') {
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
      const anthropicMessages = messages.map<AnthropicChatMessage>(anthropicMessage);
      const prefill = config.prefill;
      const blocks = prefill ? anthropicPrefillContent(prefill, config.thinking === true) : [];
      if (blocks.length) anthropicMessages.push({ role: 'assistant', content: blocks });
      body = {
        model: model,
        system: config.system ?? DEFAULT_DEEPSEEK_SYSTEM,
        messages: anthropicMessages,
        stream: true,
        thinking: { type: config.thinking ? 'enabled' : 'disabled' },
        safety_check: { level: extended ? 'high' : 'low' },
        tools: extended ? tools : undefined,
        title: extended && config.requestTitle ? { enabled: true } : undefined,
      } as AnthropicRequestBody;
    } else if (protocol === 'gemini') {
      const contents: GeminiContent[] = [];
      for (const message of messages) {
        if (message.role === 'user') {
          const parts: GeminiPart[] = [];
          const inlineTexts: string[] = [];
          for (const file of message.files ?? []) {
            if (file.dataUrl) {
              const inlineData = parseDataUrlInlineData(file.dataUrl);
              if (inlineData) {
                parts.push({ inlineData: inlineData });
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
      if (includeThinking) {
        const thinkingCfg: GeminiThinkingConfig = { includeThoughts: true };
        geminiBody.generationConfig = { thinkingConfig: thinkingCfg };
      }
      const enableSearch = config.geminiEnableSearch !== undefined
        ? config.geminiEnableSearch
        : (config.search === true);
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
          for (const file of message.files ?? []) {
            if (file.serverId) {
              if (fileStyle === 'openai-nested') {
                const nested: OpenAIFileRefNested = { file_id: file.serverId };
                mediaParts.push({ type: 'file', file: nested });
              } else {
                mediaParts.push({ type: 'file', file_id: file.serverId });
              }
            } else if (file.isImage && file.dataUrl) {
              const imgUrl: OpenAIImageUrl = { url: file.dataUrl };
              mediaParts.push({ type: 'image_url', image_url: imgUrl });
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
      if (prefill) {
        const text = prefill.blocks === undefined ?
          (hasPrefillContent(prefill, config.thinking === true) ? prefill.text : '') :
          openAIAssistantText(anthropicPrefillContent(prefill, config.thinking === true));
        if (text) openAIMessages.push({ role: 'assistant', content: text });
      }
      const includeThinking = config.openAIIncludeThinking !== undefined
        ? config.openAIIncludeThinking
        : (isRankAINativeHost(config.baseUrl) || isDeepSeekOfficialNativeHost(config.baseUrl));
      const searchMode: NativeOpenAISearchMode = config.openAISearchMode ?? 'none';
      const chatBody: ChatRequestBody = {
        model: model,
        messages: openAIMessages,
        stream: true,
      };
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
      const settle = (error?: Error | NativeModelError): void => {
        if (this.settleRequest !== settle) {
          return;
        }
        this.settleRequest = undefined;
        try {
          request.destroy();
        } catch {
          // Destruction can race with the system closing the connection.
        }
        if (error) {
          reject(error);
        } else {
          resolve(stream.currentOutcome());
        }
      };
      const stream = new ChatStream((content: string, reasoning: string, outcome?: NativeReplyOutcome): void => {
        if (this.settleRequest === settle) {
          if (outcome) onDelta(content, reasoning, outcome);
          else onDelta(content, reasoning);
        }
      }, protocol, (data: string, outcome: NativeReplyOutcome): void => {
        if (this.settleRequest === settle) onAnthropicEvent?.(data, outcome);
      }, (title: string): void => {
        if (this.settleRequest === settle && config.requestTitle) {
          onTitle?.(title);
        }
      });
      const errorBody = new Uint8Array(MAX_ERROR_BODY_BYTES);
      let errorBodyLength = 0;
      let streamError: ChatStreamError | undefined;
      let responseHead: StreamResponseHead | undefined;
      let pendingChunks: ArrayBuffer[] = [];
      let pendingBytes = 0;
      let overflowed = false;
      const fail = (kind: NativeModelErrorKind, message: string, status: number,
        receivedContent: boolean = stream.receivedContent): void => {
        settle(new NativeModelError(message, status, receivedContent, apiKey, accountToken, kind));
      };
      const failHttp = (status: number): void => {
        const message = httpErrorMessage(errorBody.subarray(0, errorBodyLength), `服务端请求失败 (HTTP ${status})`);
        fail('http', message, status);
      };
      const consume = (bytes: ArrayBuffer): void => {
        if (this.settleRequest !== settle || streamError || !responseHead?.stream ||
          (responseHead.status !== 0 && !successfulStatus(responseHead.status))) {
          return;
        }
        try {
          stream.push(bytes);
          if (stream.completed() && successfulStatus(responseHead.status)) {
            settle();
          }
        } catch (error) {
          streamError = error instanceof ChatStreamError ? error :
            new ChatStreamError('protocol', error instanceof Error ? error.message : '无法读取模型回复');
          if (successfulStatus(responseHead.status)) {
            fail(streamError.kind, streamError.message, responseHead.status);
          }
        }
      };
      this.settleRequest = settle;
      try {
        request.on('headersReceive', (headers: Object): void => {
          if (this.settleRequest !== settle || !isRecord(headers)) return;
          const head = streamResponseHead(headers);
          if (head.interim) return;
          responseHead = head;
          if (head.stream && overflowed) {
            streamError = new ChatStreamError('protocol', '无法读取模型回复');
          }
          for (const bytes of pendingChunks) consume(bytes);
          pendingChunks = [];
          pendingBytes = 0;
        });
        request.on('dataReceive', (bytes: ArrayBuffer): void => {
          if (this.settleRequest !== settle) {
            return;
          }
          const copied = Math.min(MAX_ERROR_BODY_BYTES - errorBodyLength, bytes.byteLength);
          if (copied > 0) {
            errorBody.set(new Uint8Array(bytes, 0, copied), errorBodyLength);
            errorBodyLength += copied;
          }
          if (responseHead) {
            consume(bytes);
          } else if (!overflowed) {
            pendingBytes += bytes.byteLength;
            if (pendingBytes <= MAX_BYTES_AWAITING_HEADERS) {
              pendingChunks.push(bytes);
            } else {
              overflowed = true;
              pendingChunks = [];
            }
          }
        });
        request.requestInStream(endpoint, options).then((status: number): void => {
          if (this.settleRequest !== settle) {
            return;
          }
          if (!successfulStatus(status)) {
            failHttp(status);
            return;
          }
          if (!responseHead?.stream) {
            const message = httpErrorMessage(errorBody.subarray(0, errorBodyLength), '服务器未返回流式回复');
            fail('protocol', message, status);
            return;
          }
          if (streamError) {
            fail(streamError.kind, streamError.message, status);
            return;
          }
          try {
            stream.end();
            settle();
          } catch (error) {
            const message = error instanceof Error ? error.message : '无法读取模型回复';
            const kind = error instanceof ChatStreamError ? error.kind : 'protocol';
            fail(kind, message, status);
          }
        }, (error: BusinessError): void => {
          if (this.settleRequest !== settle) return;
          const status = responseHead?.status ?? 0;
          if (status !== 0 && !successfulStatus(status)) {
            failHttp(status);
          } else if (streamError) {
            fail(streamError.kind, streamError.message, status);
          } else if (responseHead?.stream && stream.completed()) {
            // A valid terminal frame already ended the reply. NetStack may report a later socket reset.
            settle();
          } else if (responseHead) {
            fail('protocol', error.message || '无法读取模型回复', status);
          } else {
            fail('network', `无法连接模型服务 (${error.code})`, 0);
          }
        });
      } catch {
        settle(new Error('无法发起模型请求'));
      }
    });
  }
}
