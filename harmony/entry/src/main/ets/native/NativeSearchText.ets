/**
 * 模块职责：提供历史会话全文检索的 UTF-16 等长文本归一化、FTS4 逐码元位置编码分词、查询短语解析、高亮摘要提取及内存会话匹配纯函数。
 * 调用链与依赖：被 `NativeSearchIndex`（建索引与 FTS 查询表达式构造）与 `NativeHistorySearch`（实时摘要提取、长文本二次核验与未索引会话兜底扫描）调用；依赖 `./NativeConversation`。
 * 核心约束：
 * 1. `normalizeSearchText` 仅折叠 ASCII 大写与全角 ASCII（`\uFF01-\uFF5E`），严格保持与原字符串 1:1 的 UTF-16 码元偏移，避免展开型大小写折叠导致 UI 高亮区间错位。
 * 2. `tokenizeForSearchIndex` 将每个 UTF-16 码元编码为 `u<base36>` 字母数字词元（上限 `MAX_INDEXED_UNITS = 32768`），保留标点、Emoji 与词中命中顺序及重数，严禁去重以免破坏 FTS4 引号短语 `MATCH` 语义。
 * 3. 被模型拒绝（`stopReason === 'refusal'`）的助手回复不纳入可检索正文；含 `toolTimeline` 的回复按 `answerOffset` 拼接最终回答、文本步骤与 `reasoning`。
 */
import { NativeConversation, NativeConversationMessage, visibleMessages } from './NativeConversation';

/** 侧边栏搜索结果单条会话命中记录及高亮区间。 */
export interface NativeSearchHit {
  sessionId: string;
  messageId: string | null;
  roundNum: number;
  isTitleHit: boolean;
  snippet: string;
  highlightStart: number;
  highlightEnd: number;
  updatedAt: number;
  deferred?: boolean;
}

/** 解析后的检索查询：包含空白切分子句、有界 FTS4 短语匹配表达式及是否需原文二次核验标记。 */
export interface NativeParsedSearchQuery {
  raw: string;
  clauses: string[];
  ftsMatchExpr: string;
  needsVerification: boolean;
}

/** 从原文裁剪并折叠连续空白后的展示摘要片段及安全高亮边界。 */
export interface NativeExtractedSnippet {
  text: string;
  highlightStart: number;
  highlightEnd: number;
}

function normalizeCharCode(code: number): number {
  if (code >= 0x41 && code <= 0x5A) return code + 32;
  if (code >= 0xFF01 && code <= 0xFF5E) {
    const half = code - 0xFEE0;
    return (half >= 0x41 && half <= 0x5A) ? half + 32 : half;
  }
  return code;
}

/** 执行不改变 UTF-16 码元长度的大小写与全角 ASCII 归一化。 */
export function normalizeSearchText(text: string): string {
  // Preserve UTF-16 offsets used by the UI even for characters with expanding Unicode case folds.
  if (!/[A-Z\uFF01-\uFF5E]/.test(text)) return text;
  return text.replace(/[A-Z\uFF01-\uFF5E]/g,
    (ch: string): string => String.fromCharCode(normalizeCharCode(ch.charCodeAt(0))));
}

// FTS4's simple tokenizer splits on punctuation and ASCII whitespace. One bounded, alphanumeric
// token per UTF-16 code unit keeps positions intact, including punctuation, emoji and mid-word hits.
// Never deduplicate tokens: a quoted MATCH phrase relies on their order and multiplicity.
const tokenCache = new Map<number, string>();
const MAX_CACHED_TOKENS = 4096;
export const MAX_INDEXED_UNITS = 32768;
const MAX_QUERY_UNITS = 128;
const MAX_QUERY_PHRASES = 8;

/** 将文本前 `MAX_INDEXED_UNITS` 个 UTF-16 码元转换为空格分隔的 `u<base36>` 序列供 FTS4 `simple` 分词器索引。 */
export function tokenizeForSearchIndex(text: string): string {
  const tokens: string[] = [];
  const size = Math.min(text.length, MAX_INDEXED_UNITS);
  for (let i = 0; i < size; i++) {
    const code = normalizeCharCode(text.charCodeAt(i));
    let token = tokenCache.get(code);
    if (token === undefined) {
      token = 'u' + code.toString(36);
      if (tokenCache.size < MAX_CACHED_TOKENS) tokenCache.set(code, token);
    }
    tokens.push(token);
  }
  return tokens.join(' ');
}

/**
 * 解析用户输入检索词，构建最多 `MAX_QUERY_PHRASES` 个短语、总计不超过 `MAX_QUERY_UNITS` 码元的 FTS4 `MATCH` 表达式；
 * 当子句数或字符总长超出索引查询上限时标记 `needsVerification = true` 以触发原文精确复核。
 */
export function parseSearchQuery(raw: string): NativeParsedSearchQuery | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const clauses = normalizeSearchText(trimmed).split(/\s+/);
  const phrases: string[] = [];
  let remaining = MAX_QUERY_UNITS;
  let indexedUnits = 0;
  for (let i = 0; i < clauses.length && i < MAX_QUERY_PHRASES && remaining > 0; i++) {
    const prefix = clauses[i].slice(0, remaining);
    phrases.push('"' + tokenizeForSearchIndex(prefix) + '"');
    indexedUnits += prefix.length;
    remaining -= prefix.length;
  }
  return {
    raw: trimmed,
    clauses,
    ftsMatchExpr: phrases.join(' '),
    needsVerification: phrases.length < clauses.length || indexedUnits < clauses.join('').length,
  };
}

