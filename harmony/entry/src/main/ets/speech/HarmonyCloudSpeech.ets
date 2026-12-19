/**
 * 模块职责：基于 `@kit.RemoteCommunicationKit`（RCP）的云端语音转写（ASR）与流式 PCM 语音合成（TTS）网络客户端。
 * 调用链与依赖：
 * - 上游：由 `HarmonySpeechRecognition.ets`（云端录音转写）与 `HarmonyTextToSpeech.ets`（云端流式朗读）实例化调用；
 * - 下游：依赖 `@kit.RemoteCommunicationKit`（`rcp.Session`）、`@kit.BasicServicesKit`（`deviceInfo.sdkApiVersion`）与 `./HarmonySpeechOptions`。
 * 核心约束：
 * 1. 协议与回退：ASR 首选 `/v1/tools/asr`，当第三方网关开启 `allowWhisperFallback` 且返回 `404`/`405` 时自动回退 OpenAI 兼容的 `/v1/audio/transcriptions`（`model: whisper-1`）；TTS 请求 `/v1/tools/tts` 输出原始 PCM；
 * 2. 安全与内存边界：强制 `autoRedirect: false` 防止 Bearer 密钥跨域泄露；转写 JSON 响应体上限 `512 KiB`，合成 PCM 流上限 `48 MiB`（超限立即主动 `cancel()` 断开会话），且绝不将服务端原始错误报文直接暴露给 UI；
 * 3. SDK 版本自适应流式播放：API 20+ 通过 `TracingConfiguration` 提前获知 `2xx` 状态码与音频 `Content-Type`，边接收边串行推入播放器；低版本 SDK 先缓冲有界数据待响应头校验通过后再回放。
 */
import { util } from '@kit.ArkTS';
import { deviceInfo } from '@kit.BasicServicesKit';
import { rcp } from '@kit.RemoteCommunicationKit';
import { HarmonySpeechError, HarmonySpeechRoute, HarmonySpeechVoice } from './HarmonySpeechOptions';

const MAX_TRANSCRIPT_BYTES = 512 * 1024;
const MAX_PCM_BYTES = 48 * 1024 * 1024;

/** 云端 ASR 接口返回的转写文本 JSON 结构。 */
interface SpeechTranscript {
  text?: string;
}

/** 云端 TTS 语音合成请求 JSON 载荷结构。 */
interface SynthesisPayload {
  text: string;
  voice_id: HarmonySpeechVoice;
  format: string;
  filter_markdown: boolean;
}

/** 携带归一化 `HarmonySpeechError` 错误码的内部云端语音异常。 */
class CloudSpeechFailure extends Error {
  readonly code: HarmonySpeechError;

  constructor(code: HarmonySpeechError) {
    super(code);
    this.code = code;
  }
}

/** 将任意捕获异常映射为标准 `HarmonySpeechError` 枚举码。 */
export function describeHarmonySpeechError(error: Object): HarmonySpeechError {
  return error instanceof CloudSpeechFailure ? error.code : 'failed';
}

/** 校验 HTTP 状态码并将 401/403、402、429、404/405 分别转换为细分语音错误码。 */
function requireSuccess(status: number): void {
  if (status >= 200 && status < 300) {
    return;
  }
  if (status === 401 || status === 403) {
    throw new CloudSpeechFailure('unauthorized');
  }
  if (status === 402) {
    throw new CloudSpeechFailure('quota');
  }
  if (status === 429) {
    throw new CloudSpeechFailure('rate-limited');
  }
  throw new CloudSpeechFailure(status === 404 || status === 405 ? 'unavailable' : 'failed');
}

/** 校验响应头 `Content-Type` 是否为原始二进制流或 `audio/*` 媒体类型（缺省时视为允许）。 */
function pcmContentType(headers: rcp.ResponseHeaders): boolean {
  const field = Object.keys(headers).find((name: string): boolean => name.toLowerCase() === 'content-type');
  const value = field ? headers[field] : undefined;
  const type = (Array.isArray(value) ? value[0] : value)?.toLowerCase() ?? '';
  return !type || type.startsWith('application/octet-stream') || type.startsWith('audio/');
}

/**
 * 云端语音识别与流式语音合成客户端（单实例持有一个可随时取消的活跃 `rcp.Session`）。
 */
export class HarmonyCloudSpeech {
  private active?: rcp.Session;
  private cancelled: boolean = false;

  /** 标记当前请求已取消并立即关闭活跃的 RCP 网络会话。 */
  cancel(): void {
    this.cancelled = true;
    const session = this.active;
    this.active = undefined;
    this.close(session);
  }

  /** 上传 16kHz 单声道 WAV 音频进行云端语音转写（支持按路由配置自动回退 Whisper 端点）。 */
  async transcribe(route: HarmonySpeechRoute, wav: ArrayBuffer): Promise<string> {
    let response = await this.upload(route, wav, false);
    if (route.allowWhisperFallback && (response.statusCode === 404 || response.statusCode === 405)) {
      response = await this.upload(route, wav, true);
    }
    requireSuccess(response.statusCode);
    if (!response.body || response.body.byteLength > MAX_TRANSCRIPT_BYTES) {
      throw new CloudSpeechFailure('failed');
    }
    try {
      const decoder = util.TextDecoder.create('utf-8');
      const body = JSON.parse(decoder.decodeToString(new Uint8Array(response.body))) as SpeechTranscript;
      if (typeof body?.text === 'string') {
        return body.text.trim();
      }
    } catch {
      // Keep provider response bodies out of UI errors.
    }
    throw new CloudSpeechFailure('failed');
  }

