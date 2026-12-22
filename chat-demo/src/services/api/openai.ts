/**
 * 模块职责：OpenAI Chat Completions 兼容协议（覆盖 OpenAI 官方、DeepSeek `/v1`、RankAI 网关及第三方中转站）的端点解析、多风格文件/搜索请求体构建及 SSE 流事件归一化。
 * 调用链与依赖：上游被 `api/client.ts` 调用；下游依赖 `usage.ts`、`reminders.ts`、`openaiFiles.ts`、`sse.ts` 与 `types.ts`。
 * 核心约束：
 * - 文件内容块支持两种协议变体：`deepseek-flat`（`{ type: 'file', file_id }`）与 `openai-nested`（`{ type: 'file', file: { file_id } }`）；
 * - 联网搜索参数支持 `deepseek-tools`（`deepseek_web_search` + `deepseek_read_url`）、`openai-web-search-options`（`web_search_options: {}`）与 `none` 三档切换；
 * - `parseOpenAIStream` 兼容 `delta.reasoning_content` / `delta.reasoning` 思考流、`server_tool_event` / `delta.server_tool_calls` 分步工具关联，以及仅有顶层 `search_results`/`citations`/`annotations` 时的合成搜索结果块回填；
 * - 未收到 `finish_reason` 且无 `[DONE]` 时抛流不完整异常；压缩模式（`requireExplicitFinish = true`）下必须收到明确 `finish_reason === 'stop'` 方可提交摘要。
 */
import { mergeOpenAIUsage } from './usage.js'
import { withInlineReminders } from './reminders.js'
import type { OpenAIFileBlockStyle, OpenAISearchMode } from './openaiFiles.js'
import { readServerSentEvents, readStreamPayload } from './sse.js'
import type {
  CreateMessageRequest,
  MessageParam,
  MessageStreamEvent,
  MessageUsage,
  OpenAITextAnnotation,
  ServerToolBlock,
  ServerToolInput,
  ServerToolKind,
  ServerToolUseBlock,
  StopReason,
  WebFetchToolResultBlock,
  WebSearchResult,
  WebSearchToolResultBlock,
} from './types.js'

type OpenAIContentPart =
  | { type: 'text'; text: string }
  | { type: 'image_url'; image_url: { url: string } }
  | { type: 'file'; file_id: string }
  | { type: 'file'; file: { file_id: string } }

type OpenAIMessage = {
  role: 'system' | 'user' | 'assistant'
  content: string | OpenAIContentPart[]
}

type OpenAIAnnotation = {
  type?: string
  url?: string
  title?: string | null
  start_index?: number
  end_index?: number
  url_citation?: {
    url?: string
    title?: string | null
    start_index?: number
    end_index?: number
  }
}

type OpenAISearchSourceItem = {
  url?: string
  title?: string | null
  snippet?: string | null
  content?: string | null
  site_name?: string | null
  site_icon?: string | null
  favicon?: string | null
  page_age?: string | null
  published_at?: string | null
  date?: string | null
  image_url?: string
  encrypted_content?: string
}

type OpenAIServerToolCall = {
  index?: number
  id?: string
  type?: string
  name?: string
  kind?: string
  status?: string
  action?: {
    type?: string
    action?: string
    queries?: string[]
    query?: string
    url?: string
    pattern?: string
  }
  sources?: OpenAISearchSourceItem[]
  results?: OpenAISearchSourceItem[]
  result?: {
    url?: string
    title?: string | null
    published_at?: string | null
    error_code?: string
  }
}

type OpenAIServerToolEvent = {
  type?: string
  step?: number
  call?: OpenAIServerToolCall
}

type OpenAIChunk = {
  id?: string
  model?: string
  error?: { message?: string }
  search_results?: OpenAISearchSourceItem[]
  citations?: Array<string | OpenAISearchSourceItem>
  choices?: Array<{
    delta?: {
      content?: string | null
      reasoning_content?: string | null
      reasoning?: string | null
      annotations?: OpenAIAnnotation[]
      server_tool_calls?: OpenAIServerToolCall[]
    }
    server_tool_event?: OpenAIServerToolEvent
    finish_reason?: string | null
  }>
  usage?: {
    prompt_tokens?: number
    completion_tokens?: number
    prompt_cache_hit_tokens?: number
    prompt_tokens_details?: {
      cached_tokens?: number
    }
  }
}

