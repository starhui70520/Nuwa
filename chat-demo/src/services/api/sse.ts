/**
 * 模块职责：严格遵循 WHATWG Event Stream 规范的流式 SSE（`text/event-stream`）增量解码器、流内错误帧提取器与可取消的 `ReadableStream` 异步生成器。
 * 调用链与依赖：被 `api/client.ts`（Anthropic 流）、`api/openai.ts`（OpenAI 流）、`api/gemini.ts`（Gemini 流）统一用于消费底层网络字节流；无外部业务依赖。
 * 核心约束：
 * - `TextDecoder` 启用 `{ stream: true }` 保护跨 TCP 分片的多字节 UTF-8 字符不出现乱码，且 `ServerSentEventDecoder` 在分片末尾遇到孤立 `\r` 时延后到下一分片再判定是否为 `\r\n`；
 * - `end()` 在流关闭但末尾帧缺少结束空行时，普通业务帧不予伪造派发，但显式错误帧必须强制派发以防吞掉网关断流前的报错原因；
 * - `readServerSentEvents` 在检测到终止标记（`hasTerminalMarker()`，如 `[DONE]` 或 `message_stop`）后启动 500ms 排空定时器：既允许紧随其后的尾随错误帧送达，又能在不良反向代理不主动关闭连接时及时 `reader.cancel()` 释放套接字。
 */

/** 单条解码完成的 WHATWG Server-Sent Event 帧结构。 */
export type ServerSentEvent = {
  /** `event` 字段，缺省为 `message` */
  event: string
  /** 多行 `data` 以 `\n` 连接 */
  data: string
  /** 最近一次 `id` 字段 */
  lastEventId: string
}

const LINE_BREAK = /\r\n|\r|\n/g

/** 错误事件可能只有顶层 message、字符串、错误码，甚至完全没有 data。 */
const streamError = (name: string, data: string, payload: unknown): string | null => {
  const item = payload as {
    type?: unknown
    error?: unknown
    message?: unknown
    delta?: { stop_reason?: unknown }
    choices?: { finish_reason?: unknown }[]
    candidates?: { finishReason?: unknown }[]
  } | null
  const finish =
    item?.delta?.stop_reason ??
    item?.choices?.[0]?.finish_reason ??
    item?.candidates?.[0]?.finishReason
  if (typeof finish === 'string' && /^(?:error|failed|failure)$/i.test(finish)) {
    return typeof item?.message === 'string' ? item.message : 'Stream failed'
  }
  const error = item?.error
  if (name !== 'error' && item?.type !== 'error' && (error == null || error === false)) {
    return null
  }
  if (
    typeof error === 'object' &&
    error !== null &&
    'message' in error &&
    typeof error.message === 'string'
  ) {
    return error.message
  }
  if (typeof error === 'string') {
    return error
  }
  return typeof item?.message === 'string' ? item.message : data
}

const parseData = (data: string): unknown => {
  if (!data || data === '[DONE]') {
    return undefined
  }
  try {
    return JSON.parse(data)
  } catch {
    return undefined
  }
}

/** 解析 SSE 帧 `data` JSON 载荷并统一拦截流内错误事件（涵盖 `event: error`、`type: "error"`、`error` 字段及 `finish_reason: "error"`）。 */
export const readStreamPayload = (
  event: ServerSentEvent,
  createError: (message: string) => Error
): unknown => {
  const payload = parseData(event.data)
  const message = streamError(event.event, event.data, payload)
  if (message !== null) {
    throw createError(message)
  }
  return payload
}

/** 有状态的增量文本 SSE 状态机解码器，支持任意粒度分片 `push` 与 EOF `end` 冲刷。 */
export class ServerSentEventDecoder {
  private buffer = ''
  private data = ''
  private hasData = false
  private eventType = ''
  private lastEventId = ''

