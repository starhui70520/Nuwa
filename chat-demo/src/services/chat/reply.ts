import { isServerIdUsableForCurrentScope } from '../api/openaiFiles.js'
import type {
  AssistantBlockParam,
  FileBlockParam,
  MessageParam,
  MessageStreamEvent,
  OpenAITextAnnotation,
  OutputBlockStart,
  TextBlockParam,
  TextCitation,
} from '../api/types.js'
import type {
  AssistantMessage,
  FileAttachment,
  Message,
  ReplyBlock,
  ReplyStatus,
  UserMessage,
} from './types.js'

/**
 * 文件按 Files API 的 file_id（附件的 serverId）引用：图片用 image 块，其余用 document 块。
 * 仅携带归属当前渠道且有效的 serverId；发送前 streamReply 会先补齐，仍不可用的（跨渠道残留或本地缺原件）跳过，
 * 避免把其他渠道的 file-rk-... 误发给 DeepSeek 触发 422 invalid file_id。
 */
const toFileBlocks = (files: FileAttachment[]): FileBlockParam[] =>
  files.flatMap(({ serverId, serverIdScope, expiresAt, isImage }) =>
    serverId && isServerIdUsableForCurrentScope(serverId, serverIdScope, expiresAt)
      ? [
          {
            type: isImage ? 'image' : 'document',
            source: { type: 'file', file_id: serverId },
          },
        ]
      : []
  )

const toReplyBlock = (block: OutputBlockStart, now: number): ReplyBlock | null => {
  switch (block.type) {
    case 'text':
      return { type: 'text', text: block.text, citations: block.citations ?? [] }
    case 'thinking':
      return {
        type: 'thinking',
        thinking: block.thinking,
        signature: block.signature,
        startedAt: now,
      }
    case 'server_tool_use':
    case 'web_search_tool_result':
    case 'web_fetch_tool_result':
      return block
    default:
      return null
  }
}

const updateBlock = (
  reply: AssistantMessage,
  index: number,
  update: (block: ReplyBlock) => ReplyBlock
): AssistantMessage => {
  const block = reply.blocks[index]
  if (!block) {
    return reply
  }
  const blocks = [...reply.blocks]
  blocks[index] = update(block)
  return { ...reply, blocks }
}

/**
 * OpenAI 末帧收到带字符偏移量（Unicode code point）的 url_citation 注释时，
 * 把末尾正文文本块按 end_index 拆分为带 citations 的多个 TextBlock，与 Anthropic 引用块模型完全对齐。
 */
const applyOpenAITextAnnotations = (
  blocks: ReplyBlock[],
  annotations: OpenAITextAnnotation[],
  blockIndexes: Map<number, number>
): ReplyBlock[] => {
  if (annotations.length === 0) {
    return blocks
  }
  let answerStart = blocks.length
  while (answerStart > 0 && blocks[answerStart - 1]?.type === 'text') {
    answerStart -= 1
  }
  if (answerStart >= blocks.length) {
    return blocks
  }
  const trailingText = blocks
    .slice(answerStart)
    .map((block) => (block.type === 'text' ? block.text : ''))
    .join('')
  if (!trailingText) {
    return blocks
  }
  const hasExplicitOffsets = annotations.some(
    (ann) => typeof ann.end_index === 'number' && Number.isFinite(ann.end_index)
  )
  // 若注释未带偏移量且正文里已有内联 [1] [2] 标号，则留给 view.ts 按来源序号精准原地转成小角标，避免全堆到文末。
  if (!hasExplicitOffsets && /\[\d{1,3}\]/.test(trailingText)) {
    return blocks
  }
  const codePoints = Array.from(trailingText)
  const totalLen = codePoints.length

  // 按 end_index 分组（无 end_index 的挂到正文末尾）
  const grouped = new Map<number, TextCitation[]>()
  for (const ann of annotations) {
    const url = ann.url.trim()
    if (!url) {
      continue
    }
    const rawEnd = typeof ann.end_index === 'number' && Number.isFinite(ann.end_index) ? ann.end_index : totalLen
    const end = Math.max(1, Math.min(totalLen, Math.floor(rawEnd)))
    const list = grouped.get(end) ?? []
    if (!list.some((item) => item.url === url)) {
      list.push({
        type: 'web_search_result_location',
        url,
        title: ann.title,
        cited_text: '',
        encrypted_index: '',
      })
    }
    grouped.set(end, list)
  }
  if (grouped.size === 0) {
    return blocks
  }

  const cutPoints = Array.from(grouped.keys()).sort((a, b) => a - b)
  const segmented: ReplyBlock[] = []
  let cursor = 0
  for (const end of cutPoints) {
    const segment = codePoints.slice(cursor, end).join('')
    segmented.push({
      type: 'text',
      text: segment,
      citations: grouped.get(end) ?? [],
    })
    cursor = end
  }
  if (cursor < totalLen) {
    segmented.push({
      type: 'text',
      text: codePoints.slice(cursor).join(''),
      citations: [],
    })
  }
  // 重写末尾文本块后，清掉指向旧末尾文本块的临时流索引
  for (const [streamIdx, localIdx] of blockIndexes) {
    if (localIdx >= answerStart) {
      blockIndexes.delete(streamIdx)
    }
  }
  return [...blocks.slice(0, answerStart), ...segmented]
}

