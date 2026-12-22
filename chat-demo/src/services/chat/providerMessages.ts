/**
 * @fileoverview 多协议（Gemini / OpenAI 兼容网关）模型请求消息序列与多模态附件组装器。
 *
 * 模块职责：
 * - 将本地会话历史、非破坏性剧情记忆压缩投影（`projectContextItems`）、零延迟回溯前缀（`recalledMemory`）、`latest_reminder` 快照与当前提问组装为目标协议的 `MessageParam[]`；
 * - 按最新轮次优先顺序逆向分配图片数量与字节预算（Gemini 内联 Base64 字节上限、OpenAI 内联图片上限与 `file_id` 引用块），对纯文本小附件做自动正文内联降级；
 * - 处理中断回答续写（Gemini 拼入续写引导指令、OpenAI 拼入末尾 assistant 前缀）。
 *
 * 调用链与依赖：
 * - 上游：`./streamReply.ts`（`geminiMode` / `openAIMode` 分支）、`./store.ts`（对外重导出）；
 * - 下游：`../api/gemini.js`、`../api/openaiFiles.js`、`../attachments.js`、`./sessionStore.js`（`loadLocalFileBlob`）、`./compaction.js`、`./reply.js`、`./requestFiles.js`。
 *
 * 核心约束：
 * - 当前轮（`isHistory = false`）附件缺失、超预算或格式无法投递时必须立即抛 `AttachmentDeliveryError` 阻断发包并恢复草稿，绝不静默丢弃用户本轮刚上传的附件；
 * - 历史轮次（`isHistory = true`）附件超预算或缺失原件时允许安全降级跳过，并在整轮无文本无块时回退为 `[附件: 文件名]` 占位符；
 * - 每次异步读取本地 `Blob` 前均调用 `assertNotAborted(signal)`，确保用户点击停止或切换渠道后即时中止重型 Base64 编码。
 */
import {
  inferGeminiMimeType,
  isGeminiNativeBinaryMime,
  MAX_GEMINI_INLINE_FILE_BYTES,
} from '../api/gemini.js'
import {
  canInlineTextFile,
  isServerIdUsableForCurrentScope,
  readInlineTextFile,
} from '../api/openaiFiles.js'
import type {
  AssistantBlockParam,
  FileBlockParam,
  InlineDataBlockParam,
  InlineImageBlockParam,
  MessageParam,
  OpenAIFileBlockParam,
} from '../api/types.js'
import { blobToDataUrl, normalizeImageForUpload } from '../attachments.js'
import { loadLocalFileBlob } from './sessionStore.js'
import { AttachmentDeliveryError } from './requestFiles.js'
import { getReplyText } from './reply.js'
import {
  primeCompactionRuleDocCache,
  projectContextItems,
  toCompactionMessagePair,
} from './compaction.js'
import { compactionDocumentSource } from './compactionAttachments.js'
import {
  type AssistantMessage,
  type CompactionSpan,
  type FileAttachment,
  type Message,
  type UserMessage,
} from './types.js'

/** 单次模型生成请求的输入上下文结构：可见分支历史、本轮提问、可选续写前缀及环境提醒快照。 */
export type Request = {
  history: Message[]
  question: UserMessage
  prefix?: AssistantMessage
  latestReminder?: string
  includeTimeContext?: boolean
}

const messageSequence = (includeReminders = true) => {
  const messages: MessageParam[] = []
  let previous: string | undefined
  const appendReminder = (text?: string) => {
    if (!includeReminders) {
      return
    }
    if (text && text !== previous) {
      messages.push({ role: 'latest_reminder', content: text })
      previous = text
    }
  }
  return { messages, appendReminder }
}

const MAX_OPENAI_INLINE_IMAGES = 16
const MAX_OPENAI_INLINE_IMAGE_BYTES = 20 * 1024 * 1024

/** 检查 `AbortSignal` 是否已中止，若已中止则抛出原始 `reason` 或标准 `AbortError`。 */
export const assertNotAborted = (signal: AbortSignal) => {
  if (signal.aborted) {
    const reason = (signal as AbortSignal & { reason?: unknown }).reason
    throw reason !== undefined
      ? reason
      : typeof DOMException === 'function'
        ? new DOMException('The operation was aborted.', 'AbortError')
        : new Error('Aborted')
  }
}

