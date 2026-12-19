/**
 * 模块职责：基于 `@kit.AudioKit`（`AudioRenderer`）的 24kHz 单声道 16-bit 小端原始 PCM 流式音频回放器（服务于云端 TTS 边下边播）。
 * 调用链与依赖：
 * - 上游：由 `HarmonyTextToSpeech.ets` 在 `startCloud()` 中实例化，接收 `HarmonyCloudSpeech.synthesize` 推送的音频分块并向字幕时间轴上报实时播放进度；
 * - 下游：依赖 `@kit.AudioKit`（`audio.createAudioRenderer`）与 `@kit.BasicServicesKit`（`deviceInfo.sdkApiVersion`）。
 * 核心约束：
 * 1. 跨网络分片 2 字节采样对齐：HTTP 流分块可能在奇数长度处切开单个 16-bit 采样点，`write()` 使用 `trailing` 暂存落单尾字节与下一块首部拼接，且在 `drain()` 时若仍有残余半采样或从未成功写入则判定音频流不完整并抛错；
 * 2. 精确播放进度追踪：墙钟估算与 API 19+ 硬件 `getAudioTimestampInfoSync().framePos` 结合，检测音频路由切换引起的硬件帧位置回退并通过 `devicePositionOffset` 累加补偿，上界始终钳制在 `writtenFrames` 以内；
 * 3. 音频焦点打断响应：监听系统 `audioInterrupt` 的 `INTERRUPT_HINT_STOP` 事件自动停止渲染器并回调 `onInterrupted`。
 */
import { audio } from '@kit.AudioKit';
import { deviceInfo } from '@kit.BasicServicesKit';

const PCM_SAMPLE_RATE = 24000;

/** PCM 流当前已播放秒数与已写入底层缓冲区的总秒数快照。 */
export interface HarmonySpeechPlaybackProgress {
  playedSeconds: number;
  bufferedSeconds: number;
}

/**
 * 24kHz S16LE 单声道 PCM 推流播放器，内置奇偶字节对齐、背压分片写入与硬件播放帧位置单调追踪。
 */
export class HarmonySpeechPcm {
  private renderer?: audio.AudioRenderer;
  private stopped: boolean = false;
  private trailing: number = -1;
  private started: boolean = false;
  private writtenFrames: number = 0;
  private estimatedFrames: number = 0;
  private estimateAt: number = -1;
  private lastDevicePosition: number = 0;
  private devicePositionOffset: number = 0;
  private readonly onPlaying: () => void;
  private readonly onInterrupted: () => void;

  constructor(onPlaying: () => void, onInterrupted: () => void) {
    this.onPlaying = onPlaying;
    this.onInterrupted = onInterrupted;
  }

  /** 将网络接收到的 PCM 分块对齐为双字节采样后按底层背压循环写入 `AudioRenderer`，首帧写入成功时触发 `onPlaying`。 */
  async write(data: ArrayBuffer): Promise<void> {
    if (this.stopped || data.byteLength === 0) {
      return;
    }

    let bytes = new Uint8Array(data);
    if (this.trailing >= 0) {
      const aligned = new Uint8Array(bytes.length + 1);
      aligned[0] = this.trailing;
      aligned.set(bytes, 1);
      bytes = aligned;
      this.trailing = -1;
    }
    let length = bytes.length;
    if (length % 2 === 1) {
      length--;
      this.trailing = bytes[length];
    }
    if (!length) {
      return;
    }

    const renderer = this.renderer ?? await this.open();
    if (!renderer) {
      return;
    }
    let offset = 0;
    while (offset < length && !this.stopped) {
      // The push API gives backpressure and reports partial writes.
      const buffer = offset === 0 && length === bytes.buffer.byteLength ? bytes.buffer as ArrayBuffer :
        bytes.buffer.slice(bytes.byteOffset + offset, bytes.byteOffset + length) as ArrayBuffer;
      const written = await renderer.write(buffer);
      if (written <= 0 || written > length - offset || written % 2 !== 0) {
        throw new Error('PCM write failed');
      }
      offset += written;
      this.advanceEstimate();
      this.writtenFrames += written / 2;
      if (!this.started && !this.stopped) {
        this.started = true;
        this.onPlaying();
      }
    }
  }

  /** 读取当前已播放时长与已缓冲时长（API 19+ 优先校准硬件时间戳并处理声道切换帧计数重置）。 */
  progress(): HarmonySpeechPlaybackProgress {
    this.advanceEstimate();
    const renderer = this.renderer;
    if (renderer && deviceInfo.sdkApiVersion >= 19) {
      try {
        const position = renderer.getAudioTimestampInfoSync().framePos;
        if (Number.isFinite(position) && position >= 0) {
          if (position < this.lastDevicePosition) this.devicePositionOffset += this.lastDevicePosition;
          this.lastDevicePosition = position;
          this.estimatedFrames = Math.min(this.writtenFrames, this.devicePositionOffset + position);
        }
      } catch {
        // The device position is unavailable before playback starts or while the route is changing.
      }
    }
    return {
      playedSeconds: this.estimatedFrames / PCM_SAMPLE_RATE,
      bufferedSeconds: this.writtenFrames / PCM_SAMPLE_RATE,
    };
  }

  private advanceEstimate(): void {
    const now = Date.now();
    if (this.estimateAt >= 0) {
      this.estimatedFrames = Math.min(this.writtenFrames,
        this.estimatedFrames + Math.max(0, now - this.estimateAt) * PCM_SAMPLE_RATE / 1000);
    }
    this.estimateAt = now;
  }

  /** 校验流已完整对齐并阻塞等待 `AudioRenderer` 排空底层剩余硬件缓冲。 */
  async drain(): Promise<void> {
    if (!this.started || this.trailing >= 0) {
      throw new Error('Incomplete PCM audio');
    }
    if (!this.stopped && this.renderer) {
      await this.renderer.drain();
    }
  }

  /** 幂等标记停止并异步关闭底层 `AudioRenderer` 实例。 */
  stop(): void {
    this.stopped = true;
    const renderer = this.renderer;
    this.renderer = undefined;
    if (renderer) {
      void this.close(renderer);
    }
  }

  private async open(): Promise<audio.AudioRenderer | undefined> {
    const options: audio.AudioRendererOptions = {
      streamInfo: {
        samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_24000,
        channels: audio.AudioChannel.CHANNEL_1,
        sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
        encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
      },
      rendererInfo: { usage: audio.StreamUsage.STREAM_USAGE_VOICE_ASSISTANT, rendererFlags: 0 },
    };
    const renderer = await audio.createAudioRenderer(options);
    try {
      if (!this.stopped) {
        if (canIUse('SystemCapability.Multimedia.Audio.Interrupt')) {
          renderer.on('audioInterrupt', (event: audio.InterruptEvent): void => {
            if (!this.stopped && event.hintType === audio.InterruptHint.INTERRUPT_HINT_STOP) {
              this.stop();
              this.onInterrupted();
            }
          });
        }
        await renderer.start();
        if (!this.stopped) {
          this.renderer = renderer;
          return renderer;
        }
      }
    } catch {
      await this.close(renderer);
      throw new Error('PCM renderer unavailable');
    }
    await this.close(renderer);
    return undefined;
  }

  private async close(renderer: audio.AudioRenderer): Promise<void> {
    try {
      if (renderer.state === audio.AudioState.STATE_RUNNING) {
        await renderer.stop();
      }
    } catch {
      // The system can revoke audio focus during playback.
    }
    try {
      await renderer.release();
    } catch {
      // Release can race with a device audio reset.
    }
  }
}
