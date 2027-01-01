/**
 * Local sidecar. Chat messages own the image bytes. Notes, permissions and model-generated labels
 * never enter chat backups, knowledge prompts, title calls, summaries or the visible branch.
 */
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { BusinessError } from '@kit.BasicServicesKit';
import type { common } from '@kit.AbilityKit';
import { ensureNativeDirectory, syncNativeDirectory } from './NativeFileSystem';
import type { NativeAttachment } from './NativeChatAttachments';
import type { NativeChatConfig } from './NativeChatClient';
import type { NativeAuthMode } from './NativeSettings';
import { NativeConversation, NativeConversationMessage, visibleMessages } from './NativeConversation';
import { nativeArchivedReplyTemplate } from './NativeChatBackup';
import { MAX_CARRIED_COMPACTION_IMAGES, RULE_ATTACHMENT_SIGNAL_REGEX, usableNativeContextReply } from './NativeContextCompaction';
import { nativeBatchImageLabels, nativeHasImageCue, nativePhotoRecall, NativePhotoIndex } from './NativeImageRecall';
import { nativeDocumentOptOut } from './NativeDocumentRecall';

export type NativeImageVisibility = 'session' | 'character' | 'user' | 'off';

interface NativeImageNote {
  key: string;
  sessionId: string;
  owner: string;
  characterId: string;
  alias: string;
  description: string;
  visibility: NativeImageVisibility;
}

export interface NativeImageRow extends NativePhotoIndex {
  sessionId: string;
  messageId: string;
  file: NativeAttachment;
  visibility: NativeImageVisibility;
  characterId: string;
  owner: string;
  excluded: boolean;
  available: boolean;
  preview: string;
  inferredLabel: string;
  visualHint: string;
}

export interface NativeImagePlan {
  hidden: Set<string>;
  trimmed?: Set<string>;
  /** Selected, permitted carries omitted solely because the current question has no visual cue. */
  unrelated?: Set<string>;
  hits: NativeImageRow[];
  ambiguous: boolean;
  missing: boolean;
  revision: number;
}

export interface NativeImageSource {
  session: NativeConversation;
  characterId: string;
}

interface NativeImageSnapshot {
  version: number;
  notes: NativeImageNote[];
}

export type NativeImageResolver = (id: string) => Promise<NativeImageSource | undefined>;

function fingerprint(parts: string[]): string {
  const material = parts.map((part: string): string => part.length.toString() + ':' + part).join('');
  const md = cryptoFramework.createMd('SHA256');
  md.updateSync({ data: new util.TextEncoder().encodeInto(material) });
  return Array.from(md.digestSync().data).map((byte: number): string => byte.toString(16).padStart(2, '0')).join('');
}

export function nativeImageOwner(mode: NativeAuthMode, config: NativeChatConfig, rankUserId: string): string {
  const id = (mode === 'rankai-free' ? rankUserId : mode === 'deepseek-account' ?
    config.accountToken ?? '' : mode === 'api-key' ? config.apiKey : '').trim();
  if (!id || !config.model.trim()) return '';
  return fingerprint(['image-memory-1', mode, config.protocol ?? 'openai',
    config.baseUrl.trim().replace(/\/+$/, ''), id]);
}

export function nativeFixedRuleScope(owner: string, model: string, binding: string): string {
  return owner && model.trim() && binding ? fingerprint(['fixed-rules-1', owner, model.trim(), binding]) : '';
}

export function nativeImageDescriptionScope(owner: string, model: string): string {
  return owner && model.trim() ? fingerprint(['photo-description-1', owner, model.trim()]) : '';
}

export function nativeImageKey(sessionId: string, messageId: string, file: NativeAttachment): string {
  return JSON.stringify([sessionId, messageId, file.id, file.createdAt, file.size]);
}