const buildGeminiInlineBlock = async (
  sessionId: string,
  file: FileAttachment,
  remainingBytes: { value: number }
): Promise<InlineDataBlockParam | null> => {
  const blob = await loadLocalFileBlob(sessionId, file.id)
  if (!blob || blob.size === 0) {
    return null
  }
  const sourceBlob =
    file.isImage && !/\.hei[cf]$/i.test(file.name)
      ? await normalizeImageForUpload(blob, file.name)
      : blob
  if (sourceBlob.size === 0 || sourceBlob.size > remainingBytes.value) {
    return null
  }
  const dataUrl = await blobToDataUrl(sourceBlob)
  const comma = dataUrl.indexOf(',')
  if (comma < 0) {
    return null
  }
  const base64 = dataUrl.slice(comma + 1)
  if (!base64) {
    return null
  }
  remainingBytes.value -= sourceBlob.size
  return {
    type: 'inline_data',
    mime_type: inferGeminiMimeType(sourceBlob.type || file.mimeType || '', file.name),
    data: base64,
  }
}

const buildGeminiUserTurn = async (
  sessionId: string,
  user: UserMessage,
  textContent: string,
  signal: AbortSignal,
  budget: { remainingImages: number; remainingBytes: { value: number }; inlineTextCount: number },
  isHistory: boolean
): Promise<{ blocks: InlineDataBlockParam[]; text: string }> => {
  const blocks: InlineDataBlockParam[] = []
  const inlineTextParts: string[] = []
  const skippedNames: string[] = []
  let skippedImages = 0

  for (const file of user.files) {
    assertNotAborted(signal)
    if (file.isImage) {
      if (budget.remainingImages <= 0) {
        if (!isHistory) {
          throw new AttachmentDeliveryError(file, 'limit')
        }
        skippedImages += 1
        continue
      }
      const block = await buildGeminiInlineBlock(sessionId, file, budget.remainingBytes)
      if (block) {
        blocks.push(block)
        budget.remainingImages -= 1
      } else if (!isHistory) {
        throw new AttachmentDeliveryError(file, 'image')
      } else {
        skippedImages += 1
      }
      continue
    }
    const blob = await loadLocalFileBlob(sessionId, file.id)
    if (blob && canInlineTextFile(file.name, blob.size)) {
      const inlineText = await readInlineTextFile(blob, file.name)
      if (inlineText) {
        inlineTextParts.push(inlineText)
        budget.inlineTextCount += 1
        continue
      }
    }
    if (isGeminiNativeBinaryMime(file.mimeType || '', file.name)) {
      const block = await buildGeminiInlineBlock(sessionId, file, budget.remainingBytes)
      if (block) {
        blocks.push(block)
        continue
      }
    }
    if (!isHistory) {
      throw new AttachmentDeliveryError(file, blob ? 'unsupported' : 'missing')
    }
    skippedNames.push(file.name)
  }

  const combinedTextParts = [...inlineTextParts, ...(textContent ? [textContent] : [])]
  let finalText = combinedTextParts.join('\n\n')
  if (!finalText && blocks.length === 0 && (skippedImages > 0 || skippedNames.length > 0)) {
    const parts: string[] = []
    if (skippedImages > 0) {
      parts.push('[图片]')
    }
    for (const name of skippedNames) {
      parts.push(`[附件: ${name}]`)
    }
    finalText = parts.join(' ')
  }
  return { blocks, text: finalText }
}

/**
 * 构建 Gemini 协议的完整请求消息序列：先扣减当前轮多模态预算，再从近到远逆向构建历史轮次与压缩块保活附件。
 */
