/**
 * 模块职责：HarmonyOS 统一语音识别（ASR）状态机与多引擎自动降级编排器，整合系统原生 `CoreSpeechKit`（外部 PCM 喂入长语音 -> 内置麦克风长语音 -> 分段自动续接短语音）、Sherpa-ONNX 离线英语 Worker 以及云端 WAV 转写三大通路。
 * 调用链与依赖：
 * - 上游：由 `NativeChat.ets` 语音输入按钮（开始录音、完成转写、取消录音与 40ms 音量波形回调）持有并驱动；
 * - 下游：协调 `@kit.AbilityKit`（麦克风权限动态申请）、`@kit.AudioKit`（16kHz `AudioCapturer`）、`@kit.CoreSpeechKit`（`speechRecognizer`）、`./HarmonyOfflineEnglish`、`./HarmonyCloudSpeech`、`./HarmonySpeechOptions` 与 `./HarmonySpeechWav`。
 * 核心约束：
 * 1. 麦克风与引擎串行互斥锁：新会话 `start()` 必须先同步 `cancel()` 旧会话，并在 `opening` 链中 `await this.releasing` 确保上一任 `AudioCapturer` 完全 `stop` + `release` 后再申请麦克风，杜绝硬件设备抢占失败；
 * 2. 四级无感降级链（中文/自动模式未产出文本前）：外置采集长语音（支持实时音量电平与 640 字节帧喂入） -> 系统内置采集长语音 -> 系统短语音（60s 分段 + 120ms 自动续接） -> 云端 WAV 上传转写；英语语种优先走云端路由（若配置），无云端路由时自动走本地 Sherpa-ONNX 离线英语识别；
 * 3. 时长与收尾看门狗：单次录音硬上限 `120s`（`RECORDING_LIMIT_MS`，到点发出 `'limit'` 并自动触发 `finish`）；系统引擎启动宽限 `7s`（超时自动触发降级），`finish()` 等待尾字回调宽限 `5s`（超时以已有文本兜底完成）。
 */
import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { audio } from '@kit.AudioKit';
import { speechRecognizer } from '@kit.CoreSpeechKit';
import { HarmonyCloudSpeech, describeHarmonySpeechError } from './HarmonyCloudSpeech';
import { HarmonyOfflineEnglish } from './HarmonyOfflineEnglish';
import { HarmonySpeechError, HarmonySpeechOptions, HarmonySpeechRoute, resolveHarmonySpeechRoute } from './HarmonySpeechOptions';
import { encodeHarmonySpeechWav, HARMONY_ASR_MAX_BYTES, HARMONY_ASR_MAX_SECONDS, HARMONY_ASR_SAMPLE_RATE } from './HarmonySpeechWav';

const MIC_PERMISSION: Permissions = 'ohos.permission.MICROPHONE';
const MIC_PERMISSION_DENIED = 1002200012;
const DEVICE_AUDIO_TOO_LONG = 1002200003;
const DEVICE_START_GRACE_MS = 7000;
const SHORT_LIMIT_MS = 60000;
const SHORT_RESTART_DELAY_MS = 120;
const DEVICE_FINISH_GRACE_MS = 5000;
const RECORDING_LIMIT_MS = HARMONY_ASR_MAX_SECONDS * 1000;
const LEVEL_INTERVAL_MS = 40;
const DEVICE_AUDIO_FRAME_BYTES = 640;

/** 计算 16-bit LE 单声道 PCM 采样块的 RMS 分贝电平并线性归一化至 `[0, 1]` 区间（供 UI 录音动效展示）。 */
export function harmonySpeechInputLevel(pcm: ArrayBuffer): number {
  const samples = new DataView(pcm);
  const count = Math.floor(samples.byteLength / 2);
  if (!count) return 0;
  let squares = 0;
  for (let offset = 0; offset < count * 2; offset += 2) {
    const sample = samples.getInt16(offset, true) / 32768;
    squares += sample * sample;
  }
  const db = 10 * Math.log10(squares / count);
  return Math.max(0, Math.min(1, (db + 55) / 37));
}