function validNote(note: NativeImageNote): boolean {
  return !!note && typeof note.key === 'string' && note.key.length > 0 && typeof note.sessionId === 'string' &&
    typeof note.owner === 'string' && /^[a-f0-9]{64}$/.test(note.owner) && typeof note.characterId === 'string' &&
    typeof note.alias === 'string' && note.alias.length <= 64 && typeof note.description === 'string' &&
    note.description.length <= 1200 && ['session', 'character', 'user', 'off'].includes(note.visibility) &&
    (note.visibility !== 'character' || !!note.characterId) &&
    (note.visibility !== 'character' && note.visibility !== 'user' || !!note.alias.trim());
}

function safeAlias(value: string): string {
  return value.replace(/[\u0000-\u001f\u007f\u2028\u2029]/g, ' ').trim().slice(0, 64);
}

function noteAllowed(note: NativeImageNote, owner: string, characterId: string): boolean {
  return !!owner && note.owner === owner && !!note.alias.trim() &&
    (note.visibility === 'user' || (note.visibility === 'character' && !!characterId && note.characterId === characterId));
}

export function nativeImageRows(session: NativeConversation, path: NativeConversationMessage[], owner: string,
  characterId: string, notes: Map<string, NativeImageNote>): NativeImageRow[] {
  let round = 0;
  let ordinal = 0;
  const rows: NativeImageRow[] = [];
  for (let i = 0; i < path.length; i++) {
    const question = path[i];
    if (question.role !== 'user') continue;
    const response = path[i + 1];
    if (response?.stopReason === 'refusal' || (response?.role === 'assistant' &&
      nativeArchivedReplyTemplate(session, response.id) !== undefined)) continue;
    const complete = !!response && usableNativeContextReply(session, response);
    if (complete) round++;
    const photos = (question.files ?? []).filter((file: NativeAttachment): boolean => file.isImage);
    if (!photos.length) continue;
    const turnOnly = nativeDocumentOptOut(question.content);
    const labels = nativeBatchImageLabels(question.content, photos.length);
    for (let slot = 0; slot < photos.length; slot++) {
      const file = photos[slot];
      ordinal++;
      const key = nativeImageKey(session.id, question.id, file);
      const note = notes.get(key);
      if (note && note.owner !== owner) continue;
      const visibility = note?.visibility ?? 'session';
      const off = visibility === 'off';
      const visual = complete && photos.length === 1 && !off ? response.content.slice(0, 1200) : '';
      rows.push({
        key, sessionId: session.id, messageId: question.id, owner, characterId, file, name: file.name,
        alias: !off ? note?.alias ?? '' : '', caption: off ? '' : question.content.slice(0, 512),
        description: off ? '' : note?.description ?? '', inferredLabel: off ? '' : labels[slot] ?? '', visualHint: visual,
        round: complete ? round : 0, slot: slot + 1, ordinal, visibility, external: false,
        excluded: turnOnly || file.excludeFromMemory === true, available: file.local, preview: '',
      });
    }
  }
  return rows;
}

/** No source captions, original filenames, conversation identifiers or assistant answers are projected for shared photos. */
function sharedRow(row: NativeImageRow): NativeImageRow {
  const src = row.file;
  const file: NativeAttachment = {
    id: src.id, name: 'reference.' + (src.mimeType.split('/')[1] || 'jpg').replace(/[^a-zA-Z0-9]/g, '').slice(0, 10),
    size: src.size, isImage: true, mimeType: src.mimeType, purpose: src.purpose, createdAt: src.createdAt,
    local: true, serverId: null, nativeAvifPreview: src.nativeAvifPreview,
  };
  return {
    key: row.key, sessionId: row.sessionId, messageId: row.messageId, owner: row.owner,
    characterId: row.characterId, file, name: '', alias: row.alias, caption: '', description: '',
    inferredLabel: '', visualHint: '', round: 0, slot: 0, ordinal: 0, external: true, visibility: row.visibility,
    excluded: false, available: true, preview: '',
  };
}

