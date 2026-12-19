/**
 * 模块职责：HarmonyOS 原生 AVIF 图像与多帧动图渲染组件（`NativeAvifImage`），支持静态首帧 PNG 海报兜底、可见区域按需启停动图播放与高精度时间轴防漂移调度。
 * 调用链与依赖：
 * - 上游：由 `NativeChat.ets`、`NativeCharacterStudioSheets.ets` 等消息气泡、附件缩略图与角色卡片视图挂载；
 * - 下游：调用 C++ NAPI 模块 `libnuwa_avif.so`（`openAvifAnimation` / `readAvifAnimationFrame` / `closeAvifAnimation`）、`@kit.ImageKit`（`createPixelMap`）与 `@kit.BasicServicesKit`（`systemDateTime.getUptime`）。
 * 核心约束：
 * 1. 内存峰值控制：动图绝不预解码全量帧序列，仅在上一帧展示期间单步预解码下一帧（`PreparedFrame`），切换或卸载时立即调用 `PixelMap.release()` 与 `avif.closeAvifAnimation`；
 * 2. 生命周期与竞态隔离：通过递增代数计数器 `generation` 隔离挂载/可见性/路径切换引发的并发协程，过期异步结果一律丢弃并释放；
 * 3. 帧率钳制与时间轴抗抖动：非法或 `< 10ms` 的帧时长统一规整（最小 10ms，缺省 100ms）；基于单调活跃运行时间 `ACTIVE` 维护绝对 `deadline`，解码耗时落后超过一帧周期时自动重锚定时间基准避免追帧快进。
 */
import { systemDateTime } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import avif, { AvifAnimation } from 'libnuwa_avif.so';

const MAX_TIMER_MS = 2147483647;
const DEFAULT_FRAME_DURATION_MS = 100;

/** 规整 AVIF 动图单帧持续时长：有限正数钳制下限为 `10ms`，非正或非有限值回退为默认 `100ms`。 */
export function nativeAvifFrameDuration(durationMs: number): number {
  return Number.isFinite(durationMs) && durationMs > 0 ? Math.max(10, durationMs) : DEFAULT_FRAME_DURATION_MS;
}

/** 已包装为 ArkUI `PixelMap` 的待展示动图单帧结构。 */
interface PreparedFrame {
  pixels: image.PixelMap;
  durationMs: number;
}

/** 读取设备单调递增活跃毫秒时钟（不受系统壁钟跳变影响）。 */
function playbackTime(): number {
  return systemDateTime.getUptime(systemDateTime.TimeType.ACTIVE);
}

/** 安全异步释放 `PixelMap` 原生像素内存。 */
function releasePixels(pixels: image.PixelMap | undefined): void {
  void pixels?.release().catch(() => {});
}

/**
 * 支持可见性感知与多帧 AVIF 流式播放的 ArkUI 图像组件；静态图或未进入视口时回退渲染 `uri`（首帧预览图）。
 */
@Component
export struct NativeAvifImage {
  @Prop uri: string = '';
  @Prop @Watch('syncPlayback') originalPath: string = '';
  @Prop fit: ImageFit = ImageFit.Contain;
  @Prop @Watch('syncPlayback') active: boolean = true;
  @Prop autoHeight: boolean = false;
  @Prop thumbPx: number = 0;
  @State private pixels: image.PixelMap | undefined = undefined;
  private mounted: boolean = false;
  private visible: boolean = false;
  private playbackPath: string = '';
  private generation: number = 0;
  private decoderSession: AvifAnimation | undefined;
  private timer: number = -1;
  private wake?: () => void;

  /** 组件即将挂载时标记活跃态。 */
  aboutToAppear(): void {
    this.mounted = true;
  }

  /** 组件卸载时停止动图协程、关闭底层 `avifDecoder` 并释放当前帧 `PixelMap`。 */
  aboutToDisappear(): void {
    this.mounted = false;
    this.visible = false;
    this.stopPlayback();
    this.showFrame(undefined);
  }

  /** 根据挂载态、视口可见性与 `active`/`originalPath` 属性同步启停动图播放循环。 */
  private syncPlayback(): void {
    const path = this.mounted && this.visible && this.active ? this.originalPath : '';
    if (path === this.playbackPath) return;
    this.stopPlayback();
    this.showFrame(undefined);
    this.playbackPath = path;
    if (path) void this.play(path, this.generation);
  }

  /** 递增播放代数、清理定时器并唤醒阻塞等待协程，同时关闭当前 C++ 动图会话。 */
  private stopPlayback(): void {
    this.playbackPath = '';
    this.generation++;
    clearTimeout(this.timer);
    this.timer = -1;
    const wake = this.wake;
    this.wake = undefined;
    wake?.();
    this.closeAnimation();
  }

