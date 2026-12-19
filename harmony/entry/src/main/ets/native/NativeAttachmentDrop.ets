/**
 * 模块职责：HarmonyOS 跨应用拖拽（UDMF `UnifiedData` / `DragEvent`）附件与备份包 URI 解析及跨沙箱路径安全校验模块。
 * 调用链与依赖：
 * - 上游：由 `NativeChat.ets`（输入框/会话区拖拽投放）、`NativeAttachmentClipboard.ets`（剪贴板 URI 安全复用）调用；
 * - 下游：依赖 `@kit.ArkData`（UDMF 统一数据管理框架）、`@kit.CoreFileKit`（`fileUri`）与 `@kit.BasicServicesKit`。
 * 核心约束：
 * 1. 沙箱越权防护（Confused Deputy 防御）：`localAttachmentUri` 严禁解析含 `..`、反斜杠或控制字符的路径，且严禁接受 `authority === ownBundle` 或无 authority 指向非 `/storage/` 路径的 `file://` URI，防止外部应用诱导 Nuwa 读取自身私有沙箱文件；
 * 2. UDMF 摘要多态兼容：`DragEvent.getSummary()?.summary` 在不同 ROM 版本可能返回对象字典或 `[type, size][]` 二维数组，必须双分支兼容；
 * 3. 大载荷异步延迟容错：`event.getData()` 若因跨端/大文件尚未就绪抛出 `190001`（`DATA_NOT_FOUND`），自动等待 `1500ms` 重试一次。
 */
import { unifiedDataChannel, uniformDataStruct, uniformTypeDescriptor } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileUri } from '@kit.CoreFileKit';

const TYPES = uniformTypeDescriptor.UniformDataType;
const MAX_URI_LENGTH = 4096;
const DATA_NOT_FOUND = 190001;
const DATA_RETRY_MS = 1500;

/** 会话附件区允许接收的 UDMF 统一数据类型列表。 */
export const NATIVE_ATTACHMENT_DROP_TYPES: uniformTypeDescriptor.UniformDataType[] = [
  TYPES.FILE_URI, TYPES.FILE, TYPES.IMAGE, TYPES.AUDIO, TYPES.VIDEO, TYPES.ZIP_ARCHIVE,
];

/** 底部输入编辑器允许接收的 UDMF 统一数据类型列表（在附件类型基础上附加纯文本、HTML 与超链接）。 */
export const NATIVE_COMPOSER_DROP_TYPES: uniformTypeDescriptor.UniformDataType[] = [
  ...NATIVE_ATTACHMENT_DROP_TYPES, TYPES.PLAIN_TEXT, TYPES.HTML, TYPES.HYPERLINK,
];

/** 检查 `DragEvent` 摘要中是否包含目标类型集合中的任一 UDMF 类型（兼容字典与键值对数组两种系统返回形态）。 */
function hasNativeDropType(event: DragEvent, types: uniformTypeDescriptor.UniformDataType[]): boolean {
  // The native drag summary has been returned both as a record and as an array of [type, size] pairs.
  const summary = event.getSummary()?.summary as Record<string, number> | Array<Array<string | number>> | undefined;
  if (!summary) return false;
  if (Array.isArray(summary)) {
    return types.some((type: uniformTypeDescriptor.UniformDataType): boolean =>
      summary.some((entry: Array<string | number>): boolean => entry[0] === type));
  }
  return types.some((type: uniformTypeDescriptor.UniformDataType): boolean =>
    summary[type] !== undefined);
}

/** 判断拖拽事件是否携带可导入的媒体或文件附件类型。 */
export function hasNativeAttachmentDropType(event: DragEvent): boolean {
  return hasNativeDropType(event, NATIVE_ATTACHMENT_DROP_TYPES);
}

/** 判断拖拽事件摘要是否声明了 `.zip` 归档类型（用于备份包拖入识别）。 */
export function hasNativeBackupDropType(event: DragEvent): boolean {
  return hasNativeDropType(event, [TYPES.ZIP_ARCHIVE]);
}

/** 若拖入去重后的 URI 恰好为单个 `.zip` 文件则返回该 URI，否则返回 `undefined`。 */
export function nativeBackupDropUri(uris: string[]): string | undefined {
  const distinct = Array.from(new Set<string>(uris));
  if (distinct.length !== 1) return undefined;
  const uri = distinct[0];
  try {
    const name = uri.startsWith('/') ? uri.slice(uri.lastIndexOf('/') + 1) : new fileUri.FileUri(uri).name;
    return name.toLowerCase().endsWith('.zip') ? uri : undefined;
  } catch {
    return undefined;
  }
}

