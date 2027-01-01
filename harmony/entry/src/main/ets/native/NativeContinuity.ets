/**
 * 模块职责：实现 HarmonyOS 跨端应用接续（Mission Continuation）：在源设备打包当前活跃会话、未发送草稿及深度思考/联网开关状态，并在目标设备恢复。
 * 调用链与依赖：
 * - 上游由 `EntryAbility.ets`（`onContinue`、`onCreate`、`onNewWant`）以及聊天主页 UI 状态同步逻辑（`updateNativeContinuationSnapshot` / `takePendingNativeContinuation`）调用；
 * - 下游依赖 `@kit.AbilityKit`（`AbilityConstant`、`wantConstant`）、`@kit.ArkData`（`distributedDataObject` 分布式数据对象）及 `NativeConversation.ets`。
 * 核心约束：
 * 1. 凭证零泄露边界：接续载荷严禁携带任何 API Key、Account Token、服务端附件绑定（`serverId` 置 `null`、`local` 置 `false`）或原始归档侧车路径。
 * 2. 双通道载荷阈值：序列化会话 JSON <= 55 KiB 时直接内联进 `wantParam`；超出 55 KiB 时自动升级至 HarmonyOS `DistributedDataObject` 跨端同步（目标端设 4000ms 超时兜底，失败仍保留草稿与开关状态）。
 * 3. 状态收敛：仅当用户已认证且存在有效消息或非空草稿时才将 `MissionContinueState` 置为 `ACTIVE`；接续中的 `streaming`/`pending` 消息统一收敛为 `stopped`。
 */
import { AbilityConstant, common, Want, wantConstant } from '@kit.AbilityKit';
import { distributedDataObject } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { NativeAttachment } from './NativeChatAttachments';
import { NativeConversation, NativeConversationMessage, readNativeReplyEdit } from './NativeConversation';

/** `AppStorage` 中用于通知 UI 层消费新到达跨端接续数据的单调递增序列号键名。 */
export const NUWA_CONTINUATION_SEQ_KEY: string = 'nuwa_continuation_seq';
const CONTINUATION_VERSION: number = 1;
const MAX_INLINE_SESSION_BYTES: number = 55 * 1024;
const MAX_CONTINUATION_DRAFT_CHARS: number = 16_000;
const DDO_RESTORE_TIMEOUT_MS: number = 4000;

/** 源设备实时维护的可接续状态快照。 */
export interface NativeContinuationSnapshot {
  authenticated: boolean;
  activeSessionId: string | null;
  session: NativeConversation | null;
  draftText: string;
  thinking: boolean;
  search: boolean;
}

/** 目标设备从接续 `Want` 或分布式数据对象中解包恢复的会话与输入栏状态。 */
export interface NativeContinuationRestore {
  activeSessionId: string | null;
  session: NativeConversation | null;
  draftText: string;
  thinking: boolean;
  search: boolean;
}

class DistributedContinuationRecord {
  version: number = CONTINUATION_VERSION;
  activeSessionId: string = '';
  sessionJson: string = '';
  draftText: string = '';
  thinking: boolean = false;
  search: boolean = false;
}

let currentSnapshot: NativeContinuationSnapshot = {
  authenticated: false,
  activeSessionId: null,
  session: null,
  draftText: '',
  thinking: false,
  search: false,
};

let lastContinueState: boolean | undefined = undefined;
let pendingContinuationRestore: NativeContinuationRestore | null = null;
let continuationSequence: number = 0;
let activeDistributedSource: distributedDataObject.DataObject | undefined = undefined;

/**
 * 在用户切换会话、编辑草稿或切换开关时实时更新内存接续快照，并按需切换系统任务接续可用状态（`ACTIVE` / `INACTIVE`）。
 */