export const buildGeminiRequestMessages = async (
  sessionId: string,
  request: Request,
  signal: AbortSignal,
  imageCap: number,
  compactions?: CompactionSpan[]
): Promise<{ messages: MessageParam[]; inlineTextCount: number }> => {
  await primeCompactionRuleDocCache(
    request.history,
    compactions,
    (file, maxChars) =>
      compactionDocumentSource(file, () => loadLocalFileBlob(sessionId, file.id), signal, maxChars),
    signal
  )
  const projected = projectContextItems(request.history, compactions, request.question.files)
  const budget = {
    remainingImages: Math.max(0, imageCap),
    remainingBytes: { value: MAX_GEMINI_INLINE_FILE_BYTES },
    inlineTextCount: 0,
  }

  const currentTurn = await buildGeminiUserTurn(
    sessionId,
    request.question,
    request.question.content,
    signal,
    budget,
    false
  )

  const historyTurnsByItem = new Map<number, { blocks: InlineDataBlockParam[]; text: string }>()
  for (let i = projected.length - 1; i >= 0; i--) {
    const item = projected[i]
    if (item.type === 'compaction') {
      if (!item.carriedFiles?.length) {
        continue
      }
      const [userMem] = toCompactionMessagePair(item.span, item.carriedFiles)
      const memText = typeof userMem.content === 'string' ? userMem.content : ''
      const syntheticUser: UserMessage = {
        id: `compact-${item.span.id}`,
        role: 'user',
        content: memText,
        files: item.carriedFiles,
        createdAt: item.span.updatedAt,
      }
      const built = await buildGeminiUserTurn(
        sessionId,
        syntheticUser,
        memText,
        signal,
        budget,
        true
      )
      historyTurnsByItem.set(i, built)
      continue
    }
    const { user, reply } = item
    const recalledPrefix = reply.recalledMemory?.blockText
    const userText = recalledPrefix ? `${recalledPrefix}\n\n${user.content}` : user.content
    const built = await buildGeminiUserTurn(sessionId, user, userText, signal, budget, true)
    historyTurnsByItem.set(i, built)
  }

  const { messages, appendReminder } = messageSequence(request.includeTimeContext !== false)
  for (let i = 0; i < projected.length; i++) {
    const item = projected[i]
    if (item.type === 'compaction') {
      const [userMem, assistantAck] = toCompactionMessagePair(item.span, item.carriedFiles)
      const built = historyTurnsByItem.get(i)
      if (built && (built.blocks.length > 0 || built.text !== userMem.content)) {
        messages.push(
          {
            role: 'user',
            content: [
              ...built.blocks,
              ...(built.text ? [{ type: 'text' as const, text: built.text }] : []),
            ],
          },
          assistantAck
        )
      } else {
        messages.push(userMem, assistantAck)
      }
      continue
    }
    const { reply } = item
    const built = historyTurnsByItem.get(i)
    if (!built || (!built.text && built.blocks.length === 0)) {
      continue
    }
    appendReminder(reply.latestReminder)
    messages.push({
      role: 'user',
      content:
        built.blocks.length > 0
          ? [...built.blocks, ...(built.text ? [{ type: 'text' as const, text: built.text }] : [])]
          : built.text,
    })
    messages.push({
      role: 'assistant',
      content: [{ type: 'text', text: getReplyText(reply) }],
    })
  }
  appendReminder(request.latestReminder ?? request.prefix?.latestReminder)
  messages.push({
    role: 'user',
    content:
      currentTurn.blocks.length > 0
        ? [
            ...currentTurn.blocks,
            ...(currentTurn.text ? [{ type: 'text' as const, text: currentTurn.text }] : []),
          ]
        : currentTurn.text,
  })
  if (request.prefix?.prefix) {
    const previous = getReplyText(request.prefix)
    if (previous.trim()) {
      messages.push(
        { role: 'assistant', content: [{ type: 'text', text: previous }] },
        {
          role: 'user',
          content: '请从上一条回答的中断处继续，只生成后续内容，不要重复已经输出的文字。',
        }
      )
    }
  }
  return { messages, inlineTextCount: budget.inlineTextCount }
}

const buildOpenAIImageBlock = async (
  sessionId: string,
  file: FileAttachment
): Promise<InlineImageBlockParam | null> => {
  if (!file.isImage) {
    return null
  }
  const blob = await loadLocalFileBlob(sessionId, file.id)
  if (!blob || blob.size === 0) {
    return null
  }
  const normalized = await normalizeImageForUpload(blob, file.name)
  if (normalized.size === 0 || normalized.size > MAX_OPENAI_INLINE_IMAGE_BYTES) {
    return null
  }
  const url = await blobToDataUrl(normalized)
  return url ? { type: 'image_url', image_url: { url } } : null
}

type OpenAIUserBlock = InlineImageBlockParam | OpenAIFileBlockParam