  /** 构造 `multipart/form-data` 表单并向 `/v1/tools/asr` 或 `/v1/audio/transcriptions` 发起上传请求。 */
  private upload(route: HarmonySpeechRoute, wav: ArrayBuffer, whisper: boolean): Promise<rcp.Response> {
    const fileContent: rcp.FileContent = { content: wav };
    const file: rcp.FormFieldFileValue = {
      contentType: 'audio/wav',
      remoteFileName: 'recording.wav',
      contentOrPath: fileContent,
    };
    const formFields: rcp.MultipartFormFields = { 'file': file };
    if (whisper) {
      formFields['model'] = 'whisper-1';
    }
    const path = whisper ? '/v1/audio/transcriptions' : '/v1/tools/asr';
    const request = new rcp.Request(route.baseUrl + path, 'POST',
      { 'authorization': 'Bearer ' + route.key }, new rcp.MultipartForm(formFields));
    return this.fetch(request, 120000);
  }

  /** 请求云端 TTS 并将返回的原始 PCM 分块按序流式送入 `play` 播放回调。 */
  async synthesize(
    route: HarmonySpeechRoute, text: string, voice: HarmonySpeechVoice,
    play: (data: ArrayBuffer) => Promise<void>
  ): Promise<void> {
    const payload: SynthesisPayload = {
      text: text, voice_id: voice, format: 'pcm', filter_markdown: true,
    };
    const request = new rcp.Request(route.baseUrl + '/v1/tools/tts', 'POST', {
      'authorization': 'Bearer ' + route.key,
      'content-type': 'application/json',
    }, JSON.stringify(payload));

    // Newer SDKs expose the status before audio arrives. Older SDKs verify the
    // HTTP response before playing their bounded buffer.
    const live = deviceInfo.sdkApiVersion >= 20;
    let status = 0;
    let audio = false;
    let received = 0;
    const pending: ArrayBuffer[] = [];
    let playbackFailed = false;
    let scheduled: Promise<void> = Promise.resolve();
    request.destination = (data: ArrayBuffer): Promise<void> => {
      if (this.cancelled || (status !== 0 && (status < 200 || status >= 300))) {
        return scheduled;
      }
      received += data.byteLength;
      if (received > MAX_PCM_BYTES || playbackFailed) {
        this.cancel();
        return scheduled;
      }
      const copied = data.slice(0);
      scheduled = scheduled.then(async (): Promise<void> => {
        if (this.cancelled) {
          return;
        }
        if (live && audio && status >= 200 && status < 300) {
          try {
            for (const buffered of pending) {
              await play(buffered);
            }
            pending.length = 0;
            await play(copied);
          } catch {
            playbackFailed = true;
            this.cancel();
          }
        } else {
          pending.push(copied);
        }
      });
      return scheduled;
    };
    const transfer: rcp.TransferConfiguration = {
      autoRedirect: false,
      timeout: { connectMs: 15000, inactivityMs: 45000, transferMs: 600000 },
    };
    const tracing: rcp.TracingConfiguration = {
      httpEventsHandler: {
        onStatusCodeReceive: (value: number): void => { status = value; },
        onHeaderReceive: (headers: rcp.ResponseHeaders): void => { audio = pcmContentType(headers); },
      },
    };
    request.configuration = { transfer: transfer, tracing: live ? tracing : undefined };
    let response: rcp.Response;
    try {
      response = await this.fetch(request, 600000);
      await scheduled;
    } catch (error) {
      if (received > MAX_PCM_BYTES || playbackFailed) {
        throw new CloudSpeechFailure('failed');
      }
      throw new CloudSpeechFailure(describeHarmonySpeechError(error as Object));
    }
    if (received > MAX_PCM_BYTES || playbackFailed) {
      throw new CloudSpeechFailure('failed');
    }
    requireSuccess(response.statusCode);
    if (!pcmContentType(response.headers) || received === 0) {
      throw new CloudSpeechFailure('failed');
    }
    for (const buffered of pending) {
      if (this.cancelled) {
        return;
      }
      await play(buffered);
    }
  }

  /** 创建禁用自动重定向且带超时约束的独立 `rcp.Session` 执行请求，并在 `finally` 中安全释放会话。 */
  private async fetch(request: rcp.Request, transferMs: number): Promise<rcp.Response> {
    if (this.cancelled || !canIUse('SystemCapability.Collaboration.RemoteCommunication')) {
      throw new CloudSpeechFailure('unavailable');
    }
    const configuration: rcp.Configuration = {
      transfer: {
        autoRedirect: false,
        timeout: { connectMs: 15000, inactivityMs: 45000, transferMs: transferMs },
      },
    };
    let session: rcp.Session | undefined;
    try {
      session = rcp.createSession({ requestConfiguration: configuration });
      this.active = session;
      return await session.fetch(request);
    } catch {
      throw new CloudSpeechFailure('network');
    } finally {
      if (this.active === session) {
        this.active = undefined;
        this.close(session);
      }
    }
  }

  private close(session: rcp.Session | undefined): void {
    try {
      session?.close();
    } catch {
      // Cancellation and connection completion can race.
    }
  }
}
