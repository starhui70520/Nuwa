/**
 * 模块职责：定义 HarmonyOS 原生多分支会话树（`NativeConversation`）、消息节点（`NativeConversationMessage`）、压缩跨度与记忆回溯的核心不可变数据结构及树形演进纯函数。
 * 调用链与依赖：
 * - 上游被整个 `ets/native/` 会话层（`NativeChatStorage.ets`、`NativeReplyStream.ets`、`NativeContextCompaction.ets`、`NativeMessageList.ets`、`NativeHistorySearch.ets` 等）广泛引用；
 * - 下游依赖 `@kit.ArkTS`（UUID 生成）、`NativeChatSources.ets`、`NativeChatAttachments.ets`、`NativeRequestUsage.ets`、`NativeReplyNotice.ets`、`NativeToolTimeline.ets`、`NativeReadLinks.ets` 与 `NativeReplyPrefill.ets`。
 * 核心约束：
 * 1. 不可变更新契约：所有会话与消息变换函数（`appendBranch`、`selectMessageVersion`、`updateConversationMessage`、`branchConversation` 等）均返回浅拷贝新引用，保障 ArkUI 状态侦测与并发持久化快照隔离。
 * 2. 多版本树不变量：通过 `rootMessageId` 与每个节点的 `parentId` / `selectedChildId` 唯一确定当前激活的线性可见消息路径（`visibleMessages`），编辑重发或重新生成时保留历史兄弟分支不丢失。
 * 3. 时间分组效率：`groupConversations` 基于本地日历零点边界对已排序列表单遍扫描，仅在跨自然月时才实例化 `Date` 对象。
 */
import { util } from '@kit.ArkTS';
import { copyNativeFixedMemories, NativeFixedMemory, remapNativeFixedMemories } from './NativeFixedMemory';
import { NativeChatSource, NativeChatCitation } from './NativeChatSources';
import type { NativeExternalProvider } from './NativeSearchTools';
import type { NativeAttachment } from './NativeChatAttachments';
import type { NativeMessageUsage } from './NativeRequestUsage';
import { NativeReplyFailure } from './NativeReplyNotice';
import { settleInterruptedNativeToolTimeline } from './NativeToolTimeline';
import type { NativeToolTimelineView } from './NativeToolTimeline';
import { NativeReadLink } from './NativeReadLinks';
import { NativePrefillBlock, copyNativePrefillBlocks } from './NativeReplyPrefill';

/** 关联在单条助手消息上的历史原文召回记录（召回轮次号、所属记忆标题及可选注入块文本）。 */
export interface NativeRecalledMemory {
  roundNumbers: number[];
  spanTitles: string[];
  blockText?: string;
}

/** 非破坏性上下文压缩记忆跨度持久化模型，通过首尾消息 ID 锚定在特定对话分支区间上。 */
export interface NativeCompactionSpan {
  id: string;
  startMessageId: string;
  endMessageId: string;
  coveredRounds: number;
  originalTokensEstimate: number;
  summaryTokensEstimate: number;
  title: string;
  summary: string;
  keywords?: string[];
  docTypes?: Record<string, string>;
  createdAt: number;
  updatedAt: number;
  source: 'auto' | 'manual';
  disabled?: boolean;
}

/** 兼容早期 v1 线性转录格式的最小消息字段集（角色、正文与思考过程）。 */
export interface NativeStoredMessage {
  role: string;
  content: string;
  reasoning: string;
}

// Public archives retain attribution but intentionally omit the first, private draft.
export interface NativeReplyEdit {
  edited_at: number;
  original?: string;
}

export const NATIVE_REPLY_EDIT_LIMIT: number = 32768;
export const NATIVE_REPLY_EDIT_LAST_MS: number = 253402300799999;

// Restored originals are literal text, including technical examples of reasoning tags.
export function validNativeReplyOriginal(text: string): boolean {
  return typeof text === 'string' && text.length <= NATIVE_REPLY_EDIT_LIMIT && !!text.trim() &&
    !text.includes('\u0000');
}

export function validNativeReplyBody(text: string): boolean {
  return validNativeReplyOriginal(text) &&
    !/<\/?(?:think|thinking|reasoning|analysis)(?:\s|>)/i.test(text);
}

export function readNativeReplyEdit(value?: NativeReplyEdit, includeOriginal: boolean = true): NativeReplyEdit | undefined {
  if (!value || !Number.isSafeInteger(value.edited_at) || value.edited_at <= 0 ||
    value.edited_at > NATIVE_REPLY_EDIT_LAST_MS) return undefined;
  const edit: NativeReplyEdit = { edited_at: value.edited_at };
  if (includeOriginal && value.original && validNativeReplyOriginal(value.original)) edit.original = value.original;
  return edit;
}

