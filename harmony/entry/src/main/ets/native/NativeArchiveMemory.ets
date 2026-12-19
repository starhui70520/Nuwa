/**
 * 模块职责：会话历史压缩归档记忆（`NativeCompactionSpan`）的树形拓扑合法性校验与消息 ID 重映射工具。
 * 调用链与依赖：
 * - 上游：由 `NativeChatBackup.ets`（备份导入校验/克隆重映射）、会话分支克隆与持久化加载流程调用；
 * - 下游：依赖 `./NativeConversation` 中的 `NativeCompactionSpan`、`NativeConversationMessage`、`copyCompactionSpan` 与 `usableNativeReplyText`。
 * 核心约束：
 * 1. 无递归树遍历：`positions()` 使用显式栈单次迭代计算整棵消息树（含非活跃兄弟分支）的 DFS 欧拉序区间 `[index, end)` 与累计有效问答轮数 `rounds`，避免超长对话触发调用栈溢出；
 * 2. 严格祖先与轮数不变量：合法归档区间的 `startMessageId` 必须是 `endMessageId` 的严格祖先（`start.index < end.index && start.end > end.index`），起点角色为 `'user'`，终点为非模板有效回复，且祖先路径上的完整轮数差必须精确等于 `span.coveredRounds`。
 */
import {
  copyCompactionSpan, NativeCompactionSpan, NativeConversationMessage, usableNativeReplyText
} from './NativeConversation';

/** 消息树节点的欧拉序区间 `[index, end)` 与根到当前节点的累计有效对话轮数索引项。 */
interface ArchivePosition {
  index: number;
  end: number;
  rounds: number;
  message: NativeConversationMessage;
  children: ArchivePosition[];
}

/**
 * 在完整消息森林（含非活跃分支）上迭代构建各消息节点的欧拉区间与累计有效轮数映射表。
 */
function positions(messages: NativeConversationMessage[], templates: Set<string>): Map<string, ArchivePosition> {
  const nodes = new Map<string, ArchivePosition>();
  const stack: ArchivePosition[] = [];
  for (const message of messages) {
    const parent = message.parentId === null ? undefined : nodes.get(message.parentId);
    const complete = parent?.message.role === 'user' && usableNativeReplyText(message) && !templates.has(message.id);
    const node: ArchivePosition = {
      index: -1, end: -1, message: message, children: [],
      rounds: (parent?.rounds ?? 0) + (complete ? 1 : 0),
    };
    nodes.set(message.id, node);
    if (parent) parent.children.push(node);
    else stack.push(node);
  }
  let cursor = 0;
  while (stack.length) {
    const top = stack[stack.length - 1];
    if (top.index === -1) {
      top.index = cursor++;
      for (const child of top.children) stack.push(child);
    } else {
      top.end = cursor;
      stack.pop();
    }
  }
  return nodes;
}

/** 校验时间戳是否为 `[0, 8_640_000_000_000_000]`（ECMA-262 Date 上限）范围内的安全整数毫秒值。 */
export function validArchiveMillis(value?: number): boolean {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 && value <= 8_640_000_000_000_000;
}

/** 归一化非负整数 Token 估算值，非法值回退为 `0`。 */
function copyArchiveDocTypes(docTypes: Record<string, string> | undefined): Record<string, string> | undefined {
  if (!docTypes || typeof docTypes !== 'object' || Array.isArray(docTypes)) return undefined;
  const allowed = /^(?:rule_or_persona|reference|one_off|rule_replace:[^\s"']{1,200})$/;
  const copy: Record<string, string> = {};
  const keys = Object.keys(docTypes);
  for (let i = 0; i < keys.length; i++) {
    const key = keys[i];
    const value = docTypes[key];
    if (key.trim() && key.length <= 256 && typeof value === 'string' && allowed.test(value)) copy[key] = value;
  }
  return Object.keys(copy).length > 0 ? copy : undefined;
}

function estimate(value: number): number {
  return Number.isSafeInteger(value) && value >= 0 ? value : 0;
}

/**
 * 过滤并归一化会话的压缩归档记忆列表：剔除 ID 重复、字段缺失、起止节点不满足严格祖先关系或覆盖轮数失配的脏记录。
 */
export function validArchiveMemory(spans: NativeCompactionSpan[] | undefined,
  messages: NativeConversationMessage[], templates: Set<string>): NativeCompactionSpan[] | undefined {
  if (!Array.isArray(spans) || !spans.length) return undefined;
  const nodes = positions(messages, templates);
  const ids = new Set<string>();
  const result: NativeCompactionSpan[] = [];
  for (const span of spans) {
    if (!span || typeof span.id !== 'string' || !span.id.trim() || ids.has(span.id) ||
      typeof span.title !== 'string' || typeof span.summary !== 'string' || !span.summary.trim() ||
      !Number.isSafeInteger(span.coveredRounds) || span.coveredRounds < 1 || !validArchiveMillis(span.createdAt)) continue;
    const start = nodes.get(span.startMessageId);
    const end = nodes.get(span.endMessageId);
    if (!start || !end || start.message.role !== 'user' || !usableNativeReplyText(end.message) ||
      templates.has(end.message.id) || start.index >= end.index || start.end <= end.index ||
      end.rounds - start.rounds !== span.coveredRounds) continue;
    ids.add(span.id);
    result.push({
      id: span.id, startMessageId: span.startMessageId, endMessageId: span.endMessageId,
      coveredRounds: span.coveredRounds, title: span.title, summary: span.summary,
      originalTokensEstimate: estimate(span.originalTokensEstimate),
      summaryTokensEstimate: estimate(span.summaryTokensEstimate),
      keywords: Array.isArray(span.keywords) ?
        span.keywords.filter((word: string): boolean => typeof word === 'string' && !!word.trim()) : undefined,
      createdAt: span.createdAt, updatedAt: validArchiveMillis(span.updatedAt) ? span.updatedAt : span.createdAt,
      source: span.source === 'auto' ? 'auto' : 'manual', disabled: span.disabled === true ? true : undefined,
      docTypes: copyArchiveDocTypes(span.docTypes),
    });
  }
  return result.length ? result : undefined;
}

/**
 * 在会话克隆或备份合并重新生成消息 ID 后，按旧->新消息 ID 映射表重写归档记忆区间的起止消息引用；缺失任一端点的区间将被丢弃。
 */
export function remapArchiveMemory(spans: NativeCompactionSpan[] | undefined,
  mapping: Map<string, string>): NativeCompactionSpan[] | undefined {
  if (!spans?.length) return undefined;
  const result: NativeCompactionSpan[] = [];
  for (const span of spans) {
    const start = mapping.get(span.startMessageId);
    const end = mapping.get(span.endMessageId);
    if (!start || !end) continue;
    const copy = copyCompactionSpan(span);
    copy.startMessageId = start;
    copy.endMessageId = end;
    result.push(copy);
  }
  return result.length ? result : undefined;
}
