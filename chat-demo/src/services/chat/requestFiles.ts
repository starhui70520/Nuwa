/**
 * @fileoverview 请求消息附件引用校验、渠道作用域守卫与失效/损坏历史附件定位工具。
 *
 * 模块职责：
 * - 定义附件在本地读取、预算限制或协议内联阶段无法投递的专用错误 `AttachmentDeliveryError`；
 * - 校验异步上传前后活跃文件渠道作用域（`assertFileScope`）与当前轮附件块完整性（`assertCurrentFileBlocks`）；
 * - 从最终待发 Wire 消息中提取实际携带的 `file_id` 集合（`sentFileIds`），结合服务端报错提取失效 `file_id`（`invalidatedFileIds`）或通过对象引用精准反查损坏的历史图片块（`resolveBadHistoryImageIds`）。
 *
 * 调用链与依赖：
 * - 上游：`./streamReply.ts`、`./providerMessages.ts`、`./attachmentDelivery.ts`；
 * - 下游：`../api/client.js`、`../api/errors.js`、`../api/openaiFiles.js`、`./requestPolicy.js`。
 *
 * 核心约束：
 * - 仅扫描最终组装进发包消息体内的附件块，绝不遍历整棵会话分支树或已折叠未携带的附件，杜绝无关失效文件引发连锁重传；
 * - `resolveBadHistoryImageIds` 通过 `message.content.indexOf(block)` 引用相等性反查裁剪前位置，严禁按 `latest_reminder` 偏移量硬猜下标。
 */
import { ApiError, type ChatWireRequest } from '../api/client.js'
import type { AnthropicWireMessages } from '../api/anthropic.js'
import { extractFileIds, getFileErrorCode } from '../api/errors.js'
import { getActiveFileProviderScope, isServerIdUsableForCurrentScope } from '../api/openaiFiles.js'
import type { MessageParam } from '../api/types.js'
import type { FileAttachment } from './types.js'
import { historyImageKey, inlineHistoryImageId } from './requestPolicy.js'

/** 当前轮附件因本地缺原件、图片损坏、超出数量/字节预算或渠道不支持内联而无法投递时抛出的协议级错误。 */
export class AttachmentDeliveryError extends ApiError {
  constructor(file: FileAttachment, reason: 'missing' | 'image' | 'limit' | 'unsupported') {
    const key = {
      missing: 'attachmentOriginalMissing',
      image: 'attachmentImageUnavailable',
      limit: 'attachmentBudgetExceeded',
      unsupported: 'attachmentCannotInline',
    } as const
    super('protocol', { key: key[reason], params: { name: file.name } })
  }
}

/** 断言当前活跃文件渠道作用域仍与本次请求启动时的 `scope` 一致；若用户中途切换了账号或网关则立即中断。 */
export const assertFileScope = (scope: string) => {
  if (getActiveFileProviderScope() !== scope) {
    throw new ApiError('protocol', { key: 'attachmentScopeChanged' })
  }
}

/** 支持携带 `file_id` 引用块的非 Gemini 协议（Anthropic / OpenAI）Wire 消息列表类型。 */
export type FileMessages = Exclude<ChatWireRequest, { protocol: 'gemini' }>['body']['messages']
type UserContent = Extract<MessageParam, { role: 'user' }>['content']
const serverId = (
  block: Exclude<UserContent, string>[number] | { type: 'file'; file: { file_id: string } }
) => {
  switch (block.type) {
    case 'file':
      return 'file' in block ? block.file.file_id : block.file_id
    case 'image':
    case 'document':
      return block.source.type === 'file' ? block.source.file_id : null
    default:
      return null
  }
}

/** 只从最终组装的消息找引用，不扫描会话树、停用分支和未携带的原件。 */
export const sentFileIds = (messages: FileMessages) => {
  const ids = new Set<string>()
  for (const item of messages) {
    if (item.role !== 'user' || typeof item.content === 'string') {
      continue
    }
    for (const block of item.content) {
      const id = serverId(block)
      if (id) {
        ids.add(id)
      }
    }
  }
  return ids
}

/** 根据服务端返回的文件错误报文定位本次实际发包中已失效的 `file_id` 集合；报文未指明具体 ID 时回退为全部已发送 ID。 */
export const invalidatedFileIds = (messages: FileMessages, error: unknown) => {
  if (!(error instanceof ApiError) || !getFileErrorCode(error)) {
    return new Set<string>()
  }
  const sent = sentFileIds(messages)
  const named = extractFileIds(error.message)
  return named.length ? new Set(named.filter((id) => sent.has(id))) : sent
}

