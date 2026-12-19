/**
 * 模块职责：云端语音识别（ASR）与流式语音合成（TTS）HTTP 客户端封装。
 * 调用链与依赖：被语音输入录音服务与回答朗读（`services/speech/readAloud.ts`）调用；依赖 `settings.ts`、`anthropic.ts` 与 `client.ts`。
 * 核心约束：
 * - `canUseCloudAsr` 严格限制仅在用户显式启用 `authMode === 'api-key'` 且非 Gemini、非官方 Anthropic 直连时可用；账号登录模式下残留的自定义 API Key 严禁被静默盗用于语音请求；
 * - `transcribe` 优先请求 DeepSeek 兼容的 `/v1/tools/asr`，当第三方中转网关返回 404/405 时自动核验渠道未变后回退至 OpenAI Whisper 标准端点 `/v1/audio/transcriptions`；
 * - `synthesize` 请求 `/v1/tools/tts` 返回 24kHz 单声道 16-bit 小端裸 PCM 字节流（`ReadableStream<Uint8Array>`），默认开启服务端 `filter_markdown: true`。
 */
import { isOfficialAnthropic } from './anthropic.js'
import { isCurrentProvider, useSettings } from '../settings.js'
import { ApiError, appendUrlPath, getBaseOrigin, request } from './client.js'

/**
 * 语音接口：
 * - ASR：POST /v1/tools/asr，multipart 上传 WAV / Ogg Opus，一次返回全文（第三方中转兼容 /v1/audio/transcriptions）
 * - TTS：POST /v1/tools/tts，返回音频字节流（产出首帧后即返回 200）
 */
const normalizeOrigin = (rawBaseUrl: string): string => getBaseOrigin(rawBaseUrl)

/** 判断当前生效凭据是否具备调用云端语音接口（ASR / TTS）的资格。 */
export const canUseCloudAsr = (): boolean => {
  const state = useSettings.getState()
  return (
    state.authMode === 'api-key' &&
    isCurrentProvider(state) &&
    state.apiProtocol !== 'gemini' &&
    !(state.apiProtocol === 'anthropic' && isOfficialAnthropic(state.apiBaseUrl)) &&
    Boolean(state.apiKey?.trim())
  )
}

const speechRequest = (apiKey: string) => {
  const state = useSettings.getState()
  if (!canUseCloudAsr() || !apiKey.trim() || state.apiKey !== apiKey) {
    throw new ApiError('http', 'Speech requires an active API key', 401)
  }
  return {
    origin: normalizeOrigin(state.apiBaseUrl),
    headers: { Authorization: `Bearer ${apiKey}` },
  }
}

const parseTranscriptResponse = async (response: Response): Promise<string> => {
  const raw = await response.text()
  let body: unknown
  try {
    body = JSON.parse(raw)
  } catch {
    throw new ApiError('protocol', raw)
  }
  if (
    typeof body !== 'object' ||
    body === null ||
    !('text' in body) ||
    typeof body.text !== 'string'
  ) {
    throw new ApiError('protocol', raw)
  }
  return body.text
}

/** 云端朗读（TTS）支持的内置音色标识：`stella`（女声）与 `tide`（男声）。 */
export type TtsVoice = 'stella' | 'tide'

/** TTS 输出的裸 PCM 参数：24kHz、单声道、16-bit 小端 */
export const TTS_SAMPLE_RATE = 24000

const resolveRecordingFileName = (mimeType: string): string => {
  const lower = mimeType.toLowerCase()
  if (lower.includes('ogg') || lower.includes('opus')) {
    return 'recording.ogg'
  }
  if (lower.includes('webm')) {
    return 'recording.webm'
  }
  if (lower.includes('mp4') || lower.includes('m4a') || lower.includes('aac')) {
    return 'recording.mp4'
  }
  if (lower.includes('mpeg') || lower.includes('mp3')) {
    return 'recording.mp3'
  }
  return 'recording.wav'
}

/** 语音识别：audio 为 WAV（单声道 16-bit PCM）或 Ogg/WebM/MP4，时长不超过 120 秒、大小不超过 8 MiB */
export const transcribe = async (
  apiKey: string,
  audio: Blob,
  signal?: AbortSignal
): Promise<string> => {
  const { origin, headers } = speechRequest(apiKey)
  const fileName = resolveRecordingFileName(audio.type)
  const form = new FormData()
  form.append('file', audio, fileName)
  try {
    const response = await request(appendUrlPath(origin, '/v1/tools/asr'), {
      method: 'POST',
      redirect: 'error',
      headers,
      body: form,
      signal,
    })
    return await parseTranscriptResponse(response)
  } catch (error) {
    if (error instanceof ApiError && (error.status === 404 || error.status === 405)) {
      if (speechRequest(apiKey).origin !== origin) {
        throw new ApiError('http', 'Speech provider changed', 401)
      }
      const whisperForm = new FormData()
      whisperForm.append('file', audio, fileName)
      whisperForm.append('model', 'whisper-1')
      const response = await request(appendUrlPath(origin, '/v1/audio/transcriptions'), {
        method: 'POST',
        redirect: 'error',
        headers,
        body: whisperForm,
        signal,
      })
      return await parseTranscriptResponse(response)
    }
    throw error
  }
}

/** 语音合成：返回裸 PCM 字节流；服务端默认过滤代码块、表格、引用标记与长公式 */
export const synthesize = async (
  apiKey: string,
  text: string,
  voice: TtsVoice,
  signal: AbortSignal
): Promise<ReadableStream<Uint8Array>> => {
  const { origin, headers } = speechRequest(apiKey)
  const response = await request(appendUrlPath(origin, '/v1/tools/tts'), {
    method: 'POST',
    redirect: 'error',
    headers: { ...headers, 'Content-Type': 'application/json' },
    body: JSON.stringify({ text, voice_id: voice, format: 'pcm', filter_markdown: true }),
    signal,
  })
  if (!response.body) {
    throw new ApiError('protocol', await response.text())
  }
  return response.body
}