/** 单次语音识别会话的多引擎句柄、PCM 缓冲、分段累加文本与超时定时器状态容器。 */
class RecognitionSession {
  readonly id: string;
  engine?: speechRecognizer.SpeechRecognitionEngine;
  capturer?: audio.AudioCapturer;
  cloud?: HarmonyCloudSpeech;
  english?: HarmonyOfflineEnglish;
  route?: HarmonySpeechRoute;
  pcm?: Uint8Array;
  byteCount: number = 0;
  lastLevelAt: number = 0;
  text: string = '';
  devicePartial: string = '';
  deviceId: string = '';
  deviceSegments: number = 0;
  deviceLong: boolean = true;
  deviceExternal: boolean = false;
  deviceFrame?: Uint8Array;
  deviceFrameSize: number = 0;
  deviceReady: boolean = false;
  finishing: boolean = false;
  started: boolean = false;
  captureStarting: boolean = false;
  timer: number = -1;
  limitTimer: number = -1;

  constructor(id: string) {
    this.id = id;
  }
}

/**
 * 统一语音输入识别控制器，通过 `emit(id, state, text?, code?)` 向 UI 发布 `started` / `limit` / `transcribing` / `done` / `cancelled` / `error` 生命周期事件。
 */
export class HarmonySpeechRecognition {
  private active?: RecognitionSession;
  private opening: Promise<void> = Promise.resolve();
  private releasing: Promise<void> = Promise.resolve();
  private readonly emit: (id: string, state: string, text?: string, code?: HarmonySpeechError) => void;
  private readonly onInputLevel?: (id: string, level: number) => void;

  constructor(emit: (id: string, state: string, text?: string, code?: HarmonySpeechError) => void,
    onInputLevel?: (id: string, level: number) => void) {
    this.emit = emit;
    this.onInputLevel = onInputLevel;
  }

  /** 取消在途会话并排队开启指定 `id` 的新一轮语音识别会话。 */
  start(id: string, context: common.UIAbilityContext, options?: HarmonySpeechOptions): void {
    this.cancel();
    const session = new RecognitionSession(id);
    this.active = session;
    // Wait for cancelled initialization and device shutdown before reacquiring the microphone.
    this.opening = this.opening.then(async (): Promise<void> => {
      try {
        await this.releasing;
        await this.open(session, context, options);
      } catch {
        this.fail(session, 'unavailable');
      }
    });
  }

  /** 结束当前录音并进入转写收尾阶段（冲刷尾帧或上传 WAV）；若尚未成功开始录音则直接按取消处理。 */
  finish(id: string): void {
    const session = this.active;
    if (!session || session.id !== id) {
      return;
    }
    if (session.finishing || !session.started) {
      this.cancel(id);
      this.emit(id, 'cancelled');
      return;
    }
    session.finishing = true;
    this.clearTimer(session);
    this.clearLimitTimer(session);
    this.emit(id, 'transcribing');
    if (session.english) {
      void this.transcribeEnglish(session, session.english);
      return;
    }
    if (session.capturer && !session.deviceExternal) {
      void this.transcribe(session);
      return;
    }
    if (!session.deviceId) {
      this.complete(session);
      return;
    }
    try {
      if (session.deviceExternal) {
        void this.releaseCapturer(session);
        const frame = session.deviceFrame;
        if (frame && session.deviceFrameSize > 0) {
          frame.fill(0, session.deviceFrameSize);
          session.engine?.writeAudio(session.deviceId, frame.slice());
          session.deviceFrameSize = 0;
        }
      }
      session.timer = setTimeout((): void => { this.complete(session); }, DEVICE_FINISH_GRACE_MS);
      session.engine?.finish(session.deviceId);
    } catch {
      this.complete(session);
    }
  }

  /** 幂等中止指定（或当前活跃）识别会话并释放云端请求、离线 Worker、系统识别引擎及麦克风采集器。 */
  cancel(id?: string): void {
    const session = this.active;
    if (!session || (id !== undefined && session.id !== id)) {
      return;
    }
    this.active = undefined;
    this.clearTimer(session);
    this.clearLimitTimer(session);
    session.cloud?.cancel();
    session.english?.cancel();
    session.pcm = undefined;
    this.releaseDevice(session);
    void this.releaseCapturer(session);
  }