function imageIndex(row: NativeImageRow): NativePhotoIndex {
  return {
    key: row.key, round: row.round, ordinal: row.ordinal, slot: row.slot, external: row.external,
    name: row.name, alias: row.alias || row.inferredLabel, caption: row.inferredLabel || row.caption,
    description: row.description || row.visualHint,
  };
}

/** Recreate only the ephemeral request view. The source transcript and compaction spans stay intact. */
export function nativeImagePlan(path: NativeConversationMessage[], question: NativeConversationMessage,
  rows: NativeImageRow[], revision: number, continuing: boolean = false, carriedIds: string[] = [],
  openingOrigins?: Map<string, string>): NativeImagePlan {
  const hidden = new Set<string>();
  const local = new Set<string>();
  const current = new Set<string>();
  const currentNames = new Set<string>();
  const compare = /对比|比较|区别|不同|差别|异同|\b(?:compare|contrast|differences?|versus|vs)\b/i.test(question.content);
  for (const file of question.files ?? []) {
    if (!file.isImage) continue;
    current.add(file.id);
    if (!compare && file.name.trim()) currentNames.add(file.name.trim().toLowerCase());
  }
  for (const row of rows) {
    if (!row.external && !row.excluded && row.visibility !== 'off') local.add(row.key);
    if (row.excluded || row.visibility === 'off') hidden.add(row.file.id);
  }
  // Photos without a visible permitted occurrence (including another account's) cannot leak through old carries.
  const protectedIds = new Set<string>();
  const opening = new Set<string>();
  let turn = 0;
  const allowed = new Set<string>();
  for (const row of rows) if (!row.external && local.has(row.key)) allowed.add(row.file.id);
  for (const item of path) {
    if (item.role !== 'user') continue;
    turn++;
    const rule = RULE_ATTACHMENT_SIGNAL_REGEX.test(item.content.slice(0, 1200));
    for (const file of item.files ?? []) {
      if (!file.isImage) continue;
      if (rule || RULE_ATTACHMENT_SIGNAL_REGEX.test(file.name)) protectedIds.add(file.id);
      if (turn <= 3) opening.add(file.id);
      if (!allowed.has(file.id) || file.excludeFromMemory || current.has(file.id) ||
        currentNames.has(file.name.trim().toLowerCase())) hidden.add(file.id);
    }
  }
  // A neutral resend of an opening rule can share its protection, never its permission.
  for (const id of carriedIds) {
    const source = openingOrigins?.get(id);
    if (!source || hidden.has(source) || hidden.has(id)) continue;
    opening.add(id);
    if (protectedIds.has(source)) protectedIds.add(id);
  }
  const candidates = rows.filter((row: NativeImageRow): boolean => !row.excluded && row.visibility !== 'off' &&
    !hidden.has(row.file.id) && !current.has(row.file.id));
  const match = nativePhotoRecall(continuing ? '' : question.content,
    candidates.map((row: NativeImageRow): NativePhotoIndex => imageIndex(row)), current.size > 0 && !continuing);
  const hits: NativeImageRow[] = [];
  for (const key of match.keys) {
    const hit = candidates.find((row: NativeImageRow): boolean => row.key === key);
    if (!hit || current.has(hit.file.id)) continue;
    hits.push(hit);
    current.add(hit.file.id);
    hidden.add(hit.file.id);
  }
  if (match.focused || match.declined) {
    for (const row of rows) {
      if (!row.external && (match.declined || !protectedIds.has(row.file.id))) hidden.add(row.file.id);
    }
  }
  // A compressed carry is a convenience, not a new request for the old photo. A requested
  // original displaces a generic carry. Explicit opt-outs always override pinned rules.
  const trim = !continuing && !nativeHasImageCue(question.content);
  const priority = (id: string): number => protectedIds.has(id) ? (opening.has(id) ? 3 : 2) : opening.has(id) ? 1 : 0;
  const carried = Array.from(new Set<string>(carriedIds)).reverse()
    .sort((a: string, b: string): number => priority(b) - priority(a));
  let slots = Math.max(0, MAX_CARRIED_COMPACTION_IMAGES - hits.length);
  const trimmed = new Set<string>();
  const unrelated = new Set<string>();
  for (const id of carried) {
    if (hidden.has(id)) continue;
    if (slots === 0 || (trim && !protectedIds.has(id))) {
      hidden.add(id);
      trimmed.add(id);
      // Protected carries sort first. Never offer a blocked, focused or over-budget
      // photo for a later whole-batch confirmation check.
      if (trim && !match.focused && !match.declined && !match.ambiguous && !hits.length &&
        !question.files?.length && unrelated.size < slots) unrelated.add(id);
    }
    else slots--;
  }
  return { hidden, trimmed, unrelated, hits, ambiguous: match.ambiguous, missing: false, revision };
}

