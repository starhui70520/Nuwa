/**
 * 模块职责：解析并聚合 AI 流式回复（SSE `content_block_*` 事件）中的联网搜索工具结果、网页抓取元数据与正文引用角标（Citations）。
 * 调用链与依赖：上游由 `NativeReplyStream.ets` 在消费 SSE 数据帧时逐条调用 `apply(rawSseData)`，并由 `NativeChatStorage.ets`、`NativeMarkdown.ets` 及信源面板消费 `NativeChatSource` / `NativeChatCitation`；下游仅依赖 `@kit.ArkTS` 的 `url` 标准库校验 URL。
 * 核心约束：
 * 1. URL 安全边界：仅允许无用户名/密码凭证、无控制字符与反斜杠、长度 <= 4096 的 `http:` / `https:` 地址。
 * 2. 资源上限保护：单条 SSE 事件上限 4 MiB，信源总数上限 256，工具块上限 1024，文本块上限 4096，防止恶意或异常流撑爆内存。
 * 3. 编号对齐约束：与 Android 端保持一致，优先按 `server_tool_use` 调用顺序为工具返回的信源分配 1-based `index`，随后合并续写前序信源，最后分配纯角标引用的信源（工具信源到达后可能触发既有角标重编号）。
 */
import { url } from '@kit.ArkTS';

/** 单条联网检索或网页阅读信源的标准化展示模型。 */
export interface NativeChatSource {
  index: number;
  url: string;
  title: string;
  siteName: string;
  snippet: string | null;
  publishedAt: string | null;
  siteIcon: string | null;
  searchResult: boolean;
  searchOrder?: number;
}

/** 正文字符偏移量到信源 1-based 编号的引用角标锚点。 */
export interface NativeChatCitation {
  offset: number;
  sourceIndex: number;
}

interface RawCitation {
  type?: string;
  url?: string;
  title?: string | null;
}

interface RawSearchItem {
  type?: string;
  url?: string;
  title?: string;
  snippet?: string | null;
  site_name?: string | null;
  site_icon?: string | null;
  favicon?: string | null;
  page_age?: string | null;
}

interface RawPageTitle {
  title?: string | null;
}

interface RawWebPage {
  type?: string;
  url?: string;
  published_at?: string | null;
  content?: RawPageTitle;
}

interface RawToolInput {
  action?: string;
  query?: string;
  queries?: string[];
  url?: string;
  pattern?: string;
}

interface RawBlock {
  type?: string;
  text?: string;
  citations?: RawCitation[];
  id?: string;
  kind?: string;
  name?: string;
  input?: RawToolInput;
  tool_use_id?: string;
  content?: RawSearchItem[] | RawWebPage;
}

interface RawDelta {
  type?: string;
  text?: string;
  citation?: RawCitation;
}

interface RawEvent {
  type?: string;
  index?: number;
  content_block?: RawBlock;
  delta?: RawDelta;
}

interface SourceSeed {
  url: string;
  title: string;
  host: string;
  siteName: string;
  snippet: string | null;
  publishedAt: string | null;
  siteIcon: string | null;
}

interface ToolResults {
  kind: string;
  searchResult: boolean;
  seeds: SourceSeed[];
}

interface CitationText {
  order: number;
  length: number;
  lastContentEnd: number;
  seeds: Map<string, SourceSeed>;
  offsets: Map<string, number>;
}

interface SourcesView {
  sources: NativeChatSource[];
  citations: NativeChatCitation[];
}

const MAX_EVENT_LENGTH = 4 * 1024 * 1024;
const MAX_SOURCES = 256;
const MAX_TOOL_BLOCKS = 1_024;
const MAX_TEXT_BLOCKS = 4_096;
const SEARCH_KINDS = ['search', 'deep_search', 'image_search', 'deep_image_search'];

/**
 * 严格校验并解析候选信源 URL，拒绝非 HTTP(S)、超长、含控制字符/反斜杠或内嵌账号密码的地址。
 */
