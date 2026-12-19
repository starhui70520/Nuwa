/**
 * 模块职责：基于多模态视觉大模型的角色卡图片智能识别提取模块（“AI 识图建卡”），包含隐私脱敏重编码、目标域名确认与结构化角色草稿解析。
 * 调用链与依赖：
 * - 上游：由 `NativeCharacterStudioSheets.ets` / `NativeChat.ets` 中的图片建卡流程调用；
 * - 下游：依赖 `@kit.ImageKit`、`./NativeCharacterStudio`（提示词与 JSON 解析）、`./NativeChatAttachments`（图片魔数与 EXIF 方向校正）、`./NativeChatClient` 与 `./NativeModelRoute`。
 * 核心约束：
 * 1. 隐私元数据强制剥离：`visionJpeg` 必须按 `[1568, 1176, 784]` 阶梯分辨率重新解码旋转并以 `needsPackProperties: false` 重编码为 `<= 4 MiB` 的纯净 JPEG（剥离原始 EXIF/GPS 等私密元数据）；若解码或编码失败绝不回退发送用户原图字节；
 * 2. 透明外发授权：`nativeVisionDestination` 仅提取真实目标主机与端口（绝不暴露 API 路径、查询串或密钥），并在外发前经 `confirm(destination)` 取得用户显式确认；
 * 3. 单次导入一致性：全链路高频检查 `current()` 取消谓词，要求模型完整正常结束（`stopReason === 'end_turn'`），成功后将用户原始高清图片字节回填为草稿头像。
 */
import { url, util } from '@kit.ArkTS';
import { image } from '@kit.ImageKit';
import { buildVisionExtractionPrompts, ImportedCharacterDraft, parseAiVisionCardJson } from './NativeCharacterStudio';
import {
  attachmentUploadImageMime, MAX_UPLOAD_DECODE_SIDE, orientUploadPixels, uploadOrientation,
} from './NativeChatAttachments';
import {
  DEEPSEEK_ACCOUNT_ORIGIN, NativeChatClient, NativeChatConfig, NativeChatFileRef, NativeChatMessage,
} from './NativeChatClient';
import { canRequestNativeModel, nativeAuxiliaryRoute } from './NativeModelRoute';

const MAX_VISION_BYTES: number = 4 * 1024 * 1024;
const VISION_SIDES: number[] = [1568, 1176, 784];

/** 识别视觉识图支持的输入图片 MIME（仅限 `image/png`、`image/webp`、`image/jpeg`，不支持时返回 `''`）。 */
export function nativeVisionImageMime(bytes: Uint8Array): string {
  const mime = attachmentUploadImageMime(bytes);
  return mime === 'image/png' || mime === 'image/webp' || mime === 'image/jpeg' ? mime : '';
}

/** 提取视觉请求即将发往的目标 `host[:port]` 供隐私确认弹窗展示（屏蔽路径、参数与凭据；路由不可用或不安全时返回 `''`）。 */
export function nativeVisionDestination(config: NativeChatConfig): string {
  if (!canRequestNativeModel(config)) return '';
  try {
    const endpoint = url.URL.parseURL(config.accountToken ? DEEPSEEK_ACCOUNT_ORIGIN : config.baseUrl.trim());
    if (endpoint.username || endpoint.password || endpoint.hash || !endpoint.hostname ||
      (endpoint.protocol !== 'https:' && (endpoint.protocol !== 'http:' || !!config.apiKey))) return '';
    return endpoint.host;
  } catch {
    return '';
  }
}

/** 判断两次会话配置的模型协议、模型名、端点与鉴权凭据是否指向同一视觉路由（用于检测确认期间渠道被切换）。 */
export function sameNativeVisionRoute(first: NativeChatConfig, current: NativeChatConfig): boolean {
  return first.protocol === current.protocol && first.model === current.model && first.baseUrl === current.baseUrl &&
    first.accountToken === current.accountToken && first.apiKey === current.apiKey;
}

/**
 * 将输入图片按阶梯尺寸降采样、校正 EXIF 朝向并剥离元数据重编码为不超过 4MiB 的合规 JPEG（校验 SOI/EOI `0xFFD9` 结尾）。
 */
