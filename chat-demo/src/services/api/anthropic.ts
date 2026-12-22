/**
 * 模块职责：Anthropic 三态路由（官方直连 `official`、DeepSeek 扩展网关 `deepseek_ext`、标准第三方代理 `standard_proxy`）识别、鉴权头构造与请求体白名单净化。
 * 调用链与依赖：上游被 `api/client.ts`、`api/balance.ts`、`api/speech.ts`、`chat/drafts.ts`、`chat/attachmentDelivery.ts`、`chat/streamReply.ts` 调用；下游依赖 `api/reminders.ts` 将 `latest_reminder` 合并进用户消息。
 * 核心约束：
 * - 仅纯净官方源（`https://api.anthropic.com`、`/v1` 或 `/v1/messages`，首尾空白自动裁剪，无账号密码/查询串/hash）才判定为 `isOfficialAnthropic` 并附加 `anthropic-dangerous-direct-browser-access: true`；第三方代理严禁发送浏览器直连危险头；
 * - `standard_proxy` 保持标准 `/v1/messages` 路径（不注入 `/anthropic`），携带 `x-api-key` + `anthropic-version: 2023-06-01` 并执行 `buildAnthropicBody` 净化与 Base64 内联图片转换；
 * - `buildAnthropicBody` 默认 `max_tokens: 8192`，先在 `withInlineReminders` 之前追加续写引导 `user` 消息以保证 `latest_reminder` 挂载位置正确，并在思考中途停止或缺少有效 `signature` 时安全保留部分正文或将无签名思考降级为文本续写前缀，避免整轮丢失重头生成。
 */
import { withInlineReminders } from './reminders.js'
import type {
  AssistantBlockParam,
  CreateMessageRequest,
  FileBlockParam,
  InlineDataBlockParam,
  InlineImageBlockParam,
  MessageParam,
  OpenAIFileBlockParam,
  TextBlockParam,
  ThinkingBlock,
} from './types.js'

/** Anthropic 官方 Messages API 默认 v1 基础路径。 */
export const ANTHROPIC_API_BASE = 'https://api.anthropic.com/v1'

/** Anthropic 协议路由三态：官方直连、DeepSeek 扩展网关、第三方标准 Anthropic 代理。 */
export type AnthropicRoutingMode = 'official' | 'deepseek_ext' | 'standard_proxy'

const CONTINUATION_PROMPT = '请从上一条回答的中断处继续，只输出后续内容。'

/** 只有官方直连地址启用浏览器直连头、版本与原生路径；自动裁剪首尾空白并兼容粘贴完整 `/v1/messages` 端点。 */
export const isOfficialAnthropic = (raw: string): boolean => {
  const trimmed = raw.trim()
  if (!trimmed) {
    return false
  }
  try {
    const url = new URL(trimmed)
    return (
      url.origin === 'https://api.anthropic.com' &&
      !url.username &&
      !url.password &&
      !url.search &&
      !url.hash &&
      /^\/(?:v1(?:\/messages)?\/?)?$/i.test(url.pathname)
    )
  } catch {
    return false
  }
}

/**
 * 判定 Anthropic 协议的三态路由模式：
 * - `official`：`api.anthropic.com` 官方直连；
 * - `deepseek_ext`：DeepSeek 账号 / RankAI 免费额度、`*.deepseek.com`、`*.rankchord.com`，或显式以 `/anthropic`、`/anthropic/v1` 结尾的网关；
 * - `standard_proxy`：其余自定义第三方标准 Anthropic 代理（走 `/v1/messages`，不注入 `/anthropic`）。
 */
