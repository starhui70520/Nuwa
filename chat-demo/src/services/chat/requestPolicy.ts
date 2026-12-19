/**
 * @fileoverview 模型请求策略常量、扩展工具开关裁剪与历史多模态图片容错降级策略。
 *
 * 模块职责：
 * - 定义默认聊天模型（`deepseek-flash`）、主动切换 1M 长上下文通道的 Token 阈值（`31,000`）及服务端工具声明策略（`serverTools`）；
 * - 识别服务端针对 32K 输入超限、单次请求图片数超限（`Too many images`）及特定历史图片损坏/不支持的 400/413/422 拒绝错误；
 * - 提供不改动本地会话数据的请求级历史图片裁剪函数（`limitRequestImages` / `stripRejectedImages`）。
 *
 * 调用链与依赖：
 * - 上游：`./streamReply.ts`、`./store.ts`、`./requestFiles.js`；
 * - 下游：`../api/client.js`（`ApiError`）、`../api/types.js`、`./types.js`。
 *
 * 核心约束：
 * - 仅对明确的 HTTP 400/413/422 输入格式或长度拒绝做自动裁剪重放，绝不对 429 限流、5xx 故障或网络超时静默重发（计费安全）；
 * - 裁剪或剥离历史图片后若该历史用户轮次内容块为空，必须回退填充 `[{ type: 'text', text: '[图片]' }]` 占位块，避免产生空消息或丢失紧随其后的助手回答。
 */
import { ApiError } from '../api/client.js'
import type { ChatModel, CreateMessageRequest, MessageParam } from '../api/types.js'
import type { FileAttachment } from './types.js'

/** deepseek-flash 同时支持深度思考与图片输入 */
export const MODEL: ChatModel = 'deepseek-flash'
/** 预估上下文达到该 Token 阈值且未开搜索/无链接时，直接省去扩展工具与标题字段走 1M 通道，避免冷启首轮白撞 32K 400 */
export const PROACTIVE_1M_CONTEXT_TOKENS = 31_000

/**
 * 扩展工具会触发服务端 32K 输入上限；仅在需要时声明：
 * - 开启智能搜索时声明搜索 + 读链接；
 * - 未开搜索但未走 1M 降级时，仅在消息或上下文中出现网址（或非文档普通对话）时声明读链接。
 */
export const serverTools = (
  search: boolean,
  allowExtended: boolean
): CreateMessageRequest['tools'] => {
  if (!allowExtended) {
    return []
  }
  const tools: CreateMessageRequest['tools'] = [
    { type: 'deepseek_read_url', name: 'deepseek_read_url' },
  ]
  if (search) {
    tools.push({ type: 'deepseek_web_search', name: 'deepseek_web_search' })
  }
  return tools
}

// 仅针对明确的请求格式或长度错误调整消息。限流、超时、服务故障都不能静默重放。
const isInputRejection = (error: unknown): error is ApiError =>
  error instanceof ApiError &&
  error.kind === 'http' &&
  (error.status === 400 || error.status === 413 || error.status === 422)

/** 判断服务端错误是否为 DeepSeek 扩展模式下的 32,768 Token 输入上限拒绝。 */
export const is32kInputLimitError = (error: unknown): boolean =>
  isInputRejection(error) && /user input too long.*exceeds max 32768 tokens/i.test(error.message)

// 只在本次生成中记录被拒绝的历史块。位置区分重复引用，文件 ID 防止重传后误伤新引用。
/** 单次生成请求中允许连续跳过损坏历史图片的最大重试上限，防止异常网关导致死循环重放。 */
export const MAX_SKIPPED_BAD_IMAGES = 60
/** 生成损坏历史图片在原始请求消息序列中的唯一定位键（`messageIndex:blockIndex:fileId`）。 */
export const historyImageKey = (message: number, block: number, id: string) =>
  [message, block, id].join(':')

/** 标准 Anthropic 内联 Base64 图片在拒绝集合中的稳定标识（按媒体类型归类，位置由 `historyImageKey` 区分）。 */
export const inlineHistoryImageId = (mediaType: string) => `inline:${mediaType || 'image'}`

/** 从服务端 400/413/422 错误报文中提取唯一损坏或不支持的图片块位置（`messages.{i}.content.{j}`）。 */
export const parseUnsupportedImageError = (
  error: unknown
): { messageIndex: number; blockIndex: number } | null => {
  if (!isInputRejection(error)) {
    return null
  }
  if ((error.message.match(/\bmessages\.\d+\.content\.\d+\b/gi) ?? []).length !== 1) {
    return null
  }
  const match =
    /\bmessages\.(\d+)\.content\.(\d+):.*(?:unsupported image|invalid image|image is too large|too large to process)/i.exec(
      error.message
    )
  if (!match) {
    return null
  }
  return {
    messageIndex: Number.parseInt(match[1], 10),
    blockIndex: Number.parseInt(match[2], 10),
  }
}

