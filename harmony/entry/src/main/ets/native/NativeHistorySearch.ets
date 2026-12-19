/**
 * 模块职责：编排会话历史全文搜索的三阶段流水线（近期短会话首屏投机预览 -> SQLite FTS 倒排索引规划与视口按需摘要水合 -> 未覆盖快照增量回退扫描）及后台空闲索引回填（Backfill）。
 * 调用链与依赖：
 * - 上游由侧边栏历史搜索控制器与导入后后台索引同步任务调用；
 * - 下游依赖 `NativeChatStorage.ets`、`NativeSearchIndex.ets`（FTS 索引存储与短会话批量建索引）、`NativeSearchText.ets`（查询解析与内存命中定位）、`NativeConversation.ets` 及 `NativeDevicePerf.ets`。
 * 核心约束：
 * 1. 首屏顺序稳定性：`firstSearchPage` 严格按展示分组从头顺序探测短会话（限时 1000ms），一旦遇到无法即时判定的大对话或本地化标题潜在匹配即立刻停止投机，防止完整结果到达时可见条目在用户指下跳动位移。
 * 2. 视口延迟水合（Deferred Hydration）：对 FTS 确认命中的离屏会话仅记录 `deferred: true` 轻量命中占位，仅对进入首屏 `previewLimit` 或滚动进入视口的条目调用 `hydrateSearchPage` 加载正文提取高亮片段，避免千条命中撑爆堆内存。
 * 3. 完整召回兜底：索引缺失、摘要过期或需精确短语复核（`needsVerification`）的会话绝不漏检，自动进入 `pending` 队列逐条读取复核并每 200ms 增量推送进度。
 */
import { common } from '@kit.AbilityKit';
import { NativeChatStorage } from './NativeChatStorage';
import { NativeConversation, NativeConversationGroup } from './NativeConversation';
import { yieldNativeTurn } from './NativeDevicePerf';
import { MAX_NEW_SHORT_SESSIONS, NativeSearchIndexStore, NewShortSession, prepareNewShortSession } from './NativeSearchIndex';
import { NativeParsedSearchQuery, NativeSearchHit, findInMemorySearchHit, parseSearchQuery } from './NativeSearchText';

type SearchProgress = (hits: Map<string, NativeSearchHit>) => void;
type FirstPageProgress = (groups: NativeConversationGroup[], hits: Map<string, NativeSearchHit>) => void;

/** 搜索过程中与侧边栏标题快筛预览协同调度的增量通知接口。 */
export interface NativeSearchPreview {
  rows: number;
  yieldTurn?: () => Promise<void>;
  empty: () => Promise<void>;
  through: (hits: Map<string, NativeSearchHit>, nextPending: string) => Promise<void>;
}

// Large catalogs need a complete FTS pass. While it is pending, the newest short
// chats often contain enough exact matches to show a useful, correctly ordered page.
async function firstSearchPage(context: common.UIAbilityContext, storage: NativeChatStorage,
  groups: NativeConversationGroup[], parsed: NativeParsedSearchQuery, previewLimit: number,
  cancelled: () => boolean, publish: FirstPageProgress): Promise<Map<string, NativeSearchHit>> {
  const hits = new Map<string, NativeSearchHit>();
  const page: NativeConversationGroup[] = [];
  const deadline = Date.now() + 1000;
  let remaining = Math.min(60, previewLimit);
  for (const group of groups) {
    if (group.key === 'projects' || remaining <= 0 || Date.now() >= deadline) break;
    const sessions: NativeConversation[] = [];
    for (const row of group.sessions) {
      if (cancelled()) return new Map<string, NativeSearchHit>();
      if (remaining-- <= 0 || Date.now() >= deadline) break;
      let body: NativeConversation | undefined;
      if (!row.unreadable && row.unloaded) {
        try {
          body = await storage.loadSearchPreview(context, row.id);
        } catch {
          // The full search still verifies this row and reports any unresolved read.
        }
      } else if (!row.unreadable && row.messages.length <= 8) {
        body = row;
      }
      // Never skip over an unknown earlier match. Appending a later row here could
      // move a visible item under the user's finger when full results arrive.
      if (!body || body.id !== row.id || body.unloaded || body.unreadable) {
        remaining = 0;
        break;
      }
      const hit = findInMemorySearchHit(body, parsed);
      if (!hit && (!row.title || row.title.toLowerCase().includes(parsed.raw.toLowerCase()))) {
        // The sidebar also matches localized untitled text and Unicode case folds.
        remaining = 0;
        break;
      }
      if (hit) {
        sessions.push(row);
        hits.set(row.id, hit);
      }
    }
    if (sessions.length) page.push({ key: group.key, label: group.label, sessions });
  }
  if (cancelled()) return new Map<string, NativeSearchHit>();
  if (page.length) publish(page, hits);
  return hits;
}