  /** 输入一段已解码的文本，返回其中完整的事件 */
  push(text: string): ServerSentEvent[] {
    this.buffer += text
    const events: ServerSentEvent[] = []
    let lineStart = 0
    LINE_BREAK.lastIndex = 0
    for (let match = LINE_BREAK.exec(this.buffer); match; match = LINE_BREAK.exec(this.buffer)) {
      // 结尾的 CR 可能是 CRLF 的前半，等下一段再判断
      if (match[0] === '\r' && LINE_BREAK.lastIndex === this.buffer.length) {
        break
      }
      const event = this.processLine(this.buffer.slice(lineStart, match.index))
      if (event) {
        events.push(event)
      }
      lineStart = LINE_BREAK.lastIndex
    }
    this.buffer = this.buffer.slice(lineStart)
    return events
  }

  /** 普通末帧仍须以空行结束。显式错误即使缺少最后一个空行，也不能被当作正常完成。 */
  end(): ServerSentEvent[] {
    const event = this.buffer ? this.processLine(this.buffer.replace(/\r$/, '')) : null
    this.buffer = ''
    const pending = this.dispatch()
    if (event) {
      return [event]
    }
    return pending && streamError(pending.event, pending.data, parseData(pending.data)) !== null
      ? [pending]
      : []
  }

  private processLine(line: string): ServerSentEvent | null {
    if (line === '') {
      return this.dispatch()
    }
    if (line.startsWith(':')) {
      return null
    }
    const colon = line.indexOf(':')
    const field = colon === -1 ? line : line.slice(0, colon)
    let value = colon === -1 ? '' : line.slice(colon + 1)
    if (value.startsWith(' ')) {
      value = value.slice(1)
    }
    switch (field) {
      case 'data':
        this.data = this.hasData ? `${this.data}\n${value}` : value
        this.hasData = true
        break
      case 'event':
        this.eventType = value
        break
      case 'id':
        if (!value.includes('\0')) {
          this.lastEventId = value
        }
        break
      default:
        break
    }
    return null
  }

  private dispatch(): ServerSentEvent | null {
    const event: ServerSentEvent | null =
      this.hasData || this.eventType === 'error'
        ? { event: this.eventType || 'message', data: this.data, lastEventId: this.lastEventId }
        : null
    this.data = ''
    this.hasData = false
    this.eventType = ''
    return event
  }
}

/**
 * 逐个产出字节流中的 SSE 事件；流读完即结束。
 * 中止或调用方提前退出时取消读取以释放连接，不依赖底层网络把中止传到响应体。
 */
export async function* readServerSentEvents(
  stream: ReadableStream<Uint8Array>,
  signal?: AbortSignal,
  hasTerminalMarker?: () => boolean
): AsyncGenerator<ServerSentEvent> {
  const reader = stream.getReader()
  const onAbort = () => {
    reader.cancel(signal?.reason).catch(() => {})
  }
  signal?.addEventListener('abort', onAbort, { once: true })
  // TextDecoder 默认会去掉开头的 BOM；stream: true 保证多字节字符跨分片时不被截断
  const textDecoder = new TextDecoder()
  const decoder = new ServerSentEventDecoder()
  let finished = false
  let drainTimer: ReturnType<typeof setTimeout> | undefined
  try {
    for (;;) {
      // 完成标记之后仍可能有分片送达的错误帧。短暂等待读完响应，兼容不主动关闭连接的网关。
      if (drainTimer === undefined && hasTerminalMarker?.()) {
        drainTimer = setTimeout(() => reader.cancel().catch(() => {}), 500)
      }
      const { done, value } = await reader.read()
      if (done) {
        finished = true
        yield* decoder.push(textDecoder.decode())
        yield* decoder.end()
        return
      }
      yield* decoder.push(textDecoder.decode(value, { stream: true }))
    }
  } finally {
    clearTimeout(drainTimer)
    signal?.removeEventListener('abort', onAbort)
    if (!finished) {
      reader.cancel().catch(() => {})
    }
    reader.releaseLock()
  }
}
