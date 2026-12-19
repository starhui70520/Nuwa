/**
 * 模块职责：在序列化 OpenAI / Gemini 线级请求体期间追踪每张真实图片块的出现来源（`NativeFileOrigin`），并在服务端返回单张图片精确索引校验错误（400/422）时逆向定位并按需剔除损坏的历史图片。
 * 调用链与依赖：上游由 `NativeChatClient` 请求序列化器与 `NativeChat` 请求重试恢复逻辑调用；下游仅依赖 `./NativeChatClient` 类型声明。
 * 核心约束：
 * 1. 图片来源标签（`NativeFileOrigin`）严禁混入发往网线的 JSON 负载，仅通过对象引用在内存 `Map<Object, NativeFileOrigin>` 中暂存，并在序列化完成后立即调用 `releaseParts()` 释放内存引用。
 * 2. `omitRejectedNativeHistoryImages` 必须在请求图片配额裁剪之后执行，且仅允许剔除历史上下文中的被拒图片（`!source.current`），绝不允许因某张图片被拒而挤入用户原本未发送的更早历史图片；若剔除后某条历史消息内容与附件皆空，则填入 `'[图片]'` 占位保持对话轮次结构合法。
 * 3. `rejection()` 仅在错误消息唯一指向一条从 0 开始的线级路径（`messages.<i>.content.<j>` 或 `contents.<i>.parts.<j>`）且该 `occurrence` 在本请求中仅出现一次时才精确定位为 `'current'` 或 `'history'`，任何歧义一律归为 `'unresolved'`。
 */
import type { NativeChatFileRef, NativeChatMessage } from './NativeChatClient';

/** 请求内单次附件引用的唯一来源标识（区分同一文件/Data URL 在当前轮或历史轮的多次出现）。 */
export interface NativeFileOrigin {
  occurrence: string;
  current: boolean;
}

/** 构造编码了分区（当前轮/历史轮/压缩携带）、所属消息 ID、槽位下标与文件 ID 的唯一来源标识。 */
export function nativeFileOrigin(section: 'current' | 'history' | 'compaction', owner: string,
  slot: number, fileId: string): NativeFileOrigin {
  return {
    occurrence: owner && fileId ? JSON.stringify([section, owner, slot, fileId]) : '',
    current: section === 'current',
  };
}

/** 从已配额裁剪的待发消息列表中移除已被服务端明确拒绝的历史图片块，必要时回填 `'[图片]'` 文本占位。 */
export function omitRejectedNativeHistoryImages(messages: NativeChatMessage[], rejected: Set<string>): void {
  if (!rejected.size) return;
  for (const message of messages) {
    const files = message.files;
    const origins = message.fileOrigins;
    if (!files || !origins || files.length !== origins.length) continue;
    const kept: NativeChatFileRef[] = [];
    const retained: NativeFileOrigin[] = [];
    for (let i = 0; i < files.length; i++) {
      const source = origins[i];
      if (files[i].isImage && !source.current && rejected.has(source.occurrence)) continue;
      kept.push(files[i]);
      retained.push(source);
    }
    if (kept.length === files.length) continue;
    message.files = kept;
    message.fileOrigins = retained;
    if (!kept.length && !message.content) message.content = '[图片]';
  }
}

/** 服务端图片参数拒绝解析结果：无法唯一归因（`'unresolved'`）、当前轮图片被拒（`'current'`）或历史轮图片被拒（`'history'`）。 */
export interface NativeRejectedImage {
  kind: 'unresolved' | 'current' | 'history';
  occurrence: string;
}

interface WireImage {
  message: number;
  block: number;
  origin: NativeFileOrigin;
}

/**
 * 线级请求体图片块坐标映射器。
 * 仅在错误响应精确匹配实际发包结构中的唯一零基路径时才还原其对应的逻辑图片来源。
 */
export class NativeWireImages {
  private readonly parts = new Map<Object, NativeFileOrigin>();
  private readonly images: WireImage[] = [];
  private readonly gemini: boolean;

  constructor(gemini: boolean) {
    this.gemini = gemini;
  }

  /** 在 JSON 负载外登记单个已序列化图片块对象与其逻辑来源的关联。 */
  register(part: Object, origin?: NativeFileOrigin): void {
    if (origin?.occurrence) this.parts.set(part, origin);
  }

  /** 在系统提示过滤、Gemini 同角色合并及内联文本折叠全部完成后，捕获最终消息数组中的线级 `(message, block)` 坐标。 */
  capture(message: number, content: string | Object[] | undefined): void {
    if (!Array.isArray(content) || !this.parts.size) return;
    for (let i = 0; i < content.length; i++) {
      const origin = this.parts.get(content[i]);
      if (origin) this.images.push({ message, block: i, origin });
    }
  }

  /** 返回本次请求实际发出的已登记图片块总数。 */
  imageCount(): number {
    return this.images.length;
  }

  /** 释放对临时请求块对象的映射引用，仅保留轻量数字坐标索引。 */
  releaseParts(): void {
    this.parts.clear();
  }

  /** 解析 HTTP 400/422 错误文本中的图片故障原因与唯一路径坐标，还原被拒图片的来源分类。 */
  rejection(text: string, status: number): NativeRejectedImage | undefined {
    if (status !== 400 && status !== 422) return undefined;
    const reason = /\b(?:unsupported image|invalid image|corrupt(?:ed)? image|image is too large|too large to process)\b/i;
    if (!reason.test(text)) return undefined;
    const unresolved: NativeRejectedImage = { kind: 'unresolved', occurrence: '' };
    const paths = text.match(/\b(?:messages|contents)(?:\.|\[)/gi);
    if (paths?.length !== 1) return unresolved;
    const normalized = text.replace(/\[(\d+)\]/g, '.$1');
    const path = this.gemini ? /\bcontents\.(\d+)\.parts\.(\d+)\s*:\s*/i :
      /\bmessages\.(\d+)\.content\.(\d+)\s*:\s*/i;
    const match = path.exec(normalized);
    if (!match || !reason.test(normalized.slice(match.index + match[0].length))) return unresolved;
    const message = Number(match[1]);
    const block = Number(match[2]);
    if (!Number.isSafeInteger(message) || !Number.isSafeInteger(block)) return unresolved;
    const matches = this.images.filter((item: WireImage): boolean => item.message === message && item.block === block);
    if (matches.length !== 1) return unresolved;
    const source = matches[0].origin;
    const count = this.images.filter((item: WireImage): boolean => item.origin.occurrence === source.occurrence).length;
    if (count !== 1) return unresolved;
    return { kind: source.current ? 'current' : 'history', occurrence: source.occurrence };
  }
}
