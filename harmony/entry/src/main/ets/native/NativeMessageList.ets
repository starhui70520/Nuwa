/**
 * 模块职责：实现聊天消息时间线的 ArkUI `LazyForEach` 虚拟列表数据源（`NativeMessageList`）与分页窗口区间计算，保障流式回复完成瞬间与向上翻页加载历史时的节点零闪烁复用。
 * 调用链与依赖：上游由聊天主界面消息滚动列表持有并绑定至 `LazyForEach`；下游仅依赖 `NativeConversation.ets` 的 `NativeConversationMessage`。
 * 核心约束：
 * 1. 流式到完结平滑过渡：当同一位置助手消息在生成态（`pending`/`streaming`）与终态（`done`/`stopped`/`error`）之间切换时，原位更新 `@Observed` 的 `NativeMessageRow.message` 而不更换 `row.key`，保留已挂载 `NativeMarkdown` 的渐进分块与 WebView 图表实例。
 * 2. 向上加载零重建：精确识别头部纯前置插入（`isPurePrepend`）并派发 `DataOperationType.ADD(index: 0)`，避免 `RELOAD` 导致当前视口内的已解码图片与公式闪烁重绘。
 */
import { NativeConversationMessage } from './NativeConversation';

/** 消息列表单次分页加载的默认条数。 */
export const CHAT_PAGE_SIZE = 40;

/** 供 `LazyForEach` 观察追踪的单行消息包装实体（`key` 稳定不变时原位响应式刷新子组件）。 */
@Observed
export class NativeMessageRow {
  readonly key: number;
  // The absolute index changes when an earlier page is prepended. Keep the row
  // identity stable while updating this position so LazyForEach can retain the
  // mounted Markdown/image subtree.
  index: number;
  message: NativeConversationMessage;

  constructor(key: number, index: number, message: NativeConversationMessage) {
    this.key = key;
    this.index = index;
    this.message = message;
  }
}

/** 可见消息路径上的半开分页切片区间 `[start, end)`。 */
export interface NativeMessageRange {
  start: number;
  end: number;
}

/** 计算从消息树路径顶部或底部截取至多 `count` 条消息的分页下标区间。 */
export function nativeMessageRange(total: number, count: number, fromTop: boolean): NativeMessageRange {
  return fromTop ? { start: 0, end: Math.min(total, count) } :
    { start: Math.max(0, total - count), end: total };
}

function isGeneratingReply(message: NativeConversationMessage): boolean {
  return message.role === 'assistant' && (message.status === 'pending' || message.status === 'streaming');
}

function isSettledReply(message: NativeConversationMessage): boolean {
  return message.role === 'assistant' &&
    (message.status === 'done' || message.status === 'error' || message.status === 'stopped');
}

/**
 * 聊天消息虚拟列表 `IDataSource` 实现：将路径切片差异精确映射为尾部 `ADD`、头部 `ADD` 或全量 `RELOAD` 数据集变更通知。
 */
export class NativeMessageList implements IDataSource {
  private rows: NativeMessageRow[] = [];
  private listeners: DataChangeListener[] = [];
  private sequence: number = 0;

  totalCount(): number {
    return this.rows.length;
  }

  getData(index: number): NativeMessageRow {
    return this.rows[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (!this.listeners.includes(listener)) this.listeners.push(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    this.listeners = this.listeners.filter((item: DataChangeListener): boolean => item !== listener);
  }

  update(path: NativeConversationMessage[], range: NativeMessageRange, keepReplyView: boolean = true): void {
    const byId = new Map<string, NativeMessageRow>();
    for (const row of this.rows) byId.set(row.message.id, row);
    const next: NativeMessageRow[] = [];
    let unchangedPrefix = 0;
    for (let index = range.start; index < range.end; index++) {
      const message = path[index];
      const prior = byId.get(message.id);
      const replyTransition = prior && keepReplyView &&
        ((isGeneratingReply(prior.message) && isSettledReply(message)) ||
          (isSettledReply(prior.message) && isGeneratingReply(message)));
      let row: NativeMessageRow;
      // Settled controls capture their message when mounted. Rebuild just this row
      // across edit / restore so its copy, read, retry and attribution all agree.
      const revisionChanged = prior && (prior.message.replyEdit?.edited_at !== message.replyEdit?.edited_at ||
        (!!message.replyEdit && (prior.message.content !== message.content ||
          prior.message.replyEdit?.original !== message.replyEdit.original)));
      if (prior && !revisionChanged) {
        row = prior;
        row.index = index;
        // Reuse by stable message id even when the storage layer materializes a
        // fresh object during prepend or an SSE delta. Assignment keeps the
        // observed row current while preserving the mounted Markdown/image
        // subtree and its LazyForEach key.
        if (prior.message !== message || replyTransition) row.message = message;
      } else {
        row = new NativeMessageRow(++this.sequence, index, message);
      }
      if (next.length === unchangedPrefix && row === this.rows[next.length]) unchangedPrefix++;
      next.push(row);
    }
    const previousCount = this.rows.length;
    if (unchangedPrefix === previousCount && previousCount === next.length) return;
    // Detect pure prepend (loading earlier history upward) so LazyForEach inserts at index 0
    // WITHOUT tearing down and remounting all currently visible messages and decoded image tiles!
    let isPurePrepend = false;
    const prependCount = next.length - previousCount;
    if (previousCount > 0 && prependCount > 0) {
      isPurePrepend = true;
      for (let i = 0; i < previousCount; i++) {
        if (next[prependCount + i] !== this.rows[i]) {
          isPurePrepend = false;
          break;
        }
      }
    }
    this.rows = next;
    // LazyForEach requires one notification API for appends, prepends, and reloads.
    let operation: DataOperation;
    if (unchangedPrefix === previousCount && next.length > previousCount) {
      operation = { type: DataOperationType.ADD, index: previousCount, count: next.length - previousCount };
    } else if (isPurePrepend) {
      operation = { type: DataOperationType.ADD, index: 0, count: prependCount };
    } else {
      operation = { type: DataOperationType.RELOAD };
    }
    this.listeners.forEach((listener: DataChangeListener): void => listener.onDatasetChange([operation]));
  }
}