/**
 * 把一个流式事件合并进回复：只追加可识别的内容块，用本次请求的临时索引映射处理增量。
 * 跳过的块不占位；续写直接追加到已有内容之后，message_delta 更新结束原因与累计用量。
 */
export const applyEvent = (
  reply: AssistantMessage,
  event: MessageStreamEvent,
  now: number,
  blockIndexes: Map<number, number>
): AssistantMessage => {
  const next: AssistantMessage =
    reply.status === 'streaming' ? reply : { ...reply, status: 'streaming' }
  switch (event.type) {
    case 'message_start':
      return { ...next, usage: event.message.usage ?? next.usage }
    case 'content_block_start': {
      blockIndexes.delete(event.index)
      const block = toReplyBlock(event.content_block, now)
      if (!block) {
        // 客户端工具内容不保存；未完成的工具往返也不能作为续写前缀。
        return event.content_block.type === 'tool_use' ? { ...next, prefix: false } : next
      }
      blockIndexes.set(event.index, next.blocks.length)
      return { ...next, blocks: [...next.blocks, block] }
    }
    case 'content_block_delta': {
      const index = blockIndexes.get(event.index)
      if (index === undefined) {
        return next
      }
      const { delta } = event
      return updateBlock(next, index, (block) => {
        if (block.type === 'text' && delta.type === 'text_delta') {
          return { ...block, text: block.text + delta.text }
        }
        if (block.type === 'thinking' && delta.type === 'thinking_delta') {
          return { ...block, thinking: block.thinking + delta.thinking }
        }
        if (block.type === 'thinking' && delta.type === 'signature_delta') {
          return { ...block, signature: (block.signature ?? '') + delta.signature }
        }
        if (block.type === 'text' && delta.type === 'citations_delta') {
          return { ...block, citations: [...(block.citations ?? []), delta.citation] }
        }
        return block
      })
    }
    case 'content_block_stop': {
      const index = blockIndexes.get(event.index)
      if (index === undefined) {
        return next
      }
      blockIndexes.delete(event.index)
      return updateBlock(next, index, (block) =>
        block.type === 'thinking' && block.startedAt !== undefined && block.endedAt === undefined
          ? { ...block, endedAt: now }
          : block
      )
    }
    case 'openai_tool_blocks': {
      if (event.blocks.length === 0) {
        return next
      }
      // 末帧才到达的 OpenAI 搜索块插到首个正文文本块之前，避免把已流出的正文误判为工具前说明文字。
      const firstTextIndex = next.blocks.findIndex((block) => block.type === 'text')
      if (firstTextIndex === -1) {
        return { ...next, blocks: [...next.blocks, ...event.blocks] }
      }
      const delta = event.blocks.length
      for (const [streamIdx, localIdx] of blockIndexes) {
        if (localIdx >= firstTextIndex) {
          blockIndexes.set(streamIdx, localIdx + delta)
        }
      }
      return {
        ...next,
        blocks: [
          ...next.blocks.slice(0, firstTextIndex),
          ...event.blocks,
          ...next.blocks.slice(firstTextIndex),
        ],
      }
    }
    case 'openai_text_annotations': {
      return {
        ...next,
        blocks: applyOpenAITextAnnotations(next.blocks, event.annotations, blockIndexes),
      }
    }
    case 'message_delta':
      return {
        ...next,
        stopReason: event.delta.stop_reason,
        stopDetails: event.delta.stop_details,
        usage: event.usage ?? next.usage,
      }
    default:
      return next
  }
}

/**
 * 回复结束：未结束的思考块以当前时间收尾。
 * 安全拒绝（stop_reason: refusal）时已下发的思考与正文不能撤回，按协议要求由客户端丢弃，只保留工具块。
 */