  /** 动态请求麦克风授权并根据语种、引擎偏好及系统能力选择离线英语、云端录音或端侧 `CoreSpeechKit` 通路。 */
  private async open(session: RecognitionSession, context: common.UIAbilityContext,
    options: HarmonySpeechOptions | undefined): Promise<void> {
    if (this.active !== session) {
      return;
    }
    const engine = options?.engine ?? 'native';
    const english = (options?.locale ?? '').toLowerCase().startsWith('en');
    session.route = engine === 'native' ? undefined : resolveHarmonySpeechRoute(options, false);
    if (engine === 'cloud' && !session.route) {
      this.fail(session, 'key-required');
      return;
    }
    const nativeAvailable = canIUse('SystemCapability.AI.SpeechRecognizer');
    // FL-25：英文 auto 模式不再因为第三方 OpenAI 兼容 Key 解析出云端路由就放弃内置离线 Sherpa-ONNX；
    // 只有用户显式选择 cloud 才强制走云端 ASR，auto/native 下的英文优先端侧离线识别（其初始化失败时再回退云端路由）。
    const offlineEnglish = english && engine !== 'cloud';
    if (!offlineEnglish && !nativeAvailable && !session.route) {
      this.fail(session, 'unavailable');
      return;
    }
    try {
      const permission = await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(context, [MIC_PERMISSION]);
      if (this.active !== session) {
        return;
      }
      if (permission.authResults[0] !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        this.fail(session, 'permission-denied');
        return;
      }
    } catch {
      this.fail(session, 'permission-denied');
      return;
    }

    if (offlineEnglish) {
      await this.openEnglishRecorder(session, context);
    } else if (session.route && (engine === 'cloud' || english || !nativeAvailable)) {
      await this.openCloudRecorder(session);
    } else {
      await this.openDevice(session);
    }
  }

  /** 初始化系统 `speechRecognizer` 引擎（支持外置 `AudioCapturer` 推流长语音、系统直采长语音及分段短语音三种模式）。 */
  private async openDevice(session: RecognitionSession, longSpeech: boolean = true,
    external: boolean = longSpeech && !!this.onInputLevel && canIUse('SystemCapability.Multimedia.Audio.Capturer')): Promise<void> {
    session.deviceLong = longSpeech;
    session.deviceExternal = external;
    session.deviceFrame = external ? new Uint8Array(DEVICE_AUDIO_FRAME_BYTES) : undefined;
    session.deviceFrameSize = 0;
    let engine: speechRecognizer.SpeechRecognitionEngine;
    try {
      const extraParams: Record<string, Object> = { 'recognizerMode': longSpeech ? 'long' : 'short' };
      const params: speechRecognizer.CreateEngineParams = { language: 'zh-CN', online: 1, extraParams: extraParams };
      engine = await speechRecognizer.createEngine(params);
    } catch {
      await this.fallbackOrFail(session, 'unavailable');
      return;
    }
    if (this.active !== session) {
      this.shutdown(engine);
      return;
    }
    session.engine = engine;
    const listener: speechRecognizer.RecognitionListener = {
      onStart: (id: string, _message: string): void => {
        if (this.currentDevice(session, engine, id) && !session.finishing) {
          session.deviceReady = true;
          this.clearTimer(session);
          if (session.deviceExternal) {
            this.opening = this.opening.then(async (): Promise<void> => {
              if (!this.currentDevice(session, engine, id) || session.finishing) return;
              try {
                await this.startCapturer(session, (data: ArrayBuffer): void => {
                  this.appendDeviceAudio(session, engine, id, data);
                });
              } catch {
                await this.fallbackOrFail(session, 'unavailable');
              }
            });
          } else {
            this.beginRecording(session);
          }
        }
      },
      onEvent: (_id: string, _event: number, _message: string): void => {},
      onResult: (id: string, result: speechRecognizer.SpeechRecognitionResult): void => {
        if (!this.currentDevice(session, engine, id)) return;
        if (result.isFinal) {
          session.text += result.result || session.devicePartial;
          session.devicePartial = '';
        } else if (result.result) {
          session.devicePartial = result.result;
        }
      },
      onComplete: (id: string, _message: string): void => {
        if (this.currentDevice(session, engine, id)) {
          this.finishDeviceSegment(session, engine);
        }
      },
      onError: (id: string, errorCode: number, _message: string): void => {
        if (!this.currentDevice(session, engine, id)) return;
        if (errorCode === DEVICE_AUDIO_TOO_LONG) {
          if (session.deviceLong && session.started && !session.finishing) {
            this.emit(session.id, 'limit');
            this.emit(session.id, 'transcribing');
          }
          this.finishDeviceSegment(session, engine);
        } else {
          this.queueDeviceFallback(session, engine, id, errorCode === MIC_PERMISSION_DENIED ? 'permission-denied' : 'failed');
        }
      }
    };
    try {
      engine.setListener(listener);
      this.startDeviceSegment(session, engine);
    } catch {
      await this.fallbackOrFail(session, 'failed');
    }
  }

