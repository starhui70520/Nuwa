/**
 * 模块职责：解析并导入 DeepSeek 分享对话链接、裸分享 ID、重定向短链及官方数据导出 ZIP 下载链接，将远端树状消息结构还原为本地 `NativeConversation` 或归档文件。
 * 调用链与依赖：上游由 `NativeChat` 页面链接导入入口与系统分享接收流程调用；下游依赖 `@kit.NetworkKit`、`@kit.CoreFileKit`、`./NativeRemoteDownload`、`./NativeToolTimeline` 及 `./NativeConversation`。
 * 核心约束：
 * 1. 严格限制输入与网络响应边界：单条输入上限 8 KiB（HTML 扫描上限 512 KiB）、分享 JSON 响应上限 64 MiB、消息数上限 20,000、单消息片段上限 512 且文本不超过 2 MiB、重定向最多 6 跳。
 * 2. 消息图拓扑校验必须拒绝重复 ID、自环、根节点非 `user`、相邻同角色或不可达孤立分支；针对 DeepSeek 部分分享省略未选中中间轮次的特性，自动回溯关联最近异角色前驱节点。
 * 3. 远端文件下载至 `cacheDir` 临时路径时，除返回给上层流式归档导入器的合法 ZIP（`keep = true`）外，任何重定向跳、HTTP 错误、分享页回退或异常路径必须在 `finally` 中 `unlink` 临时文件，杜绝缓存泄漏。
 */