export const resolveAnthropicRoutingMode = (
  rawBaseUrl: string,
  authMode?: 'deepseek-account' | 'api-key' | 'rankai-free' | 'signed-out'
): AnthropicRoutingMode => {
  // 已登出没有渠道身份，不能据此判成 DeepSeek 扩展网关，改由地址本身决定。
  if (authMode === 'deepseek-account' || authMode === 'rankai-free') {
    return 'deepseek_ext'
  }
  const trimmed = rawBaseUrl.trim()
  if (!trimmed) {
    return 'deepseek_ext'
  }
  if (isOfficialAnthropic(trimmed)) {
    return 'official'
  }
  try {
    const url = new URL(trimmed)
    const host = url.hostname.toLowerCase()
    const path = url.pathname.replace(/\/+$/, '')
    if (
      host === 'deepseek.com' ||
      host.endsWith('.deepseek.com') ||
      host === 'rankchord.com' ||
      host.endsWith('.rankchord.com') ||
      /\/anthropic(?:\/v1(?:\/(?:messages|files|models))?)?$/i.test(path)
    ) {
      return 'deepseek_ext'
    }
  } catch {
    return 'standard_proxy'
  }
  return 'standard_proxy'
}

/** 规范化标准第三方 Anthropic 代理的 v1 基础路径（剥离末尾 `/messages` 等资源名，缺版本段时补 `/v1`，保留查询参数，绝不注入 `/anthropic`）。 */
export const resolveStandardAnthropicBaseUrl = (rawBaseUrl: string): string => {
  const trimmed = rawBaseUrl.trim()
  try {
    const url = new URL(trimmed)
    const cleanPath = url.pathname
      .replace(/\/+$/, '')
      .replace(/\/(?:messages|models|files)$/i, '')
      .replace(/\/+$/, '')
    url.pathname = /\/v\d+(?:alpha|beta)?$/i.test(cleanPath) ? cleanPath : `${cleanPath}/v1`
    return url.toString()
  } catch {
    const withoutEndpoint = trimmed.replace(/\/+$/, '').replace(/\/(?:messages|models|files)$/i, '')
    return `${withoutEndpoint}/v1`
  }
}

/** 生成标准 Anthropic 兼容代理所需的鉴权头与协议版本头（不含浏览器直连危险头）。 */
export const standardAnthropicHeaders = (secret: string) => ({
  'x-api-key': secret,
  'anthropic-version': '2023-06-01',
})

/** 生成直连 Anthropic 官方 API 所需的鉴权头、协议版本头与浏览器直连许可头。 */
export const officialAnthropicHeaders = (secret: string) => ({
  ...standardAnthropicHeaders(secret),
  'anthropic-dangerous-direct-browser-access': 'true',
})

type UserContent = TextBlockParam | FileBlockParam
type AssistantContent = TextBlockParam | ThinkingBlock
type Turn =
  | { role: 'user'; content: UserContent[] }
  | { role: 'assistant'; content: AssistantContent[] }

type RawUserPart =
  | FileBlockParam
  | InlineImageBlockParam
  | InlineDataBlockParam
  | OpenAIFileBlockParam
  | TextBlockParam

const toAnthropicUserPart = (part: RawUserPart): UserContent | null => {
  if (part.type === 'document' || part.type === 'image') {
    return part
  }
  if (part.type === 'text') {
    return part.text.trim() ? part : null
  }
  if (part.type === 'image_url') {
    const match = /^data:([^;,]+);base64,([\s\S]+)$/i.exec(part.image_url.url.trim())
    if (!match) {
      return null
    }
    const mediaType = match[1].trim().toLowerCase()
    const data = match[2].replace(/\s+/g, '')
    if (!data) {
      return null
    }
    return {
      type: mediaType === 'application/pdf' ? 'document' : 'image',
      source: { type: 'base64', media_type: mediaType, data },
    }
  }
  if (part.type === 'inline_data') {
    const mediaType = part.mime_type.trim().toLowerCase()
    const data = part.data.replace(/\s+/g, '')
    if (!data || (!mediaType.startsWith('image/') && mediaType !== 'application/pdf')) {
      return null
    }
    return {
      type: mediaType === 'application/pdf' ? 'document' : 'image',
      source: { type: 'base64', media_type: mediaType, data },
    }
  }
  return null
}