/** 多分支会话树中的完整消息节点模型（包含父子指针、流式状态、工具时间线、引用角标、附件、Token 用量等）。 */
export interface NativeConversationMessage extends NativeStoredMessage {
  id: string;
  replyEdit?: NativeReplyEdit;
  archiveStructuredReply?: boolean;
  createdAt: number;
  parentId: string | null;
  selectedChildId?: string;
  status?: string;
  failure?: NativeReplyFailure;
  model?: string;
  billingSource?: string;
  stopReason?: string;
  canPrefill?: boolean;
  creationStage?: 'director' | 'character' | 'synthesis';
  prefillBlocks?: NativePrefillBlock[];
  thinking?: boolean;
  search?: boolean;
  searchProvider?: NativeExternalProvider;
  thinkingSignature?: string;
  latestReminder?: string;
  sources?: NativeChatSource[];
  toolTimeline?: NativeToolTimelineView;
  readLinks?: NativeReadLink[];
  citations?: NativeChatCitation[];
  files?: NativeAttachment[];
  usage?: NativeMessageUsage;
  /** The bill is still accurate but its input no longer describes this branch after an edit. */
  contextMeasurementStale?: boolean;
  recalledMemory?: NativeRecalledMemory;
}

/** 存储在 `index.json` 目录及侧边栏列表中的轻量会话摘要元数据。 */
export interface NativeConversationSummary {
  id: string;
  // Original ZIP ID when a local ID collision created a new branch.
  archiveSessionId?: string;
  title: string;
  createdAt: number;
  updatedAt: number;
  pinnedAt?: number;
}

/** 完整会话实体：在摘要元数据基础上承载消息树数组、上下文压缩跨度、导入归档侧车 JSON 及加载状态标记。 */
export interface NativeConversation extends NativeConversationSummary {
  // The selected root and child links identify the visible path through all versions.
  rootMessageId: string | null;
  messages: NativeConversationMessage[];
  // Non-destructive chunked context compaction spans and per-session auto-compact toggle.
  compactions?: NativeCompactionSpan[];
  compactionsUpdatedAt?: number;
  fixedMemories?: NativeFixedMemory[];
  fixedMemoriesUpdatedAt?: number;
  autoCompact?: boolean;
  // Imported fragments and original image bytes are retained for portable exports.
  archiveJson?: string;
  // An indexed conversation whose body has not been opened yet.
  unloaded?: boolean;
  // Runtime row backed by an intact index entry whose snapshot could not be read.
  unreadable?: boolean;
}

/** 全局会话库内存状态（全部会话列表及当前激活会话 ID）。 */
export interface NativeConversationState {
  sessions: NativeConversation[];
  activeId: string | null;
}

/** 侧边栏按置顶及时间维度（今天、昨天、7 天内、30 天内、YYYY-MM）聚合后的会话分组。 */
export interface NativeConversationGroup {
  key: string;
  label: string;
  sessions: NativeConversation[];
}

const TITLE_LENGTH = 36;

/** 根据索引摘要构造正文尚未从磁盘读取的占位会话对象（`unloaded: true`）。 */
export function unloadedConversation(summary: NativeConversationSummary): NativeConversation {
  return {
    id: summary.id, title: summary.title, createdAt: summary.createdAt, updatedAt: summary.updatedAt,
    archiveSessionId: summary.archiveSessionId, pinnedAt: summary.pinnedAt, rootMessageId: null, messages: [], unloaded: true,
  };
}

/** 根据索引摘要构造磁盘快照损坏或校验失败的降级占位会话对象（`unreadable: true`）。 */
export function unreadableConversation(summary: NativeConversationSummary): NativeConversation {
  return {
    id: summary.id, title: summary.title, createdAt: summary.createdAt, updatedAt: summary.updatedAt,
    archiveSessionId: summary.archiveSessionId, pinnedAt: summary.pinnedAt, rootMessageId: null, messages: [], unreadable: true,
  };
}

/** 创建一条带随机 UUID 的全新空白会话。 */
export function createConversation(now: number = Date.now()): NativeConversation {
  return {
    id: util.generateRandomUUID(true),
    title: '',
    createdAt: now,
    updatedAt: now,
    rootMessageId: null,
    messages: [],
  };
}

/** 创建单条新的会话消息节点（初始 `parentId` 为 `null`，待 `appendBranch` 挂载连接）。 */
export function createConversationMessage(role: string, content: string, reasoning: string,
  now: number = Date.now(), status?: string, model?: string): NativeConversationMessage {
  return {
    id: util.generateRandomUUID(true),
    role: role,
    content: content,
    reasoning: reasoning,
    createdAt: now,
    parentId: null,
    status: status,
    model: model,
  };
}

/** 判定单条助手消息是否包含有效且非拒答（`stopReason !== 'refusal'`）的已完成/已停止正文。 */
export function usableNativeReplyText(message: NativeConversationMessage): boolean {
  return message.role === 'assistant' && !!message.content.trim() && message.stopReason !== 'refusal' &&
    (message.status === 'done' || message.status === 'stopped');
}

function copyDocTypes(docTypes: Record<string, string> | undefined): Record<string, string> | undefined {
  if (!docTypes) return undefined;
  const copy: Record<string, string> = {};
  const keys = Object.keys(docTypes);
  for (let i = 0; i < keys.length; i++) {
    copy[keys[i]] = docTypes[keys[i]];
  }
  return keys.length > 0 ? copy : undefined;
}

