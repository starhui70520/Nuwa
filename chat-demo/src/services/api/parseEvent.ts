/**
 * 模块职责：Anthropic / DeepSeek Messages API 流式事件（`MessageStreamEvent`）的运行时结构校验与容错净化器。
 * 调用链与依赖：被 `api/client.ts` 在消费 Anthropic 兼容 SSE 流时逐帧调用；依赖 `usage.ts` 的 `readUsagePatch` 与 `types.ts` 协议类型。
 * 核心约束：
 * - 只校验 UI 渲染与上下文回传必需的字段结构，保留服务端附加的未知字段与加密 `signature` 原样透传；
 * - 数组内的非法引用项（`citations`）或非法搜索结果条目会被局部过滤剔除，而未识别的新增事件类型或损坏帧静默返回 `null` 丢弃，不中断整条回答流；
 * - 客户端 `tool_use` 块不展示工具内容，原样放行交由上游归并层关闭该条回复的续写能力。
 */
import { readUsagePatch } from './usage.js'
import type {
  ContentBlockDelta,
  MessageStreamEvent,
  OutputBlockStart,
  TextCitation,
} from './types.js'

const isRecord = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === 'object' && !Array.isArray(value)

const isString = (value: unknown): value is string => typeof value === 'string'
const isOptionalString = (value: unknown) => value === undefined || isString(value)
const isNullableString = (value: unknown) => value == null || isString(value)
const isIndex = (value: unknown) => Number.isSafeInteger(value) && (value as number) >= 0

const isCitation = (value: unknown): value is TextCitation =>
  isRecord(value) &&
  value.type === 'web_search_result_location' &&
  isString(value.url) &&
  isNullableString(value.title)

/** 只检查消费内容所需的字段，签名及服务端附带的信息保持原样。 */
const readBlock = (value: unknown): OutputBlockStart | null => {
  if (!isRecord(value)) {
    return null
  }
  switch (value.type) {
    case 'text':
      if (!isString(value.text)) {
        return null
      }
      return {
        ...value,
        type: 'text',
        text: value.text,
        ...(value.citations === undefined
          ? {}
          : {
              citations: Array.isArray(value.citations) ? value.citations.filter(isCitation) : [],
            }),
      }
    case 'thinking':
      if (!isString(value.thinking)) {
        return null
      }
      return {
        ...value,
        signature: isOptionalString(value.signature) ? value.signature : undefined,
      } as OutputBlockStart
    case 'server_tool_use': {
      const input = value.input
      const name = value.name
      if (
        !isString(value.id) ||
        !['deepseek_web_search', 'deepseek_read_url', 'web_search'].includes(name as string) ||
        !isRecord(input)
      ) {
        return null
      }
      if (name === 'web_search') {
        const validKinds = ['search', 'deep_search', 'read_link', 'image_search', 'deep_image_search']
        const kind =
          isString(value.kind) && validKinds.includes(value.kind) ? value.kind : 'search'
        const query = isString(input.query) && input.query.trim() ? input.query.trim() : undefined
        const queries =
          Array.isArray(input.queries) && input.queries.every(isString)
            ? input.queries
            : query
              ? [query]
              : []
        return {
          ...value,
          type: 'server_tool_use',
          id: value.id,
          name: 'web_search',
          kind,
          caller: { type: 'direct' },
          input: {
            action: 'search',
            ...(query ? { query } : {}),
            queries,
          },
        } as OutputBlockStart
      }
      if (
        !['search', 'deep_search', 'read_link', 'image_search', 'deep_image_search'].includes(
          value.kind as string
        )
      ) {
        return null
      }
      switch (input.action) {
        case 'search':
          if (!Array.isArray(input.queries) || !input.queries.every(isString)) {
            return null
          }
          break
        case 'open_page':
        case 'read_link':
          if (!isString(input.url)) {
            return null
          }
          break
        case 'find_in_page':
          if (!isString(input.url) || !isString(input.pattern)) {
            return null
          }
          break
        default:
          return null
      }
      break
    }
    case 'web_search_tool_result': {
      const validSearchKinds = ['search', 'deep_search', 'image_search', 'deep_image_search']
      const resolvedKind =
        value.kind === undefined
          ? 'search'
          : isString(value.kind) && validSearchKinds.includes(value.kind)
            ? value.kind
            : null
      const rawItems = Array.isArray(value.content)
        ? value.content
        : isRecord(value.content) && value.content.type === 'web_search_tool_result_error'
          ? [value.content]
          : null
      if (!isString(value.tool_use_id) || !resolvedKind || !rawItems) {
        return null
      }
      return {
        ...value,
        type: 'web_search_tool_result',
        tool_use_id: value.tool_use_id,
        kind: resolvedKind,
        content: rawItems.flatMap((item) => {
          if (!isRecord(item)) {
            return []
          }
          if (item.type === 'web_search_tool_result_error') {
            return isString(item.error_code) ? [item] : []
          }
          if (
            item.type === 'web_search_result' &&
            isString(item.url) &&
            isString(item.title) &&
            isNullableString(item.snippet) &&
            isNullableString(item.site_name) &&
            isNullableString(item.site_icon) &&
            isNullableString(item.page_age)
          ) {
            return [
              {
                ...item,
                type: 'web_search_result' as const,
                url: item.url,
                title: item.title,
                snippet: isString(item.snippet) ? item.snippet : '',
                site_name: isString(item.site_name) ? item.site_name : null,
                site_icon: isString(item.site_icon) ? item.site_icon : null,
                page_age: isString(item.page_age) ? item.page_age : null,
                encrypted_content: isString(item.encrypted_content) ? item.encrypted_content : '',
              },
            ]
          }
          return []
        }),
      } as OutputBlockStart
    }
    case 'web_fetch_tool_result': {
      const content = value.content
      if (
        !isString(value.tool_use_id) ||
        !['read_link', 'deep_search'].includes(value.kind as string) ||
        !isRecord(content)
      ) {
        return null
      }
      if (content.type === 'web_fetch_tool_result_error') {
        if (!isString(content.error_code)) {
          return null
        }
      } else if (
        content.type !== 'web_fetch_result' ||
        !isString(content.url) ||
        !isRecord(content.content) ||
        !isNullableString(content.content.title) ||
        !isNullableString(content.published_at)
      ) {
        return null
      }
      return {
        ...value,
        signature: isOptionalString(value.signature) ? value.signature : undefined,
      } as OutputBlockStart
    }
    case 'tool_use':
      // 不展示客户端工具内容；交给回复归并层关闭这条回复的续写能力。
      break
    default:
      return null
  }
  return value as OutputBlockStart
}

