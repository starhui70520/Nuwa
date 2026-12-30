/**
 * 模块职责：DeepSeek 官方导出格式 v3 与 Nuwa 扩展元数据无损兼容的历史对话备份导入、语义路径分支合并与流式 ZIP 导出引擎（`NativeChatBackup`）。
 * 调用链与依赖：
 * - 上游：由 `pages/NativeChat.ets`（备份导入/导出、历史归档图片预览/按需水合）与 `pages/HistoryMigration.ets`（官方导出包自动合并）调用；
 * - 下游：协同 `./NativeBackupZip`、`./NativeBackupFiles`、`./NativeBackupIndex`、`./NativeBackupOutput`、`./NativeArchiveMemory`、`./NativeChatAttachments`、`./NativeAvifPreview`、`./NativeChatSources`、`./NativeToolTimeline`、`./NativeReadLinks` 与 `./NativeDevicePerf`。
 * 核心约束：
 * 1. 无损往返（Round-trip Fidelity）：导入的会话在 `archiveJson` 中保留原始 `ArchiveOrigin`（超 `16 MiB` 或低配设备超 `2 MiB` 的巨型原件自动卸载至 `nuwa-history-images` 独立 blob 并以 SHA-256 摘要校验引用），再次导出时原样保留未知私有字段、片段位置与时间戳格式；
 * 2. 语义路径哈希去重与双分支保护：`mergeChatBackup` 对每条消息沿父链计算双 32 位混合哈希（`pathHash`）：若入站树是本地树的超集则原地升级并迁移本地编辑/压缩记忆（`carryOverLocalMetadata`）；若入站与本地各自拥有对方没有的新分支，则将本地标为 `N分支·`、入站新建 UUID 标为 `D分支·` 并存，绝不静默丢弃任一侧对话；
 * 3. 两阶段导入与空库直灌：内存合并受设备档位阈值（标准设备 16384 会话 / 64MiB 正文 / 8192 图片；低配设备 4096 会话 / 16MiB 正文 / 4096 图片）保护，超阈值大包在空库上通过 `restoreLargeToEmpty` 单遍流式直灌落盘，非空库抛出 `NATIVE_BACKUP_MERGE_TOO_LARGE`；
 * 4. 事务提交与孤儿防泄漏：`commitChatBackup` 在索引落盘失败时仅清理本次新增暂存 `blobId`；若遇到 `NativeHistoryPublishedError`（索引已可见但目录同步待定）则保留全部新老文件并标记 `pendingSync = true`。
 */
