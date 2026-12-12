import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { NativeConversation, NativeConversationMessage, visibleMessages } from './NativeConversation';

const INDEX_DB_NAME = 'nuwa_search_index.db';
const TITLE_MESSAGE_ID = '__title__';
const MAX_TOKENS_PER_DOC = 12_000;
const MAX_ASCII_TOKEN_LEN = 32;
const MAX_QUERY_CLAUSES = 8;

export interface NativeSearchHit {
  sessionId: string;
  messageId: string | null;
  roundNum: number;
  isTitleHit: boolean;
  snippet: string;
  highlightStart: number;
  highlightEnd: number;
  updatedAt: number;
}

export interface NativeParsedSearchQuery {
  raw: string;
  clauses: string[];
  ftsMatchExpr: string | null;
}

export interface NativeExtractedSnippet {
  text: string;
  highlightStart: number;
  highlightEnd: number;
}

interface DesiredIndexDoc {
  messageId: string;
  roundNum: number;
  role: number;
  hash: string;
  text: string;
}

interface ExistingIndexDoc {
  docId: number;
  hash: string;
  roundNum: number;
}

interface FtsCandidate {
  sessionId: string;
  messageId: string;
  roundNum: number;
  role: number;
  updatedAt: number;
}

function isCjkCode(code: number): boolean {
  return (code >= 0x4E00 && code <= 0x9FFF) ||
    (code >= 0x3400 && code <= 0x4DBF) ||
    (code >= 0x3040 && code <= 0x30FF) ||
    (code >= 0xAC00 && code <= 0xD7AF) ||
    (code >= 0xF900 && code <= 0xFAFF);
}

function isAsciiWordCode(code: number): boolean {
  return (code >= 0x30 && code <= 0x39) ||
    (code >= 0x41 && code <= 0x5A) ||
    (code >= 0x61 && code <= 0x7A) ||
    code === 0x5F;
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
  if (!text) return '';
  let out = '';
  for (let i = 0; i < text.length; i++) {
    out += String.fromCharCode(normalizeCharCode(text.charCodeAt(i)));
  }
  return out;
}

/**
 * Emits overlapping CJK 2-grams + trailing single CJK char (for 100% 1-char prefix recall)
 * and lowercase ASCII words, deduplicated per document.
 */
export function tokenizeForSearchIndex(text: string): string {
  if (!text) return '';
  const n = text.length;
  const seen = new Set<string>();
  const tokens: string[] = [];
  let i = 0;
  while (i < n && tokens.length < MAX_TOKENS_PER_DOC) {
    const c = normalizeCharCode(text.charCodeAt(i));
    if (isCjkCode(c)) {
      let run = String.fromCharCode(c);
      let j = i + 1;
      while (j < n) {
        const cj = normalizeCharCode(text.charCodeAt(j));
        if (isCjkCode(cj)) {
          run += String.fromCharCode(cj);
          j++;
        } else {
          break;
        }
      }
      if (run.length === 1) {
        if (!seen.has(run)) {
          seen.add(run);
          tokens.push(run);
        }
      } else {
        for (let k = 0; k < run.length - 1; k++) {
          const bg = run.slice(k, k + 2);
          if (!seen.has(bg)) {
            seen.add(bg);
            tokens.push(bg);
            if (tokens.length >= MAX_TOKENS_PER_DOC) break;
          }
        }
        if (tokens.length < MAX_TOKENS_PER_DOC) {
          const lastChar = run.charAt(run.length - 1);
          if (!seen.has(lastChar)) {
            seen.add(lastChar);
            tokens.push(lastChar);
          }
        }
      }
      i = j;
    } else if (isAsciiWordCode(c)) {
      let word = String.fromCharCode(c);
      let j = i + 1;
      while (j < n && word.length < MAX_ASCII_TOKEN_LEN) {
        const cj = normalizeCharCode(text.charCodeAt(j));
        if (isAsciiWordCode(cj)) {
          word += String.fromCharCode(cj);
          j++;
        } else {
          break;
        }
      }
      if (!seen.has(word)) {
        seen.add(word);
        tokens.push(word);
      }
      i = j;
    } else {
      i++;
    }
  }
  return tokens.join(' ');
}