function parseSourceUrl(value?: string | null): url.URL | undefined {
  if (typeof value !== 'string') {
    return undefined;
  }
  const candidate = value.trim();
  if (candidate.length > 4_096 || !/^https?:\/\//i.test(candidate) || /[\u0000-\u001f\u007f\\]/.test(candidate)) {
    return undefined;
  }
  try {
    const parsed = url.URL.parseURL(candidate);
    if ((parsed.protocol === 'https:' || parsed.protocol === 'http:') && parsed.hostname &&
      !parsed.username && !parsed.password) {
      return parsed;
    }
  } catch {
    // Invalid source addresses are omitted.
  }
  return undefined;
}

/**
 * 校验并返回安全的信源 URL 字符串；若地址不合法则返回空字符串。
 */
export function safeNativeSourceUrl(value?: string | null): string {
  return parseSourceUrl(value) && typeof value === 'string' ? value.trim() : '';
}

/**
 * 从信源列表中筛选出属于搜索结果（`searchResult === true`）的条目，并按 `searchOrder` 升序排列。
 */
export function nativeSearchResults(sources: NativeChatSource[]): NativeChatSource[] {
  return sources.filter((source: NativeChatSource): boolean => source.searchResult)
    .sort((left: NativeChatSource, right: NativeChatSource): number =>
      (left.searchOrder ?? Number.MAX_SAFE_INTEGER) - (right.searchOrder ?? Number.MAX_SAFE_INTEGER));
}

function clean(value: string | null | undefined, limit: number): string {
  return typeof value === 'string' ? value.trim().slice(0, limit) : '';
}

function nullableString(value?: string | null): boolean {
  return value === undefined || value === null || typeof value === 'string';
}

function sourceSeed(value?: string, title?: string | null, publishedAt?: string | null,
  metadata?: RawSearchItem): SourceSeed | undefined {
  const parsed = parseSourceUrl(value);
  if (!parsed || typeof value !== 'string') {
    return undefined;
  }
  const address = value.trim();
  const host = parsed.hostname.replace(/^www\./i, '');
  const primaryIcon = safeNativeSourceUrl(metadata?.site_icon) || safeNativeSourceUrl(metadata?.favicon);
  const fallbackIcon = parsed.hostname ? `https://${parsed.hostname}/favicon.ico` : '';
  return {
    url: address,
    title: clean(title, 320) || address,
    host: host,
    siteName: clean(metadata?.site_name, 120) || host,
    snippet: clean(metadata?.snippet, 1_600) || null,
    publishedAt: clean(publishedAt, 120) || null,
    siteIcon: primaryIcon || fallbackIcon || null,
  };
}

function citationSeed(citation?: RawCitation): SourceSeed | undefined {
  return citation?.type === 'web_search_result_location' && nullableString(citation.title) ?
    sourceSeed(citation.url, citation.title) : undefined;
}

function validToolId(id?: string): boolean {
  return typeof id === 'string' && id.length > 0 && id.length <= 160;
}

function emptyToolInput(input?: RawToolInput): boolean {
  if (!input) return true;
  if (Object.keys(input).length === 0) return true;
  return input.action === 'search' && Array.isArray(input.queries) && input.queries.length === 0 &&
    typeof input.query !== 'string' && !input.url && !input.pattern;
}

function toolIdentity(block: RawBlock): boolean {
  return validToolId(block.id) &&
    (block.name === 'deepseek_web_search' || block.name === 'deepseek_read_url') &&
    (SEARCH_KINDS.includes(block.kind ?? '') || block.kind === 'read_link');
}

function toolUse(block: RawBlock): boolean {
  if (!validToolId(block.id) || (block.name !== 'deepseek_web_search' && block.name !== 'deepseek_read_url') ||
    (!SEARCH_KINDS.includes(block.kind ?? '') && block.kind !== 'read_link') || !block.input) {
    return false;
  }
  switch (block.input.action) {
    case 'search':
      return Array.isArray(block.input.queries) &&
        block.input.queries.every((query: string): boolean => typeof query === 'string');
    case 'open_page':
    case 'read_link':
      return typeof block.input.url === 'string';
    case 'find_in_page':
      return typeof block.input.url === 'string' && typeof block.input.pattern === 'string';
    default:
      return false;
  }
}