const buildOpenAIUserTurn = async (
  sessionId: string,
  user: UserMessage,
  textContent: string,
  signal: AbortSignal,
  imageBudget: { totalRemaining: number; inlineRemaining: number; inlineTextCount: number },
  options: { allowFileBlocks: boolean; forceInlineImages: boolean; isHistory: boolean }
): Promise<{
  blocks: OpenAIUserBlock[]
  text: string
  usedFileBlock: boolean
}> => {
  const blocks: OpenAIUserBlock[] = []
  const inlineTextParts: string[] = []
  const skippedBinaryNames: string[] = []
  let skippedImages = 0
  let usedFileBlock = false

  for (const file of user.files) {
    assertNotAborted(signal)
    if (file.isImage) {
      if (imageBudget.totalRemaining <= 0) {
        if (!options.isHistory) {
          throw new AttachmentDeliveryError(file, 'limit')
        }
        skippedImages += 1
        continue
      }
      if (
        options.allowFileBlocks &&
        !options.forceInlineImages &&
        isServerIdUsableForCurrentScope(file.serverId, file.serverIdScope, file.expiresAt) &&
        file.serverId
      ) {
        blocks.push({ type: 'file', file_id: file.serverId })
        imageBudget.totalRemaining -= 1
        usedFileBlock = true
        continue
      }
      if (imageBudget.inlineRemaining <= 0) {
        if (!options.isHistory) {
          throw new AttachmentDeliveryError(file, 'limit')
        }
        skippedImages += 1
        continue
      }
      const imgBlock = await buildOpenAIImageBlock(sessionId, file)
      if (imgBlock) {
        blocks.push(imgBlock)
        imageBudget.totalRemaining -= 1
        imageBudget.inlineRemaining -= 1
      } else if (!options.isHistory) {
        throw new AttachmentDeliveryError(file, 'image')
      } else {
        skippedImages += 1
      }
      continue
    }

    // 非图片文档：支持 Files API 且有当前渠道有效 serverId 时直接用 file_id 引用
    if (
      options.allowFileBlocks &&
      isServerIdUsableForCurrentScope(file.serverId, file.serverIdScope, file.expiresAt) &&
      file.serverId
    ) {
      blocks.push({ type: 'file', file_id: file.serverId })
      usedFileBlock = true
      continue
    }

    // 降级兜底：纯文本/代码小文件自动内联进消息正文；二进制历史附件安全跳过不触发 400
    const blob = await loadLocalFileBlob(sessionId, file.id)
    if (blob) {
      const inlineText = await readInlineTextFile(blob, file.name)
      if (inlineText) {
        inlineTextParts.push(inlineText)
        imageBudget.inlineTextCount += 1
        continue
      }
    }
    if (!options.isHistory) {
      throw new AttachmentDeliveryError(file, blob ? 'unsupported' : 'missing')
    }
    skippedBinaryNames.push(file.name)
  }

  const combinedTextParts = [...inlineTextParts, ...(textContent ? [textContent] : [])]
  let finalText = combinedTextParts.join('\n\n')
  if (!finalText && blocks.length === 0 && (skippedImages > 0 || skippedBinaryNames.length > 0)) {
    const parts: string[] = []
    if (skippedImages > 0) {
      parts.push('[图片]')
    }
    for (const name of skippedBinaryNames) {
      parts.push(`[附件: ${name}]`)
    }
    finalText = parts.join(' ')
  }
  return { blocks, text: finalText, usedFileBlock }
}

/**
 * 构建 OpenAI 兼容协议的完整请求消息序列：优先使用当前渠道有效的 `file_id` 块，不支持或强制降级时回退为 `image_url` DataURL 与纯文本内联。
 */