/** 服务端单次请求允许携带的最大图片数；超出时仅在请求中裁剪最早的历史图片，本地记录完整保留。 */
export const MAX_REQUEST_IMAGES = 600

/** 只有收紧上限确实能裁掉已投递的历史图片时才重试。OpenAI 的 file 块也可能是文档。 */
export const countRequestImages = (messages: MessageParam[], files: FileAttachment[]) => {
  const images = new Set(files.filter((file) => file.isImage).map((file) => file.serverId))
  let total = 0
  for (const message of messages) {
    if (message.role !== 'user' || !Array.isArray(message.content)) {
      continue
    }
    for (const block of message.content) {
      if (
        block.type === 'image' ||
        block.type === 'image_url' ||
        (block.type === 'inline_data' && /^image\//i.test(block.mime_type)) ||
        (block.type === 'file' && images.has(block.file_id))
      ) {
        total++
      }
    }
  }
  return total
}

/** 从服务端错误报文中解析显式声明的单次请求最大允许图片张数（`Too many images: max N images`）。 */
export const parseTooManyImagesLimit = (error: unknown): number | null => {
  if (!isInputRejection(error)) {
    return null
  }
  const match = /Too many images:\s*max\s+(\d+)\s+images/i.exec(error.message)
  if (!match) {
    return null
  }
  const parsed = Number.parseInt(match[1], 10)
  return Number.isFinite(parsed) && parsed > 0 ? parsed : null
}

/** 从最新消息往前保留最多 maxImages 张图片，超出的更早历史图片在请求中省略（不改动本地数据）。 */
export const limitRequestImages = (
  messages: MessageParam[],
  maxImages = MAX_REQUEST_IMAGES
): MessageParam[] => {
  let remaining = Math.max(0, maxImages)
  const current = messages.findLast((message) => message.role === 'user')
  let changed = false
  const result = new Array<MessageParam>(messages.length)
  for (let i = messages.length - 1; i >= 0; i--) {
    const message = messages[i]
    if (message.role !== 'user' || typeof message.content === 'string') {
      result[i] = message
      continue
    }
    const kept: typeof message.content = []
    let droppedInMessage = false
    for (let j = message.content.length - 1; j >= 0; j--) {
      const block = message.content[j]
      if (block.type === 'image') {
          if (remaining > 0 || message === current) {
            remaining = Math.max(0, remaining - 1)
          kept.push(block)
        } else {
          droppedInMessage = true
          changed = true
        }
      } else {
        kept.push(block)
      }
    }
    if (!droppedInMessage) {
      result[i] = message
    } else {
      kept.reverse()
      result[i] = {
        ...message,
        content: kept.length > 0 ? kept : [{ type: 'text', text: '[图片]' }],
      }
    }
  }
  return changed ? result : messages
}

/** 在请求副本中剥离已被服务端标记拒绝的历史图片块（不影响当前轮图片与本地持久化记录）。 */
export const stripRejectedImages = (
  messages: MessageParam[],
  rejectedBlocks: ReadonlySet<string>,
  original: MessageParam[] = messages
): MessageParam[] => {
  if (rejectedBlocks.size === 0) {
    return messages
  }
  const current = messages.findLast((message) => message.role === 'user')
  return messages.map((message, messageIndex) => {
    if (message === current || message.role !== 'user' || typeof message.content === 'string') {
      return message
    }
    const source = original[messageIndex]
    if (source?.role !== 'user' || !Array.isArray(source.content)) {
      return message
    }
    const originalBlocks = source.content
    const filtered = message.content.filter((block, blockIndex) => {
      if (block.type !== 'image') {
        return true
      }
      const index = source === message ? blockIndex : originalBlocks.indexOf(block)
      if (index < 0) {
        return true
      }
      if (block.source.type === 'file') {
        return !rejectedBlocks.has(historyImageKey(messageIndex, index, block.source.file_id))
      }
      if (block.source.type === 'base64') {
        return !rejectedBlocks.has(
          historyImageKey(messageIndex, index, inlineHistoryImageId(block.source.media_type))
        )
      }
      return true
    })
    if (filtered.length === message.content.length) {
      return message
    }
    return {
      ...message,
      content: filtered.length > 0 ? filtered : [{ type: 'text', text: '[图片]' }],
    }
  })
}
