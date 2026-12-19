/**
 * 模块职责：HarmonyOS 原生内嵌相机拍摄会话生命周期管理、相机帧缓冲安全深拷贝以及拍摄原图 `<= 2560px` 降采样落盘模块。
 * 调用链与依赖：
 * - 上游：由 `NativeChat.ets` 内嵌拍照面板（取景预览、拍照捕获、取消关闭与转附件导入）调用；
 * - 下游：依赖 `@kit.CameraKit`、`@kit.ImageKit`（`ImageSource` / `PixelMap` / `ImagePacker`）与 `@kit.CoreFileKit`（`fileIo` / `fileUri`）。
 * 核心约束：
 * 1. 驱动内存所有权隔离：`copyNativeCameraJpeg` 必须在 `finally` 调用 `main.release()` 与 `photo.release()` 之前使用 `.slice(0)` 深拷贝 JPEG `ArrayBuffer`，取消任务时传 `read = false` 仅执行硬件缓冲区释放；
 * 2. 尺寸与画质平衡：长边超过 `2560px`（`MAX_CAPTURE_DIMENSION`）的拍摄原图按比例缩放并以 JPEG `quality: 86` 重新编码写入 `cacheDir`，否则直接重命名保留原始 JPEG，异常兜底释放所有 `ImageSource`/`PixelMap`/`ImagePacker` 句柄；
 * 3. 幂等硬件释放：`NativeCameraResources.release()` 先摘除实例引用再逐项容错关闭监听、会话、输入与输出流，调用方在 `start()` 因 `!current()` 提前返回时亦必须负责调用 `release()` 回收半初始化设备句柄。
 */
import { common } from '@kit.AbilityKit';
import { camera } from '@kit.CameraKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';

const MAX_CAPTURE_DIMENSION = 2560;

/** 拍摄并落盘至 `cacheDir` 后的相机照片临时文件信息。 */
export interface NativeCapturedCameraPhoto {
  id: string;
  filePath: string;
  previewUri: string;
}

/** 幂等删除已拍摄但被用户丢弃或已转存完毕的相机缓存照片文件。 */
export async function cleanupCapturedCameraPhoto(photo: NativeCapturedCameraPhoto | null): Promise<void> {
  if (!photo || !photo.filePath) {
    return;
  }
  await fileIo.unlink(photo.filePath).catch((): void => {});
}

/**
 * 将相机捕获的原始 JPEG `ArrayBuffer` 刷盘至 `cacheDir`，并在长边超过 `2560px` 时解码缩放重打包为高画质 JPEG。
 */
export async function saveAndDownscaleCapturedJpeg(
  context: common.UIAbilityContext,
  rawBuffer: ArrayBuffer
): Promise<NativeCapturedCameraPhoto | null> {
  if (!rawBuffer || rawBuffer.byteLength <= 0) {
    return null;
  }
  const stamp = Date.now().toString() + '_' + Math.floor(Math.random() * 100000).toString();
  const rawPath = context.cacheDir + '/inline_raw_' + stamp + '.jpg';
  const finalPath = context.cacheDir + '/camera_' + stamp + '.jpg';

  try {
    const rawFile = await fileIo.open(rawPath, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      let offset = 0;
      while (offset < rawBuffer.byteLength) {
        const written = await fileIo.write(rawFile.fd, offset ? rawBuffer.slice(offset) : rawBuffer);
        if (written <= 0 || written > rawBuffer.byteLength - offset) throw new Error('Incomplete camera capture');
        offset += written;
      }
      await fileIo.fsync(rawFile.fd);
    } finally {
      await fileIo.close(rawFile);
    }
  } catch (error) {
    await fileIo.unlink(rawPath).catch((): void => {});
    throw error as Error;
  }

  let source: image.ImageSource | undefined;
  let pixels: image.PixelMap | undefined;
  let packer: image.ImagePacker | undefined;
  try {
    source = image.createImageSource(rawPath);
    const info = await source.getImageInfo();
    const w = info.size.width;
    const h = info.size.height;
    if (w > 0 && h > 0 && Math.max(w, h) > MAX_CAPTURE_DIMENSION) {
      const scale = MAX_CAPTURE_DIMENSION / Math.max(w, h);
      const targetSize: image.Size = {
        width: Math.max(1, Math.floor(w * scale)),
        height: Math.max(1, Math.floor(h * scale)),
      };
      const decodeOpts: image.DecodingOptions = { desiredSize: targetSize };
      pixels = await source.createPixelMap(decodeOpts);
      packer = image.createImagePacker();
      const outFile = await fileIo.open(
        finalPath,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC
      );
      try {
        const packOpts: image.PackingOption = { format: 'image/jpeg', quality: 86 };
        await packer.packToFile(pixels, outFile.fd, packOpts);
        await fileIo.fsync(outFile.fd);
      } finally {
        await fileIo.close(outFile);
      }
      await fileIo.unlink(rawPath).catch((): void => {});
      return {
        id: stamp,
        filePath: finalPath,
        previewUri: fileUri.getUriFromPath(finalPath),
      };
    }
  } catch {
    await fileIo.unlink(finalPath).catch((): void => {});
  } finally {
    await pixels?.release().catch((): void => {});
    await source?.release().catch((): void => {});
    await packer?.release().catch((): void => {});
  }

  // Fallback: keep raw JPEG file directly when already <= MAX_CAPTURE_DIMENSION
  try {
    await fileIo.rename(rawPath, finalPath);
    return {
      id: stamp,
      filePath: finalPath,
      previewUri: fileUri.getUriFromPath(finalPath),
    };
  } catch {
    return {
      id: stamp,
      filePath: rawPath,
      previewUri: fileUri.getUriFromPath(rawPath),
    };
  }
}