import { common } from '@kit.AbilityKit';
import { url, util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { remapArchiveMemory, validArchiveMemory, validArchiveMillis } from './NativeArchiveMemory';
import {
  copyNativeFixedMemories, NativeFixedMemory, readNativeFixedMemories, remapNativeFixedMemories,
} from './NativeFixedMemory';
import { existingNativeAvifPreview, writeNativeAvifPreview } from './NativeAvifPreview';
import {
  attachmentMime, attachmentPurpose, attachmentRasterMime, attachmentUploadImageMime, fileAttachmentRasterMime,
  isArchiveRasterPreviewMime, NativeAttachment, NativeChatAttachments, NativeDocumentTextReadResult,
  readNativeDocumentText, readNativeDocumentTextResult,
} from './NativeChatAttachments';
import { NativeChatCitation, NativeChatSource, nativeSearchResults, safeNativeSourceUrl } from './NativeChatSources';
import { nativeExternalProvider } from './NativeSearchTools';
import {
  copyCompactionSpans,
  copyMessage,
  NativeCompactionSpan,
  NativeConversation,
  NativeConversationMessage,
  NativeConversationState,
  NativeReplyEdit,
  readNativeReplyEdit,
  usableNativeReplyText,
  visibleMessages,
} from './NativeConversation';
import { NativeLocale } from './NativeLocation';
import { describeNativeReplyFailure, nativeRefusalText } from './NativeReplyNotice';
import {
  buildArchivedNativeTimeline, NativeArchiveTimelineFragment, NativeArchiveTimelineResult,
  NativeTimelinePage, NativeTimelinePattern, NativeToolStatus, NativeToolTimelineView,
} from './NativeToolTimeline';
import { NativeReadLink, validNativeReadLinks } from './NativeReadLinks';
import { NativePrefillBlock } from './NativeReplyPrefill';
import {
  backupPath, backupUtf8, backupZipChecksum, MAX_BACKUP_BYTES, MAX_BACKUP_ENTRY_BYTES, memoryBackupInput,
  NativeBackupZipEntry, NativeBackupZipInput, NativeBackupZipStreamEntry, NativeBackupZipWriter, probeBackupHeader,
  NativeBackupZipReader, openBackupZip, readBackupText, readBackupZipEntry, readBackupZipText, writeBackupJson, writeBackupZip,
} from './NativeBackupZip';
import {
  backupAvifPreviewPath, backupImageIds, backupImagePath, copyBackupFile, removeBackupImage, stageBackupBlob,
  stageBackupImageWithHeader, withBackupInput,
} from './NativeBackupFiles';
import { NativeHistoryPublishedError } from './NativeFileSystem';
import { readBackupIndex } from './NativeBackupIndex';
import { writeBackupOutput } from './NativeBackupOutput';
import { isHarmonyLowPerfDevice, yieldNativeTurn } from './NativeDevicePerf';

const MANIFEST = 'manifest.json';
const SESSION_INDEX = 'chat_session_index.json';
const USER = 'user.json';
const VERSION = 3;
const BACKUP_ORIGINAL_NOT_FOUND = 13900002;
/** 导出时会话处于未加载或损坏不可读状态的错误标识码。 */
export const NATIVE_BACKUP_UNREADABLE_CONVERSATION = 'NATIVE_BACKUP_UNREADABLE_CONVERSATION';
/** 备份包规模超过当前设备非空库内存合并上限的错误标识码。 */
export const NATIVE_BACKUP_MERGE_TOO_LARGE = 'NATIVE_BACKUP_MERGE_TOO_LARGE';
/** 流式导出期间活跃会话集发生并发变更或取消的中止标识码。 */
export const NATIVE_BACKUP_EXPORT_CHANGED = 'NATIVE_BACKUP_EXPORT_CHANGED';
/** 空库超大备份流式恢复的数据源回调签名。 */
export type NativeBackupFeed = (append: (session: NativeConversation) => Promise<void>,
  allocateBlobId?: () => string) => Promise<number>;
type LoadBackupSession = (id: string) => Promise<NativeConversation>;
const MAX_INLINE_IMAGE_BYTES = 16 * 1024 * 1024;
const MAX_PREVIEW_BYTES = 1024 * 1024;
const MAX_EMBEDDED_ARCHIVE_BYTES = 16 * 1024 * 1024;
const MAX_EMBEDDED_ARCHIVE_BYTES_LOW_PERF = 2 * 1024 * 1024;
const ARCHIVE_TEXT_READ_CHUNK = 256 * 1024;
const MAX_PORTABLE_SOURCES = 256;
const MAX_PORTABLE_CITATIONS = 4_096;
const SESSION_PATH_PATTERN = /^chat_sessions\/[^/]+\.json$/;
const ORIGINAL_OWNER_PATTERN = /^chat_sessions\/([^/]+)_files\/[^/]/;
const DAYS_IN_MONTH: number[] = [0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
const base64 = new util.Base64Helper();

interface ArchiveManifest {
  export_format_version: number;
}

interface ArchiveFile {
  id: string;
  file_name: string;
  file_size: number;
  token_usage?: number | null;
  inserted_at: string;
  export_path: string | null;
  is_image: boolean;
  nuwa_exclude_from_memory?: boolean;
  exclude_from_memory?: boolean;
  width?: number | null;
  height?: number | null;
}

interface ArchiveFragment {
  nuwa_search_provider?: string;
  type: string;
  content?: string;
  elapsed_secs?: number | null;
  files?: ArchiveFile[];
  queries?: string[];
  results?: ArchiveSearchResult[];
  status?: string;
  url?: string | null;
  title?: string | null;
  snippet?: string | null;
  site_name?: string | null;
  published_at?: string | null;
  pattern?: string;
  nuwa_harmony_responses_before?: number;
}

interface ArchiveSearchResult {
  url?: string;
  title?: string | null;
  snippet?: string;
  site_name?: string | null;
  site_icon?: string | null;
  published_at?: string | null;
  signature?: string;
  nuwa_harmony_binding?: string;
}

interface ArchiveSourceMetadata {
  version: number;
  sources: NativeChatSource[];
  citations: NativeChatCitation[];
}

interface ArchiveMessage {
  id: number;
  parent_id: number | null;
  role: string;
  status: string;
  thinking_enabled: boolean;
  search_enabled: boolean;
  accumulated_token_usage: number;
  inserted_at: string;
  fragments: ArchiveFragment[];
  nuwa_reply_edit?: NativeReplyEdit;
  nuwa_harmony_sources?: ArchiveSourceMetadata;
}

interface ArchiveSummary {
  id: string;
  title: string | null;
  pinned: boolean;
  pinned_at?: string | null;
  inserted_at: string;
  updated_at: string;
}

interface ArchiveSession extends ArchiveSummary {
  current_message_id: number;
  messages: ArchiveMessage[];
  nuwa_compactions?: NativeCompactionSpan[];
  nuwa_compactions_updated_at?: number;
  nuwa_fixed_memories?: NativeFixedMemory[];
  nuwa_fixed_memories_updated_at?: number;
  nuwa_auto_compact?: boolean;
}

interface ArchiveIndexEntry extends ArchiveSummary {
  message_count: number;
}

interface ArchiveOriginal {
  path: string;
  bytes?: string;
  blobId?: string;
  size?: number;
  crc?: number;
  mimeType?: string;
  softwareAvifPreview?: boolean;
}

interface ArchivePreviewInfo {
  mimeType: string;
  softwareAvifPreview?: boolean;
}

interface BackupOriginalSource {
  retained?: ArchiveOriginal;
  live?: NativeAttachment;
}

interface ArchiveOrigin {
  session: ArchiveSession;
  // Historical storage field. Includes image and document originals, indexed by their full archive path.
  images: ArchiveOriginal[];
  source?: ArchiveSourceReference;
}

interface ArchiveSourceReference {
  blobId: string;
  size: number;
  digest: string;
}

interface PreparedSession {
  session: NativeConversation;
  origin?: ArchiveOrigin;
  originalPaths: Map<string, string>;
  hasFiles: boolean;
  fragmentsModified: boolean;
  archiveSize: number;
}

/** 备份合并完成后的最新会话状态、新增/更新计数及目录待同步标记。 */
export interface NativeBackupMergeResult {
  history: NativeConversationState;
  importedCount: number;
  pendingSync?: boolean;
}

function invalidArchive(): never {
  throw new Error('历史备份中的会话或索引无效。');
}

function invalidTree(): never {
  throw new Error('历史备份中的对话分支无效。');
}

function invalidOriginals(): never {
  throw new Error('历史备份中的附件原件缺失或与记录不符。');
}

function filesPrefix(id: string): string {
  return 'chat_sessions/' + id + '_files/';
}

function sessionPath(id: string): string {
  return 'chat_sessions/' + id + '.json';
}

function validId(id: string): boolean {
  return typeof id === 'string' && !!id && id !== '.' && id !== '..' && id.normalize('NFC') === id &&
    !id.includes('/') && !id.includes('\\') && !id.includes('\0');
}

function count(value: number): boolean {
  return Number.isSafeInteger(value) && value >= 0;
}

function digit2(value: string, offset: number): number {
  const a = value.charCodeAt(offset) - 48;
  const b = value.charCodeAt(offset + 1) - 48;
  return (a | b) < 0 || a > 9 || b > 9 ? -1 : a * 10 + b;
}

function digit4(value: string, offset: number): number {
  const hi = digit2(value, offset);
  const lo = digit2(value, offset + 2);
  return hi < 0 || lo < 0 ? -1 : hi * 100 + lo;
}

/** 严格解析 ISO-8601 时间戳字符串（校验闰年每个月天数与时区偏移，返回安全毫秒整数）。 */
function parseArchiveTime(value: string): number | undefined {
  if (typeof value !== 'string') return undefined;
  const len = value.length;
  if (len < 20 || value.charCodeAt(4) !== 45 || value.charCodeAt(7) !== 45 ||
    value.charCodeAt(10) !== 84 || value.charCodeAt(13) !== 58 || value.charCodeAt(16) !== 58) {
    return undefined;
  }
  let tzOffsetMinutes = 0;
  let bodyEnd = len - 1;
  if (value.charCodeAt(len - 1) === 90) {
    // UTC 'Z'
  } else if (len >= 25 && (value.charCodeAt(len - 6) === 43 || value.charCodeAt(len - 6) === 45) &&
    value.charCodeAt(len - 3) === 58) {
    const sign = value.charCodeAt(len - 6) === 45 ? -1 : 1;
    const tzH = digit2(value, len - 5);
    const tzM = digit2(value, len - 2);
    if (tzH < 0 || tzH > 23 || tzM < 0 || tzM > 59) return undefined;
    tzOffsetMinutes = sign * (tzH * 60 + tzM);
    bodyEnd = len - 6;
  } else {
    return undefined;
  }
  let ms = 0;
  if (bodyEnd === 19) {
    // No fractional seconds.
  } else if (bodyEnd >= 21 && value.charCodeAt(19) === 46) {
    for (let i = 20; i < bodyEnd; i++) {
      const c = value.charCodeAt(i);
      if (c < 48 || c > 57) return undefined;
    }
    const fracLen = bodyEnd - 20;
    const d1 = value.charCodeAt(20) - 48;
    const d2 = fracLen > 1 ? value.charCodeAt(21) - 48 : 0;
    const d3 = fracLen > 2 ? value.charCodeAt(22) - 48 : 0;
    ms = d1 * 100 + d2 * 10 + d3;
  } else {
    return undefined;
  }
  const year = digit4(value, 0);
  const month = digit2(value, 5);
  const day = digit2(value, 8);
  const hour = digit2(value, 11);
  const minute = digit2(value, 14);
  const second = digit2(value, 17);
  if (year < 1970 || month < 1 || month > 12 || hour < 0 || hour > 23 ||
    minute < 0 || minute > 59 || second < 0 || second > 59) {
    return undefined;
  }
  let maxDay = DAYS_IN_MONTH[month];
  if (month === 2 && ((year % 4 === 0 && year % 100 !== 0) || year % 400 === 0)) {
    maxDay = 29;
  }
  if (day < 1 || day > maxDay) return undefined;
  const time = Date.UTC(year, month - 1, day, hour, minute, second, ms) - tzOffsetMinutes * 60_000;
  return count(time) && time <= 8_640_000_000_000_000 ? time : undefined;
}

function timestamp(value: string): number {
  return parseArchiveTime(value) ?? invalidArchive();
}

function archiveDate(time: number, previous?: string): string {
  return previous && timestamp(previous) === time ? previous : new Date(time).toISOString();
}

function validateSummary(summary: ArchiveSummary): void {
  if (!summary || !validId(summary.id) || (summary.title !== undefined && summary.title !== null && typeof summary.title !== 'string')) {
    invalidArchive();
  }
  timestamp(summary.inserted_at);
  timestamp(summary.updated_at);
}

function validateMessage(message: ArchiveMessage): void {
  if (!message || !count(message.id) || (message.parent_id !== null && !count(message.parent_id)) ||
    (message.role !== 'USER' && message.role !== 'ASSISTANT') || !Array.isArray(message.fragments)) {
    invalidArchive();
  }
  if (typeof message.thinking_enabled !== 'boolean') {
    message.thinking_enabled = false;
  }
  if (typeof message.search_enabled !== 'boolean') {
    message.search_enabled = false;
  }
  if (!count(message.accumulated_token_usage)) {
    message.accumulated_token_usage = 0;
  }
  if (typeof message.status !== 'string' || !message.status) {
    message.status = 'FINISHED';
  }
  timestamp(message.inserted_at);
}

function nativeStatus(status: string): string {
  switch (status) {
    case 'FINISHED':
    case 'CONTENT_FILTER': return 'done';
    case 'INCOMPLETE':
    case 'WIP': return 'stopped';
    case 'FAILED':
    case 'CONTEXT_LENGTH_EXCEEDED':
    case 'TIMEOUT': return 'error';
    default: return 'done';
  }
}

function archiveStatus(status: string | undefined, stopReason?: string): string {
  if (stopReason === 'refusal') return 'CONTENT_FILTER';
  switch (status) {
    case 'pending':
    case 'streaming': return 'WIP';
    case 'stopped': return 'INCOMPLETE';
    case 'error': return 'FAILED';
    default: return stopReason === 'max_tokens' ? 'INCOMPLETE' : 'FINISHED';
  }
}

function validArchiveFile(file: ArchiveFile): boolean {
  return !!file && typeof file.id === 'string' && !!file.id && typeof file.file_name === 'string' &&
    count(file.file_size) && typeof file.is_image === 'boolean' &&
    (file.export_path === null || typeof file.export_path === 'string') &&
    parseArchiveTime(file.inserted_at) !== undefined &&
    (file.token_usage == null || count(file.token_usage)) &&
    (file.width == null || count(file.width)) && (file.height == null || count(file.height));
}

function readableArchiveFragment(fragment: ArchiveFragment): boolean {
  if (!fragment || typeof fragment.type !== 'string') return false;
  switch (fragment.type) {
    case 'REQUEST':
    case 'RESPONSE':
    case 'TEMPLATE_RESPONSE':
      return typeof fragment.content === 'string';
    case 'THINK':
      return typeof fragment.content === 'string' &&
        (fragment.elapsed_secs == null || Number.isFinite(fragment.elapsed_secs));
    case 'FILE':
      return Array.isArray(fragment.files) && fragment.files.every(validArchiveFile);
    default:
      return true;
  }
}

function forEachArchiveFile(message: ArchiveMessage, visit: (file: ArchiveFile) => void): void {
  for (const fragment of message.fragments) {
    if (fragment.type !== 'FILE') continue;
    for (const file of fragment.files ?? []) {
      visit(file);
    }
  }
}

function originalKey(file: ArchiveFile): string {
  return JSON.stringify([file.id, file.file_name, file.file_size.toString(), file.is_image ? 'image' : 'document']);
}

function registerArchiveFiles(message: ArchiveMessage, sessionId: string, originalPaths: Map<string, string>): void {
  forEachArchiveFile(message, (file: ArchiveFile): void => {
    if (file.export_path === null) return;
    const path = backupPath(file.export_path);
    const key = originalKey(file);
    const prefix = filesPrefix(sessionId);
    if (!path.startsWith(prefix) || path.length === prefix.length || path.slice(prefix.length).includes('/') ||
      (originalPaths.has(path) && originalPaths.get(path) !== key)) {
      invalidOriginals();
    }
    file.export_path = path;
    originalPaths.set(path, key);
  });
}

function archiveOriginalPaths(session: ArchiveSession): Map<string, string> {
  const paths = new Map<string, string>();
  for (const message of session.messages) registerArchiveFiles(message, session.id, paths);
  return paths;
}

function archiveOriginalsById(origin: ArchiveOrigin, paths: Map<string, string>): Map<string, ArchiveOriginal> {
  const images = new Map<string, ArchiveOriginal>();
  for (const image of origin.images) {
    const id = paths.get(image.path);
    if (id && !images.has(id)) images.set(id, image);
  }
  return images;
}

let recentTemplateArchive = '';
const recentArchiveTemplates = new Map<string, string>();

function textFragments(message: ArchiveMessage, type: string): string {
  return message.fragments.filter((fragment: ArchiveFragment): boolean => fragment.type === type)
    .map((fragment: ArchiveFragment): string => fragment.content ?? '')
    .join(type === 'RESPONSE' || type === 'TEMPLATE_RESPONSE' ? '' : '\n');
}

/** 读取归档会话中指定消息附带的 `TEMPLATE_RESPONSE` 模板提示文本（带单会话最近解析缓存）。 */
export function nativeArchivedReplyTemplate(session: NativeConversation, messageId: string): string | undefined {
  if (!session.archiveJson) return undefined;
  if (recentTemplateArchive !== session.archiveJson) {
    recentTemplateArchive = session.archiveJson;
    recentArchiveTemplates.clear();
    try {
      const origin = JSON.parse(session.archiveJson) as ArchiveOrigin;
      for (const message of origin.session.messages) {
        if (message.fragments.some((fragment: ArchiveFragment): boolean => fragment.type === 'TEMPLATE_RESPONSE')) {
          recentArchiveTemplates.set(message.id.toString(), textFragments(message, 'TEMPLATE_RESPONSE'));
        }
      }
    } catch {
      recentArchiveTemplates.clear();
    }
  }
  return recentArchiveTemplates.get(messageId);
}

function importedTimeline(message: ArchiveMessage): NativeToolTimelineView | undefined {
  const fragments = message.fragments.map<NativeArchiveTimelineFragment>((fragment: ArchiveFragment): NativeArchiveTimelineFragment => ({
    type: fragment.type, content: fragment.content, elapsed_secs: fragment.elapsed_secs, status: fragment.status,
    queries: fragment.queries, url: fragment.url, title: fragment.title, pattern: fragment.pattern,
    results: Array.isArray(fragment.results) ? fragment.results.map<NativeArchiveTimelineResult>(
      (result: ArchiveSearchResult): NativeArchiveTimelineResult => ({
        url: result?.url, title: result?.title, signature: result?.signature,
      })) : undefined,
  }));
  const view = buildArchivedNativeTimeline(fragments, message.id.toString());
  return view.steps.length ? { steps: view.steps, answer: '', answerOffset: view.answerOffset,
    thinkingSeconds: view.thinkingSeconds } : undefined;
}

function importedReadLinks(message: ArchiveMessage, textLength: number): NativeReadLink[] | undefined {
  const links: NativeReadLink[] = [];
  let offset = 0;
  for (let index = 0; index < message.fragments.length; index++) {
    const fragment = message.fragments[index];
    if (fragment.type === 'RESPONSE') {
      offset += fragment.content?.length ?? 0;
    }
    if (fragment.type !== 'READ_LINK' || !Array.isArray(fragment.results)) continue;
    for (let resultIndex = 0; resultIndex < fragment.results.length; resultIndex++) {
      const result = fragment.results[resultIndex];
      if (typeof result?.signature !== 'string' || !result.signature.trim()) continue;
      links.push({
        id: `history-${message.id}-${index}-${resultIndex}`, url: safeNativeSourceUrl(result.url),
        title: typeof result.title === 'string' ? result.title.slice(0, 512) : null,
        signature: result.signature, offset, binding: result.nuwa_harmony_binding,
      });
    }
  }
  return links.length > 0 && validNativeReadLinks(links, textLength) ? links : undefined;
}

function importedPrefillBlocks(message: ArchiveMessage, refused: boolean): NativePrefillBlock[] | undefined {
  if (refused) return undefined;
  const blocks: NativePrefillBlock[] = [];
  for (const fragment of message.fragments) {
    if (fragment.type === 'RESPONSE' && typeof fragment.content === 'string') {
      blocks.push({ type: 'text', text: fragment.content });
    } else if (fragment.type === 'THINK' && typeof fragment.content === 'string') {
      blocks.push({ type: 'thinking', text: fragment.content });
    } else if (fragment.type === 'TOOL_SEARCH' || fragment.type === 'TOOL_FIND' ||
      (fragment.type === 'TOOL_OPEN' && !!safeNativeSourceUrl(fragment.url)) ||
      (fragment.type === 'READ_LINK' && Array.isArray(fragment.results) && fragment.results.some(
        (result: ArchiveSearchResult): boolean => !!safeNativeSourceUrl(result?.url) ||
          (typeof result?.signature === 'string' && !!result.signature.trim())))) {
      // Android turns these recognized fragments into non-text ReplyBlocks. Preserve
      // their boundary while omitting the historical tool payload from text prefill.
      blocks.push({ type: 'separator', text: '' });
    }
  }
  return blocks;
}

function sourceString(value: string | null | undefined, limit: number): string {
  return typeof value === 'string' ? value.trim().slice(0, limit) : '';
}

function sourceHost(address: string): string {
  return url.URL.parseURL(address).hostname.replace(/^www\./i, '');
}

function readSourceMetadata(value: ArchiveSourceMetadata | undefined, contentLength: number): ArchiveSourceMetadata | undefined {
  if (!value || value.version !== 1 || !Array.isArray(value.sources) || !Array.isArray(value.citations)) {
    return undefined;
  }
  const sources: NativeChatSource[] = [];
  const indexes = new Set<number>();
  const addresses = new Set<string>();
  for (const item of value.sources.slice(0, MAX_PORTABLE_SOURCES)) {
    const address = safeNativeSourceUrl(item?.url);
    if (!address || !count(item.index) || item.index === 0 || indexes.has(item.index) || addresses.has(address)) {
      continue;
    }
    indexes.add(item.index);
    addresses.add(address);
    sources.push({
      index: item.index,
      url: address,
      title: sourceString(item.title, 320) || address,
      siteName: sourceString(item.siteName, 120) || sourceHost(address),
      snippet: sourceString(item.snippet, 1_600) || null,
      publishedAt: sourceString(item.publishedAt, 120) || null,
      siteIcon: safeNativeSourceUrl(item.siteIcon) || null,
      searchResult: item.searchResult === true,
      searchOrder: item.searchOrder !== undefined && count(item.searchOrder) ? item.searchOrder : undefined,
    });
  }
  const citations = value.citations.slice(0, MAX_PORTABLE_CITATIONS)
    .filter((item: NativeChatCitation): boolean =>
      !!item && count(item.offset) && item.offset <= contentLength && indexes.has(item.sourceIndex))
    .map((item: NativeChatCitation): NativeChatCitation => ({ offset: item.offset, sourceIndex: item.sourceIndex }));
  return sources.length ? { version: 1, sources: sources, citations: citations } : undefined;
}

function addPortableSource(sources: NativeChatSource[], seen: Map<string, NativeChatSource>,
  item: ArchiveSearchResult, searchOrder?: number): void {
  const address = safeNativeSourceUrl(item?.url);
  if (!address) {
    return;
  }
  const host = sourceHost(address);
  const title = sourceString(item.title, 320) || address;
  const siteName = sourceString(item.site_name, 120) || host;
  const snippet = sourceString(item.snippet, 1_600) || null;
  const publishedAt = sourceString(item.published_at, 120) || null;
  const siteIcon = safeNativeSourceUrl(item.site_icon) || null;
  const cached = seen.get(address);
  if (cached) {
    if (cached.title === address) {
      cached.title = title;
    }
    if (cached.siteName === host) {
      cached.siteName = siteName;
    }
    cached.snippet = cached.snippet ?? snippet;
    cached.publishedAt = cached.publishedAt ?? publishedAt;
    cached.siteIcon = cached.siteIcon ?? siteIcon;
    cached.searchOrder = cached.searchOrder ?? searchOrder;
    cached.searchResult = cached.searchOrder !== undefined;
    return;
  }
  if (sources.length < MAX_PORTABLE_SOURCES) {
    const source: NativeChatSource = {
      index: sources.length + 1, url: address, title: title, siteName: siteName, snippet: snippet,
      publishedAt: publishedAt, siteIcon: siteIcon, searchResult: searchOrder !== undefined, searchOrder: searchOrder,
    };
    sources.push(source);
    seen.set(address, source);
  }
}

function portableSources(message: ArchiveMessage, contentLength: number): ArchiveSourceMetadata | undefined {
  const native = readSourceMetadata(message.nuwa_harmony_sources, contentLength);
  if (native) {
    return native;
  }
  const sources: NativeChatSource[] = [];
  const seen = new Map<string, NativeChatSource>();
  let searchOrder = 0;
  for (const fragment of message.fragments) {
    if (fragment.type === 'TOOL_SEARCH' && Array.isArray(fragment.results)) {
      for (const result of fragment.results) {
        addPortableSource(sources, seen, result, searchOrder);
        searchOrder += 1;
      }
    } else if (fragment.type === 'TOOL_OPEN' && fragment.status === 'FINISHED' && fragment.url) {
      addPortableSource(sources, seen, {
        url: fragment.url, title: fragment.title ?? '', snippet: fragment.snippet ?? '',
        site_name: fragment.site_name ?? null, site_icon: null, published_at: fragment.published_at ?? null,
      });
    }
  }
  return sources.length ? { version: 1, sources: sources, citations: [] } : undefined;
}

function portableSourceDate(value: string | null): string | null {
  const parsed = value ? Date.parse(value) : NaN;
  if (!Number.isFinite(parsed) || parsed < 0 || parsed > 253_402_300_799_999) {
    return null;
  }
  return new Date(parsed).toISOString();
}

function appendPortableSources(message: ArchiveMessage, item: NativeConversationMessage): void {
  // Keep native tool transcripts but rebuild external rows from the live, vetted source cards.
  message.fragments = message.fragments.filter((fragment: ArchiveFragment): boolean =>
    fragment.type !== 'TOOL_SEARCH' || (!item.searchProvider && fragment.nuwa_search_provider === undefined));
  const metadata: ArchiveSourceMetadata = { version: 1, sources: item.sources ?? [], citations: item.citations ?? [] };
  const validated = readSourceMetadata(metadata, item.content.length);
  message.nuwa_harmony_sources = validated;
  if (!validated || message.fragments.some((fragment: ArchiveFragment): boolean => fragment.type === 'TOOL_SEARCH')) {
    return;
  }
  const results = nativeSearchResults(validated.sources)
    .map((source: NativeChatSource): ArchiveSearchResult => ({
      url: source.url, title: source.title, snippet: source.snippet ?? '', site_name: source.siteName || null,
      site_icon: source.siteIcon, published_at: portableSourceDate(source.publishedAt),
    }));
  if (!results.length) {
    return;
  }
  // The v3 schema has source rows but no inline citation offsets.
  const fragment: ArchiveFragment = { type: 'TOOL_SEARCH', queries: [], results: results, status: 'FINISHED',
    nuwa_search_provider: nativeExternalProvider(item.searchProvider) };
  const responseIndex = message.fragments.findIndex((row: ArchiveFragment): boolean => row.type === 'RESPONSE');
  if (responseIndex < 0) {
    message.fragments.push(fragment);
  } else {
    message.fragments.splice(responseIndex, 0, fragment);
  }
}

function searchArchiveRow(source: NativeChatSource): ArchiveSearchResult {
  return {
    url: source.url, title: source.title, snippet: source.snippet ?? '',
    site_name: source.siteName || null, site_icon: source.siteIcon, published_at: portableSourceDate(source.publishedAt),
  };
}

function portableToolStatus(status?: NativeToolStatus): string {
  return status === 'done' ? 'FINISHED' : status === 'failed' ? 'FAILED' : 'WIP';
}

function exportTimeline(message: ArchiveMessage, item: NativeConversationMessage, view: NativeToolTimelineView): void {
  let written = 0;
  let firstThinking = true;
  const appendResponse = (end: number): void => {
    const next = Math.min(item.content.length, Math.max(written, end));
    if (next > written) {
      message.fragments.push({ type: 'RESPONSE', content: item.content.slice(written, next) });
      written = next;
    }
  };
  const sources = new Map<string, NativeChatSource>();
  (item.sources ?? []).forEach((source: NativeChatSource): void => { sources.set(source.url, source); });
  for (const step of view.steps) {
    if (step.type === 'text') {
      appendResponse((step.startOffset ?? written) + (step.text?.length ?? 0));
    } else if (step.type === 'thinking' && step.text) {
      message.fragments.push({ type: 'THINK', content: step.text,
        elapsed_secs: view.thinkingSeconds === undefined ? null : firstThinking ? view.thinkingSeconds : 0 });
      firstThinking = false;
    } else if (step.type === 'search') {
      const results: ArchiveSearchResult[] = [];
      for (const address of step.resultUrls ?? []) {
        const source = sources.get(address);
        if (source) results.push(searchArchiveRow(source));
      }
      message.fragments.push({
        type: 'TOOL_SEARCH', queries: step.queries ?? [], status: portableToolStatus(step.status), results,
      });
    } else if (step.type === 'open') {
      (step.pages ?? []).forEach((page: NativeTimelinePage): void => {
        const site = sources.get(page.url);
        message.fragments.push({
          type: 'TOOL_OPEN', url: page.url || null, title: page.title || null, status: portableToolStatus(page.status),
          snippet: site?.snippet ?? null, site_name: site?.siteName ?? null,
          published_at: portableSourceDate(site?.publishedAt ?? null),
        });
      });
    } else if (step.type === 'find') {
      (step.patterns ?? []).forEach((item: NativeTimelinePattern): void => {
        message.fragments.push({ type: 'TOOL_FIND', pattern: item.pattern, status: portableToolStatus(item.status) });
      });
    }
  }
  appendResponse(item.content.length);
}

function exportReadLinks(message: ArchiveMessage, item: NativeConversationMessage): void {
  const links = item.readLinks ?? [];
  if (!links.length || !validNativeReadLinks(links, item.content.length) ||
    message.fragments.some((fragment: ArchiveFragment): boolean => fragment.type === 'READ_LINK')) {
    return;
  }
  const output: ArchiveFragment[] = [];
  let index = 0;
  let position = 0;
  const writeLink = (link: NativeReadLink): void => {
    output.push({ type: 'READ_LINK', results: [{
      url: link.url || undefined, title: link.title, signature: link.signature, nuwa_harmony_binding: link.binding,
    }] });
  };
  for (const fragment of message.fragments) {
    if (fragment.type !== 'RESPONSE') {
      output.push(fragment);
      continue;
    }
    const text = fragment.content ?? '';
    let cursor = 0;
    while (index < links.length && links[index].offset <= position + text.length) {
      const end = Math.max(cursor, links[index].offset - position);
      if (end > cursor) output.push({ type: 'RESPONSE', content: text.slice(cursor, end) });
      writeLink(links[index++]);
      cursor = end;
    }
    if (cursor < text.length) output.push({ type: 'RESPONSE', content: text.slice(cursor) });
    position += text.length;
  }
  while (index < links.length) writeLink(links[index++]);
  message.fragments = output;
}

function original(session: NativeConversation): ArchiveOrigin | undefined {
  if (!session.archiveJson) return undefined;
  try {
    const candidate = JSON.parse(session.archiveJson) as ArchiveOrigin;
    // A legacy blob reference list can still protect local files from cleanup.
    // It cannot identify an archive, supply a message tree or authorize replacement.
    if (!candidate?.session || !validId(candidate.session.id) ||
      !Array.isArray(candidate.session.messages) || !Array.isArray(candidate.images)) return undefined;
    return candidate;
  } catch {
    return undefined;
  }
}

function archivePayloadDigest(origin: ArchiveOrigin): string {
  if (origin.source) return origin.source.digest;
  const digest = cryptoFramework.createMd('SHA256');
  digest.updateSync({ data: backupUtf8(JSON.stringify(origin.session)) });
  return base64.encodeToStringSync(digest.digestSync().data);
}

function retainedArchiveFragments(fragments: ArchiveFragment[]): ArchiveFragment[] {
  const retained: ArchiveFragment[] = [];
  let responses = 0;
  for (const fragment of fragments) {
    if (fragment.type === 'RESPONSE') responses++;
    else if (fragment.type === 'FILE') retained.push(fragment);
    else if (fragment.type === 'TEMPLATE_RESPONSE') {
      retained.push({ type: 'TEMPLATE_RESPONSE', content: fragment.content, nuwa_harmony_responses_before: responses });
    }
  }
  return retained;
}

/** 将超过内联阈值的巨型原始 `ArchiveSession` 流式落盘为 SHA-256 校验的独立文件，并在 `archiveJson` 中仅保留文件/模板骨架索引。 */
async function retainArchiveOrigin(origin: ArchiveOrigin, archiveSize: number, context: common.UIAbilityContext,
  staged: string[], allocateBlobId?: () => string): Promise<string> {
  const digest = cryptoFramework.createMd('SHA256');
  let size = 0;
  const blobId = await stageBackupBlob(context, archiveSize,
    (write: (chunk: Uint8Array) => Promise<void>): Promise<void> =>
      writeBackupJson(origin.session, async (chunk: Uint8Array): Promise<void> => {
        digest.updateSync({ data: chunk });
        size += chunk.byteLength;
        await write(chunk);
      }), allocateBlobId);
  staged.push(blobId);
  // Keep only the fragments needed for inline previews and merge when the full source is on disk.
  const metadata: ArchiveSession = {
    id: origin.session.id, title: origin.session.title, pinned: origin.session.pinned,
    inserted_at: origin.session.inserted_at, updated_at: origin.session.updated_at,
    current_message_id: origin.session.current_message_id,
    messages: origin.session.messages.map((message: ArchiveMessage): ArchiveMessage => {
      return {
        id: message.id, parent_id: message.parent_id, role: message.role, status: message.status,
        thinking_enabled: message.thinking_enabled, search_enabled: message.search_enabled,
        accumulated_token_usage: message.accumulated_token_usage, inserted_at: message.inserted_at,
        fragments: retainedArchiveFragments(message.fragments),
      };
    }),
  };
  const record: ArchiveOrigin = { session: metadata, images: origin.images,
    source: { blobId: blobId, size: size, digest: base64.encodeToStringSync(digest.digestSync().data) } };
  return JSON.stringify(record);
}

/** 加载会话对应的完整 `ArchiveOrigin`（若正文已卸载至独立 blob 文件则流式回读并校验文件长度与 SHA-256 摘要）。 */
async function loadArchiveOrigin(context: common.UIAbilityContext, session: NativeConversation): Promise<ArchiveOrigin | undefined> {
  const metadata = original(session);
  const source = metadata?.source;
  if (session.archiveJson && !metadata) return invalidArchive();
  if (!metadata || !source) return metadata;
  const path = backupImagePath(context, source.blobId);
  const digest = cryptoFramework.createMd('SHA256');
  return await withBackupInput<ArchiveOrigin>(path, async (input: NativeBackupZipInput): Promise<ArchiveOrigin> => {
    if (input.size !== source.size) return invalidArchive();
    const text = await readBackupText(input.size, async (write: (chunk: Uint8Array) => Promise<void>): Promise<void> => {
      for (let offset = 0; offset < input.size; offset += ARCHIVE_TEXT_READ_CHUNK) {
        const bytes = await input.read(offset, Math.min(input.size - offset, ARCHIVE_TEXT_READ_CHUNK));
        digest.updateSync({ data: bytes });
        await write(bytes);
      }
    });
    if (base64.encodeToStringSync(digest.digestSync().data) !== source.digest) return invalidArchive();
    const archived = JSON.parse(text) as ArchiveSession;
    if (archived?.id !== metadata.session.id) return invalidArchive();
    const images = archiveOriginalsById(metadata, archiveOriginalPaths(metadata.session));
    // Image aliases repaired by a later import live in the current metadata.
    if (images.size) {
      for (const message of archived.messages) {
        forEachArchiveFile(message, (file: ArchiveFile): void => {
          if (!file.export_path) file.export_path = images.get(originalKey(file))?.path ?? null;
        });
      }
    }
    return { session: archived, images: metadata.images };
  });
}

function retainedOriginal(session: NativeConversation, item: NativeAttachment): ArchiveOriginal | undefined {
  if (!session.archiveJson) {
    return undefined;
  }
  try {
    const archive = original(session);
    if (!archive || archive.images.length === 0) {
      return undefined;
    }
    for (const message of archive.session.messages) {
      for (const fragment of message.fragments) {
        if (fragment.type !== 'FILE') {
          continue;
        }
        for (const file of fragment.files ?? []) {
          if (file.is_image !== item.isImage || file.id !== (item.archiveId ?? item.id) ||
            file.file_name !== item.name || (file.file_size > 0 && file.file_size !== item.size) || !file.export_path) {
            continue;
          }
          const path = backupPath(file.export_path);
          const found = archive.images.find((image: ArchiveOriginal): boolean => image.path === path);
          if (found) {
            return found;
          }
        }
      }
    }
  } catch {
    return undefined;
  }
  return undefined;
}

/** 同步获取已导入历史图片附件的本地文件 `file://` URI、现成 AVIF PNG 预览 URI 或 `<= 1 MiB` 安全内联 DataURL。 */
export function importedAttachmentPreview(session: NativeConversation, item: NativeAttachment,
  context?: common.UIAbilityContext): string {
  if (!item.isImage) return '';
  const image = retainedOriginal(session, item);
  if (!image) {
    return '';
  }
  try {
    if (context && image.blobId && image.size !== undefined && image.size > 0) {
      const originalPath = backupImagePath(context, image.blobId);
      if (isArchiveRasterPreviewMime(image.mimeType ?? '')) {
        return fileUri.getUriFromPath(originalPath);
      }
      const preview = existingNativeAvifPreview(originalPath);
      if (preview) return fileUri.getUriFromPath(preview);
    }
    if (image.bytes && image.bytes.length <= Math.ceil(MAX_PREVIEW_BYTES / 3) * 4) {
      const bytes = base64.decodeSync(image.bytes);
      const mime = attachmentRasterMime(bytes);
      if (mime && bytes.length <= MAX_PREVIEW_BYTES) {
        return 'data:' + mime + ';base64,' + image.bytes;
      }
    }
  } catch {
    return '';
  }
  return '';
}

/** 获取已导入附件在 `nuwa-history-images` 中保留的本地物理原件路径（不存在时返回 `''`）。 */
export function importedAttachmentOriginalPath(context: common.UIAbilityContext, session: NativeConversation,
  item: NativeAttachment): string {
  const image = retainedOriginal(session, item);
  try {
    return image?.blobId ? backupImagePath(context, image.blobId) : '';
  } catch {
    return '';
  }
}

/** 获取已导入附件保留原件的 `file://` URI（供原图查看或分享使用）。 */
export function importedAttachmentOriginalUri(context: common.UIAbilityContext, session: NativeConversation,
  item: NativeAttachment): string {
  try {
    const path = importedAttachmentOriginalPath(context, session, item);
    return path ? fileUri.getUriFromPath(path) : '';
  } catch {
    return '';
  }
}

async function fileBackedPreviewInfo(path: string): Promise<ArchivePreviewInfo> {
  return withBackupInput<ArchivePreviewInfo>(path, async (file: NativeBackupZipInput): Promise<ArchivePreviewInfo> => {
    const header = await file.read(0, Math.min(file.size, 64 * 1024));
    const mimeType = await fileAttachmentRasterMime(path, header);
    const softwareAvifPreview = !mimeType && attachmentUploadImageMime(header) === 'image/avif';
    return { mimeType: mimeType, softwareAvifPreview: softwareAvifPreview || undefined };
  });
}

/** 异步解析已导入图片附件的可渲染预览 URI（当设备无硬件 AVIF 解码器时按需调用软件解码生成 `.avif-preview.png`）。 */
export async function resolveImportedAttachmentPreview(context: common.UIAbilityContext, session: NativeConversation,
  item: NativeAttachment): Promise<string> {
  if (!item.isImage) return '';
  const retained = retainedOriginal(session, item);
  if (!retained?.blobId || !retained.size) return '';
  try {
    const path = backupImagePath(context, retained.blobId);
    const info = await fileBackedPreviewInfo(path);
    if (info.mimeType) return fileUri.getUriFromPath(path);
    if (!info.softwareAvifPreview) return '';
    const preview = backupAvifPreviewPath(context, retained.blobId);
    return await writeNativeAvifPreview(path, preview) ? fileUri.getUriFromPath(preview) : '';
  } catch {
    return '';
  }
}

/** 将仅存在于备份归档（`local === false`）的历史附件按需校验 CRC32 并水合转存至活跃聊天附件目录（供追问重发或重上传）。 */
export async function hydrateImportedAttachment(context: common.UIAbilityContext, session: NativeConversation,
  item: NativeAttachment): Promise<NativeAttachment | null> {
  if (item.local) return null;
  const image = retainedOriginal(session, item);
  if (!image) return null;
  const store = async (input: NativeBackupZipInput, checksum?: number): Promise<NativeAttachment | null> => {
    if (image.size !== undefined && input.size !== image.size) {
      throw new Error('附件原件大小无效。');
    }
    if (input.size === 0) return null;
    // Upload detection is independent of the inline preview's stricter format and dimension checks.
    const mime = item.isImage ? attachmentUploadImageMime(await input.read(0, Math.min(input.size, 16))) :
      attachmentMime(item.name);
    return new NativeChatAttachments().storeOriginal(context, item, input, mime, checksum);
  };
  if (image.blobId) {
    return withBackupInput<NativeAttachment | null>(backupImagePath(context, image.blobId),
      (input: NativeBackupZipInput): Promise<NativeAttachment | null> => store(input, image.crc));
  }
  if (!image.bytes || image.bytes.length > Math.ceil(MAX_INLINE_IMAGE_BYTES / 3) * 4) return null;
  const bytes = base64.decodeSync(image.bytes);
  if (image.crc !== undefined && backupZipChecksum(bytes) !== image.crc) {
    throw new Error('附件原件校验失败。');
  }
  return store(memoryBackupInput(bytes));
}

/**
 * 计算历史归档保留文档原件的同步内容版本标识（基于 `blobId`/`crc`/内联字节 SHA-256 摘要），
 * 供进程级规则原文缓存区分同 ID 的不同会话或不同内容归档原件；无法确认可靠版本时返回空串。
 */
export function importedAttachmentContentVersion(session: NativeConversation, item: NativeAttachment): string {
  if (item.local) return '';
  const source = retainedOriginal(session, item);
  if (!source) return '';
  if (source.blobId) {
    return `blob:${source.blobId}:${source.size ?? item.size}:${source.crc ?? ''}:${source.path}`;
  }
  if (source.bytes !== undefined) {
    try {
      const md = cryptoFramework.createMd('SHA256');
      md.updateSync({ data: backupUtf8(source.bytes) });
      const digest = base64.encodeToStringSync(md.digestSync().data);
      return `inline:${source.path}:${source.size ?? item.size}:${source.crc ?? ''}:${digest}`;
    } catch {
      return '';
    }
  }
  return '';
}

/** Only compare original bytes, never a thumbnail, excerpt, filename, CRC or file timestamp.
 * The caller limits reads to same-size candidates in one already-filtered request. */
export async function nativeRequestAttachmentDigest(context: common.UIAbilityContext,
  session: NativeConversation, item: NativeAttachment, stopped: () => boolean): Promise<string> {
  if (!Number.isSafeInteger(item.size) || item.size <= 0 || stopped()) return '';
  try {
    const digest = async (input: NativeBackupZipInput): Promise<string> => {
      if (input.size !== item.size) return '';
      const md = cryptoFramework.createMd('SHA256');
      for (let offset = 0; offset < input.size; offset += ARCHIVE_TEXT_READ_CHUNK) {
        if (stopped()) return '';
        const length = Math.min(ARCHIVE_TEXT_READ_CHUNK, input.size - offset);
        const bytes = await input.read(offset, length);
        if (bytes.length !== length) return '';
        md.updateSync({ data: bytes });
      }
      return base64.encodeToStringSync(md.digestSync().data);
    };
    if (item.local) return await withBackupInput<string>(new NativeChatAttachments().originalPath(context, item), digest);
    const source = retainedOriginal(session, item);
    if (source?.blobId) return await withBackupInput<string>(backupImagePath(context, source.blobId), digest);
    if (source?.bytes && source.bytes.length <= Math.ceil(MAX_INLINE_IMAGE_BYTES / 3) * 4) {
      const bytes = base64.decodeSync(source.bytes);
      if (source.crc !== undefined && backupZipChecksum(bytes) !== source.crc) return '';
      return await digest(memoryBackupInput(bytes));
    }
  } catch {
    // A missing or unreadable original cannot prove a match. Keep normal preparation and fallback.
  }
  return '';
}

/** 结合磁盘 `stat` 校验归档原件的实时版本标识（文件被移除或修改时自动失效缓存）。 */
export async function importedAttachmentLiveVersion(context: common.UIAbilityContext, session: NativeConversation,
  item: NativeAttachment): Promise<string> {
  const base = importedAttachmentContentVersion(session, item);
  if (!base) return '';
  const source = retainedOriginal(session, item);
  if (!source?.blobId) return base;
  try {
    const stat = await fileIo.stat(backupImagePath(context, source.blobId));
    if (typeof stat.mtime === 'number' && Number.isFinite(stat.mtime)) {
      return `${base}:${stat.size}:${stat.mtime}`;
    }
    return base;
  } catch {
    return '';
  }
}

/** 从历史归档保留的文档原件中提取供上下文记忆压缩使用的纯文本并返回完整性标记。 */
export async function readImportedCompactionDocumentResult(context: common.UIAbilityContext, session: NativeConversation,
  item: NativeAttachment, maxChars: number = 6_000): Promise<NativeDocumentTextReadResult> {
  const empty: NativeDocumentTextReadResult = { text: null, complete: false };
  if (item.local || item.excludeFromMemory || item.isImage) return empty;
  const source = retainedOriginal(session, item);
  if (!source) return empty;
  const version = importedAttachmentContentVersion(session, item);
  try {
    if (source.blobId) {
      const result = await withBackupInput<NativeDocumentTextReadResult>(backupImagePath(context, source.blobId),
        async (input: NativeBackupZipInput): Promise<NativeDocumentTextReadResult> => {
          if (input.size !== source.size) return empty;
          return readNativeDocumentTextResult(input, item, maxChars);
        });
      if (version && result.text !== null) result.contentVersion = version;
      return result;
    }
    if (!source.bytes || source.bytes.length > Math.ceil(MAX_INLINE_IMAGE_BYTES / 3) * 4) return empty;
    const bytes = base64.decodeSync(source.bytes);
    if (source.crc !== undefined && backupZipChecksum(bytes) !== source.crc) return empty;
    const result = await readNativeDocumentTextResult(memoryBackupInput(bytes), item, maxChars);
    if (version && result.text !== null) result.contentVersion = version;
    return result;
  } catch {
    return empty;
  }
}

function nativeFiles(message: ArchiveMessage): NativeAttachment[] | undefined {
  const result: NativeAttachment[] = [];
  for (const fragment of message.fragments) {
    if (fragment.type !== 'FILE') {
      continue;
    }
    for (const file of fragment.files ?? []) {
      result.push({
        id: file.id,
        name: file.file_name,
        size: file.file_size,
        isImage: file.is_image,
        excludeFromMemory: file.nuwa_exclude_from_memory === true || file.exclude_from_memory === true,
        mimeType: attachmentMime(file.file_name),
        purpose: attachmentPurpose(file.file_name, file.is_image),
        createdAt: timestamp(file.inserted_at),
        serverId: null,
        local: false,
      });
    }
  }
  return result.length > 0 ? result : undefined;
}

function archiveTemplateIds(messages: ArchiveMessage[]): Set<string> {
  const ids = new Set<string>();
  for (const item of messages) {
    if (item.fragments.some((part: ArchiveFragment): boolean => part.type === 'TEMPLATE_RESPONSE')) {
      ids.add(item.id.toString());
    }
  }
  return ids;
}

/** 将单条 v3 `ArchiveSession` 校验并转换为客户端运行时 `NativeConversation`（校验消息父子角色交替树拓扑、还原引用源/工具时间轴/网页阅读记录与压缩记忆）。 */
function nativeSession(source: ArchiveSession, archiveSize: number): PreparedSession {
  validateSummary(source);
  if (!Array.isArray(source.messages)) {
    return invalidArchive();
  }
  if (!count(source.current_message_id)) {
    source.current_message_id = source.messages.length > 0
      ? source.messages[source.messages.length - 1].id : 0;
  }
  const byId = new Map<string, NativeConversationMessage>();
  const originalPaths = new Map<string, string>();
  let hasFiles = false;
  let fragmentsModified = false;
  let alreadySorted = true;
  for (let i = 0; i < source.messages.length; i++) {
    validateMessage(source.messages[i]);
    if (i > 0 && source.messages[i - 1].id > source.messages[i].id) {
      alreadySorted = false;
    }
  }
  const ordered = alreadySorted ? source.messages :
    source.messages.slice().sort((left: ArchiveMessage, right: ArchiveMessage): number => left.id - right.id);
  const messages: NativeConversationMessage[] = [];
  for (const raw of ordered) {
    // A malformed content fragment must not hide otherwise usable messages in this session.
    const prevFragCount = raw.fragments.length;
    const filteredFrags = raw.fragments.filter(readableArchiveFragment);
    if (filteredFrags.length !== prevFragCount) {
      raw.fragments = filteredFrags;
      fragmentsModified = true;
    }
    forEachArchiveFile(raw, (): void => { hasFiles = true; });
    registerArchiveFiles(raw, source.id, originalPaths);
    const id = raw.id.toString();
    const parentId = raw.parent_id === null ? null : raw.parent_id.toString();
    const parent = parentId === null ? undefined : byId.get(parentId);
    const role = raw.role === 'USER' ? 'user' : 'assistant';
    if (byId.has(id) || (parentId !== null && (!parent || parent.role === role))) {
      return invalidTree();
    }
    const refused = role === 'assistant' && raw.status === 'CONTENT_FILTER';
    const body = refused ? '' : textFragments(raw, role === 'user' ? 'REQUEST' : 'RESPONSE');
    const sources = role === 'assistant' ? portableSources(raw, body.length) : undefined;
    const message: NativeConversationMessage = {
      id: id,
      parentId: parentId,
      role: role,
      content: body,
      reasoning: refused ? '' : textFragments(raw, 'THINK'),
      createdAt: timestamp(raw.inserted_at),
      status: role === 'user' ? undefined : nativeStatus(raw.status),
      replyEdit: role === 'assistant' && parent && raw.status === 'FINISHED' && body.trim() ?
        readNativeReplyEdit(raw.nuwa_reply_edit) : undefined,
      archiveStructuredReply: role === 'assistant' && (raw.status !== 'FINISHED' ||
        raw.fragments.some((part: ArchiveFragment): boolean => part.type !== 'RESPONSE' && part.type !== 'THINK')) ?
        true : undefined,
      stopReason: refused ? 'refusal' : undefined,
      thinking: role === 'assistant' ? raw.thinking_enabled : undefined,
      search: role === 'assistant' ? raw.search_enabled : undefined,
      searchProvider: sources?.sources.length ? nativeExternalProvider(raw.fragments.find((row: ArchiveFragment): boolean =>
        row.type === 'TOOL_SEARCH' && !!nativeExternalProvider(row.nuwa_search_provider))?.nuwa_search_provider) : undefined,
      sources: sources?.sources,
      citations: sources?.citations,
      toolTimeline: role === 'assistant' && !refused ? importedTimeline(raw) : undefined,
      readLinks: role === 'assistant' && !refused ? importedReadLinks(raw, body.length) : undefined,
      prefillBlocks: role === 'assistant' ? importedPrefillBlocks(raw, refused) : undefined,
      files: nativeFiles(raw),
    };
    // Character sessions begin with a standalone assistant greeting.
    if (!parent && role === 'assistant' && (messages.length > 0 || !usableNativeReplyText(message))) {
      return invalidTree();
    }
    if (parent) {
      parent.selectedChildId = id;
    }
    byId.set(id, message);
    messages.push(message);
  }
  let root: string | null = null;
  if (messages.length > 0) {
    let current = byId.get(source.current_message_id.toString()) ?? messages[messages.length - 1];
    if (!current) {
      return invalidTree();
    }
    current.selectedChildId = undefined;
    while (current.parentId !== null) {
      const parent = byId.get(current.parentId);
      if (!parent) {
        return invalidTree();
      }
      parent.selectedChildId = current.id;
      current = parent;
    }
    root = current.id;
  }
  const importedCompactions = source.nuwa_compactions?.length ?
    validArchiveMemory(source.nuwa_compactions, messages, archiveTemplateIds(ordered)) : undefined;
  const fixed = readNativeFixedMemories(source.nuwa_fixed_memories, messages, importedCompactions);
  const createdAt = timestamp(source.inserted_at);
  const updatedAt = timestamp(source.updated_at);
  const parsedPinnedAt = typeof source.pinned_at === 'string' ? parseArchiveTime(source.pinned_at) : undefined;
  const pinnedAt = parsedPinnedAt !== undefined ? parsedPinnedAt : (source.pinned === true ? updatedAt : undefined);
  const session: NativeConversation = {
    id: source.id,
    title: source.title ?? '',
    createdAt: createdAt,
    updatedAt: updatedAt,
    pinnedAt: pinnedAt,
    rootMessageId: root,
    messages: messages,
    compactions: importedCompactions,
    fixedMemories: fixed,
    fixedMemoriesUpdatedAt: fixed && validArchiveMillis(source.nuwa_fixed_memories_updated_at) ?
      source.nuwa_fixed_memories_updated_at : undefined,
    compactionsUpdatedAt: importedCompactions && validArchiveMillis(source.nuwa_compactions_updated_at) ?
      source.nuwa_compactions_updated_at : undefined,
    autoCompact: typeof source.nuwa_auto_compact === 'boolean' ? source.nuwa_auto_compact : undefined,
  };
  return {
    session: session, origin: { session: source, images: [] }, originalPaths: originalPaths,
    hasFiles: hasFiles, fragmentsModified: fragmentsModified, archiveSize: archiveSize,
  };
}

// ZIP verification has established the byte count. Update both representations
// together so re-export can still match the retained original by its full key.
function restoreDocumentSizes(origin: ArchiveOrigin, session: NativeConversation): void {
  const sizes = new Map<string, number>();
  for (const entry of origin.images) {
    if (entry.size && entry.size > 0) sizes.set(entry.path, entry.size);
  }
  const recovered = new Map<string, number>();
  for (const message of origin.session.messages) {
    forEachArchiveFile(message, (file: ArchiveFile): void => {
      if (file.is_image || file.file_size !== 0 || !file.export_path) return;
      const size = sizes.get(file.export_path);
      if (!size) return;
      recovered.set(originalKey(file), size);
      file.file_size = size;
    });
  }
  if (!recovered.size) return;
  for (const message of session.messages) {
    for (const item of message.files ?? []) {
      if (!item.isImage && !item.size) item.size = recovered.get(localOriginalKey(item)) ?? 0;
    }
  }
}

function addOriginalAlias(origin: ArchiveOrigin, image: ArchiveOriginal, path: string): void {
  origin.images.push({ path: path, blobId: image.blobId, bytes: image.bytes, size: image.size,
    crc: image.crc, mimeType: image.mimeType, softwareAvifPreview: image.softwareAvifPreview });
}

function restoreArchiveOriginals(origin: ArchiveOrigin, originalPaths: Map<string, string>, images: Map<string, ArchiveOriginal>): boolean {
  const localImages = archiveOriginalsById(origin, originalPaths);
  const retainedPaths = new Set(origin.images.map((image: ArchiveOriginal): string => image.path));
  const availablePaths = new Map<string, string>();
  const declared = new Map<string, string>();
  const actualSize = new Map<string, number>();
  for (const entry of origin.images) {
    if (entry.size !== undefined) actualSize.set(entry.path, entry.size);
  }
  let restored = false;
  originalPaths.forEach((id: string, path: string): void => {
    if (retainedPaths.has(path)) {
      availablePaths.set(id, path);
      return;
    }
    const image = localImages.get(id) ?? images.get(id);
    if (!image) return;
    addOriginalAlias(origin, image, path);
    availablePaths.set(id, path);
    restored = true;
  });
  for (const message of origin.session.messages) {
    forEachArchiveFile(message, (file: ArchiveFile): void => {
      const key = originalKey(file);
      if (file.export_path) {
        const size = actualSize.get(file.export_path);
        if ((size !== undefined && (!size || (file.file_size > 0 && file.file_size !== size))) ||
          (declared.has(key) && declared.get(key) !== file.export_path)) return invalidOriginals();
        declared.set(key, file.export_path);
        return;
      }
      let path = availablePaths.get(key);
      if (!path) {
        const image = images.get(key);
        if (!image) return;
        const base = filesPrefix(origin.session.id) + safeFileName(file.id) + '_' + safeFileName(file.file_name);
        path = backupPath(base);
        let suffix = 1;
        while (originalPaths.has(path)) {
          path = backupPath(base + '_' + suffix++);
        }
        originalPaths.set(path, key);
        availablePaths.set(key, path);
        addOriginalAlias(origin, image, path);
      }
      file.export_path = path;
      restored = true;
    });
  }
  return restored;
}

/** 从内存 `Uint8Array`（上限 64MiB）解码历史备份包为会话数组。 */
export async function decodeChatBackup(bytes: Uint8Array): Promise<NativeConversation[]> {
  return readChatBackup(memoryBackupInput(bytes), undefined, MAX_BACKUP_BYTES);
}

/** 归一化 ZIP 条目路径：过滤 macOS `__MACOSX`/`.DS_Store`/`._*` 杂质并剥离用户二次打包产生的单层外包目录。 */
function normalizeArchiveEntryPath(rawPath: string): string | null {
  if (!rawPath || rawPath.endsWith('/')) return null;
  if (rawPath.startsWith('__MACOSX/') || rawPath === '.DS_Store' || rawPath.endsWith('/.DS_Store')) {
    return null;
  }
  const lastSlash = rawPath.lastIndexOf('/');
  const baseName = lastSlash >= 0 ? rawPath.slice(lastSlash + 1) : rawPath;
  if (baseName.startsWith('._')) {
    return null;
  }
  if (rawPath === MANIFEST || rawPath === SESSION_INDEX || rawPath === USER ||
    rawPath === 'yejian_meta.json' || rawPath.startsWith('yejian/') || rawPath.startsWith('chat_sessions/')) {
    return rawPath;
  }
  // Support single top-level wrapper folder produced by OS/user re-zipping (e.g. "export_dir/manifest.json").
  const firstSlash = rawPath.indexOf('/');
  if (firstSlash > 0) {
    const inner = rawPath.slice(firstSlash + 1);
    if (inner === MANIFEST || inner === SESSION_INDEX || inner === USER ||
      inner === 'yejian_meta.json' || inner.startsWith('yejian/') || inner.startsWith('chat_sessions/')) {
      return inner;
    }
  }
  return rawPath;
}

interface DirectJsonSessionsWrapper extends ArchiveSession {
  sessions?: ArchiveSession[];
}

function stripUtf8Bom(text: string): string {
  return text.length > 0 && text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
}

async function readAllBackupUtf8(input: NativeBackupZipInput): Promise<string> {
  if (!Number.isSafeInteger(input.size) || input.size <= 0) {
    return '';
  }
  if (input.size > MAX_BACKUP_ENTRY_BYTES) {
    throw new Error('备份 JSON 文件体积超过 64 MB 的读取上限，请改用标准 ZIP 导出包。');
  }
  const text = await readBackupText(input.size, async (write: (chunk: Uint8Array) => Promise<void>): Promise<void> => {
    for (let offset = 0; offset < input.size; offset += ARCHIVE_TEXT_READ_CHUNK) {
      const len = Math.min(ARCHIVE_TEXT_READ_CHUNK, input.size - offset);
      const chunk = await input.read(offset, len);
      if (chunk.length !== len) return invalidArchive();
      await write(chunk);
    }
  });
  return stripUtf8Bom(text);
}

async function readDirectJsonChatBackup(input: NativeBackupZipInput,
  onVerified?: () => Promise<void>,
  onProgress?: (sessions: number, images: number) => void): Promise<NativeConversation[]> {
  if (isHarmonyLowPerfDevice() && input.size > backupMergeByteLimit()) {
    throw new Error('本机单次 JSON 导入上限为 16 MB，请改用标准 ZIP 备份。');
  }
  const rawText = (await readAllBackupUtf8(input)).trim();
  if (!rawText) {
    throw new Error('未在该 JSON / .nuwa 文件中找到可识别的对话记录。');
  }
  const parsedList: ArchiveSession[] = [];
  try {
    if (rawText.startsWith('[')) {
      const arr = JSON.parse(rawText) as ArchiveSession[];
      if (Array.isArray(arr)) {
        for (let i = 0; i < arr.length; i++) {
          if (arr[i] && validId(arr[i].id) && Array.isArray(arr[i].messages)) {
            parsedList.push(arr[i]);
          }
        }
      }
    } else {
      const obj = JSON.parse(rawText) as DirectJsonSessionsWrapper;
      if (Array.isArray(obj.sessions)) {
        for (let i = 0; i < obj.sessions.length; i++) {
          const item = obj.sessions[i];
          if (item && validId(item.id) && Array.isArray(item.messages)) {
            parsedList.push(item);
          }
        }
      } else {
        const single = obj;
        if (single && validId(single.id) && Array.isArray(single.messages)) {
          parsedList.push(single);
        }
      }
    }
  } catch {
    throw new Error('所选 JSON / .nuwa 备份文件格式不完整或无法解析。导出包本身可重复使用，请重新下载完整文件或使用「一键迁移」。');
  }
  if (parsedList.length === 0) {
    throw new Error('未在该 JSON / .nuwa 文件中找到可识别的 DeepSeek 或 Nuwa 对话记录（若为接口报错 JSON，请重新导出或使用「一键迁移」）。');
  }
  if (parsedList.length > backupMergeSessionLimit()) {
    throw new Error('单个 JSON 中的对话过多，请改用标准 ZIP 备份。');
  }
  await onVerified?.();
  const out: NativeConversation[] = [];
  const seen = new Set<string>();
  for (let i = 0; i < parsedList.length; i++) {
    const item = parsedList[i];
    if (seen.has(item.id)) continue;
    let prepared: PreparedSession;
    try {
      prepared = nativeSession(item, rawText.length);
    } catch {
      // Skip malformed session without swallowing cancellation or a failed callback.
      continue;
    }
    seen.add(item.id);
    out.push(prepared.session);
    onProgress?.(out.length, 0);
  }
  if (out.length === 0) {
    throw new Error('未在该 JSON / .nuwa 文件中找到可识别的 DeepSeek 或 Nuwa 对话记录。');
  }
  return out;
}

/** 返回当前设备档位允许单次内存合并的最大会话数（低配设备 4096，标准设备 16384）。 */
export function backupMergeSessionLimit(): number {
  return isHarmonyLowPerfDevice() ? 4096 : 16_384;
}

/** 返回当前设备档位允许单次内存合并的最大会话 JSON 累计字节数（低配设备 16MiB，标准设备 64MiB）。 */
export function backupMergeByteLimit(): number {
  return isHarmonyLowPerfDevice() ? MAX_BACKUP_BYTES / 4 : MAX_BACKUP_BYTES;
}

/**
 * 备份 ZIP 目录预扫描规划器：校验单一根目录前缀、统计会话与附件规模是否超出内存合并阈值，并将 `manifest.json`、索引及附件原件调度在会话正文之前优先处理。
 */
class BackupPlan {
  sessions: number = 0;
  images: number = 0;
  private bodyBytes: number = 0;
  private metadataChars: number = 0;
  private root?: string;
  private readonly low: boolean = isHarmonyLowPerfDevice();

  inspect(name: string, size: number): boolean {
    const path = normalizeArchiveEntryPath(name);
    if (!path) return false;
    const session = SESSION_PATH_PATTERN.test(path);
    const image = ORIGINAL_OWNER_PATTERN.test(path);
    if (!session && !image && path !== MANIFEST && path !== SESSION_INDEX) return false;
    const root = name.slice(0, name.length - path.length);
    if (this.root !== undefined && this.root !== root) return invalidArchive();
    this.root = root;
    if ((session || image) && size > MAX_BACKUP_ENTRY_BYTES) {
      throw new Error('单个备份条目超过 64 MB 的内存读取上限。');
    }
    if (session) {
      if (this.low && size > backupMergeByteLimit()) {
        throw new Error('本机无法一次处理超过 16 MB 的单个会话。请在内存更大的设备上导入。');
      }
      this.sessions++;
      this.bodyBytes += size;
    } else if (image) {
      this.images++;
      if (this.images > (this.low ? 16_384 : 65_536)) throw new Error('备份中的附件数量超过本机的单次导入上限。');
    }
    // Stage originals and validate metadata before the first body, even when
    // the producer put chat_session_index.json and the images last.
    return !session;
  }

  accountMetadata(session: NativeConversation): void {
    // The storage index owns a summary for every row even when its body is
    // offloaded. Keep pathological titles from consuming the entire heap.
    this.metadataChars += session.id.length + session.title.length;
    if (this.metadataChars > (this.low ? MAX_BACKUP_BYTES / 2 : MAX_BACKUP_BYTES)) {
      throw new Error('会话标题和标识总量超过本机目录容量，请分批导入。');
    }
  }

  large(): boolean {
    return this.sessions > backupMergeSessionLimit() ||
      this.bodyBytes > backupMergeByteLimit() ||
      this.images > (this.low ? 4096 : 8192);
  }
}

async function readStagedOriginal(context: common.UIAbilityContext, entry: NativeBackupZipStreamEntry,
  path: string, staged: string[], allocateBlobId?: () => string): Promise<ArchiveOriginal> {
  const image = await stageBackupImageWithHeader(context, entry, 64 * 1024, allocateBlobId);
  staged.push(image.id);
  const imgPath = backupImagePath(context, image.id);
  const mimeType = await fileAttachmentRasterMime(imgPath, image.header);
  const softwareAvifPreview = !mimeType && attachmentUploadImageMime(image.header) === 'image/avif';
  return { path: path, blobId: image.id, size: entry.size, crc: entry.crc,
    mimeType: mimeType, softwareAvifPreview: softwareAvifPreview || undefined };
}

/** 空库大备份单遍流式恢复器：边解压暂存原件与校验会话索引计数，边逐条转换会话回调 `append` 落盘，不在内存中积压历史会话数组。 */
async function streamChatBackup(context: common.UIAbilityContext, reader: NativeBackupZipReader, plan: BackupPlan,
  staged: string[], append: (session: NativeConversation) => Promise<void>, allocateBlobId?: () => string,
  onProgress?: (sessions: number, images: number) => void): Promise<number> {
  const originals = new Map<string, ArchiveOriginal>();
  const embeddedLimit = isHarmonyLowPerfDevice() ? MAX_EMBEDDED_ARCHIVE_BYTES_LOW_PERF : MAX_EMBEDDED_ARCHIVE_BYTES;
  let counts: Map<string, number> | undefined;
  let total = 0;
  let images = 0;
  let lastProgress = 0;
  const report = (): void => {
    if (onProgress && Date.now() - lastProgress >= 100) {
      lastProgress = Date.now();
      onProgress(total, images);
    }
  };
  await reader.read(async (entry: NativeBackupZipStreamEntry): Promise<void> => {
    const path = normalizeArchiveEntryPath(entry.name);
    if (!path) return;
    if (path === MANIFEST) {
      const header = JSON.parse(await readBackupZipText(entry, 256 * 1024)) as ArchiveManifest;
      if (header?.export_format_version !== VERSION) {
        throw new Error('暂不支持此备份版本，请选择第 3 版历史备份。');
      }
    } else if (path === SESSION_INDEX) {
      counts = await readBackupIndex(entry, plan.sessions);
    } else if (ORIGINAL_OWNER_PATTERN.test(path)) {
      originals.set(path, await readStagedOriginal(context, entry, path, staged, allocateBlobId));
      images++;
      report();
    } else if (SESSION_PATH_PATTERN.test(path)) {
      const raw = await readBackupZipText(entry);
      const source = JSON.parse(raw) as ArchiveSession;
      if (!source || !validId(source.id) || sessionPath(source.id) !== path ||
        !Array.isArray(source.messages) || (counts && counts.get(source.id) !== source.messages.length)) {
        return invalidArchive();
      }
      counts?.delete(source.id);
      const prepared = nativeSession(source, entry.size);
      plan.accountMetadata(prepared.session);
      const origin = prepared.origin;
      if (!origin || prepared.fragmentsModified) return invalidArchive();
      if (prepared.hasFiles) {
        const imagesById = new Map<string, ArchiveOriginal>();
        prepared.originalPaths.forEach((id: string, path: string): void => {
          const image = originals.get(path);
          if (!image) return invalidOriginals();
          origin.images.push(image);
          imagesById.set(id, image);
          originals.delete(path);
        });
        restoreArchiveOriginals(origin, prepared.originalPaths, imagesById);
        restoreDocumentSizes(origin, prepared.session);
      }
      prepared.session.archiveJson = entry.size > embeddedLimit ?
        await retainArchiveOrigin(origin, entry.size, context, staged, allocateBlobId) :
        (prepared.hasFiles ? JSON.stringify(origin) : '{"session":' + raw + ',"images":[]}');
      await append(prepared.session);
      total++;
      report();
    }
  });
  if (!total || total !== plan.sessions || counts?.size) return invalidArchive();
  if (images !== plan.images || originals.size) return invalidOriginals();
  onProgress?.(total, images);
  return total;
}

/** 读取并校验中小型 ZIP 或裸 JSON/`.nuwa` 备份源为内存 `NativeConversation[]` 列表。 */
async function readChatBackup(input: NativeBackupZipInput, context?: common.UIAbilityContext,
  limit?: number, onVerified?: () => Promise<void>,
  onProgress?: (sessions: number, images: number) => void, staged: string[] = []): Promise<NativeConversation[]> {
  const headerProbe = await probeBackupHeader(input);
  if (headerProbe.kind === 'json') {
    return readDirectJsonChatBackup(input, onVerified, onProgress);
  }
  const plan = new BackupPlan();
  const reader = await openBackupZip(input, limit,
    (name: string, size: number): boolean => plan.inspect(name, size), headerProbe);
  if (plan.large()) throw new Error(NATIVE_BACKUP_MERGE_TOO_LARGE);
  const sessions: PreparedSession[] = [];
  const ids = new Set<string>();
  const loadedImagesByPath = new Map<string, ArchiveOriginal>();
  const embeddedArchiveLimit = isHarmonyLowPerfDevice() ?
    MAX_EMBEDDED_ARCHIVE_BYTES_LOW_PERF : MAX_EMBEDDED_ARCHIVE_BYTES;
  let inlineBytes = 0;
  let manifest = false;
  let verifiedFired = false;
  let sessionEntryAttempts = 0;
  let recoveredCounts: Map<string, number> | undefined;
  let lastProgressAt = 0;
  const emitProgress = (force: boolean = false): void => {
    if (!onProgress) return;
    const now = Date.now();
    if (force || now - lastProgressAt >= 100) {
      lastProgressAt = now;
      onProgress(sessions.length, loadedImagesByPath.size);
    }
  };
  await reader.read(async (entry: NativeBackupZipStreamEntry): Promise<void> => {
    const path = normalizeArchiveEntryPath(entry.name);
    if (path === null) {
      return;
    }
    if (path === MANIFEST) {
      const header = JSON.parse(await readBackupZipText(entry, 256 * 1024)) as ArchiveManifest;
      if (header?.export_format_version !== VERSION) {
        throw new Error('暂不支持此备份版本，请选择第 3 版历史备份。');
      }
      manifest = true;
      if (!verifiedFired) {
        verifiedFired = true;
        await onVerified?.();
      }
      return;
    }
    if (path === SESSION_INDEX && !reader.complete) {
      recoveredCounts = await readBackupIndex(entry, plan.sessions);
      return;
    }
    if (path === USER || path === 'yejian_meta.json' || path.startsWith('yejian/') || path === SESSION_INDEX) {
      return;
    }
    if (SESSION_PATH_PATTERN.test(path)) {
      sessionEntryAttempts++;
      const rawText = await readBackupZipText(entry);
      let prepared: PreparedSession;
      try {
        const source = JSON.parse(rawText) as ArchiveSession;
        if (!source || !validId(source.id) || sessionPath(source.id) !== path || ids.has(source.id)) return;
        prepared = nativeSession(source, entry.size);
      } catch {
        // Legacy small imports allow isolated malformed JSON. Never catch
        // stream verification, staging I/O or callback failures here.
        return;
      }
      if (!prepared.hasFiles && prepared.origin) {
        prepared.session.archiveJson = context && prepared.archiveSize > embeddedArchiveLimit ?
          await retainArchiveOrigin(prepared.origin, prepared.archiveSize, context, staged) :
          (!prepared.fragmentsModified ? '{"session":' + rawText + ',"images":[]}' : JSON.stringify(prepared.origin));
        prepared.origin = undefined;
      }
      sessions.push(prepared);
      ids.add(prepared.session.id);
      emitProgress();
      return;
    }
    const imageOwner = ORIGINAL_OWNER_PATTERN.exec(path)?.[1];
    if (!imageOwner) {
      // Ignore unrecognized benign extra files in re-zipped archives.
      return;
    }
    if (loadedImagesByPath.has(path)) {
      return;
    }
    if (context) {
      loadedImagesByPath.set(path, await readStagedOriginal(context, entry, path, staged));
    } else {
      inlineBytes += entry.size;
      if (inlineBytes > MAX_INLINE_IMAGE_BYTES) {
        throw new Error('附件原件超过 16 MB，请使用应用中的文件导入。');
      }
      const bytes = await readBackupZipEntry(entry);
      loadedImagesByPath.set(path, { path: path, bytes: base64.encodeToStringSync(bytes), size: entry.size, crc: entry.crc });
    }
    emitProgress();
  });
  emitProgress(true);
  if (!manifest && sessions.length === 0) {
    throw new Error('无法识别历史备份。请选择 DeepSeek 或 Nuwa 的 ZIP 备份。');
  }
  if (sessionEntryAttempts > 0 && sessions.length === 0) return invalidArchive();
  if (!reader.complete) {
    if (sessions.length !== plan.sessions) return invalidArchive();
    for (const prepared of sessions) {
      if (recoveredCounts && recoveredCounts.get(prepared.session.id) !== prepared.session.messages.length) {
        return invalidArchive();
      }
    }
  }
  if (!verifiedFired) {
    verifiedFired = true;
    await onVerified?.();
  }
  const imported: NativeConversation[] = [];
  let lastYieldAt = Date.now();
  for (let i = 0; i < sessions.length; i++) {
    const prepared = sessions[i];
    if (prepared.origin) {
      const origin = prepared.origin;
      const originals = new Map<string, ArchiveOriginal>();
      prepared.originalPaths.forEach((key: string, path: string): void => {
        const found = loadedImagesByPath.get(path);
        if (!found) return invalidOriginals();
        origin.images.push(found);
        originals.set(key, found);
        loadedImagesByPath.delete(path);
      });
      restoreArchiveOriginals(origin, prepared.originalPaths, originals);
      restoreDocumentSizes(origin, prepared.session);
      prepared.session.archiveJson = context && prepared.archiveSize > embeddedArchiveLimit ?
        await retainArchiveOrigin(prepared.origin, prepared.archiveSize, context, staged) :
        JSON.stringify(prepared.origin);
      prepared.origin = undefined;
    }
    imported.push(prepared.session);
    if ((i & 0x0f) === 0x0f && Date.now() - lastYieldAt >= 20) {
      await yieldNativeTurn();
      lastYieldAt = Date.now();
    }
  }
  if (context) {
    for (const image of loadedImagesByPath.values()) {
      if (image.blobId) await removeBackupImage(context, image.blobId).catch(() => {});
    }
  }
  return imported;
}

function updateText(message: ArchiveMessage, type: string, value: string): void {
  const previous = textFragments(message, type);
  if (value === previous) {
    return;
  }
  if (previous && value.startsWith(previous)) {
    for (let index = message.fragments.length - 1; index >= 0; index--) {
      const fragment = message.fragments[index];
      if (fragment.type === type) {
        fragment.content = (fragment.content ?? '') + value.slice(previous.length);
        return;
      }
    }
  }
  let first = -1;
  for (let index = 0; index < message.fragments.length; index++) {
    const fragment = message.fragments[index];
    if (fragment.type !== type) {
      continue;
    }
    if (first < 0) {
      first = index;
      fragment.content = value;
    } else {
      message.fragments.splice(index--, 1);
    }
  }
  if (first < 0 && value) {
    message.fragments.push({ type: type, content: value, elapsed_secs: type === 'THINK' ? null : undefined });
  }
}

function rewriteOriginalPath(path: string, source: string, target: string): string {
  const prefix = filesPrefix(source);
  const normalized = backupPath(path);
  if (!normalized.startsWith(prefix)) {
    return invalidOriginals();
  }
  return filesPrefix(target) + normalized.slice(prefix.length);
}

function safeFileName(name: string): string {
  const safe = name.normalize('NFC').replace(/[/\\:*?"<>|\x00-\x1f\x7f]/g, '_').replace(/[ .]+$/g, '');
  return safe || 'unnamed';
}

function localOriginalKey(item: NativeAttachment): string {
  return JSON.stringify([item.archiveId ?? item.id, item.name, item.size.toString(), item.isImage ? 'image' : 'document']);
}

function outgoingFile(item: NativeAttachment, sessionId: string, originalFiles: Map<string, ArchiveFile>,
  sourceId: string, images: Map<string, BackupOriginalSource>, includeDocuments: boolean): ArchiveFile {
  const key = localOriginalKey(item);
  const existing = originalFiles.get(key);
  const file: ArchiveFile = existing ? JSON.parse(JSON.stringify(existing)) as ArchiveFile : {
    id: item.archiveId ?? item.id,
    file_name: item.name,
    file_size: item.size,
    token_usage: null,
    inserted_at: archiveDate(item.createdAt),
    export_path: null,
    is_image: item.isImage,
    width: null,
    height: null,
  };
  file.nuwa_exclude_from_memory = item.excludeFromMemory === true ? true : undefined;
  file.exclude_from_memory = undefined;
  if (!item.isImage && !includeDocuments) {
    file.export_path = null;
    return file;
  }
  if (file.export_path) {
    const path = rewriteOriginalPath(file.export_path, sourceId, sessionId);
    // Older versions retained document metadata but discarded its ZIP entry.
    if (item.isImage || images.has(path)) {
      file.export_path = path;
      return file;
    }
    file.export_path = null;
  }
  if (item.local) {
    const base = filesPrefix(sessionId) + safeFileName(item.id) + '_' + safeFileName(item.name);
    let path = backupPath(base);
    let suffix = 1;
    while (images.has(path) && images.get(path)?.live?.id !== item.id) path = backupPath(base + '_' + suffix++);
    images.set(path, { live: item });
    file.export_path = path;
  }
  return file;
}

/** 将运行时 `NativeConversation` 逆向合成为 v3 `ArchiveSession`（无损合并 `previous` 原始片段、引用角标、工具时间轴、拒答/错误模板及重映射后的压缩记忆）。 */
function archiveSession(session: NativeConversation, images: Map<string, BackupOriginalSource>,
  locale: NativeLocale = 'zh-CN', previous: ArchiveOrigin | undefined = original(session),
  includeDocuments: boolean = false, privateBackup: boolean = false): ArchiveSession {
  if (session.unreadable || session.unloaded) {
    throw new Error(NATIVE_BACKUP_UNREADABLE_CONVERSATION);
  }
  if (!validId(session.id) || previous?.source || (session.archiveJson && !previous)) {
    return invalidArchive();
  }
  const sourceId = previous?.session.id ?? session.id;
  const rawById = new Map<string, ArchiveMessage>();
  const originalFiles = new Map<string, ArchiveFile>();
  if (previous) {
    for (const message of previous.session.messages) {
      rawById.set(message.id.toString(), message);
      for (const fragment of message.fragments) {
        if (fragment.type === 'FILE') {
          for (const file of fragment.files ?? []) {
            originalFiles.set(originalKey(file), file);
          }
        }
      }
    }
    for (const image of previous.images) {
      const path = rewriteOriginalPath(image.path, sourceId, session.id);
      images.set(path, { retained: image });
    }
  }
  const ids = new Map<string, number>();
  const roles = new Map<string, string>();
  const firstReplies = new Map<string, NativeConversationMessage>();
  for (const item of session.messages) {
    if (item.role === 'assistant' && item.parentId !== null && !firstReplies.has(item.parentId)) {
      firstReplies.set(item.parentId, item);
    }
  }
  const messages = session.messages.map((item: NativeConversationMessage, index: number): ArchiveMessage => {
    const role = item.role === 'user' ? 'USER' : 'ASSISTANT';
    const parent = item.parentId === null ? null : ids.get(item.parentId);
    if ((item.role !== 'user' && item.role !== 'assistant') || ids.has(item.id) ||
      (item.parentId !== null && parent === undefined)) {
      throw new Error('本地对话的消息分支不符合历史备份格式。');
    }
    // A retained THINK block (or a producer-specific field) can quote the original answer.
    const publicEdit = !privateBackup && role === 'ASSISTANT' && !!item.replyEdit;
    const preexisting = publicEdit ? undefined : rawById.get(item.id);
    let message = preexisting;
    if (!message) {
      const request = role === 'ASSISTANT' ? item : firstReplies.get(item.id);
      message = {
        id: index + 1,
        parent_id: parent ?? null,
        role: role,
        status: archiveStatus(item.status, item.stopReason),
        thinking_enabled: request?.thinking ?? !!request?.reasoning,
        search_enabled: request?.search ?? false,
        accumulated_token_usage: 0,
        inserted_at: archiveDate(item.createdAt),
        fragments: [],
      };
    } else {
      message.id = index + 1;
      message.parent_id = parent ?? null;
      message.role = role;
      if (role === 'ASSISTANT' && item.status !== nativeStatus(message.status)) {
        message.status = archiveStatus(item.status, item.stopReason);
      }
      message.inserted_at = archiveDate(item.createdAt, message.inserted_at);
    }
    // Always overwrite the retained origin, including after restore and on public re-export.
    message.nuwa_reply_edit = role === 'ASSISTANT' ? readNativeReplyEdit(item.replyEdit, privateBackup) : undefined;
    if (role === 'ASSISTANT') {
      message.thinking_enabled = item.thinking ?? message.thinking_enabled;
      message.search_enabled = item.search ?? message.search_enabled;
      if (publicEdit) {
        message.fragments = [{ type: 'RESPONSE', content: item.content }];
      } else if (!preexisting && item.toolTimeline) {
        exportTimeline(message, item, item.toolTimeline);
      } else {
        updateText(message, 'THINK', item.reasoning);
        updateText(message, 'RESPONSE', item.content);
      }
    } else {
      updateText(message, 'REQUEST', item.content);
    }
    if (role === 'ASSISTANT' && !publicEdit) {
      appendPortableSources(message, item);
      exportReadLinks(message, item);
      if (!message.fragments.some((fragment: ArchiveFragment): boolean => fragment.type === 'TEMPLATE_RESPONSE')) {
        const notice = item.stopReason === 'refusal' ? nativeRefusalText(locale) :
          item.status === 'error' && item.failure ? describeNativeReplyFailure(item.failure, locale).text : '';
        if (notice) {
          message.fragments.push({ type: 'TEMPLATE_RESPONSE', content: notice });
        }
      }
    }
    const files = (item.files ?? []).map((file: NativeAttachment): ArchiveFile =>
      outgoingFile(file, session.id, originalFiles, sourceId, images, includeDocuments));
    if (preexisting) {
      // Preserve the producer's fragment positions and private fields, but only
      // publish originals for the files still referenced by this live message.
      let cursor = 0;
      for (const fragment of message.fragments) {
        if (fragment.type !== 'FILE') continue;
        const end = cursor + (fragment.files?.length ?? 0);
        fragment.files = files.slice(cursor, end);
        cursor = end;
      }
      if (cursor < files.length) message.fragments.push({ type: 'FILE', files: files.slice(cursor) });
    } else if (files.length) {
      message.fragments.push({ type: 'FILE', files: files });
    }
    ids.set(item.id, index + 1);
    roles.set(item.id, role);
    return message;
  });
  const path = visibleMessages(session);
  const current = path[path.length - 1];
  const backup: ArchiveSession = previous?.session ?? {
    id: session.id, title: null, pinned: false, current_message_id: 0, inserted_at: '', updated_at: '', messages: [],
  };
  backup.id = session.id;
  backup.title = session.title || null;
  backup.pinned = session.pinnedAt !== undefined;
  backup.pinned_at = session.pinnedAt !== undefined ? archiveDate(session.pinnedAt) : undefined;
  backup.current_message_id = current ? (ids.get(current.id) ?? 0) : 0;
  backup.inserted_at = archiveDate(session.createdAt, backup.inserted_at);
  backup.updated_at = archiveDate(session.updatedAt, backup.updated_at);
  backup.messages = messages;
  // A hand-edited summary can quote a private draft. Strip it from all sharing paths,
  // including a re-export whose retained archive origin was a private backup.
  if (privateBackup && session.compactions?.length) {
    const mapping = new Map<string, string>();
    ids.forEach((id: number, key: string): void => { mapping.set(key, id.toString()); });
    const templates = archiveTemplateIds(messages);
    const localTemplates = new Set<string>();
    mapping.forEach((wire: string, local: string): void => {
      if (templates.has(wire)) localTemplates.add(local);
    });
    backup.nuwa_compactions = remapArchiveMemory(
      validArchiveMemory(session.compactions, session.messages, localTemplates), mapping);
  } else {
    backup.nuwa_compactions = undefined;
  }
  backup.nuwa_compactions_updated_at = backup.nuwa_compactions && validArchiveMillis(session.compactionsUpdatedAt) ?
    session.compactionsUpdatedAt : undefined;
  // A retained origin can itself be a private Nuwa backup. Strip both keys on every share.
  backup.nuwa_fixed_memories = undefined;
  backup.nuwa_fixed_memories_updated_at = undefined;
  if (privateBackup && session.fixedMemories !== undefined) {
    const mapping = new Map<string, string>();
    ids.forEach((id: number, key: string): void => { mapping.set(key, id.toString()); });
    const files = new Map<string, string>();
    for (const message of session.messages) {
      for (const file of message.files ?? []) files.set(file.id, file.archiveId ?? file.id);
    }
    const fixed = readNativeFixedMemories(session.fixedMemories, session.messages, session.compactions);
    backup.nuwa_fixed_memories = remapNativeFixedMemories(fixed, mapping, undefined, files);
    if (fixed && validArchiveMillis(session.fixedMemoriesUpdatedAt)) {
      backup.nuwa_fixed_memories_updated_at = session.fixedMemoriesUpdatedAt;
    }
  }
  backup.nuwa_auto_compact = session.autoCompact;
  return backup;
}

function jsonEntry(name: string, value: Object): NativeBackupZipEntry {
  return { name: name, data: backupUtf8(JSON.stringify(value)) };
}

function summaryEntry(file: ArchiveSession): ArchiveIndexEntry {
  return {
    id: file.id, title: file.title, pinned: file.pinned, message_count: file.messages.length,
    inserted_at: file.inserted_at, updated_at: file.updated_at,
  };
}

function collectExportOriginals(file: ArchiveSession, candidates: Map<string, BackupOriginalSource>):
  Map<string, BackupOriginalSource> {
  const images = new Map<string, BackupOriginalSource>();
  for (const message of file.messages) {
    forEachArchiveFile(message, (attachment: ArchiveFile): void => {
      const path = attachment.export_path;
      // Metadata-only attachments already have a null export path. Once the
      // archive promises an original, it must be present and readable.
      if (!path) return;
      const image = candidates.get(path);
      if (!image) throw new Error('备份引用的附件原件未保存：' + attachment.file_name);
      images.set(path, image);
    });
  }
  return images;
}

/** 在内存中将一组会话及内联图片集合直接编码为小型 v3 备份 ZIP 字节数组（附件累计上限 16MiB）。 */
export function encodeChatBackup(sessions: NativeConversation[],
  liveImages: Map<string, Uint8Array> = new Map<string, Uint8Array>()): Uint8Array {
  const manifest: ArchiveManifest = { export_format_version: VERSION };
  const entries = [jsonEntry(MANIFEST, manifest)];
  const images = new Map<string, BackupOriginalSource>();
  const index: ArchiveIndexEntry[] = [];
  for (const session of sessions) {
    const candidates = new Map<string, BackupOriginalSource>();
    const file = archiveSession(session, candidates, 'zh-CN', original(session), true, true);
    collectExportOriginals(file, candidates).forEach((entry: BackupOriginalSource, name: string): void => {
      if (images.has(name)) return invalidOriginals();
      images.set(name, entry);
    });
    entries.push(jsonEntry(sessionPath(file.id), file));
    index.push(summaryEntry(file));
  }
  entries.push(jsonEntry(SESSION_INDEX, index));
  let imageBytes = 0;
  images.forEach((image: BackupOriginalSource, name: string): void => {
    const data = image.retained?.bytes !== undefined ? base64.decodeSync(image.retained.bytes) :
      liveImages.get(image.retained?.blobId ?? image.live?.id ?? '');
    if (!data || data.length !== (image.live?.size ?? image.retained?.size ?? data.length) ||
      (image.retained?.crc !== undefined && backupZipChecksum(data) !== image.retained.crc)) {
      throw new Error('本地附件原件未能读取：' + (image.live?.name ?? name));
    }
    imageBytes += data.length;
    if (imageBytes > MAX_INLINE_IMAGE_BYTES) {
      throw new Error('附件原件超过 16 MB，无法导出此历史备份。');
    }
    entries.push({ name: name, data: data });
  });
  return writeBackupZip(entries);
}

function pathHash(seed: string, text: string): string {
  let first = 0x811c9dc5;
  let second = 0x01000193;
  for (let index = 0; index < seed.length; index++) {
    const code = seed.charCodeAt(index);
    first = Math.imul(first ^ code, 0x01000193);
    second = Math.imul(second ^ (code + 17), 0x85ebca6b);
  }
  first = Math.imul(first ^ 0x3e, 0x01000193);
  second = Math.imul(second ^ 0x3e, 0x85ebca6b);
  for (let index = 0; index < text.length; index++) {
    const code = text.charCodeAt(index);
    first = Math.imul(first ^ code, 0x01000193);
    second = Math.imul(second ^ (code + 31), 0x85ebca6b);
  }
  return (first >>> 0).toString(16).padStart(8, '0') + (second >>> 0).toString(16).padStart(8, '0');
}

function compactArchiveTextBlocks(archived: ArchiveMessage, responses: string[]): string[] {
  const blocks: string[] = [];
  let index = 0;
  for (const fragment of archived.fragments) {
    if (fragment.type !== 'TEMPLATE_RESPONSE') continue;
    // Older compact records keep templates but do not have their positions.
    const before = Math.min(fragment.nuwa_harmony_responses_before ?? responses.length, responses.length);
    while (index < before) blocks.push(responses[index++]);
    blocks.push(fragment.content ?? '');
  }
  while (index < responses.length) blocks.push(responses[index++]);
  return blocks;
}

function assistantArchiveSignature(row: NativeConversationMessage, compact: boolean, archived?: ArchiveMessage): string {
  const responses = row.prefillBlocks?.filter((block: NativePrefillBlock): boolean =>
    block.type === 'text').map((block: NativePrefillBlock): string => block.text);
  if (archived) {
    if (row.content === '' && (row.stopReason === 'refusal' || archived.status === 'CONTENT_FILTER')) {
      return archived.fragments.filter((fragment: ArchiveFragment): boolean => fragment.type === 'TEMPLATE_RESPONSE')
        .map((fragment: ArchiveFragment): string => fragment.content ?? '').join('\n');
    }
    if (compact && responses && responses.join('') === row.content) {
      return compactArchiveTextBlocks(archived, responses).join('\n');
    }
    if (!compact && textFragments(archived, 'RESPONSE') === row.content) {
      return archived.fragments.filter((fragment: ArchiveFragment): boolean =>
        fragment.type === 'RESPONSE' || fragment.type === 'TEMPLATE_RESPONSE')
        .map((fragment: ArchiveFragment): string => fragment.content ?? '').join('\n');
    }
  }
  // Legacy snapshots retain one flat block when the original boundaries are unavailable.
  return responses?.join('\n') ?? row.content;
}

function messagePaths(session: NativeConversation, source: ArchiveOrigin | undefined = original(session)): Set<string> {
  const archivedMessages = new Map<string, ArchiveMessage>();
  for (const message of source?.session.messages ?? []) {
    archivedMessages.set(message.id.toString(), message);
  }
  const signatures = new Map<string, string>();
  if (source) {
    for (const row of source.session.messages) {
      if (row.role !== 'USER') {
        continue;
      }
      const files: string[] = [];
      for (const fragment of row.fragments) {
        if (fragment.type !== 'FILE') {
          continue;
        }
        for (const file of fragment.files ?? []) {
          files.push(file.file_name + ':' + file.file_size.toString());
        }
      }
      signatures.set(row.id.toString(), files.join(','));
    }
  }
  const parents = new Map<string, string>();
  const paths = new Set<string>();
  for (const row of session.messages) {
    const seed = row.parentId === null ? '' : (parents.get(row.parentId) ?? '');
    const files = row.files?.map((item: NativeAttachment): string => item.name + ':' + item.size.toString()).join(',') ??
      signatures.get(row.id) ?? '';
    const key = row.role === 'user' ? 'U:' + row.content + '|' + files :
      'A:' + assistantArchiveSignature(row, !!source?.source, archivedMessages.get(row.id));
    const digest = pathHash(seed, key);
    parents.set(row.id, digest);
    paths.add(digest);
  }
  return paths;
}

function hasNewPath(paths: Set<string>, other: Set<string>): boolean {
  for (const path of paths) {
    if (!other.has(path)) {
      return true;
    }
  }
  return false;
}

function withPrefix(title: string, prefix: string): string {
  return prefix + (title.replace(/^[ND]分支·/, '') || '未命名对话');
}

function messagePathDigestsById(session: NativeConversation): Map<string, string> {
  const source = original(session);
  const archivedMessages = new Map<string, ArchiveMessage>();
  for (const message of source?.session.messages ?? []) {
    archivedMessages.set(message.id.toString(), message);
  }
  const parents = new Map<string, string>();
  for (const row of session.messages) {
    const seed = row.parentId === null ? '' : (parents.get(row.parentId) ?? '');
    const files = row.files?.map((item: NativeAttachment): string => item.name + ':' + item.size.toString()).join(',') ?? '';
    const key = row.role === 'user' ? 'U:' + row.content + '|' + files :
      'A:' + assistantArchiveSignature(row, !!source?.source, archivedMessages.get(row.id));
    parents.set(row.id, pathHash(seed, key));
  }
  return parents;
}

// Matching a path alone can confuse identical sibling replies. Keep edit revisions separate,
// match each row at most once, and leave ambiguous siblings without private metadata.
function archiveRowKeys(msg: NativeConversationMessage, digest: string): string[] {
  const path = digest + ':' + (msg.replyEdit?.edited_at ?? 0).toString();
  const created = path + ':' + msg.createdAt.toString();
  return [path, created, created + ':' + msg.id];
}

function uniqueArchiveRows(session: NativeConversation, digests: Map<string, string>): Map<string, NativeConversationMessage | null> {
  const rows = new Map<string, NativeConversationMessage | null>();
  for (const msg of session.messages) {
    const digest = digests.get(msg.id);
    if (!digest) continue;
    for (const key of archiveRowKeys(msg, digest)) rows.set(key, rows.has(key) ? null : msg);
  }
  return rows;
}

// The second argument owns the visible transcript. For an identical import, retain
// local IDs and user edits, filling only missing memory or stricter exclusions.
function carryOverLocalMetadata(existing: NativeConversation, incoming: NativeConversation,
  fillOnly: boolean = false): NativeConversation {
  let changed = false;
  const existingDigests = messagePathDigestsById(existing);
  const incomingDigests = messagePathDigestsById(incoming);
  const existingRows = uniqueArchiveRows(existing, existingDigests);
  const incomingRows = uniqueArchiveRows(incoming, incomingDigests);
  const mapping = new Map<string, string>();
  const mergedMessages: NativeConversationMessage[] = incoming.messages.map((msg: NativeConversationMessage): NativeConversationMessage => {
    const d = incomingDigests.get(msg.id);
    if (!d) return msg;
    let localMsg: NativeConversationMessage | undefined = undefined;
    for (const key of archiveRowKeys(msg, d)) {
      const candidate = existingRows.get(key);
      if (candidate && incomingRows.get(key)?.id === msg.id && !mapping.has(candidate.id) &&
        msg.role === candidate.role && msg.content === candidate.content) {
        localMsg = candidate;
        mapping.set(candidate.id, msg.id);
        break;
      }
    }
    if (!localMsg) return msg;
    // Enrich a public import only from the same edited revision. An unedited reply with
    // the same visible text must never acquire attribution, an original or hidden thinking.
    let edit = msg.replyEdit;
    let restoredThinking: NativeConversationMessage | undefined = undefined;
    const privateEdit = readNativeReplyEdit(localMsg.replyEdit);
    if (edit && privateEdit?.original && privateEdit.edited_at === edit.edited_at &&
      (!edit.original || privateEdit.original === edit.original) && msg.role === 'assistant' &&
      msg.status === 'done' && localMsg.status === 'done' && !msg.archiveStructuredReply && !localMsg.archiveStructuredReply) {
      if (!edit.original) {
        edit = privateEdit;
        changed = true;
      }
      if (!msg.reasoning && localMsg.reasoning) {
        restoredThinking = copyMessage(localMsg);
        changed = true;
      }
    }
    const localById = new Map<string, NativeAttachment>();
    for (const lf of localMsg.files ?? []) {
      localById.set(lf.archiveId ?? lf.id, lf);
    }
    const nextFiles: NativeAttachment[] = (msg.files ?? []).map((f: NativeAttachment): NativeAttachment => {
      const candidate = localById.get(f.archiveId ?? f.id);
      const matched = candidate && candidate.name === f.name && candidate.isImage === f.isImage &&
        candidate.size === f.size ? candidate : undefined;
      if (!matched) return f;
      const addExclusion = !f.excludeFromMemory && matched.excludeFromMemory === true;
      if (addExclusion) changed = true;
      if (addExclusion || (!fillOnly && !f.local)) {
        const kept = fillOnly || f.local ? f : matched;
        return {
          id: kept.id,
          name: kept.name,
          size: kept.size,
          isImage: kept.isImage,
          mimeType: kept.mimeType,
          purpose: kept.purpose,
          createdAt: kept.createdAt,
          serverId: kept.serverId,
          serverBinding: kept.serverBinding,
          archiveId: f.archiveId ?? kept.archiveId,
          excludeFromMemory: f.excludeFromMemory || matched.excludeFromMemory,
          nativeAvifPreview: kept.nativeAvifPreview,
          local: kept.local,
        };
      }
      return f;
    });
    const copied: NativeConversationMessage = {
      id: msg.id,
      replyEdit: edit,
      archiveStructuredReply: msg.archiveStructuredReply,
      role: msg.role,
      content: msg.content,
      reasoning: restoredThinking?.reasoning ?? msg.reasoning,
      createdAt: msg.createdAt,
      parentId: msg.parentId,
      selectedChildId: msg.selectedChildId,
      status: msg.status,
      failure: msg.failure,
      model: msg.model ?? localMsg.model,
      billingSource: msg.billingSource ?? localMsg.billingSource,
      creationStage: msg.creationStage ?? localMsg.creationStage,
      stopReason: msg.stopReason,
      canPrefill: msg.canPrefill,
      prefillBlocks: restoredThinking?.prefillBlocks ?? msg.prefillBlocks,
      thinking: restoredThinking?.thinking ?? msg.thinking,
      search: msg.search,
      searchProvider: msg.searchProvider,
      thinkingSignature: restoredThinking?.thinkingSignature ?? msg.thinkingSignature,
      latestReminder: msg.latestReminder,
      sources: msg.sources,
      toolTimeline: restoredThinking?.toolTimeline ?? msg.toolTimeline,
      readLinks: msg.readLinks,
      citations: msg.citations,
      files: nextFiles.length > 0 ? nextFiles : msg.files,
      usage: msg.usage ?? localMsg.usage,
      contextMeasurementStale: msg.usage ? msg.contextMeasurementStale : localMsg.contextMeasurementStale,
      recalledMemory: msg.recalledMemory ?? localMsg.recalledMemory,
    };
    return copied;
  });

  // Preserve newer or local-only compaction spans by remapping message IDs across path digests.
  let mergedCompactions = copyCompactionSpans(incoming.compactions);
  let mergedCompactionsUpdatedAt = incoming.compactionsUpdatedAt;
  const localCompactions = existing.compactions;
  if (localCompactions && localCompactions.length > 0 &&
    (!fillOnly || (!mergedCompactions?.length && incoming.compactionsUpdatedAt === undefined)) &&
    (!mergedCompactions || mergedCompactions.length === 0 ||
      (existing.compactionsUpdatedAt ?? 0) >= (incoming.compactionsUpdatedAt ?? 0))) {
    const remapped = remapArchiveMemory(localCompactions, mapping);
    if (remapped?.length) {
      changed = true;
      mergedCompactions = remapped;
      mergedCompactionsUpdatedAt = existing.compactionsUpdatedAt;
    }
  }

  // The collection revision also represents an explicit clear. A tie keeps the device copy.
  let fixed = copyNativeFixedMemories(incoming.fixedMemories);
  let fixedAt = incoming.fixedMemoriesUpdatedAt;
  if (existing.fixedMemories !== undefined && (fixed === undefined ||
    (existing.fixedMemoriesUpdatedAt ?? 0) > (fixedAt ?? 0) ||
    (!fillOnly && (existing.fixedMemoriesUpdatedAt ?? 0) === (fixedAt ?? 0)))) {
    const remapped = remapNativeFixedMemories(existing.fixedMemories, mapping);
    const validated = readNativeFixedMemories(remapped, mergedMessages, mergedCompactions);
    if (validated && validated.length === existing.fixedMemories.length) {
      fixed = validated;
      fixedAt = existing.fixedMemoriesUpdatedAt;
      changed = true;
    }
  }

  if (fillOnly) {
    const optOut = incoming.autoCompact === undefined && existing.autoCompact === false;
    if (!changed && !optOut) return incoming;
    const enriched = copyMerged(incoming, incoming.id, incoming.title, incoming.pinnedAt);
    enriched.messages = mergedMessages;
    enriched.compactions = mergedCompactions;
    enriched.compactionsUpdatedAt = mergedCompactionsUpdatedAt;
    enriched.fixedMemories = fixed;
    enriched.fixedMemoriesUpdatedAt = fixedAt;
    if (fixedAt !== incoming.fixedMemoriesUpdatedAt) enriched.updatedAt = Math.max(enriched.updatedAt, existing.updatedAt);
    if (optOut) enriched.autoCompact = false;
    return enriched;
  }
  return {
    id: incoming.id,
    title: incoming.title.trim() ? incoming.title : existing.title,
    createdAt: Math.min(existing.createdAt, incoming.createdAt),
    updatedAt: Math.max(existing.updatedAt, incoming.updatedAt),
    pinnedAt: existing.pinnedAt ?? incoming.pinnedAt,
    rootMessageId: incoming.rootMessageId,
    messages: mergedMessages,
    compactions: mergedCompactions,
    compactionsUpdatedAt: mergedCompactionsUpdatedAt,
    fixedMemories: fixed,
    fixedMemoriesUpdatedAt: fixedAt,
    autoCompact: existing.autoCompact ?? incoming.autoCompact,
    archiveJson: incoming.archiveJson,
    archiveSessionId: incoming.archiveSessionId ?? existing.archiveSessionId,
    unreadable: incoming.unreadable,
  };
}

function fillMissingArchiveMemory(local: NativeConversation, incoming: NativeConversation): NativeConversation {
  if ((!incoming.compactions?.length || local.compactions?.length || local.compactionsUpdatedAt !== undefined) &&
    (incoming.fixedMemories === undefined || (local.fixedMemories !== undefined &&
      (local.fixedMemoriesUpdatedAt ?? 0) >= (incoming.fixedMemoriesUpdatedAt ?? 0))) &&
    (local.autoCompact !== undefined || incoming.autoCompact !== false) &&
    !incoming.messages.some((message: NativeConversationMessage): boolean =>
      !!message.replyEdit || message.files?.some((file: NativeAttachment): boolean => file.excludeFromMemory === true) === true)) return local;
  return carryOverLocalMetadata(incoming, local, true);
}

function sameSemanticPaths(a: Set<string>, b: Set<string>): boolean {
  if (a.size !== b.size) return false;
  for (const p of a) {
    if (!b.has(p)) return false;
  }
  return true;
}

function copyMerged(session: NativeConversation, id: string, title: string, pinnedAt?: number): NativeConversation {
  return {
    id: id,
    title: title,
    createdAt: session.createdAt,
    updatedAt: session.updatedAt,
    pinnedAt: pinnedAt,
    rootMessageId: session.rootMessageId,
    messages: session.messages,
    compactions: copyCompactionSpans(session.compactions),
    compactionsUpdatedAt: session.compactionsUpdatedAt,
    fixedMemories: copyNativeFixedMemories(session.fixedMemories),
    fixedMemoriesUpdatedAt: session.fixedMemoriesUpdatedAt,
    autoCompact: session.autoCompact,
    archiveJson: session.archiveJson,
    archiveSessionId: id !== session.id ? session.id : session.archiveSessionId,
    unreadable: session.unreadable,
  };
}

function allocateConversationId(usedIds: Set<string>): string {
  let id = util.generateRandomUUID(true);
  while (usedIds.has(id)) id = util.generateRandomUUID(true);
  usedIds.add(id);
  return id;
}

function retainedImageKey(image: ArchiveOriginal): string {
  if (image.size !== undefined && image.crc !== undefined) {
    return image.size.toString() + ':' + image.crc.toString();
  }
  if (image.bytes !== undefined) {
    const data = base64.decodeSync(image.bytes);
    return data.length.toString() + ':' + backupZipChecksum(data).toString();
  }
  return '';
}

function sameArchiveSource(first: ArchiveOrigin, second: ArchiveOrigin): boolean {
  if (first.images.length !== second.images.length) {
    return false;
  }
  const samePayload = first.source || second.source ? archivePayloadDigest(first) === archivePayloadDigest(second) :
    JSON.stringify(first.session) === JSON.stringify(second.session);
  if (!samePayload) return false;
  const imageKeys = new Map<string, string>();
  first.images.forEach((image: ArchiveOriginal): void => { imageKeys.set(image.path, retainedImageKey(image)); });
  return second.images.every((image: ArchiveOriginal): boolean => imageKeys.get(image.path) === retainedImageKey(image));
}

function extractArchiveSessionId(session: NativeConversation): string | undefined {
  const json = session.archiveJson;
  if (!json) return undefined;
  // 常见归档格式固定以 {"session":{"id":"..." 开头，零分配提取原归档 ID；非标准顺序再回退 JSON.parse。
  const prefix = '{"session":{"id":"';
  if (json.startsWith(prefix)) {
    const start = prefix.length;
    let end = start;
    while (end < json.length) {
      const ch = json.charCodeAt(end);
      if (ch === 34) {
        const extracted = json.slice(start, end);
        return extracted || undefined;
      }
      if (ch === 92) break;
      end++;
    }
  }
  return original(session)?.session.id;
}

function restoreMergedArchiveOriginals(sessions: NativeConversation[], existing: NativeConversation[],
  imported: NativeConversation[]): void {
  const bySession = new Map<string, Map<string, ArchiveOriginal>>();
  for (const source of [existing, imported]) {
    for (const session of source) {
      if (!session.archiveJson || (!session.archiveJson.includes('"blobId":') && !session.archiveJson.includes('"bytes":'))) {
        continue;
      }
      const origin = original(session);
      if (!origin?.session || !Array.isArray(origin.session.messages) || !origin.images?.length) continue;
      const images = bySession.get(session.id) ?? new Map<string, ArchiveOriginal>();
      bySession.set(session.id, images);
      archiveOriginalsById(origin, archiveOriginalPaths(origin.session)).forEach((image: ArchiveOriginal, id: string): void => {
        if (!images.has(id)) images.set(id, image);
      });
    }
  }
  if (!bySession.size) return;
  for (let index = 0; index < sessions.length; index++) {
    const session = sessions[index];
    const images = bySession.get(session.id);
    if (!session.archiveJson || !images) {
      continue;
    }
    const origin = original(session);
    if (origin?.session && Array.isArray(origin.session.messages) &&
      restoreArchiveOriginals(origin, archiveOriginalPaths(origin.session), images)) {
      const restored = copyMerged(session, session.id, session.title, session.pinnedAt);
      restored.archiveJson = JSON.stringify(origin);
      sessions[index] = restored;
    }
  }
}

/**
 * 基于消息树路径语义摘要执行非破坏性历史合并：
 * 自动识别相同归档源重复导入、单向续聊无损升级（保留本地附件水合态与较新的压缩记忆）以及双向分叉拆分为 `N分支·` / `D分支·`。
 */
export function mergeChatBackup(history: NativeConversationState, imported: NativeConversation[]): NativeBackupMergeResult {
  const sessions = history.sessions.slice();
  const indexById = new Map<string, number>();
  const usedIds = new Set<string>();
  const priorArchiveSessions = new Map<string, NativeConversation[]>();
  for (let i = 0; i < sessions.length; i++) {
    const stored = sessions[i];
    indexById.set(stored.id, i);
    usedIds.add(stored.id);
    const archiveId = extractArchiveSessionId(stored);
    if (archiveId) {
      const sameId = priorArchiveSessions.get(archiveId) ?? [];
      sameId.push(stored);
      priorArchiveSessions.set(archiveId, sameId);
    }
  }
  let total = 0;
  for (const incoming of imported) {
    // A previously diverged import retains the source archive ID and payload.
    const incomingArchiveId = priorArchiveSessions.size > 0 ? extractArchiveSessionId(incoming) : undefined;
    const existingCandidates = incomingArchiveId ? priorArchiveSessions.get(incomingArchiveId) : undefined;
    if (existingCandidates && existingCandidates.length > 0) {
      let matched = false;
      let incomingParsed: ArchiveOrigin | undefined = undefined;
      for (let k = 0; k < existingCandidates.length; k++) {
        const stored = existingCandidates[k];
        if (stored.archiveJson === incoming.archiveJson &&
          (incoming.fixedMemories === undefined || (stored.fixedMemories !== undefined &&
            (stored.fixedMemoriesUpdatedAt ?? 0) >= (incoming.fixedMemoriesUpdatedAt ?? 0)))) {
          matched = true;
          break;
        }
        if (!incomingParsed) incomingParsed = original(incoming);
        // The prefix scan is only an index hint. Compare paths only for complete origins.
        const storedOrigin = original(stored);
        if (!storedOrigin || !incomingParsed) continue;
        if (sameArchiveSource(storedOrigin, incomingParsed) ||
          (!stored.unreadable && sameSemanticPaths(messagePaths(stored, storedOrigin), messagePaths(incoming, incomingParsed)))) {
          const position = indexById.get(stored.id);
          if (!stored.unreadable && position !== undefined) {
            const updated = fillMissingArchiveMemory(sessions[position], incoming);
            if (updated !== sessions[position]) {
              sessions[position] = updated;
              total++;
            }
          }
          matched = true;
          break;
        }
      }
      if (matched) {
        continue;
      }
    }
    const index = indexById.get(incoming.id);
    if (index === undefined) {
      indexById.set(incoming.id, sessions.length);
      usedIds.add(incoming.id);
      sessions.push(incoming);
      total++;
      continue;
    }
    const existing = sessions[index];
    const localOrigin = existing.unreadable ? undefined : original(existing);
    if (existing.unreadable || (existing.archiveJson && !localOrigin)) {
      // Retain the exact local record and any file references if the archive is incomplete.
      // A colliding inbound tree remains available in its own branch.
      total++;
      const newId = allocateConversationId(usedIds);
      indexById.set(newId, sessions.length);
      sessions.push(copyMerged(incoming, newId, withPrefix(incoming.title, 'D分支·')));
      continue;
    }
    const localPaths = messagePaths(existing, localOrigin);
    const addedPaths = messagePaths(incoming);
    if (!hasNewPath(addedPaths, localPaths)) {
      const updated = fillMissingArchiveMemory(existing, incoming);
      if (updated !== existing) {
        sessions[index] = updated;
        total++;
      }
      continue;
    }
    total++;
    if (!hasNewPath(localPaths, addedPaths)) {
      sessions[index] = carryOverLocalMetadata(existing, incoming);
      continue;
    }
    sessions[index] = copyMerged(existing, existing.id, withPrefix(existing.title, 'N分支·'), existing.pinnedAt);
    const branchId = allocateConversationId(usedIds);
    indexById.set(branchId, sessions.length);
    sessions.push(copyMerged(incoming, branchId, withPrefix(incoming.title, 'D分支·')));
  }
  restoreMergedArchiveOriginals(sessions, history.sessions, imported);
  return { history: { sessions: sessions, activeId: history.activeId }, importedCount: total };
}

/**
 * 执行备份合并并通过 `save` 事务落盘：处理失败时的暂存原件回滚、`NativeHistoryPublishedError` 已提交状态保护，以及提交成功后的未引用暂存图清理与 AVIF 预览异步补建。
 */
export async function commitChatBackup(context: common.UIAbilityContext, history: NativeConversationState,
  imported: NativeConversation[], save: (value: NativeConversationState) => Promise<void>): Promise<NativeBackupMergeResult> {
  const existingBlobs = new Set<string>();
  for (const session of history.sessions) {
    for (const id of backupImageIds(session.archiveJson)) existingBlobs.add(id);
  }
  let merged: NativeBackupMergeResult | undefined = undefined;
  try {
    merged = mergeChatBackup(history, imported);
    await save(merged.history);
  } catch (error) {
    // The published index may reference any of these blobs. Keep both generations until
    // the next full commit confirms the index and reconcile the caller's in-memory copy.
    if (merged && error instanceof NativeHistoryPublishedError) {
      merged.pendingSync = true;
      return merged;
    }
    // The index has not been published. Reclaim staging space for an immediate retry.
    for (const session of imported) {
      for (const id of backupImageIds(session.archiveJson)) {
        if (!existingBlobs.has(id)) {
          await removeBackupImage(context, id).catch(() => {});
        }
      }
    }
    throw error as Error;
  }
  // Optional cleanup and previews must never change a successful commit into a failed import.
  const retained = new Set<string>();
  for (const session of merged.history.sessions) {
    for (const id of backupImageIds(session.archiveJson)) retained.add(id);
  }
  const staged = new Set<string>();
  const avifPreviews = new Set<string>();
  for (const session of imported) {
    for (const id of backupImageIds(session.archiveJson, avifPreviews)) staged.add(id);
  }
  for (const id of staged) {
    if (!retained.has(id)) await removeBackupImage(context, id).catch(() => {});
  }
  // Save history and originals before spending space on optional PNG previews.
  for (const id of avifPreviews) {
    if (retained.has(id)) {
      await writeNativeAvifPreview(backupImagePath(context, id), backupAvifPreviewPath(context, id)).catch(() => {});
    }
  }
  return merged;
}

/**
 * 聊天历史备份导入与导出门面服务：提供空库大包流式恢复、URI/Picker 导入以及单会话/全量流式 ZIP 导出。
 */
export class NativeChatBackup {
  private readonly attachments = new NativeChatAttachments();

  /**
   * 针对超出内存合并阈值的大型 ZIP 备份执行空库直灌流式恢复；若输入为 JSON 或规模较小则返回 `null` 交由常规 `importFromUri` 合并。
   */
  async restoreLargeToEmpty(uri: string, context: common.UIAbilityContext,
    restore: (feed: NativeBackupFeed) => Promise<NativeBackupMergeResult>,
    onVerified?: () => Promise<void>, onProgress?: (sessions: number, images: number) => void):
    Promise<NativeBackupMergeResult | null> {
    const staged: string[] = [];
    let published: NativeBackupMergeResult | undefined;
    let publishedError: NativeHistoryPublishedError | undefined;
    try {
      return await withBackupInput<NativeBackupMergeResult | null>(uri,
        async (input: NativeBackupZipInput): Promise<NativeBackupMergeResult | null> => {
          const probe = await probeBackupHeader(input);
          if (probe.kind === 'json') return null;
          const plan = new BackupPlan();
          const reader = await openBackupZip(input, undefined,
            (name: string, size: number): boolean => plan.inspect(name, size), probe);
          if (!plan.large()) return null;
          if (!reader.complete || !plan.sessions) return invalidArchive();
          await onVerified?.();
          let started = false;
          const feed: NativeBackupFeed = async (append: (session: NativeConversation) => Promise<void>,
            allocateBlobId?: () => string): Promise<number> => {
            if (started) return invalidArchive();
            started = true;
            return streamChatBackup(context, reader, plan, staged, append, allocateBlobId, onProgress);
          };
          try {
            published = await restore(feed);
            return published;
          } catch (error) {
            // Preserve the commit point even if closing the input also fails.
            if (error instanceof NativeHistoryPublishedError) publishedError = error;
            throw error as Error;
          }
        });
    } catch (error) {
      // A close failure on the input can happen after the new index is visible.
      // The published index owns all staged files from that point on.
      if (published) {
        published.pendingSync = true;
        return published;
      }
      if (publishedError) throw publishedError;
      for (const id of staged) await removeBackupImage(context, id).catch(() => {});
      throw error as Error;
    }
  }

  /** 从指定本地文件 URI 读取并解析备份会话列表；若中途抛错则自动清理本次已暂存落盘的所有附件原件。 */
  async importFromUri(uri: string, context?: common.UIAbilityContext,
    onVerified?: () => Promise<void>,
    onProgress?: (sessions: number, images: number) => void): Promise<NativeConversation[]> {
    const staged: string[] = [];
    try {
      return await withBackupInput<NativeConversation[]>(uri,
        (input: NativeBackupZipInput): Promise<NativeConversation[]> =>
          readChatBackup(input, context, context ? undefined : MAX_BACKUP_BYTES, onVerified, onProgress, staged));
    } catch (error) {
      // The caller never received the array and therefore cannot commit it.
      if (context) {
        for (const id of staged) await removeBackupImage(context, id).catch(() => {});
      }
      throw error as Error;
    }
  }

  /** 拉起系统文档选择器选取 `.zip` / `.json` / `.nuwa` 备份文件并解析为会话列表（用户取消时返回 `null`）。 */
  async importFromPicker(context: common.UIAbilityContext, onFileSelected?: () => Promise<boolean>,
    onVerified?: () => Promise<void>,
    onProgress?: (sessions: number, images: number) => void): Promise<NativeConversation[] | null> {
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 1;
    options.fileSuffixFilters = ['历史备份|.zip,.json,.nuwa'];
    const selected = await new picker.DocumentViewPicker(context).select(options);
    if (!selected[0]) {
      return null;
    }
    if (onFileSelected && !await onFileSelected()) return null;
    return this.importFromUri(selected[0], context, onVerified, onProgress);
  }

  private originalImagePath(context: common.UIAbilityContext, image: BackupOriginalSource): string {
    if (image.retained?.blobId) return backupImagePath(context, image.retained.blobId);
    return image.live ? this.attachments.originalPath(context, image.live) : '';
  }

  private async writeOriginal(context: common.UIAbilityContext, writer: NativeBackupZipWriter, name: string,
    image: BackupOriginalSource): Promise<void> {
    const retained = image.retained;
    if (retained?.bytes !== undefined) {
      if (retained.bytes.length > Math.ceil(MAX_BACKUP_ENTRY_BYTES / 3) * 4) {
        throw new Error('单个附件原件超过 64 MB。');
      }
      const bytes = base64.decodeSync(retained.bytes);
      if (!bytes.length || bytes.length > MAX_BACKUP_ENTRY_BYTES) throw new Error('附件原件大小无效。');
      const crc = await writer.add(name, memoryBackupInput(bytes));
      if ((retained.size !== undefined && retained.size !== bytes.length) ||
        (retained.crc !== undefined && retained.crc !== crc)) {
        throw new Error('附件原件校验失败。');
      }
      return;
    }
    const live = image.live;
    const path = this.originalImagePath(context, image);
    if (!path) {
      throw new Error('本地附件原件未能读取：' + (live?.name ?? name));
    }
    try {
      await withBackupInput<void>(path, async (input: NativeBackupZipInput): Promise<void> => {
        if (input.size > MAX_BACKUP_ENTRY_BYTES) throw new Error('单个附件原件超过 64 MB。');
        if (!input.size || input.size !== (retained?.size ?? live?.size)) {
          throw new Error('附件原件大小无效。');
        }
        const crc = await writer.add(name, input);
        if (retained?.crc !== undefined && retained.crc !== crc) {
          throw new Error('附件原件校验失败。');
        }
      });
    } catch (error) {
      if ((error as BusinessError).code === BACKUP_ORIGINAL_NOT_FOUND) {
        throw new Error('本地附件原件未能读取：' + (live?.name ?? name));
      }
      throw error as Error;
    }
  }

  private async writeArchive(context: common.UIAbilityContext, path: string,
    sessions: NativeConversation[], locale: NativeLocale, loadBody?: LoadBackupSession,
    checkCurrent?: () => boolean, includeDocuments: boolean = false, privateBackup: boolean = false): Promise<void> {
    if (!sessions.length) throw new Error(NATIVE_BACKUP_UNREADABLE_CONVERSATION);
    const assertCurrent = (): void => {
      if (checkCurrent && !checkCurrent()) throw new Error(NATIVE_BACKUP_EXPORT_CHANGED);
    };
    assertCurrent();
    const expected = sessions.length;
    await writeBackupOutput(path, SESSION_INDEX, async (writer: NativeBackupZipWriter,
      indexRow: (row: Object) => Promise<void>): Promise<void> => {
      const manifest: ArchiveManifest = { export_format_version: VERSION };
      await writer.addJson(MANIFEST, manifest);
      let completed = 0;
      let lastYield = Date.now();
      for (const row of sessions) {
        assertCurrent();
        if (row.unreadable || (row.unloaded && !loadBody)) throw new Error(NATIVE_BACKUP_UNREADABLE_CONVERSATION);
        const session = row.unloaded && loadBody ? await loadBody(row.id) : row;
        if (!session || session.id !== row.id || session.unloaded || session.unreadable) {
          throw new Error(NATIVE_BACKUP_UNREADABLE_CONVERSATION);
        }
        const previous = await loadArchiveOrigin(context, session);
        const candidates = new Map<string, BackupOriginalSource>();
        const file = archiveSession(session, candidates, locale, previous, includeDocuments, privateBackup);
        const images = collectExportOriginals(file, candidates);
        await writer.addJson(sessionPath(file.id), file);
        for (const name of images.keys()) {
          const image = images.get(name);
          if (!image) return invalidOriginals();
          await this.writeOriginal(context, writer, name, image);
        }
        await indexRow(summaryEntry(file));
        completed++;
        if ((completed & 0x3f) === 0 && Date.now() - lastYield >= 16) {
          await yieldNativeTurn();
          lastYield = Date.now();
        }
      }
      if (completed !== expected) throw new Error(NATIVE_BACKUP_EXPORT_CHANGED);
    }, assertCurrent);
  }

  /** 将单个会话及其图片原件按 v3 归档格式流式导出至指定本地路径。 */
  async exportSessionToPath(context: common.UIAbilityContext, session: NativeConversation,
    path: string, locale: NativeLocale = 'zh-CN'): Promise<void> {
    await this.writeArchive(context, path, [session], locale);
  }

  /** 将一组会话（支持按需 `loadBody` 加载冷数据与 `checkCurrent` 并发变更中止）流式导出至指定路径。 */
  async exportSessionsToPath(context: common.UIAbilityContext, sessions: NativeConversation[],
    path: string, locale: NativeLocale = 'zh-CN', loadBody?: LoadBackupSession,
    checkCurrent?: () => boolean): Promise<void> {
    await this.writeArchive(context, path, sessions, locale, loadBody, checkCurrent);
  }

  /** 先在缓存目录流式打包完整备份 ZIP（含非图片文档原件），再拉起系统保存选择器导出至用户指定位置并清理临时文件。 */
  async exportToPicker(context: common.UIAbilityContext, sessions: NativeConversation[],
    locale: NativeLocale = 'zh-CN', loadBody?: LoadBackupSession, checkCurrent?: () => boolean,
    privateBackup: boolean = false): Promise<boolean> {
    const options = new picker.DocumentSaveOptions();
    const date = new Date();
    const day = date.getFullYear().toString() + '-' + (date.getMonth() + 1).toString().padStart(2, '0') + '-' +
      date.getDate().toString().padStart(2, '0');
    options.newFileNames = ['deepseek_data-' + day + '.zip'];
    const temporary = (context.cacheDir || context.filesDir) + '/nuwa-backup-' + util.generateRandomUUID(true) + '.zip';
    try {
      await this.writeArchive(context, temporary, sessions, locale, loadBody, checkCurrent, true, privateBackup);
      const selected = await new picker.DocumentViewPicker(context).save(options);
      if (!selected[0]) {
        return false;
      }
      await copyBackupFile(temporary, selected[0]);
      return true;
    } finally {
      await fileIo.unlink(temporary).catch(() => {});
    }
  }
}