/** 深拷贝单条压缩跨度对象（含关键词数组与文档分类复制）。 */
export function copyCompactionSpan(span: NativeCompactionSpan): NativeCompactionSpan {
  return {
    id: span.id,
    startMessageId: span.startMessageId,
    endMessageId: span.endMessageId,
    coveredRounds: span.coveredRounds,
    originalTokensEstimate: span.originalTokensEstimate,
    summaryTokensEstimate: span.summaryTokensEstimate,
    title: span.title,
    summary: span.summary,
    keywords: span.keywords ? span.keywords.slice() : undefined,
    docTypes: copyDocTypes(span.docTypes),
    createdAt: span.createdAt,
    updatedAt: span.updatedAt,
    source: span.source,
    disabled: span.disabled,
  };
}

/** 深拷贝压缩跨度数组；若为空或未定义则统一归一化为 `undefined`。 */
export function copyCompactionSpans(spans: NativeCompactionSpan[] | undefined): NativeCompactionSpan[] | undefined {
  if (!spans || spans.length === 0) return undefined;
  return spans.map((item: NativeCompactionSpan): NativeCompactionSpan => copyCompactionSpan(item));
}

function copyConversation(session: NativeConversation): NativeConversation {
  return {
    id: session.id,
    title: session.title,
    createdAt: session.createdAt,
    updatedAt: session.updatedAt,
    pinnedAt: session.pinnedAt,
    rootMessageId: session.rootMessageId,
    messages: session.messages,
    compactions: copyCompactionSpans(session.compactions),
    compactionsUpdatedAt: session.compactionsUpdatedAt,
    fixedMemories: copyNativeFixedMemories(session.fixedMemories),
    fixedMemoriesUpdatedAt: session.fixedMemoriesUpdatedAt,
    autoCompact: session.autoCompact,
    archiveJson: session.archiveJson,
    archiveSessionId: session.archiveSessionId,
    unloaded: session.unloaded ? true : undefined,
    unreadable: session.unreadable ? true : undefined,
  };
}

export function copyMessage(message: NativeConversationMessage): NativeConversationMessage {
  return {
    id: message.id,
    replyEdit: readNativeReplyEdit(message.replyEdit),
    archiveStructuredReply: message.archiveStructuredReply,
    contextMeasurementStale: message.contextMeasurementStale,
    role: message.role,
    content: message.content,
    reasoning: message.reasoning,
    createdAt: message.createdAt,
    parentId: message.parentId,
    selectedChildId: message.selectedChildId,
    status: message.status,
    failure: message.failure,
    model: message.model,
    billingSource: message.billingSource,
    stopReason: message.stopReason,
    canPrefill: message.canPrefill,
    creationStage: message.creationStage,
    prefillBlocks: copyNativePrefillBlocks(message.prefillBlocks),
    thinking: message.thinking,
    search: message.search,
    searchProvider: message.searchProvider,
    thinkingSignature: message.thinkingSignature,
    latestReminder: message.latestReminder,
    sources: message.sources,
    toolTimeline: message.toolTimeline,
    readLinks: message.readLinks,
    citations: message.citations,
    files: message.files,
    usage: message.usage
      ? {
          inputTokens: message.usage.inputTokens,
          outputTokens: message.usage.outputTokens,
          cachedInputTokens: message.usage.cachedInputTokens,
          lastRequestInputTokens: message.usage.lastRequestInputTokens,
          lastRequestOutputTokens: message.usage.lastRequestOutputTokens,
          requestCompactionsUpdatedAt: message.usage.requestCompactionsUpdatedAt,
        }
      : undefined,
    recalledMemory: message.recalledMemory
      ? {
          roundNumbers: message.recalledMemory.roundNumbers.slice(),
          spanTitles: message.recalledMemory.spanTitles.slice(),
          blockText: message.recalledMemory.blockText,
        }
      : undefined,
  };
}

/**
 * 沿着 `rootMessageId -> selectedChildId` 指针链遍历当前选中的线性可见消息序列（内置 `byId.delete` 防环死锁保护）。
 */
export function visibleMessages(session: NativeConversation): NativeConversationMessage[] {
  const byId = new Map<string, NativeConversationMessage>();
  for (const message of session.messages) {
    byId.set(message.id, message);
  }
  const path: NativeConversationMessage[] = [];
  let id: string | null = session.rootMessageId;
  while (id !== null) {
    const message = byId.get(id);
    if (!message) {
      break;
    }
    path.push(message);
    byId.delete(id);
    id = message.selectedChildId ?? null;
  }
  return path;
}

function conversationTitle(messages: NativeConversationMessage[]): string {
  const prompt = messages.find((message: NativeConversationMessage): boolean =>
    message.role === 'user' && !!message.content.trim());
  const title = prompt?.content.trim().replace(/\s+/g, ' ') ?? '';
  const characters = Array.from(title);
  return characters.length > TITLE_LENGTH ? `${characters.slice(0, TITLE_LENGTH).join('')}…` : title;
}

/**
 * 在指定父节点 `parentId`（`null` 表示新的根分支）下追加一条线性消息链，自动将父节点的 `selectedChildId` 切换到新分支首节点，并在会话无标题时自动提取首条用户消息前 36 个字符作为标题。
 */