/** 规范化第三方 OpenAI 兼容接口地址，自动补全 /v1/chat/completions、/models 或 /files，保留查询参数 */
export const resolveOpenAIEndpoint = (
  rawBaseUrl: string,
  endpoint: 'chat/completions' | 'models' | 'files'
): string => {
  const trimmed = rawBaseUrl.trim()
  if (!trimmed) {
    return `/v1/${endpoint}`
  }
  try {
    const parsed = new URL(trimmed)
    const pathname = parsed.pathname.replace(/\/+$/, '')
    if (/\/chat\/completions$/i.test(pathname)) {
      parsed.pathname =
        endpoint === 'chat/completions'
          ? pathname
          : `${pathname.slice(0, -'/chat/completions'.length)}/${endpoint}`
      return parsed.toString()
    }
    parsed.pathname = pathname ? `${pathname}/${endpoint}` : `/v1/${endpoint}`
    return parsed.toString()
  } catch {
    const normalized = trimmed.replace(/\/+$/, '')
    if (/\/chat\/completions$/i.test(normalized)) {
      return endpoint === 'chat/completions'
        ? normalized
        : `${normalized.slice(0, -'/chat/completions'.length)}/${endpoint}`
    }
    return `${normalized}/${endpoint}`
  }
}

const extractText = (content: MessageParam['content']): string => {
  if (typeof content === 'string') {
    return content
  }
  return content
    .filter((block): block is { type: 'text'; text: string } => block.type === 'text')
    .map((block) => block.text)
    .join('\n')
}

const buildOpenAIUserContent = (
  content: Extract<MessageParam, { role: 'user' }>['content'],
  fileBlockStyle: OpenAIFileBlockStyle = 'deepseek-flat'
): string | OpenAIContentPart[] | null => {
  if (typeof content === 'string') {
    return content || null
  }
  const mediaParts: OpenAIContentPart[] = []
  const textParts: string[] = []
  for (const block of content) {
    if (block.type === 'image_url' && block.image_url.url) {
      mediaParts.push({ type: 'image_url', image_url: { url: block.image_url.url } })
    } else if (block.type === 'file' && block.file_id) {
      mediaParts.push(
        fileBlockStyle === 'openai-nested'
          ? { type: 'file', file: { file_id: block.file_id } }
          : { type: 'file', file_id: block.file_id }
      )
    } else if (block.type === 'text' && block.text) {
      textParts.push(block.text)
    }
  }
  const text = textParts.join('\n')
  if (mediaParts.length === 0) {
    return text || null
  }
  return text ? [...mediaParts, { type: 'text', text }] : mediaParts
}

/**
 * 将应用统一 `CreateMessageRequest` 转换为 OpenAI `/chat/completions` 流式请求体。
 * @param body 统一对话请求参数
 * @param options 思考开关、文件块序列化风格、联网搜索工具模式及是否请求流式用量统计
 */
export const buildOpenAIChatBody = (
  body: CreateMessageRequest,
  options?: {
    includeThinking?: boolean
    fileBlockStyle?: OpenAIFileBlockStyle
    searchMode?: OpenAISearchMode
    includeUsage?: boolean
  }
) => {
  const fileBlockStyle = options?.fileBlockStyle ?? 'deepseek-flat'
  const searchMode = options?.searchMode ?? 'none'
  const messages: OpenAIMessage[] = []
  if (body.system.trim()) {
    messages.push({ role: 'system', content: body.system })
  }
  for (const message of withInlineReminders(body.messages)) {
    if (message.role === 'user') {
      const content = buildOpenAIUserContent(message.content, fileBlockStyle)
      if (content) {
        messages.push({ role: 'user', content })
      }
      continue
    }
    const content = extractText(message.content)
    if (content) {
      messages.push({ role: message.role, content })
    }
  }
  const searchPayload =
    searchMode === 'deepseek-tools'
      ? {
          tools: [
            { type: 'deepseek_read_url', name: 'deepseek_read_url' },
            { type: 'deepseek_web_search', name: 'deepseek_web_search' },
          ],
        }
      : searchMode === 'openai-web-search-options'
        ? { web_search_options: {} }
        : {}
  const maxTokens =
    typeof body.max_tokens === 'number' && Number.isFinite(body.max_tokens)
      ? Math.min(131_072, Math.max(256, Math.floor(body.max_tokens)))
      : undefined
  return {
    model: body.model,
    messages,
    stream: true,
    ...(maxTokens !== undefined ? { max_tokens: maxTokens } : {}),
    ...(options?.includeUsage !== false ? { stream_options: { include_usage: true } } : {}),
    ...(options?.includeThinking && body.thinking ? { thinking: body.thinking } : {}),
    ...searchPayload,
  }
}