export function updateNativeContinuationSnapshot(
  context: common.UIAbilityContext,
  snapshot: NativeContinuationSnapshot
): void {
  currentSnapshot = snapshot;
  const continuable = snapshot.authenticated &&
    ((snapshot.session !== null && snapshot.session.messages.length > 0 && !snapshot.session.unloaded && !snapshot.session.unreadable) ||
      snapshot.draftText.trim().length > 0);
  if (lastContinueState === continuable) return;
  lastContinueState = continuable;
  try {
    void context.setMissionContinueState(
      continuable ? AbilityConstant.ContinueState.ACTIVE : AbilityConstant.ContinueState.INACTIVE
    ).catch(() => {});
  } catch {
    // Ignore on platforms where mission continuation is unavailable.
  }
}

/** 一次性取出并清空目标设备挂起的接续恢复载荷，供聊天主页挂载或收到序列号更新时消费。 */
export function takePendingNativeContinuation(): NativeContinuationRestore | null {
  const item = pendingContinuationRestore;
  pendingContinuationRestore = null;
  return item;
}

function publishContinuationRestore(restore: NativeContinuationRestore): void {
  pendingContinuationRestore = restore;
  continuationSequence++;
  AppStorage.setOrCreate<number>(NUWA_CONTINUATION_SEQ_KEY, continuationSequence);
}

function sanitizeAttachmentForTransfer(item: NativeAttachment): NativeAttachment {
  return {
    id: item.id,
    archiveId: item.archiveId,
    name: item.name,
    size: item.size,
    isImage: item.isImage,
    mimeType: item.mimeType,
    purpose: item.purpose,
    createdAt: item.createdAt,
    serverId: null,
    excludeFromMemory: item.excludeFromMemory === true,
    local: false,
  };
}

function sanitizeMessageForTransfer(message: NativeConversationMessage): NativeConversationMessage {
  return {
    id: message.id,
    role: message.role,
    content: message.content,
    replyEdit: readNativeReplyEdit(message.replyEdit, false),
    reasoning: message.replyEdit ? '' : message.reasoning,
    createdAt: message.createdAt,
    parentId: message.parentId,
    selectedChildId: message.selectedChildId,
    status: message.status === 'streaming' || message.status === 'pending' ? 'stopped' : message.status,
    creationStage: message.creationStage,
    failure: message.failure,
    model: message.model,
    stopReason: message.stopReason,
    canPrefill: message.canPrefill,
    prefillBlocks: message.replyEdit ? undefined : message.prefillBlocks,
    thinking: message.thinking,
    search: message.search,
    searchProvider: message.searchProvider,
    thinkingSignature: message.replyEdit ? undefined : message.thinkingSignature,
    latestReminder: message.latestReminder,
    sources: message.sources,
    toolTimeline: message.replyEdit ? undefined : message.toolTimeline,
    readLinks: message.readLinks,
    citations: message.citations,
    files: message.files?.map<NativeAttachment>((file: NativeAttachment): NativeAttachment =>
      sanitizeAttachmentForTransfer(file)),
  };
}

function sanitizeSessionForTransfer(session: NativeConversation): NativeConversation {
  return {
    id: session.id,
    title: session.title,
    createdAt: session.createdAt,
    updatedAt: session.updatedAt,
    pinnedAt: session.pinnedAt,
    rootMessageId: session.rootMessageId,
    messages: session.messages.map<NativeConversationMessage>((msg: NativeConversationMessage): NativeConversationMessage =>
      sanitizeMessageForTransfer(msg)),
  };
}

function utf8ByteLength(text: string): number {
  return new util.TextEncoder().encodeInto(text).byteLength;
}

function isValidContinuedTimestamp(value: number): boolean {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0 && value <= 8_640_000_000_000_000;
}