export function appendBranch(session: NativeConversation, parentId: string | null,
  messages: NativeConversationMessage[], now: number = Date.now(), deriveTitle: boolean = true): NativeConversation {
  if (messages.length === 0) {
    return session;
  }
  if (parentId !== null && !session.messages.some((message: NativeConversationMessage): boolean =>
    message.id === parentId)) {
    throw new Error('Conversation branch parent is missing');
  }
  const next = copyConversation(session);
  next.updatedAt = now;
  if (deriveTitle && !next.title) {
    next.title = conversationTitle(messages);
  }
  const firstId = messages[0].id;
  // Select the new path while preserving the previous versions and their descendants.
  if (parentId === null) {
    next.rootMessageId = firstId;
  }
  const previous = session.messages.map((message: NativeConversationMessage): NativeConversationMessage => {
    if (message.id !== parentId) {
      return message;
    }
    const parent = copyMessage(message);
    parent.selectedChildId = firstId;
    return parent;
  });
  const added = messages.map((message: NativeConversationMessage, index: number): NativeConversationMessage => {
    const node = copyMessage(message);
    node.parentId = index === 0 ? parentId : messages[index - 1].id;
    node.selectedChildId = messages[index + 1]?.id;
    return node;
  });
  next.messages = [...previous, ...added];
  return next;
}

/** 查询与指定消息共享同一父节点的所有同级版本分支消息（用于 UI `< 1/3 >` 版本切换器）。 */
export function messageVersions(session: NativeConversation, messageId: string): NativeConversationMessage[] {
  const message = session.messages.find((item: NativeConversationMessage): boolean => item.id === messageId);
  return message ? session.messages.filter((item: NativeConversationMessage): boolean =>
    item.parentId === message.parentId) : [];
}

/** 切换到指定消息所在的兄弟分支版本（更新根指针或父节点的 `selectedChildId`）。 */
export function selectMessageVersion(session: NativeConversation, messageId: string): NativeConversation {
  const message = session.messages.find((item: NativeConversationMessage): boolean => item.id === messageId);
  if (!message || !visibleMessages(session).some((item: NativeConversationMessage): boolean =>
    item.parentId === message.parentId && item.id !== messageId)) {
    return session;
  }
  const next = copyConversation(session);
  if (message.parentId === null) {
    next.rootMessageId = messageId;
    return next;
  }
  next.messages = session.messages.map((item: NativeConversationMessage): NativeConversationMessage => {
    if (item.id !== message.parentId) {
      return item;
    }
    const parent = copyMessage(item);
    parent.selectedChildId = messageId;
    return parent;
  });
  return next;
}

/** 分支裁剪操作结果，包含更新后的会话、被删节点数及仅被已删分支引用的本地附件 ID。 */
export interface NativeBranchDeletionResult {
  session: NativeConversation;
  removedCount: number;
  orphanedLocalIds: string[];
}

function removeConversationSubtrees(
  session: NativeConversation,
  rootIdsToRemove: Set<string>,
  resolvedParent: string | null,
  nextSelectedId: string,
  now: number,
): NativeBranchDeletionResult {
  const childrenByParent = new Map<string, string[]>();
  for (let i = 0; i < session.messages.length; i++) {
    const msg = session.messages[i];
    if (msg.parentId !== null) {
      const list = childrenByParent.get(msg.parentId);
      if (list) list.push(msg.id);
      else childrenByParent.set(msg.parentId, [msg.id]);
    }
  }
  const removedIds = new Set<string>();
  const queue: string[] = [];
  rootIdsToRemove.forEach((id: string): void => {
    removedIds.add(id);
    queue.push(id);
  });
  let head = 0;
  while (head < queue.length) {
    const cur = queue[head++];
    const children = childrenByParent.get(cur);
    if (!children) continue;
    for (let i = 0; i < children.length; i++) {
      const cid = children[i];
      if (!removedIds.has(cid)) {
        removedIds.add(cid);
        queue.push(cid);
      }
    }
  }
  const surviving: NativeConversationMessage[] = [];
  const removedLocalIds = new Set<string>();
  const survivingLocalIds = new Set<string>();
  for (let i = 0; i < session.messages.length; i++) {
    const msg = session.messages[i];
    const files: NativeAttachment[] = msg.files ?? [];
    if (removedIds.has(msg.id)) {
      for (let f = 0; f < files.length; f++) {
        const file: NativeAttachment = files[f];
        if (file.local && file.id) removedLocalIds.add(file.id);
      }
      continue;
    }
    for (let f = 0; f < files.length; f++) {
      const file: NativeAttachment = files[f];
      if (file.local && file.id) survivingLocalIds.add(file.id);
    }
    if (msg.id === resolvedParent) {
      const parentCopy = copyMessage(msg);
      parentCopy.selectedChildId = nextSelectedId;
      surviving.push(parentCopy);
    } else if (msg.selectedChildId && removedIds.has(msg.selectedChildId)) {
      const cleared = copyMessage(msg);
      cleared.selectedChildId = undefined;
      surviving.push(cleared);
    } else {
      surviving.push(msg);
    }
  }
  const next = copyConversation(session);
  next.messages = surviving;
  next.updatedAt = now;
  if (resolvedParent === null || (next.rootMessageId !== null && removedIds.has(next.rootMessageId))) {
    next.rootMessageId = nextSelectedId;
  }
  if (session.compactions && session.compactions.length > 0) {
    const filtered: NativeCompactionSpan[] = [];
    for (let i = 0; i < session.compactions.length; i++) {
      const span = session.compactions[i];
      if (!removedIds.has(span.startMessageId) && !removedIds.has(span.endMessageId)) {
        filtered.push(copyCompactionSpan(span));
      }
    }
    if (filtered.length !== session.compactions.length) {
      next.compactions = filtered.length > 0 ? filtered : undefined;
      next.compactionsUpdatedAt = now;
    }
  }
  if (next.fixedMemories?.length) {
    const kept = next.fixedMemories.filter((item: NativeFixedMemory): boolean =>
      !item.sourceMessageIds.some((id: string): boolean => removedIds.has(id)));
    if (kept.length !== next.fixedMemories.length) {
      next.fixedMemories = kept;
      next.fixedMemoriesUpdatedAt = Math.max(now, (session.fixedMemoriesUpdatedAt ?? 0) + 1);
    }
  }
  const orphanedLocalIds: string[] = [];
  removedLocalIds.forEach((id: string): void => {
    if (!survivingLocalIds.has(id)) orphanedLocalIds.push(id);
  });
  return { session: next, removedCount: removedIds.size, orphanedLocalIds: orphanedLocalIds };
}

