/**
 * 模块职责：读取用户选择的本地头像图片 URI，执行居中正方形裁剪、最长边 512px 缩放与 JPEG（质量 85）重编码，并在图像解码不支持时安全回退至按显式偏移读取原始文件字节。
 * 调用链与依赖：上游由账户资料设置页选择新头像后调用，产出的 `NativeRankChordAvatar` 传入 `NativeRankChordController.uploadAvatar`；下游依赖 `@kit.CoreFileKit` `fileIo` 与 `@kit.ImageKit` `image`。
 * 核心约束：
 * 1. 严格 2 MiB 体积上限：无论是重编码产物还是原始字节兜底，超出 `2 * 1024 * 1024` 字节或 0 字节一律返回 `null` 由上层提示超限。
 * 2. Native 句柄与文件偏移安全：`ImageSource`、`PixelMap`、`ImagePacker` 必须在多层 `finally` 中逐一 `release()` 防 Native 图像内存泄漏；解码失败回退读取同一 `fd` 时必须显式传入 `{ offset }` 从 0 开始分块读满 `stat.size`，防止因解码器已推进文件游标而上传残缺头部。
 */
import { fileIo } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';

const MAX_BYTES: number = 2 * 1024 * 1024;

/** 准备上传至 RankChord 账户服务的头像二进制数据与 MIME 类型。 */
export interface NativeRankChordAvatar {
  bytes: ArrayBuffer;
  mime: string;
}

async function encodeAvatar(fd: number): Promise<ArrayBuffer> {
  const source = image.createImageSource(fd);
  try {
    const info = await source.getImageInfo();
    const w = info.size.width;
    const h = info.size.height;
    const side = Math.min(w, h);
    if (side <= 0) throw new Error('Invalid image dimensions');
    const target = Math.min(512, side);
    const pixels = await source.createPixelMap({
      desiredRegion: {
        size: { width: side, height: side },
        x: Math.floor((w - side) / 2),
        y: Math.floor((h - side) / 2),
      },
      desiredSize: { width: target, height: target },
    });
    try {
      const packer = image.createImagePacker();
      try {
        return await packer.packToData(pixels, { format: 'image/jpeg', quality: 85 });
      } finally {
        await packer.release().catch(() => {});
      }
    } finally {
      await pixels.release().catch(() => {});
    }
  } finally {
    await source.release().catch(() => {});
  }
}

/**
 * 打开给定图片 URI 并将其居中裁剪压缩为 `<= 512x512` 的头像字节流（超出 2 MiB 返回 `null`，文件无法打开或读取残缺时抛出中文提示异常）。
 */
export async function readNativeRankChordAvatar(uri: string): Promise<NativeRankChordAvatar | null> {
  let file: fileIo.File;
  try {
    file = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
  } catch {
    throw new Error('头像文件无法打开，请重新选择');
  }
  try {
    try {
      const encoded = await encodeAvatar(file.fd);
      if (encoded.byteLength <= 0 || encoded.byteLength > MAX_BYTES) return null;
      return { bytes: encoded, mime: 'image/jpeg' };
    } catch {
      // Decoding may already have advanced the same descriptor. Never upload an incomplete buffer.
      const stat = await fileIo.stat(file.fd);
      if (!Number.isSafeInteger(stat.size) || stat.size <= 0 || stat.size > MAX_BYTES) return null;
      const bytes = new ArrayBuffer(stat.size);
      const view = new Uint8Array(bytes);
      let offset = 0;
      while (offset < stat.size) {
        const chunk = new ArrayBuffer(Math.min(256 * 1024, stat.size - offset));
        const n = await fileIo.read(file.fd, chunk, { offset: offset });
        if (!Number.isSafeInteger(n) || n <= 0 || n > chunk.byteLength) throw new Error('头像文件读取不完整，请重新选择');
        view.set(new Uint8Array(chunk, 0, n), offset);
        offset += n;
      }
      const path = uri.toLowerCase().split('?')[0];
      const mime = path.endsWith('.png') ? 'image/png' : (path.endsWith('.webp') ? 'image/webp' : 'image/jpeg');
      return { bytes: bytes, mime: mime };
    }
  } catch {
    throw new Error('头像文件读取不完整，请重新选择');
  } finally {
    try { await fileIo.close(file); } catch {}
  }
}
