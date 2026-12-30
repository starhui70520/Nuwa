/**
 * 模块职责：HarmonyOS 原生会话历史持久化引擎（v2 分片目录存储 + v1 遗留单文件自动迁移 + 崩溃安全恢复日志）。
 * 调用链与依赖：
 * - 上游由聊天主页 Store、`NativeHistorySearch.ets`、`NativeHistoryExport.ets`、`NativeHistoryDeletion.ets`、`NativeDataSettings.ets` 及备份恢复模块调用；
 * - 下游依赖 `@kit.CoreFileKit`（`fileIo`）、`@kit.CryptoArchitectureKit`（SHA-256 摘要校验）、`NativeConversation.ets`、`NativeRestoreJournal.ets`、`NativeRestoreCatalog.ets`、`NativeCatalogPayload.ets`、`NativeBackupFiles.ets` 等。
 * 核心约束：
 * 1. 单队列串行化：所有读写、迁移、清理与空库恢复均通过 `pendingStorage`（`queueStorageOperation`）严格串行排队，仅纯 `activeId` 切换允许受控的短会话并发预读（`selectionCheckpoint`）。
 * 2. 原子发布与校验和：每个会话快照采用临时文件写入 + `fsync` + `rename` 落盘，并在 `index.json` 中记录 64 位十六进制 SHA-256 摘要；读取时强校验摘要与消息树拓扑完整性。
 * 3. 大目录流式读写：会话数超过 `CATALOG_BLOCK_ROWS`（512）或 `index.json` 超过 2 MiB 时启用分块流式编解码及头部原地替换优化（`NativeCatalogPayload`），并通过 `yieldNativeTurn` 定期让出主线程防掉帧。
 * 4. 附件图片引用计数：在增量保存、未加载会话（`unloaded`）或并发写入期间保守保留已知备份图片 ID，仅在完整清单确认无引用后才物理清理侧车图片文件。
 */
import { common } from '@kit.AbilityKit';
import { NativeRestoreCatalog } from './NativeRestoreCatalog';
import { NativeCatalogPayload } from './NativeCatalogPayload';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { NativeChatSource, NativeChatCitation } from './NativeChatSources';
import { nativeExternalProvider } from './NativeSearchTools';
import { fileIo } from '@kit.CoreFileKit';
import { NativeAttachment, nativeLocalDocumentSize } from './NativeChatAttachments';
import type { NativeMessageUsage } from './NativeRequestUsage';
import { ensureNativeDirectory, NativeHistoryPublishedError, syncNativeDirectory as syncDirectory } from './NativeFileSystem';
import { historyFileExists, NativeRestoreJournal } from './NativeRestoreJournal';
import { NATIVE_FAILURE_DETAIL_MAX_CHARS, NativeFailedUpload, NativeReplyFailure } from './NativeReplyNotice';
import { validNativeReadLinks } from './NativeReadLinks';
import { validNativeFixedMemories } from './NativeFixedMemory';
import { validNativePrefillBlocks } from './NativeReplyPrefill';
import { isValidNativeToolTimeline, settleInterruptedNativeToolTimeline } from './NativeToolTimeline';
import { backupImageIds, checkedBackupImageIds, pruneBackupImages, removeBackupImage } from './NativeBackupFiles';
import { yieldNativeTurn } from './NativeDevicePerf';
import {
  NativeCompactionSpan,
  NativeConversation,
  NativeConversationMessage,
  NativeConversationState,
  NativeConversationSummary,
  NativeRecalledMemory,
  NativeStoredMessage,
  readNativeReplyEdit,
  appendBranch,
  createConversation,
  createConversationMessage,
  upsertConversation,
  unloadedConversation,
  unreadableConversation,
} from './NativeConversation';

const TRANSCRIPT_FILE = 'nuwa-native-chat.json';
const HISTORY_DIRECTORY = 'nuwa-native-history';
const INDEX_FILE = 'index.json';
const FILE_NOT_FOUND = 13900002;
const LEGACY_HISTORY_VERSION = 1;
const STORAGE_VERSION = 2;
const SNAPSHOT_CHUNK_CHARS = 64 * 1024;
const CATALOG_BLOCK_BYTES = 128 * 1024;
const CATALOG_BLOCK_ROWS = 512;
const LARGE_CATALOG_BYTES = 2 * 1024 * 1024;
const LEGACY_CATALOG_FALLBACK_BYTES = 8 * 1024 * 1024;
const RECORD_FILE = /^session-[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}\.json$/i;

interface LegacyConversationDocument extends NativeConversationState {
  version: number;
}

interface SessionMetadata extends NativeConversationSummary {
  rootMessageId: string | null;
  messageCount: number;
}

interface SessionIndexEntry {
  metadata: SessionMetadata;
  file: string;
  digest: string;
}

interface SessionIndex {
  version: number;
  activeId: string | null;
  sessions: SessionIndexEntry[];
}

interface SessionWrite {
  metadata: SessionMetadata;
  snapshot?: string;
  sessionRef?: NativeConversation;
  capturedArchive?: string;
  retainsSnapshot?: boolean;
}

/**
 * 会话历史全量保存的高级控制选项：
 * - `checkCurrent`：在耗时序列化或最终 `rename` 发布前二次校验内存状态是否仍为最新世代；
 * - `releasedImages`：本次事务确认可立即物理删除的孤立备份图片 ID 集合；
 * - `disableMemory`：针对未加载进内存（`unloaded`）的磁盘会话流式执行记忆/压缩变换的回调。
 */
export interface NativeHistorySaveOptions {
  checkCurrent: () => boolean;
  releasedImages?: Set<string>;
  disableMemory?: (session: NativeConversation) => NativeConversation;
}

interface HistoryWrite {
  options?: NativeHistorySaveOptions;
  activeId: string | null;
  sessions: SessionWrite[];
  incremental: boolean;
  selectionEntries?: SessionIndexEntry[];
  selectionChecks?: PendingCommitStamp[];
}

interface SessionImageIds {
  archiveJson: string;
  ids?: string[];
}

interface HistoryImageInventory {
  ids: Set<string>;
  complete: boolean;
}

interface PendingCommitStamp {
  session: NativeConversation;
  entry: SessionIndexEntry;
}

interface SalvagedEntry {
  entry: SessionIndexEntry;
  mtime: number;
}

type NativePersistenceFlusher = () => Promise<void>;
let activePersistenceFlusher: NativePersistenceFlusher | null = null;

/**
 * 注册 UI 层的挂起状态刷新钩子（例如在应用退后台或导出前强制把内存防抖变更刷入存储队列）。
 */
export function registerNativePersistenceFlusher(flusher: NativePersistenceFlusher | null): void {
  activePersistenceFlusher = flusher;
}

/**
 * 先触发已注册的 UI 层持久化刷新钩子（最佳努力），再等待底层存储串行队列 `pendingStorage` 完全排空。
 */
export async function flushAllNativePersistence(): Promise<void> {
  if (activePersistenceFlusher) {
    try {
      await activePersistenceFlusher();
    } catch {
      // Best-effort UI-layer flush before draining storage queue.
    }
  }
  await pendingStorage;
}

const SNAPSHOT_TEXT_ENCODER = new util.TextEncoder();
const BULK_WRITE_CONCURRENCY = 4;
const SHORT_WRITE_CONCURRENCY = 12;
const SHORT_WRITE_BYTES = 4096;
const searchSnapshotDigests = new WeakMap<NativeConversation, string>();
// 只有崩溃恢复改过正文的会话才允许在纯选择保存里补写快照。其余未绑定摘要仍走原来的拒绝路径。
const recoveryMutatedSessions = new WeakSet<NativeConversation>();
let pendingStorage: Promise<void> = Promise.resolve();
/**
 * 供全文检索模块消费的轻量级已提交目录令牌。
 * 不直接持有会话正文，也不延长过期索引 Map 的生命周期，仅提供世代号、摘要查询与有效性判定。
 */
// A verified catalog token carries no user text and does not keep obsolete maps alive.
export interface NativeSearchCatalog {
  generation: number;
  size: number;
  digest: (id: string) => string;
  // Return the already-retained ID only after an exact digest comparison.
  matchingId?: (id: string, digest: string) => string | undefined;
  current: () => boolean;
}

let nextCatalogGeneration = 0;
const catalogGenerations = new Map<string, number>();
const restoringDirectories = new Set<string>();
const committedIndexes = new Map<string, SessionIndex>();
const catalogPayloads = new WeakMap<SessionIndex, NativeCatalogPayload>();
const committedIndexById = new Map<string, Map<string, SessionIndexEntry>>();
const cachedSessionImages = new Map<string, Map<string, SessionImageIds>>();
const committedImages = new Map<string, Set<string>>();
const pendingImageWrites = new Map<string, Set<Set<string>>>();
const selectionImageWrites = new WeakSet<Set<string>>();

async function cacheCommittedIndex(directory: string, index: SessionIndex): Promise<void> {
  if (committedIndexes.get(directory)?.sessions === index.sessions && committedIndexById.has(directory)) {
    committedIndexes.set(directory, index);
    return;
  }
  const byId = new Map<string, SessionIndexEntry>();
  let tick = Date.now();
  for (let i = 0; i < index.sessions.length; i++) {
    const entry = index.sessions[i];
    byId.set(entry.metadata.id, entry);
    if (i % 512 === 511 && Date.now() - tick >= 12) {
      await yieldNativeTurn();
      tick = Date.now();
    }
  }
  publishLookup(directory, index, byId);
}

function publishLookup(directory: string, index: SessionIndex, byId: Map<string, SessionIndexEntry>): void {
  // Readers observe the generation and its lookup table together.
  committedIndexes.set(directory, index);
  committedIndexById.set(directory, byId);
  catalogGenerations.set(directory, ++nextCatalogGeneration);
}

function clearCommittedIndex(directory: string): void {
  committedIndexes.delete(directory);
  committedIndexById.delete(directory);
  catalogGenerations.delete(directory);
}

