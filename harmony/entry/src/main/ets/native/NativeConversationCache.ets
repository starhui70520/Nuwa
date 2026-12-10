import { NativeConversation } from './NativeConversation';
import { isHarmonyLowPerfDevice } from './NativeDevicePerf';

const CONVERSATION_CACHE_LIMIT = 5;
const LOW_PERF_CONVERSATION_CACHE_LIMIT = 2;
const GIANT_SESSION_MESSAGE_THRESHOLD = 400;

export class NativeConversationCache {
  private readonly saved = new WeakSet<NativeConversation>();
  private readonly access = new Map<string, number>();
  private sequence: number = 0;

  touch(id: string): void {
    this.access.set(id, ++this.sequence);
  }

  forget(id: string): void {
    this.access.delete(id);
  }

  confirm(sessions: NativeConversation[], written?: Set<string>): void {
    for (const session of sessions) {
      if (!session.unloaded && !session.unreadable && (!written || written.has(session.id))) {
        this.saved.add(session);
      }
    }
  }

  evictable(sessions: NativeConversation[], protectedIds: Set<string>, limitOverride?: number): string[] {
    const loaded = sessions.filter((session: NativeConversation): boolean => !session.unloaded && !session.unreadable);
    const limit = limitOverride !== undefined ? Math.max(0, limitOverride) :
      (isHarmonyLowPerfDevice() ? LOW_PERF_CONVERSATION_CACHE_LIMIT : CONVERSATION_CACHE_LIMIT);
    const candidates = loaded.filter((session: NativeConversation): boolean =>
      this.saved.has(session) && !protectedIds.has(session.id));
    if (candidates.length === 0) return [];

    // Always release giant (>400-message) non-active sessions immediately so 1,000-round chats
    // never stay pinned in ArkTS heap after switching to a new or lighter conversation.
    const forcedGiantIds = new Set<string>();
    const forcedGiant: string[] = [];
    for (const session of candidates) {
      if (session.messages.length >= GIANT_SESSION_MESSAGE_THRESHOLD) {
        forcedGiantIds.add(session.id);
        forcedGiant.push(session.id);
      }
    }

    const remainingExcess = (loaded.length - forcedGiant.length) - limit;
    if (remainingExcess <= 0) {
      return forcedGiant;
    }
    const lruExtra = candidates
      .filter((session: NativeConversation): boolean => !forcedGiantIds.has(session.id))
      .sort((left: NativeConversation, right: NativeConversation): number =>
        (this.access.get(left.id) ?? 0) - (this.access.get(right.id) ?? 0))
      .slice(0, remainingExcess)
      .map<string>((session: NativeConversation): string => session.id);
    return forcedGiant.concat(lruExtra);
  }
}
