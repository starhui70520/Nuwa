/**
 * 模块职责：`libnuwa_avif.so` C++ NAPI 原生模块的 ArkTS 类型声明文件，定义静态 AVIF 与多帧 AVIF 动图按需解码契约。
 * 调用链与依赖：上游供 `NativeAvifImage.ets` 与 `NativeAvifPreview.ets` 通过 `import nuwaAvif from 'libnuwa_avif.so'` 调用；下游对应 `AvifDecoder.cpp` 导出的 NAPI 符号。
 * 核心约束：
 * 1. `rgba` 缓冲区为紧凑排列的 8-bit 直通 Alpha（Straight Alpha）RGBA `ArrayBuffer`，由 NAPI External ArrayBuffer 托管底层 C++ 堆内存并在 GC 时自动释放；
 * 2. 同一 `AvifAnimation` 句柄同一时刻仅允许存在一个未完成的 `readAvifAnimationFrame` 异步任务（底层通过转移 `avifDecoder` 所有权防并发竞态）；
 * 3. 组件卸载或停止播放时必须显式调用 `closeAvifAnimation` 以异步销毁底层 `avifDecoder`，避免依赖 GC 终结器在主线程同步释放；
 * 4. 除创建 Promise 对象自身失败外，非法路径、超尺寸上限（单边 8192 / 总像素 16MP / 文件 64MB）或解码失败均 resolve 为 `null`。
 */

/** 单帧 AVIF 解码后的 RGBA 像素载荷。 */
export interface AvifFrame {
  /** 应用完 `clap` / `irot` / `imir` 变换后的输出图像宽度（像素）。 */
  width: number;
  /** 应用完 `clap` / `irot` / `imir` 变换后的输出图像高度（像素）。 */
  height: number;
  /** 紧凑排列的 8-bit 直通 Alpha（Straight Alpha）RGBA 字节缓冲区。 */
  rgba: ArrayBuffer;
}

/** 已打开的多帧 AVIF 动图原生句柄（底层通过 NAPI Type Tag 与 `napi_wrap` 绑定 C++ `Animation` 实例）。 */
export interface AvifAnimation {
  /** 动图轨道总帧数（恒大于 1）。 */
  readonly frameCount: number;
  /** 完整播放次数；`0` 表示无限循环播放。 */
  readonly playCount: number;
}

/** AVIF 动图单帧解码结果，包含帧像素与该帧展示时长。 */
export interface AvifAnimationFrame extends AvifFrame {
  /** 从 AVIF 媒体轨道提取的当前帧持续时间（毫秒）。 */
  durationMs: number;
}

/** `libnuwa_avif.so` 暴露给 ArkTS 的 AVIF 异步解码接口集合。 */
interface NuwaAvif {
  /** 异步解码指定沙箱绝对路径的首帧 AVIF 图像并按序应用显示变换（`clap` -> `irot` -> `imir`）；失败或超限时返回 `null`。 */
  decodeAvif(path: string): Promise<AvifFrame | null>;
  /** 异步打开多帧 AVIF 序列文件以供逐帧按需解码；若非有效多帧序列或超限则返回 `null`。 */
  openAvifAnimation(path: string): Promise<AvifAnimation | null>;
  /** 按零基帧索引异步解码动图帧；同一 `AvifAnimation` 实例不可并发发起多个读取请求。 */
  readAvifAnimationFrame(animation: AvifAnimation, index: number): Promise<AvifAnimationFrame | null>;
  /** 标记动图关闭并在后台线程销毁底层解码器；若当前有挂起帧读取，将在其完成回调中丢弃结果并释放解码器。 */
  closeAvifAnimation(animation: AvifAnimation): void;
}

declare const nuwaAvif: NuwaAvif;
export default nuwaAvif;