interface SelectionCheckpoint {
  entries: SessionIndexEntry[];
  started: boolean;
}

let selectionCheckpoint: SelectionCheckpoint | undefined = undefined;

/**
 * 将一次存储读写任务排入全局串行队列 `pendingStorage`。
 * 若传入 `unchanged` 条目列表，则开启纯会话切换窗口（`selectionCheckpoint`），允许前台快速读取短会话，任何后续读写入队立即关闭该窗口。
 */
function queueStorageOperation<T>(operation: () => Promise<T>, unchanged?: SessionIndexEntry[]): Promise<T> {
  // Any intervening read, write or reload immediately closes the previous window.
  // A queued selection cannot share its snapshots until all prior operations finish.
  const checkpoint: SelectionCheckpoint | undefined = unchanged ? { entries: unchanged, started: false } : undefined;
  selectionCheckpoint = checkpoint;
  const result = pendingStorage.then<T>(() => {
    if (checkpoint) checkpoint.started = true;
    return operation();
  });
  const settled = (): void => {
    if (checkpoint && selectionCheckpoint === checkpoint) selectionCheckpoint = undefined;
  };
  pendingStorage = result.then<void, void>(settled, settled);
  return result;
}

async function shortConversation(directory: string, entry: SessionIndexEntry): Promise<boolean> {
  if (entry.metadata.messageCount > 8) return false;
  const stat = await fileIo.stat(directory + '/' + entry.file);
  return Number.isSafeInteger(stat.size) && stat.size > 0 && stat.size <= 64 * 1024;
}

function isStoredMessage(message: NativeStoredMessage): boolean {
  return !!message && typeof message.role === 'string' && typeof message.content === 'string' &&
    typeof message.reasoning === 'string';
}

function isTimestamp(value: number): boolean {
  return Number.isFinite(value) && value >= 0 && value <= 8_640_000_000_000_000;
}

function validAttachment(item: NativeAttachment): boolean {
  return !!item && typeof item.id === 'string' && !!item.id && typeof item.name === 'string' &&
    Number.isSafeInteger(item.size) && item.size >= 0 && typeof item.isImage === 'boolean' &&
    typeof item.mimeType === 'string' && (item.purpose === null || item.purpose === 'rich_layout_recognition' ||
    item.purpose === 'user_data') && isTimestamp(item.createdAt) &&
    (item.serverId === null || typeof item.serverId === 'string') && typeof item.local === 'boolean' &&
    (item.serverBinding === undefined || typeof item.serverBinding === 'string') &&
    (item.archiveId === undefined || (typeof item.archiveId === 'string' && !!item.archiveId)) &&
    (item.excludeFromMemory === undefined || typeof item.excludeFromMemory === 'boolean') &&
    (item.nativeAvifPreview === undefined || typeof item.nativeAvifPreview === 'boolean') &&
    (!item.local || /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(item.id));
}

function validSource(source: NativeChatSource): boolean {
  return !!source && Number.isSafeInteger(source.index) && source.index > 0 &&
    typeof source.url === 'string' && /^https?:\/\//i.test(source.url) &&
    typeof source.title === 'string' && typeof source.siteName === 'string' &&
    (source.snippet === null || typeof source.snippet === 'string') &&
    (source.publishedAt === null || typeof source.publishedAt === 'string') &&
    (source.siteIcon === null || typeof source.siteIcon === 'string') && typeof source.searchResult === 'boolean';
}

function validCitation(citation: NativeChatCitation): boolean {
  return !!citation && Number.isSafeInteger(citation.offset) && citation.offset >= 0 &&
    Number.isSafeInteger(citation.sourceIndex) && citation.sourceIndex > 0;
}

function validFailureStatus(status: number | undefined): boolean {
  return status === undefined || (Number.isSafeInteger(status) && status >= 100 && status <= 599);
}

function validFailedUpload(file: NativeFailedUpload): boolean {
  return !!file && typeof file.id === 'string' && !!file.id && typeof file.detail === 'string' && file.detail.length <= NATIVE_FAILURE_DETAIL_MAX_CHARS &&
    typeof file.retryable === 'boolean' && validFailureStatus(file.status);
}

function validReplyFailure(failure: NativeReplyFailure): boolean {
  return !!failure && ['network', 'upload', 'response', 'unsupported-image'].includes(failure.kind) &&
    typeof failure.detail === 'string' && failure.detail.length <= NATIVE_FAILURE_DETAIL_MAX_CHARS && validFailureStatus(failure.status) &&
    (failure.uploadFiles === undefined ||
      (failure.kind === 'upload' && Array.isArray(failure.uploadFiles) && failure.uploadFiles.every(validFailedUpload)));
}

function validMessageUsage(usage: NativeMessageUsage): boolean {
  return !!usage && Number.isSafeInteger(usage.inputTokens) && usage.inputTokens >= 0 &&
    Number.isSafeInteger(usage.outputTokens) && usage.outputTokens >= 0 &&
    (usage.lastRequestInputTokens === undefined ||
      (Number.isSafeInteger(usage.lastRequestInputTokens) && usage.lastRequestInputTokens >= 0)) &&
    (usage.lastRequestOutputTokens === undefined ||
      (Number.isSafeInteger(usage.lastRequestOutputTokens) && usage.lastRequestOutputTokens >= 0)) &&
    (usage.requestCompactionsUpdatedAt === undefined ||
      (Number.isSafeInteger(usage.requestCompactionsUpdatedAt) && usage.requestCompactionsUpdatedAt >= 0)) &&
    (usage.cachedInputTokens === undefined ||
      (Number.isSafeInteger(usage.cachedInputTokens) && usage.cachedInputTokens >= 0));
}

function validRecalledMemory(recalled: NativeRecalledMemory): boolean {
  return !!recalled && Array.isArray(recalled.roundNumbers) &&
    recalled.roundNumbers.every((n: number): boolean => Number.isSafeInteger(n) && n > 0) &&
    Array.isArray(recalled.spanTitles) &&
    recalled.spanTitles.every((t: string): boolean => typeof t === 'string') &&
    (recalled.blockText === undefined || typeof recalled.blockText === 'string');
}

function validCompactionSpan(span: NativeCompactionSpan): boolean {
  return !!span && typeof span.id === 'string' && !!span.id &&
    typeof span.startMessageId === 'string' && !!span.startMessageId &&
    typeof span.endMessageId === 'string' && !!span.endMessageId &&
    Number.isSafeInteger(span.coveredRounds) && span.coveredRounds > 0 &&
    Number.isSafeInteger(span.originalTokensEstimate) && span.originalTokensEstimate >= 0 &&
    Number.isSafeInteger(span.summaryTokensEstimate) && span.summaryTokensEstimate >= 0 &&
    typeof span.title === 'string' && typeof span.summary === 'string' &&
    isTimestamp(span.createdAt) && isTimestamp(span.updatedAt) &&
    (span.source === 'auto' || span.source === 'manual') &&
    (span.disabled === undefined || typeof span.disabled === 'boolean') &&
    (span.keywords === undefined || (Array.isArray(span.keywords) &&
      span.keywords.every((kw: string): boolean => typeof kw === 'string'))) &&
    validDocTypes(span.docTypes);
}

