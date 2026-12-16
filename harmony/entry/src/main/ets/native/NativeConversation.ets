import { util } from '@kit.ArkTS';
import { NativeChatSource, NativeChatCitation } from './NativeChatSources';
import type { NativeAttachment } from './NativeChatAttachments';
import type { NativeMessageUsage } from './NativeRequestUsage';
import { NativeReplyFailure } from './NativeReplyNotice';
import { NativeToolTimelineView } from './NativeToolTimeline';
import { NativeReadLink } from './NativeReadLinks';
import { NativePrefillBlock, copyNativePrefillBlocks } from './NativeReplyPrefill';

export interface NativeRecalledMemory {
  roundNumbers: number[];
  spanTitles: string[];
  blockText?: string;
}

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
  createdAt: number;
  updatedAt: number;
  source: 'auto' | 'manual';
  disabled?: boolean;
}

export interface NativeStoredMessage {
  role: string;
  content: string;
  reasoning: string;
}

export interface NativeConversationMessage extends NativeStoredMessage {
  id: string;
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
  thinkingSignature?: string;
  latestReminder?: string;
  sources?: NativeChatSource[];
  toolTimeline?: NativeToolTimelineView;
  readLinks?: NativeReadLink[];
  citations?: NativeChatCitation[];
  files?: NativeAttachment[];
  usage?: NativeMessageUsage;
  recalledMemory?: NativeRecalledMemory;
}

export interface NativeConversationSummary {
  id: string;
  // Original ZIP ID when a local ID collision created a new branch.
  archiveSessionId?: string;
  title: string;
  createdAt: number;
  updatedAt: number;
  pinnedAt?: number;
}

export interface NativeConversation extends NativeConversationSummary {
  // The selected root and child links identify the visible path through all versions.
  rootMessageId: string | null;
  messages: NativeConversationMessage[];
  // Non-destructive chunked context compaction spans and per-session auto-compact toggle.
  compactions?: NativeCompactionSpan[];
  compactionsUpdatedAt?: number;
  autoCompact?: boolean;
  // Imported fragments and original image bytes are retained for portable exports.
  archiveJson?: string;
  // An indexed conversation whose body has not been opened yet.
  unloaded?: boolean;
  // Runtime row backed by an intact index entry whose snapshot could not be read.
  unreadable?: boolean;
}

export interface NativeConversationState {
  sessions: NativeConversation[];
  activeId: string | null;
}

export interface NativeConversationGroup {
  key: string;
  label: string;
  sessions: NativeConversation[];
}

const TITLE_LENGTH = 36;

export function unloadedConversation(summary: NativeConversationSummary): NativeConversation {
  return {
    id: summary.id, title: summary.title, createdAt: summary.createdAt, updatedAt: summary.updatedAt,
    archiveSessionId: summary.archiveSessionId, pinnedAt: summary.pinnedAt, rootMessageId: null, messages: [], unloaded: true,
  };
}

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
    createdAt: span.createdAt,
    updatedAt: span.updatedAt,
    source: span.source,
    disabled: span.disabled,
  };
}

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
    autoCompact: session.autoCompact,
    archiveJson: session.archiveJson,
    archiveSessionId: session.archiveSessionId,
    unloaded: session.unloaded ? true : undefined,
    unreadable: session.unreadable ? true : undefined,
  };
}

function copyMessage(message: NativeConversationMessage): NativeConversationMessage {
  return {
    id: message.id,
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

export function messageVersions(session: NativeConversation, messageId: string): NativeConversationMessage[] {
  const message = session.messages.find((item: NativeConversationMessage): boolean => item.id === messageId);
  return message ? session.messages.filter((item: NativeConversationMessage): boolean =>
    item.parentId === message.parentId) : [];
}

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

export function updateConversationMessage(session: NativeConversation, message: NativeConversationMessage,
  updatedAt: number = session.updatedAt): NativeConversation {
  const index = session.messages.findIndex((item: NativeConversationMessage): boolean => item.id === message.id);
  if (index < 0) {
    return session;
  }
  const previous = session.messages[index];
  const updated = copyMessage(previous);
  updated.content = message.content;
  updated.reasoning = message.reasoning;
  updated.status = message.status;
  updated.failure = message.failure;
  updated.model = message.model;
  updated.stopReason = message.stopReason;
  updated.canPrefill = message.canPrefill;
  updated.creationStage = message.creationStage;
  updated.prefillBlocks = copyNativePrefillBlocks(message.prefillBlocks);
  updated.thinking = message.thinking;
  updated.search = message.search;
  updated.thinkingSignature = message.thinkingSignature;
  updated.latestReminder = message.latestReminder;
  updated.sources = message.sources;
  updated.toolTimeline = message.toolTimeline;
  updated.readLinks = message.readLinks;
  updated.citations = message.citations;
  updated.files = message.files ?? previous.files;
  updated.usage = message.usage ?? previous.usage;
  updated.recalledMemory = message.recalledMemory ?? previous.recalledMemory;
  const next = copyConversation(session);
  next.updatedAt = updatedAt;
  next.messages = session.messages.slice();
  next.messages[index] = updated;
  return next;
}

export function updateConversationCompactions(session: NativeConversation,
  compactions: NativeCompactionSpan[] | undefined, compactionsUpdatedAt: number = Date.now()): NativeConversation {
  const next = copyConversation(session);
  next.compactions = copyCompactionSpans(compactions);
  next.compactionsUpdatedAt = Math.max(compactionsUpdatedAt, (session.compactionsUpdatedAt ?? 0) + 1);
  return next;
}

export function setConversationAutoCompact(session: NativeConversation, enabled: boolean): NativeConversation {
  if ((session.autoCompact === true) === enabled) {
    return session;
  }
  const next = copyConversation(session);
  next.autoCompact = enabled ? true : undefined;
  return next;
}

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

export function selectConversation(state: NativeConversationState, id: string | null): NativeConversationState {
  if (id === state.activeId || (id !== null && !state.sessions.some((session: NativeConversation): boolean =>
    session.id === id))) {
    return state;
  }
  return { sessions: state.sessions, activeId: id };
}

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

export function toggleConversationPin(state: NativeConversationState, id: string,
  now: number = Date.now()): NativeConversationState {
  const session = state.sessions.find((item: NativeConversation): boolean => item.id === id);
  return session ? setConversationsPinned(state, [id], !session.pinnedAt, now) : state;
}

export function deleteConversations(state: NativeConversationState, ids: string[]): NativeConversationState {
  const deleted = new Set<string>(ids);
  const sessions = state.sessions.filter((session: NativeConversation): boolean => !deleted.has(session.id));
  const activeId = state.activeId !== null && deleted.has(state.activeId) ? null : state.activeId;
  return { sessions: sessions, activeId: activeId };
}

const BRANCH_SUFFIX_RE = /\s*·\s*(?:分支|Branch)(?:\s+\d+)?$/i;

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
    return next;
  });
  const rootMessageId = source.rootMessageId !== null ? (idMap.get(source.rootMessageId) ?? null) : null;
  let branchedCompactions: NativeCompactionSpan[] | undefined = undefined;
  if (source.compactions && source.compactions.length > 0) {
    const mapped: NativeCompactionSpan[] = [];
    for (const span of source.compactions) {
      const startId = idMap.get(span.startMessageId);
      const endId = idMap.get(span.endMessageId);
      if (startId && endId) {
        const cloned = copyCompactionSpan(span);
        cloned.id = util.generateRandomUUID(true);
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
    autoCompact: source.autoCompact,
    archiveJson: undefined,
  };
}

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
