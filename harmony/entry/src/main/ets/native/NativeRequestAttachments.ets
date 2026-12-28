/**
 * Request-local identities for permitted originals. Neither the digests nor the selection
 * are persisted. A later failed upload must leave earlier usable copies available.
 */
import type { common } from '@kit.AbilityKit';
import type { NativeAttachment } from './NativeChatAttachments';
import { nativeRequestAttachmentDigest } from './NativeChatBackup';
import type { NativeChatFileRef, NativeChatMessage } from './NativeChatClient';
import { projectNativeContextItems, PROTECTED_TAIL_ROUNDS, usableNativeContextReply } from './NativeContextCompaction';
import type { NativeCarriedImageOptions, NativeProjectedContextItem } from './NativeContextCompaction';
import type { NativeConversation, NativeConversationMessage } from './NativeConversation';
import { nativeDeclinedDocumentRound, nativeDocumentOptOut } from './NativeDocumentRecall';
import type { NativeDocumentRequest } from './NativeDocumentRecall';
import type { NativeImagePlan } from './NativeImageMemory';
import type { NativeFileOrigin } from './NativeWireImages';

// Only the user's own instruction can establish scope. Never infer it from a filename,
// model classification, character greeting, summary, profile or an assistant's agreement.
const DURATION = /长期|始终|一直|每一?轮|每次|今后|以后|后续|接下来都|往后|全程|整个对话|永久|\b(?:always|from now on|throughout|every (?:turn|reply|response)|all future)\b/i;
const DIRECTIVE = /遵守|遵循|执行|照做|严格按|按照|依照|为准|适用|生效|\b(?:follow|apply|observe|adhere to|comply with)\b/i;
const RULE = /规则|规范|约定|要求|设定|格式|指令|准则|限制|\b(?:rules?|guidelines?|instructions?|requirements?|constraints?|format)\b/i;
const NON_DIRECTIVE = /[?？]|是否|能否|假如|假设|如果|举例|例如|翻译|解释一下|为什么|什么是|我(?:会|一直|要)遵守|\b(?:whether|what if|suppose|for example|translate|explain|I (?:will|always) follow)\b/i;
const REVOKE = /(?:不要|不必|不再|无需|不用|停止|停用|暂停|禁用|别|勿|禁止|不准|不得|不许|不允许|取消|废除|作废|废止|忽略|撤回|放弃|撤销|替换|取代|改用).{0,32}(?:遵守|遵循|执行|规则|规范|约定|要求|设定|指令|附件|图片|文档)|(?:规则|规范|约定|要求|设定|指令).{0,16}(?:取消|作废|失效|废止|撤回|撤销|不再|不用|别用|不要|无效|暂停|停用|废弃)|\b(?:ignore|revoke|cancel|replace|disregard|suspend|stop following|no longer|(?:never|do not|must not|don't).{0,20}(?:follow|observe|apply|use|adhere|comply))\b/i;
const TEMPORARY = /本轮|这(?:一)?轮|本次|这次|本回合|这回合|这一次|这条回复|\b(?:this (?:turn|reply|message|request|time)|just this once)\b/i;
const PERMANENT = /永久|(?:现在|本轮|这轮|本次|今天|这一轮)(?:开始|起)|\b(?:permanently|from now on|henceforth|going forward)\b/i;
const RESTORE = /(?:恢复|重新|再次|继续|仍然?)(?:严格)?(?:遵守|遵循|执行|启用|沿用|采用|使用|按照|按)|(?:恢复|启用)(?:之前|原来|以前|原有|最初|首轮|先前|此前)?的?(?:规则|约定|设定|指令)|\b(?:resume (?:following|using|applying)|restore|reinstate|reactivate|start following|follow again)\b/i;

const KEEP_RULES = /(?:不要|不得|不许|请勿|别|禁止|不能)(?:再)?(?:忘记|忘了|忘|忽略|遗漏|丢失|违反|取消|撤销|停用|停止遵守)|\b(?:do not|don't|never) (?:ignore|forget|cancel|stop following|revoke)\b/gi;

function revokesRules(text: string): boolean {
  // A user saying "don't forget the rules" is reinforcing them. A separate revocation still wins.
  return REVOKE.test(text) && REVOKE.test(text.replace(KEEP_RULES, ''));
}

function restoresRules(text: string): boolean {
  return RESTORE.test(text) && RULE.test(text) && !revokesRules(text) && !NON_DIRECTIVE.test(text);
}

export function nativeRuleSuspended(text: string): boolean {
  return revokesRules(text) || nativeDocumentOptOut(text) || nativeDeclinedDocumentRound(text) !== undefined;
}

function standingRuleInstruction(text: string): boolean {
  const scope = DURATION.exec(text);
  if (!scope || nativeDocumentOptOut(text)) return false;
  // Keep the scope and instruction together, even for a long multi-topic attachment caption.
  const local = text.slice(Math.max(0, scope.index - 96), scope.index + 128);
  return !NON_DIRECTIVE.test(local) && DIRECTIVE.test(local) && RULE.test(local);
}

export class NativeRequestAttachments {
  private readonly keys = new Map<string, string>();
  private readonly members = new Map<string, string[]>();
  private readonly reserved = new Set<string>();
  private readonly standing = new Set<string>();
  readonly skipHits = new Set<string>();
  private readonly alternatives = new Set<string>();
  readonly images: NativeCarriedImageOptions = { alternatives: this.alternatives };

  private bind(id: string, key: string): void {
    this.keys.set(id, key);
    const ids = this.members.get(key) ?? [];
    ids.push(id);
    this.members.set(key, ids);
  }

  // A ZIP original can acquire a new UUID between preparation and final projection.
  hydrated(oldId: string, newId: string): void {
    const key = this.keys.get(oldId);
    if (key && !this.keys.has(newId)) this.bind(newId, key);
    if (this.alternatives.delete(oldId)) this.alternatives.add(newId);
  }

  async index(context: common.UIAbilityContext, session: NativeConversation, path: NativeConversationMessage[],
    binding: string, character: boolean, photos: NativeImagePlan | undefined, request: NativeDocumentRequest | undefined,
    stopped: () => boolean): Promise<void> {
    const history = path.slice(0, -2);
    const prompt = path[path.length - 2];
    if (!prompt || !history.some((m: NativeConversationMessage): boolean => !!m.files?.length)) return;
    const opening = character && history[0]?.role === 'assistant' && history[0].parentId === null &&
      usableNativeContextReply(session, history[0]) ? history[0] : undefined;
    const origins = new Map<string, string>();
    const candidates: NativeAttachment[] = [];
    const items = projectNativeContextItems(session, history, prompt.files, opening, request, prompt.content,
      true, { origins, candidates });
    const files = new Map<string, NativeAttachment>();
    for (const item of items) {
      const originals = item.anchorFiles ?? item.carriedFiles ?? item.round?.question.files ?? [];
      for (const file of originals) {
        if (!file.excludeFromMemory && !(file.isImage && photos?.hidden.has(file.id))) files.set(file.id, file);
      }
    }
    const eligible = new Set<string>(Array.from(files.keys()));
    // Look outside the six winners only for potential copies of an admitted opening
    // image. All candidates already passed compaction exclusions and branch selection.
    const openingFiles = Array.from(files.values()).filter((file: NativeAttachment): boolean =>
      file.isImage && origins.has(file.id));
    const sizesToCheck = new Set<number>(openingFiles.map((file: NativeAttachment): number => file.size));
    const possible = candidates.filter((file: NativeAttachment): boolean =>
      sizesToCheck.has(file.size) && (!photos?.hidden.has(file.id) || photos.trimmed?.has(file.id) === true) &&
      !eligible.has(file.id));
    for (const file of possible) files.set(file.id, file);
    for (const hit of photos?.hits ?? []) if (!hit.external) files.set(hit.file.id, hit.file);
    if (!files.size) return;
    for (const file of prompt.files ?? []) files.set(file.id, file);

    // No disk I/O for unique sizes. A server ID is valid only within its own live binding.
    const sizes = new Map<string, number>();
    const bucket = (file: NativeAttachment): string => (file.isImage ? 'i:' : 'd:') + file.size;
    for (const file of files.values()) sizes.set(bucket(file), (sizes.get(bucket(file)) ?? 0) + 1);
    const byServer = new Map<string, string>();
    const digests = new Map<string, string>();
    for (const file of files.values()) {
      if (stopped()) return;
      if ((sizes.get(bucket(file)) ?? 0) < 2) continue;
      const digest = await nativeRequestAttachmentDigest(context, session, file, stopped);
      if (!digest) continue;
      const key = bucket(file) + ':' + digest;
      digests.set(file.id, key);
      if (binding && file.serverBinding === binding && file.serverId) byServer.set(file.serverId, key);
    }
    for (const file of files.values()) {
      const remote = binding && file.serverBinding === binding && file.serverId ?
        byServer.get(file.serverId) ?? 'server:' + file.serverId : undefined;
      this.bind(file.id, digests.get(file.id) ?? remote ?? 'id:' + file.id);
    }
    const protectedKeys = new Set<string>(openingFiles.map((file: NativeAttachment): string => this.key(file)));
    for (const file of possible) {
      if (!protectedKeys.has(this.key(file))) continue;
      this.alternatives.add(file.id);
      eligible.add(file.id);
    }
    for (const file of prompt.files ?? []) this.reserved.add(this.key(file));
    for (const hit of photos?.hits ?? []) {
      if (hit.external) continue;
      const key = this.key(hit.file);
      if (this.reserved.has(key)) this.skipHits.add(hit.key);
      else this.reserved.add(key);
      this.bind(hit.key, key);
    }
    if (request?.file && items.some((item: NativeProjectedContextItem): boolean => !!item.requestedAnchor)) {
      this.reserved.add(this.key(request.file));
    }
    if (!request && !photos?.hits.length && history.length >= PROTECTED_TAIL_ROUNDS * 2) {
      this.findStandingRules(session, history, prompt.content, eligible);
    }
  }

  private findStandingRules(session: NativeConversation, history: NativeConversationMessage[],
    query: string, eligible: Set<string>): void {
    if (nativeRuleSuspended(query)) return;
    let enabled = true;
    for (let i = 0; i + 1 < history.length; i++) {
      const user = history[i];
      if (user.role !== 'user') continue;
      const text = user.content;
      if (revokesRules(text)) {
        if (!TEMPORARY.test(text) || PERMANENT.test(text)) enabled = false;
        continue;
      }
      if (!user.files?.length) {
        if (!enabled && restoresRules(text) && (!TEMPORARY.test(text) || PERMANENT.test(text)) &&
          usableNativeContextReply(session, history[i + 1])) enabled = true;
        continue;
      }
      if (!usableNativeContextReply(session, history[i + 1]) || !standingRuleInstruction(text)) continue;
      if (!enabled) this.standing.clear();
      for (const file of user.files) {
        if (!file.excludeFromMemory && eligible.has(file.id)) this.standing.add(this.key(file));
      }
      enabled = this.standing.size > 0;
    }
    if (!enabled && !restoresRules(query)) this.standing.clear();
  }

  key(file: NativeAttachment): string {
    return this.keys.get(file.id) ?? 'id:' + file.id;
  }

  // Only a verified copy can use an existing slot. Privacy and explicit refusals
  // are never in the set of images skipped purely as a redundant automatic carry.
  alternative(id: string): boolean {
    return this.alternatives.has(id);
  }

  preparedFor(file: NativeAttachment, prepared: Map<string, NativeChatFileRef>): NativeChatFileRef | undefined {
    const direct = prepared.get(file.id);
    if (direct) return direct;
    const ids = this.members.get(this.key(file)) ?? [];
    for (let i = ids.length - 1; i >= 0; i--) {
      const ref = prepared.get(ids[i]);
      if (ref) return ref;
    }
    return undefined;
  }

  // All transports prepare the current turn first, then the requested document, then
  // newest-to-oldest history. A failed or unavailable history item never claims a slot.
  skipHistory(file: NativeAttachment, prepared: Map<string, NativeChatFileRef>): boolean {
    return this.reserved.has(this.key(file)) || !!this.preparedFor(file, prepared);
  }

  // Distinct occurrences can share a UUID, hence a prepared entry alone does not
  // identify the turn to emit. Keep the retry coordinates of all retained originals.
  filterHistory(messages: NativeChatMessage[], prepared: Map<string, NativeChatFileRef>): void {
    const identities = new Map<NativeChatFileRef, string>();
    prepared.forEach((ref: NativeChatFileRef, id: string): void => {
      const key = this.keys.get(id);
      if (key) identities.set(ref, key);
    });
    const seen = new Set<string>();
    for (let i = messages.length - 1; i >= 0; i--) {
      const row = messages[i];
      if (!row.files?.length || row.files.length !== row.fileOrigins?.length) continue;
      const files: NativeChatFileRef[] = [];
      const origins: NativeFileOrigin[] = [];
      for (let j = 0; j < row.files.length; j++) {
        const key = identities.get(row.files[j]);
        if (key && !row.fileOrigins[j].current && seen.has(key)) continue;
        if (key) seen.add(key);
        files.push(row.files[j]);
        origins.push(row.fileOrigins[j]);
      }
      if (row.files.length === files.length) continue;
      if (!row.content && !files.length) row.content = row.files[0].isImage ? '[图片]' : '[附件]';
      row.files = files;
      row.fileOrigins = origins;
    }
  }

  hasStandingRules(messages: NativeChatMessage[], prepared: Map<string, NativeChatFileRef>,
    projected: NativeProjectedContextItem[]): boolean {
    if (!this.standing.size) return false;
    for (const item of projected) {
      for (const file of item.anchorFiles ?? []) if (this.standing.has(this.key(file))) return true;
    }
    const sent = new Set<NativeChatFileRef>();
    for (const row of messages) for (const file of row.files ?? []) sent.add(file);
    for (const key of this.standing) {
      for (const id of this.members.get(key) ?? []) {
        const ref = prepared.get(id);
        if (ref && sent.has(ref)) return true;
      }
    }
    return false;
  }
}