import { common } from '@kit.AbilityKit';
import { url, util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { NativeConversation, NativeConversationMessage, NativeReplyEdit, readNativeReplyEdit } from './NativeConversation';
import { nativeExternalProvider } from './NativeSearchTools';
import { NativeAttachment } from './NativeChatAttachments';
import { safeNativeSourceUrl } from './NativeChatSources';
import { NativeReadLink } from './NativeReadLinks';
import {
  buildArchivedNativeTimeline, NativeArchiveTimelineFragment, NativeArchiveTimelineResult
} from './NativeToolTimeline';
import { downloadNativeResponse } from './NativeRemoteDownload';
import { NativePrefillBlock } from './NativeReplyPrefill';

const SHARE_ENDPOINT = 'https://chat.deepseek.com/api/v0/share/content?share_id=';
const SHARE_URL = /(?:^|[^A-Za-z0-9_@%/.\-])(?:https?:\/\/)?(?:[a-z0-9-]+\.)*deepseek\.com\/(?:a\/chat\/s|share)\/([A-Za-z0-9_-]{4,64})(?=$|[/?#\s)"'!.,;>\]，。！？）】”》])/i;
const BARE_SHARE_ID = /^[A-Za-z0-9_-]{8,64}$/;
const HTTP_URL_PATTERN = /https?:\/\/[^\s<>"'`）)】》]+/i;
const MAX_INPUT = 8_192;
const MAX_HTML_SCAN_INPUT = 512 * 1024;
const MAX_RESPONSE_BYTES = 64 * 1024 * 1024;
const MAX_REDIRECT_HOPS = 6;
const MAX_MESSAGES = 20_000;
const MAX_FRAGMENTS = 512;
const MAX_MESSAGE_TEXT = 2 * 1024 * 1024;
const MAX_TIMESTAMP = 253_402_300_799_999;
const SHARE_USER_AGENT = 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/131.0.0.0 Mobile Safari/537.36';

interface ShareFileEntry {
  file_name?: string;
  name?: string;
  file_size?: number;
  size?: number;
  is_image?: boolean;
  mime_type?: string;
  nuwa_exclude_from_memory?: boolean;
  exclude_from_memory?: boolean;
}

interface ShareFragment {
  nuwa_search_provider?: string;
  type?: string;
  content?: string;
  elapsed_secs?: number | null;
  files?: ShareFileEntry[];
  status?: string;
  queries?: Object | null;
  results?: Object | null;
  url?: string | null;
  title?: string | null;
  pattern?: Object | null;
}

interface ShareRow {
  nuwa_reply_edit?: NativeReplyEdit;
  message_id?: number;
  id?: number;
  parent_id?: number | null;
  role?: string;
  status?: string;
  thinking_enabled?: boolean;
  search_enabled?: boolean;
  inserted_at?: number | string;
  fragments?: ShareFragment[];
}

interface SharePayload {
  title?: string | null;
  messages?: ShareRow[];
}

interface ShareResult {
  biz_code?: number;
  biz_msg?: string;
  biz_data?: SharePayload | null;
}

interface ShareResponse {
  code?: number;
  msg?: string;
  data?: ShareResult | null;
}

interface ShareArchiveMessage {
  id: number;
  parent_id: number | null;
  role: string;
  status: string;
  thinking_enabled: boolean;
  search_enabled: boolean;
  accumulated_token_usage: number;
  inserted_at: string;
  fragments: NativeArchiveTimelineFragment[];
}

interface ShareArchiveSession {
  id: string;
  title: string;
  pinned: boolean;
  current_message_id: number;
  inserted_at: string;
  updated_at: string;
  share_import: boolean;
  messages: ShareArchiveMessage[];
}

interface ShareArchiveOrigin {
  session: ShareArchiveSession;
  images: string[];
}

interface ShareNode {
  message: NativeConversationMessage;
  archived: ShareArchiveMessage;
  children: ShareNode[];
}

function invalidGraph(): never {
  throw new Error('分享对话中的消息分支无效');
}

function tooLarge(): never {
  throw new Error('分享对话过大，无法导入');
}

/** 从任意文本、DeepSeek 分享 URL（含各子域名 `/share/<id>` 与 `/a/chat/s/<id>`）或裸 ID 中提取合法的分享标识。 */
export function extractDeepSeekShareId(input: string): string | null {
  if (!input || input.length > MAX_HTML_SCAN_INPUT) {
    return null;
  }
  const trimmed = input.length <= MAX_INPUT ? input.trim() : input;
  const id = SHARE_URL.exec(trimmed)?.[1];
  if (id) {
    return id;
  }
  if (trimmed.length <= 64 && BARE_SHARE_ID.test(trimmed)) {
    return trimmed;
  }
  return null;
}

/** 从用户输入文本中提取首个 HTTP/HTTPS 链接并剥离尾随中英文标点。 */
export function extractHttpUrl(input: string): string | null {
  const trimmed = input.trim();
  if (!trimmed || trimmed.length > MAX_INPUT) {
    return null;
  }
  const match = HTTP_URL_PATTERN.exec(trimmed);
  if (!match?.[0]) {
    return null;
  }
  return match[0].replace(/[.,;:!?。，；：！？]+$/, '');
}

function parseShareId(input: string): string {
  if (input.length > MAX_INPUT) {
    return tooLarge();
  }
  const id = extractDeepSeekShareId(input);
  if (id) {
    return id;
  }
  throw new Error('未识别到有效的 DeepSeek 分享链接（格式如 https://chat.deepseek.com/share/...）');
}

async function fetchShare(id: string): Promise<ShareResponse> {
  const request = http.createHttp();
  try {
    let response: http.HttpResponse;
    try {
      response = await request.request(SHARE_ENDPOINT + encodeURIComponent(id), {
        method: http.RequestMethod.GET,
        header: {
          'accept': 'application/json, text/plain, */*',
          'user-agent': SHARE_USER_AGENT,
          'referer': 'https://chat.deepseek.com/share/' + encodeURIComponent(id),
        },
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        usingCache: false,
        maxLimit: MAX_RESPONSE_BYTES,
        maxRedirects: 0,
        connectTimeout: 20000,
        readTimeout: 60000,
      });
    } catch {
      throw new Error('无法读取分享对话，请检查网络或链接是否有效');
    }
    if (response.responseCode < 200 || response.responseCode >= 300) {
      throw new Error('无法读取分享对话 (HTTP ' + response.responseCode.toString() + ')');
    }
    if (!(response.result instanceof ArrayBuffer)) {
      throw new Error('分享服务返回了无效的内容');
    }
    if (response.result.byteLength > MAX_RESPONSE_BYTES) {
      return tooLarge();
    }
    try {
      const decoded = util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(new Uint8Array(response.result));
      return JSON.parse(decoded) as ShareResponse;
    } catch {
      throw new Error('分享服务返回了无效的内容');
    }
  } finally {
    try {
      request.destroy();
    } catch {
      // The network stack can release the request when a transfer fails.
    }
  }
}

function timestamp(value: number | string | undefined, fallback: number): number {
  let parsed = NaN;
  if (typeof value === 'number' && Number.isFinite(value)) {
    parsed = Math.round(value > 1e12 ? value : value * 1_000);
  } else if (typeof value === 'string' && value.trim()) {
    parsed = Date.parse(value);
  }
  return Number.isSafeInteger(parsed) && parsed >= 0 && parsed <= MAX_TIMESTAMP ? parsed : fallback;
}

function numberId(value: number | undefined): boolean {
  return Number.isSafeInteger(value) && (value ?? -1) >= 0;
}

function shareMimeByExt(ext: string): string {
  switch (ext) {
    case 'png': return 'image/png';
    case 'jpg':
    case 'jpeg': return 'image/jpeg';
    case 'gif': return 'image/gif';
    case 'webp': return 'image/webp';
    case 'bmp': return 'image/bmp';
    case 'svg': return 'image/svg+xml';
    case 'heic': return 'image/heic';
    case 'heif': return 'image/heif';
    case 'avif': return 'image/avif';
    case 'pdf': return 'application/pdf';
    case 'txt': return 'text/plain';
    case 'md': return 'text/markdown';
    case 'json': return 'application/json';
    case 'docx': return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
    case 'xlsx': return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
    case 'pptx': return 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
    default: return 'application/octet-stream';
  }
}

function shareFileExt(name: string): string {
  const dot = name.lastIndexOf('.');
  return dot > 0 ? name.slice(dot + 1).toLowerCase() : '';
}

/** FL-51：将分享 `FILE` 片段映射为本地只读附件占位（分享链接不含原件字节与可复用 file_id，ID 一律本地重新生成）。 */
function sharedAttachmentPlaceholder(entry: ShareFileEntry, time: number): NativeAttachment | undefined {
  const rawName = typeof entry.file_name === 'string' && entry.file_name.trim().length > 0
    ? entry.file_name.trim()
    : (typeof entry.name === 'string' && entry.name.trim().length > 0 ? entry.name.trim() : '');
  if (!rawName) return undefined;
  const ext = shareFileExt(rawName);
  const isImage = typeof entry.is_image === 'boolean' ? entry.is_image :
    ['png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp', 'svg', 'heic', 'heif', 'avif'].indexOf(ext) >= 0;
  const rawSize = typeof entry.file_size === 'number' ? entry.file_size : Number(entry.file_size ?? entry.size ?? 0);
  return {
    id: util.generateRandomUUID(true),
    name: rawName,
    size: Number.isFinite(rawSize) && rawSize > 0 ? Math.trunc(rawSize) : 0,
    isImage: isImage,
    mimeType: typeof entry.mime_type === 'string' && entry.mime_type.trim().length > 0
      ? entry.mime_type.trim() : shareMimeByExt(ext),
    purpose: 'user_data',
    createdAt: time,
    serverId: null,
    excludeFromMemory: entry.nuwa_exclude_from_memory === true || entry.exclude_from_memory === true,
    local: false,
  };
}

function sharedTimelineResult(raw: Object): NativeArchiveTimelineResult {
  const row = raw as Record<string, Object>;
  return {
    url: typeof row['url'] === 'string' ? row['url'] : null,
    title: typeof row['title'] === 'string' ? row['title'] : null,
    signature: typeof row['signature'] === 'string' ? row['signature'] : undefined,
  };
}

/**
 * FL-51：把分享中的 `TOOL_SEARCH`/`TOOL_OPEN`/`TOOL_FIND`/`READ_LINK` 片段归一化为本地归档时间线片段，
 * 保留查询词、命中来源、打开网页与阅读链接结果，避免导入分享会话后丢失整个搜索/读网页过程。
 */
function sharedToolTimelineFragment(fragment: ShareFragment): NativeArchiveTimelineFragment | undefined {
  const type = typeof fragment.type === 'string' ? fragment.type.toUpperCase() : '';
  if (type !== 'TOOL_SEARCH' && type !== 'TOOL_OPEN' && type !== 'TOOL_FIND' && type !== 'READ_LINK') {
    return undefined;
  }
  const rawStatus = typeof fragment.status === 'string' ? fragment.status.trim().toUpperCase() : '';
  const status = rawStatus === 'FAILED' || rawStatus === 'ERROR' ? 'FAILED' : 'FINISHED';
  const rawResults: Object[] = Array.isArray(fragment.results) ? (fragment.results as Object[]) : [];
  const results: NativeArchiveTimelineResult[] = [];
  for (let i = 0; i < rawResults.length && i < 64; i++) {
    const row: Object = rawResults[i];
    if (row && typeof row === 'object') results.push(sharedTimelineResult(row));
  }
  if (type === 'TOOL_SEARCH') {
    const rawQueries: Object[] = Array.isArray(fragment.queries) ? (fragment.queries as Object[]) : [];
    const queries: string[] = [];
    for (let i = 0; i < rawQueries.length && i < 64; i++) {
      const query: Object = rawQueries[i];
      if (typeof query === 'string') {
        const trimmed = (query as string).trim();
        if (trimmed.length > 0) queries.push(trimmed.slice(0, 1_600));
      }
    }
    return { type: 'TOOL_SEARCH', status: status, queries: queries, results: results };
  }
  if (type === 'TOOL_OPEN') {
    return {
      type: 'TOOL_OPEN', status: status, url: typeof fragment.url === 'string' ? fragment.url : '',
      title: typeof fragment.title === 'string' ? fragment.title.slice(0, 320) : '',
    };
  }
  if (type === 'TOOL_FIND') {
    return {
      type: 'TOOL_FIND', status: status,
      pattern: typeof fragment.pattern === 'string' ? (fragment.pattern as string).slice(0, 1_600) : '',
    };
  }
  return { type: 'READ_LINK', status: status, results: results };
}

function normalizedNode(row: ShareRow, role: string, now: number): ShareNode {
  const id = typeof row.message_id === 'number' ? row.message_id : row.id;
  if (id === undefined || !numberId(id)) {
    return invalidGraph();
  }
  const parent = row.parent_id ?? null;
  if (parent !== null && (!numberId(parent) || parent === id)) {
    return invalidGraph();
  }
  const fragments: NativeArchiveTimelineFragment[] = [];
  const prefillBlocks: NativePrefillBlock[] = [];
  const response: string[] = [];
  const thoughts: string[] = [];
  const sharedFiles: NativeAttachment[] = [];
  const raw = Array.isArray(row.fragments) ? row.fragments : [];
  if (raw.length > MAX_FRAGMENTS) {
    return tooLarge();
  }
  let length = 0;
  const fileNames: string[] = [];
  const time = timestamp(row.inserted_at, now);
  for (const fragment of raw) {
    if (!fragment) {
      continue;
    }
    const fragFiles = fragment.files;
    if (role === 'USER' && fragment.type === 'FILE' && Array.isArray(fragFiles)) {
      for (const fo of fragFiles) {
        if (!fo) continue;
        const attachment = sharedAttachmentPlaceholder(fo, time);
        if (!attachment) continue;
        fileNames.push(attachment.name);
        sharedFiles.push(attachment);
      }
    }
    // FL-51：助手的搜索/打开网页/页内查找/阅读链接工具片段不带正文 `content`，必须在文本长度门控前归一化保留。
    if (role === 'ASSISTANT') {
      const toolFragment = sharedToolTimelineFragment(fragment);
      if (toolFragment) {
        fragments.push(toolFragment);
        continue;
      }
    }
    const rawContent = typeof fragment.content === 'string' ? fragment.content : '';
    if (rawContent) {
      length += rawContent.length;
      if (length > MAX_MESSAGE_TEXT) {
        tooLarge();
      }
    }
    if (role === 'USER' && fragment.type === 'REQUEST' && rawContent) {
      response.push(rawContent);
    } else if (role === 'ASSISTANT' && rawContent &&
      (fragment.type === 'RESPONSE' || fragment.type === 'THINK' || fragment.type === 'TEMPLATE_RESPONSE')) {
      if (fragment.type === 'RESPONSE') {
        response.push(rawContent);
        prefillBlocks.push({ type: 'text', text: rawContent });
      } else if (fragment.type === 'THINK') {
        thoughts.push(rawContent);
        prefillBlocks.push({ type: 'thinking', text: rawContent });
      }
      const elapsed = fragment.elapsed_secs;
      fragments.push({
        type: fragment.type,
        content: rawContent,
        elapsed_secs: fragment.type === 'THINK' ?
          (typeof elapsed === 'number' && Number.isFinite(elapsed) && elapsed >= 0 ? elapsed : null) : undefined,
      });
    }
  }
  let content = role === 'USER' ? response.join('\n').trim() : response.join('');
  if (role === 'USER' && !content && fileNames.length > 0) {
    content = fileNames.map((fn: string): string => `[附件: ${fn}]`).join('\n');
  }
  if (role === 'USER' && content) {
    fragments.push({ type: 'REQUEST', content: content });
  }
  const readLinks: NativeReadLink[] = [];
  if (role === 'ASSISTANT') {
    // FL-51：READ_LINK 片段还原为可续用的阅读链接（URL/标题/签名/正文偏移），与归档导入保持同一数据形态。
    let responseOffset = 0;
    for (let index = 0; index < fragments.length; index++) {
      const item = fragments[index];
      if (item.type === 'RESPONSE') responseOffset += (item.content ?? '').length;
      if (item.type !== 'READ_LINK' || !Array.isArray(item.results)) continue;
      for (let resultIndex = 0; resultIndex < item.results.length; resultIndex++) {
        const result = item.results[resultIndex];
        if (typeof result?.signature !== 'string' || !result.signature.trim()) continue;
        const linkUrl = safeNativeSourceUrl(result.url);
        if (!linkUrl) continue;
        readLinks.push({
          id: `share-${id}-${index}-${resultIndex}`, url: linkUrl,
          title: typeof result.title === 'string' ? result.title.slice(0, 512) : null,
          signature: result.signature, offset: responseOffset,
        });
      }
    }
  }
  const error = role === 'ASSISTANT' && row.status === 'FAILED';
  const message: NativeConversationMessage = {
    id: id.toString(),
    parentId: parent === null ? null : parent.toString(),
    role: role === 'USER' ? 'user' : 'assistant',
    content: content,
    reasoning: thoughts.join('\n'),
    createdAt: time,
    status: role === 'ASSISTANT' ? (error ? 'error' : 'done') : undefined,
    replyEdit: role === 'ASSISTANT' && !error ? readNativeReplyEdit(row.nuwa_reply_edit, false) : undefined,
    archiveStructuredReply: role === 'ASSISTANT' && ((!!row.status && row.status !== 'FINISHED') ||
      raw.some((fragment: ShareFragment): boolean => fragment?.type !== 'RESPONSE' && fragment?.type !== 'THINK')) ?
      true : undefined,
    files: role === 'USER' && sharedFiles.length > 0 ? sharedFiles : undefined,
    readLinks: readLinks.length > 0 ? readLinks : undefined,
    prefillBlocks: role === 'ASSISTANT' &&
      !raw.some((fragment: ShareFragment): boolean => fragment?.type === 'TEMPLATE_RESPONSE') ? prefillBlocks : undefined,
  };
  if (role === 'ASSISTANT') {
    message.thinking = row.thinking_enabled === true;
    message.search = row.search_enabled === true;
    message.searchProvider = nativeExternalProvider(raw.find((part: ShareFragment): boolean =>
      part?.type === 'TOOL_SEARCH' && !!nativeExternalProvider(part.nuwa_search_provider))?.nuwa_search_provider);
    const view = buildArchivedNativeTimeline(fragments, message.id);
    if (view.steps.length) {
      message.toolTimeline = { steps: view.steps, answer: '', answerOffset: view.answerOffset,
        thinkingSeconds: view.thinkingSeconds };
    }
  }
  const archived: ShareArchiveMessage = {
    id: id,
    parent_id: parent,
    role: role,
    status: error ? 'FAILED' : 'FINISHED',
    thinking_enabled: row.thinking_enabled === true,
    search_enabled: row.search_enabled === true,
    accumulated_token_usage: 0,
    inserted_at: new Date(time).toISOString(),
    fragments: fragments,
  };
  return { message: message, archived: archived, children: [] };
}

function shareTitle(value: string | null | undefined, firstText: string): string {
  const title = typeof value === 'string' ? value.trim() : '';
  if (title && title !== 'Shared Conversation' && title !== '来自分享的对话') {
    return Array.from(title.slice(0, 512)).slice(0, 256).join('');
  }
  return Array.from(firstText.replace(/\s+/g, ' ')).slice(0, 28).join('') || '分享导入的对话';
}

function buildSession(payload: SharePayload, raw: ShareRow[], now: number,
  reservedIds: Set<string>): NativeConversation {
  if (raw.length > MAX_MESSAGES) {
    return tooLarge();
  }
  const byId = new Map<string, ShareNode>();
  const inputOrder: ShareNode[] = [];
  let prompt = '';
  for (const row of raw) {
    const role = row && typeof row.role === 'string' ? row.role.toUpperCase() : '';
    if (role !== 'USER' && role !== 'ASSISTANT') {
      continue;
    }
    const node = normalizedNode(row, role, now);
    if (byId.has(node.message.id)) {
      return invalidGraph();
    }
    byId.set(node.message.id, node);
    inputOrder.push(node);
    if (!prompt && role === 'USER') {
      prompt = node.message.content;
    }
  }
  if (inputOrder.length === 0) {
    throw new Error('该分享链接中没有可导入的对话内容');
  }
  const roots: ShareNode[] = [];
  for (let idx = 0; idx < inputOrder.length; idx++) {
    const node = inputOrder[idx];
    const parentId = node.message.parentId;
    if (parentId === null || (parentId === '0' && !byId.has('0'))) {
      if (node.message.role !== 'user') {
        return invalidGraph();
      }
      node.message.parentId = null;
      node.archived.parent_id = null;
      roots.push(node);
      continue;
    }
    let parent = byId.get(parentId);
    if (!parent) {
      // DeepSeek partial share links omit unselected/deleted intermediate turns while keeping downstream parent_id.
      for (let p = idx - 1; p >= 0; p--) {
        if (inputOrder[p].message.role !== node.message.role) {
          parent = inputOrder[p];
          node.message.parentId = parent.message.id;
          node.archived.parent_id = parent.archived.id;
          break;
        }
      }
      if (!parent && node.message.role === 'user') {
        node.message.parentId = null;
        node.archived.parent_id = null;
        roots.push(node);
        continue;
      }
    }
    if (!parent || parent.message.role === node.message.role) {
      return invalidGraph();
    }
    parent.children.push(node);
    parent.message.selectedChildId = node.message.id;
  }
  const ordered = roots.slice();
  for (let index = 0; index < ordered.length; index++) {
    for (const child of ordered[index].children) {
      ordered.push(child);
    }
  }
  if (ordered.length !== inputOrder.length) {
    return invalidGraph();
  }
  const root = roots[0];
  let last = root;
  while (last.children.length > 0) {
    last = last.children[last.children.length - 1];
  }
  let id = util.generateRandomUUID(true);
  while (reservedIds.has(id)) id = util.generateRandomUUID(true);
  const title = shareTitle(payload.title, prompt);
  const createdAt = root.message.createdAt;
  const updatedAt = Math.max(now, inputOrder[inputOrder.length - 1].message.createdAt);
  const archive: ShareArchiveOrigin = {
    session: {
      id: id, title: title, pinned: false, current_message_id: last.archived.id,
      inserted_at: new Date(createdAt).toISOString(), updated_at: new Date(updatedAt).toISOString(),
      share_import: true, messages: ordered.map((node: ShareNode): ShareArchiveMessage => node.archived),
    },
    images: [],
  };
  return {
    id: id, title: title, createdAt: createdAt, updatedAt: updatedAt,
    rootMessageId: root.message.id,
    messages: ordered.map((node: ShareNode): NativeConversationMessage => node.message),
    archiveJson: JSON.stringify(archive),
  };
}

/** 拉取指定 DeepSeek 分享链接或分享 ID 的远端会话数据，校验业务状态码并重构为不与 `reservedIds` 冲突的 `NativeConversation`。 */
export async function importNativeShareLink(input: string, reservedIds: Set<string> = new Set<string>()): Promise<NativeConversation> {
  const payload = await fetchShare(parseShareId(input));
  if (payload?.code !== 0 || payload.data?.biz_code !== 0) {
    const message = payload?.data?.biz_msg || payload?.msg;
    const hint = typeof message === 'string' ? message.replace(/[\u0000-\u001f\u007f]/g, ' ').trim().slice(0, 160) : '';
    throw new Error(hint || '分享链接已失效或无法访问');
  }
  const data = payload.data?.biz_data;
  if (!data || !Array.isArray(data.messages) || data.messages.length === 0) {
    throw new Error('该分享链接中没有可导入的对话内容');
  }
  return buildSession(data, data.messages, Date.now(), reservedIds);
}

/** 统一链接导入结果：单条分享对话（`kind = 'share'`）或已下载至本地缓存待流式恢复的导出归档包（`kind = 'archive'`）。 */
export interface NativeLinkImportResult {
  kind: 'share' | 'archive';
  session?: NativeConversation;
  archivePath?: string;
}

interface RemoteDownloadResult {
  status: number;
  finalUrl: string;
  filePath: string;
  size: number;
}

function resolveRedirectUrl(baseUrl: string, location: string): string {
  const trimmed = location.trim();
  if (!trimmed) return '';
  if (/^https?:\/\//i.test(trimmed)) return trimmed;
  try {
    return url.URL.parseURL(trimmed, baseUrl).toString();
  } catch {
    return '';
  }
}

async function downloadRemoteUrlToCache(context: common.UIAbilityContext, initialUrl: string): Promise<RemoteDownloadResult> {
  let currentUrl = initialUrl;
  for (let hop = 0; hop <= MAX_REDIRECT_HOPS; hop++) {
    const tempPath = context.cacheDir + '/nuwa_link_import_' + util.generateRandomUUID(true) + '.bin';
    let keep = false;
    try {
      const response = await downloadNativeResponse(tempPath, currentUrl, SHARE_USER_AGENT);
      const status = response.status;
      if (status === 301 || status === 302 || status === 303 || status === 307 || status === 308) {
        const nextUrl = resolveRedirectUrl(currentUrl, response.location);
        if (!/^https?:\/\//i.test(nextUrl) || hop === MAX_REDIRECT_HOPS) {
          throw new Error('链接重定向失败，请检查链接是否有效');
        }
        currentUrl = nextUrl;
        if (extractDeepSeekShareId(currentUrl)) {
          return { status: 200, finalUrl: currentUrl, filePath: '', size: 0 };
        }
        continue;
      }
      keep = true;
      return { status: status, finalUrl: currentUrl, filePath: tempPath, size: response.size };
    } finally {
      if (!keep) await fileIo.unlink(tempPath).catch(() => {});
    }
  }
  throw new Error('链接重定向次数过多');
}

function isZipMagic(bytes: Uint8Array): boolean {
  return bytes.length >= 4 && bytes[0] === 0x50 && bytes[1] === 0x4b && (bytes[2] === 0x03 || bytes[2] === 0x05);
}

async function readHeadBytes(path: string, count: number): Promise<Uint8Array> {
  const file = await fileIo.open(path, fileIo.OpenMode.READ_ONLY);
  try {
    const buf = new ArrayBuffer(count);
    const read = await fileIo.read(file.fd, buf);
    return new Uint8Array(buf, 0, Math.max(0, read));
  } finally {
    await fileIo.close(file).catch(() => {});
  }
}

/**
 * 对齐 Android v0.1.34 的统一链接导入入口：
 * 1. 直接匹配 DeepSeek 全子域分享链接（`/share/...`、`/a/chat/s/...` 或裸分享 ID）时直接拉取单条对话；
 * 2. 其他 HTTP(S) 链接（如官方数据导出华为云 OBS 签名 ZIP 链接或短链）按跳数受控追踪重定向：若跳向分享链接或返回内嵌分享 ID 的 HTML 则转为单条分享导入，若文件头匹配 ZIP 魔数则交由归档导入器增量恢复。
 */
export async function importNativeLink(
  context: common.UIAbilityContext,
  input: string,
  reservedIds: Set<string> = new Set<string>(),
  onStage?: (stage: string) => void
): Promise<NativeLinkImportResult> {
  const directShareId = extractDeepSeekShareId(input);
  if (directShareId) {
    onStage?.('正在拉取分享对话…');
    const session = await importNativeShareLink(directShareId, reservedIds);
    return { kind: 'share', session };
  }

  const remoteUrl = extractHttpUrl(input);
  if (!remoteUrl) {
    throw new Error('未识别到有效链接（支持 DeepSeek 分享链接或官方数据导出 ZIP 下载链接）');
  }

  onStage?.('正在下载链接内容…');
  const downloaded = await downloadRemoteUrlToCache(context, remoteUrl);
  const redirectedShareId = extractDeepSeekShareId(downloaded.finalUrl);
  if (redirectedShareId) {
    if (downloaded.filePath) {
      await fileIo.unlink(downloaded.filePath).catch(() => {});
    }
    onStage?.('正在拉取分享对话…');
    const session = await importNativeShareLink(redirectedShareId, reservedIds);
    return { kind: 'share', session };
  }

  if (downloaded.status === 403 || downloaded.status === 404 || downloaded.status === 410) {
    if (downloaded.filePath) await fileIo.unlink(downloaded.filePath).catch(() => {});
    throw new Error('导出链接已失效或无权访问（DeepSeek 导出链接有时效限制，请重新导出后再试）');
  }
  if (downloaded.status < 200 || downloaded.status >= 300 || !downloaded.filePath) {
    if (downloaded.filePath) await fileIo.unlink(downloaded.filePath).catch(() => {});
    throw new Error(`链接下载失败（HTTP ${downloaded.status > 0 ? downloaded.status.toString() : '网络错误'}）`);
  }

  let keep = false;
  try {
    const head = await readHeadBytes(downloaded.filePath, 4);
    if (isZipMagic(head)) {
      onStage?.('正在导入对话记录…');
      keep = true;
      return { kind: 'archive', archivePath: downloaded.filePath };
    }

    if (downloaded.size > 0 && downloaded.size <= 512 * 1024) {
      const bodyBytes = await readHeadBytes(downloaded.filePath, downloaded.size);
      const bodyText = util.TextDecoder.create('utf-8').decodeToString(bodyBytes);
      const embeddedShareId = extractDeepSeekShareId(bodyText);
      if (embeddedShareId) {
        onStage?.('正在拉取分享对话…');
        const session = await importNativeShareLink(embeddedShareId, reservedIds);
        return { kind: 'share', session };
      }
    }

    throw new Error('该链接返回的内容不是有效的 DeepSeek 导出压缩包（ZIP）或分享对话');
  } finally {
    if (!keep) await fileIo.unlink(downloaded.filePath).catch(() => {});
  }
}