function parseContinuedSession(raw: string): NativeConversation | null {
  if (!raw) return null;
  try {
    const parsed = JSON.parse(raw) as NativeConversation;
    if (!parsed || typeof parsed.id !== 'string' || !parsed.id ||
      typeof parsed.title !== 'string' || !isValidContinuedTimestamp(parsed.createdAt) ||
      !isValidContinuedTimestamp(parsed.updatedAt) || !Array.isArray(parsed.messages)) {
      return null;
    }
    const byId = new Map<string, NativeConversationMessage>();
    for (const msg of parsed.messages) {
      if (!msg || typeof msg.id !== 'string' || !msg.id || byId.has(msg.id) ||
        (msg.role !== 'user' && msg.role !== 'assistant') ||
        typeof msg.content !== 'string' || typeof msg.reasoning !== 'string' ||
        !isValidContinuedTimestamp(msg.createdAt) ||
        (msg.parentId !== null && !byId.has(msg.parentId))) {
        return null;
      }
      byId.set(msg.id, msg);
    }
    if (parsed.rootMessageId === null ? byId.size > 0 : byId.get(parsed.rootMessageId)?.parentId !== null) {
      return null;
    }
    for (const msg of parsed.messages) {
      if (msg.selectedChildId !== undefined && byId.get(msg.selectedChildId)?.parentId !== msg.id) {
        return null;
      }
    }
    return sanitizeSessionForTransfer(parsed);
  } catch {
    return null;
  }
}

/**
 * 源设备 `EntryAbility.onContinue(wantParam)` 回调入口。
 * 脱敏打包当前活跃会话、未发送草稿（截断至 16000 字符）及深度思考/联网开关；超过 55 KiB 的大对话自动升级为 `DistributedDataObject` 传输。
 */
export async function prepareNativeContinuation(
  context: common.UIAbilityContext,
  wantParam: Record<string, Object>
): Promise<AbilityConstant.OnContinueResult> {
  if (!currentSnapshot.authenticated) {
    return AbilityConstant.OnContinueResult.REJECT;
  }
  const draftText = currentSnapshot.draftText.slice(0, MAX_CONTINUATION_DRAFT_CHARS);
  const transferSession = currentSnapshot.session && !currentSnapshot.session.unloaded &&
    !currentSnapshot.session.unreadable && currentSnapshot.session.messages.length > 0
    ? sanitizeSessionForTransfer(currentSnapshot.session)
    : null;
  if (!transferSession && !draftText.trim()) {
    return AbilityConstant.OnContinueResult.REJECT;
  }

  wantParam[wantConstant.Params.SUPPORT_CONTINUE_PAGE_STACK_KEY] = false;
  wantParam['nuwaContinueVersion'] = CONTINUATION_VERSION;
  wantParam['nuwaContinueSessionId'] = transferSession?.id ?? currentSnapshot.activeSessionId ?? '';
  wantParam['nuwaContinueDraft'] = draftText;
  wantParam['nuwaContinueThinking'] = currentSnapshot.thinking;
  wantParam['nuwaContinueSearch'] = currentSnapshot.search;

  const sessionJson = transferSession ? JSON.stringify(transferSession) : '';
  if (!sessionJson) {
    return AbilityConstant.OnContinueResult.AGREE;
  }

  if (utf8ByteLength(sessionJson) <= MAX_INLINE_SESSION_BYTES) {
    wantParam['nuwaContinueSessionJson'] = sessionJson;
    return AbilityConstant.OnContinueResult.AGREE;
  }

  // Upgrade large conversation snapshots to HarmonyOS DistributedDataObject.
  try {
    if (activeDistributedSource) {
      await activeDistributedSource.setSessionId('').catch(() => {});
      activeDistributedSource = undefined;
    }
    const record = new DistributedContinuationRecord();
    record.version = CONTINUATION_VERSION;
    record.activeSessionId = transferSession?.id ?? '';
    record.sessionJson = sessionJson;
    record.draftText = draftText;
    record.thinking = currentSnapshot.thinking;
    record.search = currentSnapshot.search;

    const dataObject = distributedDataObject.create(context, record);
    const dataSessionId = distributedDataObject.genSessionId();
    await dataObject.setSessionId(dataSessionId);
    const remoteNetworkId = wantParam['ohos.aafwk.param.remoteNetworkId'];
    const namedTarget = typeof wantParam['targetDevice'] === 'string' ? wantParam['targetDevice'] as string : '';
    const targetDevice = typeof remoteNetworkId === 'string' && remoteNetworkId.length > 0
      ? remoteNetworkId
      : (namedTarget.length > 0 ? namedTarget : 'local');
    await dataObject.save(targetDevice);
    activeDistributedSource = dataObject;
    wantParam['nuwaContinueDataSessionId'] = dataSessionId;
    return AbilityConstant.OnContinueResult.AGREE;
  } catch {
    // Graceful fallback: still continue activeSessionId + draft text even if DDO save is unavailable.
    return AbilityConstant.OnContinueResult.AGREE;
  }
}

