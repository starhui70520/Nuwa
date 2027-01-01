/**
 * In-place assistant corrections are local edits. Inspect both visible and sibling branches,
 * since a shared ancestor can be covered by a summary ending on a different branch.
 */
import {
  copyMessage, NativeCompactionSpan, NativeConversation, NativeConversationMessage, readNativeReplyEdit,
  NATIVE_REPLY_EDIT_LAST_MS, restoreConversationMessage, updateConversationCompactions,
  validNativeReplyBody, validNativeReplyOriginal, visibleMessages,
} from './NativeConversation';
import { nativeArchivedReplyTemplate } from './NativeChatBackup';
import { extractNativeContextRounds, NativeContextRound } from './NativeContextCompaction';
import type { NativeFixedMemory } from './NativeFixedMemory';
import type { NativePrefillBlock } from './NativeReplyPrefill';
import type { NativeToolTimelineStep } from './NativeToolTimeline';

export interface NativeReplyEditScope {
  sessionId: string;
  messageId: string;
  content: string;
  original?: string;
  editedAt?: number;
  shared: boolean;
  summarized: boolean;
  fixed: boolean;
  expiredSpans: string[];
  expiredRecalls: string[];
  staleMeasurements: string[];
}

export function canEditNativeReply(message: NativeConversationMessage, template: boolean = false): boolean {
  if (message.role !== 'assistant' || !message.parentId || message.status !== 'done' || message.failure ||
    (message.stopReason && message.stopReason !== 'end_turn') || message.archiveStructuredReply || template ||
    message.files?.length || message.sources?.length || message.citations?.length || message.readLinks?.length ||
    message.searchProvider || message.creationStage || !validNativeReplyOriginal(message.content) ||
    /^\s*<(?:think|thinking|reasoning|analysis)(?:\s|>)/i.test(message.content)) return false;
  const timeline = message.toolTimeline;
  return !timeline?.answerOffset && !timeline?.steps.some((step: NativeToolTimelineStep): boolean =>
    step.type !== 'thinking' || step.active === true) &&
    !message.prefillBlocks?.some((block: NativePrefillBlock): boolean => block.type === 'separator');
}

export function nativeReplyEditScope(session: NativeConversation, messageId: string): NativeReplyEditScope | undefined {
  if (session.unloaded || session.unreadable) return undefined;
  const path = visibleMessages(session);
  const index = path.findIndex((item: NativeConversationMessage): boolean => item.id === messageId);
  if (index < 1 || path[index - 1].role !== 'user' ||
    !canEditNativeReply(path[index], nativeArchivedReplyTemplate(session, messageId) !== undefined)) return undefined;
  const message = path[index];
  const before = new Set<string>();
  for (let i = 0; i < index; i++) before.add(path[i].id);
  const subtree = new Set<string>([messageId]);
  const parents = new Set<string>();
  let shared = false;
  const recalls: NativeConversationMessage[] = [];
  const staleMeasurements: string[] = [];
  // Session storage and the archive reader guarantee parent-before-child order.
  for (const candidate of session.messages) {
    if (!candidate.parentId || !subtree.has(candidate.parentId)) continue;
    if (parents.has(candidate.parentId)) shared = true;
    parents.add(candidate.parentId);
    subtree.add(candidate.id);
    if (candidate.recalledMemory?.blockText) recalls.push(candidate);
    if (candidate.usage && !candidate.contextMeasurementStale) staleMeasurements.push(candidate.id);
  }
  const expiredRecalls: string[] = [];
  if (recalls.length) {
    const round = extractNativeContextRounds(session, path).find((item: NativeContextRound): boolean =>
      item.reply.id === messageId)?.roundNumber;
    for (const row of recalls) {
      if (!round || row.recalledMemory?.roundNumbers.includes(round)) expiredRecalls.push(row.id);
    }
  }
  const expiredSpans: string[] = [];
  let summarized = false;
  for (const span of session.compactions ?? []) {
    if (!before.has(span.startMessageId) || !subtree.has(span.endMessageId)) continue;
    if (span.disabled || !span.summary.trim()) expiredSpans.push(span.id);
    else summarized = true;
  }
  const fixed = session.fixedMemories?.some((entry: NativeFixedMemory): boolean =>
    !!entry.text && (entry.sourceMessageIds.includes(messageId) || (entry.kind === 'summary' &&
      before.has(entry.sourceMessageIds[0]) && subtree.has(entry.sourceMessageIds[1])))) ?? false;
  return {
    sessionId: session.id, messageId, content: message.content, editedAt: message.replyEdit?.edited_at,
    original: message.replyEdit?.original, shared, fixed, summarized, expiredSpans, expiredRecalls, staleMeasurements,
  };
}