  /** 幂等关闭当前持有的原生 `AvifAnimation` 解码会话。 */
  private closeAnimation(): void {
    const animation = this.decoderSession;
    this.decoderSession = undefined;
    if (animation) avif.closeAvifAnimation(animation);
  }

  /** 替换当前展示的 `PixelMap` 并立即释放上一帧位图资源。 */
  private showFrame(pixels: image.PixelMap | undefined): void {
    const previous = this.pixels;
    this.pixels = pixels;
    releasePixels(previous);
  }

  /** 可被 `stopPlayback()` 提前唤醒的单调时钟定时等待器。 */
  private async waitUntil(deadline: number, generation: number): Promise<void> {
    let remaining = Math.ceil(deadline - playbackTime());
    while (remaining > 0 && generation === this.generation) {
      await new Promise<void>((resolve: () => void): void => {
        this.wake = resolve;
        this.timer = setTimeout(resolve, Math.min(remaining, MAX_TIMER_MS));
      });
      remaining = Math.ceil(deadline - playbackTime());
    }
    if (generation === this.generation) {
      this.wake = undefined;
      this.timer = -1;
    }
  }

  /** 异步解码指定索引的动图帧并封装为非预乘 `RGBA_8888` `PixelMap`。 */
  private async readFrame(animation: AvifAnimation, index: number, generation: number): Promise<PreparedFrame | undefined> {
    const frame = await avif.readAvifAnimationFrame(animation, index);
    if (!frame || generation !== this.generation) return undefined;
    const pixels = await image.createPixelMap(frame.rgba, {
      size: { width: frame.width, height: frame.height },
      srcPixelFormat: image.PixelMapFormat.RGBA_8888,
      pixelFormat: image.PixelMapFormat.RGBA_8888,
      alphaType: image.AlphaType.UNPREMUL,
    });
    const durationMs = nativeAvifFrameDuration(frame.durationMs);
    return { pixels: pixels, durationMs: durationMs };
  }

  /** 主播放循环：打开多帧序列并按帧持续时间与 `playCount` 循环调度逐帧解码与上屏，失败时无缝回退至静态海报。 */
  private async play(path: string, generation: number): Promise<void> {
    let next: PreparedFrame | undefined;
    let completed = false;
    try {
      const animation = await avif.openAvifAnimation(path);
      if (!animation) return;
      if (generation !== this.generation || animation.frameCount < 2) {
        avif.closeAvifAnimation(animation);
        return;
      }
      this.decoderSession = animation;
      let index = 0;
      let remainingPlays = animation.playCount;
      let deadline = 0;
      while (generation === this.generation) {
        // Decode only the next frame while its predecessor is on screen.
        next = await this.readFrame(animation, index, generation);
        if (!next || generation !== this.generation) return;
        await this.waitUntil(deadline, generation);
        if (generation !== this.generation) return;
        this.showFrame(next.pixels);
        const now = playbackTime();
        const duration = next.durationMs;
        next = undefined;
        // Preserve the timeline across timer jitter. Rebase if decoding consumes a full display interval.
        const end = deadline + duration;
        deadline = deadline > 0 && end > now ? end : now + duration;
        index++;
        if (index < animation.frameCount) continue;
        if (remainingPlays === 1) {
          completed = true;
          return;
        }
        if (remainingPlays > 1) remainingPlays--;
        index = 0;
      }
    } catch {
      // An unsupported or damaged sequence can still use the supplied poster.
    } finally {
      releasePixels(next?.pixels);
      if (generation === this.generation) {
        this.closeAnimation();
        if (!completed) this.showFrame(undefined);
      }
    }
  }

  build() {
    if (this.autoHeight) {
      Image(this.pixels ?? this.uri)
        .width('100%').objectFit(this.fit).autoResize(false).draggable(false)
        .onVisibleAreaChange([0], (_isExpanding: boolean, ratio: number): void => {
          this.visible = ratio > 0;
          this.syncPlayback();
        })
    } else if (this.thumbPx > 0) {
      // Keep the observer mounted when replacing the poster with a decoded frame.
      Image(this.pixels ?? this.uri)
        .width('100%').height('100%').objectFit(this.fit).autoResize(true).syncLoad(false)
        .sourceSize({ width: this.thumbPx, height: this.thumbPx })
        .interpolation(ImageInterpolation.Medium).draggable(false)
        .onVisibleAreaChange([0], (_isExpanding: boolean, ratio: number): void => {
          this.visible = ratio > 0;
          this.syncPlayback();
        })
    } else {
      Image(this.pixels ?? this.uri)
        .width('100%').height('100%').objectFit(this.fit).autoResize(true).syncLoad(false).draggable(false)
        .onVisibleAreaChange([0], (_isExpanding: boolean, ratio: number): void => {
          this.visible = ratio > 0;
          this.syncPlayback();
        })
    }
  }
}