  private currentDevice(session: RecognitionSession, engine: speechRecognizer.SpeechRecognitionEngine, id: string): boolean {
    return this.active === session && session.engine === engine && !!id && session.deviceId === id;
  }

  private startDeviceSegment(session: RecognitionSession, engine: speechRecognizer.SpeechRecognitionEngine): void {
    const sequence = session.deviceSegments++;
    const id = sequence === 0 ? session.id : session.id + '-' + sequence.toString();
    session.deviceId = id;
    session.deviceReady = false;
    const extraParams: Record<string, Object> = {
      'recognitionMode': session.deviceExternal ? 1 : 0,
      'maxAudioDuration': session.deviceLong ? RECORDING_LIMIT_MS : SHORT_LIMIT_MS,
    };
    if (!session.deviceLong) extraParams['vadEnd'] = 2000;
    const params: speechRecognizer.StartParams = {
      sessionId: id,
      audioInfo: { audioType: 'pcm', sampleRate: HARMONY_ASR_SAMPLE_RATE, soundChannel: 1, sampleBit: 16 },
      extraParams: extraParams,
    };
    session.timer = setTimeout((): void => {
      this.queueDeviceFallback(session, engine, id, 'unavailable', true);
    }, DEVICE_START_GRACE_MS);
    engine.startListening(params);
  }

  private finishDeviceSegment(session: RecognitionSession, engine: speechRecognizer.SpeechRecognitionEngine): void {
    this.clearTimer(session);
    session.deviceId = '';
    if (session.finishing || session.deviceLong || !session.started) {
      this.complete(session);
    } else {
      session.text += session.devicePartial;
      session.devicePartial = '';
      session.timer = setTimeout((): void => { this.restartShortSegment(session, engine); }, SHORT_RESTART_DELAY_MS);
    }
  }

  private restartShortSegment(session: RecognitionSession, engine: speechRecognizer.SpeechRecognitionEngine): void {
    this.opening = this.opening.then(async (): Promise<void> => {
      if (this.active !== session || session.finishing || session.engine !== engine) return;
      this.clearTimer(session);
      try {
        this.startDeviceSegment(session, engine);
      } catch {
        await this.fallbackOrFail(session, 'failed');
      }
    });
  }

  private queueDeviceFallback(session: RecognitionSession, engine: speechRecognizer.SpeechRecognitionEngine,
    id: string, code: HarmonySpeechError, awaitingStart: boolean = false): void {
    this.opening = this.opening.then(async (): Promise<void> => {
      if (this.currentDevice(session, engine, id) && (!awaitingStart || !session.deviceReady)) {
        try {
          await this.fallbackOrFail(session, code);
        } catch {
          this.fail(session, code);
        }
      }
    });
  }

  /** 在未开始产字且非权限拒绝时，按“外置长语音 -> 内置长语音 -> 内置短语音 -> 云端 ASR”顺序平滑降级；已产字时保留已有文本直接完成。 */
  private async fallbackOrFail(session: RecognitionSession, code: HarmonySpeechError): Promise<void> {
    if (this.active !== session) {
      return;
    }
    this.clearTimer(session);
    if (session.finishing || (session.started && code !== 'permission-denied' && (session.text || session.devicePartial))) {
      this.complete(session);
      return;
    }
    if (code !== 'permission-denied' && !session.started) {
      this.releaseDevice(session);
      await this.releaseCapturer(session);
      if (this.active !== session) return;
      if (session.deviceExternal) {
        await this.openDevice(session, true, false);
        return;
      }
      if (session.deviceLong) {
        await this.openDevice(session, false);
        return;
      }
      if (session.route) {
        await this.openCloudRecorder(session);
        return;
      }
    }
    this.fail(session, code);
  }