export const settleReply = (
  reply: AssistantMessage,
  status: Extract<ReplyStatus, 'done' | 'stopped' | 'error'>,
  now: number,
  error?: AssistantMessage['error']
): AssistantMessage => ({
  ...reply,
  status,
  error,
  blocks: reply.blocks.flatMap((block): ReplyBlock[] => {
    if (reply.stopReason === 'refusal' && (block.type === 'thinking' || block.type === 'text')) {
      return []
    }
    return block.type === 'thinking' && block.startedAt !== undefined && block.endedAt === undefined
      ? [{ ...block, endedAt: now }]
      : [block]
  }),
})

/** 回复里所有文本块拼起来，用于复制与判断是否有回答 */
export const getReplyText = (reply: AssistantMessage) =>
  reply.blocks.map((block) => (block.type === 'text' ? block.text : '')).join('')

/**
 * 只有正常达到输出上限或被停止的回复可续写，报错回复不能续写。
 * 末条限制由调用方判断，拒绝和客户端工具调用不能续写。
 * 本轮含服务端工具调用或结果（含 READ_LINK 和孤立结果块）的回复不能续写。
 * 服务端模板提示不能作为续写前缀。
 */
export const canContinueReply = (reply: AssistantMessage): boolean => {
  if (
    !reply.prefix ||
    reply.stopReason === 'refusal' ||
    reply.stopReason === 'tool_use' ||
    reply.blocks.some(
      (block) =>
        block.type === 'server_tool_use' ||
        block.type === 'web_search_tool_result' ||
        block.type === 'web_fetch_tool_result' ||
        (block.type === 'text' && block.isTemplate)
    )
  ) {
    return false
  }
  return (
    reply.status === 'stopped' ||
    (reply.status === 'done' && reply.stopReason === 'max_tokens')
  )
}

/**
 * 已结束或停止且有回答文本的回复才放进上下文；被安全拒绝的轮次不回传。
 * 服务端模板提示不进入上下文。
 */
export const isUsableReply = (message: Message): message is AssistantMessage =>
  message.role === 'assistant' &&
  (message.status === 'done' || message.status === 'stopped') &&
  message.stopReason !== 'refusal' &&
  !message.blocks.some((block) => block.type === 'text' && block.isTemplate) &&
  getReplyText(message).trim() !== ''

/** 有文件时用内容块数组：先文件后文本，文件按 Files API 的 file_id 引用 */
const toUserParam = ({ content, files }: UserMessage): MessageParam => {
  const blocks = toFileBlocks(files)
  return blocks.length === 0
    ? { role: 'user', content }
    : {
        role: 'user',
        content: [...blocks, ...(content ? [{ type: 'text' as const, text: content }] : [])],
      }
}

/**
 * assistant 的内容块按历史与续写场景转换：
 * - 历史思考及其签名不回传；开启思考时续写只保留本轮非空白思考及其签名；
 * - 文本块去掉 citations（服务端忽略）。相邻文本直接拼接，被思考或工具隔开的文本用空行连接；
 *   省略历史思考后仍保留其前后正文的空行；
 * - 工具调用和结果只保留 kind 为 read_link 的块，其他历史工具块不回传；
 * - 阅读链接结果原样回传，保留 signature：服务端解密后将页面拼回该轮提问末尾；
 */
const toAssistantParam = (
  { blocks }: AssistantMessage,
  prefix = false,
  thinking = false
): Extract<MessageParam, { role: 'assistant' }> => {
  const content: AssistantBlockParam[] = []
  // 成功阅读的网页靠签名恢复正文；缺少有效签名时，调用与结果都不回传。
  const unsignedReadLinks = new Set(
    blocks.flatMap((block) =>
      block.type === 'web_fetch_tool_result' &&
      block.kind === 'read_link' &&
      block.content.type === 'web_fetch_result' &&
      !block.signature?.trim()
        ? [block.tool_use_id]
        : []
    )
  )
  /** 正在拼接的文本块；遇到任何非文本块（含不回传的思考块）就结束 */
  let text: TextBlockParam | null = null
  for (const block of blocks) {
    // 空思考不改变续写位置，也不应把两段正文隔开，导致后端额外插入空行。
    if (prefix && block.type === 'thinking' && !block.thinking.trim()) {
      continue
    }
    if (block.type === 'text') {
      if (text) {
        text.text += block.text
      } else {
        const previous = content.at(-1)
        text = {
          type: 'text',
          text: `${previous?.type === 'text' ? '\n\n' : ''}${block.text}`,
        }
        content.push(text)
      }
      continue
    }
    text = null
    if (prefix && thinking && block.type === 'thinking') {
      // 续写保留本轮思考，历史轮次的思考省略。
      const { type, thinking, signature } = block
      content.push({ type, thinking, signature: signature ?? '' })
    } else if (
      block.type === 'server_tool_use' &&
      block.kind === 'read_link' &&
      !unsignedReadLinks.has(block.id)
    ) {
      const { type, id, name, input, kind } = block
      content.push({ type, id, name, input, kind })
    } else if (
      block.type === 'web_fetch_tool_result' &&
      block.kind === 'read_link' &&
      !unsignedReadLinks.has(block.tool_use_id)
    ) {
      content.push(block)
    }
  }
  return {
    role: 'assistant',
    content: content.filter((block) => block.type !== 'text' || block.text !== ''),
  }
}