export function nativePhotoPrompt(row: NativeImageRow): string {
  const name = safeAlias(row.alias || row.inferredLabel);
  const label = name ? '「' + name + '」' : '';
  if (row.external) return '用户授权的参考图片' + label;
  return '【历史图片 · ' + (row.round > 0 ? '原对话第' + row.round.toString() + '轮 · ' : '') +
    '第' + row.ordinal.toString() + '张】' + label;
}

const MAX_NOTES_BYTES = 32 * 1024 * 1024;

export class NativeImageMemory {
  private loaded: boolean = false;
  private readonly notes = new Map<string, NativeImageNote>();
  private queue: Promise<void> = Promise.resolve();
  revision: number = 0;

  private enqueue(task: () => Promise<void>): Promise<void> {
    const result = this.queue.then(task, task);
    this.queue = result.catch((): void => {});
    return result;
  }

  private async read(context: common.UIAbilityContext): Promise<void> {
    if (this.loaded) return;
    const path = context.filesDir + '/nuwa-photo-notes/index.json';
    try {
      const stat = await fileIo.stat(path);
      if (stat.size <= 0 || stat.size > MAX_NOTES_BYTES) throw new Error('Invalid photo index');
      const data = JSON.parse(await fileIo.readText(path)) as NativeImageSnapshot;
      if (data.version !== 1 || !Array.isArray(data.notes) || !data.notes.every(validNote)) throw new Error('Invalid photo index');
      for (const note of data.notes) this.notes.set(note.key, note);
    } catch (error) {
      if ((error as BusinessError).code !== 13900002) throw new Error('Photo index unavailable');
    }
    this.loaded = true;
  }

  private async commit(context: common.UIAbilityContext, next: Map<string, NativeImageNote>,
    current: () => boolean, grantChanged: boolean = true): Promise<void> {
    const directory = context.filesDir + '/nuwa-photo-notes';
    const snapshot: NativeImageSnapshot = { version: 1, notes: Array.from(next.values()) };
    const bytes = new util.TextEncoder().encodeInto(JSON.stringify(snapshot));
    if (bytes.byteLength > MAX_NOTES_BYTES) throw new Error('Photo index full');
    await ensureNativeDirectory(directory);
    const path = directory + '/index.json';
    const temp = path + '.tmp';
    try {
      const handle = await fileIo.open(temp, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY);
      try {
        let offset = 0;
        while (offset < bytes.byteLength) {
          const chunk = bytes.slice(offset, Math.min(offset + 256 * 1024, bytes.byteLength));
          const written = await fileIo.write(handle.fd, chunk.buffer as ArrayBuffer);
          if (written <= 0) throw new Error('Short write');
          offset += written;
        }
        await fileIo.fsync(handle.fd);
      } finally {
        await fileIo.close(handle);
      }
      if (!current()) throw new Error('Stale photo edit');
      fileIo.renameSync(temp, path);
      this.notes.clear();
      next.forEach((note: NativeImageNote, key: string): void => { this.notes.set(key, note); });
      if (grantChanged) this.revision++;
      await syncNativeDirectory(directory);
    } finally {
      await fileIo.unlink(temp).catch((): void => {});
    }
  }

