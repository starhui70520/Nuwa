/**
 * Session-only snapshots. A rule keeps its byte-derived ID after edits and deletion.
 * An empty, disabled rule is a bounded opt-out record, never a prompt or a UI row.
 */
import type { NativeCompactionSpan, NativeConversationMessage } from './NativeConversation';
import type { NativeAttachment } from './NativeChatAttachments';

export const NATIVE_FIXED_TEXT_LIMIT = 2000;
export const NATIVE_FIXED_TOTAL_LIMIT = 12000;
export const NATIVE_FIXED_COUNT_LIMIT = 32;
const MAX_DELETED_RULES = 64;
const MAX_SOURCE_IDS = 12;

export type NativeFixedAction = 'save' | 'toggle' | 'remove';
export type NativeFixedHandler = (sessionId: string, action: NativeFixedAction, previous?: NativeFixedMemory, text?: string) => boolean;

export type NativeFixedKind = 'rule' | 'message' | 'summary' | 'manual';

export interface NativeFixedMemory {
  id: string;
  kind: NativeFixedKind;
  text: string;
  sourceMessageIds: string[];
  sourceFileIds: string[];
  sourceSpanId?: string;
  enabled: boolean;
  edited: boolean;
  updatedAt: number;
}

export function nativeFixedMillis(value?: number): boolean {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 && value <= 8640000000000000;
}

function validId(id: string): boolean {
  return typeof id === 'string' && id.length > 0 && id.length <= 256 && id === id.trim() &&
    !/[\u0000-\u001f\u007f]/.test(id);
}

function validIds(ids: string[]): boolean {
  return Array.isArray(ids) && ids.length <= MAX_SOURCE_IDS && ids.every(validId) && new Set<string>(ids).size === ids.length;
}

export function nativeFixedText(text: string): string {
  // The UI never reads reasoning fields. Also strip inline provider reasoning, even when unfinished.
  return text.replace(/<(think|thinking|reasoning|analysis)(?:\s[^>]*)?>[\s\S]*?(?:<\/\1\s*>|$)/gi, '')
    .replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/g, '').trim();
}

export function nativeFixedExcerpt(text: string): string {
  const clipped = nativeFixedText(text).slice(0, NATIVE_FIXED_TEXT_LIMIT);
  return clipped.replace(/[\ud800-\udbff]$/, '').trim();
}

export function copyNativeFixedMemory(item: NativeFixedMemory): NativeFixedMemory {
  return {
    id: item.id, kind: item.kind, text: item.text, sourceMessageIds: item.sourceMessageIds.slice(),
    sourceFileIds: item.sourceFileIds.slice(), sourceSpanId: item.sourceSpanId, enabled: item.enabled,
    edited: item.edited, updatedAt: item.updatedAt,
  };
}

export function copyNativeFixedMemories(items?: NativeFixedMemory[]): NativeFixedMemory[] | undefined {
  return items?.map(copyNativeFixedMemory);
}

export function nativeFixedRows(items?: NativeFixedMemory[]): NativeFixedMemory[] {
  return (items ?? []).filter((item: NativeFixedMemory): boolean => !!item.text);
}

export function nativeFixedLength(items?: NativeFixedMemory[]): number {
  let length = 0;
  for (const item of items ?? []) if (item.enabled) length += item.text.length;
  return length;
}

function validItem(item: NativeFixedMemory): boolean {
  if (!item || !validId(item.id) || !nativeFixedMillis(item.updatedAt) || typeof item.text !== 'string' ||
    item.text.length > NATIVE_FIXED_TEXT_LIMIT || typeof item.enabled !== 'boolean' || typeof item.edited !== 'boolean' ||
    !validIds(item.sourceMessageIds) || !validIds(item.sourceFileIds) ||
    (item.sourceSpanId !== undefined && !validId(item.sourceSpanId)) ||
    (!nativeFixedText(item.text) && (item.enabled || item.kind !== 'rule'))) return false;
  if (item.kind === 'manual') return !item.sourceMessageIds.length && !item.sourceFileIds.length && !item.sourceSpanId;
  if (item.kind === 'message') return item.sourceMessageIds.length === 1 && !item.sourceFileIds.length && !item.sourceSpanId;
  if (item.kind === 'summary') return !!item.sourceSpanId && item.sourceMessageIds.length === 2 && !item.sourceFileIds.length;
  return item.kind === 'rule' && item.sourceMessageIds.length > 0 && item.sourceFileIds.length > 0 && !item.sourceSpanId;
}

function sameSource(a: NativeFixedMemory, b: NativeFixedMemory): boolean {
  if (a.id === b.id) return true;
  if (a.kind !== b.kind || a.kind === 'manual') return false;
  if (a.kind === 'message') return a.sourceMessageIds[0] === b.sourceMessageIds[0];
  if (a.kind === 'summary') return a.sourceSpanId === b.sourceSpanId;
  return a.sourceFileIds.length === b.sourceFileIds.length &&
    a.sourceFileIds.every((id: string): boolean => b.sourceFileIds.includes(id));
}

