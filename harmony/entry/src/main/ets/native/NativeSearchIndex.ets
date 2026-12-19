/**
 * 模块职责：基于 HarmonyOS RelationalStore（SQLite FTS4 contentless 虚表）维护历史会话全文检索派生索引，支持增量修订更新、短会话批量补齐及大规模目录修订代数秒级校验。
 * 调用链与依赖：上游由 `NativeHistorySearch` 与 `NativeChat` 页面侧边栏检索/后台回填调度器调用；下游依赖 `@kit.ArkData`（`relationalStore`）、`./NativeSearchText` 分词器及 `./NativeDevicePerf` 帧让出控制。
 * 核心约束：
 * 1. 所有读写操作必须串行经过 `operations` 队列，保证查询计划在同一修订快照下原子观察 `indexed_sessions`、`search_docs` 与 `search_fts`。
 * 2. FTS4 contentless 虚表不支持单条 posting 删除与 `rebuild`；文档变更时仅删除 `search_docs` 关联行且绝不复用 `doc_id`（`AUTOINCREMENT`），全量清空时直接重建 `search_fts`。
 * 3. SQLite 绑定参数上限为 999，批量插入严格受 `MAX_INSERT = 40` 与 `MAX_BATCH_UNITS = 65536` 双重约束，长循环每 12ms 主动让出事件循环避免阻塞 ArkUI 帧。
 * 4. 数据库异常可能包含 SQL 片段或用户文本，对外抛出的错误消息必须脱敏为通用文案；RDB 打开失败设置 30 秒退避重试窗口，自动降级为快照扫描而非永久禁用搜索。
 */
