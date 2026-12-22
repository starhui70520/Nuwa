/**
 * 模块职责：Google Gemini 原生 `v1beta` REST / SSE 协议适配器，负责端点规范化、多模态 `inlineData` 类型推断、`generateContent` 请求体构造、思考/Google Search 拒收错误识别及 SSE 流事件归一化。
 * 调用链与依赖：上游被 `api/client.ts`、`chat/providerMessages.ts` 及发送降级流调用；下游依赖 `uploadExts.ts`、`reminders.ts`、`sse.ts` 与 `types.ts`。
 * 核心约束：
 * - Gemini 要求 `contents` 严格按 `user` / `model` 角色交替，`buildGeminiRequestBody` 自动合并相邻同角色消息并将 `latest_reminder` 前置内联；
 * - Gemini 不走 `/files` 预上传，图片、PDF、音频与视频均通过 Base64 `inlineData` 直传（单文件上限 `MAX_GEMINI_INLINE_FILE_BYTES = 18 MiB`）；
 * - `parseGeminiStream` 将 `part.thought === true` 映射为 `thinking` 内容块，将 `groundingMetadata` 转换为统一 `openai_tool_blocks`（搜索来源）与 `openai_text_annotations`（UTF-8 字节偏移转码点偏移后的内联角标），流提前断开未收到 `finishReason` / `blockReason` 时显式抛错。
 */
import { GEMINI_MEDIA_EXTS } from '../uploadExts.js'
import { withInlineReminders } from './reminders.js'
import { readServerSentEvents, readStreamPayload } from './sse.js'
import type {
  CreateMessageRequest,
  MessageParam,
  MessageStreamEvent,
  MessageUsage,
  OpenAITextAnnotation,
  ServerToolBlock,
  StopReason,
  WebSearchResult,
} from './types.js'

/** Google Gemini 官方 API 默认根域名。 */
export const DEFAULT_GEMINI_BASE_URL = 'https://generativelanguage.googleapis.com'
/** 未配置自定义模型名时的默认 Gemini 模型标识。 */
export const DEFAULT_GEMINI_MODEL = 'gemini-flash-latest'
/** Gemini 原生 `inlineData` 单文件二进制字节数安全上限（18 MiB，预留 Base64 膨胀余量以防触发 20MB 请求体上限）。 */
export const MAX_GEMINI_INLINE_FILE_BYTES = 18 * 1024 * 1024

type GeminiPart = { text: string } | { inlineData: { mimeType: string; data: string } }

type GeminiContent = {
  role: 'user' | 'model'
  parts: GeminiPart[]
}

type GeminiGroundingChunk = {
  web?: {
    uri?: string
    title?: string
  }
}

type GeminiGroundingSupport = {
  segment?: {
    startIndex?: number
    endIndex?: number
    text?: string
  }
  groundingChunkIndices?: number[]
}

type GeminiResponseChunk = {
  responseId?: string
  modelVersion?: string
  error?: {
    code?: number
    message?: string
    status?: string
  }
  promptFeedback?: {
    blockReason?: string
  }
  candidates?: Array<{
    content?: {
      role?: string
      parts?: Array<{
        text?: string
        thought?: boolean
        thoughtSignature?: string
      }>
    }
    finishReason?: string
    groundingMetadata?: {
      webSearchQueries?: string[]
      groundingChunks?: GeminiGroundingChunk[]
      groundingSupports?: GeminiGroundingSupport[]
    }
  }>
  usageMetadata?: {
    promptTokenCount?: number
    candidatesTokenCount?: number
    cachedContentTokenCount?: number
    thoughtsTokenCount?: number
  }
}

/** 规范化 Google Gemini 原生 API Base URL，自动补全 /v1beta，兼容官方域名、第三方反向代理及查询参数 */
export const resolveGeminiBaseUrl = (rawBaseUrl: string): string => {
  const trimmed = rawBaseUrl.trim() || DEFAULT_GEMINI_BASE_URL
  try {
    const url = new URL(trimmed)
    const withoutTail = url.pathname
      .replace(/\/+$/, '')
      .replace(/:(?:streamGenerateContent|generateContent)$/i, '')
      .replace(/\/models(?:\/[^/]+)?$/i, '')
      .replace(/\/+$/, '')
    url.pathname = /\/v1(?:beta|alpha)?$/i.test(withoutTail)
      ? withoutTail
      : `${withoutTail}/v1beta`
    return url.toString()
  } catch {
    const withoutTail = trimmed
      .replace(/\/+$/, '')
      .replace(/:(?:streamGenerateContent|generateContent)$/i, '')
      .replace(/\/models(?:\/[^/]+)?$/i, '')
      .replace(/\/+$/, '')
    if (/\/v1(?:beta|alpha)?$/i.test(withoutTail)) {
      return withoutTail
    }
    return `${withoutTail}/v1beta`
  }
}