/** 校验路径中不含控制字符、反斜杠及 `..` 目录穿越段。 */
function safeLocalPath(path: string): boolean {
  return !/[\u0000-\u001f\u007f\\]/.test(path) && !path.split('/').includes('..');
}

/**
 * 校验外部传入的本地文件 URI 是否安全可读（允许安全的 `/storage/...` 路径或非本应用 authority 的 `file://` URI）；
 * 不安全或格式非法时返回空字符串 `''`。
 */
export function localAttachmentUri(value: string, ownBundle: string): string {
  if (typeof value !== 'string' || !value || value.length > MAX_URI_LENGTH ||
    /[\u0000-\u001f\u007f\\]/.test(value)) return '';
  if (value.startsWith('/storage/')) return safeLocalPath(value) ? value : '';
  const parts = /^file:\/\/([a-z0-9._-]*)(\/[^?#\s]+)(?:\?[^#\s]*)?$/i.exec(value);
  if (!parts) return '';
  const authority = parts[1].toLowerCase();
  try {
    const path = decodeURIComponent(parts[2]);
    // Cross-app drag data must never resolve to a path in Nuwa's own sandbox.
    if (!safeLocalPath(path) || (!!authority && authority === ownBundle.toLowerCase()) ||
      ((!authority || authority === 'localhost') && !path.startsWith('/storage/'))) return '';
    return value;
  } catch {
    return '';
  }
}

/** 从 UDMF `FILE_URI` 值对象或原始字符串中提取非文件夹的原始 URI。 */
function fileUriValue(value: unifiedDataChannel.ValueType): string {
  if (typeof value === 'string') return value;
  if (!value || typeof value !== 'object') return '';
  const file = value as uniformDataStruct.FileUri;
  return file.fileType !== TYPES.FOLDER && typeof file.oriUri === 'string' ? file.oriUri : '';
}

/** 按 UDMF 记录主类型或多表示备用 `FILE_URI` 条目提取单条记录的文件 URI（忽略文件夹）。 */
function recordAttachmentUri(record: unifiedDataChannel.UnifiedRecord): string {
  switch (record.getType()) {
    case TYPES.FILE_URI:
    case TYPES.ZIP_ARCHIVE: return fileUriValue(record.getValue());
    case TYPES.FILE: return (record as unifiedDataChannel.File).uri;
    case TYPES.IMAGE: return (record as unifiedDataChannel.Image).imageUri;
    case TYPES.AUDIO: return (record as unifiedDataChannel.Audio).audioUri;
    case TYPES.VIDEO: return (record as unifiedDataChannel.Video).videoUri;
    case TYPES.FOLDER: return '';
  }
  // A newer UDMF record can include a file URI as an alternative to its primary representation.
  if (typeof record.getTypes === 'function' && record.getTypes().includes(TYPES.FILE_URI)) {
    return fileUriValue(record.getEntry(TYPES.FILE_URI));
  }
  return '';
}

/** 从 `UnifiedData` 所有记录中提取通过沙箱边界校验的去重本地附件 URI 列表。 */
export function nativeAttachmentDropUris(data: unifiedDataChannel.UnifiedData, ownBundle: string): string[] {
  const uris = new Set<string>();
  for (const record of data.getRecords()) {
    const uri = localAttachmentUri(recordAttachmentUri(record), ownBundle);
    if (uri) uris.add(uri);
  }
  return Array.from(uris);
}

/**
 * 从 `DragEvent` 读取跨应用拖入的安全附件 URI 列表；针对 UDMF 大载荷未就绪错误（`190001`）自动延迟 1500ms 重试一次。
 */
export async function readNativeAttachmentDrop(event: DragEvent, ownBundle: string): Promise<string[]> {
  let data: UnifiedData;
  try {
    data = event.getData();
  } catch (error) {
    if ((error as BusinessError)?.code !== DATA_NOT_FOUND) throw error as Error;
    // Large drag payloads can reach the destination before UDMF's local data is ready.
    await new Promise<void>((resolve): void => { setTimeout((): void => { resolve(); }, DATA_RETRY_MS); });
    data = event.getData();
  }
  return data ? nativeAttachmentDropUris(data, ownBundle) : [];
}
