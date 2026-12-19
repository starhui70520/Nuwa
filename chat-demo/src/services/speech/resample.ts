/**
 * @fileoverview 跨音频帧无余数丢失的流式线性时间窗口重采样器。
 *
 * 模块职责：
 * - 将任意设备硬件输入采样率（如 44.1kHz / 48kHz）的 `Float32Array` 音频分块按比例积分平均降采样（或升采样）至目标采样率（16kHz）。
 *
 * 调用链与依赖：
 * - 上游：`./recorder.ts`（`startRecording` 实时音频处理回调）；
 * - 下游：无外部依赖。
 *
 * 核心约束：
 * - 闭包内跨分块保留窗口累计进度 `filled` 与加权和 `sum`，彻底消除分块边界截断导致的长录音累计时长漂移；
 * - 输入输出采样率相等时返回输入切片副本，避免引用复用被底层音频缓冲区覆写。
 */

/** 按实际采样率累计每个目标采样窗口，分块边界不丢余数，避免长录音时长漂移。 */
export const createResampler = (inputRate: number, outputRate: number) => {
  if (
    !Number.isFinite(inputRate) ||
    inputRate <= 0 ||
    !Number.isFinite(outputRate) ||
    outputRate <= 0
  ) {
    throw new Error('Invalid recording sample rate')
  }
  let filled = 0
  let sum = 0
  return (input: Float32Array): Float32Array => {
    if (inputRate === outputRate) {
      return input.slice()
    }
    const output = new Float32Array(Math.floor((input.length * outputRate + filled) / inputRate))
    let i = 0
    for (const value of input) {
      let remaining = outputRate
      while (remaining > 0) {
        const take = Math.min(inputRate - filled, remaining)
        sum += value * take
        filled += take
        remaining -= take
        if (filled >= inputRate) {
          output[i++] = sum / inputRate
          sum = 0
          filled = 0
        }
      }
    }
    return output
  }
}
