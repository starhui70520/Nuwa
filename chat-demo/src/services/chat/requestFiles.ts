import { ApiError } from '../api/client.js'
import { extractFileIds, getFileErrorCode } from '../api/errors.js'
import { getActiveFileProviderScope, isServerIdUsableForCurrentScope } from '../api/openaiFiles.js'
import type { MessageParam } from '../api/types.js'
import type { FileAttachment } from './types.js'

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

export const assertFileScope = (scope: string) => {
  if (getActiveFileProviderScope() !== scope) {
    throw new ApiError('protocol', { key: 'attachmentScopeChanged' })
  }
}

type UserContent = Extract<MessageParam, { role: 'user' }>['content']
const serverId = (block: Exclude<UserContent, string>[number]) => {
  switch (block.type) {
    case 'file':
      return block.file_id
    case 'image':
    case 'document':
      return block.source.file_id
    default:
      return null
  }
}

/** 只从最终组装的消息找引用，不扫描会话树、停用分支和未携带的原件。 */
export const sentFileIds = (messages: MessageParam[]) => {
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

export const invalidatedFileIds = (messages: MessageParam[], error: unknown) => {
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

/** 只接受确切的消息与内容块下标。提醒偏移存在多种解释时不得推断历史坏图。 */
export const resolveBadHistoryImageIds = (
  messages: MessageParam[],
  messageIndex: number,
  blockIndex: number
): { ids: string[]; isCurrentTurn: boolean } => {
  const current = messages.findLast((message) => message.role === 'user')
  const direct = messages[messageIndex]
  const withoutReminder = messages.filter((message) => message.role !== 'latest_reminder')[
    messageIndex
  ]
  if (current && (direct === current || withoutReminder === current)) {
    return { ids: [], isCurrentTurn: true }
  }
  if (
    direct?.role !== 'user' ||
    !Array.isArray(direct.content) ||
    (withoutReminder !== direct && withoutReminder?.role === 'user')
  ) {
    return { ids: [], isCurrentTurn: false }
  }
  const block = direct.content[blockIndex]
  if (block?.type !== 'image') {
    return { ids: [], isCurrentTurn: false }
  }
  const id = block.source.file_id
  if (current && sentFileIds([current]).has(id)) {
    return { ids: [], isCurrentTurn: true }
  }
  return { ids: [id], isCurrentTurn: false }
}

export const countMediaBlocks = (messages: MessageParam[]): number => {
  let total = 0
  for (const item of messages) {
    if (item.role === 'user' && Array.isArray(item.content)) {
      total += item.content.filter((block) => block.type !== 'text').length
    }
  }
  return total
}