async function readHit(context: common.UIAbilityContext, storage: NativeChatStorage, id: string,
  parsed: NativeParsedSearchQuery, cancelled: () => boolean, incomplete?: () => void): Promise<NativeSearchHit | null> {
  try {
    const session = await storage.loadConversation(context, id, true);
    if (!cancelled()) return findInMemorySearchHit(session, parsed);
  } catch {
    // Keep verified matches, but distinguish incomplete reads from an empty result.
    if (!cancelled()) incomplete?.();
  }
  return null;
}

/**
 * 按需为进入可见视口的 `deferred` 检索命中项加载会话快照并提取精确的高亮文本摘要（未通过精确复核的条目自动从 `hits` 移除）。
 */
// Called only for the page entering the viewport. Store stable IDs for offscreen matches but do not
// read, verify, parse and retain thousands of conversation bodies just to render the first 60 rows.
export async function hydrateSearchPage(context: common.UIAbilityContext, storage: NativeChatStorage,
  query: string, hits: Map<string, NativeSearchHit>, ids: string[], cancelled: () => boolean,
  incomplete?: () => void): Promise<void> {
  const parsed = parseSearchQuery(query);
  if (!parsed || cancelled()) return;
  for (let i = 0; i < ids.length; i++) {
    if (cancelled()) return;
    const id = ids[i];
    const prior = hits.get(id);
    if (!prior?.deferred) continue;
    const hit = await readHit(context, storage, id, parsed, cancelled, incomplete);
    if (cancelled()) return;
    if (hit) hits.set(id, hit);
    else hits.delete(id);
  }
}

/**
 * 执行一次支持随时取消（`cancelled`）的全局历史会话全文检索，融合内存活跃会话、首屏短会话快筛、FTS 索引匹配与未建索引快照补扫。
 */
export async function searchHistory(context: common.UIAbilityContext, storage: NativeChatStorage,
  index: NativeSearchIndexStore, groups: NativeConversationGroup[], query: string, previewLimit: number,
  cancelled: () => boolean, progress?: SearchProgress,
  firstPage?: FirstPageProgress, incomplete?: () => void,
  preview?: NativeSearchPreview): Promise<Map<string, NativeSearchHit>> {
  const hits = new Map<string, NativeSearchHit>();
  const parsed = parseSearchQuery(query);
  if (!parsed || cancelled()) return hits;
  const catalog = storage.searchCatalog(context);
  const yieldSearch = preview?.yieldTurn ?? yieldNativeTurn;
  const earlyLimit = preview ? Math.min(preview.rows, previewLimit) : previewLimit;
  const early = firstPage && catalog ? await firstSearchPage(context, storage, groups, parsed, earlyLimit,
    (): boolean => cancelled() || !catalog.current(), firstPage) : undefined;
  if (cancelled()) return hits;
  const titles = early?.size ? undefined : preview?.empty();
  const plan = await index.plan(context, parsed, cancelled, catalog);
  if (cancelled()) return hits;
  // With no matching postings, give an in-flight title preview the first turn.
  // The normal pass still checks loaded edits, metadata and any changed digests.
  if (titles && plan.verifiedCatalog && !plan.matches.size) {
    await titles;
    if (cancelled()) return hits;
  }
  const pending: NativeConversation[] = [];
  const previewIds: string[] = [];
  let tick = Date.now();
  for (const group of groups) {
    for (let i = 0; i < group.sessions.length; i++) {
      if (cancelled()) return hits;
      const session = group.sessions[i];
      const id = session.id;
      if (session.unreadable) incomplete?.();
      // Loaded snapshots may include a newer branch or unsaved edits. Always prefer the live object.
      const preview = session.unloaded ? early?.get(id) : undefined;
      let hit: NativeSearchHit | null = preview && catalog?.current() ? preview : null;
      if (!hit && session.unloaded && !session.unreadable) {
        const current = catalog?.current() === true;
        const digest = catalog && current ? catalog.digest(id) : storage.snapshotDigest(context, id);
        const covered = digest && ((current && plan.verifiedCatalog) || plan.revisions.get(id) === digest);
        const match = plan.matches.get(id);
        if (!covered || (parsed.needsVerification && match !== undefined)) {
          pending.push(session);
        } else if (match) {
          hit = {
            sessionId: id, messageId: match.messageId, roundNum: match.roundNum, updatedAt: session.updatedAt,
            isTitleHit: false, snippet: '', highlightStart: 0, highlightEnd: 0, deferred: true,
          };
          if (hits.size < previewLimit) previewIds.push(id);
        }
      }
      if (!hit) hit = findInMemorySearchHit(session, parsed);
      if (hit) hits.set(id, hit);
      if (i % 128 === 127 && Date.now() - tick >= 12) {
        await yieldSearch();
        tick = Date.now();
      }
    }
  }
  if (cancelled()) return hits;
  if (hits.size > 0 && (previewIds.length || pending.length)) progress?.(hits);
  await hydrateSearchPage(context, storage, query, hits, previewIds, cancelled, incomplete);
  // Missing, stale, truncated or failed indexes are not proof of absence. Read only uncovered
  // snapshots and report new matches incrementally. Each read releases the persistence queue.
  if (preview && hits.size && pending.length && !cancelled()) await preview.through(hits, pending[0].id);
  let reported = hits.size;
  tick = Date.now();
  for (let i = 0; i < pending.length; i++) {
    if (cancelled()) return hits;
    const id = pending[i].id;
    const hit = await readHit(context, storage, id, parsed, cancelled, incomplete);
    if (cancelled()) return hits;
    if (hit) hits.set(id, hit);
    if ((hits.size !== reported || (preview && hits.size)) && Date.now() - tick >= 200) {
      if (preview && i + 1 < pending.length) await preview.through(hits, pending[i + 1].id);
      if (hits.size !== reported) progress?.(hits);
      reported = hits.size;
      tick = Date.now();
    }
    if (i % 8 === 7) await yieldSearch();
  }
  return hits;
}

