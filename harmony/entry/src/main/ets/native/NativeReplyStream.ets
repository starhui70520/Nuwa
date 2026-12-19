/**
 * 模块职责：实现无 UI 与无网络句柄耦合的跨协议（OpenAI 兼容 / Anthropic 兼容 / Google Gemini）SSE 流式响应帧解码与统一状态归一解析器（`NativeReplyStream`）。
 * 调用链与依赖：
 * - 上游由 `NativeChatClient.ets` 为每次流式 HTTP 请求单独创建一个 `NativeReplyStream` 实例，逐块推入字节（`push`）并在流结束时调用 `end()`，同时将归一化的 Anthropic 兼容事件转发给 `NativeToolTimeline.ets`、`NativeChatSources.ets` 与 `NativeReadLinks.ets`；
 * - 下游仅依赖 `@kit.ArkTS` `util.TextDecoder`、`NativeRequestUsage.ets` 与 `NativeReplyPrefill.ets`。
 * 核心约束：
 * 1. 跨块 UTF-8 与 CRLF 安全：采用 `{ stream: true }` 流式 UTF-8 解码，且当块末尾恰好停在 `\r` 时暂缓切行等待下一块首字符，确保跨 TCP 分片的 `\r\n` 空行事件帧边界绝不误拆。
 * 2. 严防静默截断伪装完成：TCP EOF 本身绝不等同于正常结束；若流关闭时既未收到 `[DONE]` / `message_stop` 终结帧也无明确 `stopReason`，强制抛出 `NativeReplyStreamError('interrupted')`，防止不完整回复被当作完整轮次落盘或污染记忆压缩。
 * 3. 多协议工具与思考事件合成：将 OpenAI（`reasoning_content`、`server_tool_event`、`annotations`）与 Gemini（`thought: true`、`groundingMetadata`）的思考及联网检索动态合成为标准 Anthropic `content_block_*` JSON 事件流，使上层时间线与信源模块无需感知底层协议差异。
 */
import { util } from '@kit.ArkTS';
import type { NativeMessageUsage } from './NativeRequestUsage';
import type { NativePrefillBlock } from './NativeReplyPrefill';

/** 流式回复解析完成（或增量快照）时的归一化结果摘要（停止原因、可否续写、思考签名、预填充块、自动生成标题及 Token 用量）。 */
export interface NativeReplyOutcome {
  stopReason: string;
  canPrefill: boolean;
  thinkingSignature: string;
  prefillBlocks?: NativePrefillBlock[];
  title?: string;
  usage?: NativeMessageUsage;
}

/** 每次收到正文或思考增量文本（以及状态变更）时触发的流式回调签名。 */
export type ReplyDeltaCallback = (content: string, reasoning: string, outcome?: NativeReplyOutcome) => void;

/** 模型请求或流式解析阶段的错误分类枚举。 */
export type NativeModelErrorKind = 'http' | 'stream' | 'network' | 'interrupted' | 'protocol';

const ANTHROPIC_STOP_REASONS: Set<string> = new Set<string>([
  'end_turn', 'max_tokens', 'tool_use', 'refusal', 'pause_turn', 'stop_sequence',
]);
const ANTHROPIC_SEARCH_KINDS: Set<string> = new Set<string>(['search', 'deep_search', 'image_search', 'deep_image_search']);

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

interface GeminiResponsePart {
  text?: string;
  thought?: boolean;
}

interface GeminiResponseContent {
  parts?: GeminiResponsePart[];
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
  content?: GeminiResponseContent;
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
  query?: string;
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

/** 流式帧格式损坏、服务端返回 `error` 事件或连接未正常完结提前断开时抛出的流解析异常。 */
export class NativeReplyStreamError extends Error {
  readonly kind: NativeModelErrorKind;

  constructor(kind: NativeModelErrorKind, message: string) {
    super(message);
    this.kind = kind;
  }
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

/**
 * 单次模型响应专用的多协议 SSE 流解析状态机（严禁跨请求复用）。
 */
// One parser per response. No UI, HTTP handles, request body or credentials enter this module.
export class NativeReplyStream {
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
  receivedEvent: boolean = false;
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

