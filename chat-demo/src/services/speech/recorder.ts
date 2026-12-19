/**
 * @fileoverview 麦克风音频采集、实时重采样与 16kHz 单声道 16-bit PCM WAV 编码器。
 *
 * 模块职责：
 * - 在 Android 原生端前置申请麦克风权限后通过 `navigator.mediaDevices.getUserMedia` 获取音频流；
 * - 串联 `AnalyserNode`（供波形可视化读取）与 `ScriptProcessorNode`，将硬件原生采样率实时重采样至 ASR 标准 16,000 Hz；
 * - 达到 120 秒单次上限时触发 `onLimit` 回调，并在 `stop()` 时封装 RIFF/WAVE 头输出 `audio/wav` Blob。
 *
 * 调用链与依赖：
 * - 上游：聊天输入框语音输入组件（云端 ASR 录音分支）；
 * - 下游：`./resample.js`（`createResampler`）、`../nativeBridge.js`（`ensureMicrophonePermission`）。
 *
 * 核心约束与资源安全边界：
 * - 无论初始化半途抛错、正常 `stop()` 还是用户 `cancel()`，`release()` 必须幂等断开全部 WebAudio 节点、停止所有 `MediaStreamTrack` 并关闭 `AudioContext`，严禁遗留麦克风占用指示灯；
 * - WebKit 要求 `AnalyserNode` 与 `ScriptProcessorNode` 连通至 `context.destination` 才会持续驱动采样回调，且异步权限等待后须显式检查并 `resume()` 挂起的 `AudioContext`。
 */
import { createResampler } from './resample.js'
import { DeepSeekMigration, isNativeAndroid } from '../nativeBridge.js'

/**
 * 录音并编码为 ASR 接受的 WAV（单声道、16-bit PCM、16kHz）。
 *
 * 使用设备默认 AudioContext，按实际采样率重采样，避免设备拒绝指定的采样率。
 * 录音处理在页面内完成。
 */
export const SAMPLE_RATE = 16000
/** ASR 单次时长上限 120 秒 */
export const MAX_SECONDS = 120

const BUFFER_SIZE = 4096

/** 活动录音会话句柄：提供停止封装 WAV、放弃释放麦克风与只读频谱分析节点。 */
export type Recording = {
  /** 停止录音并返回 WAV；没有采到声音时返回 null */
  stop: () => Promise<Blob | null>
  /** 放弃录音，释放麦克风 */
  cancel: () => void
  /** 频谱分析节点，只读，使用设备采样率 */
  analyser: AnalyserNode
}

/** 开始录音；到达时长上限时调用 onLimit，由调用方决定何时 stop */
export const startRecording = async (onLimit: () => void): Promise<Recording> => {
  if (isNativeAndroid()) {
    const permission = await DeepSeekMigration.ensureMicrophonePermission()
    if (!permission.granted) {
      throw new DOMException('Microphone permission denied', 'NotAllowedError')
    }
  }
  const stream = await navigator.mediaDevices.getUserMedia({
    audio: { channelCount: 1, echoCancellation: true, noiseSuppression: true },
  })
  let context: AudioContext | undefined
  let source: MediaStreamAudioSourceNode | undefined
  let processor: ScriptProcessorNode | undefined
  let analyser: AnalyserNode | undefined
  let released = false

  const release = () => {
    if (released) {
      return
    }
    released = true
    if (processor) {
      processor.onaudioprocess = null
    }
    // 初始化可能只完成了一部分；单个节点断开失败也不能阻止麦克风释放。
    for (const node of [processor, analyser, source]) {
      try {
        node?.disconnect()
      } catch {
        // 继续释放其余资源。
      }
    }
    for (const track of stream.getTracks()) {
      track.stop()
    }
    void context?.close().catch(() => {})
  }

  try {
    context = new AudioContext()
    const resample = createResampler(context.sampleRate, SAMPLE_RATE)
    source = context.createMediaStreamSource(stream)
    processor = context.createScriptProcessor(BUFFER_SIZE, 1, 1)
    // 频谱分析用：串在录音链路中间（原样透传），WebKit 不会处理未连到输出的分析节点
    analyser = context.createAnalyser()
    analyser.fftSize = 512
    analyser.smoothingTimeConstant = 0.2
    const chunks: Float32Array[] = []
    let length = 0
    let limited = false
    processor.onaudioprocess = (event) => {
      if (limited) {
        return
      }
      const samples = resample(event.inputBuffer.getChannelData(0))
      chunks.push(samples)
      length += samples.length
      if (length >= MAX_SECONDS * SAMPLE_RATE) {
        limited = true
        onLimit()
      }
    }
    source.connect(analyser)
    analyser.connect(processor)
    // ScriptProcessorNode 只有连到输出才会持续回调；输出缓冲保持静音
    processor.connect(context.destination)
    // 在 await getUserMedia 之后创建，iOS 上可能处于 suspended
    if (context.state === 'suspended') {
      void context.resume().catch(() => {})
    }

    return {
      stop: async () => {
        release()
        return length === 0 ? null : encodeWav(chunks, length)
      },
      cancel: release,
      analyser,
    }
  } catch (error) {
    release()
    throw error
  }
}

/** 将采集并重采样后的 Float32 音频分块编码为 16-bit 小端单声道标准 RIFF WAV `Blob`。 */
const encodeWav = (chunks: Float32Array[], length: number) => {
  const samples = Math.min(length, MAX_SECONDS * SAMPLE_RATE)
  const buffer = new ArrayBuffer(44 + samples * 2)
  const view = new DataView(buffer)
  const writeString = (offset: number, text: string) => {
    for (let i = 0; i < text.length; i++) {
      view.setUint8(offset + i, text.charCodeAt(i))
    }
  }
  writeString(0, 'RIFF')
  view.setUint32(4, 36 + samples * 2, true)
  writeString(8, 'WAVE')
  writeString(12, 'fmt ')
  view.setUint32(16, 16, true)
  view.setUint16(20, 1, true) // PCM
  view.setUint16(22, 1, true) // 单声道
  view.setUint32(24, SAMPLE_RATE, true)
  view.setUint32(28, SAMPLE_RATE * 2, true)
  view.setUint16(32, 2, true)
  view.setUint16(34, 16, true)
  writeString(36, 'data')
  view.setUint32(40, samples * 2, true)
  let offset = 44
  let written = 0
  for (const chunk of chunks) {
    for (let i = 0; i < chunk.length && written < samples; i++, written++) {
      const sample = Math.max(-1, Math.min(1, chunk[i]))
      view.setInt16(offset, sample < 0 ? sample * 0x8000 : sample * 0x7fff, true)
      offset += 2
    }
  }
  return new Blob([buffer], { type: 'audio/wav' })
}