const toStopReason = (finishReason: string | null | undefined): StopReason => {
  if (
    finishReason === 'length' ||
    finishReason === 'max_tokens' ||
    finishReason === 'max_output_tokens'
  ) {
    return 'max_tokens'
  }
  if (
    finishReason === 'content_filter' ||
    finishReason === 'refusal' ||
    finishReason === 'safety'
  ) {
    return 'refusal'
  }
  return 'end_turn'
}

const VALID_TOOL_KINDS = new Set<ServerToolKind>([
  'search',
  'deep_search',
  'read_link',
  'image_search',
  'deep_image_search',
])

const normalizeServerToolKind = (raw: string | undefined, isReadUrl: boolean): ServerToolKind => {
  if (raw && VALID_TOOL_KINDS.has(raw as ServerToolKind)) {
    return raw as ServerToolKind
  }
  return isReadUrl ? 'read_link' : 'search'
}

const toWebSearchResult = (item: OpenAISearchSourceItem): WebSearchResult | null => {
  const url = item.url?.trim()
  if (!url) {
    return null
  }
  return {
    type: 'web_search_result',
    url,
    title: item.title?.trim() || url,
    ...(item.image_url ? { image_url: item.image_url } : {}),
    snippet: (item.snippet ?? item.content ?? '').trim(),
    site_icon: item.site_icon?.trim() || item.favicon?.trim() || null,
    site_name: item.site_name?.trim() || null,
    encrypted_content: item.encrypted_content ?? '',
    page_age: item.page_age?.trim() || item.published_at?.trim() || item.date?.trim() || null,
  }
}

const toServerToolUseBlock = (
  call: OpenAIServerToolCall,
  fallbackId: string
): ServerToolUseBlock => {
  const actionType = (call.action?.type ?? call.action?.action ?? '').toLowerCase()
  const isReadUrl =
    call.type === 'deepseek_read_url' ||
    call.name === 'deepseek_read_url' ||
    actionType === 'read_link'
  const kind = normalizeServerToolKind(call.kind, isReadUrl)
  let input: ServerToolInput
  if (actionType === 'read_link' || isReadUrl) {
    input = { action: 'read_link', url: call.action?.url ?? '' }
  } else if (actionType === 'open_page') {
    input = { action: 'open_page', url: call.action?.url ?? '' }
  } else if (actionType === 'find_in_page') {
    input = {
      action: 'find_in_page',
      url: call.action?.url ?? '',
      pattern: call.action?.pattern ?? '',
    }
  } else {
    const queries = Array.isArray(call.action?.queries)
      ? call.action.queries.filter((q): q is string => typeof q === 'string' && q.trim().length > 0)
      : call.action?.query?.trim()
        ? [call.action.query.trim()]
        : []
    input = { action: 'search', queries }
  }
  return {
    type: 'server_tool_use',
    id: call.id?.trim() || fallbackId,
    name: isReadUrl ? 'deepseek_read_url' : 'deepseek_web_search',
    input,
    caller: { type: 'direct' },
    kind,
  }
}

const toServerToolResultBlock = (
  call: OpenAIServerToolCall,
  useBlock: ServerToolUseBlock
): WebSearchToolResultBlock | WebFetchToolResultBlock | null => {
  if (useBlock.input.action === 'search') {
    const rawSources = Array.isArray(call.sources)
      ? call.sources
      : Array.isArray(call.results)
        ? call.results
        : null
    const searchKind = useBlock.kind === 'read_link' ? 'search' : useBlock.kind
    if (call.status === 'failed') {
      return {
        type: 'web_search_tool_result',
        tool_use_id: useBlock.id,
        kind: searchKind,
        content: [{ type: 'web_search_tool_result_error', error_code: 'unavailable' }],
      }
    }
    if (!rawSources && call.status !== 'completed') {
      return null
    }
    const items = (rawSources ?? [])
      .map(toWebSearchResult)
      .filter((item): item is WebSearchResult => item !== null)
    return {
      type: 'web_search_tool_result',
      tool_use_id: useBlock.id,
      kind: searchKind,
      content: items,
    }
  }
  if (call.status !== 'completed' && call.status !== 'failed' && !call.result) {
    return null
  }
  const fetchKind = useBlock.kind === 'read_link' ? 'read_link' : 'deep_search'
  if (call.status === 'failed' || call.result?.error_code) {
    return {
      type: 'web_fetch_tool_result',
      tool_use_id: useBlock.id,
      kind: fetchKind,
      content: { type: 'web_fetch_tool_result_error', error_code: 'unavailable' },
    }
  }
  const fetchedUrl = call.result?.url || useBlock.input.url
  return {
    type: 'web_fetch_tool_result',
    tool_use_id: useBlock.id,
    kind: fetchKind,
    content: {
      type: 'web_fetch_result',
      url: fetchedUrl,
      published_at: call.result?.published_at ?? null,
      content: {
        type: 'document',
        title: call.result?.title ?? null,
        source: { type: 'text', media_type: 'text/plain', data: '' },
      },
    },
  }
}