function validDocTypes(docTypes: Record<string, string> | undefined): boolean {
  if (docTypes === undefined) return true;
  if (!docTypes || typeof docTypes !== 'object' || Array.isArray(docTypes)) return false;
  const allowed = /^(?:rule_or_persona|reference|one_off|rule_replace:[^\s"']{1,200})$/;
  const keys = Object.keys(docTypes);
  for (let i = 0; i < keys.length; i++) {
    const key = keys[i];
    const value = docTypes[key];
    if (!key.trim() || key.length > 256 || typeof value !== 'string' || !allowed.test(value)) return false;
  }
  return true;
}

/**
 * 深度校验内存或反序列化得到的 `NativeConversation` 结构合法性，包括时间戳边界、消息树父子拓扑无孤儿无重复、工具时间线、附件与压缩跨度等。
 */
function validateConversation(session: NativeConversation): boolean {
  if (!session || typeof session.id !== 'string' || !session.id || typeof session.title !== 'string' ||
    !isTimestamp(session.createdAt) || !isTimestamp(session.updatedAt) ||
    session.unloaded === true || session.unreadable === true ||
    (session.archiveSessionId !== undefined && typeof session.archiveSessionId !== 'string') ||
    (session.archiveJson !== undefined && typeof session.archiveJson !== 'string') ||
    (session.pinnedAt !== undefined && !isTimestamp(session.pinnedAt)) ||
    (session.compactionsUpdatedAt !== undefined && !isTimestamp(session.compactionsUpdatedAt)) ||
    (session.fixedMemoriesUpdatedAt !== undefined && !isTimestamp(session.fixedMemoriesUpdatedAt)) ||
    (session.fixedMemories !== undefined && !validNativeFixedMemories(session.fixedMemories)) ||
    (session.autoCompact !== undefined && typeof session.autoCompact !== 'boolean') ||
    (session.compactions !== undefined && (!Array.isArray(session.compactions) ||
      !session.compactions.every(validCompactionSpan))) ||
    !Array.isArray(session.messages)) {
    return false;
  }
  const byId = new Map<string, NativeConversationMessage>();
  for (const message of session.messages) {
    if (!isStoredMessage(message) || typeof message.id !== 'string' || !message.id || byId.has(message.id) ||
      !isTimestamp(message.createdAt) || (message.parentId !== null && !byId.has(message.parentId)) ||
      (message.status !== undefined && typeof message.status !== 'string') ||
      (message.searchProvider !== undefined && (message.role !== 'assistant' ||
        !nativeExternalProvider(message.searchProvider))) ||
      (message.replyEdit !== undefined && (message.role !== 'assistant' || !readNativeReplyEdit(message.replyEdit) ||
        readNativeReplyEdit(message.replyEdit)?.original !== message.replyEdit.original)) ||
      (message.archiveStructuredReply !== undefined && typeof message.archiveStructuredReply !== 'boolean') ||
      (message.failure !== undefined && !validReplyFailure(message.failure)) ||
      (message.readLinks !== undefined && !validNativeReadLinks(message.readLinks, message.content.length)) ||
      (message.toolTimeline !== undefined && !isValidNativeToolTimeline(message.toolTimeline)) ||
      (message.model !== undefined && typeof message.model !== 'string') ||
      (message.billingSource !== undefined && typeof message.billingSource !== 'string') ||
      (message.stopReason !== undefined && typeof message.stopReason !== 'string') ||
      (message.creationStage !== undefined && message.creationStage !== 'director' &&
        message.creationStage !== 'character' && message.creationStage !== 'synthesis') ||
      (message.canPrefill !== undefined && typeof message.canPrefill !== 'boolean') ||
      (message.prefillBlocks !== undefined && (message.role !== 'assistant' ||
        !validNativePrefillBlocks(message.prefillBlocks))) ||
      (message.thinking !== undefined && typeof message.thinking !== 'boolean') ||
      (message.search !== undefined && typeof message.search !== 'boolean') ||
      (message.thinkingSignature !== undefined && typeof message.thinkingSignature !== 'string') ||
      (message.latestReminder !== undefined && typeof message.latestReminder !== 'string') ||
      (message.sources !== undefined && (!Array.isArray(message.sources) || !message.sources.every(validSource))) ||
      (message.citations !== undefined && (!Array.isArray(message.citations) || !message.citations.every(validCitation))) ||
      (message.files !== undefined && (!Array.isArray(message.files) || !message.files.every(validAttachment))) ||
      (message.usage !== undefined && !validMessageUsage(message.usage)) ||
      (message.contextMeasurementStale !== undefined && typeof message.contextMeasurementStale !== 'boolean') ||
      (message.recalledMemory !== undefined && !validRecalledMemory(message.recalledMemory))) {
      return false;
    }
    byId.set(message.id, message);
  }
  if (session.rootMessageId === null ? byId.size > 0 : byId.get(session.rootMessageId)?.parentId !== null) {
    return false;
  }
  return session.messages.every((message: NativeConversationMessage): boolean =>
    message.selectedChildId === undefined || byId.get(message.selectedChildId)?.parentId === message.id);
}

function readLegacyDocument(document: LegacyConversationDocument): NativeConversationState {
  if (!document || document.version !== LEGACY_HISTORY_VERSION || !Array.isArray(document.sessions)) {
    throw new Error('Invalid native conversation history');
  }
  const ids = new Set<string>();
  const validSessions: NativeConversation[] = [];
  for (const session of document.sessions) {
    if (!session || !validateConversation(session) || ids.has(session.id)) {
      continue;
    }
    ids.add(session.id);
    validSessions.push(session);
  }
  if (document.sessions.length > 0 && validSessions.length === 0) {
    throw new Error('Invalid native conversation');
  }
  const activeId = document.activeId !== null && ids.has(document.activeId) ? document.activeId : null;
  return { sessions: validSessions, activeId };
}

/**
 * 将崩溃或强杀遗留的 `pending` / `streaming` 助手消息收敛为 `stopped` 状态，并结算未完成的工具时间线步骤。
 */
function recoverInterruptedConversation(session: NativeConversation): boolean {
  let changed = false;
  for (const message of session.messages) {
    if (message.role === 'assistant' && (message.status === 'pending' || message.status === 'streaming')) {
      message.status = 'stopped';
      changed = true;
      if (message.toolTimeline) {
        // A pending link is hidden after stopping, but still rules out continuing after reload.
        if (message.toolTimeline.steps.some(step => step.type === 'read_link')) message.canPrefill = false;
        settleInterruptedNativeToolTimeline(message.toolTimeline);
      }
    }
  }
  return changed;
}

function recoverInterrupted(state: NativeConversationState): NativeConversationState {
  for (const session of state.sessions) recoverInterruptedConversation(session);
  return state;
}

function sessionMetadata(session: NativeConversation): SessionMetadata {
  return {
    id: session.id, title: session.title, createdAt: session.createdAt, updatedAt: session.updatedAt,
    archiveSessionId: session.archiveSessionId,
    pinnedAt: session.pinnedAt, rootMessageId: session.rootMessageId, messageCount: session.messages.length,
  };
}

function sameSessionSummary(left: NativeConversationSummary, right: NativeConversationSummary): boolean {
  return left.id === right.id && left.title === right.title && left.createdAt === right.createdAt &&
    left.updatedAt === right.updatedAt && left.pinnedAt === right.pinnedAt && left.archiveSessionId === right.archiveSessionId;
}

function sameMetadata(left: SessionMetadata, right: SessionMetadata): boolean {
  return sameSessionSummary(left, right) && left.rootMessageId === right.rootMessageId &&
    left.messageCount === right.messageCount;
}

async function validateIndex(index: SessionIndex): Promise<void> {
  if (!index || index.version !== STORAGE_VERSION || !Array.isArray(index.sessions)) {
    throw new Error('Invalid native conversation index');
  }
  const ids = new Set<string>();
  const files = new Set<string>();
  let tick = Date.now();
  for (const entry of index.sessions) {
    const metadata = entry?.metadata;
    if (!metadata || typeof metadata.id !== 'string' || !metadata.id || ids.has(metadata.id) ||
      typeof metadata.title !== 'string' || !isTimestamp(metadata.createdAt) || !isTimestamp(metadata.updatedAt) ||
      (metadata.archiveSessionId !== undefined && typeof metadata.archiveSessionId !== 'string') ||
      (metadata.pinnedAt !== undefined && !isTimestamp(metadata.pinnedAt)) ||
      !Number.isSafeInteger(metadata.messageCount) || metadata.messageCount < 0 ||
      (metadata.rootMessageId !== null && typeof metadata.rootMessageId !== 'string') ||
      typeof entry.file !== 'string' || !RECORD_FILE.test(entry.file) || files.has(entry.file) ||
      typeof entry.digest !== 'string' || !/^[\da-f]{64}$/.test(entry.digest)) {
      throw new Error('Invalid native conversation index entry');
    }
    ids.add(metadata.id);
    files.add(entry.file);
    if (ids.size % 256 === 0 && Date.now() - tick >= 12) {
      await yieldNativeTurn();
      tick = Date.now();
    }
  }
  if (index.activeId !== null && !ids.has(index.activeId)) {
    throw new Error('Invalid active native conversation');
  }
}

// A selection-only checkpoint must preserve the exact ordered catalog. Check every row against
// its already-validated slot instead of allocating duplicate ID sets and one object per session.
function captureSelection(state: NativeConversationState, previous?: SessionIndex): HistoryWrite | undefined {
  const entries = previous?.sessions;
  if (!entries || entries.length <= CATALOG_BLOCK_ROWS || entries.length !== state.sessions.length) return undefined;
  const checks: PendingCommitStamp[] = [];
  let validActive = state.activeId === null;
  for (let i = 0; i < entries.length; i++) {
    const session = state.sessions[i];
    const metadata = entries[i].metadata;
    if (!sameSessionSummary(metadata, session)) return undefined;
    if (session.id === state.activeId) validActive = true;
    if (session.unloaded || session.unreadable) {
      if (session.rootMessageId !== null || session.messages.length !== 0 ||
        session.archiveJson !== undefined || session.compactions !== undefined || session.fixedMemories !== undefined) return undefined;
    } else if (metadata.rootMessageId !== session.rootMessageId || metadata.messageCount !== session.messages.length) {
      return undefined;
    } else if (searchSnapshotDigests.get(session) !== entries[i].digest) {
      // 崩溃恢复改过正文，但消息条数没变。不能拿旧摘要做选择保存。
      return undefined;
    } else {
      checks.push({ session, entry: entries[i] });
    }
  }
  if (!validActive) return undefined;
  return { activeId: state.activeId, sessions: [], incremental: true, selectionEntries: entries, selectionChecks: checks };
}

function captureHistory(state: NativeConversationState, dirtySessionIds?: string[]): HistoryWrite {
  const dirty = dirtySessionIds === undefined ? undefined : new Set<string>(dirtySessionIds);
  if (dirty && dirty.size !== dirtySessionIds?.length) {
    throw new Error('Duplicate dirty native conversation');
  }
  const ids = new Set<string>();
  const sessions = state.sessions.map<SessionWrite>((session: NativeConversation): SessionWrite => {
    if (ids.has(session.id)) {
      throw new Error('Duplicate native conversation');
    }
    ids.add(session.id);
    const metadata = sessionMetadata(session);
    if (session.unloaded || session.unreadable) {
      if (metadata.rootMessageId !== null || metadata.messageCount !== 0 || session.archiveJson !== undefined ||
        session.compactions !== undefined || session.fixedMemories !== undefined) {
        throw new Error('Native conversation reference cannot be modified without loading its messages');
      }
      return { metadata, retainsSnapshot: true };
    }
    if (dirty) {
      if (!dirty.has(session.id)) {
        return { metadata };
      }
      if (!validateConversation(session)) {
        throw new Error('Invalid native conversation');
      }
      return { metadata, snapshot: JSON.stringify(session), sessionRef: session };
    }
    // 全量保存延后到 commitHistory 逐条校验与序列化，避免批量导入时几百份 JSON 字符串同时驻留内存。
    return { metadata, sessionRef: session, capturedArchive: session.archiveJson };
  });
  if (state.activeId !== null && !ids.has(state.activeId)) {
    throw new Error('Invalid active native conversation');
  }
  if (dirty && Array.from(dirty).some((id: string): boolean => !ids.has(id))) {
    throw new Error('Unknown dirty native conversation');
  }
  return { activeId: state.activeId, sessions, incremental: dirty !== undefined };
}

function chunkEnd(value: string, start: number): number {
  const end = Math.min(value.length, start + SNAPSHOT_CHUNK_CHARS);
  const last = value.charCodeAt(end - 1);
  return end < value.length && last >= 0xd800 && last <= 0xdbff ? end - 1 : end;
}

interface EncodedSnapshot {
  chunks: Uint8Array[];
  digest: string;
}

// A streamed restore retains every digest until publishing the catalog. Build each
// hex string once so no chain of concatenation nodes is retained for the whole job.
const BYTE_HEX: string[] = [];
for (let i = 0; i < 256; i++) BYTE_HEX.push(i.toString(16).padStart(2, '0'));

function snapshotHashHex(data: Uint8Array): string {
  const pairs: string[] = [];
  for (const byte of data) pairs.push(BYTE_HEX[byte]);
  return pairs.join('');
}

/**
 * 单遍完成快照文本的分块 UTF-8 编码与 SHA-256 哈希计算，避免落盘与算摘要重复编码。
 */
function encodeAndDigestSnapshot(snapshot: string): EncodedSnapshot {
  const md = cryptoFramework.createMd('SHA256');
  const chunks: Uint8Array[] = [];
  let offset = 0;
  while (offset < snapshot.length) {
    const end = chunkEnd(snapshot, offset);
    const bytes = SNAPSHOT_TEXT_ENCODER.encodeInto(snapshot.slice(offset, end));
    md.updateSync({ data: bytes });
    chunks.push(bytes);
    offset = end;
  }
  return { chunks, digest: snapshotHashHex(md.digestSync().data) };
}

function sessionDigest(snapshot: string): string {
  const md = cryptoFramework.createMd('SHA256');
  let offset = 0;
  while (offset < snapshot.length) {
    const end = chunkEnd(snapshot, offset);
    md.updateSync({ data: SNAPSHOT_TEXT_ENCODER.encodeInto(snapshot.slice(offset, end)) });
    offset = end;
  }
  return snapshotHashHex(md.digestSync().data);
}

async function writeEncodedChunks(path: string, chunks: Uint8Array[]): Promise<void> {
  const temporaryPath = `${path}.tmp`;
  try {
    const file = await fileIo.open(temporaryPath,
      fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      for (let i = 0; i < chunks.length; i++) {
        let remaining = chunks[i].buffer as ArrayBuffer;
        while (remaining.byteLength > 0) {
          const written = await fileIo.write(file.fd, remaining);
          if (written <= 0) {
            throw new Error('Could not write native conversation history');
          }
          if (written >= remaining.byteLength) {
            break;
          }
          remaining = remaining.slice(written);
        }
      }
      await fileIo.fsync(file.fd);
    } finally {
      await fileIo.close(file);
    }
    await fileIo.rename(temporaryPath, path);
  } catch (error) {
    await fileIo.unlink(temporaryPath).catch(() => {});
    throw error as Error;
  }
}

async function writeCatalogPart(fd: number, text: string, checksum?: cryptoFramework.Md): Promise<void> {
  let start = 0;
  while (start < text.length) {
    const end = chunkEnd(text, start);
    const bytes = SNAPSHOT_TEXT_ENCODER.encodeInto(text.slice(start, end));
    if (checksum) checksum.updateSync({ data: bytes });
    let remaining = bytes.buffer as ArrayBuffer;
    try {
      while (remaining.byteLength > 0) {
        const written = await fileIo.write(fd, remaining);
        if (written <= 0) throw new Error('Short write');
        if (written === remaining.byteLength) break;
        remaining = remaining.slice(written);
      }
    } catch {
      throw new Error('Could not write native conversation history');
    }
    start = end;
  }
}

function catalogHeader(index: SessionIndex): string {
  const header: SessionIndex = { version: index.version, activeId: index.activeId, sessions: [] };
  return JSON.stringify(header).slice(0, -2);
}

async function writeTemporaryIndex(path: string, index: SessionIndex): Promise<void> {
  const file = await fileIo.open(path, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
  try {
    if (index.sessions.length <= CATALOG_BLOCK_ROWS) {
      await writeCatalogPart(file.fd, JSON.stringify(index));
    } else {
      const header = catalogHeader(index);
      const checksum = cryptoFramework.createMd('SHA256');
      await writeCatalogPart(file.fd, header, checksum);
      for (let i = 0; i < index.sessions.length; i += CATALOG_BLOCK_ROWS) {
        const rows = JSON.stringify(index.sessions.slice(i, i + CATALOG_BLOCK_ROWS));
        await writeCatalogPart(file.fd, (i ? ',' : '') + rows.slice(1, -1), checksum);
      }
      await writeCatalogPart(file.fd, ']}', checksum);
      const size = (await fileIo.stat(file.fd)).size;
      if (size > LARGE_CATALOG_BYTES && header.length <= CATALOG_BLOCK_BYTES) {
        catalogPayloads.set(index, new NativeCatalogPayload(header, size, checksum.digestSync().data));
      }
    }
    await fileIo.fsync(file.fd);
  } finally {
    await fileIo.close(file);
  }
}

async function writeIndex(path: string, index: SessionIndex, checkCurrent?: () => boolean,
  previous?: SessionIndex): Promise<void> {
  const temporaryPath = path + '.tmp';
  try {
    const payload = previous && previous.sessions === index.sessions ? catalogPayloads.get(previous) : undefined;
    if (payload) {
      const copy = await payload.replaceHeader(path, temporaryPath, catalogHeader(index));
      catalogPayloads.set(index, copy);
    } else {
      await writeTemporaryIndex(temporaryPath, index);
    }
    if (checkCurrent && !checkCurrent()) throw new Error('History changed before publication');
    await fileIo.rename(temporaryPath, path);
  } catch (error) {
    await fileIo.unlink(temporaryPath).catch(() => {});
    throw error as Error;
  }
}

async function readOptionalText(path: string): Promise<string | undefined> {
  try {
    return await fileIo.readText(path);
  } catch (error) {
    if ((error as BusinessError).code === FILE_NOT_FOUND) {
      return undefined;
    }
    throw error as Error;
  }
}

async function salvageIndexFromSnapshots(directory: string): Promise<SessionIndex | undefined> {
  const files = await fileIo.listFile(directory).catch((error: BusinessError): string[] => {
    if (error.code === FILE_NOT_FOUND) return [];
    throw error as Error;
  });
  const byId = new Map<string, SalvagedEntry>();
  for (const file of files) {
    if (!RECORD_FILE.test(file)) continue;
    const fullPath = directory + '/' + file;
    // A failed I/O operation must not publish a smaller replacement catalog or prune other bodies.
    const raw = await fileIo.readText(fullPath);
    let parsed: NativeConversation;
    try {
      parsed = JSON.parse(raw) as NativeConversation;
    } catch {
      continue;
    }
    if (!validateConversation(parsed)) continue;
    const metadata = sessionMetadata(parsed);
    const digest = sessionDigest(raw);
    const mtime = (await fileIo.stat(fullPath)).mtime;
    const prev = byId.get(metadata.id);
    if (!prev || metadata.updatedAt > prev.entry.metadata.updatedAt ||
      (metadata.updatedAt === prev.entry.metadata.updatedAt && mtime > prev.mtime)) {
      byId.set(metadata.id, { entry: { metadata: metadata, file: file, digest: digest }, mtime: mtime });
    }
  }
  if (byId.size === 0) {
    return undefined;
  }
  const entries = Array.from(byId.values())
    .map((item: SalvagedEntry): SessionIndexEntry => item.entry)
    .sort((a: SessionIndexEntry, b: SessionIndexEntry): number => b.metadata.updatedAt - a.metadata.updatedAt);
  const salvaged: SessionIndex = {
    version: STORAGE_VERSION,
    activeId: null,
    sessions: entries,
  };
  try {
    await writeIndex(directory + '/' + INDEX_FILE, salvaged);
    await syncDirectory(directory);
  } catch {
    // Still return salvaged index in memory even if persisting the rebuilt index fails.
  }
  return salvaged;
}

function appendCatalogRows(index: SessionIndex, body: string): void {
  const rows = JSON.parse('[' + body + ']') as SessionIndexEntry[];
  for (const row of rows) index.sessions.push(row);
}

// This fast path only handles the canonical v2 index emitted by writeIndex. The embedded quotes
// in both delimiters would be escaped in a title. Parse complete JSON rows, never a partial UTF-8
// code point, then run the same whole-directory uniqueness and active-session checks as before.
async function readLargeIndex(path: string, bytes: number, expectedDigest?: string): Promise<SessionIndex | undefined> {
  const checksum = cryptoFramework.createMd('SHA256');
  let header: string | undefined;
  let canonical = true;
  const marker = ',"sessions":[';
  const boundary = '},{"metadata":';
  const file = await fileIo.open(path, fileIo.OpenMode.READ_ONLY);
  try {
    const decoder = util.TextDecoder.create('utf-8', { fatal: true });
    const buffer = new ArrayBuffer(CATALOG_BLOCK_BYTES);
    let index: SessionIndex | undefined;
    let offset = 0;
    let pending = '';
    while (offset < bytes) {
      const length = Math.min(bytes - offset, buffer.byteLength);
      const read = await fileIo.read(file.fd, buffer, { length });
      if (read <= 0) throw new Error('Incomplete native conversation index read');
      offset += read;
      const part = new Uint8Array(buffer, 0, read);
      checksum.updateSync({ data: part });
      if (offset === read && part[0] !== 0x7b) canonical = false;
      try {
        pending += decoder.decodeToString(part, { stream: offset < bytes });
      } catch {
        return undefined;
      }
      if (!index) {
        const head = pending.indexOf(marker);
        if (head < 0) {
          if (pending.length > CATALOG_BLOCK_BYTES) return undefined;
          continue;
        }
        header = pending.slice(0, head + marker.length);
        try {
          index = JSON.parse(header + ']}') as SessionIndex;
        } catch {
          return undefined;
        }
        if (!index || !Array.isArray(index.sessions)) return undefined;
        pending = pending.slice(head + marker.length);
      }
      if (offset === bytes) {
        if (!pending.endsWith(']}')) return undefined;
        try {
          appendCatalogRows(index, pending.slice(0, -2));
        } catch {
          return undefined;
        }
        const digest = checksum.digestSync().data;
        if (expectedDigest && snapshotHashHex(digest) !== expectedDigest) {
          throw new Error('Restored catalog checksum does not match');
        }
        if (bytes > LARGE_CATALOG_BYTES && canonical && header && header.length <= CATALOG_BLOCK_BYTES &&
          header === catalogHeader(index)) {
          catalogPayloads.set(index, new NativeCatalogPayload(header, bytes, digest));
        }
        return index;
      }
      const split = pending.lastIndexOf(boundary);
      if (split >= 0) {
        try {
          appendCatalogRows(index, pending.slice(0, split + 1));
        } catch {
          return undefined;
        }
        pending = pending.slice(split + 2);
      } else if (pending.length > LARGE_CATALOG_BYTES) {
        return undefined;
      }
    }
  } finally {
    await fileIo.close(file);
  }
  return undefined;
}

async function readIndex(context: common.UIAbilityContext, directory: string,
  strict: boolean = false): Promise<SessionIndex | undefined> {
  const restore = await NativeRestoreJournal.pending(context, directory);
  const path = directory + '/' + INDEX_FILE;
  // A read error is not evidence of a corrupted catalog. Never replace it via salvage.
  const stat = await fileIo.stat(path).catch((error: BusinessError): fileIo.Stat | undefined => {
    if (error.code !== FILE_NOT_FOUND) throw error as Error;
    return undefined;
  });
  if (!stat) {
    if (restore?.initial) {
      // No initial catalog was published. Preserve v1 and any unrelated files.
      await restore.rollback();
    } else if (restore) {
      throw new Error('Missing native history restore index');
    }
    if (strict) return undefined;
    return salvageIndexFromSnapshots(directory);
  }
  const large = stat.size > LARGE_CATALOG_BYTES;
  let index = large ? await readLargeIndex(path, stat.size) : undefined;
  if (!index && stat.size > LEGACY_CATALOG_FALLBACK_BYTES) {
    throw new Error('Invalid native conversation index layout');
  }
  const value = index ? undefined : await fileIo.readText(path);
  try {
    if (!index && value !== undefined) index = JSON.parse(value) as SessionIndex;
    if (!index) throw new Error('Invalid native conversation index');
    await validateIndex(index);
  } catch {
    if (!restore && !strict && !large) {
      const salvaged = await salvageIndexFromSnapshots(directory);
      if (salvaged) return salvaged;
    }
    throw new Error('Invalid native conversation index');
  }
  if (restore) {
    await syncDirectory(directory);
    if (!restore.initial && index.sessions.length === 0) await restore.rollback();
    else await restore.finish();
  }
  return index;
}

async function restoreLocalDocumentSizes(context: common.UIAbilityContext, sessions: NativeConversation[]): Promise<void> {
  const known = new Map<string, number>();
  for (const session of sessions) {
    for (const message of session.messages) {
      for (const item of message.files ?? []) {
        if (item.size || item.isImage || !item.local) continue;
        const size = known.get(item.id) ?? await nativeLocalDocumentSize(context, item);
        known.set(item.id, size);
        if (size > 0) item.size = size;
      }
    }
  }
}

async function readIndexedConversation(directory: string, entry: SessionIndexEntry): Promise<NativeConversation> {
  const value = await fileIo.readText(directory + '/' + entry.file);
  if (sessionDigest(value) !== entry.digest) {
    throw new Error('Native conversation checksum does not match');
  }
  const session = JSON.parse(value) as NativeConversation;
  if (!validateConversation(session) || !sameMetadata(entry.metadata, sessionMetadata(session))) {
    throw new Error('Invalid native conversation snapshot');
  }
  const changed = recoverInterruptedConversation(session);
  if (changed) recoveryMutatedSessions.add(session);
  else searchSnapshotDigests.set(session, entry.digest);
  return session;
}

async function loadIndexedHistory(directory: string, index: SessionIndex): Promise<NativeConversationState> {
  const sessions: NativeConversation[] = [];
  for (const entry of index.sessions) {
    try {
      sessions.push(await readIndexedConversation(directory, entry));
    } catch {
      sessions.push(unreadableConversation(entry.metadata));
    }
  }
  return { sessions, activeId: index.activeId };
}

async function resolveBaseEntries(directory: string, previous: SessionIndex | undefined,
  write: HistoryWrite): Promise<Map<string, SessionIndexEntry>> {
  // Never use a lookup table from another directory or from a generation preceding a failed publish.
  const cached = previous && previous === committedIndexes.get(directory) ? committedIndexById.get(directory) : undefined;
  const existing = cached ?? new Map<string, SessionIndexEntry>();
  let tick = Date.now();
  if (!cached && previous) {
    for (let i = 0; i < previous.sessions.length; i++) {
      const entry = previous.sessions[i];
      existing.set(entry.metadata.id, entry);
      if (i % 512 === 511 && Date.now() - tick >= 12) {
        await yieldNativeTurn();
        tick = Date.now();
      }
    }
  }
  if (write.incremental && (!previous || existing.size !== write.sessions.length)) {
    throw new Error('Incremental native history requires the complete committed session list');
  }
  for (let i = 0; i < write.sessions.length; i++) {
    if (i % 512 === 511 && Date.now() - tick >= 12) {
      await yieldNativeTurn();
      tick = Date.now();
    }
    const session = write.sessions[i];
    const entry = existing.get(session.metadata.id);
    if (session.retainsSnapshot) {
      if (!entry || !sameSessionSummary(entry.metadata, session.metadata)) {
        throw new Error('Native conversation reference does not match a committed entry');
      }
    } else if (write.incremental &&
      (!entry || (session.snapshot === undefined && !sameMetadata(entry.metadata, session.metadata)))) {
      throw new Error('Incremental native history omits a changed session');
    }
  }
  return existing;
}

async function startJournal(context: common.UIAbilityContext, directory: string,
  initial: boolean): Promise<NativeRestoreJournal> {
  const journal = new NativeRestoreJournal(context, directory, initial);
  await journal.checkUnused();
  await writeEncodedChunks(journal.marker, [SNAPSHOT_TEXT_ENCODER.encodeInto(journal.record)]);
  await syncDirectory(directory);
  return journal;
}

/**
 * 执行一次会话历史写事务：校验增量基线、并发写入变更快照、同步目录、原子重命名 `index.json` 并清理已被淘汰的旧快照文件。
 */
async function commitHistory(context: common.UIAbilityContext, directory: string, previous: SessionIndex | undefined,
  write: HistoryWrite): Promise<SessionIndex> {
  const selected = write.selectionEntries;
  if (selected && selected !== previous?.sessions) {
    // A reload or another transaction superseded this comparison. The page retries with live state.
    throw new Error('Native selection checkpoint is stale');
  }
  if (previous) await catalogPayloads.get(previous)?.verifyAfterFailure(directory + '/' + INDEX_FILE);
  if (write.selectionChecks) {
    let tick = Date.now();
    for (const check of write.selectionChecks) {
      // A nested edit can leave the metadata, array identity and message count intact.
      if (sessionDigest(JSON.stringify(check.session)) !== check.entry.digest) {
        throw new Error('Incremental native history omits a changed session');
      }
      if (Date.now() - tick >= 12) {
        await yieldNativeTurn();
        tick = Date.now();
      }
    }
  }
  const existing = selected ? new Map<string, SessionIndexEntry>() : await resolveBaseEntries(directory, previous, write);
  let reused = selected?.length ?? 0;
  const next: SessionIndex = { version: STORAGE_VERSION, activeId: write.activeId, sessions: selected ?? [] };
  const created: string[] = [];
  const pendingStamps: PendingCommitStamp[] = [];
  const pendingWrites: Promise<void>[] = [];
  let published = false;
  let initial: NativeRestoreJournal | undefined = undefined;
  if (!previous) {
    await ensureNativeDirectory(directory);
    await syncDirectory(context.filesDir);
    if (write.sessions.length > 0) initial = await startJournal(context, directory, true);
  }
  try {
    let lastYieldAt = Date.now();
    let onlyShortWrites = true;
    const flushPendingWrites = async (): Promise<void> => {
      if (pendingWrites.length === 0) return;
      const batch = pendingWrites.splice(0, pendingWrites.length);
      onlyShortWrites = true;
      const settled = await Promise.allSettled(batch);
      for (const item of settled) {
        if (item.status === 'rejected') {
          throw item.reason as Error;
        }
      }
    };
    for (let i = 0; i < write.sessions.length; i++) {
      if (i % 512 === 511 && Date.now() - lastYieldAt >= 16) {
        await flushPendingWrites();
        await yieldNativeTurn();
        lastYieldAt = Date.now();
      }
      const session = write.sessions[i];
      const entry = existing.get(session.metadata.id);
      if (session.retainsSnapshot && entry && write.options?.disableMemory) {
        if (!write.options.checkCurrent()) throw new Error('History changed during memory update');
        await flushPendingWrites();
        // Read, transform and release each unopened body before moving to the next one.
        // The final index rename is still a single transaction for the whole library.
        const stored = await readIndexedConversation(directory, entry);
        const updated = write.options.disableMemory(stored);
        if (updated !== stored) {
          if (!validateConversation(updated) || !sameMetadata(sessionMetadata(updated), entry.metadata) ||
            updated.archiveJson !== stored.archiveJson) throw new Error('Invalid memory update');
          session.metadata = entry.metadata;
          session.snapshot = JSON.stringify(updated);
        }
      }
      if (session.snapshot === undefined && session.sessionRef === undefined) {
        if (!entry) {
          throw new Error('Missing native session snapshot');
        }
        next.sessions.push(entry);
        reused++;
        continue;
      }
      // Full saves must hash every loaded body. Editing a message or span in place can
      // preserve its array identity, timestamp and length while invalidating a pending export.
      let snapshot = session.snapshot;
      const metadata = session.metadata;
      if (snapshot === undefined) {
        const ref = session.sessionRef;
        if (!ref || !validateConversation(ref)) {
          throw new Error('Invalid native conversation');
        }
        // The directory and protected originals were captured before queuing. If a caller
        // mutates either in place, retry the save with a fresh inventory and unique IDs.
        if (!sameMetadata(metadata, sessionMetadata(ref)) || ref.archiveJson !== session.capturedArchive) {
          throw new Error('Native conversation changed before serialization');
        }
        snapshot = JSON.stringify(ref);
      }
      // 单遍完成 UTF-8 编码与 SHA-256，复用编码后的字节落盘，避免对每条会话重复 encodeInto。
      const encoded = encodeAndDigestSnapshot(snapshot);
      if (entry?.digest === encoded.digest) {
        next.sessions.push(entry);
        reused++;
        if (session.sessionRef) {
          pendingStamps.push({ session: session.sessionRef, entry });
        }
      } else {
        const file = initial ? initial.allocateSnapshot() : 'session-' + util.generateRandomUUID(true) + '.json';
        created.push(file);
        const committedEntry: SessionIndexEntry = { metadata, file, digest: encoded.digest };
        next.sessions.push(committedEntry);
        if (session.sessionRef) {
          pendingStamps.push({ session: session.sessionRef, entry: committedEntry });
        }
        if (write.sessions.length > 8) {
          // Allow up to 48 KiB of small snapshots to share an I/O batch. Large snapshots
          // retain the four-file limit. Every file is still synced and renamed before publication.
          const short = encoded.chunks.length === 1 && encoded.chunks[0].byteLength <= SHORT_WRITE_BYTES;
          if (!short && pendingWrites.length >= BULK_WRITE_CONCURRENCY) await flushPendingWrites();
          if (!short) onlyShortWrites = false;
          pendingWrites.push(writeEncodedChunks(directory + '/' + file, encoded.chunks));
          if (pendingWrites.length >= (onlyShortWrites ? SHORT_WRITE_CONCURRENCY : BULK_WRITE_CONCURRENCY)) {
            await flushPendingWrites();
          }
        } else {
          await writeEncodedChunks(directory + '/' + file, encoded.chunks);
        }
      }
      // 及时释放本次序列化快照引用，并定期让出主线程片避免大批量导入提交掉帧。
      session.snapshot = undefined;
      if (write.sessions.length > 8 && Date.now() - lastYieldAt >= 16) {
        // Observe every scheduled rejection before handing control to another event-loop turn.
        await flushPendingWrites();
        await yieldNativeTurn();
        lastYieldAt = Date.now();
      }
    }
    await flushPendingWrites();
    if (!selected && previous && previous.sessions.length === next.sessions.length &&
      next.sessions.every((entry: SessionIndexEntry, index: number): boolean => entry === previous.sessions[index])) {
      // A switch of the selected chat changes only activeId. Keep the verified lookup generation.
      next.sessions = previous.sessions;
    }
    if (previous && previous.activeId === next.activeId && previous.sessions === next.sessions) {
      for (const item of pendingStamps) {
        searchSnapshotDigests.set(item.session, item.entry.digest);
      }
      return previous;
    }
    if (created.length > 0) {
      await syncDirectory(directory);
    }
    await writeIndex(directory + '/' + INDEX_FILE, next, write.options?.checkCurrent, previous);
    published = true;
    await syncDirectory(directory);
    if (initial) await initial.finish();
    for (const item of pendingStamps) {
      searchSnapshotDigests.set(item.session, item.entry.digest);
    }
  } catch (error) {
    if (published) {
      // The rename already published this index, so retain both generations.
      clearCommittedIndex(directory);
      throw new NativeHistoryPublishedError();
    } else {
      // Validation or encoding of a later row may fail while earlier writes are still renaming.
      // Settle those writes first so rollback cannot leave a late, apparently recoverable snapshot.
      if (pendingWrites.length) await Promise.allSettled(pendingWrites);
      if (initial) {
        await initial.rollback();
      } else {
        const cleanup: Promise<void>[] = [];
        for (const file of created) {
          cleanup.push(fileIo.unlink(directory + '/' + file).catch((): void => {}));
          if (cleanup.length >= SHORT_WRITE_CONCURRENCY) await Promise.all(cleanup.splice(0, cleanup.length));
        }
        if (cleanup.length) await Promise.all(cleanup);
      }
    }
    throw error as Error;
  }
  // Captured IDs are unique. If every previous row was retained, no snapshot can be removed.
  if (!previous || reused === previous.sessions.length) return next;
  const retained = new Set<string>(next.sessions.map((entry: SessionIndexEntry): string => entry.file));
  const cleanup: Promise<void>[] = [];
  for (const entry of previous.sessions) {
    if (!retained.has(entry.file)) {
      cleanup.push(fileIo.unlink(directory + '/' + entry.file).catch((): void => {}));
      if (cleanup.length >= SHORT_WRITE_CONCURRENCY) await Promise.all(cleanup.splice(0, cleanup.length));
    }
  }
  if (cleanup.length) await Promise.all(cleanup);
  return next;
}

async function pruneSessionSnapshots(directory: string, index: SessionIndex): Promise<void> {
  const retained = new Set<string>(index.sessions.map((entry: SessionIndexEntry): string => entry.file));
  const files = await fileIo.listFile(directory).catch((): string[] => []);
  for (const file of files) {
    const candidate = file.endsWith('.tmp') ? file.slice(0, -4) : file;
    if ((RECORD_FILE.test(candidate) && !retained.has(file)) || file === INDEX_FILE + '.tmp') {
      await fileIo.unlink(directory + '/' + file).catch(() => {});
    }
  }
}

function retainedImageIds(path: string, state: NativeConversationState): HistoryImageInventory {
  let complete = true;
  const cached = cachedSessionImages.get(path);
  const next = new Map<string, SessionImageIds>();
  const ids = new Set<string>();
  for (const session of state.sessions) {
    const archive = session.archiveJson;
    if (!archive) {
      continue;
    }
    const known = cached?.get(session.id);
    const images: SessionImageIds = known?.archiveJson === archive ?
      known : { archiveJson: archive, ids: checkedBackupImageIds(archive) };
    next.set(session.id, images);
    if (!images.ids) {
      complete = false;
      continue;
    }
    for (const id of images.ids) {
      ids.add(id);
    }
  }
  cachedSessionImages.set(path, next);
  return { ids, complete };
}

function migrateTranscript(messages: NativeStoredMessage[], now: number): NativeConversation {
  const nodes = messages.map((message: NativeStoredMessage): NativeConversationMessage =>
    createConversationMessage(message.role, message.content, message.reasoning, now,
      message.role === 'assistant' ? 'done' : undefined));
  return appendBranch(createConversation(now), null, nodes, now);
}

async function readLegacySnapshot(path: string): Promise<NativeConversationState | undefined> {
  const value = await readOptionalText(path);
  if (value === undefined) {
    return undefined;
  }
  const parsed = JSON.parse(value) as LegacyConversationDocument | NativeStoredMessage[];
  if (!Array.isArray(parsed)) {
    return recoverInterrupted(readLegacyDocument(parsed as LegacyConversationDocument));
  }
  const messages = parsed as NativeStoredMessage[];
  if (!messages.every(isStoredMessage)) {
    throw new Error('Invalid native chat transcript');
  }
  let state: NativeConversationState = { sessions: [], activeId: null };
  if (messages.length > 0) {
    let timestamp = Date.now();
    try {
      timestamp = (await fileIo.stat(path)).mtime * 1_000;
    } catch {
      // The old format did not record timestamps.
    }
    state = upsertConversation(state, migrateTranscript(messages, timestamp), true);
  }
  return state;
}

async function pruneStaleTempFiles(directory: string): Promise<void> {
  // Keep index-only startup independent of the number of published snapshot filenames.
  const files = await fileIo.listFile(directory, { filter: { displayName: ['*.tmp'] } }).catch((): string[] => []);
  for (const file of files) {
    if (file.endsWith('.tmp')) {
      const candidate = file.slice(0, -4);
      if (RECORD_FILE.test(candidate) || file === INDEX_FILE + '.tmp') {
        await fileIo.unlink(directory + '/' + file).catch(() => {});
      }
    }
  }
}

/** 流式备份恢复的数据源回调签名：逐条调用 `append` 写入已解析会话，并返回总导入条数。 */
export type NativeRestoreFeed = (append: (session: NativeConversation) => Promise<void>,
  allocateBlobId?: () => string) => Promise<number>;

/** 空库流式备份恢复完成后的返回结果（含未加载摘要态会话列表、成功导入数量及同步挂起标记）。 */
export interface NativeEmptyRestoreResult {
  history: NativeConversationState;
  importedCount: number;
  pendingSync?: boolean;
}

async function prepareEmptyRestore(context: common.UIAbilityContext, directory: string,
  path: string): Promise<NativeRestoreJournal> {
  const notEmpty = 'Native history restore requires an empty library';
  if ((committedIndexes.get(directory)?.sessions.length ?? 0) > 0) throw new Error(notEmpty);
  await ensureNativeDirectory(directory);
  await syncDirectory(context.filesDir);
  const current = await readIndex(context, directory, true);
  if (current && current.sessions.length > 0) throw new Error(notEmpty);
  if (!current) {
    const files = await fileIo.listFile(directory, { filter: { displayName: ['session-*.json'] } });
    if (files.some((name: string): boolean => RECORD_FILE.test(name)) || await historyFileExists(path)) {
      throw new Error(notEmpty);
    }
    // The empty checkpoint guarantees crash recovery never mistakes uncommitted files for legacy data.
    await writeIndex(directory + '/' + INDEX_FILE, { version: STORAGE_VERSION, activeId: null, sessions: [] });
  }
  await syncDirectory(directory);
  return startJournal(context, directory, false);
}

async function restoreEmptyDirectory(context: common.UIAbilityContext, directory: string,
  feed: NativeRestoreFeed): Promise<NativeEmptyRestoreResult> {
  const path = context.filesDir + '/' + TRANSCRIPT_FILE;
  const journal = await prepareEmptyRestore(context, directory, path);
  const target = directory + '/' + INDEX_FILE;
  const header: SessionIndex = { version: STORAGE_VERSION, activeId: null, sessions: [] };
  const catalog = new NativeRestoreCatalog(target + '.tmp', JSON.stringify(header).slice(0, -2),
    CATALOG_BLOCK_ROWS, CATALOG_BLOCK_BYTES, writeCatalogPart);
  const seen = new Set<string>();
  const state: NativeConversationState = { sessions: [], activeId: null };
  const result: NativeEmptyRestoreResult = { history: state, importedCount: 0 };
  const byId = new Map<string, SessionIndexEntry>();
  const retained = new Set<string>();
  const writes: Promise<void>[] = [];
  let failure: Error | undefined;
  let published = false;
  let accepting = true;
  let appending = false;
  const drain = async (): Promise<void> => {
    await Promise.all(writes.splice(0, writes.length));
    if (failure) throw failure;
  };
  const append = async (session: NativeConversation): Promise<void> => {
    if (!accepting || appending || !validateConversation(session) || seen.has(session.id)) {
      throw new Error('Invalid native conversation restore record');
    }
    appending = true;
    try {
      if (failure) throw failure;
      const encoded = encodeAndDigestSnapshot(JSON.stringify(session));
      const file = journal.allocateSnapshot();
      const metadata = sessionMetadata(session);
      const entry: SessionIndexEntry = { metadata, file, digest: encoded.digest };
      // Retain only the deduplication key while consuming the ZIP. A completed digest,
      // path and metadata become reclaimable as soon as their batch reaches the temp file.
      seen.add(metadata.id);
      await catalog.append(JSON.stringify(entry));
      for (const id of backupImageIds(session.archiveJson)) retained.add(id);
      const short = encoded.chunks.length === 1 && encoded.chunks[0].byteLength <= SHORT_WRITE_BYTES;
      if (!short) await drain();
      // ZIP parsing can yield between records. Observe errors immediately, then join every outstanding write.
      writes.push(writeEncodedChunks(directory + '/' + file, encoded.chunks).catch((error: Error): void => {
        if (!failure) failure = error;
      }));
      if (!short || writes.length >= SHORT_WRITE_CONCURRENCY) await drain();
    } finally {
      appending = false;
    }
  };
  try {
    const count = await feed(append, (): string => journal.allocateBlob());
    accepting = false;
    await drain();
    if (count <= 0 || count !== seen.size) throw new Error('Incomplete native conversation restore');
    seen.clear();
    const expectedDigest = snapshotHashHex(await catalog.seal());
    await journal.syncFiles(context.filesDir);
    // Reopen the exact bytes that a cold start will read. Both validation and building
    // the runtime lookup must succeed before the only publish point.
    const index = await readLargeIndex(catalog.path, (await fileIo.stat(catalog.path)).size, expectedDigest);
    if (!index || index.activeId !== null || index.sessions.length !== count) {
      throw new Error('Incomplete restored catalog');
    }
    await validateIndex(index);
    let tick = Date.now();
    for (let i = 0; i < index.sessions.length; i++) {
      const entry = index.sessions[i];
      byId.set(entry.metadata.id, entry);
      state.sessions.push(unloadedConversation(entry.metadata));
      if (i % 512 === 511 && Date.now() - tick >= 12) {
        await yieldNativeTurn();
        tick = Date.now();
      }
    }
    result.importedCount = count;
    await fileIo.rename(catalog.path, target);
    published = true;
    await syncDirectory(directory);
    await journal.finish();
    committedImages.set(path, retained);
    cachedSessionImages.delete(path);
    publishLookup(directory, index, byId);
  } catch (error) {
    accepting = false;
    clearCommittedIndex(directory);
    if (!published) {
      await Promise.all(writes);
      // Retry only transaction-owned cleanup if shutdown interrupts the rollback.
      seen.clear();
      state.sessions.length = 0;
      byId.clear();
      retained.clear();
      try {
        await catalog.close();
      } finally {
        await journal.rollback();
      }
      throw error as Error;
    }
    // Publication succeeded, so the UI must adopt every row and retain every staged file.
    committedImages.set(path, retained);
    cachedSessionImages.delete(path);
    result.pendingSync = true;
  }
  return result;
}

/** 等待当前已排队的底层会话存储 I/O 操作全部完成（不触发 UI 层额外入队）。 */
export function flushNativeChatStorage(): Promise<void> {
  return pendingStorage;
}

/**
 * HarmonyOS 原生会话历史存储门面类。
 * 封装空库流式恢复、冷启动列表/全文加载、单会话按需加载、搜索目录快照及增量/全量事务保存。
 */
export class NativeChatStorage {
  /**
   * 在确认本地会话库为空的前提下，通过恢复日志（`NativeRestoreJournal`）流式导入备份会话集合。
   */
  async restoreEmptyHistory(context: common.UIAbilityContext,
    feed: NativeRestoreFeed): Promise<NativeEmptyRestoreResult> {
    const directory = context.filesDir + '/' + HISTORY_DIRECTORY;
    if (restoringDirectories.has(directory)) throw new Error('A native history restore is in progress');
    restoringDirectories.add(directory);
    try {
      return await queueStorageOperation<NativeEmptyRestoreResult>(() => restoreEmptyDirectory(context, directory, feed));
    } finally {
      restoringDirectories.delete(directory);
    }
  }

  /**
   * 加载本地会话状态；当 `summariesOnly` 为 `true` 时仅读取 `index.json` 构建未加载正文（`unloaded`）的轻量会话目录，加速冷启动首屏。
   * 若尚未迁移至 v2 目录格式，则自动读取 v1 `nuwa-native-chat.json` 并迁移落盘。
   */
  loadConversations(context: common.UIAbilityContext, summariesOnly: boolean = false): Promise<NativeConversationState> {
    const path = `${context.filesDir}/${TRANSCRIPT_FILE}`;
    const directory = `${context.filesDir}/${HISTORY_DIRECTORY}`;
    return queueStorageOperation<NativeConversationState>(async (): Promise<NativeConversationState> => {
      let index = await readIndex(context, directory);
      let state: NativeConversationState;
      if (index) {
        await syncDirectory(directory);
        if (summariesOnly) {
          await cacheCommittedIndex(directory, index);
          // Cleanup runs behind the current transaction, never concurrently with a snapshot writer.
          void queueStorageOperation<void>(() => pruneStaleTempFiles(directory)).catch((): void => {});
          const sessions: NativeConversation[] = [];
          let tick = Date.now();
          for (let i = 0; i < index.sessions.length; i++) {
            sessions.push(unloadedConversation(index.sessions[i].metadata));
            if (i % 256 === 255 && Date.now() - tick >= 12) {
              await yieldNativeTurn();
              tick = Date.now();
            }
          }
          return { activeId: index.activeId, sessions };
        }
        state = await loadIndexedHistory(directory, index);
      } else {
        const legacy = await readLegacySnapshot(path);
        state = legacy ?? { sessions: [], activeId: null };
        if (legacy) {
          index = await commitHistory(context, directory, undefined, captureHistory(legacy));
        }
      }
      const unreadable = state.sessions.some((session: NativeConversation): boolean => session.unreadable === true);
      if (index) {
        await cacheCommittedIndex(directory, index);
        if (!unreadable) {
          await fileIo.unlink(path).catch(() => {});
          await pruneSessionSnapshots(directory, index);
        }
      } else {
        clearCommittedIndex(directory);
      }
      const inventory = retainedImageIds(path, state);
      committedImages.set(path, inventory.ids);
      if (!unreadable && inventory.complete) {
        const protectedImages = new Set<string>(inventory.ids);
        for (const scheduled of pendingImageWrites.get(path) ?? []) {
          for (const id of scheduled) {
            protectedImages.add(id);
          }
        }
        await pruneBackupImages(context, protectedImages).catch(() => {});
      }
      await restoreLocalDocumentSizes(context, state.sessions);
      return state;
    });
  }

  /**
   * 加载用户当前切换选中的会话正文；若存储队列仅处于纯 `activeId` 切换窗口且目标为短会话，则允许在快照不可变前提下提前并发读取以降低切换延迟。
   */
  // A pure activeId replacement leaves all snapshot files immutable. Only one
  // foreground open may overlap it. Pin that read into the queue before any
  // later save or cleanup can delete a body or prune its attachments.
  loadSelectedConversation(context: common.UIAbilityContext, id: string): Promise<NativeConversation> {
    const directory = context.filesDir + '/' + HISTORY_DIRECTORY;
    const checkpoint = selectionCheckpoint;
    const entry = committedIndexById.get(directory)?.get(id);
    if (!entry || !checkpoint?.started || committedIndexes.get(directory)?.sessions !== checkpoint.entries) {
      return this.loadConversation(context, id, true, true);
    }
    const previous = pendingStorage;
    const open = async (): Promise<NativeConversation> => {
      const small = await shortConversation(directory, entry).catch((): boolean => false);
      if (!small || committedIndexById.get(directory)?.get(id) !== entry) await previous;
      return this.readConversation(context, id, true, true);
    };
    const result = open();
    const settled = result.then<void, void>(() => {}, () => {});
    void queueStorageOperation<void>(() => settled);
    return result;
  }

  /**
   * 排入存储串行队列按会话 ID 读取并校验单条完整会话快照。
   */
  loadConversation(context: common.UIAbilityContext, id: string,
    useCachedIndex: boolean = false, retainImages: boolean = !useCachedIndex): Promise<NativeConversation> {
    return queueStorageOperation<NativeConversation>(() => this.readConversation(context, id, useCachedIndex, retainImages));
  }

  private async readConversation(context: common.UIAbilityContext, id: string, useCachedIndex: boolean,
    retainImages: boolean): Promise<NativeConversation> {
    const path = context.filesDir + '/' + TRANSCRIPT_FILE;
    const directory = context.filesDir + '/' + HISTORY_DIRECTORY;
    let entry: SessionIndexEntry | undefined;
    if (useCachedIndex) {
      entry = committedIndexById.get(directory)?.get(id);
    }
    if (!entry) {
      const index = await readIndex(context, directory);
      if (index && useCachedIndex) {
        await cacheCommittedIndex(directory, index);
        entry = committedIndexById.get(directory)?.get(id);
      } else {
        entry = index?.sessions.find((row: SessionIndexEntry): boolean => row.metadata.id === id);
      }
    }
    if (!entry) throw new Error('Native conversation is missing from the index');
    const session = await readIndexedConversation(directory, entry);
    if (retainImages) await restoreLocalDocumentSizes(context, [session]);
    if (retainImages && session.archiveJson) {
      const retained = committedImages.get(path) ?? new Set<string>();
      for (const id of backupImageIds(session.archiveJson)) retained.add(id);
      committedImages.set(path, retained);
    }
    return session;
  }

  /**
   * 供搜索首屏预览使用的投机性短会话读取：仅当目标会话消息数 <= 8 且文件 <= 64 KiB 时才读取，避免大型会话阻塞正式搜索队列。
   */
  // An optional speculative read for the first search page. Never queue a large
  // attachment-heavy chat before the full search and never cache its body.
  loadSearchPreview(context: common.UIAbilityContext, id: string): Promise<NativeConversation | undefined> {
    const directory = context.filesDir + '/' + HISTORY_DIRECTORY;
    return queueStorageOperation<NativeConversation | undefined>(async (): Promise<NativeConversation | undefined> => {
      const entry = committedIndexById.get(directory)?.get(id);
      if (!entry || !await shortConversation(directory, entry)) return undefined;
      return readIndexedConversation(directory, entry);
    });
  }

  /**
   * 在合并导入前预检现有磁盘库的会话总数与快照总字节数是否未超出内存合并上限（`maxSessions` / `maxBytes`）。
   */
  // A small incoming archive can still force an unbounded merge of existing bodies.
  // Check the persisted size before materializing them. Propagate stat errors instead of
  // treating unavailable snapshots as free space or silently dropping them from the merge.
  mergeLoadFits(context: common.UIAbilityContext, maxSessions: number, maxBytes: number): Promise<boolean> {
    const directory = context.filesDir + '/' + HISTORY_DIRECTORY;
    return queueStorageOperation<boolean>(async (): Promise<boolean> => {
      const index = committedIndexes.get(directory) ?? await readIndex(context, directory, true);
      if (!index || index.sessions.length > maxSessions) return false;
      let total = 0;
      for (let i = 0; i < index.sessions.length; i += 16) {
        const batch = index.sessions.slice(i, i + 16);
        const stats = await Promise.all(batch.map((row: SessionIndexEntry): Promise<fileIo.Stat> =>
          fileIo.stat(directory + '/' + row.file)));
        for (const stat of stats) {
          if (!Number.isSafeInteger(stat.size) || stat.size < 0) throw new Error('Invalid native conversation size');
          total += stat.size;
        }
        if (total > maxBytes) return false;
      }
      return true;
    });
  }

  /** 获取当前已提交索引的轻量检索目录视图（若尚未建立内存索引缓存则返回 `undefined`）。 */
  searchCatalog(context: common.UIAbilityContext): NativeSearchCatalog | undefined {
    const directory = context.filesDir + '/' + HISTORY_DIRECTORY;
    const entries = committedIndexById.get(directory);
    const generation = catalogGenerations.get(directory);
    if (!entries || !generation) return undefined;
    return {
      generation, size: entries.size,
      digest: (id: string): string => entries.get(id)?.digest ?? '',
      matchingId: (id: string, digest: string): string | undefined => {
        const row = entries.get(id);
        return row && row.digest === digest ? row.metadata.id : undefined;
      },
      current: (): boolean => committedIndexById.get(directory) === entries,
    };
  }

  /** 查询指定会话 ID 在已提交磁盘索引中的 SHA-256 摘要（不存在时返回空字符串）。 */
  snapshotDigest(context: common.UIAbilityContext, id: string): string {
    return committedIndexById.get(context.filesDir + '/' + HISTORY_DIRECTORY)?.get(id)?.digest ?? '';
  }

  /** 查询给定内存会话对象最近一次落盘或从磁盘读取时绑定的 SHA-256 摘要。 */
  committedDigest(session: NativeConversation): string {
    return searchSnapshotDigests.get(session) ?? '';
  }

  /** 使指定会话 ID 列表关联的归档图片缓存失效（在会话删除或归档替换后调用）。 */
  forgetConversationImageCache(context: common.UIAbilityContext, ids: string[]): void {
    const path = `${context.filesDir}/${TRANSCRIPT_FILE}`;
    const cached = cachedSessionImages.get(path);
    for (const id of ids) cached?.delete(id);
  }

  /**
   * 持久化会话历史状态。
   * - 传入 `dirtySessionIds` 时执行增量检查点保存（仅重新序列化脏会话，若为空数组则仅更新 `activeId`）；
   * - 不传 `dirtySessionIds` 时执行全量检查点保存（处理增删、排序、深层就地修改及孤立备份图片回收）。
   */
  // Pass every modified session ID for a streaming-only checkpoint of an existing history.
  // Full saves also persist additions, deletions, and nested changes outside the active requests.
  async saveConversations(context: common.UIAbilityContext, state: NativeConversationState,
    dirtySessionIds?: string[], options?: NativeHistorySaveOptions): Promise<void> {
    const path = `${context.filesDir}/${TRANSCRIPT_FILE}`;
    const directory = `${context.filesDir}/${HISTORY_DIRECTORY}`;
    if (restoringDirectories.has(directory)) throw new Error('A native history restore is in progress');
    if (options && dirtySessionIds !== undefined) throw new Error('History updates require a full checkpoint');
    // A second switch may arrive before the first catalog rename. Both can refer
    // to the same row array. A content write, reload or failed sync invalidates it.
    const pending = pendingImageWrites.get(path) ?? new Set<Set<string>>();
    const onlySelections = dirtySessionIds?.length === 0 &&
      Array.from(pending).every((ids: Set<string>): boolean => selectionImageWrites.has(ids));
    const previousIndex = committedIndexes.get(directory);
    const selection = onlySelections ? captureSelection(state, previousIndex) : undefined;
    let effectiveDirty = dirtySessionIds;
    if (onlySelections && !selection && previousIndex &&
      previousIndex.sessions.length === state.sessions.length) {
      const drifted: string[] = [];
      let blocked = false;
      for (let i = 0; i < state.sessions.length; i++) {
        const session = state.sessions[i];
        const entry = previousIndex.sessions[i];
        if (session.unloaded || session.unreadable) continue;
        // 条数、标题或根消息变了，必须继续走增量拒绝，不能把清空后的正文写进去。
        if (!sameMetadata(entry.metadata, sessionMetadata(session))) {
          blocked = true;
          break;
        }
        const bound = searchSnapshotDigests.get(session);
        if (bound === entry.digest) {
          if (sessionDigest(JSON.stringify(session)) !== entry.digest) {
            throw new Error('Incremental native history omits a changed session');
          }
          continue;
        }
        if (recoveryMutatedSessions.has(session)) drifted.push(session.id);
        else blocked = true;
      }
      if (!blocked && drifted.length > 0) effectiveDirty = drifted;
    }
    const write = selection ?? captureHistory(state, effectiveDirty);
    write.options = options;
    const unopened = !!selection || write.sessions.some((session: SessionWrite): boolean => session.retainsSnapshot === true);
    const inventory = retainedImageIds(path, state);
    const retained = inventory.ids;
    if (selection) selectionImageWrites.add(retained);
    pending.add(retained);
    pendingImageWrites.set(path, pending);
    try {
      await queueStorageOperation<void>(async (): Promise<void> => {
        let previous = committedIndexes.get(directory);
        if (!previous) {
          previous = await readIndex(context, directory);
          if (previous) {
            await syncDirectory(directory);
          }
        }
        if (options && !options.checkCurrent()) throw new Error('History changed before save');
        const next = await commitHistory(context, directory, previous, write);
        await cacheCommittedIndex(directory, next);
        if (!previous) {
          await fileIo.unlink(path).catch(() => {});
        }
        const prior = committedImages.get(path);
        if ((write.incremental || unopened || !inventory.complete) && prior) {
          // Preserve known sidecars while any referenced snapshot remains outside this write.
          for (const id of prior) {
            retained.add(id);
          }
        }
        if (inventory.complete && options?.releasedImages && pending.size === 1) {
          for (const id of options.releasedImages) {
            retained.delete(id);
            await removeBackupImage(context, id).catch(() => {});
          }
        }
        committedImages.set(path, retained);
        if (prior && !unopened && inventory.complete) {
          for (const id of prior) {
            if (options?.releasedImages?.has(id)) continue;
            if (!retained.has(id) && !Array.from(pending).some((scheduled: Set<string>): boolean => scheduled.has(id))) {
              await removeBackupImage(context, id).catch(() => {});
            }
          }
        }
      }, write.selectionEntries);
    } finally {
      pending.delete(retained);
      if (pending.size === 0) {
        pendingImageWrites.delete(path);
      }
    }
  }
}
