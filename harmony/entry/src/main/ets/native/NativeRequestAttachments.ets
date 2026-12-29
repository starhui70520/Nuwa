/**
 * Request-local identities for permitted originals. Neither the digests nor the selection
 * are persisted. A later failed upload must leave earlier usable copies available.
 */
import type { common } from '@kit.AbilityKit';
import { NativeAttachment, NativeChatAttachments } from './NativeChatAttachments';
import { withBackupInput } from './NativeBackupFiles';
import type { NativeBackupZipInput } from './NativeBackupZip';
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

export function nativeRuleSuspended(text: string): boolean {
  return revokesRules(text) || nativeDocumentOptOut(text) || nativeDeclinedDocumentRound(text) !== undefined;
}

export function standingRuleInstruction(text: string): boolean {
  const scope = DURATION.exec(text);
  if (!scope || nativeDocumentOptOut(text)) return false;
  // Keep the scope and instruction together, even for a long multi-topic attachment caption.
  const local = text.slice(Math.max(0, scope.index - 96), scope.index + 128);
  return !NON_DIRECTIVE.test(local) && DIRECTIVE.test(local) && RULE.test(local);
}

// A separate confirmation must name one entire adjacent batch. Match a short positive
// instruction in full so another target, a qualification or a question cannot bind it.
const COUNTED_MATERIAL = '([一二两三四1-4])(张(?:写作规则|规则)?(?:长图|图片|图)|[份个](?:写作规则|规则)?文档)';
const RECENT_MATERIAL = new RegExp('我?(?:(?:刚才|上面|前面)(?:我?(?:发(?:送)?(?:给你)?|上传))?的?|' +
  '刚刚?(?:发(?:送)?(?:给你)?|上传)的)(?:这|那)?' + COUNTED_MATERIAL);
const RECENT_BATCH = new RegExp(RECENT_MATERIAL.source + '(?:[和与及、，,＋+]|以及|加上)' + COUNTED_MATERIAL);
const CONFIRMATION_WORDS = /长期|始终|一直|每一?轮|每一?次|今后|以后|后续|接下来|往后|全程|整个对话|永久|遵守|遵循|执行|照做|为准|重新|继续|严格|逐条|逐项|完整|全部|所有|一并|必须|务必|一定|需要|作为|当作|按照|依照|写作|回复|回答|规则|要求|规范|约定|设定|格式|内容|里面|[请你均都要需须是把将为按的里中，。！,.;；!：:]/g;

function restoresRules(text: string): boolean {
  // A counted target must pass the full confirmation checks, never revive an unrelated old grant.
  return RESTORE.test(text) && RULE.test(text) && !revokesRules(text) && !NON_DIRECTIVE.test(text) &&
    !RECENT_MATERIAL.test(text.replace(/\s/g, ''));
}

/** Ignore a turn-only suspension once that turn has ended. Explicit restoration can revive a prior rule. */
export function nativeFixedRuleChange(text: string, current: boolean): number {
  if (!current && TEMPORARY.test(text) && !PERMANENT.test(text)) return 0;
  if (nativeRuleSuspended(text)) return -1;
  return restoresRules(text) ? 1 : 0;
}

function materialCount(value: string): number {
  return value === '两' ? 2 : Number(value) || '零一二三四'.indexOf(value);
}