/** 历史中会进入请求上下文的轮次：提问后紧跟可用回答的才保留 */
export const getContextRounds = (history: Message[]): [UserMessage, AssistantMessage][] => {
  const rounds: [UserMessage, AssistantMessage][] = []
  for (let i = 0; i + 1 < history.length; i++) {
    const [user, reply] = [history[i], history[i + 1]]
    if (user.role === 'user' && isUsableReply(reply)) {
      rounds.push([user, reply])
      i++
    }
  }
  return rounds
}

export type RequestHistoryItem =
  | { type: 'compaction'; pair: [MessageParam, MessageParam]; carriedFiles?: FileAttachment[] }
  | { type: 'round'; user: UserMessage; reply: AssistantMessage }

/**
 * 把会话转成请求的 messages：只保留「提问 + 有回答的回复」成对的轮次，最后接上本轮提问。
 * 若传入投影后的历史（含剧情记忆压缩块），则按投影序列组装，不改动本地原消息。
 * 失败或没有回答的轮次不进上下文。续写时末尾再带上本轮 assistant。
 */
export const toRequestMessages = (
  history: Message[],
  question: UserMessage,
  prefix?: AssistantMessage,
  thinking = prefix?.thinking ?? false,
  latestReminder?: string,
  projectedHistory?: RequestHistoryItem[]
): MessageParam[] => {
  const messages: MessageParam[] = []
  let previousReminder: string | undefined
  const appendReminder = (reminder: string | undefined) => {
    // 仅在当前分支首次出现或内容变化时插入快照；缺少快照的消息保持原有内容。
    if (reminder && reminder !== previousReminder) {
      messages.push({ role: 'latest_reminder', content: reminder })
      previousReminder = reminder
    }
  }
  const items: RequestHistoryItem[] =
    projectedHistory ??
    getContextRounds(history).map(([user, reply]) => ({ type: 'round', user, reply }))
  for (const item of items) {
    if (item.type === 'compaction') {
      const [userMem, assistantAck] = item.pair
      const carriedBlocks = item.carriedFiles?.length ? toFileBlocks(item.carriedFiles) : []
      if (carriedBlocks.length > 0 && userMem.role === 'user' && typeof userMem.content === 'string') {
        messages.push(
          {
            role: 'user',
            content: [...carriedBlocks, { type: 'text', text: userMem.content }],
          },
          assistantAck
        )
      } else {
        messages.push(userMem, assistantAck)
      }
      continue
    }
    const { user, reply } = item
    // 历史提问没有文字、附件也都没有 serverId 时，提问为空，连同回答一起省略。
    if (!user.content && toFileBlocks(user.files).length === 0) {
      continue
    }
    appendReminder(reply.latestReminder)
    // Append-Only 保缓存：若该历史轮次曾触发过回溯，原样复原其 <recalled_memory> 前缀直至下次压缩折叠
    const recalledPrefix = reply.recalledMemory?.blockText
    const effectiveUser: UserMessage = recalledPrefix
      ? { ...user, content: `${recalledPrefix}\n\n${user.content}` }
      : user
    messages.push(toUserParam(effectiveUser), toAssistantParam(reply))
  }
  appendReminder(latestReminder)
  messages.push(toUserParam(question))
  if (prefix?.prefix) {
    const assistant = toAssistantParam(prefix, true, thinking)
    // 没有非空白正文或有效思考时直接重发原问题，避免服务端拒绝空 Prefill。
    if (
      assistant.content.some(
        (block) =>
          (block.type === 'text' && block.text.trim()) ||
          (block.type === 'thinking' && block.thinking.trim())
      )
    ) {
      messages.push(assistant)
    }
  }
  return messages
}

/** 思考用时（秒），至少 1 秒 */
export const getThinkingSeconds = (startedAt: number, endedAt: number) =>
  Math.max(1, Math.round((endedAt - startedAt) / 1000))