async function visionJpeg(bytes: Uint8Array, mime: string, current: () => boolean): Promise<Uint8Array | undefined> {
  const input = bytes.byteLength === bytes.buffer.byteLength ? bytes.buffer as ArrayBuffer :
    bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
  const source = image.createImageSource(input);
  try {
    const size = (await source.getImageInfo()).size;
    const side = Math.max(size.width, size.height);
    if (!Number.isSafeInteger(size.width) || !Number.isSafeInteger(size.height) ||
      size.width < 1 || size.height < 1 || side > MAX_UPLOAD_DECODE_SIDE) throw new Error('VISION_SIZE');
    const orientation = await uploadOrientation(source, mime);
    for (let i = 0; i < VISION_SIDES.length; i++) {
      if (!current()) return undefined;
      const scale = Math.min(1, VISION_SIDES[i] / side);
      const target: image.Size = {
        width: Math.max(1, Math.floor(size.width * scale)),
        height: Math.max(1, Math.floor(size.height * scale)),
      };
      const pixels = await source.createPixelMap({ desiredSize: target, editable: orientation > 1 });
      try {
        const decoded = (await pixels.getImageInfo()).size;
        if (decoded.width < 1 || decoded.height < 1 || Math.max(decoded.width, decoded.height) > VISION_SIDES[i]) {
          throw new Error('VISION_DECODE');
        }
        if (orientation > 1) await orientUploadPixels(pixels, target, orientation);
        if (!current()) return undefined;
        const packer = image.createImagePacker();
        try {
          const encoded = await packer.packToData(pixels, {
            format: 'image/jpeg', quality: 90 - i * 8, needsPackProperties: false,
          });
          if (encoded.byteLength > MAX_VISION_BYTES) continue;
          const result = new Uint8Array(encoded);
          if (nativeVisionImageMime(result) !== 'image/jpeg' || result[result.length - 2] !== 0xff ||
            result[result.length - 1] !== 0xd9) throw new Error('VISION_ENCODE');
          return result;
        } catch {
          throw new Error('VISION_ENCODE');
        } finally {
          await packer.release().catch(() => {});
        }
      } finally {
        await pixels.release().catch(() => {});
      }
    }
    throw new Error('VISION_SIZE');
  } finally {
    await source.release().catch(() => {});
  }
}

/**
 * 执行完整的 AI 识图建卡流程：校验图片与目标端点 -> 请求用户确认目标主机 -> 剥离 EXIF 压缩编码 -> 发送视觉提示词并流式接收 JSON -> 解析角色卡草稿并挂载原图头像。
 */
export async function extractNativeVisionCard(bytes: Uint8Array, config: NativeChatConfig, client: NativeChatClient,
  confirm: (host: string) => Promise<boolean>, current: () => boolean): Promise<ImportedCharacterDraft | undefined> {
  const mime = nativeVisionImageMime(bytes);
  const destination = nativeVisionDestination(config);
  if (!destination || !mime) throw new Error('VISION_INPUT');
  if (!current() || !await confirm(destination) || !current()) return undefined;
  const jpeg = await visionJpeg(bytes, mime, current);
  if (!jpeg || !current()) return undefined;
  const prompts = buildVisionExtractionPrompts();
  const file: NativeChatFileRef = {
    serverId: '', isImage: true, name: 'character.jpg',
    dataUrl: 'data:image/jpeg;base64,' + new util.Base64Helper().encodeToStringSync(jpeg),
  };
  const message: NativeChatMessage = { role: 'user', content: prompts.user, files: [file] };
  let text = '';
  const result = await client.send(nativeAuxiliaryRoute(config, prompts.system), [message], (delta: string): void => {
    text += delta;
  });
  if (!current()) return undefined;
  if (result.stopReason !== 'end_turn') throw new Error('VISION_INCOMPLETE');
  const draft = parseAiVisionCardJson(text);
  if (!draft) throw new Error('VISION_EMPTY');
  draft.avatarImageBytes = bytes;
  draft.avatarExt = mime === 'image/png' ? 'png' : (mime === 'image/webp' ? 'webp' : 'jpg');
  return draft;
}