/** 递归删除指定兄弟分支及其子孙节点，自动切换至相邻保留分支并清理失效压缩跨度（同级版本数 < 2 时无操作）。 */
export function deleteConversationBranch(
  session: NativeConversation,
  targetMessageId: string,
  now: number = Date.now(),
): NativeBranchDeletionResult {
  const siblings = messageVersions(session, targetMessageId);
  if (siblings.length < 2) {
    return { session: session, removedCount: 0, orphanedLocalIds: [] };
  }
  const targetIdx = siblings.findIndex((item: NativeConversationMessage): boolean => item.id === targetMessageId);
  if (targetIdx < 0) {
    return { session: session, removedCount: 0, orphanedLocalIds: [] };
  }
  const resolvedParent: string | null = siblings[targetIdx].parentId;
  const fallbackId: string = targetIdx > 0 ? siblings[targetIdx - 1].id : siblings[targetIdx + 1].id;
  const roots = new Set<string>();
  roots.add(targetMessageId);
  return removeConversationSubtrees(session, roots, resolvedParent, fallbackId, now);
}

/** 仅保留指定兄弟分支（及其后代），批量裁剪同一父节点下所有其余冗余兄弟分支并清理失效压缩跨度。 */
export function pruneOtherConversationBranches(
  session: NativeConversation,
  keepMessageId: string,
  now: number = Date.now(),
): NativeBranchDeletionResult {
  const siblings = messageVersions(session, keepMessageId);
  if (siblings.length < 2) {
    return { session: session, removedCount: 0, orphanedLocalIds: [] };
  }
  const keepIdx = siblings.findIndex((item: NativeConversationMessage): boolean => item.id === keepMessageId);
  if (keepIdx < 0) {
    return { session: session, removedCount: 0, orphanedLocalIds: [] };
  }
  const resolvedParent: string | null = siblings[keepIdx].parentId;
  const otherRoots = new Set<string>();
  for (let i = 0; i < siblings.length; i++) {
    if (siblings[i].id !== keepMessageId) otherRoots.add(siblings[i].id);
  }
  if (otherRoots.size === 0) {
    return { session: session, removedCount: 0, orphanedLocalIds: [] };
  }
  return removeConversationSubtrees(session, otherRoots, resolvedParent, keepMessageId, now);
}

/** 不可变地更新会话中指定 ID 消息的内容、推理流、工具状态、用量及记忆回溯等字段。 */
export function updateConversationMessage(session: NativeConversation, message: NativeConversationMessage,
  updatedAt: number = session.updatedAt): NativeConversation {
  const index = session.messages.findIndex((item: NativeConversationMessage): boolean => item.id === message.id);
  if (index < 0) {
    return session;
  }
  const previous = session.messages[index];
  const updated = copyMessage(previous);
  updated.content = message.content;
  updated.replyEdit = readNativeReplyEdit(message.replyEdit);
  updated.archiveStructuredReply = message.archiveStructuredReply;
  updated.reasoning = message.reasoning;
  updated.status = message.status;
  updated.failure = message.failure;
  updated.model = message.model;
  updated.billingSource = message.billingSource;
  updated.stopReason = message.stopReason;
  updated.canPrefill = message.canPrefill;
  updated.creationStage = message.creationStage;
  updated.prefillBlocks = copyNativePrefillBlocks(message.prefillBlocks);
  updated.thinking = message.thinking;
  updated.search = message.search;
  updated.searchProvider = message.searchProvider;
  updated.thinkingSignature = message.thinkingSignature;
  updated.latestReminder = message.latestReminder;
  updated.sources = message.sources;
  updated.toolTimeline = message.toolTimeline;
  updated.readLinks = message.readLinks;
  updated.citations = message.citations;
  updated.files = message.files ?? previous.files;
  updated.usage = message.usage ?? previous.usage;
  updated.contextMeasurementStale = message.usage ? message.contextMeasurementStale : previous.contextMeasurementStale;
  updated.recalledMemory = message.recalledMemory ?? previous.recalledMemory;
  const next = copyConversation(session);
  next.updatedAt = updatedAt;
  next.messages = session.messages.slice();
  next.messages[index] = updated;
  return next;
}