  /** A copied conversation receives new message IDs. Carry over ownership and opt-outs only.
   * Names, generated descriptions and grants are never silently duplicated into a new chat. */
  async copyOwnership(context: common.UIAbilityContext, source: NativeConversation, target: NativeConversation,
    current: () => boolean): Promise<void> {
    if (!source.messages.some((m: NativeConversationMessage): boolean => !!m.files?.some((f: NativeAttachment): boolean => f.isImage))) return;
    await this.enqueue(async (): Promise<void> => {
      await this.read(context);
      const next = new Map<string, NativeImageNote>(this.notes);
      for (let index = 0; index < source.messages.length; index++) {
        const from = source.messages[index];
        const to = target.messages[index];
        if (from.role !== 'user' || !to || to.role !== 'user') continue;
        for (const file of from.files ?? []) {
          if (!file.isImage) continue;
          const previous = this.notes.get(nativeImageKey(source.id, from.id, file));
          if (!previous) continue;
          const key = nativeImageKey(target.id, to.id, file);
          next.set(key, { key, sessionId: target.id, owner: previous.owner, alias: '', description: '', characterId: '',
            visibility: previous.visibility === 'off' ? 'off' : 'session' });
        }
      }
      if (next.size !== this.notes.size) await this.commit(context, next, current, false);
    });
  }

  async loadPermissions(context: common.UIAbilityContext): Promise<void> {
    await this.enqueue((): Promise<void> => this.read(context));
  }

  // Unlike the temporary quota mask, ownership and the image's Off switch also apply to derived rules.
  permitsFixedImage(sessionId: string, messageId: string, file: NativeAttachment, owner: string): boolean {
    if (!this.loaded || file.excludeFromMemory) return false;
    const note = this.notes.get(nativeImageKey(sessionId, messageId, file));
    return !note || (note.owner === owner && note.visibility !== 'off');
  }

  /** Record first ownership at dispatch. A retry cannot take over another account's occurrence. */
  async remember(context: common.UIAbilityContext, sessionId: string, question: NativeConversationMessage,
    owner: string, current: () => boolean): Promise<void> {
    if (!question.files?.some((f: NativeAttachment): boolean => f.isImage)) return;
    await this.enqueue(async (): Promise<void> => {
      await this.read(context);
      const next = new Map<string, NativeImageNote>(this.notes);
      for (const file of question.files ?? []) {
        if (!file.isImage) continue;
        const key = nativeImageKey(sessionId, question.id, file);
        const previous = next.get(key);
        if (previous && previous.owner !== owner) throw new Error('Please use the original account or attach the photo again.');
        if (!previous && owner) next.set(key, { key, owner, sessionId, characterId: '', alias: '', description: '', visibility: 'session' });
      }
      if (next.size !== this.notes.size) await this.commit(context, next, current, false);
    });
  }

  async rows(context: common.UIAbilityContext, source: NativeImageSource, path: NativeConversationMessage[],
    owner: string, request: string | undefined, resolve: NativeImageResolver, includeShared: boolean = true): Promise<NativeImageRow[]> {
    await this.enqueue((): Promise<void> => this.read(context));
    const version = this.revision;
    const list = nativeImageRows(source.session, path, owner, source.characterId, this.notes);
    if (!includeShared || !owner) return list;
    const groups = new Map<string, Set<string>>();
    for (const note of this.notes.values()) {
      if (note.sessionId === source.session.id || !noteAllowed(note, owner, source.characterId)) continue;
      if (request !== undefined && !request.slice(0, 1536).toLowerCase().includes(note.alias.toLowerCase())) continue;
      const keys = groups.get(note.sessionId) ?? new Set<string>();
      keys.add(note.key);
      groups.set(note.sessionId, keys);
    }
    for (const id of groups.keys()) {
      const candidate = await resolve(id);
      if (!candidate || candidate.session.id !== id || candidate.session.unloaded || candidate.session.unreadable) continue;
      const pathNow = visibleMessages(candidate.session);
      const other = nativeImageRows(candidate.session, pathNow, owner, candidate.characterId, this.notes);
      for (const row of other) {
        if (row.excluded || !row.file.local || !groups.get(id)?.has(row.key)) continue;
        const live = this.notes.get(row.key);
        if (live && noteAllowed(live, owner, source.characterId) &&
          (live.visibility !== 'character' || candidate.characterId === live.characterId)) list.push(sharedRow(row));
      }
    }
    if (version !== this.revision) throw new Error('Photo selection changed');
    return list;
  }

