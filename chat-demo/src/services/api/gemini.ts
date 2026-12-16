import { readServerSentEvents } from './sse.js'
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

export const DEFAULT_GEMINI_BASE_URL = 'https://generativelanguage.googleapis.com'
export const DEFAULT_GEMINI_MODEL = 'gemini-flash-latest'
export const MAX_GEMINI_INLINE_FILE_BYTES = 18 * 1024 * 1024

type GeminiPart =
  | { text: string }
  | { inlineData: { mimeType: string; data: string } }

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

/** 规范化 Google Gemini 原生 API Base URL，自动补全 /v1beta，兼容官方域名与第三方反向代理 */
export const resolveGeminiBaseUrl = (rawBaseUrl: string): string => {
  const trimmed = rawBaseUrl.trim().replace(/\/+$/, '') || DEFAULT_GEMINI_BASE_URL
  const withoutTail = trimmed
    .replace(/:(?:streamGenerateContent|generateContent)$/i, '')
    .replace(/\/models(?:\/[^/]+)?$/i, '')
    .replace(/\/+$/, '')
  if (/\/v1(?:beta|alpha)?$/i.test(withoutTail)) {
    return withoutTail
  }
  return `${withoutTail}/v1beta`
}

export const resolveGeminiModelsUrl = (rawBaseUrl: string): string =>
  `${resolveGeminiBaseUrl(rawBaseUrl)}/models?pageSize=1`

export const resolveGeminiStreamUrl = (rawBaseUrl: string, rawModel: string): string => {
  const cleanModel = (rawModel.trim() || DEFAULT_GEMINI_MODEL).replace(/^models\//i, '')
  return `${resolveGeminiBaseUrl(rawBaseUrl)}/models/${encodeURIComponent(cleanModel)}:streamGenerateContent?alt=sse`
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
  return ['pdf', 'mp3', 'wav', 'ogg', 'flac', 'aac', 'm4a', 'mp4', 'mov', 'webm', 'mpeg', 'mpg'].includes(
    ext
  )
}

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

  for (const message of body.messages) {
    if (message.role === 'latest_reminder') {
      continue
    }
    if (message.role === 'user') {
      pushTurn('user', buildGeminiUserParts(message.content))
      continue
    }
    const text = extractAssistantText(message.content)
    if (text) {
      pushTurn('model', [{ text }])
    }
  }

  const systemText = options?.customSystemPrompt?.trim()
  const includeThoughts = options?.enableThinking === true && body.thinking?.type === 'enabled'
  const enableSearch = options?.enableSearch === true

  return {
    ...(systemText ? { systemInstruction: { parts: [{ text: systemText }] } } : {}),
    contents,
    ...(includeThoughts
      ? {
          generationConfig: {
            thinkingConfig: { includeThoughts: true },
          },
        }
      : {}),
    ...(enableSearch
      ? {
          tools: [{ google_search: {} }],
        }
      : {}),
  }
}

export const isGeminiThinkingRejectedError = (error: unknown): boolean => {
  const status = typeof error === 'object' && error !== null && 'status' in error ? (error as { status?: number }).status : undefined
  if (status !== 400 && status !== 422) {
    return false
  }
  const msg = error instanceof Error ? error.message : String(error)
  return /thinkingConfig|includeThoughts|thinking_config|include_thoughts|thinking is not supported|thought summaries/i.test(
    msg
  )
}

export const isGeminiSearchRejectedError = (error: unknown): boolean => {
  const status = typeof error === 'object' && error !== null && 'status' in error ? (error as { status?: number }).status : undefined
  const msg = error instanceof Error ? error.message : String(error)
  if (status === 429 && /exceeded your current quota|RESOURCE_EXHAUSTED/i.test(msg)) {
    return true
  }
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

const utf8ByteOffsetToCodePointOffset = (text: string, byteOffset: number): number => {
  if (byteOffset <= 0 || !text) {
    return 0
  }
  let bytes = 0
  let codePoints = 0
  for (const ch of text) {
    const cp = ch.codePointAt(0) ?? 0
    const charBytes = cp <= 0x7f ? 1 : cp <= 0x7ff ? 2 : cp <= 0xffff ? 3 : 4
    if (bytes + charBytes > byteOffset) {
      break
    }
    bytes += charBytes
    codePoints += 1
  }
  return codePoints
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
  const groundingChunksByIndex: Array<{ url: string; title: string | null } | null> = []
  const rawSupports: GeminiGroundingSupport[] = []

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

  for await (const { event: eventName, data } of readServerSentEvents(body, signal)) {
    const trimmed = data.trim()
    if (!trimmed || trimmed === '[DONE]') {
      continue
    }
    let chunk: GeminiResponseChunk
    try {
      chunk = JSON.parse(trimmed) as GeminiResponseChunk
    } catch {
      if (eventName === 'error') {
        throw createStreamError(trimmed)
      }
      continue
    }
    if (chunk.error?.message) {
      throw createStreamError(chunk.error.message)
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
      const cached = Math.min(totalPrompt, Math.max(0, chunk.usageMetadata.cachedContentTokenCount ?? 0))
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
        grounding.groundingChunks.forEach((gc, idx) => {
          const uri = gc.web?.uri?.trim()
          const title = gc.web?.title?.trim() || null
          if (!uri) {
            return
          }
          groundingChunksByIndex[idx] = { url: uri, title }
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
      }
      if (Array.isArray(grounding.groundingSupports)) {
        rawSupports.push(...grounding.groundingSupports)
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

  if (rawSupports.length > 0 && groundingChunksByIndex.length > 0) {
    const annotations: OpenAITextAnnotation[] = []
    for (const support of rawSupports) {
      const indices = support.groundingChunkIndices
      if (!Array.isArray(indices) || indices.length === 0) {
        continue
      }
      const rawEndByte = support.segment?.endIndex
      const endCodePoint =
        typeof rawEndByte === 'number' && Number.isFinite(rawEndByte)
          ? utf8ByteOffsetToCodePointOffset(accumulatedAnswerText, rawEndByte)
          : undefined
      for (const chunkIdx of indices) {
        const ref = groundingChunksByIndex[chunkIdx]
        if (!ref) {
          continue
        }
        annotations.push({
          url: ref.url,
          title: ref.title,
          ...(endCodePoint !== undefined && endCodePoint > 0 ? { end_index: endCodePoint } : {}),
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
