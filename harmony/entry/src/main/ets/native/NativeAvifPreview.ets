/**
 * 模块职责：AVIF 图像首帧静态 PNG 预览图（`.avif-preview.png`）异步生成、并发去重串行化与原子落盘模块。
 * 调用链与依赖：
 * - 上游：由 `NativeChatAttachments.ets`、`NativeCharacterStudioStorage.ets`、`NativeChatBackup.ets` 等在导入或恢复 `.avif` 资源时调用；
 * - 下游：调用 `libnuwa_avif.so`（`decodeAvif`）、`@kit.ImageKit`（`createPixelMap` + `ImagePacker.packToFile`）与 `@kit.CoreFileKit`（`fileIo`）。
 * 核心约束：
 * 1. 全局单槽串行队列（`previewQueue`）+ 同路径 Promise 去重（`pendingPreviews`）：每帧完整 RGBA 最高可达 64MB，串行化解码与 PNG 编码以防多张大图并发导致 OOM；
 * 2. 原子写入与孤儿清理：先写入随机 UUID `.tmp` 临时文件并 `fsync`，再 `rename` 为正式预览路径；重命名前后均复查原图是否仍存在，若解码期间原图已被删除则自动清理生成的预览图避免残留孤儿文件。
 */
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import avif from 'libnuwa_avif.so';

const MAX_AVIF_SIDE = 8192;
const MAX_AVIF_PIXELS = 16 * 1024 * 1024;
/** AVIF 静态首帧预览图在原路径后追加的标准后缀名。 */
export const NATIVE_AVIF_PREVIEW_SUFFIX = '.avif-preview.png';
const pendingPreviews = new Map<string, Promise<boolean>>();
let previewQueue: Promise<void> = Promise.resolve();

/** 同步检查给定 AVIF 原图旁是否已存在非空的首帧 PNG 预览文件；存在则返回预览路径，否则返回 `''`。 */
export function existingNativeAvifPreview(originalPath: string): string {
  const preview = originalPath + NATIVE_AVIF_PREVIEW_SUFFIX;
  try {
    if (fileIo.accessSync(preview)) {
      const stat = fileIo.statSync(preview);
      if (stat.isFile() && stat.size > 0) return preview;
    }
  } catch {
    // A preview is optional and can be removed together with its original.
  }
  return '';
}

/**
 * 解码 AVIF 首帧并原子打包输出为 PNG 预览文件；严格校验像素尺寸边界并在 `finally` 中释放临时文件、`PixelMap` 与 `ImagePacker`。
 */
async function decodeAndPack(originalPath: string, previewPath: string): Promise<boolean> {
  const cached = await fileIo.stat(previewPath).catch((): fileIo.Stat | undefined => undefined);
  if (cached?.isFile() && cached.size > 0) return true;

  let pixels: image.PixelMap | undefined;
  let packer: image.ImagePacker | undefined;
  let temporary = '';
  try {
    const frame = await avif.decodeAvif(originalPath);
    if (!frame) return false;
    const width = frame.width;
    const height = frame.height;
    const rgba = frame.rgba;
    if (!Number.isSafeInteger(width) || !Number.isSafeInteger(height) || width < 1 || height < 1 ||
      Math.max(width, height) > MAX_AVIF_SIDE || width * height > MAX_AVIF_PIXELS || rgba.byteLength !== width * height * 4) {
      return false;
    }
    pixels = await image.createPixelMap(rgba, {
      size: { width: width, height: height },
      srcPixelFormat: image.PixelMapFormat.RGBA_8888,
      pixelFormat: image.PixelMapFormat.RGBA_8888,
      alphaType: image.AlphaType.UNPREMUL,
    });
    packer = image.createImagePacker();
    temporary = previewPath + '.' + util.generateRandomUUID(true) + '.tmp';
    const file = await fileIo.open(temporary, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      await packer.packToFile(pixels, file.fd, { format: 'image/png', quality: 100 });
      if ((await fileIo.stat(file.fd)).size <= 0) return false;
      await fileIo.fsync(file.fd);
    } finally {
      await fileIo.close(file);
    }
    if (!(await fileIo.stat(originalPath)).isFile()) return false;
    await fileIo.rename(temporary, previewPath);
    temporary = '';
    // The original may be deleted while the software decoder is running.
    const original = await fileIo.stat(originalPath).catch((): fileIo.Stat | undefined => undefined);
    if (!original?.isFile()) {
      await fileIo.unlink(previewPath).catch(() => {});
      return false;
    }
    return true;
  } finally {
    if (temporary) await fileIo.unlink(temporary).catch(() => {});
    await pixels?.release().catch(() => {});
    await packer?.release().catch(() => {});
  }
}

/**
 * 调度生成指定 AVIF 原图的 PNG 首帧预览：相同 `previewPath` 共享在途 Promise，不同任务通过全局单槽队列串行执行以抑制内存峰值。
 */
export function writeNativeAvifPreview(originalPath: string, previewPath: string): Promise<boolean> {
  const pending = pendingPreviews.get(previewPath);
  if (pending) return pending;
  // Each decode can hold a full RGBA frame. Share one decode-and-pack slot across callers.
  const operation = previewQueue.then(async (): Promise<boolean> => {
    try {
      return await decodeAndPack(originalPath, previewPath);
    } catch {
      return false;
    } finally {
      pendingPreviews.delete(previewPath);
    }
  });
  pendingPreviews.set(previewPath, operation);
  previewQueue = operation.then((): void => {});
  return operation;
}
