import { NativeConversation, NativeConversationMessage, visibleMessages } from './NativeConversation';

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

export interface NativeParsedSearchQuery {
  raw: string;
  clauses: string[];
  ftsMatchExpr: string;
  needsVerification: boolean;
}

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
  const rawStart = Math.max(0, bestPos - radiusBefore);
  const rawEnd = Math.min(rawText.length, bestPos + bestLen + radiusAfter);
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

export function extractMessageSearchableText(message: NativeConversationMessage): string {
  if (message.role === 'user') return message.content;
  if (message.stopReason === 'refusal') return '';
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