/** 用独立保存的完整消息快照原子替换同 ID 节点，供原位重试失败或中止时无损恢复原回复。 */
export function restoreConversationMessage(session: NativeConversation, snapshot: NativeConversationMessage,
  updatedAt: number = Date.now()): NativeConversation {
  const index = session.messages.findIndex((item: NativeConversationMessage): boolean => item.id === snapshot.id);
  if (index < 0) {
    return session;
  }
  const next = copyConversation(session);
  next.messages = session.messages.slice();
  next.messages[index] = snapshot;
  next.updatedAt = updatedAt;
  return next;
}

/** 更新会话的上下文压缩跨度数组，并保证 `compactionsUpdatedAt` 版本时间戳严格单调递增。 */
export function updateConversationCompactions(session: NativeConversation,
  compactions: NativeCompactionSpan[] | undefined, compactionsUpdatedAt: number = Date.now()): NativeConversation {
  const next = copyConversation(session);
  next.compactions = copyCompactionSpans(compactions);
  next.compactionsUpdatedAt = Math.max(compactionsUpdatedAt, (session.compactionsUpdatedAt ?? 0) + 1);
  return next;
}

/** Keep even an empty collection and revision, so an older import cannot resurrect removed pins. */
export function setConversationFixedMemories(session: NativeConversation, items: NativeFixedMemory[],
  now: number = Date.now()): NativeConversation {
  const next = copyConversation(session);
  next.fixedMemories = copyNativeFixedMemories(items);
  next.fixedMemoriesUpdatedAt = Math.max(now, (session.fixedMemoriesUpdatedAt ?? 0) + 1);
  next.updatedAt = Math.max(session.updatedAt, now);
  return next;
}

/** 切换单条会话的自动上下文压缩开关。 */
export function setConversationAutoCompact(session: NativeConversation, enabled: boolean): NativeConversation {
  if (session.autoCompact === enabled) {
    return session;
  }
  const next = copyConversation(session);
  next.autoCompact = enabled;
  return next;
}

/** 在当前可见分支的消息中替换指定 `attachmentId` 的附件元数据（例如本地文件上传成功后回填 `serverId`）。 */
export function replaceConversationAttachment(session: NativeConversation, attachmentId: string,
  replacement: NativeAttachment): NativeConversation {
  const activeIds = new Set<string>(visibleMessages(session).map((message: NativeConversationMessage): string => message.id));
  let changed = false;
  const updated = session.messages.map((message: NativeConversationMessage): NativeConversationMessage => {
    if (!activeIds.has(message.id) ||
      !message.files?.some((item: NativeAttachment): boolean => item.id === attachmentId)) return message;
    const next = copyMessage(message);
    next.files = message.files.map((item: NativeAttachment): NativeAttachment =>
      item.id === attachmentId ? replacement : item);
    changed = true;
    return next;
  });
  if (!changed) return session;
  const next = copyConversation(session);
  next.messages = updated;
  return next;
}

/**
 * Change only this occurrence. Other messages may share the same local bytes, including hidden branches.
 * The normal post-commit reference scan owns physical deletion.
 */
export function editNativePhotoOccurrence(session: NativeConversation, messageId: string, file: NativeAttachment,
  remove: boolean): NativeConversation {
  const source = visibleMessages(session).find((item: NativeConversationMessage): boolean =>
    item.role === 'user' && item.id === messageId);
  if (!source || !source.files?.some((item: NativeAttachment): boolean => item.id === file.id && item.isImage &&
    item.createdAt === file.createdAt && item.size === file.size)) return session;
  const replacement = copyMessage(source);
  const remaining: NativeAttachment[] = [];
  for (const item of source.files) {
    if (item.id !== file.id || !item.isImage) remaining.push(item);
    else if (!remove) {
      const restored: NativeAttachment = {
        id: item.id, name: item.name, size: item.size, isImage: true, mimeType: item.mimeType,
        purpose: item.purpose, createdAt: item.createdAt, serverId: item.serverId, serverBinding: item.serverBinding,
        archiveId: item.archiveId, nativeAvifPreview: item.nativeAvifPreview, local: item.local, excludeFromMemory: false,
      };
      remaining.push(restored);
    }
  }
  replacement.files = remaining;
  if (remove && !remaining.length && !replacement.content.trim()) replacement.content = '[图片已删除]';
  const next = copyConversation(session);
  next.messages = session.messages.map((item: NativeConversationMessage): NativeConversationMessage =>
    item.id === source.id ? replacement : item);
  next.updatedAt = Date.now();
  next.compactionsUpdatedAt = next.updatedAt;
  if (remove && next.fixedMemories?.length) {
    const kept = next.fixedMemories.filter((item: NativeFixedMemory): boolean =>
      !item.sourceMessageIds.includes(messageId) || !item.sourceFileIds.includes(file.archiveId ?? file.id));
    if (kept.length !== next.fixedMemories.length) return setConversationFixedMemories(next, kept);
  }
  return next;
}