/** 后台全文检索索引渐进回填的生命周期控制钩子（取消、流式期间暂停、节流间隔与进度回调）。 */
export interface SearchBackfillHooks {
  cancelled: () => boolean;
  paused: () => boolean;
  delayMs: () => number;
  yieldTurn?: () => Promise<void>;
  progress?: (attempted: number) => void;
}

function delayBackfill(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => { setTimeout(resolve, ms); });
}

/**
 * 后台渐进回填尚未建立 FTS 索引或摘要已过期的历史会话（短会话按最多 20 条合并为单事务批量写入，大对话逐条增量写入并响应 `paused` 让路前台交互）。
 */
// Bulk imports often contain many two-message conversations. Bound each transaction to at most
// 20 short sessions and share the same operation queue with searches and incremental writes.
export async function backfillSearchIndex(context: common.UIAbilityContext, storage: NativeChatStorage,
  index: NativeSearchIndexStore, sessions: NativeConversation[], hooks: SearchBackfillHooks): Promise<void> {
  const catalog = storage.searchCatalog(context);
  const indexed = await index.getBackfillRevisions(context, catalog, hooks.cancelled);
  if (!indexed) return;
  const yieldSearch = hooks.yieldTurn ?? yieldNativeTurn;
  let batch: NewShortSession[] = [];
  let attempted = 0;
  let tick = Date.now();
  const flush = async (): Promise<void> => {
    if (!batch.length || hooks.cancelled()) return;
    const current = batch.filter((item: NewShortSession): boolean =>
      storage.snapshotDigest(context, item.id) === item.digest);
    if (current.length) await index.indexNewShortSessions(context, current);
    attempted += current.length;
    batch = [];
    hooks.progress?.(attempted);
  };
  for (let i = 0; i < sessions.length; i++) {
    if (i % 256 === 255 && Date.now() - tick >= 12) {
      await yieldSearch();
      tick = Date.now();
    }
    if (hooks.cancelled()) return;
    const session = sessions[i];
    const digest = catalog?.current() ? catalog.digest(session.id) : storage.snapshotDigest(context, session.id);
    if (!digest || indexed.get(session.id) === digest) continue;
    while (hooks.paused()) {
      await delayBackfill(600);
      if (hooks.cancelled()) return;
    }
    let full: NativeConversation;
    try {
      full = session.unloaded || session.unreadable || storage.committedDigest(session) !== digest ?
        await storage.loadConversation(context, session.id, true) : session;
    } catch {
      continue;
    }
    if (hooks.cancelled()) return;
    const revision = storage.committedDigest(full);
    if (!revision || full.unloaded || full.unreadable) continue;
    const item = !indexed.has(session.id) ? prepareNewShortSession(full, revision) : undefined;
    if (item) {
      batch.push(item);
      if (batch.length < MAX_NEW_SHORT_SESSIONS) continue;
      await flush();
    } else {
      await flush();
      if (hooks.cancelled()) return;
      await index.indexSessionIncremental(context, full, revision);
      hooks.progress?.(++attempted);
    }
    await delayBackfill(hooks.delayMs());
  }
  await flush();
}