  async update(context: common.UIAbilityContext, row: NativeImageRow, owner: string, alias: string,
    visibility: NativeImageVisibility, resolve: NativeImageResolver, current: () => boolean, generated?: string): Promise<void> {
    await this.enqueue(async (): Promise<void> => {
      await this.read(context);
      const source = await resolve(row.sessionId);
      if (!current() || !source || !owner || owner !== row.owner || row.excluded) throw new Error('Stale photo');
      const live = nativeImageRows(source.session, visibleMessages(source.session), owner, source.characterId, this.notes)
        .find((item: NativeImageRow): boolean => item.key === row.key);
      const old = this.notes.get(row.key);
      if (!live || live.excluded || live.file.id !== row.file.id || (old && old.owner !== owner)) throw new Error('Stale photo');
      if (row.external && (!old || !noteAllowed(old, owner, row.characterId) ||
        (visibility !== 'session' && visibility !== 'off') || generated !== undefined)) throw new Error('Invalid shared edit');
      if (generated !== undefined && (!generated.trim() || live.visibility === 'off')) throw new Error('Description revoked');
      const mode = generated !== undefined ? live.visibility : visibility;
      const label = mode === 'off' ? '' : generated !== undefined || row.external ? live.alias : safeAlias(alias);
      const actor = generated !== undefined ? old?.characterId ?? '' : source.characterId;
      if (mode === 'character' && (!actor || row.characterId !== actor)) throw new Error('Character changed');
      if ((mode === 'character' || mode === 'user') && (!label || !live.file.local)) throw new Error('Name and original required');
      const description = mode === 'off' ? '' : (generated ?? live.description).trim().slice(0, 1200);
      const note: NativeImageNote = { key: row.key, sessionId: row.sessionId, owner, alias: label, description,
        visibility: mode, characterId: mode === 'character' ? actor : '' };
      if (!validNote(note)) throw new Error('Invalid photo note');
      const next = new Map<string, NativeImageNote>(this.notes);
      next.set(row.key, note);
      await this.commit(context, next, current, generated === undefined);
    });
  }

  async prune(context: common.UIAbilityContext, deleted: Set<string>, remaining: NativeConversation[] = []): Promise<void> {
    await this.enqueue(async (): Promise<void> => {
      await this.read(context);
      if (!this.notes.size) return;
      const sources = new Map<string, Set<string>>();
      for (const session of remaining) {
        if (session.unloaded || session.unreadable) continue;
        const keys = new Set<string>();
        for (const message of session.messages) {
          if (message.role !== 'user') continue;
          for (const file of message.files ?? []) if (file.isImage) keys.add(nativeImageKey(session.id, message.id, file));
        }
        sources.set(session.id, keys);
      }
      const next = new Map<string, NativeImageNote>(this.notes);
      for (const note of this.notes.values()) {
        if (deleted.has(note.sessionId) || sources.get(note.sessionId)?.has(note.key) === false) next.delete(note.key);
      }
      if (next.size !== this.notes.size) await this.commit(context, next, (): boolean => true);
    });
  }
}