/** 生成用于校验 Gemini API Key 有效性的最小代价 `GET /models?pageSize=1` 地址。 */
export const resolveGeminiModelsUrl = (rawBaseUrl: string): string => {
  const base = resolveGeminiBaseUrl(rawBaseUrl)
  try {
    const url = new URL(base)
    url.pathname = `${url.pathname.replace(/\/+$/, '')}/models`
    url.searchParams.set('pageSize', '1')
    return url.toString()
  } catch {
    return `${base.replace(/\/+$/, '')}/models?pageSize=1`
  }
}

/** 生成指定 Gemini 模型的 SSE 流式生成地址（`:streamGenerateContent?alt=sse`）。 */
export const resolveGeminiStreamUrl = (rawBaseUrl: string, rawModel: string): string => {
  const cleanModel = (rawModel.trim() || DEFAULT_GEMINI_MODEL).replace(/^models\//i, '')
  const base = resolveGeminiBaseUrl(rawBaseUrl)
  const suffix = `/models/${encodeURIComponent(cleanModel)}:streamGenerateContent`
  try {
    const url = new URL(base)
    url.pathname = `${url.pathname.replace(/\/+$/, '')}${suffix}`
    url.searchParams.set('alt', 'sse')
    return url.toString()
  } catch {
    return `${base.replace(/\/+$/, '')}${suffix}?alt=sse`
  }
}

/** 判断本地附件 MIME 类型是否可直接通过 Gemini inlineData 原生传入（图片 / PDF / 音频 / 视频） */
export const isGeminiNativeBinaryMime = (mimeType: string, fileName: string): boolean => {
  const mime = mimeType.trim().toLowerCase()
  if (
    mime.startsWith('image/') ||
    mime === 'application/pdf' ||
    mime.startsWith('audio/') ||
    mime.startsWith('video/')
  ) {
    return true
  }
  const dot = fileName.lastIndexOf('.')
  const ext = dot > 0 ? fileName.slice(dot + 1).toLowerCase() : ''
  return ext === 'pdf' || GEMINI_MEDIA_EXTS.includes(ext)
}

/** 推断附件用于 Gemini `inlineData.mimeType` 的精确 MIME 类型（浏览器给出空或通用二进制流时按文件扩展名补齐）。 */
export const inferGeminiMimeType = (mimeType: string, fileName: string): string => {
  const trimmed = mimeType.trim().toLowerCase()
  if (trimmed && trimmed !== 'application/octet-stream') {
    return trimmed
  }
  const dot = fileName.lastIndexOf('.')
  const ext = dot > 0 ? fileName.slice(dot + 1).toLowerCase() : ''
  const map: Record<string, string> = {
    pdf: 'application/pdf',
    jpg: 'image/jpeg',
    jpeg: 'image/jpeg',
    png: 'image/png',
    webp: 'image/webp',
    gif: 'image/gif',
    heic: 'image/heic',
    heif: 'image/heif',
    mp3: 'audio/mpeg',
    wav: 'audio/wav',
    ogg: 'audio/ogg',
    flac: 'audio/flac',
    aac: 'audio/aac',
    m4a: 'audio/mp4',
    mp4: 'video/mp4',
    mov: 'video/quicktime',
    webm: 'video/webm',
    mpeg: 'video/mpeg',
    mpg: 'video/mpeg',
  }
  return map[ext] || 'application/octet-stream'
}

const parseDataUrl = (url: string): { mimeType: string; data: string } | null => {
  const match = /^data:([^;,]+);base64,(.+)$/i.exec(url)
  if (!match) {
    return null
  }
  return { mimeType: match[1], data: match[2] }
}

const extractAssistantText = (content: MessageParam['content']): string => {
  if (typeof content === 'string') {
    return content
  }
  return content
    .filter((block): block is { type: 'text'; text: string } => block.type === 'text')
    .map((block) => block.text)
    .join('\n')
}

const buildGeminiUserParts = (
  content: Extract<MessageParam, { role: 'user' }>['content']
): GeminiPart[] => {
  if (typeof content === 'string') {
    return content ? [{ text: content }] : []
  }
  const mediaParts: GeminiPart[] = []
  const textParts: string[] = []
  for (const block of content) {
    if (block.type === 'inline_data' && block.data) {
      mediaParts.push({
        inlineData: {
          mimeType: block.mime_type || 'application/octet-stream',
          data: block.data,
        },
      })
    } else if (block.type === 'image_url' && block.image_url.url) {
      const parsed = parseDataUrl(block.image_url.url)
      if (parsed) {
        mediaParts.push({ inlineData: parsed })
      }
    } else if (block.type === 'text' && block.text) {
      textParts.push(block.text)
    }
  }
  const combinedText = textParts.join('\n')
  return combinedText ? [...mediaParts, { text: combinedText }] : mediaParts
}

/** 构造 Google Gemini generateContent 请求体；合并相邻同角色消息以满足严格 user/model 交替约束 */
export const buildGeminiRequestBody = (
  body: CreateMessageRequest,
  options?: {
    enableThinking?: boolean
    enableSearch?: boolean
    customSystemPrompt?: string
  }
) => {
  const contents: GeminiContent[] = []
  const pushTurn = (role: 'user' | 'model', parts: GeminiPart[]) => {
    if (parts.length === 0) {
      return
    }
    const prev = contents.at(-1)
    if (prev && prev.role === role) {
      prev.parts.push(...parts)
      return
    }
    contents.push({ role, parts })
  }

  for (const message of withInlineReminders(body.messages)) {
    if (message.role === 'user') {
      pushTurn('user', buildGeminiUserParts(message.content))
      continue
    }
    const text = extractAssistantText(message.content)
    if (text) {
      pushTurn('model', [{ text }])
    }
  }

  const systemText = (options?.customSystemPrompt ?? body.system ?? '').trim()
  const includeThoughts = options?.enableThinking === true && body.thinking?.type === 'enabled'
  const enableSearch = options?.enableSearch === true
  const maxOutputTokens =
    typeof body.max_tokens === 'number' && Number.isFinite(body.max_tokens)
      ? Math.min(131_072, Math.max(256, Math.floor(body.max_tokens)))
      : undefined
  const generationConfig =
    includeThoughts || maxOutputTokens !== undefined
      ? {
          ...(includeThoughts ? { thinkingConfig: { includeThoughts: true } } : {}),
          ...(maxOutputTokens !== undefined ? { maxOutputTokens } : {}),
        }
      : undefined

  return {
    ...(systemText ? { systemInstruction: { parts: [{ text: systemText }] } } : {}),
    contents,
    ...(generationConfig ? { generationConfig } : {}),
    ...(enableSearch
      ? {
          tools: [{ google_search: {} }],
        }
      : {}),
  }
}

/** 判断 HTTP 400/422 错误是否为目标 Gemini 模型或代理不支持 `thinkingConfig` / `includeThoughts` 参数。 */
export const isGeminiThinkingRejectedError = (error: unknown): boolean => {
  const status =
    typeof error === 'object' && error !== null && 'status' in error
      ? (error as { status?: number }).status
      : undefined
  if (status !== 400 && status !== 422) {
    return false
  }
  const msg = error instanceof Error ? error.message : String(error)
  return /thinkingConfig|includeThoughts|thinking_config|include_thoughts|thinking is not supported|thought summaries/i.test(
    msg
  )
}

/** 判断 HTTP 400/422 错误是否为目标 Gemini 模型或代理不支持 `google_search` 联网搜索工具。 */
export const isGeminiSearchRejectedError = (error: unknown): boolean => {
  const status =
    typeof error === 'object' && error !== null && 'status' in error
      ? (error as { status?: number }).status
      : undefined
  const msg = error instanceof Error ? error.message : String(error)
  if (status !== 400 && status !== 422) {
    return false
  }
  return /google_search|googleSearch|search grounding|grounding is not supported|tools.*not supported/i.test(
    msg
  )
}

const toGeminiStopReason = (finishReason?: string, blockReason?: string): StopReason => {
  if (blockReason) {
    return 'refusal'
  }
  switch (finishReason) {
    case 'MAX_TOKENS':
      return 'max_tokens'
    case 'SAFETY':
    case 'RECITATION':
    case 'BLOCKLIST':
    case 'PROHIBITED_CONTENT':
    case 'SPII':
    case 'IMAGE_SAFETY':
      return 'refusal'
    default:
      return 'end_turn'
  }
}

const utf8ByteOffsetToUtf16Offset = (text: string, byteOffset: number): number => {
  if (byteOffset <= 0 || !text) {
    return 0
  }
  let bytes = 0
  let utf16Units = 0
  for (const ch of text) {
    const cp = ch.codePointAt(0) ?? 0
    const charBytes = cp <= 0x7f ? 1 : cp <= 0x7ff ? 2 : cp <= 0xffff ? 3 : 4
    if (bytes + charBytes > byteOffset) {
      break
    }
    bytes += charBytes
    utf16Units += ch.length
  }
  return utf16Units
}

/** 将 Google Gemini SSE 流转换为应用统一的 MessageStreamEvent */
export async function* parseGeminiStream(
  body: ReadableStream<Uint8Array>,
  signal: AbortSignal,
  createStreamError: (message: string) => Error
): AsyncGenerator<MessageStreamEvent> {
  let started = false
  let blockIndex = 0
  let thinkingIndex: number | null = null
  let textIndex: number | null = null
  let finishReason: string | undefined
  let blockReason: string | undefined
  let usage: MessageUsage | undefined
  let accumulatedAnswerText = ''

  const webSearchQueries: string[] = []
  const seenQueries = new Set<string>()
  const searchResults: WebSearchResult[] = []
  const seenUrls = new Set<string>()
  let latestGroundingChunks: Array<{ url: string; title: string | null } | null> = []
  const scopedSupports: Array<{
    support: GeminiGroundingSupport
    chunks: ReadonlyArray<{ url: string; title: string | null } | null>
  }> = []

  const closeThinking = function* (): Generator<MessageStreamEvent> {
    if (thinkingIndex !== null) {
      yield { type: 'content_block_stop', index: thinkingIndex }
      thinkingIndex = null
    }
  }

  const closeText = function* (): Generator<MessageStreamEvent> {
    if (textIndex !== null) {
      yield { type: 'content_block_stop', index: textIndex }
      textIndex = null
    }
  }

  let receivedDone = false
  for await (const event of readServerSentEvents(body, signal, () => receivedDone)) {
    const chunk = readStreamPayload(event, createStreamError) as GeminiResponseChunk | undefined
    if (event.data.trim() === '[DONE]') {
      receivedDone = true
      continue
    }
    if (!chunk || receivedDone) {
      continue
    }
    if (!started) {
      started = true
      yield {
        type: 'message_start',
        message: {
          id: chunk.responseId ?? `gemini-${Date.now()}`,
          model: chunk.modelVersion ?? '',
        },
      }
    }
    if (chunk.promptFeedback?.blockReason) {
      blockReason = chunk.promptFeedback.blockReason
    }
    if (chunk.usageMetadata) {
      const totalPrompt = chunk.usageMetadata.promptTokenCount ?? 0
      const cached = Math.min(
        totalPrompt,
        Math.max(0, chunk.usageMetadata.cachedContentTokenCount ?? 0)
      )
      const output =
        (chunk.usageMetadata.candidatesTokenCount ?? 0) +
        (chunk.usageMetadata.thoughtsTokenCount ?? 0)
      usage = {
        input_tokens: Math.max(0, totalPrompt - cached),
        cache_creation_input_tokens: 0,
        cache_read_input_tokens: cached,
        output_tokens: output,
      }
    }

    const candidate = chunk.candidates?.[0]
    if (!candidate) {
      continue
    }
    if (candidate.finishReason) {
      finishReason = candidate.finishReason
    }

    const parts = candidate.content?.parts
    if (Array.isArray(parts)) {
      for (const part of parts) {
        if (!part || typeof part.text !== 'string' || !part.text) {
          continue
        }
        if (part.thought === true) {
          yield* closeText()
          if (thinkingIndex === null) {
            thinkingIndex = blockIndex++
            yield {
              type: 'content_block_start',
              index: thinkingIndex,
              content_block: { type: 'thinking', thinking: '', signature: '' },
            }
          }
          yield {
            type: 'content_block_delta',
            index: thinkingIndex,
            delta: { type: 'thinking_delta', thinking: part.text },
          }
        } else {
          yield* closeThinking()
          accumulatedAnswerText += part.text
          if (textIndex === null) {
            textIndex = blockIndex++
            yield {
              type: 'content_block_start',
              index: textIndex,
              content_block: { type: 'text', text: '', citations: [] },
            }
          }
          yield {
            type: 'content_block_delta',
            index: textIndex,
            delta: { type: 'text_delta', text: part.text },
          }
        }
      }
    }

    const grounding = candidate.groundingMetadata
    if (grounding) {
      if (Array.isArray(grounding.webSearchQueries)) {
        for (const q of grounding.webSearchQueries) {
          const cleanQ = typeof q === 'string' ? q.trim() : ''
          if (cleanQ && !seenQueries.has(cleanQ)) {
            seenQueries.add(cleanQ)
            webSearchQueries.push(cleanQ)
          }
        }
      }
      if (Array.isArray(grounding.groundingChunks)) {
        const frameChunks: Array<{ url: string; title: string | null } | null> = []
        grounding.groundingChunks.forEach((gc, idx) => {
          const uri = gc.web?.uri?.trim()
          const title = gc.web?.title?.trim() || null
          if (!uri) {
            frameChunks[idx] = null
            return
          }
          frameChunks[idx] = { url: uri, title }
          if (!seenUrls.has(uri)) {
            seenUrls.add(uri)
            searchResults.push({
              type: 'web_search_result',
              url: uri,
              title: title || uri,
              snippet: '',
              site_icon: null,
              site_name: null,
              encrypted_content: '',
              page_age: null,
            })
          }
        })
        latestGroundingChunks = frameChunks
      }
      if (Array.isArray(grounding.groundingSupports)) {
        for (const support of grounding.groundingSupports) {
          scopedSupports.push({ support, chunks: latestGroundingChunks })
        }
      }
    }
  }

  if (!started || (!finishReason && !blockReason)) {
    throw new Error('Incomplete Gemini stream')
  }
  yield* closeThinking()
  yield* closeText()

  if (searchResults.length > 0 || webSearchQueries.length > 0) {
    const toolUseId = `srvtoolu_gemini_search_0`
    const blocks: ServerToolBlock[] = [
      {
        type: 'server_tool_use',
        id: toolUseId,
        name: 'deepseek_web_search',
        input: { action: 'search', queries: webSearchQueries },
        caller: { type: 'direct' },
        kind: 'search',
      },
      {
        type: 'web_search_tool_result',
        tool_use_id: toolUseId,
        kind: 'search',
        content: searchResults,
      },
    ]
    yield { type: 'openai_tool_blocks', blocks }
  }

  if (scopedSupports.length > 0) {
    const annotations: OpenAITextAnnotation[] = []
    for (const entry of scopedSupports) {
      const { support } = entry
      const chunks = entry.chunks.length > 0 ? entry.chunks : latestGroundingChunks
      const indices = support.groundingChunkIndices
      if (!Array.isArray(indices) || indices.length === 0 || chunks.length === 0) {
        continue
      }
      const rawEndByte = support.segment?.endIndex
      const endUtf16Offset =
        typeof rawEndByte === 'number' && Number.isFinite(rawEndByte)
          ? utf8ByteOffsetToUtf16Offset(accumulatedAnswerText, rawEndByte)
          : undefined
      for (const chunkIdx of indices) {
        const ref = chunks[chunkIdx]
        if (!ref) {
          continue
        }
        annotations.push({
          url: ref.url,
          title: ref.title,
          ...(endUtf16Offset !== undefined && endUtf16Offset > 0
            ? { end_index: endUtf16Offset }
            : {}),
        })
      }
    }
    if (annotations.length > 0) {
      yield { type: 'openai_text_annotations', annotations }
    }
  }

  const stopReason = toGeminiStopReason(finishReason, blockReason)
  yield {
    type: 'message_delta',
    delta: {
      stop_reason: stopReason,
      stop_sequence: null,
      ...(stopReason === 'refusal'
        ? { stop_details: { type: 'refusal' as const, category: null, explanation: null } }
        : {}),
    },
    ...(usage ? { usage } : {}),
  }
  yield { type: 'message_stop' }
}