export const buildOpenAIRequestMessages = async (
  sessionId: string,
  request: Request,
  signal: AbortSignal,
  imageCap: number,
  compactions?: CompactionSpan[],
  options?: { allowFileBlocks?: boolean; forceInlineImages?: boolean }
): Promise<{ messages: MessageParam[]; usedFileBlocks: boolean; inlineTextCount: number }> => {
  const allowFileBlocks = options?.allowFileBlocks ?? true
  const forceInlineImages = options?.forceInlineImages ?? false
  await primeCompactionRuleDocCache(
    request.history,
    compactions,
    (file, maxChars) =>
      compactionDocumentSource(file, () => loadLocalFileBlob(sessionId, file.id), signal, maxChars),
    signal
  )
  const projected = projectContextItems(request.history, compactions, request.question.files)
  const totalImageCap = Math.max(0, imageCap)
  const imageBudget = {
    totalRemaining: totalImageCap,
    inlineRemaining: Math.min(MAX_OPENAI_INLINE_IMAGES, totalImageCap),
    inlineTextCount: 0,
  }
  let usedFileBlocks = false

  const currentTurn = await buildOpenAIUserTurn(
    sessionId,
    request.question,
    request.question.content,
    signal,
    imageBudget,
    { allowFileBlocks, forceInlineImages, isHistory: false }
  )
  usedFileBlocks ||= currentTurn.usedFileBlock

  const historyTurnsByItem = new Map<number, { blocks: OpenAIUserBlock[]; text: string }>()
  for (let i = projected.length - 1; i >= 0; i--) {
    const item = projected[i]
    if (item.type === 'compaction') {
      if (!item.carriedFiles?.length) {
        continue
      }
      const [userMem] = toCompactionMessagePair(item.span, item.carriedFiles)
      const memText = typeof userMem.content === 'string' ? userMem.content : ''
      const syntheticUser: UserMessage = {
        id: `compact-${item.span.id}`,
        role: 'user',
        content: memText,
        files: item.carriedFiles,
        createdAt: item.span.updatedAt,
      }
      const built = await buildOpenAIUserTurn(
        sessionId,
        syntheticUser,
        memText,
        signal,
        imageBudget,
        {
          allowFileBlocks,
          forceInlineImages,
          isHistory: true,
        }
      )
      usedFileBlocks ||= built.usedFileBlock
      historyTurnsByItem.set(i, { blocks: built.blocks, text: built.text })
      continue
    }
    const { user, reply } = item
    const recalledPrefix = reply.recalledMemory?.blockText
    const userText = recalledPrefix ? `${recalledPrefix}\n\n${user.content}` : user.content
    const built = await buildOpenAIUserTurn(sessionId, user, userText, signal, imageBudget, {
      allowFileBlocks,
      forceInlineImages,
      isHistory: true,
    })
    usedFileBlocks ||= built.usedFileBlock
    historyTurnsByItem.set(i, { blocks: built.blocks, text: built.text })
  }

  const { messages, appendReminder } = messageSequence(request.includeTimeContext !== false)
  for (let i = 0; i < projected.length; i++) {
    const item = projected[i]
    if (item.type === 'compaction') {
      const [userMem, assistantAck] = toCompactionMessagePair(item.span, item.carriedFiles)
      const built = historyTurnsByItem.get(i)
      if (built && (built.blocks.length > 0 || built.text !== userMem.content)) {
        messages.push(
          {
            role: 'user',
            content:
              built.blocks.length > 0
                ? [
                    ...built.blocks,
                    ...(built.text ? [{ type: 'text' as const, text: built.text }] : []),
                  ]
                : built.text,
          },
          assistantAck
        )
      } else {
        messages.push(userMem, assistantAck)
      }
      continue
    }
    const { reply } = item
    const built = historyTurnsByItem.get(i)
    if (!built || (!built.text && built.blocks.length === 0)) {
      continue
    }
    appendReminder(reply.latestReminder)
    messages.push({
      role: 'user',
      content:
        built.blocks.length > 0
          ? [...built.blocks, ...(built.text ? [{ type: 'text' as const, text: built.text }] : [])]
          : built.text,
    })
    messages.push({
      role: 'assistant',
      content: [{ type: 'text', text: getReplyText(reply) }],
    })
  }
  appendReminder(request.latestReminder ?? request.prefix?.latestReminder)
  messages.push({
    role: 'user',
    content:
      currentTurn.blocks.length > 0
        ? [
            ...currentTurn.blocks,
            ...(currentTurn.text ? [{ type: 'text' as const, text: currentTurn.text }] : []),
          ]
        : currentTurn.text,
  })
  if (request.prefix?.prefix) {
    const prefixText = getReplyText(request.prefix)
    if (prefixText.trim()) {
      messages.push({
        role: 'assistant',
        content: [{ type: 'text', text: prefixText }],
      })
    }
  }
  return { messages, usedFileBlocks, inlineTextCount: imageBudget.inlineTextCount }
}