const readDelta = (value: unknown): ContentBlockDelta | null => {
  if (!isRecord(value)) {
    return null
  }
  switch (value.type) {
    case 'text_delta':
      return isString(value.text) ? (value as ContentBlockDelta) : null
    case 'thinking_delta':
      return isString(value.thinking) ? (value as ContentBlockDelta) : null
    case 'signature_delta':
      return isString(value.signature) ? (value as ContentBlockDelta) : null
    case 'citations_delta':
      return isCitation(value.citation) ? (value as ContentBlockDelta) : null
    case 'input_json_delta':
      return isString(value.partial_json) ? (value as ContentBlockDelta) : null
    default:
      return null
  }
}

/** 未识别或无法安全消费的事件静默丢弃，不影响后续有效内容与正常结束。 */
export const readMessageEvent = (value: unknown): MessageStreamEvent | null => {
  if (!isRecord(value)) {
    return null
  }
  switch (value.type) {
    case 'message_start':
      if (!isRecord(value.message)) {
        return null
      }
      return {
        ...value,
        message: {
          ...value.message,
          usage: readUsagePatch(value.message.usage),
        },
      } as MessageStreamEvent
    case 'content_block_start': {
      const block = readBlock(value.content_block)
      return isIndex(value.index) && block
        ? { type: 'content_block_start', index: value.index as number, content_block: block }
        : null
    }
    case 'content_block_delta': {
      const delta = readDelta(value.delta)
      return isIndex(value.index) && delta
        ? { type: 'content_block_delta', index: value.index as number, delta }
        : null
    }
    case 'content_block_stop':
      if (!isIndex(value.index)) {
        return null
      }
      break
    case 'message_delta':
      if (
        !isRecord(value.delta) ||
        !['end_turn', 'max_tokens', 'tool_use', 'refusal', 'pause_turn', 'stop_sequence'].includes(
          value.delta.stop_reason as string
        )
      ) {
        return null
      }
      return {
        ...value,
        delta: {
          ...value.delta,
          title: isOptionalString(value.delta.title) ? value.delta.title : undefined,
        },
        usage: readUsagePatch(value.usage),
      } as MessageStreamEvent
    case 'message_stop':
      break
    default:
      return null
  }
  return value as MessageStreamEvent
}