/** Recompute every guard at commit time. A stale sheet cannot silently broaden an edit. */
export function applyNativeReplyEdit(session: NativeConversation, expected: NativeReplyEditScope,
  content: string, now: number = Date.now()): NativeConversation | undefined {
  if (session.id !== expected.sessionId || !Number.isSafeInteger(now) || now <= 0 || now > NATIVE_REPLY_EDIT_LAST_MS ||
    !(content === expected.original ? validNativeReplyOriginal(content) : validNativeReplyBody(content))) return undefined;
  const scope = nativeReplyEditScope(session, expected.messageId);
  if (!scope || scope.summarized || scope.content !== expected.content || scope.editedAt !== expected.editedAt ||
    scope.original !== expected.original || scope.shared !== expected.shared || scope.fixed !== expected.fixed ||
    JSON.stringify(scope.expiredSpans) !== JSON.stringify(expected.expiredSpans)) return undefined;
  if (content === scope.content && content !== scope.original) return session;
  const message = session.messages.find((item: NativeConversationMessage): boolean => item.id === scope.messageId);
  if (!message) return undefined;
  const updated = copyMessage(message);
  updated.content = content;
  if (updated.usage) updated.contextMeasurementStale = true;
  // A public import with attribution alone cannot regain an unknown original by being edited again.
  const original = message.replyEdit ? scope.original : message.content;
  updated.replyEdit = original === content ? undefined : readNativeReplyEdit({ edited_at: now, original });
  if (updated.prefillBlocks) {
    updated.prefillBlocks = updated.prefillBlocks.filter((block: NativePrefillBlock): boolean => block.type === 'thinking');
    updated.prefillBlocks.push({ type: 'text', text: content });
  }
  if (message.toolTimeline) {
    updated.toolTimeline = { steps: message.toolTimeline.steps, answer: '', answerOffset: 0,
      thinkingSeconds: message.toolTimeline.thinkingSeconds };
  }
  let next = restoreConversationMessage(session, updated, Math.max(now, session.updatedAt + 1));
  if (scope.expiredSpans.length) {
    const obsolete = new Set<string>(scope.expiredSpans);
    next = updateConversationCompactions(next, session.compactions?.filter((span: NativeCompactionSpan): boolean =>
      !obsolete.has(span.id)), now);
  }
  // Preserve the historical recall badge but never send stale, cached quotations to the model.
  if (scope.expiredRecalls.length || scope.staleMeasurements.length) {
    const staleRecalls = new Set<string>(scope.expiredRecalls);
    const staleUsage = new Set<string>(scope.staleMeasurements);
    next.messages = next.messages.map((item: NativeConversationMessage): NativeConversationMessage => {
      if (!staleRecalls.has(item.id) && !staleUsage.has(item.id)) return item;
      const copy = copyMessage(item);
      if (copy.recalledMemory && staleRecalls.has(item.id)) copy.recalledMemory.blockText = undefined;
      if (staleUsage.has(item.id)) copy.contextMeasurementStale = true;
      return copy;
    });
  }
  return next;
}