  /** 推入一段新接收到的网络字节块，流式解码 UTF-8 并按 SSE 行协议触发增量回调。 */
  push(bytes: ArrayBuffer): void {
    if (this.done) return;
    this.appendText(this.decoder.decodeToString(new Uint8Array(bytes), { stream: true }));
  }

  /**
   * 标记底层字节流到达 EOF：排空残留半行与未派发事件，强校验流已收到合法终结标志后返回最终 `NativeReplyOutcome`（否则抛出 `interrupted` 异常）。
   */
  end(): NativeReplyOutcome {
    if (this.done) return this.currentOutcome();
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
      throw new NativeReplyStreamError('interrupted', '');
    }
    if (!this.done && this.protocol === 'gemini') this.finishGemini();
    if (!this.done && this.protocol === 'openai') this.finishOpenAI();
    return this.currentOutcome();
  }

  /** 生成当前已累积回复状态结果的安全浅拷贝快照（若属于 `refusal` 拒答则清空可续写预填充块）。 */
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
    this.outcome.canPrefill = false;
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
      this.receivedEvent = true;
      this.dataLines.push(value);
    } else if (field === 'event') {
      this.receivedEvent = true;
      this.eventName = value;
    }
  }

  private dispatch(data: string, eventName: string): void {
    // Metadata, title, usage, tool and empty delta frames also mean the server started the stream.
    this.receivedEvent = true;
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
        throw new NativeReplyStreamError('stream', data || '服务端报告了流式错误');
      }
      if (!data.trim() || eventName === 'ping') return;
      throw new NativeReplyStreamError('protocol', '无法读取模型回复');
    }
    if (!isRecord(chunk)) {
      throw new NativeReplyStreamError('protocol', '无法读取模型回复');
    }
    if (chunk.error || eventName === 'error') {
      const message = chunk.error?.message ?? chunk.message;
      throw new NativeReplyStreamError('stream', typeof message === 'string' && message ? message : '服务端报告了流式错误');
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
        throw new NativeReplyStreamError('stream', data || '服务端报告了流式错误');
      }
      if (!data.trim() || eventName === 'ping') return;
      throw new NativeReplyStreamError('protocol', '无法读取模型回复');
    }
    if (!isRecord(chunk)) {
      throw new NativeReplyStreamError('protocol', '无法读取模型回复');
    }
    if (chunk.error || eventName === 'error') {
      const message = chunk.error?.message ?? chunk.message;
      throw new NativeReplyStreamError('stream', typeof message === 'string' && message ? message : '服务端报告了流式错误');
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
        this.outcome.canPrefill = false;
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
      if (eventName === 'error') throw new NativeReplyStreamError('stream', data);
      if (!data.trim() || eventName === 'ping') return;
      throw new NativeReplyStreamError('protocol', '无法读取模型回复');
    }
    if (typeof event?.error?.message === 'string') {
      throw new NativeReplyStreamError('stream', event.error.message);
    }
    if (eventName === 'error') {
      throw new NativeReplyStreamError('stream', data);
    }
    if (!isRecord(event)) return;
    if (event.type === 'error') {
      throw new NativeReplyStreamError('stream',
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
        // Normalize official web-search events to the same local timeline format as other transports.
        let normalized = data;
        if (block?.type === 'server_tool_use' && block.name === 'web_search' && !block.kind) {
          const searchInput = block.input;
          const query = typeof searchInput?.query === 'string' ? searchInput.query.trim() : '';
          const listed: string[] = [];
          const queries = searchInput?.queries;
          if (Array.isArray(queries)) {
            for (const item of queries) {
              if (typeof item === 'string' && item.trim()) listed.push(item);
            }
          }
          block.name = 'deepseek_web_search';
          block.kind = 'search';
          if (query) {
            block.input = { action: 'search', queries: [query] };
          } else if (listed.length > 0) {
            block.input = { action: 'search', queries: listed };
          } else {
            block.input = {};
          }
          normalized = JSON.stringify(event);
        } else if (block?.type === 'web_search_tool_result' && !block.kind) {
          block.kind = 'search';
          normalized = JSON.stringify(event);
        }
        if (block && validAnthropicStart(block)) {
          this.startAnthropicBlock(index, block, normalized);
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