const toAnthropicAssistantContent = (
  parts: AssistantBlockParam[],
  thinkingEnabled: boolean
): AssistantContent[] => {
  const textParts = parts.filter(
    (part): part is TextBlockParam => part.type === 'text' && Boolean(part.text.trim())
  )
  const thinkingParts = parts.filter(
    (part): part is ThinkingBlock => part.type === 'thinking' && Boolean(part.thinking.trim())
  )
  if (
    thinkingEnabled &&
    thinkingParts.length > 0 &&
    thinkingParts.every((part) => Boolean(part.signature?.trim()))
  ) {
    return [
      ...thinkingParts.map(({ type, thinking, signature }) => ({ type, thinking, signature })),
      ...textParts,
    ]
  }
  if (textParts.length > 0) {
    return textParts
  }
  if (thinkingParts.length > 0) {
    const combined = thinkingParts.map((part) => part.thinking.trim()).join('\n\n')
    return [{ type: 'text', text: `<thinking>\n${combined}\n</thinking>` }]
  }
  return []
}

/** 消息白名单避免向官方或标准 Anthropic 端点回放网关私有工具、无签名思考、标题任务或兼容角色。 */
export const buildAnthropicBody = (body: CreateMessageRequest) => {
  const thinkingEnabled = body.thinking.type === 'enabled'
  const lastNonReminder = body.messages.findLast((item) => item.role !== 'latest_reminder')
  const needsContinuation =
    lastNonReminder?.role === 'assistant' &&
    toAnthropicAssistantContent(lastNonReminder.content, thinkingEnabled).length > 0
  const sourceMessages: MessageParam[] = needsContinuation
    ? [
        ...body.messages,
        { role: 'user', content: [{ type: 'text', text: CONTINUATION_PROMPT }] },
      ]
    : body.messages

  const messages: Turn[] = []
  const appendUser = (content: UserContent[]) => {
    if (!content.length) {
      return
    }
    const previous = messages.at(-1)
    if (previous?.role === 'user') {
      previous.content.push(...content)
    } else {
      messages.push({ role: 'user', content: [...content] })
    }
  }
  const appendAssistant = (content: AssistantContent[]) => {
    if (!content.length) {
      return
    }
    const previous = messages.at(-1)
    if (previous?.role === 'assistant') {
      previous.content.push(...content)
    } else {
      messages.push({ role: 'assistant', content: [...content] })
    }
  }

  for (const message of withInlineReminders(sourceMessages)) {
    if (message.role === 'assistant') {
      appendAssistant(toAnthropicAssistantContent(message.content, thinkingEnabled))
    } else if (message.role === 'user') {
      if (typeof message.content === 'string') {
        if (message.content.trim()) {
          appendUser([{ type: 'text', text: message.content }])
        }
      } else {
        const parts: UserContent[] = []
        for (const rawPart of message.content) {
          const converted = toAnthropicUserPart(rawPart)
          if (converted) {
            parts.push(converted)
          }
        }
        appendUser(parts)
      }
    }
  }
  if (messages.at(-1)?.role === 'assistant') {
    appendUser([{ type: 'text', text: CONTINUATION_PROMPT }])
  }
  const search = body.tools?.some((tool) => tool.type === 'deepseek_web_search')
  const budgetTokens = 1024
  const configuredMax =
    typeof body.max_tokens === 'number' && Number.isFinite(body.max_tokens)
      ? Math.min(131_072, Math.max(256, Math.floor(body.max_tokens)))
      : 8192
  const maxTokens = thinkingEnabled ? Math.max(configuredMax, budgetTokens + 1024) : configuredMax
  return {
    model: body.model,
    ...(body.system.trim() ? { system: body.system } : {}),
    messages,
    stream: true,
    max_tokens: maxTokens,
    ...(thinkingEnabled ? { thinking: { type: 'enabled', budget_tokens: budgetTokens } } : {}),
    ...(search ? { tools: [{ type: 'web_search_20250305', name: 'web_search' }] } : {}),
  }
}

/** Anthropic 协议层实际序列化的消息数组联合类型（兼容网关原始消息或标准白名单净化后的消息）。 */
export type AnthropicWireMessages =
  | CreateMessageRequest['messages']
  | ReturnType<typeof buildAnthropicBody>['messages']
