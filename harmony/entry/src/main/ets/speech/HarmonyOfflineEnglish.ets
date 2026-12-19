/**
 * 模块职责：端侧离线英语流式语音听写主线程控制器，管理 `HarmonyOfflineEnglishWorker` 的启动、0.5s PCM 帧聚合零拷贝投递、超时守卫与线程销毁。
 * 调用链与依赖：
 * - 上游：由 `HarmonySpeechRecognition.ets` 在英语语种且无云端路由时实例化调用；
 * - 下游：通过 `worker.ThreadWorker` 驱动 `entry/ets/workers/HarmonyOfflineEnglishWorker.ets`，共享 `./HarmonyOfflineEnglishMessages` 协议与 `./HarmonySpeechWav` 常量。
 * 核心约束：
 * 1. 缓冲区安全隔离与零拷贝转移：音频采集回调传入的 `ArrayBuffer` 可能在返回后被系统复用，`write()` 仅拷贝不超过 `HARMONY_ASR_MAX_BYTES`（120s）上限的字节攒满 `16000` 字节（0.5s S16LE）帧后，通过 `postMessage(command, [pcm])` 转移所有权至 Worker；
 * 2. 采样点对齐与严格超时：`finish()` 发送尾帧前必须按 2 字节偶对齐截断残缺采样点，且模型加载（20s）与转写收尾（30s）均设有独立超时看门狗，任何完成/失败/取消均立即 `terminate()` Worker 线程。
 */
import { common, sendableContextManager } from '@kit.AbilityKit';
import { MessageEvents, worker } from '@kit.ArkTS';
import { HarmonyOfflineEnglishCommand, HarmonyOfflineEnglishReply } from './HarmonyOfflineEnglishMessages';
import { HARMONY_ASR_MAX_BYTES, HARMONY_ASR_SAMPLE_RATE } from './HarmonySpeechWav';

const WORKER_PATH = 'entry/ets/workers/HarmonyOfflineEnglishWorker.ets';
const FRAME_BYTES = HARMONY_ASR_SAMPLE_RATE; // Half a second of signed 16-bit audio.
const MODEL_START_TIMEOUT_MS = 20_000;
const RESULT_TIMEOUT_MS = 30_000;

/** 单次离线英语听写会话的 Worker 线程句柄、帧拼装缓冲与 Promise 状态槽。 */
class EnglishSession {
  readonly thread: worker.ThreadWorker;
  state: 'opening' | 'ready' | 'finishing' = 'opening';
  frame: ArrayBuffer = new ArrayBuffer(FRAME_BYTES);
  frameLength: number = 0;
  bytesAccepted: number = 0;
  timeout: number = -1;
  resolveOpen?: () => void;
  rejectOpen?: (error: Error) => void;
  finishPromise?: Promise<string>;
  resolveFinish?: (text: string) => void;
  rejectFinish?: (error: Error) => void;

  constructor(thread: worker.ThreadWorker) {
    this.thread = thread;
  }
}

/**
 * 端侧离线英语流式语音识别会话管理器（麦克风权限与 `AudioCapturer` 生命周期由上层调用方托管）。
 */
export class HarmonyOfflineEnglish {
  private session?: EnglishSession;
  private failure?: Error;
  private result?: string;

  /** 启动新 Worker 线程并通过 `SendableContext` 加载内置离线英语模型（20s 启动超时保护）。 */
  open(context: common.UIAbilityContext): Promise<void> {
    this.cancel();
    return new Promise<void>((resolve, reject) => {
      let session: EnglishSession;
      try {
        session = new EnglishSession(new worker.ThreadWorker(WORKER_PATH));
      } catch {
        reject(new Error('Unable to start the offline English worker.'));
        return;
      }
      this.session = session;
      session.resolveOpen = resolve;
      session.rejectOpen = reject;
      session.timeout = setTimeout((): void => {
        this.fail(session, 'Offline English model initialization timed out.');
      }, MODEL_START_TIMEOUT_MS);
      session.thread.onmessage = (event: MessageEvents): void => {
        this.receive(session, event.data as HarmonyOfflineEnglishReply);
      };
      session.thread.onerror = (): void => { this.fail(session, 'Offline English worker failed.'); };
      session.thread.onmessageerror = (): void => { this.fail(session, 'Offline English worker message failed.'); };
      session.thread.onexit = (): void => { this.fail(session, 'Offline English worker stopped unexpectedly.'); };

      try {
        const command: HarmonyOfflineEnglishCommand = {
          type: 'open', context: sendableContextManager.convertFromContext(context),
        };
        session.thread.postMessageWithSharedSendable(command);
      } catch {
        this.fail(session, 'Unable to initialize offline English recognition.');
      }
    });
  }