const buildAnthropicBase64Block = async (
  sessionId: string,
  file: FileAttachment,
  remainingBytes: { value: number }
): Promise<FileBlockParam | null> => {
  const blob = await loadLocalFileBlob(sessionId, file.id)
  if (!blob || blob.size === 0) {
    return null
  }
  const sourceBlob =
    file.isImage && !/\.hei[cf]$/i.test(file.name)
      ? await normalizeImageForUpload(blob, file.name)
      : blob
  if (sourceBlob.size === 0 || sourceBlob.size > remainingBytes.value) {
    return null
  }
  const dataUrl = await blobToDataUrl(sourceBlob)
  const match = /^data:([^;,]+);base64,([\s\S]+)$/i.exec(dataUrl.trim())
  if (!match) {
    return null
  }
  const mediaType = (match[1].trim() || file.mimeType || 'image/png').toLowerCase()
  const data = match[2].replace(/\s+/g, '')
  if (!data) {
    return null
  }
  remainingBytes.value -= sourceBlob.size
  return {
    type: file.isImage ? 'image' : 'document',
    source: { type: 'base64', media_type: mediaType, data },
  }
}

const buildStandardAnthropicUserTurn = async (
  sessionId: string,
  user: UserMessage,
  textContent: string,
  signal: AbortSignal,
  budget: { remainingImages: number; remainingBytes: { value: number }; inlineTextCount: number },
  isHistory: boolean
): Promise<{ blocks: FileBlockParam[]; text: string }> => {
  const blocks: FileBlockParam[] = []
  const inlineTextParts: string[] = []
  const skippedNames: string[] = []
  let skippedImages = 0

  for (const file of user.files) {
    assertNotAborted(signal)
    if (file.isImage) {
      if (budget.remainingImages <= 0) {
        if (!isHistory) {
          throw new AttachmentDeliveryError(file, 'limit')
        }
        skippedImages += 1
        continue
      }
      const inlineBlock = await buildAnthropicBase64Block(sessionId, file, budget.remainingBytes)
      if (inlineBlock) {
        blocks.push(inlineBlock)
        budget.remainingImages -= 1
        continue
      }
      if (
        file.serverId &&
        isServerIdUsableForCurrentScope(file.serverId, file.serverIdScope, file.expiresAt)
      ) {
        blocks.push({ type: 'image', source: { type: 'file', file_id: file.serverId } })
        budget.remainingImages -= 1
        continue
      }
      if (!isHistory) {
        throw new AttachmentDeliveryError(file, 'image')
      }
      skippedImages += 1
      continue
    }

    const blob = await loadLocalFileBlob(sessionId, file.id)
    if (blob && canInlineTextFile(file.name, blob.size)) {
      const inlineText = await readInlineTextFile(blob, file.name)
      if (inlineText) {
        inlineTextParts.push(inlineText)
        budget.inlineTextCount += 1
        continue
      }
    }
    if (
      blob &&
      (file.mimeType === 'application/pdf' || /\.pdf$/i.test(file.name)) &&
      blob.size > 0
    ) {
      const pdfBlock = await buildAnthropicBase64Block(sessionId, file, budget.remainingBytes)
      if (pdfBlock) {
        blocks.push(pdfBlock)
        continue
      }
    }
    if (
      file.serverId &&
      isServerIdUsableForCurrentScope(file.serverId, file.serverIdScope, file.expiresAt)
    ) {
      blocks.push({ type: 'document', source: { type: 'file', file_id: file.serverId } })
      continue
    }
    if (!isHistory) {
      throw new AttachmentDeliveryError(file, blob ? 'unsupported' : 'missing')
    }
    skippedNames.push(file.name)
  }

  const combinedTextParts = [...inlineTextParts, ...(textContent ? [textContent] : [])]
  let finalText = combinedTextParts.join('\n\n')
  if (!finalText && blocks.length === 0 && (skippedImages > 0 || skippedNames.length > 0)) {
    const parts: string[] = []
    if (skippedImages > 0) {
      parts.push('[图片]')
    }
    for (const name of skippedNames) {
      parts.push(`[附件: ${name}]`)
    }
    finalText = parts.join(' ')
  }
  return { blocks, text: finalText }
}

/**
 * 构建第三方标准 Anthropic 代理的完整请求消息序列：图片与 PDF 优先编码为标准 Anthropic `{ source: { type: 'base64' } }`，小文本自动内联。
 */