import { common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { relationalStore } from '@kit.ArkData';
import type { NativeSearchCatalog } from './NativeChatStorage';
import { NativeConversation, NativeConversationMessage, visibleMessages } from './NativeConversation';
import { yieldNativeTurn } from './NativeDevicePerf';
import { extractMessageSearchableText, MAX_INDEXED_UNITS, NativeParsedSearchQuery,
  tokenizeForSearchIndex } from './NativeSearchText';

const INDEX_DB_NAME = 'nuwa_search_index.db';
const INDEX_FORMAT = 2;
const SEARCH_CURSOR_ROWS = 4096;
const MAX_REVISION_CACHE = 8192;
const MAX_INSERT = 40;
const MAX_BATCH_UNITS = 65536;
const MAX_REMOVALS = 200;

export const MAX_NEW_SHORT_SESSIONS = 20;

interface DesiredIndexDoc {
  sessionId: string;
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
  role: number;
}

/** FTS 命中归并后的单会话最优匹配定位（按最新轮次与角色优先级排序）。 */
export interface IndexedMatch {
  messageId: string;
  roundNum: number;
  order: number;
}

/** 全文检索执行计划：携带已索引会话快照摘要映射（或整库代数校验标记）与 FTS 候选命中集。 */
export interface NativeSearchPlan {
  verifiedCatalog?: boolean;
  revisions: Map<string, string>;
  matches: Map<string, IndexedMatch>;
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

async function writeSql(db: relationalStore.RdbStore, statement: string,
  values: relationalStore.ValueType[] = []): Promise<void> {
  try {
    await db.executeSql(statement, values);
  } catch {
    // The database error may include SQL or user data. Keep public operation failures generic.
    throw new Error('Search index write failed');
  }
}

async function commitIndex(db: relationalStore.RdbStore, write: () => Promise<void>): Promise<void> {
  let started = false;
  try {
    db.beginTransaction();
    started = true;
    await write();
    db.commit();
  } catch (err) {
    if (started) {
      try {
        db.rollBack();
      } catch {
        throw new Error('Search transaction state is unknown');
      }
    }
    throw err as Error;
  }
}

async function createFts(db: relationalStore.RdbStore): Promise<void> {
  await writeSql(db, 'CREATE VIRTUAL TABLE IF NOT EXISTS search_fts USING fts4(' +
    'tokens, content="", tokenize=simple, order=desc)');
}

async function prepareSchema(db: relationalStore.RdbStore): Promise<void> {
  await writeSql(db, 'CREATE TABLE IF NOT EXISTS search_meta (format INTEGER PRIMARY KEY NOT NULL)');
  let format = 0;
  try {
    const version = await db.querySql('SELECT format FROM search_meta LIMIT 1', []);
    try {
      if (version.goToNextRow()) format = version.getLong(0);
    } finally {
      version.close();
    }
  } catch {
    throw new Error('Cannot verify search index version');
  }
  if (format > INDEX_FORMAT) throw new Error('Unsupported search index format');
  if (format === INDEX_FORMAT) return;
  // Only discard the derived index. Previous contentless FTS rows lack positional tokens.
  await commitIndex(db, async (): Promise<void> => {
    await writeSql(db, 'DROP TABLE IF EXISTS search_fts');
    await writeSql(db, 'DROP TABLE IF EXISTS search_docs');
    await writeSql(db, 'DROP TABLE IF EXISTS indexed_sessions');
    await writeSql(db, 'CREATE TABLE indexed_sessions (' +
      'session_id TEXT PRIMARY KEY NOT NULL, snapshot_digest TEXT NOT NULL, partial INTEGER NOT NULL)');
    await writeSql(db, 'CREATE TABLE search_docs (' +
      'doc_id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, message_id TEXT NOT NULL,' +
      'round_num INTEGER NOT NULL, role INTEGER NOT NULL, content_hash TEXT NOT NULL,' +
      'UNIQUE(session_id, message_id))');
    await createFts(db);
    await writeSql(db, 'DELETE FROM search_meta');
    await writeSql(db, 'INSERT INTO search_meta(format) VALUES (?)', [INDEX_FORMAT]);
  });
}

// FTS4 contentless tables require an explicit rowid. "docid" is readable but fails on INSERT.
// Resolve the unique metadata ID in SQL within the same transaction, independent of connection-local
// last_insert_rowid(). Both statements stay under the 999 bind parameter limit.
async function insertBatch(db: relationalStore.RdbStore, docs: DesiredIndexDoc[]): Promise<void> {
  const meta: string[] = [];
  const bodies: string[] = [];
  const metaArgs: relationalStore.ValueType[] = [];
  const bodyArgs: relationalStore.ValueType[] = [];
  for (let i = 0; i < docs.length; i++) {
    const doc = docs[i];
    meta.push('(?,?,?,?,?)');
    metaArgs.push(doc.sessionId, doc.messageId, doc.roundNum, doc.role, doc.hash);
    bodies.push('((SELECT doc_id FROM search_docs WHERE session_id=? AND message_id=?),?)');
    bodyArgs.push(doc.sessionId, doc.messageId, tokenizeForSearchIndex(doc.text));
  }
  await writeSql(db, 'INSERT INTO search_docs(session_id,message_id,round_num,role,content_hash) VALUES ' +
    meta.join(','), metaArgs);
  await writeSql(db, 'INSERT INTO search_fts(rowid,tokens) VALUES ' + bodies.join(','), bodyArgs);
}

async function insertDocs(db: relationalStore.RdbStore, docs: DesiredIndexDoc[]): Promise<void> {
  let first = 0;
  let start = Date.now();
  while (first < docs.length) {
    let end = first;
    let units = 0;
    while (end < docs.length && end - first < MAX_INSERT) {
      const size = Math.min(MAX_INDEXED_UNITS, docs[end].text.length);
      if (units + size > MAX_BATCH_UNITS) break;
      units += size;
      end++;
    }
    await insertBatch(db, docs.slice(first, end));
    first = end;
    if (first < docs.length && Date.now() - start >= 12) {
      await yieldNativeTurn();
      start = Date.now();
    }
  }
}

function desiredDoc(id: string, message: NativeConversationMessage, round: number): DesiredIndexDoc | undefined {
  const text = extractMessageSearchableText(message);
  if (!text.trim()) return undefined;
  return {
    sessionId: id, messageId: message.id, roundNum: Math.max(1, round), role: message.role === 'user' ? 1 : 2,
    hash: stableHashString(text), text,
  };
}

/**
 * 短会话后台批量回填载体：仅保留待建索引字段，不持有附件、归档 JSON 或分支对象引用以控制峰值内存。
 */
export interface NewShortSession {
  id: string;
  digest: string;
  docs: DesiredIndexDoc[];
}

/**
 * 将不超过 2 条消息且总文本在批量配额内的已加载新会话转换为轻量待索引结构；长会话或超限会话返回 `undefined` 走增量路径。
 */
export function prepareNewShortSession(session: NativeConversation, digest: string): NewShortSession | undefined {
  if (!digest || session.unreadable || session.unloaded || session.messages.length > 2) return undefined;
  const docs: DesiredIndexDoc[] = [];
  let units = 0;
  let round = 0;
  for (const msg of visibleMessages(session)) {
    if (msg.role === 'user') round++;
    const doc = desiredDoc(session.id, msg, round);
    if (!doc) continue;
    units += doc.text.length;
    if (units * MAX_NEW_SHORT_SESSIONS > MAX_BATCH_UNITS) return undefined;
    docs.push(doc);
  }
  return { id: session.id, digest, docs };
}

async function insertNewShortSessions(db: relationalStore.RdbStore, batch: NewShortSession[]): Promise<void> {
  // Recheck after waiting in the queue. A newer save may already have indexed an item while the
  // other files were being read. Never overwrite that save or trust its old snapshot digest.
  const ids = batch.map((item: NewShortSession): string => item.id);
  const known = new Set<string>();
  try {
    const rs = await db.querySql('SELECT session_id FROM indexed_sessions WHERE session_id IN (' +
      ids.map((): string => '?').join(',') + ')', ids);
    try {
      while (rs.goToNextRow()) known.add(rs.getString(0));
    } finally {
      rs.close();
    }
  } catch {
    throw new Error('Cannot verify new search revisions');
  }
  const docs: DesiredIndexDoc[] = [];
  const rows: string[] = [];
  const args: relationalStore.ValueType[] = [];
  for (const item of batch) {
    if (known.has(item.id)) continue;
    known.add(item.id);
    rows.push('(?,?,0)');
    args.push(item.id, item.digest);
    for (const doc of item.docs) docs.push(doc);
  }
  if (!rows.length) return;
  await commitIndex(db, async (): Promise<void> => {
    await writeSql(db, 'INSERT INTO indexed_sessions(session_id,snapshot_digest,partial) VALUES ' +
      rows.join(','), args);
    await insertDocs(db, docs);
  });
}

async function updateIndex(db: relationalStore.RdbStore, session: NativeConversation, digest: string): Promise<void> {
  const existing = new Map<string, ExistingIndexDoc>();
  try {
    const rs = await db.querySql(
      'SELECT message_id,doc_id,content_hash,round_num,role FROM search_docs WHERE session_id=?', [session.id]);
    try {
      while (rs.goToNextRow()) {
        existing.set(rs.getString(0), {
          docId: rs.getLong(1), hash: rs.getString(2), roundNum: rs.getLong(3), role: rs.getLong(4),
        });
      }
    } finally {
      rs.close();
    }
  } catch {
    throw new Error('Cannot compare searchable messages');
  }

  const path = visibleMessages(session);
  const remove: number[] = [];
  const add: DesiredIndexDoc[] = [];
  let round = 0;
  let partial = false;
  let tick = Date.now();
  for (let i = 0; i < path.length; i++) {
    const msg = path[i];
    if (msg.role === 'user') round++;
    const doc = desiredDoc(session.id, msg, round);
    if (!doc) continue;
    if (doc.text.length > MAX_INDEXED_UNITS) partial = true;
    const old = existing.get(msg.id);
    if (old) existing.delete(msg.id);
    if (!old || old.hash !== doc.hash || old.role !== doc.role || old.roundNum !== doc.roundNum) {
      if (old) remove.push(old.docId);
      add.push(doc);
    }
    if (i % 16 === 15 && Date.now() - tick >= 12) {
      await yieldNativeTurn();
      tick = Date.now();
    }
  }
  existing.forEach((doc: ExistingIndexDoc): void => { remove.push(doc.docId); });

  await commitIndex(db, async (): Promise<void> => {
    // Contentless FTS4 cannot delete one posting. Remove its join key and never reuse a doc_id.
    for (let i = 0; i < remove.length; i += MAX_REMOVALS) {
      const batch = remove.slice(i, i + MAX_REMOVALS);
      await writeSql(db, 'DELETE FROM search_docs WHERE doc_id IN (' +
        batch.map((): string => '?').join(',') + ')', batch);
    }
    await insertDocs(db, add);
    await writeSql(db,
      'INSERT OR REPLACE INTO indexed_sessions(session_id,snapshot_digest,partial) VALUES (?,?,?)',
      [session.id, digest, partial ? 1 : 0]);
  });
}

/**
 * 历史会话全文检索 RDB 索引存储控制器。
 * 管理 SQLite 连接生命周期、串行读写队列、大目录代数覆盖率缓存（`verifiedGeneration`）以及基于 API 26+ `queryByStep` / 游标窗口的低内存流式扫描。
 */
export class NativeSearchIndexStore {
  private store: relationalStore.RdbStore | null = null;
  private initPromise: Promise<relationalStore.RdbStore | null> | null = null;
  private retryAfter: number = 0;
  private operations: Promise<void> = Promise.resolve();
  private cachedCoverage: Map<string, string> | null = null;
  private verifiedGeneration: number = 0;
  private readonly yieldRead: () => Promise<void>;

  constructor(yieldRead: () => Promise<void> = yieldNativeTurn) {
    this.yieldRead = yieldRead;
  }

  private async getStore(context: common.UIAbilityContext): Promise<relationalStore.RdbStore | null> {
    if (this.store) return this.store;
    if (Date.now() < this.retryAfter) return null;
    if (!this.initPromise) this.initPromise = this.openAndInit(context);
    return this.initPromise;
  }

  private async openAndInit(context: common.UIAbilityContext): Promise<relationalStore.RdbStore | null> {
    try {
      const config: relationalStore.StoreConfig = {
        name: INDEX_DB_NAME,
        securityLevel: relationalStore.SecurityLevel.S1,
      };
      const db = await relationalStore.getRdbStore(context, config);
      await prepareSchema(db);
      this.store = db;
      return db;
    } catch {
      // Transient RDB failures must not disable history search until the next launch.
      this.retryAfter = Date.now() + 30000;
      return null;
    } finally {
      this.initPromise = null;
    }
  }

  // A query must observe the metadata and the postings at the same revision. The RDB thread
  // may complete commits between any two awaits, so readers share this short operation queue.
  private enqueue<T>(op: () => Promise<T>): Promise<T> {
    const next = this.operations.then(op, op);
    this.operations = next.then((): void => {}, (): void => {});
    return next;
  }

  private enqueueWrite(op: () => Promise<void>): Promise<void> {
    return this.enqueue<void>(async (): Promise<void> => {
      try {
        await op();
      } finally {
        this.cachedCoverage = null;
        this.verifiedGeneration = 0;
      }
    });
  }

  /** 增量比对并事务更新单个会话在当前可见分支上的全文索引与快照摘要；失败时静默降级交由查询期扫描兜底。 */
  indexSessionIncremental(context: common.UIAbilityContext, session: NativeConversation,
    digest: string): Promise<void> {
    if (session.unloaded || session.unreadable || !digest) return Promise.resolve();
    return this.enqueueWrite(async (): Promise<void> => {
      const db = await this.getStore(context);
      if (db) await updateIndex(db, session, digest);
    }).catch((): void => {
      // Publication failed. The old digest cannot attest to this snapshot, so searches scan it.
    });
  }

  /** 批量写入尚未建索引的短会话集合（上限 `MAX_NEW_SHORT_SESSIONS`），入队后二次校验避免覆盖更新的前台保存。 */
  indexNewShortSessions(context: common.UIAbilityContext, batch: NewShortSession[]): Promise<void> {
    if (!batch.length || batch.length > MAX_NEW_SHORT_SESSIONS) return Promise.resolve();
    return this.enqueueWrite(async (): Promise<void> => {
      const db = await this.getStore(context);
      if (db) await insertNewShortSessions(db, batch);
    }).catch((): void => {
      // A failed batch publishes no revisions. Search falls back to the committed snapshots.
    });
  }

  /** 按批次移除已删除会话的文档元数据与修订记录，使孤立的 contentless FTS posting 在 JOIN 时自然失效。 */
  markSessionsDeleted(context: common.UIAbilityContext, ids: string[]): Promise<void> {
    if (ids.length === 0) return Promise.resolve();
    return this.enqueueWrite(async (): Promise<void> => {
      const db = await this.getStore(context);
      if (!db) return;
      await commitIndex(db, async (): Promise<void> => {
        for (let i = 0; i < ids.length; i += MAX_REMOVALS) {
          const batch = ids.slice(i, i + MAX_REMOVALS);
          const predicate = ' WHERE session_id IN (' + batch.map((): string => '?').join(',') + ')';
          await writeSql(db, 'DELETE FROM search_docs' + predicate, batch);
          await writeSql(db, 'DELETE FROM indexed_sessions' + predicate, batch);
        }
      });
    }).catch((): void => {});
  }

  /** 清空全部派生检索元数据并重建 contentless FTS4 虚表。 */
  clearAll(context: common.UIAbilityContext): Promise<void> {
    return this.enqueueWrite(async (): Promise<void> => {
      const db = await this.getStore(context);
      if (!db) return;
      await commitIndex(db, async (): Promise<void> => {
        await writeSql(db, 'DELETE FROM search_docs');
        await writeSql(db, 'DELETE FROM indexed_sessions');
        // rebuild is unsupported on a contentless FTS4 table.
        await writeSql(db, 'DROP TABLE IF EXISTS search_fts');
        await createFts(db);
      });
    }).catch((): void => {});
  }

  /** 判断当前不可变历史目录代数是否已逐行验证被完整、非截断索引 100% 覆盖。 */
  hasVerifiedCatalog(catalog: NativeSearchCatalog): boolean {
    return this.verifiedGeneration === catalog.generation && catalog.current();
  }

  /** 读取当前索引库中所有会话（含截断部分索引）的快照摘要映射。 */
  getIndexedRevisions(context: common.UIAbilityContext,
    catalog?: NativeSearchCatalog): Promise<Map<string, string>> {
    return this.enqueue<Map<string, string>>((): Promise<Map<string, string>> =>
      this.readRevisions(context, false, undefined, catalog));
  }

  /**
   * 在串行队列内获取后台回填所需的已索引修订映射；若排队期间前台查询已完成同代目录全覆盖校验，则返回 `undefined` 表示无需修复。
   */
  getBackfillRevisions(context: common.UIAbilityContext,
    catalog?: NativeSearchCatalog, cancelled?: () => boolean): Promise<Map<string, string> | undefined> {
    return this.enqueue<Map<string, string> | undefined>(async (): Promise<Map<string, string> | undefined> => {
      if (cancelled?.() || (catalog && this.hasVerifiedCatalog(catalog))) return undefined;
      const revisions = await this.readRevisions(context, false, cancelled, catalog, true);
      return catalog && this.hasVerifiedCatalog(catalog) ? undefined : revisions;
    });
  }

  private async readRevisions(context: common.UIAbilityContext, completeOnly: boolean,
    cancelled?: () => boolean, catalog?: NativeSearchCatalog, verifyLarge: boolean = false): Promise<Map<string, string>> {
    if (completeOnly && this.cachedCoverage) return this.cachedCoverage;
    const revisions = new Map<string, string>();
    const db = await this.getStore(context);
    if (!db) return revisions;
    // Keep references to existing IDs while checking a large catalog. A complete
    // generation needs no second map of transient RDB strings. Gaps can still be
    // reconstructed from the immutable catalog without repeating a database scan.
    const compact = verifyLarge && !!catalog && catalog.size > MAX_REVISION_CACHE && catalog.current();
    const matchedIds: string[] = [];
    let verified = 0;
    try {
      const stepped = deviceInfo.sdkApiVersion >= 26;
      const sql = 'SELECT session_id,snapshot_digest,partial FROM indexed_sessions';
      let tick = Date.now();
      let after = '';
      // Shared result sets can synchronously count and repeatedly rescan all prior rows.
      // The step cursor streams once. Older platforms use a bounded primary-key window.
      while (!cancelled?.()) {
        const rs = stepped ? await db.queryByStep(sql + (completeOnly ? ' WHERE partial=0' : ''), []) :
          await db.querySql(sql + ' WHERE session_id>?' + (completeOnly ? ' AND partial=0' : '') +
            ' ORDER BY session_id LIMIT ' + SEARCH_CURSOR_ROWS.toString(), [after]);
        let count = 0;
        try {
          while (!cancelled?.() && rs.goToNextRow()) {
            const id = rs.getString(0);
            const digest = rs.getString(1);
            const matched = catalog && digest && (completeOnly || rs.getLong(2) === 0) ?
              (catalog.matchingId ? catalog.matchingId(id, digest) : catalog.digest(id) === digest ? id : undefined) :
              undefined;
            if (matched) verified++;
            if (matched && compact) matchedIds.push(matched);
            else revisions.set(id, digest);
            after = id;
            if (++count % 128 === 0 && Date.now() - tick >= 12) {
              await this.yieldRead();
              tick = Date.now();
            }
          }
        } finally {
          rs.close();
        }
        if (stepped || count < SEARCH_CURSOR_ROWS) break;
        await this.yieldRead();
      }
      // At most one row per session exists. A complete digest match can be reused across queries
      // with a single number instead of retaining a second map of hundreds of thousands of digests.
      if (catalog && verified > 0 && verified === catalog.size && catalog.current() && !cancelled?.()) {
        this.verifiedGeneration = catalog.generation;
      } else if (compact && catalog) {
        for (let i = 0; i < matchedIds.length && !cancelled?.(); i++) {
          const id = matchedIds[i];
          revisions.set(id, catalog.digest(id));
          if (i % 256 === 255 && Date.now() - tick >= 12) {
            await this.yieldRead();
            tick = Date.now();
          }
        }
      }
      // A discarded verification map must never masquerade as an empty index.
      if (!compact && completeOnly && !cancelled?.() && revisions.size <= MAX_REVISION_CACHE) {
        this.cachedCoverage = revisions;
      }
    } catch {
      revisions.clear();
    }
    return revisions;
  }

  /**
   * 为解析后的检索词构建查询计划：流式读取覆盖率修订与 FTS4 命中行，按会话归并保留最高 `(round_num, role)` 命中而不做 `GROUP BY` 全排序。
   */
  plan(context: common.UIAbilityContext, parsed: NativeParsedSearchQuery,
    cancelled: () => boolean, catalog?: NativeSearchCatalog): Promise<NativeSearchPlan> {
    return this.enqueue<NativeSearchPlan>((): Promise<NativeSearchPlan> =>
      this.createPlan(context, parsed, cancelled, catalog));
  }

  private async createPlan(context: common.UIAbilityContext, parsed: NativeParsedSearchQuery,
    cancelled: () => boolean, catalog?: NativeSearchCatalog): Promise<NativeSearchPlan> {
    const matches = new Map<string, IndexedMatch>();
    const verified = (): boolean => !!catalog && this.hasVerifiedCatalog(catalog);
    const revisions = cancelled() || verified() ? new Map<string, string>() :
      await this.readRevisions(context, true, cancelled, catalog, true);
    const plan: NativeSearchPlan = { revisions, matches, verifiedCatalog: verified() };
    if (cancelled() || (!plan.verifiedCatalog && !revisions.size)) return plan;
    if (plan.verifiedCatalog) plan.revisions = new Map<string, string>();
    const db = await this.getStore(context);
    if (!db) return { revisions: new Map<string, string>(), matches };
    try {
      // GROUP BY forces a full sort before the first result. Re-filling a shared RDB
      // result block repeated that work on the UI thread. Stream postings instead and
      // keep the same highest (round, role) for each session without imposing a hit cap.
      const stepped = deviceInfo.sdkApiVersion >= 26;
      const sql = 'SELECT d.session_id,d.message_id,d.round_num,d.role,d.doc_id ' +
        'FROM search_fts f JOIN search_docs d ON d.doc_id=f.rowid WHERE search_fts MATCH ?';
      let before = Number.MAX_SAFE_INTEGER;
      let tick = Date.now();
      while (!cancelled()) {
        const rs = stepped ? await db.queryByStep(sql, [parsed.ftsMatchExpr]) :
          await db.querySql(sql + ' AND f.rowid<? ORDER BY f.rowid DESC LIMIT ' + SEARCH_CURSOR_ROWS.toString(),
            [parsed.ftsMatchExpr, before]);
        let count = 0;
        try {
          while (!cancelled() && rs.goToNextRow()) {
            const id = rs.getString(0);
            const roundNum = rs.getLong(2);
            const order = roundNum * 3 + rs.getLong(3);
            const prior = matches.get(id);
            if (!prior || order > prior.order) {
              matches.set(id, { messageId: rs.getString(1), roundNum, order });
            }
            if (!stepped) {
              const doc = rs.getLong(4);
              if (doc >= before || doc <= 0) throw new Error('Invalid full-text cursor position');
              before = doc;
            }
            // Count postings, including repeated matches in a single very long conversation.
            if (++count % 128 === 0 && Date.now() - tick >= 12) {
              await this.yieldRead();
              tick = Date.now();
            }
          }
        } finally {
          rs.close();
        }
        if (stepped || count < SEARCH_CURSOR_ROWS) break;
        await this.yieldRead();
      }
    } catch {
      // A broken query cannot prove that a conversation did not match.
      plan.verifiedCatalog = false;
      plan.revisions = new Map<string, string>();
      matches.clear();
    }
    return plan;
  }
}