/**
 * 校验原文是否同时包含全部检索子句，并围绕最靠前的命中位置裁剪上下文窗口、折叠换行/连续空白，计算折叠后的高亮起止下标。
 */
function alignUtf16Boundary(text: string, index: number, towardEnd: boolean): number {
  if (index <= 0 || index >= text.length) return index;
  const code = text.charCodeAt(index);
  const prev = text.charCodeAt(index - 1);
  if (code >= 0xDC00 && code <= 0xDFFF && prev >= 0xD800 && prev <= 0xDBFF) {
    return towardEnd ? Math.min(text.length, index + 1) : index - 1;
  }
  return index;
}

export function extractSearchSnippet(rawText: string, clauses: string[],
  radiusBefore: number = 16, radiusAfter: number = 36): NativeExtractedSnippet | null {
  if (!rawText || clauses.length === 0) return null;
  const norm = normalizeSearchText(rawText);
  let bestPos = Number.MAX_SAFE_INTEGER;
  let bestLen = 0;
  for (let i = 0; i < clauses.length; i++) {
    const idx = norm.indexOf(clauses[i]);
    if (idx < 0) return null;
    if (idx < bestPos) {
      bestPos = idx;
      bestLen = clauses[i].length;
    }
  }
  if (bestPos === Number.MAX_SAFE_INTEGER) return null;
  const rawStart = alignUtf16Boundary(rawText, Math.max(0, bestPos - radiusBefore), false);
  const rawEnd = alignUtf16Boundary(rawText, Math.min(rawText.length, bestPos + bestLen + radiusAfter), true);
  let out = rawStart > 0 ? '…' : '';
  let hlStart = -1;
  let hlEnd = -1;
  let prevSpace = false;
  for (let i = rawStart; i < rawEnd; i++) {
    const ch = rawText.charAt(i);
    const collapsed = (ch === '\n' || ch === '\r' || ch === '\t') ? ' ' : ch;
    if (collapsed === ' ') {
      if (prevSpace) continue;
      prevSpace = true;
    } else {
      prevSpace = false;
    }
    if (i === bestPos) hlStart = out.length;
    out += collapsed;
    if (i === bestPos + bestLen - 1) hlEnd = out.length;
  }
  if (rawEnd < rawText.length) out += '…';
  const safeStart = Math.max(0, Math.min(hlStart, out.length));
  const safeEnd = Math.max(safeStart, Math.min(hlEnd, out.length));
  return { text: out, highlightStart: safeStart, highlightEnd: safeEnd };
}

/** 提取单条对话消息用于建立索引与摘要匹配的可检索纯文本。 */
export function extractMessageSearchableText(message: NativeConversationMessage): string {
  if (message.role === 'user') return message.content;
  if (message.stopReason === 'refusal') return '';
  // Thinking is retained for private viewing and can quote superseded text.
  if (message.replyEdit) return message.content;
  const parts: string[] = [];
  const timeline = message.toolTimeline;
  const answer = timeline ? message.content.slice(timeline.answerOffset) : message.content;
  if (answer) parts.push(answer);
  if (timeline) {
    for (let i = 0; i < timeline.steps.length; i++) {
      const step = timeline.steps[i];
      if (step.type === 'text' && step.text) parts.push(step.text);
    }
  }
  if (message.reasoning) parts.push(message.reasoning);
  return parts.join('\n');
}

/** 在内存会话的可见分支（自最新一轮倒序）及会话标题中执行精确检索并返回首个命中摘要。 */
export function findInMemorySearchHit(session: NativeConversation,
  parsed: NativeParsedSearchQuery): NativeSearchHit | null {
  if (!session.unloaded && !session.unreadable && session.messages.length > 0) {
    const path = visibleMessages(session);
    const rounds: number[] = [];
    let currentRound = 0;
    for (let i = 0; i < path.length; i++) {
      if (path[i].role === 'user') currentRound++;
      rounds.push(Math.max(1, currentRound));
    }
    for (let i = path.length - 1; i >= 0; i--) {
      const text = extractMessageSearchableText(path[i]);
      const snip = extractSearchSnippet(text, parsed.clauses);
      if (snip) {
        return {
          sessionId: session.id,
          messageId: path[i].id,
          roundNum: rounds[i],
          isTitleHit: false,
          snippet: snip.text,
          highlightStart: snip.highlightStart,
          highlightEnd: snip.highlightEnd,
          updatedAt: session.updatedAt,
        };
      }
    }
  }
  if (session.title) {
    const snip = extractSearchSnippet(session.title, parsed.clauses, 24, 48);
    if (snip) {
      return {
        sessionId: session.id,
        messageId: null,
        roundNum: 0,
        isTitleHit: true,
        snippet: snip.text,
        highlightStart: snip.highlightStart,
        highlightEnd: snip.highlightEnd,
        updatedAt: session.updatedAt,
      };
    }
  }
  return null;
}