export function parseSearchQuery(raw: string): NativeParsedSearchQuery | null {
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const normalized = normalizeSearchText(trimmed);
  const parts = normalized.split(/\s+/).filter((p: string): boolean => p.length > 0);
  const clauses = parts.slice(0, MAX_QUERY_CLAUSES);
  if (clauses.length === 0) return null;

  const matchTerms: string[] = [];
  const seen = new Set<string>();
  for (let ci = 0; ci < clauses.length; ci++) {
    const clause = clauses[ci];
    const n = clause.length;
    let i = 0;
    while (i < n) {
      const c = clause.charCodeAt(i);
      if (isCjkCode(c)) {
        let j = i + 1;
        while (j < n && isCjkCode(clause.charCodeAt(j))) j++;
        const run = clause.slice(i, j);
        if (run.length === 1) {
          const term = run + '*';
          if (!seen.has(term)) {
            seen.add(term);
            matchTerms.push(term);
          }
        } else {
          for (let k = 0; k < run.length - 1; k++) {
            const bg = run.slice(k, k + 2);
            if (!seen.has(bg)) {
              seen.add(bg);
              matchTerms.push(bg);
            }
          }
        }
        i = j;
      } else if (isAsciiWordCode(c)) {
        let j = i + 1;
        while (j < n && isAsciiWordCode(clause.charCodeAt(j)) && (j - i) < MAX_ASCII_TOKEN_LEN) j++;
        const term = clause.slice(i, j) + '*';
        if (!seen.has(term)) {
          seen.add(term);
          matchTerms.push(term);
        }
        i = j;
      } else {
        i++;
      }
    }
  }
  return {
    raw: trimmed,
    clauses,
    ftsMatchExpr: matchTerms.length > 0 ? matchTerms.join(' ') : null,
  };
}