  private beginRecording(session: RecognitionSession): void {
    if (session.started) return;
    session.started = true;
    session.limitTimer = setTimeout((): void => { this.finishAtLimit(session); }, RECORDING_LIMIT_MS);
    this.emit(session.id, 'started');
  }

  private finishAtLimit(session: RecognitionSession): void {
    if (this.active !== session || !session.started || session.finishing) return;
    this.emit(session.id, 'limit');
    this.finish(session.id);
  }

  private async openCloudRecorder(session: RecognitionSession): Promise<void> {
    if (this.active !== session || session.captureStarting || session.capturer) {
      return;
    }
    if (!canIUse('SystemCapability.Multimedia.Audio.Capturer') ||
      !canIUse('SystemCapability.Collaboration.RemoteCommunication')) {
      this.fail(session, 'unavailable');
      return;
    }
    session.pcm = new Uint8Array(HARMONY_ASR_MAX_BYTES);
    try {
      await this.startCapturer(session, (data: ArrayBuffer): void => { this.appendRecording(session, data); });
    } catch {
      this.fail(session, 'unavailable');
    }
  }

  private async openEnglishRecorder(session: RecognitionSession, context: common.UIAbilityContext): Promise<void> {
    if (!canIUse('SystemCapability.Multimedia.Audio.Capturer')) {
      this.fail(session, 'unavailable');
      return;
    }
    const recognizer = new HarmonyOfflineEnglish();
    session.english = recognizer;
    try {
      await recognizer.open(context);
    } catch {
      recognizer.cancel();
      session.english = undefined;
      if (this.active !== session) return;
      // 离线模型/Worker 初始化失败且当前渠道具备可用 ASR 路由时，自动回退云端识别，避免英文 auto 直接不可用。
      if (session.route) {
        await this.openCloudRecorder(session);
        return;
      }
      this.fail(session, 'unavailable');
      return;
    }
    if (this.active !== session) return;
    await this.startCapturer(session, (data: ArrayBuffer): void => {
      if (this.active !== session || session.finishing) return;
      try {
        this.updateLevel(session, data);
        recognizer.write(data);
      } catch {
        this.fail(session, 'failed');
      }
    });
  }

  private async transcribeEnglish(session: RecognitionSession, recognizer: HarmonyOfflineEnglish): Promise<void> {
    await this.releaseCapturer(session);
    if (this.active !== session) return;
    try {
      session.text = await recognizer.finish();
      this.complete(session);
    } catch {
      this.fail(session, 'failed');
    }
  }

  /** 创建并启动 16kHz S16LE 单声道 `AudioCapturer`，注册数据回调与强制音频打断自动收尾监听。 */
  private async startCapturer(session: RecognitionSession, onData: (data: ArrayBuffer) => void): Promise<void> {
    session.captureStarting = true;
    try {
      const options: audio.AudioCapturerOptions = {
        streamInfo: {
          samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
          channels: audio.AudioChannel.CHANNEL_1,
          sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
          encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
        },
        capturerInfo: {
          source: session.deviceExternal || session.english ?
            audio.SourceType.SOURCE_TYPE_VOICE_RECOGNITION : audio.SourceType.SOURCE_TYPE_MIC,
          capturerFlags: 0,
        },
      };
      const capturer = await audio.createAudioCapturer(options);
      session.capturer = capturer;
      if (this.active !== session) {
        return;
      }
      capturer.on('readData', onData);
      capturer.on('audioInterrupt', (event: audio.InterruptEvent): void => {
        if (this.active === session && session.started && !session.finishing &&
          event.eventType === audio.InterruptType.INTERRUPT_TYPE_BEGIN &&
          event.forceType === audio.InterruptForceType.INTERRUPT_FORCE &&
          (event.hintType === audio.InterruptHint.INTERRUPT_HINT_STOP || event.hintType === audio.InterruptHint.INTERRUPT_HINT_PAUSE)) {
          this.finish(session.id);
        }
      });
      await capturer.start();
      if (this.active === session) {
        this.beginRecording(session);
      }
    } finally {
      session.captureStarting = false;
      if (this.active !== session) {
        await this.releaseCapturer(session);
      }
    }
  }

