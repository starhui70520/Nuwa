/**
 * 模块职责：管理已加载进 ArkTS 堆内存的完整会话正文（`NativeConversation`）的 LRU 驻留预算与超大会话即时卸载策略。
 * 调用链与依赖：上游由聊天主页状态管理层在会话保存确认、切换选中会话或收到系统低内存通知时调用；下游依赖 `NativeConversation.ets` 与 `NativeDevicePerf.ets`（区分常规设备与低性能设备缓存上限）。
 * 核心约束：
 * 1. 未持久化绝对保护：仅已被 `confirm` 标记进 `saved`（`WeakSet`）且不在 `protectedIds`（如当前激活会话或正在流式回复的会话）内的会话才允许被逐出为 `unloaded` 摘要态，杜绝未落盘数据丢失。
 * 2. 超大会话即时释放：消息总数 >= 400（`GIANT_SESSION_MESSAGE_THRESHOLD`）的非受保护大对话在切走后无条件优先逐出，防止千轮角色扮演会话常驻内存引发 OOM。
 */
import { NativeConversation } from './NativeConversation';
import { isHarmonyLowPerfDevice } from './NativeDevicePerf';

const CONVERSATION_CACHE_LIMIT = 5;
const LOW_PERF_CONVERSATION_CACHE_LIMIT = 2;
const GIANT_SESSION_MESSAGE_THRESHOLD = 400;

/**
 * 会话正文内存驻留 LRU 追踪与逐出决策器。
 */
export class NativeConversationCache {
  private readonly saved = new WeakSet<NativeConversation>();
  private readonly access = new Map<string, number>();
  private sequence: number = 0;

  /** 记录指定会话 ID 被最近访问，推进其单调访问序号。 */
  touch(id: string): void {
    this.access.set(id, ++this.sequence);
  }

  /** 在会话被删除时清理其访问序号记录。 */
  forget(id: string): void {
    this.access.delete(id);
  }

  /** 标记指定集合（或全部已加载且非损坏）的会话对象引用已成功持久化落盘，允许后续在内存回收时安全卸载其正文。 */
  confirm(sessions: NativeConversation[], written?: Set<string>): void {
    for (const session of sessions) {
      if (!session.unloaded && !session.unreadable && (!written || written.has(session.id))) {
        this.saved.add(session);
      }
    }
  }

  /**
   * 计算当前可安全卸载为 `unloaded` 摘要态的会话 ID 列表（优先强制回收 >= 400 条消息的非活跃超大会话，再按 LRU 淘汰超出配额的常规会话）。
   */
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