export const buildStandardAnthropicRequestMessages = async (
  sessionId: string,
  request: Request,
  signal: AbortSignal,
  imageCap: number,
  compactions?: CompactionSpan[],
  thinking = false
): Promise<{ messages: MessageParam[]; inlineTextCount: number }> => {
  await primeCompactionRuleDocCache(
    request.history,
    compactions,
    (file, maxChars) =>
      compactionDocumentSource(file, () => loadLocalFileBlob(sessionId, file.id), signal, maxChars),
    signal
  )
  const projected = projectContextItems(request.history, compactions, request.question.files)
  const budget = {
    remainingImages: Math.max(0, imageCap),
    remainingBytes: { value: MAX_GEMINI_INLINE_FILE_BYTES },
    inlineTextCount: 0,
  }

  const currentTurn = await buildStandardAnthropicUserTurn(
    sessionId,
    request.question,
    request.question.content,
    signal,
    budget,
    false
  )

  const historyTurnsByItem = new Map<number, { blocks: FileBlockParam[]; text: string }>()
  for (let i = projected.length - 1; i >= 0; i--) {
    const item = projected[i]
    if (item.type === 'compaction') {
      if (!item.carriedFiles?.length) {
        continue
      }
      const [userMem] = toCompactionMessagePair(item.span, item.carriedFiles)
      const memText = typeof userMem.content === 'string' ? userMem.content : ''
      const syntheticUser: UserMessage = {
        id: `compact-${item.span.id}`,
        role: 'user',
        content: memText,
        files: item.carriedFiles,
        createdAt: item.span.updatedAt,
      }
      const built = await buildStandardAnthropicUserTurn(
        sessionId,
        syntheticUser,
        memText,
        signal,
        budget,
        true
      )
      historyTurnsByItem.set(i, built)
      continue
    }
    const { user, reply } = item
    const recalledPrefix = reply.recalledMemory?.blockText
    const userText = recalledPrefix ? `${recalledPrefix}\n\n${user.content}` : user.content
    const built = await buildStandardAnthropicUserTurn(
      sessionId,
      user,
      userText,
      signal,
      budget,
      true
    )
    historyTurnsByItem.set(i, built)
  }

  const { messages, appendReminder } = messageSequence(request.includeTimeContext !== false)
  for (let i = 0; i < projected.length; i++) {
    const item = projected[i]
    if (item.type === 'compaction') {
      const [userMem, assistantAck] = toCompactionMessagePair(item.span, item.carriedFiles)
      const built = historyTurnsByItem.get(i)
      if (built && (built.blocks.length > 0 || built.text !== userMem.content)) {
        messages.push(
          {
            role: 'user',
            content: [
              ...built.blocks,
              ...(built.text ? [{ type: 'text' as const, text: built.text }] : []),
            ],
          },
          assistantAck
        )
      } else {
        messages.push(userMem, assistantAck)
      }
      continue
    }
    const { reply } = item
    const built = historyTurnsByItem.get(i)
    if (!built || (!built.text && built.blocks.length === 0)) {
      continue
    }
    appendReminder(reply.latestReminder)
    messages.push({
      role: 'user',
      content:
        built.blocks.length > 0
          ? [...built.blocks, ...(built.text ? [{ type: 'text' as const, text: built.text }] : [])]
          : built.text,
    })
    messages.push({
      role: 'assistant',
      content: [{ type: 'text', text: getReplyText(reply) }],
    })
  }
  appendReminder(request.latestReminder ?? request.prefix?.latestReminder)
  messages.push({
    role: 'user',
    content:
      currentTurn.blocks.length > 0
        ? [
            ...currentTurn.blocks,
            ...(currentTurn.text ? [{ type: 'text' as const, text: currentTurn.text }] : []),
          ]
        : currentTurn.text,
  })
  if (request.prefix?.prefix) {
    const prefixParts: AssistantBlockParam[] = []
    for (const block of request.prefix.blocks) {
      if (block.type === 'thinking' && block.thinking.trim()) {
        if (thinking || !getReplyText(request.prefix).trim()) {
          prefixParts.push({
            type: 'thinking',
            thinking: block.thinking,
            signature: block.signature ?? '',
          })
        }
      } else if (block.type === 'text' && block.text) {
        prefixParts.push({ type: 'text', text: block.text })
      }
    }
    if (prefixParts.length > 0) {
      messages.push({ role: 'assistant', content: prefixParts })
    }
  }
  return { messages, inlineTextCount: budget.inlineTextCount }
}