const parseOpenAIAnnotation = (item: OpenAIAnnotation): OpenAITextAnnotation | null => {
  const nested = item.url_citation
  const url = (nested?.url ?? item.url)?.trim()
  if (!url) {
    return null
  }
  const startIndex = nested?.start_index ?? item.start_index
  const endIndex = nested?.end_index ?? item.end_index
  return {
    url,
    title: nested?.title ?? item.title ?? null,
    ...(typeof startIndex === 'number' ? { start_index: startIndex } : {}),
    ...(typeof endIndex === 'number' ? { end_index: endIndex } : {}),
  }
}

/** 将 OpenAI 兼容 SSE 流转换为应用内部统一的 MessageStreamEvent */
export async function* parseOpenAIStream(
  body: ReadableStream<Uint8Array>,
  signal: AbortSignal,
  createStreamError: (message: string) => Error,
  requireExplicitFinish = false
): AsyncGenerator<MessageStreamEvent> {
  let started = false
  let receivedDone = false
  let blockIndex = 0
  let thinkingIndex: number | null = null
  let textIndex: number | null = null
  let emittedAnyText = false
  let finishReason: string | null | undefined
  let usage: MessageUsage | undefined
  let syntheticToolSeq = 0

  const uses = new Map<string, ServerToolUseBlock>()
  const toolIds = new Map<string, string>()
  const pendingTools = new Set<string>()
  const emittedToolResultIds = new Set<string>()
  const deferredToolBlocks: ServerToolBlock[] = []
  const collectedAnnotations: OpenAITextAnnotation[] = []
  const fallbackSearchResults: WebSearchResult[] = []
  const fallbackSearchUrls = new Set<string>()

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

  const emitToolBlock = function* (block: ServerToolBlock): Generator<MessageStreamEvent> {
    if (emittedAnyText) {
      deferredToolBlocks.push(block)
      return
    }
    yield* closeThinking()
    const idx = blockIndex++
    yield { type: 'content_block_start', index: idx, content_block: block }
    yield { type: 'content_block_stop', index: idx }
  }

  const processServerToolCall = function* (
    call: OpenAIServerToolCall,
    forceComplete: boolean,
    step?: number
  ): Generator<MessageStreamEvent> {
    // 部分代理把动作放在开始帧、结果放在完成帧；显式 ID 优先，其次按索引或步骤关联。
    const key = Number.isInteger(call.index)
      ? 'index:' + call.index
      : Number.isInteger(step)
        ? 'step:' + step
        : undefined
    const complete = forceComplete || call.status === 'completed' || call.status === 'failed'
    const previousId = key && toolIds.get(key)
    let id =
      call.id?.trim() ||
      (previousId && (complete || pendingTools.has(previousId)) ? previousId : undefined)
    if (!id && complete && pendingTools.size) {
      const url = (call.action?.url ?? call.result?.url)?.trim()
      const match = url
        ? [...pendingTools].find((pending) => {
            const input = uses.get(pending)?.input
            return Boolean(input && 'url' in input && input.url === url)
          })
        : undefined
      id = match ?? (!url && pendingTools.size === 1 ? pendingTools.values().next().value : undefined)
    }
    id ||= 'srvtoolu_oai_auto_' + syntheticToolSeq++
    if (key) {
      toolIds.set(key, id)
    }
    const useBlock = uses.get(id) ?? toServerToolUseBlock(call, id)
    if (!uses.has(id)) {
      uses.set(id, useBlock)
      pendingTools.add(id)
      yield* emitToolBlock(useBlock)
    }
    if (!emittedToolResultIds.has(id)) {
      const normalizedCall = forceComplete && !call.status ? { ...call, status: 'completed' } : call
      const resultBlock = toServerToolResultBlock(normalizedCall, useBlock)
      if (resultBlock) {
        pendingTools.delete(id)
        emittedToolResultIds.add(id)
        yield* emitToolBlock(resultBlock)
      }
    }
  }

  const recordFallbackSources = (items: Array<string | OpenAISearchSourceItem> | undefined) => {
    if (!Array.isArray(items)) {
      return
    }
    for (const raw of items) {
      const parsed =
        typeof raw === 'string'
          ? toWebSearchResult({ url: raw, title: raw })
          : toWebSearchResult(raw)
      if (parsed && !fallbackSearchUrls.has(parsed.url)) {
        fallbackSearchUrls.add(parsed.url)
        fallbackSearchResults.push(parsed)
      }
    }
  }

  for await (const event of readServerSentEvents(body, signal, () => receivedDone)) {
    const chunk = readStreamPayload(event, createStreamError) as OpenAIChunk | undefined
    if (event.data.trim() === '[DONE]') {
      receivedDone = true
      continue
    }
    if (!chunk) {
      if (requireExplicitFinish && event.data.trim()) {
        throw new Error('Malformed compaction stream')
      }
      continue
    }
    if (receivedDone) {
      continue
    }
    if (!started) {
      started = true
      yield {
        type: 'message_start',
        message: {
          id: chunk.id ?? `openai-${Date.now()}`,
          model: chunk.model ?? '',
        },
      }
    }
    recordFallbackSources(chunk.search_results)
    recordFallbackSources(chunk.citations)
    if (chunk.usage) {
      usage = mergeOpenAIUsage(usage, chunk.usage)
    }
    const choice = chunk.choices?.[0]
    if (!choice) {
      continue
    }
    if (choice.finish_reason) {
      finishReason = choice.finish_reason
    }
    if (choice.server_tool_event?.call) {
      const evType = choice.server_tool_event.type
      yield* processServerToolCall(
        choice.server_tool_event.call,
        evType === 'call_completed',
        choice.server_tool_event.step
      )
    }
    const reasoning = choice.delta?.reasoning_content ?? choice.delta?.reasoning
    if (reasoning) {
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
        delta: { type: 'thinking_delta', thinking: reasoning },
      }
    }
    const content = choice.delta?.content
    if (content) {
      yield* closeThinking()
      emittedAnyText = true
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
        delta: { type: 'text_delta', text: content },
      }
    }
    if (Array.isArray(choice.delta?.server_tool_calls)) {
      for (const call of choice.delta.server_tool_calls) {
        yield* processServerToolCall(call, true)
      }
    }
    if (Array.isArray(choice.delta?.annotations) && choice.delta.annotations.length > 0) {
      for (const item of choice.delta.annotations) {
        const parsed = parseOpenAIAnnotation(item)
        if (parsed) {
          collectedAnnotations.push(parsed)
        }
      }
    }
  }

  // 网络正常 EOF 也可能丢失末帧，不能凭已有正文伪造成功结束。压缩还需要明确的完成原因。
  if (
    !started ||
    (!finishReason && !receivedDone) ||
    (requireExplicitFinish && finishReason !== 'stop' && toStopReason(finishReason) === 'end_turn')
  ) {
    throw new Error('Incomplete OpenAI stream')
  }
  yield* closeThinking()
  yield* closeText()

  // 若服务端仅返回了顶层 search_results/citations 或 OpenAI url_citation annotations 而无 server_tool_calls，
  // 合成一组标准搜索结果块，使顶部「搜索到 N 个网页」和底部来源胶囊保持一致体验。
  if (emittedToolResultIds.size === 0) {
    if (fallbackSearchResults.length === 0 && collectedAnnotations.length > 0) {
      for (const ann of collectedAnnotations) {
        recordFallbackSources([{ url: ann.url, title: ann.title }])
      }
    }
    if (fallbackSearchResults.length > 0) {
      const synthId = `srvtoolu_oai_synth_${syntheticToolSeq++}`
      deferredToolBlocks.push(
        {
          type: 'server_tool_use',
          id: synthId,
          name: 'deepseek_web_search',
          input: { action: 'search', queries: [] },
          caller: { type: 'direct' },
          kind: 'search',
        },
        {
          type: 'web_search_tool_result',
          tool_use_id: synthId,
          kind: 'search',
          content: fallbackSearchResults,
        }
      )
    }
  }

  if (deferredToolBlocks.length > 0) {
    yield { type: 'openai_tool_blocks', blocks: deferredToolBlocks }
  }
  if (collectedAnnotations.length > 0) {
    yield { type: 'openai_text_annotations', annotations: collectedAnnotations }
  }

  yield {
    type: 'message_delta',
    delta: {
      stop_reason: toStopReason(finishReason),
      stop_sequence: null,
    },
    ...(usage ? { usage } : {}),
  }
  yield { type: 'message_stop' }
}