function toolResult(block: RawBlock): ToolResults | undefined {
  const kind = block.kind;
  if (!kind || !validToolId(block.tool_use_id)) {
    return undefined;
  }
  const content = block.content;
  if (block.type === 'web_search_tool_result' && SEARCH_KINDS.includes(kind) && Array.isArray(content)) {
    const seeds: SourceSeed[] = [];
    for (const item of (content as RawSearchItem[])) {
      if (item?.type !== 'web_search_result' || typeof item.title !== 'string' || !nullableString(item.site_name) ||
        !nullableString(item.site_icon) || !nullableString(item.snippet) || !nullableString(item.page_age)) {
        continue;
      }
      const seed = sourceSeed(item.url, item.title, item.page_age, item);
      if (seed) {
        seeds.push(seed);
        if (seeds.length >= MAX_SOURCES) {
          break;
        }
      }
    }
    return { kind: kind, searchResult: true, seeds: seeds };
  }
  if (block.type === 'web_fetch_tool_result' && (kind === 'deep_search' || kind === 'read_link') &&
    content && !Array.isArray(content)) {
    const page = content as RawWebPage;
    const seed = page.type === 'web_fetch_result' && page.content && nullableString(page.content.title) &&
      nullableString(page.published_at) ? sourceSeed(page.url, page.content.title, page.published_at) : undefined;
    return { kind: kind, searchResult: false, seeds: seed && kind === 'deep_search' ? [seed] : [] };
  }
  return undefined;
}

function indexOfEvent(index?: number): number | undefined {
  return index !== undefined && Number.isSafeInteger(index) && index >= 0 ? index : undefined;
}

function appendText(block: CitationText, content: string): void {
  const trimmed = content.trimEnd().length;
  if (trimmed > 0) {
    block.lastContentEnd = block.length + trimmed;
  }
  block.length += content.length;
}

function setCitation(block: CitationText, citation: SourceSeed): boolean {
  const previous = block.seeds.get(citation.url);
  if (previous && (previous.title !== previous.url || previous.title === citation.title)) {
    return false;
  }
  if (!previous && block.seeds.size >= MAX_SOURCES) {
    return false;
  }
  if (!previous) block.offsets.set(citation.url, block.length);
  block.seeds.set(citation.url, citation);
  return true;
}

function register(sources: NativeChatSource[], byUrl: Map<string, NativeChatSource>, seed: SourceSeed,
  searchResult: boolean): number {
  const known = byUrl.get(seed.url);
  if (known) {
    if (known.title === known.url) {
      known.title = seed.title;
    }
    if (known.siteName === seed.host) {
      known.siteName = seed.siteName;
    }
    known.snippet = known.snippet ?? seed.snippet;
    known.publishedAt = known.publishedAt ?? seed.publishedAt;
    known.siteIcon = known.siteIcon ?? seed.siteIcon;
    known.searchResult = known.searchResult || searchResult;
    return known.index;
  }
  if (sources.length >= MAX_SOURCES) {
    return 0;
  }
  const source: NativeChatSource = {
    index: sources.length + 1,
    url: seed.url,
    title: seed.title,
    siteName: seed.siteName,
    snippet: seed.snippet,
    publishedAt: seed.publishedAt,
    siteIcon: seed.siteIcon,
    searchResult: searchResult,
  };
  sources.push(source);
  byUrl.set(source.url, source);
  return source.index;
}

function sameSource(source: NativeChatSource, other: NativeChatSource): boolean {
  return source.index === other.index && source.url === other.url && source.title === other.title &&
    source.siteName === other.siteName && source.snippet === other.snippet && source.publishedAt === other.publishedAt &&
    source.siteIcon === other.siteIcon && source.searchResult === other.searchResult &&
    source.searchOrder === other.searchOrder;
}