export function confirmedMaterials(session: NativeConversation, history: NativeConversationMessage[], index: number,
  eligible: Set<string>): NativeAttachment[] | undefined {
  const text = history[index].content;
  if (text.length > 160 || !DURATION.test(text) || !/遵守|遵循|执行|照做|为准/.test(text) ||
    history[index + 1]?.status !== 'done' || !usableNativeContextReply(session, history[index + 1])) return undefined;
  const plain = text.replace(/\s/g, '');
  const match = RECENT_BATCH.exec(plain);
  if (!match || plain.replace(match[0], '').replace(CONFIRMATION_WORDS, '')) return undefined;
  const imageFirst = match[2].startsWith('张');
  if (imageFirst === match[4].startsWith('张')) return undefined;
  let images = materialCount(imageFirst ? match[1] : match[3]);
  let docs = materialCount(imageFirst ? match[3] : match[1]);
  const files: NativeAttachment[] = [];
  for (let i = index - 2; i >= 0; i -= 2) {
    const user = history[i];
    if (user.role !== 'user' || !user.files?.length) break;
    if (index - i > 8 || history[i + 1].status !== 'done' || !usableNativeContextReply(session, history[i + 1]) ||
      nativeRuleSuspended(user.content)) return undefined;
    for (const file of user.files) {
      if (file.excludeFromMemory || !eligible.has(file.id)) return undefined;
      if (file.isImage) images--;
      else {
        if (/^(?:audio|video|image)\//i.test(file.mimeType)) return undefined;
        docs--;
      }
      if (images < 0 || docs < 0) return undefined;
      files.push(file);
    }
  }
  return images === 0 && docs === 0 ? files : undefined;
}

export class NativeRequestAttachments {
  private readonly keys = new Map<string, string>();
  private readonly members = new Map<string, string[]>();
  private readonly reserved = new Set<string>();
  private readonly standing: string[][] = [];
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
    const deferred = new Map<string, NativeAttachment>();
    for (const item of items) {
      const originals = item.anchorFiles ?? item.carriedFiles ?? item.round?.question.files ?? [];
      for (const file of originals) {
        if (file.excludeFromMemory) continue;
        if (item.carriedFiles && file.isImage && photos?.unrelated?.has(file.id)) {
          // Re-evaluate on retries against the live projection, including primed anchors.
          photos.hidden.add(file.id);
          deferred.set(file.id, file);
        } else if (!file.isImage || !photos?.hidden.has(file.id)) files.set(file.id, file);
      }
    }
    const eligible = new Set<string>(Array.from(files.keys()));
    // Look outside the six winners only for potential copies of an admitted opening
    // image. All candidates already passed compaction exclusions and branch selection.
    const openingFiles = Array.from(files.values()).filter((file: NativeAttachment): boolean =>
      file.isImage && origins.has(file.id));
    const allowRules = !request && !photos?.hits.length && history.length >= PROTECTED_TAIL_ROUNDS * 2;
    if (allowRules && photos && deferred.size) {
      const selected = new Set<string>(eligible);
      for (const id of deferred.keys()) selected.add(id);
      for (const group of this.findStandingRules(session, history, prompt.content, selected)) {
        if (group.length < 2 || !group.some((f: NativeAttachment): boolean => deferred.has(f.id))) continue;
        if (!await this.available(context, session, binding, group, stopped)) continue;
        for (const file of group) {
          if (!deferred.has(file.id)) continue;
          photos.hidden.delete(file.id);
          photos.trimmed?.delete(file.id);
          eligible.add(file.id);
          files.set(file.id, file);
        }
      }
    }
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
    if (allowRules) {
      for (const group of this.findStandingRules(session, history, prompt.content, eligible)) {
        this.standing.push(group.map((file: NativeAttachment): string => this.key(file)));
      }
    }
  }

  // Check only a confirmed group already selected for this request. Opening a local
  // original verifies readability and size without decoding or hashing large pictures.
  private async available(context: common.UIAbilityContext, session: NativeConversation, binding: string,
    group: NativeAttachment[], stopped: () => boolean): Promise<boolean> {
    const attachments = new NativeChatAttachments();
    for (const file of group) {
      if (stopped()) return false;
      if (binding && file.serverId && file.serverBinding === binding) continue;
      if (file.local) {
        const readable = await withBackupInput<boolean>(attachments.originalPath(context, file),
          async (input: NativeBackupZipInput): Promise<boolean> => input.size > 0 && input.size === file.size)
          .catch((): boolean => false);
        if (!readable) return false;
      } else if (!await nativeRequestAttachmentDigest(context, session, file, stopped)) return false;
    }
    return !stopped();
  }

  private findStandingRules(session: NativeConversation, history: NativeConversationMessage[],
    query: string, eligible: Set<string>): NativeAttachment[][] {
    const standing: NativeAttachment[][] = [];
    if (nativeRuleSuspended(query)) return standing;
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
        const group = confirmedMaterials(session, history, i, eligible);
        if (group) {
          if (!enabled) standing.length = 0;
          standing.push(group);
          enabled = true;
        } else if (!enabled && restoresRules(text) && (!TEMPORARY.test(text) || PERMANENT.test(text)) &&
          usableNativeContextReply(session, history[i + 1])) enabled = true;
        continue;
      }
      if (!usableNativeContextReply(session, history[i + 1]) || !standingRuleInstruction(text)) continue;
      if (!enabled) standing.length = 0;
      for (const file of user.files) {
        if (!file.excludeFromMemory && eligible.has(file.id)) standing.push([file]);
      }
      enabled = standing.length > 0;
    }
    return enabled || restoresRules(query) ? standing : [];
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
    if (!this.standing.length) return false;
    const present = new Set<string>();
    for (const item of projected) {
      for (const file of item.anchorFiles ?? []) present.add(this.key(file));
    }
    const sent = new Set<NativeChatFileRef>();
    for (const row of messages) for (const file of row.files ?? []) sent.add(file);
    prepared.forEach((ref: NativeChatFileRef, id: string): void => {
      const key = this.keys.get(id);
      if (key && sent.has(ref)) present.add(key);
    });
    // A direct instruction applies to each attached file. A later counted confirmation
    // applies only to the whole group, including after quota or rejection filtering.
    return this.standing.some((group: string[]): boolean => group.every((key: string): boolean => present.has(key)));
  }
}
