import { common } from '@kit.AbilityKit';
import { NativeChatStorage } from './NativeChatStorage';
import { NativeConversation, NativeConversationGroup } from './NativeConversation';
import { yieldNativeTurn } from './NativeDevicePerf';
import { NativeSearchIndexStore } from './NativeSearchIndex';
import { NativeParsedSearchQuery, NativeSearchHit, findInMemorySearchHit, parseSearchQuery } from './NativeSearchText';

type SearchProgress = (hits: Map<string, NativeSearchHit>) => void;

async function readHit(context: common.UIAbilityContext, storage: NativeChatStorage, id: string,
  parsed: NativeParsedSearchQuery, cancelled: () => boolean): Promise<NativeSearchHit | null> {
  try {
    const session = await storage.loadConversation(context, id, true);
    if (!cancelled()) return findInMemorySearchHit(session, parsed);
  } catch {
    // One unreadable file must not suppress the other results.
  }
  return null;
}

// Called only for the page entering the viewport. Store stable IDs for offscreen matches but do not
// read, verify, parse and retain thousands of conversation bodies just to render the first 60 rows.
export async function hydrateSearchPage(context: common.UIAbilityContext, storage: NativeChatStorage,
  query: string, hits: Map<string, NativeSearchHit>, ids: string[], cancelled: () => boolean): Promise<void> {
  const parsed = parseSearchQuery(query);
  if (!parsed || cancelled()) return;
  for (let i = 0; i < ids.length; i++) {
    if (cancelled()) return;
    const id = ids[i];
    const prior = hits.get(id);
    if (!prior?.deferred) continue;
    const hit = await readHit(context, storage, id, parsed, cancelled);
    if (cancelled()) return;
    if (hit) hits.set(id, hit);
    else hits.delete(id);
  }
}

export async function searchHistory(context: common.UIAbilityContext, storage: NativeChatStorage,
  index: NativeSearchIndexStore, groups: NativeConversationGroup[], query: string, previewLimit: number,
  cancelled: () => boolean, progress?: SearchProgress): Promise<Map<string, NativeSearchHit>> {
  const hits = new Map<string, NativeSearchHit>();
  const parsed = parseSearchQuery(query);
  if (!parsed || cancelled()) return hits;
  const plan = await index.plan(context, parsed, cancelled);
  if (cancelled()) return hits;
  const pending: NativeConversation[] = [];
  const previewIds: string[] = [];
  let tick = Date.now();
  for (const group of groups) {
    for (let i = 0; i < group.sessions.length; i++) {
      if (cancelled()) return hits;
      const session = group.sessions[i];
      const id = session.id;
      // Loaded snapshots may include a newer branch or unsaved edits. Always prefer the live object.
      let hit = findInMemorySearchHit(session, parsed);
      if (session.unloaded && !session.unreadable) {
        const revision = plan.revisions.get(id);
        const match = plan.matches.get(id);
        if (!revision || revision !== storage.snapshotDigest(context, id) ||
          (parsed.needsVerification && match !== undefined)) {
          pending.push(session);
        } else if (match) {
          hit = {
            sessionId: id, messageId: match.messageId, roundNum: match.roundNum, updatedAt: session.updatedAt,
            isTitleHit: false, snippet: '', highlightStart: 0, highlightEnd: 0, deferred: true,
          };
          if (hits.size < previewLimit) previewIds.push(id);
        }
      }
      if (hit) hits.set(id, hit);
      if (i % 128 === 127 && Date.now() - tick >= 12) {
        await yieldNativeTurn();
        tick = Date.now();
      }
    }
  }
  if (cancelled()) return hits;
  if (hits.size > 0 && (previewIds.length || pending.length)) progress?.(hits);
  await hydrateSearchPage(context, storage, query, hits, previewIds, cancelled);
  // Missing, stale, truncated or failed indexes are not proof of absence. Read only uncovered
  // snapshots and report new matches incrementally. Each read releases the persistence queue.
  let reported = hits.size;
  tick = Date.now();
  for (let i = 0; i < pending.length; i++) {
    if (cancelled()) return hits;
    const id = pending[i].id;
    const hit = await readHit(context, storage, id, parsed, cancelled);
    if (cancelled()) return hits;
    if (hit) hits.set(id, hit);
    if (hits.size !== reported && Date.now() - tick >= 200) {
      progress?.(hits);
      reported = hits.size;
      tick = Date.now();
    }
    if (i % 8 === 7) await yieldNativeTurn();
  }
  return hits;
}