function sameView(a: SourcesView, b: SourcesView): boolean {
  return a.sources.length === b.sources.length && a.citations.length === b.citations.length &&
    a.sources.every((source: NativeChatSource, index: number): boolean => sameSource(source, b.sources[index])) &&
    a.citations.every((citation: NativeChatCitation, index: number): boolean =>
      citation.offset === b.citations[index].offset && citation.sourceIndex === b.citations[index].sourceIndex);
}

/**
 * 流式会话回复的信源与角标状态机。
 * 支持断点续写（传入前序 `previousSources`、`previousCitations` 与 `previousTextLength`）并在每次有效变更后重算一致的信源编号视图。
 */
export class NativeChatSources {
  private readonly calls = new Map<string, string>();
  private readonly results = new Map<string, ToolResults>();
  private readonly texts: CitationText[] = [];
  private readonly openText = new Map<number, CitationText>();
  private readonly previousSources: NativeChatSource[];
  private readonly previousCitations: NativeChatCitation[];
  private readonly previousTextLength: number;
  private lastCitedBlock: number = -1;
  private view: SourcesView = { sources: [], citations: [] };

  /**
   * 构造信源聚合器；若当前流是截断续写，则以前序信源、角标与正文长度为基准偏移。
   */
  constructor(previousSources: NativeChatSource[] = [], previousCitations: NativeChatCitation[] = [],
    previousTextLength: number = 0) {
    this.previousSources = previousSources;
    this.previousCitations = previousCitations;
    this.previousTextLength = previousTextLength;
  }

  /**
   * 消费单帧 SSE JSON 数据，更新内部工具结果或文本引用状态。
   * @param rawSseData 原始 SSE `data:` JSON 字符串
   * @returns 当外部可见的信源列表或角标偏移发生变化时返回 `true`，否则返回 `false`
   */
  apply(rawSseData: string): boolean {
    if (!rawSseData || rawSseData.length > MAX_EVENT_LENGTH) {
      return false;
    }
    let event: RawEvent;
    try {
      event = JSON.parse(rawSseData) as RawEvent;
    } catch {
      return false;
    }
    const index = indexOfEvent(event?.index);
    if (index === undefined) {
      return false;
    }
    switch (event.type) {
      case 'content_block_start':
        this.openText.delete(index);
        return event.content_block ? this.start(index, event.content_block) : false;
      case 'content_block_delta':
        return event.delta ? this.delta(index, event.delta) : false;
      case 'content_block_stop':
        this.openText.delete(index);
        return false;
      default:
        return false;
    }
  }

  /** 返回当前已聚合信源列表的浅拷贝快照，防止调用方原地修改内部视图。 */
  snapshot(): NativeChatSource[] {
    return this.view.sources.map((source: NativeChatSource): NativeChatSource => ({
      index: source.index,
      url: source.url,
      title: source.title,
      siteName: source.siteName,
      snippet: source.snippet,
      publishedAt: source.publishedAt,
      siteIcon: source.siteIcon,
      searchResult: source.searchResult,
      searchOrder: source.searchOrder,
    }));
  }

  /** 返回当前正文引用角标锚点列表的浅拷贝快照。 */
  citationSnapshot(): NativeChatCitation[] {
    return this.view.citations.map((item: NativeChatCitation): NativeChatCitation => ({
      offset: item.offset,
      sourceIndex: item.sourceIndex,
    }));
  }

  private start(index: number, block: RawBlock): boolean {
    if (block.type === 'text') {
      return this.startText(index, block);
    }
    if (block.type === 'server_tool_use' && block.id && block.kind && toolIdentity(block) &&
      (toolUse(block) || emptyToolInput(block.input)) &&
      (this.calls.has(block.id) || this.calls.size < MAX_TOOL_BLOCKS)) {
      this.calls.set(block.id, block.kind ?? '');
      return this.results.has(block.id) && this.publish();
    }
    if (block.tool_use_id && (this.results.has(block.tool_use_id) || this.results.size < MAX_TOOL_BLOCKS)) {
      const result = toolResult(block);
      if (result) {
        this.results.set(block.tool_use_id, result);
        return this.calls.has(block.tool_use_id) && this.publish();
      }
    }
    return false;
  }