/**
 * 从 `camera.Photo` 提取并深拷贝 JPEG 字节缓冲区，无论成功、取消（`read === false`）或异常均确保释放底层 `main` 与 `photo` 原生图像资源。
 */
export async function copyNativeCameraJpeg(photo: camera.Photo, read: boolean): Promise<ArrayBuffer | undefined> {
  try {
    const main = photo.main;
    if (!main) return undefined;
    try {
      if (!read) return undefined;
      const component = await main.getComponent(image.ComponentType.JPEG);
      return component?.byteBuffer?.slice(0);
    } finally {
      try { await main.release(); } catch {}
    }
  } finally {
    try { await photo.release(); } catch {}
  }
}

/**
 * 相机输入流、XComponent 预览输出流、拍照输出流与 `PhotoSession` 的生命周期聚合托管器，支持异步启动中断与幂等全量释放。
 */
export class NativeCameraResources {
  private input?: camera.CameraInput;
  private preview?: camera.PreviewOutput;
  photo?: camera.PhotoOutput;
  session?: camera.PhotoSession;

  /** 打开摄像头输入、绑定预览 Surface 与拍照监听并提交启动 `PhotoSession`；抛错时自动执行全量回滚释放。 */
  async start(manager: camera.CameraManager, device: camera.CameraDevice, preview: camera.Profile, photo: camera.Profile,
    surface: string, listen: (output: camera.PhotoOutput) => void, current: () => boolean): Promise<void> {
    try {
      this.input = manager.createCameraInput(device);
      await this.input.open();
      if (!current()) return;
      this.preview = manager.createPreviewOutput(preview, surface);
      this.photo = manager.createPhotoOutput(photo);
      listen(this.photo);
      this.session = manager.createSession(camera.SceneMode.NORMAL_PHOTO) as camera.PhotoSession;
      this.session.beginConfig();
      this.session.addInput(this.input);
      this.session.addOutput(this.preview);
      this.session.addOutput(this.photo);
      await this.session.commitConfig();
      if (current()) await this.session.start();
    } catch (error) {
      await this.release();
      throw error as Error;
    }
  }

  /** 幂等卸载 `photoAvailable` 监听并按序停止和释放会话、摄像头输入与预览/拍照输出流。 */
  async release(): Promise<void> {
    const input = this.input;
    const preview = this.preview;
    const photo = this.photo;
    const session = this.session;
    this.input = undefined;
    this.preview = undefined;
    this.photo = undefined;
    this.session = undefined;
    try { photo?.off('photoAvailable'); } catch {}
    try { await session?.stop(); } catch {}
    try { await input?.close(); } catch {}
    try { await preview?.release(); } catch {}
    try { await photo?.release(); } catch {}
    try { await session?.release(); } catch {}
  }
}