/** Anthropic 文件只能按引用投递。逐一消费末轮实际块，避免同 ID 的两个附件共用一次确认。 */
export const assertCurrentFileBlocks = (messages: MessageParam[], files: FileAttachment[]) => {
  const current = messages.findLast((message) => message.role === 'user')
  const blocks = Array.isArray(current?.content) ? current.content : []
  const ids = blocks.map(serverId)
  for (const file of files) {
    const index = ids.indexOf(file.serverId)
    if (
      index < 0 ||
      !isServerIdUsableForCurrentScope(file.serverId, file.serverIdScope, file.expiresAt)
    ) {
      throw new AttachmentDeliveryError(file, 'missing')
    }
    ids.splice(index, 1)
  }
}

/** 按最终发包位置读取块，再通过同一块的对象引用定位裁剪前的历史。绝不猜测提醒偏移。 */
export const resolveBadHistoryImageIds = (
  messages: MessageParam[],
  messageIndex: number,
  blockIndex: number,
  outgoing: AnthropicWireMessages = messages
): { ids: string[]; isCurrentTurn: boolean; key?: string } => {
  const current = messages.findLast((message) => message.role === 'user')
  const direct = outgoing[messageIndex]
  const block =
    direct?.role === 'user' && Array.isArray(direct.content)
      ? direct.content[blockIndex]
      : undefined
  if (block?.type !== 'image') {
    return { ids: [], isCurrentTurn: false }
  }
  if (block.source.type === 'file') {
    const id = block.source.file_id
    if (current && sentFileIds([current]).has(id)) {
      return { ids: [], isCurrentTurn: true }
    }
    for (const [index, message] of messages.entries()) {
      if (message === current || message.role !== 'user' || !Array.isArray(message.content)) {
        continue
      }
      const position = message.content.indexOf(block)
      if (position !== -1) {
        return { ids: [id], key: historyImageKey(index, position, id), isCurrentTurn: false }
      }
    }
    return { ids: [], isCurrentTurn: false }
  }
  if (block.source.type === 'base64') {
    const inlineSource = block.source
    // 标准第三方 Anthropic 代理把历史/当前图片以内联 Base64 发送；先按对象引用定位原始块。
    const id = inlineHistoryImageId(inlineSource.media_type)
    if (current && Array.isArray(current.content) && current.content.indexOf(block) !== -1) {
      return { ids: [id], isCurrentTurn: true }
    }
    for (const [index, message] of messages.entries()) {
      if (message === current || message.role !== 'user' || !Array.isArray(message.content)) {
        continue
      }
      const position = message.content.indexOf(block)
      if (position !== -1) {
        return { ids: [id], key: historyImageKey(index, position, id), isCurrentTurn: false }
      }
    }
    // 协议净化层若复制了内容块，则按与原始消息完全一致的媒体类型与数据回退定位。
    const sameInlineImage = (candidate: unknown) =>
      typeof candidate === 'object' &&
      candidate !== null &&
      (candidate as { type?: string }).type === 'image' &&
      (candidate as { source?: { type?: string; media_type?: string; data?: string } }).source
        ?.type === 'base64' &&
      (candidate as { source: { media_type?: string; data?: string } }).source.media_type ===
        inlineSource.media_type &&
      (candidate as { source: { data?: string } }).source.data === inlineSource.data
    if (current && Array.isArray(current.content) && current.content.some(sameInlineImage)) {
      return { ids: [id], isCurrentTurn: true }
    }
    for (const [index, message] of messages.entries()) {
      if (message === current || message.role !== 'user' || !Array.isArray(message.content)) {
        continue
      }
      const position = message.content.findIndex(sameInlineImage)
      if (position !== -1) {
        return { ids: [id], key: historyImageKey(index, position, id), isCurrentTurn: false }
      }
    }
  }
  return { ids: [], isCurrentTurn: false }
}

/** 统计消息序列中所有用户轮次携带的非文本多模态内容块（图片、文档、`file_id`、`inline_data`）总数。 */
export const countMediaBlocks = (messages: MessageParam[]): number => {
  let total = 0
  for (const item of messages) {
    if (item.role === 'user' && Array.isArray(item.content)) {
      total += item.content.filter((block) => block.type !== 'text').length
    }
  }
  return total
}
