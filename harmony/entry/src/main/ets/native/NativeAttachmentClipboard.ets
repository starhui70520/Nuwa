/**
 * 模块职责：HarmonyOS 系统剪贴板（`SystemPasteboard`）多模态附件提取与原生 `PixelMap` 资源回收工具。
 * 调用链与依赖：
 * - 上游：由 `NativeChat.ets` 输入框原生粘贴菜单动作或快捷键粘贴事件同步触发；
 * - 下游：依赖 `@kit.BasicServicesKit`（`pasteboard`）、`@kit.ImageKit`、`./NativeAttachmentDrop`（本地 URI 安全过滤）及 `./NativeChatAttachments`（最大附件数阈值）。
 * 核心约束：
 * 1. 权限时效性：`readNativeAttachmentClipboard` 必须在粘贴菜单/按键回调的当前用户手势上下文中立即调用，避免让出任务后失去系统剪贴板临时读取授权；
 * 2. 沙箱边界防护：所有剪贴板 URI 必须经过 `localAttachmentUri(uri, ownBundle)` 校验，禁止外部剪贴板伪造指向 Nuwa 自身沙箱私有目录的 `file://` URI；
 * 3. 原生图像防泄漏：提取出的 `image.PixelMap` 在消费完毕或中途抛错时必须调用 `releaseNativeAttachmentClipboard` 显式 `.release()`，且单次最多提取 `NATIVE_ATTACHMENT_MAX_COUNT + 1` 项以便上层触发超限提示而无需无界读取。
 */
import { pasteboard } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import { localAttachmentUri } from './NativeAttachmentDrop';
import { NATIVE_ATTACHMENT_MAX_COUNT } from './NativeChatAttachments';

/** 从系统剪贴板解析出的多模态粘贴载荷（本地文件 URI、内存位图与兜底纯文本/链接）。 */
export interface NativeClipboardAttachments {
  uris: string[];
  pixelMaps: image.PixelMap[];
  plainText: string;
}

const ATTACHMENT_MIME_TYPES: string[] = [pasteboard.MIMETYPE_PIXELMAP, pasteboard.MIMETYPE_TEXT_URI];
const WEB_LINK = /^https?:\/\/[^/?#\s\\]+(?:[/?#][^\s\\]*)?$/i;

/** 检查剪贴板实例当前是否声明包含位图或 URI 类型的记录。 */
function hasAttachmentMime(board: pasteboard.SystemPasteboard): boolean {
  return ATTACHMENT_MIME_TYPES.some((mimeType: string): boolean => board.hasDataType(mimeType));
}

/** 安全探测当前系统剪贴板是否含有可作为附件导入的数据类型（异常时静默返回 `false`）。 */
export function hasNativeClipboardAttachments(): boolean {
  try {
    return hasAttachmentMime(pasteboard.getSystemPasteboard());
  } catch {
    return false;
  }
}

/** 批量释放剪贴板载荷中所有 `image.PixelMap` 原生位图句柄。 */
export async function releaseNativeAttachmentClipboard(payload: NativeClipboardAttachments): Promise<void> {
  await Promise.all(payload.pixelMaps.map((bitmap: image.PixelMap): Promise<void> => bitmap.release().catch(() => {})));
}

/**
 * 读取并分类系统剪贴板中的本地文件 URI、位图与网页链接；若无任何有效附件则回退填充 `plainText`。
 * @param ownBundle 当前应用 `bundleName`，用于拦截指向本应用私有沙箱的伪造 URI。
 */
export async function readNativeAttachmentClipboard(ownBundle: string): Promise<NativeClipboardAttachments> {
  const result: NativeClipboardAttachments = { uris: [], pixelMaps: [], plainText: '' };
  const board = pasteboard.getSystemPasteboard();
  if (!hasAttachmentMime(board)) return result;

  const data = await board.getData();
  const uris = new Set<string>();
  const pixelMaps = new Set<image.PixelMap>();
  let webLink = '';
  const recordCount = data.getRecordCount();
  try {
    for (let index = 0; index < recordCount; index++) {
      const record = data.getRecord(index);
      const additional = typeof record.getValidTypes === 'function' ? record.getValidTypes(ATTACHMENT_MIME_TYPES) : [];
      const uri = record.mimeType === pasteboard.MIMETYPE_TEXT_URI ? record.uri :
        (additional.includes(pasteboard.MIMETYPE_TEXT_URI) ? await record.getData(pasteboard.MIMETYPE_TEXT_URI) : '');
      if (typeof uri === 'string') {
        const localUri = localAttachmentUri(uri, ownBundle);
        if (localUri) uris.add(localUri);
        else if (!webLink && uri.length <= 4096 && !/[\u0000-\u001f\u007f]/.test(uri) && WEB_LINK.test(uri)) webLink = uri;
      }
      const value = record.mimeType === pasteboard.MIMETYPE_PIXELMAP ? record.pixelMap :
        (additional.includes(pasteboard.MIMETYPE_PIXELMAP) ? await record.getData(pasteboard.MIMETYPE_PIXELMAP) : undefined);
      const bitmap = value as image.PixelMap | undefined;
      if (bitmap && typeof bitmap.getPixelBytesNumber === 'function' && !pixelMaps.has(bitmap)) {
        pixelMaps.add(bitmap);
        result.pixelMaps.push(bitmap);
      }
      // Keep enough entries for the common importer to reject over-limit pastes without staging files.
      if (uris.size + pixelMaps.size > NATIVE_ATTACHMENT_MAX_COUNT) break;
    }
    result.uris = Array.from(uris);
    if (!result.uris.length && !result.pixelMaps.length) {
      result.plainText = data.getPrimaryText() || webLink;
    }
    return result;
  } catch (error) {
    await releaseNativeAttachmentClipboard(result);
    throw error as Error;
  }
}
