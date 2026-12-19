/**
 * 模块职责：从流式 SSE 事件中提取、校验并按凭据绑定隔离服务端网页阅读（`read_link` / `deepseek_read_url`）工具调用的加密签名记录（`NativeReadLink`），用于后续多轮上下文续传。
 * 调用链与依赖：
 * - 上游由流式回复编排器实例化 `NativeReadLinkCollector` 消费 SSE 帧，并由 `NativeChatStorage.ets`（`validNativeReadLinks`）和上下文构建器（`useNativeReadLink`）校验与筛选；
 * - 下游依赖 `@kit.ArkTS` `url` 与 `NativeChatSources.ets`（`safeNativeSourceUrl`）。
 * 核心约束：
 * 1. 容量与偏移单调边界：单条消息最多保留 `MAX_LINKS`（64 条）记录，单条签名上限 2 MiB、累计签名上限 8 MiB，单帧 JSON 上限 4 MiB，且 `offset` 必须单调非递减并 `<= textLength`。
 * 2. 跨渠道签名隔离：实时采集的链接绑定当前凭据 `binding` UUID；无绑定的 Android 导入记录仅在官方 DeepSeek 账号或 `https://api.deepseek.com` 路由下才允许回传签名。
 */
import { url } from '@kit.ArkTS';
import { safeNativeSourceUrl } from './NativeChatSources';

/** 单次服务端网页阅读工具返回的可重放签名与锚点偏移元数据。 */
export interface NativeReadLink {
  id: string;
  url: string;
  title: string | null;
  signature: string;
  offset: number;
  // Live links follow the credential binding. Android imports have no binding and use DeepSeek only.
  binding?: string;
}

interface ReadLinkInput {
  action?: string;
  url?: string;
}

interface ReadLinkDocument {
  title?: string | null;
}

interface ReadLinkPayload {
  type?: string;
  url?: string;
  content?: ReadLinkDocument;
}

interface ReadLinkEventBlock {
  type?: string;
  kind?: string;
  id?: string;
  name?: string;
  input?: ReadLinkInput;
  tool_use_id?: string;
  signature?: string;
  content?: ReadLinkPayload;
}

interface ReadLinkEvent {
  type?: string;
  content_block?: ReadLinkEventBlock;
}

interface PendingReadLink {
  url: string;
  offset: number;
}

const MAX_SIGNATURE = 2 * 1024 * 1024;
const MAX_SIGNATURE_TOTAL = 8 * 1024 * 1024;
const MAX_LINKS = 64;
const MAX_FRAME = 4 * 1024 * 1024;

/** 校验持久化消息上的 `NativeReadLink[]` 数组结构、URL 安全性、签名体积预算及正文偏移单调性。 */
export function validNativeReadLinks(links: NativeReadLink[], textLength: number): boolean {
  if (!Array.isArray(links) || links.length > MAX_LINKS) return false;
  const ids = new Set<string>();
  let total = 0;
  let previousOffset = 0;
  for (const link of links) {
    if (!link || typeof link.id !== 'string' || !/^[\w-]{1,160}$/.test(link.id) || ids.has(link.id) ||
      typeof link.url !== 'string' || (link.url !== '' && !safeNativeSourceUrl(link.url)) ||
      (link.title !== null && (typeof link.title !== 'string' || link.title.length > 512)) ||
      typeof link.signature !== 'string' || link.signature.length > MAX_SIGNATURE || !link.signature.trim() ||
      !Number.isSafeInteger(link.offset) || link.offset < previousOffset || link.offset > textLength ||
      (link.binding !== undefined && (typeof link.binding !== 'string' || !link.binding || link.binding.length > 100))) {
      return false;
    }
    total += link.signature.length;
    if (total > MAX_SIGNATURE_TOTAL) return false;
    ids.add(link.id);
    previousOffset = link.offset;
  }
  return true;
}

/** 判断某条历史网页阅读签名在当前激活凭据绑定与目标网关路由下是否允许随上下文回传。 */
export function useNativeReadLink(link: NativeReadLink, binding: string, baseUrl: string, account: boolean): boolean {
  return link.binding ? link.binding === binding : isOfficialNativeReadLinkRoute(baseUrl, account);
}

/** 判断目标请求通道是否为官方 DeepSeek 账号或标准 `https://api.deepseek.com:443` 接口。 */
export function isOfficialNativeReadLinkRoute(baseUrl: string, account: boolean): boolean {
  if (account) return true;
  try {
    const endpoint = url.URL.parseURL(baseUrl);
    return endpoint.protocol === 'https:' && endpoint.hostname === 'api.deepseek.com' &&
      (!endpoint.port || endpoint.port === '443') && !endpoint.username && !endpoint.password;
  } catch {
    return false;
  }
}

/**
 * 流式 SSE `read_link` 工具调用与带签名 `web_fetch_tool_result` 配对收集器。
 */
export class NativeReadLinkCollector {
  private readonly pending: Map<string, PendingReadLink> = new Map();
  private readonly accepted: NativeReadLink[] = [];
  private readonly binding?: string;
  private totalSignatureLength: number = 0;

  constructor(binding?: string) {
    this.binding = binding;
  }

  apply(data: string, offset: number): NativeReadLink | undefined {
    if (!data || data.length > MAX_FRAME) return undefined;
    let event: ReadLinkEvent;
    try {
      event = JSON.parse(data) as ReadLinkEvent;
    } catch {
      return undefined;
    }
    const block = event?.content_block;
    if (event?.type !== 'content_block_start' || block?.kind !== 'read_link') return undefined;
    if (block.type === 'server_tool_use' && block.name === 'deepseek_read_url' &&
      typeof block.id === 'string' && /^[\w-]{1,160}$/.test(block.id) && this.pending.size < MAX_LINKS) {
      const action = block.input?.action;
      const empty = !block.input || Object.keys(block.input).length === 0;
      if (action === 'read_link' || empty) {
        const rawUrl = action === 'read_link' && typeof block.input?.url === 'string' ? block.input.url : '';
        this.pending.set(block.id, { url: rawUrl ? safeNativeSourceUrl(rawUrl) : '', offset });
        return undefined;
      }
    }
    const id = block.tool_use_id;
    if (block.type !== 'web_fetch_tool_result' || typeof id !== 'string') return undefined;
    const call = this.pending.get(id);
    this.pending.delete(id);
    const signature = block.signature;
    if (!call || block.content?.type !== 'web_fetch_result' || typeof signature !== 'string' ||
      !signature.trim() || signature.length > MAX_SIGNATURE || this.totalSignatureLength + signature.length > MAX_SIGNATURE_TOTAL ||
      this.accepted.length >= MAX_LINKS || this.accepted.some((link: NativeReadLink): boolean => link.id === id)) {
      return undefined;
    }
    const title = block.content.content?.title;
    const link: NativeReadLink = {
      id, url: safeNativeSourceUrl(block.content.url) || call.url,
      title: typeof title === 'string' ? title.slice(0, 512) : null,
      signature, offset: call.offset, binding: this.binding,
    };
    this.accepted.push(link);
    this.totalSignatureLength += signature.length;
    return link;
  }
}
