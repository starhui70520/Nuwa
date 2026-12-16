import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { NativeConversation, visibleMessages } from './NativeConversation';
import { yieldNativeTurn } from './NativeDevicePerf';
import { extractMessageSearchableText, MAX_INDEXED_UNITS, NativeParsedSearchQuery,
  tokenizeForSearchIndex } from './NativeSearchText';

const INDEX_DB_NAME = 'nuwa_search_index.db';
const INDEX_FORMAT = 2;
const MAX_INSERT = 40;
const MAX_BATCH_UNITS = 65536;
const MAX_REMOVALS = 200;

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
  role: number;
}

export interface IndexedMatch {
  messageId: string;
  roundNum: number;
}

export interface NativeSearchPlan {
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
async function insertBatch(db: relationalStore.RdbStore, id: string, docs: DesiredIndexDoc[]): Promise<void> {
  const meta: string[] = [];
  const bodies: string[] = [];
  const metaArgs: relationalStore.ValueType[] = [];
  const bodyArgs: relationalStore.ValueType[] = [];
  for (let i = 0; i < docs.length; i++) {
    const doc = docs[i];
    meta.push('(?,?,?,?,?)');
    metaArgs.push(id, doc.messageId, doc.roundNum, doc.role, doc.hash);
    bodies.push('((SELECT doc_id FROM search_docs WHERE session_id=? AND message_id=?),?)');
    bodyArgs.push(id, doc.messageId, tokenizeForSearchIndex(doc.text));
  }
  await writeSql(db, 'INSERT INTO search_docs(session_id,message_id,round_num,role,content_hash) VALUES ' +
    meta.join(','), metaArgs);
  await writeSql(db, 'INSERT INTO search_fts(rowid,tokens) VALUES ' + bodies.join(','), bodyArgs);
}

async function insertDocs(db: relationalStore.RdbStore, id: string, docs: DesiredIndexDoc[]): Promise<void> {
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
    await insertBatch(db, id, docs.slice(first, end));
    first = end;
    if (first < docs.length && Date.now() - start >= 12) {
      await yieldNativeTurn();
      start = Date.now();
    }
  }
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
    const text = extractMessageSearchableText(msg);
    if (!text.trim()) continue;
    if (text.length > MAX_INDEXED_UNITS) partial = true;
    const hash = stableHashString(text);
    const role = msg.role === 'user' ? 1 : 2;
    const roundNum = Math.max(1, round);
    const old = existing.get(msg.id);
    if (old) existing.delete(msg.id);
    if (!old || old.hash !== hash || old.role !== role || old.roundNum !== roundNum) {
      if (old) remove.push(old.docId);
      add.push({ messageId: msg.id, roundNum, role, hash, text });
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
    await insertDocs(db, session.id, add);
    await writeSql(db,
      'INSERT OR REPLACE INTO indexed_sessions(session_id,snapshot_digest,partial) VALUES (?,?,?)',
      [session.id, digest, partial ? 1 : 0]);
  });
}

export class NativeSearchIndexStore {
  private store: relationalStore.RdbStore | null = null;
  private initPromise: Promise<relationalStore.RdbStore | null> | null = null;
  private retryAfter: number = 0;
  private operations: Promise<void> = Promise.resolve();
  private cachedCoverage: Map<string, string> | null = null;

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
      }
    });
  }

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

  getIndexedRevisions(context: common.UIAbilityContext): Promise<Map<string, string>> {
    return this.enqueue<Map<string, string>>((): Promise<Map<string, string>> =>
      this.readRevisions(context, false));
  }

  private async readRevisions(context: common.UIAbilityContext, completeOnly: boolean,
    cancelled?: () => boolean): Promise<Map<string, string>> {
    if (completeOnly && this.cachedCoverage) return this.cachedCoverage;
    const revisions = new Map<string, string>();
    const db = await this.getStore(context);
    if (!db) return revisions;
    try {
      const rs = await db.querySql('SELECT session_id,snapshot_digest FROM indexed_sessions' +
        (completeOnly ? ' WHERE partial=0' : ''), []);
      let tick = Date.now();
      try {
        while (!cancelled?.() && rs.goToNextRow()) {
          revisions.set(rs.getString(0), rs.getString(1));
          if (revisions.size % 128 === 0 && Date.now() - tick >= 12) {
            await yieldNativeTurn();
            tick = Date.now();
          }
        }
      } finally {
        rs.close();
      }
      // Keep at most one bounded immutable generation, released at the next write.
      if (completeOnly && !cancelled?.() && revisions.size <= 8192) this.cachedCoverage = revisions;
    } catch {
      revisions.clear();
    }
    return revisions;
  }

  plan(context: common.UIAbilityContext, parsed: NativeParsedSearchQuery,
    cancelled: () => boolean): Promise<NativeSearchPlan> {
    return this.enqueue<NativeSearchPlan>((): Promise<NativeSearchPlan> =>
      this.createPlan(context, parsed, cancelled));
  }

  private async createPlan(context: common.UIAbilityContext, parsed: NativeParsedSearchQuery,
    cancelled: () => boolean): Promise<NativeSearchPlan> {
    const matches = new Map<string, IndexedMatch>();
    const revisions = cancelled() ? new Map<string, string>() :
      await this.readRevisions(context, true, cancelled);
    const plan: NativeSearchPlan = { revisions, matches };
    if (cancelled() || !revisions.size) return plan;
    const db = await this.getStore(context);
    if (!db) return { revisions: new Map<string, string>(), matches };
    try {
      // Aggregate by conversation in SQLite. A 600-row posting cap used to hide older matches
      // whenever several recent long chats repeated the same keyword.
      const rs = await db.querySql(
        'SELECT d.session_id,d.message_id,d.round_num,MAX(d.round_num*3+d.role) ' +
          'FROM search_fts f JOIN search_docs d ON d.doc_id=f.rowid ' +
          'WHERE search_fts MATCH ? GROUP BY d.session_id', [parsed.ftsMatchExpr]);
      let tick = Date.now();
      try {
        while (!cancelled() && rs.goToNextRow()) {
          matches.set(rs.getString(0), { messageId: rs.getString(1), roundNum: rs.getLong(2) });
          if (matches.size % 128 === 0 && Date.now() - tick >= 12) {
            await yieldNativeTurn();
            tick = Date.now();
          }
        }
      } finally {
        rs.close();
      }
    } catch {
      // A broken query cannot prove that a conversation did not match.
      plan.revisions = new Map<string, string>();
      matches.clear();
    }
    return plan;
  }
}