  private startText(index: number, event: RawBlock): boolean {
    if (typeof event.text !== 'string' || this.texts.length >= MAX_TEXT_BLOCKS) {
      return false;
    }
    const block: CitationText = {
      order: this.texts.length, length: 0, lastContentEnd: 0, seeds: new Map<string, SourceSeed>(),
      offsets: new Map<string, number>(),
    };
    appendText(block, event.text);
    this.texts.push(block);
    this.openText.set(index, block);
    if (Array.isArray(event.citations)) {
      for (const item of event.citations) {
        const citation = citationSeed(item);
        if (citation) {
          setCitation(block, citation);
        }
      }
    }
    if (block.seeds.size === 0) {
      return false;
    }
    this.lastCitedBlock = block.order;
    return this.publish();
  }

  private delta(index: number, event: RawDelta): boolean {
    const block = this.openText.get(index);
    if (!block) {
      return false;
    }
    if (event.type === 'text_delta' && typeof event.text === 'string' && event.text) {
      appendText(block, event.text);
      return block.order <= this.lastCitedBlock && this.publish();
    }
    if (event.type === 'citations_delta') {
      const citation = citationSeed(event.citation);
      if (citation && setCitation(block, citation)) {
        this.lastCitedBlock = Math.max(this.lastCitedBlock, block.order);
        return this.publish();
      }
    }
    return false;
  }

  private publish(): boolean {
    const sources: NativeChatSource[] = [];
    const citations: NativeChatCitation[] = [];
    const byUrl = new Map<string, NativeChatSource>();
    let nextSearchOrder = 0;
    // FL-12：续写时首段已落定的来源必须保持原有下标（1..P），新段落的工具来源只能追加在它们之后，
    // 否则首段正文里已经写死的 [citation:N] 会整体错链到新来源，旧来源也会被重新编号后丢失原引用。
    const previousIndexes = new Map<number, number>();
    for (const source of this.previousSources) {
      const seed = sourceSeed(source.url, source.title, source.publishedAt, {
        site_name: source.siteName, snippet: source.snippet, site_icon: source.siteIcon,
      });
      if (!seed) continue;
      const index = register(sources, byUrl, seed, source.searchResult);
      if (index > 0) previousIndexes.set(source.index, index);
    }
    for (const source of nativeSearchResults(this.previousSources)) {
      const existing = byUrl.get(source.url);
      if (existing && existing.searchOrder === undefined) existing.searchOrder = nextSearchOrder++;
    }
    // Android assigns tool-result indices in call order before assigning citation-only indices；
    // 本段新工具来源在旧来源之后按调用顺序继续追加编号。
    this.calls.forEach((kind: string, id: string): void => {
      const result = this.results.get(id);
      if (result && result.kind === kind) {
        for (const seed of result.seeds) {
          register(sources, byUrl, seed, result.searchResult);
          const source = byUrl.get(seed.url);
          if (result.searchResult && source && source.searchOrder === undefined) {
            source.searchOrder = nextSearchOrder;
            nextSearchOrder += 1;
          }
        }
      }
    });
    for (const citation of this.previousCitations) {
      const index = previousIndexes.get(citation.sourceIndex);
      if (index !== undefined) citations.push({ offset: citation.offset, sourceIndex: index });
    }
    let textOffset = this.previousTextLength;
    for (const text of this.texts) {
      text.seeds.forEach((seed: SourceSeed): void => {
        const index = register(sources, byUrl, seed, false);
        if (index > 0) {
          const at = text.offsets.get(seed.url) ?? text.lastContentEnd;
          citations.push({ offset: textOffset + at, sourceIndex: index });
        }
      });
      textOffset += text.length;
    }
    const next: SourcesView = { sources: sources, citations: citations };
    if (sameView(next, this.view)) {
      return false;
    }
    this.view = next;
    return true;
  }
}