/** 切换全局会话状态中的当前选中 `activeId`（若目标不存在且非 `null` 则保持原状态不变）。 */
export function selectConversation(state: NativeConversationState, id: string | null): NativeConversationState {
  if (id === state.activeId || (id !== null && !state.sessions.some((session: NativeConversation): boolean =>
    session.id === id))) {
    return state;
  }
  return { sessions: state.sessions, activeId: id };
}

/** 插入新会话到列表头部或按 ID 原位替换已有会话，可选同时激活为 `activeId`。 */
export function upsertConversation(state: NativeConversationState, session: NativeConversation,
  activate: boolean = false): NativeConversationState {
  const index = state.sessions.findIndex((item: NativeConversation): boolean => item.id === session.id);
  const sessions = state.sessions.slice();
  if (index < 0) {
    sessions.unshift(session);
  } else {
    sessions[index] = session;
  }
  return { sessions: sessions, activeId: activate ? session.id : state.activeId };
}

/** 重命名指定 ID 会话的标题（自动裁剪首尾空白，空标题忽略）。 */
export function renameConversation(state: NativeConversationState, id: string, title: string): NativeConversationState {
  const session = state.sessions.find((item: NativeConversation): boolean => item.id === id);
  const trimmedTitle = title.trim();
  if (!session || !trimmedTitle || session.title === trimmedTitle) {
    return state;
  }
  const next = copyConversation(session);
  next.title = trimmedTitle;
  return upsertConversation(state, next);
}

/** 批量设置或取消会话的置顶时间戳（保留传入列表的相对先后顺序）。 */
export function setConversationsPinned(state: NativeConversationState, ids: string[], pinned: boolean,
  now: number = Date.now()): NativeConversationState {
  const positions = new Map<string, number>();
  ids.forEach((id: string, index: number): void => { positions.set(id, ids.length - index - 1); });
  const sessions = state.sessions.map((session: NativeConversation): NativeConversation => {
    const position = positions.get(session.id);
    if (position === undefined) {
      return session;
    }
    const next = copyConversation(session);
    next.pinnedAt = pinned ? now + position : undefined;
    return next;
  });
  return { sessions: sessions, activeId: state.activeId };
}

/** 反转单条会话的置顶状态。 */
export function toggleConversationPin(state: NativeConversationState, id: string,
  now: number = Date.now()): NativeConversationState {
  const session = state.sessions.find((item: NativeConversation): boolean => item.id === id);
  return session ? setConversationsPinned(state, [id], !session.pinnedAt, now) : state;
}

/** 从内存会话状态中批量移除指定 ID 的会话（若删除了当前激活会话则将 `activeId` 置空）。 */
export function deleteConversations(state: NativeConversationState, ids: string[]): NativeConversationState {
  const deleted = new Set<string>(ids);
  const sessions = state.sessions.filter((session: NativeConversation): boolean => !deleted.has(session.id));
  const activeId = state.activeId !== null && deleted.has(state.activeId) ? null : state.activeId;
  return { sessions: sessions, activeId: activeId };
}

const BRANCH_SUFFIX_RE = /\s*·\s*(?:分支|Branch)(?:\s+\d+)?$/i;

/** 为派生分支会话生成不与现有会话集合重名的带编号分支标题（如 `标题 · 分支 2`）。 */
export function makeUniqueBranchTitle(sourceTitle: string, existingTitles: Set<string>,
  untitledFallback: string, branchSuffix: string): string {
  const stripped = sourceTitle.trim().replace(BRANCH_SUFFIX_RE, '').trim();
  const base = stripped || untitledFallback;
  const first = `${base} · ${branchSuffix}`;
  if (!existingTitles.has(first)) {
    return first;
  }
  let index = 2;
  while (existingTitles.has(`${first} ${index}`)) {
    index += 1;
  }
  return `${first} ${index}`;
}

/**
 * 克隆整棵源会话树为一条全新的独立会话：重新映射所有消息节点 UUID、父子引用及上下文压缩跨度的首尾消息 ID。
 */