  private appendDeviceAudio(session: RecognitionSession, engine: speechRecognizer.SpeechRecognitionEngine,
    id: string, data: ArrayBuffer): void {
    const frame = session.deviceFrame;
    if (!frame || !this.currentDevice(session, engine, id) || session.finishing) return;
    this.updateLevel(session, data);
    const bytes = new Uint8Array(data);
    let position = 0;
    while (position < bytes.length && this.currentDevice(session, engine, id) && !session.finishing) {
      const count = Math.min(bytes.length - position, frame.length - session.deviceFrameSize);
      frame.set(bytes.subarray(position, position + count), session.deviceFrameSize);
      session.deviceFrameSize += count;
      position += count;
      if (session.deviceFrameSize === frame.length) {
        session.deviceFrameSize = 0;
        try {
          engine.writeAudio(id, frame.slice());
        } catch {
          this.queueDeviceFallback(session, engine, id, 'failed');
          return;
        }
      }
    }
  }

  private appendRecording(session: RecognitionSession, data: ArrayBuffer): void {
    const pcm = session.pcm;
    if (this.active !== session || session.finishing || !pcm) {
      return;
    }
    const length = Math.min(data.byteLength, pcm.length - session.byteCount);
    pcm.set(new Uint8Array(data, 0, length), session.byteCount);
    session.byteCount += length;
    this.updateLevel(session, data);
    if (session.byteCount === pcm.length) {
      this.finishAtLimit(session);
    }
  }

  private updateLevel(session: RecognitionSession, data: ArrayBuffer): void {
    const now = Date.now();
    if (this.onInputLevel && now - session.lastLevelAt >= LEVEL_INTERVAL_MS) {
      session.lastLevelAt = now;
      this.onInputLevel(session.id, harmonySpeechInputLevel(data));
    }
  }

  private async transcribe(session: RecognitionSession): Promise<void> {
    const pcm = session.pcm;
    const route = session.route;
    session.pcm = undefined;
    await this.releaseCapturer(session);
    if (this.active !== session) {
      return;
    }
    if (!pcm || !route || session.byteCount < 2) {
      this.complete(session);
      return;
    }
    try {
      const cloud = new HarmonyCloudSpeech();
      session.cloud = cloud;
      session.text = await cloud.transcribe(route, encodeHarmonySpeechWav(pcm.subarray(0, session.byteCount)));
      this.complete(session);
    } catch (error) {
      this.fail(session, describeHarmonySpeechError(error as Object));
    }
  }

  private releaseCapturer(session: RecognitionSession): Promise<void> {
    const capturer = session.capturer;
    if (!capturer || session.captureStarting) {
      return this.releasing;
    }
    session.capturer = undefined;
    this.releasing = this.releasing.then(async (): Promise<void> => {
      try {
        capturer.off('readData');
        capturer.off('audioInterrupt');
      } catch {
        // The audio service may already have removed the listeners.
      }
      try {
        if (capturer.state === audio.AudioState.STATE_RUNNING) {
          await capturer.stop();
        }
      } catch {
        // System interruptions can stop capture first.
      }
      try {
        await capturer.release();
      } catch {
        // Release can race with an audio service reset.
      }
    });
    return this.releasing;
  }

  private clearTimer(session: RecognitionSession): void {
    if (session.timer >= 0) {
      clearTimeout(session.timer);
      session.timer = -1;
    }
  }

  private clearLimitTimer(session: RecognitionSession): void {
    if (session.limitTimer >= 0) {
      clearTimeout(session.limitTimer);
      session.limitTimer = -1;
    }
  }

  private complete(session: RecognitionSession): void {
    if (this.active !== session) {
      return;
    }
    const transcript = (session.text + session.devicePartial).trim();
    this.cancel(session.id);
    this.emit(session.id, 'done', transcript);
  }

  private fail(session: RecognitionSession, code: HarmonySpeechError): void {
    if (this.active !== session) {
      return;
    }
    this.cancel(session.id);
    this.emit(session.id, 'error', undefined, code);
  }

  private releaseDevice(session: RecognitionSession): void {
    const engine = session.engine;
    const id = session.deviceId;
    session.engine = undefined;
    session.deviceId = '';
    if (!engine) return;
    try {
      if (id) engine.cancel(id);
    } catch {
      // The device may have ended the session already.
    }
    this.shutdown(engine);
  }

  private shutdown(engine: speechRecognizer.SpeechRecognitionEngine): void {
    try {
      engine.shutdown();
    } catch {
      // The device may have released the engine after a service error.
    }
  }
}
