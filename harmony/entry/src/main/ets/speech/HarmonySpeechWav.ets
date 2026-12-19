/**
 * 模块职责：HarmonyOS 语音识别（ASR）统一采样规格常量与 44 字节标准 RIFF WAVE（16kHz 单声道 16-bit 小端 PCM）容器封装器。
 * 调用链与依赖：
 * - 上游：由 `HarmonySpeechRecognition.ets`（云端 WAV 上传编码）、`HarmonyOfflineEnglish.ets` 与 `HarmonyOfflineEnglishWorker.ets` 引用；
 * - 下游：无外部模块依赖（纯二进制 `ArrayBuffer` / `DataView` 操作）。
 * 核心约束：单次录音采样率固定为 `16000 Hz`，最大时长 `120 秒`（对应 `3,840,000` 字节 PCM）；`encodeHarmonySpeechWav` 自动向下偶对齐字节数以防半采样污染 RIFF `data` 块长度。
 */
/** 语音识别标准采样率（16,000 Hz）。 */
export const HARMONY_ASR_SAMPLE_RATE = 16000;
/** 单次语音识别最大允许录音秒数（120 秒）。 */
export const HARMONY_ASR_MAX_SECONDS = 120;
/** 单次语音识别最大原始 S16LE 单声道 PCM 字节数（3,840,000 字节）。 */
export const HARMONY_ASR_MAX_BYTES = HARMONY_ASR_SAMPLE_RATE * 2 * HARMONY_ASR_MAX_SECONDS;

/** 将 16kHz 单声道 16-bit 小端有符号 PCM 采样字节流封装为带 44 字节 RIFF/WAVE 头部的 `ArrayBuffer`。 */
export function encodeHarmonySpeechWav(samples: Uint8Array): ArrayBuffer {
  // Every sample is signed 16-bit little-endian PCM on one channel.
  const sampleBytes = samples.length - samples.length % 2;
  const wav = new ArrayBuffer(44 + sampleBytes);
  const header = new DataView(wav);
  header.setUint32(0, 0x52494646);
  header.setUint32(4, wav.byteLength - 8, true);
  header.setUint32(8, 0x57415645);
  header.setUint32(12, 0x666d7420);
  header.setUint32(16, 16, true);
  header.setUint16(20, 1, true);
  header.setUint16(22, 1, true);
  header.setUint32(24, HARMONY_ASR_SAMPLE_RATE, true);
  header.setUint32(28, HARMONY_ASR_SAMPLE_RATE * 2, true);
  header.setUint16(32, 2, true);
  header.setUint16(34, 16, true);
  header.setUint32(36, 0x64617461);
  header.setUint32(40, sampleBytes, true);
  new Uint8Array(wav, 44).set(samples.subarray(0, sampleBytes));
  return wav;
}