  /** 接收采集器实时 PCM 数据块，按 0.5 秒帧大小聚合后零拷贝投递至 Worker 增量解码。 */
  write(data: ArrayBuffer): void {
    const session = this.session;
    if (!session || session.state !== 'ready') {
      return;
    }
    // Copy only the accepted bytes. The capture callback may reuse its buffer after returning.
    const audio = new Uint8Array(data, 0, Math.min(data.byteLength, HARMONY_ASR_MAX_BYTES - session.bytesAccepted));
    let offset = 0;
    try {
      while (offset < audio.length) {
        const length = Math.min(audio.length - offset, FRAME_BYTES - session.frameLength);
        new Uint8Array(session.frame).set(audio.subarray(offset, offset + length), session.frameLength);
        offset += length;
        session.frameLength += length;
        session.bytesAccepted += length;
        if (session.frameLength === FRAME_BYTES) {
          this.sendFrame(session, FRAME_BYTES);
        }
      }
    } catch {
      this.fail(session, 'Unable to send audio to offline English recognition.');
    }
  }

  /** 冲刷偶对齐的末尾残余音频帧并通知 Worker 完成整句转写（30s 结果超时保护）。 */
  finish(): Promise<string> {
    const session = this.session;
    if (!session) {
      return this.result !== undefined ? Promise.resolve(this.result) :
        Promise.reject(this.failure ?? new Error('Offline English recognition is not open.'));
    }
    if (session.finishPromise) {
      return session.finishPromise;
    }
    if (session.state !== 'ready') {
      return Promise.reject(new Error('Offline English recognition is not ready.'));
    }
    session.state = 'finishing';
    const promise = new Promise<string>((resolve, reject) => {
      session.resolveFinish = resolve;
      session.rejectFinish = reject;
    });
    session.finishPromise = promise;
    session.timeout = setTimeout((): void => {
      this.fail(session, 'Offline English transcription timed out.');
    }, RESULT_TIMEOUT_MS);
    try {
      // An incomplete final PCM sample cannot be decoded.
      const length = session.frameLength - session.frameLength % 2;
      if (length > 0) {
        this.sendFrame(session, length);
      }
      const command: HarmonyOfflineEnglishCommand = { type: 'finish' };
      session.thread.postMessage(command);
    } catch {
      this.fail(session, 'Unable to finish offline English recognition.');
    }
    return promise;
  }

  /** 立即取消当前离线识别会话，终止 Worker 线程并拒绝所有挂起的打开/结束 Promise。 */
  cancel(): void {
    const session = this.session;
    this.failure = undefined;
    this.result = undefined;
    if (session) {
      this.close(session);
      const error = new Error('Offline English recognition was cancelled.');
      session.rejectOpen?.(error);
      session.rejectFinish?.(error);
    }
  }

  private sendFrame(session: EnglishSession, length: number): void {
    const pcm = length === FRAME_BYTES ? session.frame : session.frame.slice(0, length);
    session.frame = new ArrayBuffer(FRAME_BYTES);
    session.frameLength = 0;
    const command: HarmonyOfflineEnglishCommand = { type: 'audio', pcm: pcm };
    session.thread.postMessage(command, [pcm]);
  }

  private receive(session: EnglishSession, reply: HarmonyOfflineEnglishReply): void {
    if (this.session !== session) {
      return;
    }
    if (reply.type === 'opened' && session.state === 'opening') {
      clearTimeout(session.timeout);
      session.state = 'ready';
      session.resolveOpen?.();
      session.resolveOpen = undefined;
      session.rejectOpen = undefined;
    } else if (reply.type === 'result' && session.state === 'finishing' && typeof reply.text === 'string') {
      this.close(session);
      this.result = reply.text;
      session.resolveFinish?.(reply.text);
    } else if (reply.type === 'error') {
      this.fail(session, session.state === 'opening' ? 'Unable to load the offline English model.' :
        'Offline English transcription failed.');
    }
  }

  private fail(session: EnglishSession, message: string): void {
    if (this.session !== session) {
      return;
    }
    const error = new Error(message);
    this.failure = error;
    this.close(session);
    session.rejectOpen?.(error);
    session.rejectFinish?.(error);
  }

  private close(session: EnglishSession): void {
    this.session = undefined;
    clearTimeout(session.timeout);
    try {
      session.thread.terminate();
    } catch {
      // The worker may have already exited.
    }
  }
}