async function readDistributedContinuation(
  context: common.UIAbilityContext,
  dataSessionId: string
): Promise<DistributedContinuationRecord | null> {
  const record = new DistributedContinuationRecord();
  const dataObject = distributedDataObject.create(context, record);
  try {
    const readCurrent = (): DistributedContinuationRecord | null => {
      const candidate = dataObject as object as DistributedContinuationRecord;
      if (typeof candidate.sessionJson === 'string' && candidate.sessionJson.length > 0) {
        return {
          version: candidate.version,
          activeSessionId: candidate.activeSessionId ?? '',
          sessionJson: candidate.sessionJson,
          draftText: candidate.draftText ?? '',
          thinking: candidate.thinking === true,
          search: candidate.search === true,
        };
      }
      return null;
    };

    const restored = await new Promise<DistributedContinuationRecord | null>((resolve): void => {
      let settled = false;
      const done = (value: DistributedContinuationRecord | null): void => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        try {
          dataObject.off('status');
          dataObject.off('change');
        } catch {
          // Ignore listener cleanup errors.
        }
        resolve(value);
      };
      const timer = setTimeout((): void => { done(readCurrent()); }, DDO_RESTORE_TIMEOUT_MS);
      const check = (): void => {
        const current = readCurrent();
        if (current) done(current);
      };
      try {
        dataObject.on('status', (_sid: string, _networkId: string, status: string): void => {
          if (status === 'restored' || status === 'online') check();
        });
        dataObject.on('change', (): void => { check(); });
      } catch {
        // Proceed with setSessionId check.
      }
      void dataObject.setSessionId(dataSessionId).then((): void => {
        check();
      }).catch((): void => {
        done(null);
      });
    });
    return restored;
  } finally {
    await dataObject.setSessionId('').catch(() => {});
  }
}

/**
 * 目标设备在 `EntryAbility.onCreate` / `onNewWant` 检测到 `launchReason === CONTINUATION` 时的恢复入口。
 * 解析内联 JSON 或异步拉取 `DistributedDataObject`，校验拓扑后写入挂起槽位并递增 `AppStorage` 通知序号。
 */
export async function restoreNativeContinuationFromWant(
  context: common.UIAbilityContext,
  want: Want
): Promise<void> {
  const params = want.parameters;
  if (!params) return;
  const version = params['nuwaContinueVersion'];
  if (typeof version !== 'number' || version !== CONTINUATION_VERSION) return;

  const activeIdRaw = typeof params['nuwaContinueSessionId'] === 'string'
    ? (params['nuwaContinueSessionId'] as string)
    : '';
  let draftText = typeof params['nuwaContinueDraft'] === 'string'
    ? (params['nuwaContinueDraft'] as string)
    : '';
  let thinking = params['nuwaContinueThinking'] === true;
  let search = params['nuwaContinueSearch'] === true;
  let session: NativeConversation | null = null;

  const inlineJson = typeof params['nuwaContinueSessionJson'] === 'string'
    ? (params['nuwaContinueSessionJson'] as string)
    : '';
  if (inlineJson) {
    session = parseContinuedSession(inlineJson);
  } else {
    const dataSessionId = typeof params['nuwaContinueDataSessionId'] === 'string'
      ? (params['nuwaContinueDataSessionId'] as string)
      : '';
    if (dataSessionId) {
      const distributed = await readDistributedContinuation(context, dataSessionId).catch(() => null);
      if (distributed) {
        session = parseContinuedSession(distributed.sessionJson);
        if (!draftText && distributed.draftText) draftText = distributed.draftText;
        thinking = distributed.thinking;
        search = distributed.search;
      }
    }
  }

  publishContinuationRestore({
    activeSessionId: session?.id ?? (activeIdRaw || null),
    session: session,
    draftText: draftText,
    thinking: thinking,
    search: search,
  });
}