export function nativeFixedMatch(items: NativeFixedMemory[] | undefined,
  candidate: NativeFixedMemory): NativeFixedMemory | undefined {
  return items?.find((item: NativeFixedMemory): boolean => sameSource(item, candidate));
}

// Fail closed on untrusted ZIP fields without making the surrounding chat unreadable.
// Copy an allowlist so extra keys (including model metadata) never survive a round-trip.
export function readNativeFixedMemories(items: NativeFixedMemory[] | undefined,
  messages?: NativeConversationMessage[], spans?: NativeCompactionSpan[]): NativeFixedMemory[] | undefined {
  if (!Array.isArray(items) || items.length > MAX_DELETED_RULES + NATIVE_FIXED_COUNT_LIMIT) return undefined;
  const byId = new Map<string, NativeConversationMessage>();
  if (messages && items.length) for (const message of messages) byId.set(message.id, message);
  const valid: NativeFixedMemory[] = [];
  let used = 0;
  let rows = 0;
  let deleted = 0;
  for (const raw of items) {
    if (!validItem(raw) || nativeFixedMatch(valid, raw)) continue;
    const item = copyNativeFixedMemory(raw);
    item.text = nativeFixedText(raw.text);
    if (messages) {
      if (!item.sourceMessageIds.every((id: string): boolean => byId.has(id))) continue;
      if (item.kind === 'summary') {
        const span = spans?.find((entry: NativeCompactionSpan): boolean => entry.id === item.sourceSpanId);
        if (byId.get(item.sourceMessageIds[0])?.role !== 'user' || byId.get(item.sourceMessageIds[1])?.role !== 'assistant' ||
          (span && (span.startMessageId !== item.sourceMessageIds[0] || span.endMessageId !== item.sourceMessageIds[1]))) continue;
      }
      if (item.kind === 'rule' && !item.sourceFileIds.every((id: string): boolean =>
        item.sourceMessageIds.some((mid: string): boolean => byId.get(mid)?.role === 'user' &&
          byId.get(mid)?.files?.some((file: NativeAttachment): boolean => file.id === id || file.archiveId === id) === true))) continue;
    }
    if (item.enabled && used + item.text.length > NATIVE_FIXED_TOTAL_LIMIT) continue;
    if (item.text ? ++rows > NATIVE_FIXED_COUNT_LIMIT : ++deleted > MAX_DELETED_RULES) continue;
    if (item.enabled) used += item.text.length;
    valid.push(item);
  }
  return valid.length || !items.length ? valid : undefined;
}

export function validNativeFixedMemories(items: NativeFixedMemory[]): boolean {
  const normalized = readNativeFixedMemories(items);
  return !!normalized && normalized.length === items.length &&
    normalized.every((item: NativeFixedMemory, index: number): boolean => item.text === items[index].text);
}

/** Source references must all map. Never promote an orphaned pin to session-wide manual text. */
export function remapNativeFixedMemories(items: NativeFixedMemory[] | undefined, messages: Map<string, string>,
  spans?: Map<string, string>, files?: Map<string, string>): NativeFixedMemory[] | undefined {
  if (!items) return undefined;
  const result: NativeFixedMemory[] = [];
  for (const item of items) {
    const next = copyNativeFixedMemory(item);
    next.sourceMessageIds = item.sourceMessageIds.map((id: string): string => messages.get(id) ?? '');
    if (spans && item.sourceSpanId) next.sourceSpanId = spans.get(item.sourceSpanId) ?? item.sourceSpanId;
    if (files) next.sourceFileIds = item.sourceFileIds.map((id: string): string => files.get(id) ?? id);
    if (validItem(next) && !nativeFixedMatch(result, next)) result.push(next);
  }
  return result;
}

export function putNativeFixedMemory(items: NativeFixedMemory[] | undefined, candidate: NativeFixedMemory,
  remove: boolean = false): NativeFixedMemory[] | undefined {
  if (!validItem(candidate)) return undefined;
  const old = nativeFixedMatch(items, candidate);
  if ((remove && !old) || (old && candidate.id !== old.id)) return undefined;
  const next = (items ?? []).filter((item: NativeFixedMemory): boolean => item.id !== candidate.id);
  if (!remove || candidate.kind === 'rule') {
    const item = copyNativeFixedMemory(candidate);
    item.text = remove ? '' : nativeFixedText(item.text);
    if (remove) {
      item.enabled = false;
      item.edited = true;
    }
    next.push(item);
  }
  const deleted = next.filter((item: NativeFixedMemory): boolean => !item.text);
  if (deleted.length > MAX_DELETED_RULES) next.splice(next.indexOf(deleted[0]), 1);
  return validNativeFixedMemories(next) ? next : undefined;
}