export function branchConversation(source: NativeConversation, existingTitles: Set<string>,
  untitledFallback: string, branchSuffix: string, now: number = Date.now()): NativeConversation {
  const idMap = new Map<string, string>();
  for (const message of source.messages) {
    idMap.set(message.id, util.generateRandomUUID(true));
  }
  const messages: NativeConversationMessage[] = source.messages.map((message: NativeConversationMessage): NativeConversationMessage => {
    const next = copyMessage(message);
    next.id = idMap.get(message.id) ?? util.generateRandomUUID(true);
    next.parentId = message.parentId !== null ? (idMap.get(message.parentId) ?? message.parentId) : null;
    next.selectedChildId = message.selectedChildId ? idMap.get(message.selectedChildId) : undefined;
    if (next.status === 'pending' || next.status === 'streaming') {
      next.status = 'stopped';
    }
    if (message.files) {
      next.files = message.files.slice();
    }
    if (message.toolTimeline) {
      // 克隆分支是独立会话：深拷贝时间线并收敛未完成步骤，绝不让新分支修改源会话或继承半截工具状态。
      const timeline = JSON.parse(JSON.stringify(message.toolTimeline)) as NativeToolTimelineView;
      settleInterruptedNativeToolTimeline(timeline);
      next.toolTimeline = timeline;
    }
    return next;
  });
  const rootMessageId = source.rootMessageId !== null ? (idMap.get(source.rootMessageId) ?? null) : null;
  const spanMap = new Map<string, string>();
  let branchedCompactions: NativeCompactionSpan[] | undefined = undefined;
  if (source.compactions && source.compactions.length > 0) {
    const mapped: NativeCompactionSpan[] = [];
    for (const span of source.compactions) {
      const startId = idMap.get(span.startMessageId);
      const endId = idMap.get(span.endMessageId);
      if (startId && endId) {
        const cloned = copyCompactionSpan(span);
        cloned.id = util.generateRandomUUID(true);
        spanMap.set(span.id, cloned.id);
        cloned.startMessageId = startId;
        cloned.endMessageId = endId;
        mapped.push(cloned);
      }
    }
    if (mapped.length > 0) {
      branchedCompactions = mapped;
    }
  }
  return {
    id: util.generateRandomUUID(true),
    title: makeUniqueBranchTitle(source.title, existingTitles, untitledFallback, branchSuffix),
    createdAt: now,
    updatedAt: now,
    pinnedAt: undefined,
    rootMessageId: rootMessageId,
    messages: messages,
    compactions: branchedCompactions,
    compactionsUpdatedAt: branchedCompactions ? source.compactionsUpdatedAt : undefined,
    fixedMemories: remapNativeFixedMemories(source.fixedMemories, idMap, spanMap),
    fixedMemoriesUpdatedAt: source.fixedMemoriesUpdatedAt,
    autoCompact: source.autoCompact,
    // 归档原图/片段为只读共享记录；分支必须继续引用，否则备份会丢掉其消息仍在引用的图片字节。
    archiveJson: source.archiveJson,
  };
}

/** 侧边栏会话排序比较器：置顶会话按 `pinnedAt` 降序优先，非置顶会话按 `updatedAt` 降序排列。 */
export function compareHistoryOrder(a: NativeConversation, b: NativeConversation): number {
  return (b.pinnedAt ?? 0) - (a.pinnedAt ?? 0) || b.updatedAt - a.updatedAt;
}

function orderedHistory(sessions: NativeConversation[]): NativeConversation[] {
  let forward = true;
  let reverse = true;
  for (let i = 1; i < sessions.length && (forward || reverse); i++) {
    const delta = compareHistoryOrder(sessions[i - 1], sessions[i]);
    if (delta > 0) forward = false;
    // Reverse only a strictly increasing sequence. Stable ties must retain their input order.
    if (delta <= 0) reverse = false;
  }
  if (forward) return sessions;
  if (reverse) return sessions.slice().reverse();
  return sessions.slice().sort(compareHistoryOrder);
}

/** 按置顶状态与本地日历自然日/自然月边界对会话列表排序并归组，供侧边栏列表渲染。 */
export function groupConversations(sessions: NativeConversation[], now: number = Date.now()): NativeConversationGroup[] {
  const ordered = orderedHistory(sessions);
  const groups: NativeConversationGroup[] = [];
  // Boundaries are local calendar midnights, including 23- and 25-hour days. Compute them once,
  // then create Date objects only at month transitions in the sorted archive.
  const date = new Date(now);
  const year = date.getFullYear();
  const month = date.getMonth();
  const day = date.getDate();
  const today = new Date(year, month, day).getTime();
  const yesterday = new Date(year, month, day - 1).getTime();
  const week = new Date(year, month, day - 6).getTime();
  const recent = new Date(year, month, day - 29).getTime();
  let monthStart = Number.MAX_SAFE_INTEGER;
  let monthKey = '';
  let group: NativeConversationGroup | undefined = undefined;
  for (let i = 0; i < ordered.length; i++) {
    const session = ordered[i];
    const updated = session.updatedAt;
    let key: string;
    let label: string;
    if (session.pinnedAt) {
      key = 'pinned';
      label = '置顶';
    } else if (updated >= today) {
      key = 'today';
      label = '今天';
    } else if (updated >= yesterday) {
      key = 'yesterday';
      label = '昨天';
    } else if (updated >= week) {
      key = 'week';
      label = '7 天内';
    } else if (updated >= recent) {
      key = 'month';
      label = '30 天内';
    } else {
      if (updated < monthStart) {
        const stamp = new Date(updated);
        const y = stamp.getFullYear();
        const m = stamp.getMonth();
        monthStart = new Date(y, m, 1).getTime();
        monthKey = y.toString() + '-' + (m + 1).toString().padStart(2, '0');
      }
      key = monthKey;
      label = key;
    }
    if (!group || group.key !== key) {
      group = { key, label, sessions: [] };
      groups.push(group);
    }
    group.sessions.push(session);
  }
  return groups;
}