export function matchesAllSearchClauses(text: string, clauses: string[]): boolean {
  if (!text || clauses.length === 0) return false;
  const norm = normalizeSearchText(text);
  for (let i = 0; i < clauses.length; i++) {
    if (!norm.includes(clauses[i])) return false;
  }
  return true;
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

function stableHashString(text: string): string {
  let h1 = 0x811c9dc5;
  let h2 = 0x01000193;
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    h1 = Math.imul(h1 ^ c, 0x01000193) >>> 0;
    h2 = Math.imul(h2 ^ (c + i), 0x85ebca6b) >>> 0;
  }
  return h1.toString(16) + ':' + h2.toString(16) + ':' + text.length.toString();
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
      if (matchesAllSearchClauses(text, parsed.clauses)) {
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

/**
 * Physically isolated SQLite RDB FTS4 (`content=""`, `tokenize=simple`, `order=desc`)
 * search index store (`nuwa_search_index.db`) decoupled from session snapshot files.
 */
export class NativeSearchIndexStore {
  private store: relationalStore.RdbStore | null = null;
  private initPromise: Promise<relationalStore.RdbStore | null> | null = null;
  private ftsAvailable: boolean = true;
  private writeQueue: Promise<void> = Promise.resolve();

  private async getStore(context: common.UIAbilityContext): Promise<relationalStore.RdbStore | null> {
    if (!this.ftsAvailable) return null;
    if (this.store) return this.store;
    if (!this.initPromise) {
      this.initPromise = this.openAndInit(context);
    }
    return this.initPromise;
  }

  private async openAndInit(context: common.UIAbilityContext): Promise<relationalStore.RdbStore | null> {
    try {
      const config: relationalStore.StoreConfig = {
        name: INDEX_DB_NAME,
        securityLevel: relationalStore.SecurityLevel.S1,
      };
      const db = await relationalStore.getRdbStore(context, config);
      await db.executeSql(
        'CREATE TABLE IF NOT EXISTS indexed_sessions (' +
          'session_id TEXT PRIMARY KEY NOT NULL,' +
          'title TEXT NOT NULL,' +
          'updated_at INTEGER NOT NULL,' +
          'title_hash TEXT NOT NULL,' +
          'message_count INTEGER NOT NULL)'
      );
      await db.executeSql(
        'CREATE TABLE IF NOT EXISTS search_docs (' +
          'doc_id INTEGER PRIMARY KEY AUTOINCREMENT,' +
          'session_id TEXT NOT NULL,' +
          'message_id TEXT NOT NULL,' +
          'round_num INTEGER NOT NULL,' +
          'role INTEGER NOT NULL,' +
          'updated_at INTEGER NOT NULL,' +
          'content_hash TEXT NOT NULL,' +
          'active INTEGER NOT NULL DEFAULT 1)'
      );
      await db.executeSql(
        'CREATE UNIQUE INDEX IF NOT EXISTS idx_search_docs_active_msg ' +
          'ON search_docs(session_id, message_id) WHERE active = 1'
      );
      await db.executeSql(
        'CREATE INDEX IF NOT EXISTS idx_search_docs_session_active ' +
          'ON search_docs(session_id, active)'
      );
      await db.executeSql(
        'CREATE VIRTUAL TABLE IF NOT EXISTS search_fts USING fts4(' +
          'tokens, content="", tokenize=simple, order=desc)'
      );
      this.store = db;
      return db;
    } catch {
      this.ftsAvailable = false;
      this.initPromise = null;
      return null;
    }
  }

  private enqueueWrite(op: () => Promise<void>): Promise<void> {
    const next = this.writeQueue.then(op, op);
    this.writeQueue = next.then((): void => {}, (): void => {});
    return next;
  }

  indexSessionIncremental(context: common.UIAbilityContext, session: NativeConversation): Promise<void> {
    if (session.unloaded || session.unreadable) return Promise.resolve();
    return this.enqueueWrite(async (): Promise<void> => {
      const db = await this.getStore(context);
      if (!db) return;
      try {
        await this.indexSessionInternal(db, session);
      } catch {
        // Best-effort index maintenance; never blocks conversation persistence.
      }
    });
  }

  indexSessionTitleOnly(context: common.UIAbilityContext, sessionId: string,
    title: string, updatedAt: number): Promise<void> {
    return this.enqueueWrite(async (): Promise<void> => {
      const db = await this.getStore(context);
      if (!db) return;
      try {
        const trimmed = title.trim();
        const titleHash = stableHashString(trimmed);
        let existingDocId = -1;
        let existingHash = '';
        const rs = await db.querySql(
          'SELECT doc_id, content_hash FROM search_docs WHERE session_id = ? AND message_id = ? AND active = 1',
          [sessionId, TITLE_MESSAGE_ID]
        );
        try {
          if (rs.goToNextRow()) {
            existingDocId = rs.getLong(0);
            existingHash = rs.getString(1);
          }
        } finally {
          rs.close();
        }
        if (existingDocId > 0 && existingHash === titleHash) return;
        db.beginTransaction();
        try {
          if (existingDocId > 0) {
            await db.executeSql('UPDATE search_docs SET active = 0 WHERE doc_id = ?', [existingDocId]);
          }
          if (trimmed.length > 0) {
            const tokens = tokenizeForSearchIndex(trimmed);
            if (tokens.length > 0) {
              const bucket: relationalStore.ValuesBucket = {
                session_id: sessionId,
                message_id: TITLE_MESSAGE_ID,
                round_num: 0,
                role: 0,
                updated_at: updatedAt,
                content_hash: titleHash,
                active: 1,
              };
              const docId = await db.insert('search_docs', bucket);
              if (docId > 0) {
                await db.executeSql('INSERT INTO search_fts(docid, tokens) VALUES (?, ?)', [docId, tokens]);
              }
            }
          }
          await db.executeSql(
            'UPDATE indexed_sessions SET title = ?, updated_at = ?, title_hash = ? WHERE session_id = ?',
            [title, updatedAt, titleHash, sessionId]
          );
          db.commit();
        } catch (err) {
          db.rollBack();
          throw err as Error;
        }
      } catch {
        // Non-fatal index error.
      }
    });
  }

  markSessionsDeleted(context: common.UIAbilityContext, ids: string[]): Promise<void> {
    if (ids.length === 0) return Promise.resolve();
    return this.enqueueWrite(async (): Promise<void> => {
      const db = await this.getStore(context);
      if (!db) return;
      try {
        db.beginTransaction();
        try {
          for (let i = 0; i < ids.length; i++) {
            await db.executeSql('UPDATE search_docs SET active = 0 WHERE session_id = ? AND active = 1', [ids[i]]);
            await db.executeSql('DELETE FROM indexed_sessions WHERE session_id = ?', [ids[i]]);
          }
          db.commit();
        } catch (err) {
          db.rollBack();
          throw err as Error;
        }
      } catch {
        // Non-fatal index cleanup.
      }
    });
  }

  clearAll(context: common.UIAbilityContext): Promise<void> {
    return this.enqueueWrite(async (): Promise<void> => {
      const db = await this.getStore(context);
      if (!db) return;
      try {
        db.beginTransaction();
        try {
          await db.executeSql('DELETE FROM search_docs');
          await db.executeSql('DELETE FROM indexed_sessions');
          await db.executeSql("INSERT INTO search_fts(search_fts) VALUES('rebuild')");
          db.commit();
        } catch (err) {
          db.rollBack();
          throw err as Error;
        }
      } catch {
        // Non-fatal.
      }
    });
  }

  async getIndexedTimestamps(context: common.UIAbilityContext): Promise<Map<string, number>> {
    const out = new Map<string, number>();
    const db = await this.getStore(context);
    if (!db) return out;
    try {
      const rs = await db.querySql('SELECT session_id, updated_at FROM indexed_sessions', []);
      try {
        while (rs.goToNextRow()) {
          out.set(rs.getString(0), rs.getLong(1));
        }
      } finally {
        rs.close();
      }
    } catch {
      // Non-fatal.
    }
    return out;
  }

  private async indexSessionInternal(db: relationalStore.RdbStore, session: NativeConversation): Promise<void> {
    const path = visibleMessages(session);
    const desired: DesiredIndexDoc[] = [];
    const titleTrimmed = session.title.trim();
    const titleHash = stableHashString(titleTrimmed);
    if (titleTrimmed.length > 0) {
      desired.push({
        messageId: TITLE_MESSAGE_ID,
        roundNum: 0,
        role: 0,
        hash: titleHash,
        text: titleTrimmed,
      });
    }
    let currentRound = 0;
    for (let i = 0; i < path.length; i++) {
      const msg = path[i];
      if (msg.role === 'user') currentRound++;
      const text = extractMessageSearchableText(msg);
      if (!text.trim()) continue;
      desired.push({
        messageId: msg.id,
        roundNum: Math.max(1, currentRound),
        role: msg.role === 'user' ? 1 : 2,
        hash: stableHashString(text),
        text,
      });
    }

    const existing = new Map<string, ExistingIndexDoc>();
    const rs = await db.querySql(
      'SELECT message_id, doc_id, content_hash, round_num FROM search_docs WHERE session_id = ? AND active = 1',
      [session.id]
    );
    try {
      while (rs.goToNextRow()) {
        existing.set(rs.getString(0), {
          docId: rs.getLong(1),
          hash: rs.getString(2),
          roundNum: rs.getLong(3),
        });
      }
    } finally {
      rs.close();
    }

    const desiredIds = new Set<string>();
    const toDeactivate: number[] = [];
    const toInsert: DesiredIndexDoc[] = [];
    const toUpdateRound: ExistingIndexDoc[] = [];
    for (let i = 0; i < desired.length; i++) {
      const doc = desired[i];
      desiredIds.add(doc.messageId);
      const cur = existing.get(doc.messageId);
      if (!cur) {
        toInsert.push(doc);
      } else if (cur.hash !== doc.hash) {
        toDeactivate.push(cur.docId);
        toInsert.push(doc);
      } else if (cur.roundNum !== doc.roundNum) {
        toUpdateRound.push({ docId: cur.docId, hash: cur.hash, roundNum: doc.roundNum });
      }
    }
    existing.forEach((cur: ExistingIndexDoc, mid: string): void => {
      if (!desiredIds.has(mid)) toDeactivate.push(cur.docId);
    });

    db.beginTransaction();
    try {
      for (let i = 0; i < toDeactivate.length; i++) {
        await db.executeSql('UPDATE search_docs SET active = 0 WHERE doc_id = ?', [toDeactivate[i]]);
      }
      for (let i = 0; i < toUpdateRound.length; i++) {
        const upd = toUpdateRound[i];
        await db.executeSql('UPDATE search_docs SET round_num = ?, updated_at = ? WHERE doc_id = ?',
          [upd.roundNum, session.updatedAt, upd.docId]);
      }
      for (let i = 0; i < toInsert.length; i++) {
        const doc = toInsert[i];
        const tokens = tokenizeForSearchIndex(doc.text);
        if (!tokens) continue;
        const bucket: relationalStore.ValuesBucket = {
          session_id: session.id,
          message_id: doc.messageId,
          round_num: doc.roundNum,
          role: doc.role,
          updated_at: session.updatedAt,
          content_hash: doc.hash,
          active: 1,
        };
        const docId = await db.insert('search_docs', bucket);
        if (docId > 0) {
          await db.executeSql('INSERT INTO search_fts(docid, tokens) VALUES (?, ?)', [docId, tokens]);
        }
      }
      await db.executeSql(
        'INSERT OR REPLACE INTO indexed_sessions(session_id, title, updated_at, title_hash, message_count) VALUES (?, ?, ?, ?, ?)',
        [session.id, session.title, session.updatedAt, titleHash, path.length]
      );
      db.commit();
    } catch (err) {
      db.rollBack();
      throw err as Error;
    }
  }

  /**
   * Executes O(log N) inverted FTS4 `order=desc` candidate retrieval + exact substring verification
   * + highlighted snippet extraction with zero full-history scan.
   */
  async search(
    context: common.UIAbilityContext,
    query: string,
    titleBySessionId: Map<string, string>,
    loadSession: (sessionId: string) => Promise<NativeConversation | undefined>,
    isCancelled: () => boolean,
    limitSessions: number = 80,
    candidateCap: number = 600,
  ): Promise<Map<string, NativeSearchHit>> {
    const hits = new Map<string, NativeSearchHit>();
    const parsed = parseSearchQuery(query);
    if (!parsed || !parsed.ftsMatchExpr || isCancelled()) return hits;
    const db = await this.getStore(context);
    if (!db || isCancelled()) return hits;

    const candidates: FtsCandidate[] = [];
    try {
      const rs = await db.querySql(
        'SELECT d.session_id, d.message_id, d.round_num, d.role, d.updated_at ' +
          'FROM search_fts f ' +
          'INNER JOIN search_docs d ON d.doc_id = f.docid ' +
          'WHERE search_fts MATCH ? AND d.active = 1 ' +
          'LIMIT ?',
        [parsed.ftsMatchExpr, candidateCap]
      );
      try {
        while (!isCancelled() && rs.goToNextRow()) {
          candidates.push({
            sessionId: rs.getString(0),
            messageId: rs.getString(1),
            roundNum: rs.getLong(2),
            role: rs.getLong(3),
            updatedAt: rs.getLong(4),
          });
        }
      } finally {
        rs.close();
      }
    } catch {
      return hits;
    }
    if (candidates.length === 0 || isCancelled()) return hits;

    const loadedCache = new Map<string, NativeConversation>();
    for (let i = 0; i < candidates.length; i++) {
      if (isCancelled() || hits.size >= limitSessions) break;
      const cand = candidates[i];
      if (hits.has(cand.sessionId)) continue;

      if (cand.role === 0 || cand.messageId === TITLE_MESSAGE_ID) {
        const title = titleBySessionId.get(cand.sessionId) ?? '';
        const snip = extractSearchSnippet(title, parsed.clauses, 24, 48);
        if (snip) {
          hits.set(cand.sessionId, {
            sessionId: cand.sessionId,
            messageId: null,
            roundNum: 0,
            isTitleHit: true,
            snippet: snip.text,
            highlightStart: snip.highlightStart,
            highlightEnd: snip.highlightEnd,
            updatedAt: cand.updatedAt,
          });
        }
        continue;
      }

      let session = loadedCache.get(cand.sessionId);
      if (!session) {
        try {
          const loaded = await loadSession(cand.sessionId);
          if (isCancelled()) return hits;
          if (loaded) {
            if (loadedCache.size >= 16) loadedCache.clear();
            loadedCache.set(cand.sessionId, loaded);
            session = loaded;
          }
        } catch {
          continue;
        }
      }
      if (!session) continue;
      const msg = session.messages.find((m: NativeConversationMessage): boolean => m.id === cand.messageId);
      if (!msg) continue;
      const text = extractMessageSearchableText(msg);
      const snip = extractSearchSnippet(text, parsed.clauses);
      if (!snip) continue;
      hits.set(cand.sessionId, {
        sessionId: cand.sessionId,
        messageId: cand.messageId,
        roundNum: cand.roundNum,
        isTitleHit: false,
        snippet: snip.text,
        highlightStart: snip.highlightStart,
        highlightEnd: snip.highlightEnd,
        updatedAt: cand.updatedAt,
      });
    }
    return hits;
  }
}
