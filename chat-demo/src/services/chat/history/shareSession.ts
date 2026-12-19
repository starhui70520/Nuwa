/**
 * @fileoverview DeepSeek 分享消息载荷到本地会话树（`Session`）的转换构建器。
 *
 * 模块职责：
 * - 将官方分享接口返回的扁平消息数组（含数字 ID、`parent_id` 与 `fragments` 片段）映射为分配全新本地 UUID 的 `UserMessage` / `AssistantMessage`；
 * - 完整保留用户 `FILE` 附件占位（仅元数据，无原件/服务端 ID）与助手搜索/打开网页/页内查找/阅读链接工具片段（`TOOL_SEARCH`/`TOOL_OPEN`/`TOOL_FIND`/`READ_LINK`），与 Android `SharedHistoryReader` 行为对齐；
 * - 穿透中间非对话节点（如工具或系统事件节点）重建父子拓扑链与 `selectedChildId` 激活路径，并自动生成兜底标题。
 *
 * 调用链与依赖：
 * - 上游：`./importShareLink.ts`（`importByShareId`）；
 * - 下游：`../../../utils/id.js`（`createId`）、`../types.js`。
 *
 * 核心约束：
 * - 仅 `USER` 与 `ASSISTANT` 角色消息落地为本地消息，中间工具/系统节点仅作为父链跳板，不暴露为本地消息父 ID；
 * - 时间戳自适应兼容秒级（`<= 1e12`）与毫秒级数字以及 ISO 日期字符串，无法解析时回退至导入时刻 `now`。
 */
import { createId } from '../../../utils/id.js'
import type {
  ServerToolBlock,
  ServerToolUseBlock,
  WebFetchToolResultBlock,
  WebSearchResult,
  WebSearchToolResultError,
} from '../../api/types.js'
import type {
  AssistantMessage,
  FileAttachment,
  Message,
  ReplyBlock,
  Session,
  UserMessage,
} from '../types.js'

/** 分享消息内的单个内容片段（提问正文、回答正文、模板回复、深度思考、附件或联网工具片段）。 */
type ShareFragment = {
  type?: string
  content?: string
  elapsed_secs?: number | null
  /** FILE：附件元数据数组，仅保留占位信息。 */
  files?: unknown
  /** TOOL_SEARCH / READ_LINK：命中结果或阅读链接列表。 */
  results?: unknown
  queries?: unknown
  url?: unknown
  title?: unknown
  pattern?: unknown
  status?: unknown
  published_at?: unknown
  signature?: unknown
  snippet?: unknown
  site_name?: unknown
  site_icon?: unknown
  encrypted_content?: unknown
}

/** DeepSeek 分享接口返回的单条原始消息结构。 */
export type ShareMessage = {
  message_id?: number
  id?: number
  parent_id?: number | null
  role?: string
  status?: string
  thinking_enabled?: boolean
  search_enabled?: boolean
  inserted_at?: number | string
  fragments?: ShareFragment[]
  /** 无 fragments 的旧格式分享消息正文 / 思考文本。 */
  content?: string
  reasoning_content?: string
}

/** 将秒级/毫秒级数值或日期字符串统一归一化为毫秒级时间戳，非法值回退为 `fallback`。 */
const parseTimestampMs = (raw: number | string | undefined, fallback: number): number => {
  if (typeof raw === 'number' && Number.isFinite(raw)) {
    return raw > 1e12 ? Math.round(raw) : Math.round(raw * 1000)
  }
  if (typeof raw === 'string' && raw.trim()) {
    const parsed = Date.parse(raw)
    if (Number.isFinite(parsed)) {
      return parsed
    }
  }
  return fallback
}

type RawRecord = Record<string, unknown>

const asRecord = (value: unknown): RawRecord | null =>
  value && typeof value === 'object' && !Array.isArray(value) ? (value as RawRecord) : null

const asText = (value: unknown): string => (typeof value === 'string' ? value : '')

const asNullableText = (value: unknown): string | null =>
  typeof value === 'string' && value.trim() ? value : null

const isFailedStatus = (value: unknown): boolean =>
  typeof value === 'string' && value.trim().toUpperCase() === 'FAILED'

const SHARE_MIME_BY_EXT: Record<string, string> = {
  png: 'image/png',
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  gif: 'image/gif',
  webp: 'image/webp',
  bmp: 'image/bmp',
  svg: 'image/svg+xml',
  heic: 'image/heic',
  heif: 'image/heif',
  avif: 'image/avif',
  pdf: 'application/pdf',
  txt: 'text/plain',
  md: 'text/markdown',
  json: 'application/json',
  docx: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  xlsx: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  pptx: 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
}

const getShareFileExt = (name: string): string => {
  const dot = name.lastIndexOf('.')
  return dot > 0 ? name.slice(dot + 1).toLowerCase() : ''
}

const isShareImageName = (name: string): boolean =>
  /^(?:png|jpe?g|gif|webp|bmp|svg|heic|heif|avif|ico|tiff?)$/.test(getShareFileExt(name))

/**
 * 将 `FILE` 片段映射为本地附件占位：
 * 分享链接不携带原件字节，也没有可跨渠道复用的 `file_id`，因此仅保留名称/大小/类别/记忆排除标记；
 * 本地 ID 一律重新生成，绝不采用外部载荷提供的 `id` 去碰撞本机 IndexedDB 中已有的其他会话原件。
 */
const mapShareFiles = (raw: unknown): FileAttachment[] => {
  if (!Array.isArray(raw)) {
    return []
  }
  const files: FileAttachment[] = []
  for (const entry of raw) {
    const fo = asRecord(entry)
    if (!fo) {
      continue
    }
    const name =
      asText(fo.file_name).trim() || asText(fo.name).trim() || 'file'
    const sizeValue = typeof fo.file_size === 'number' ? fo.file_size : Number(fo.file_size)
    const isImage = typeof fo.is_image === 'boolean' ? fo.is_image : isShareImageName(name)
    const excludeFromMemory =
      fo.nuwa_exclude_from_memory === true || fo.exclude_from_memory === true
    const mimeType =
      asText(fo.mime_type).trim() || SHARE_MIME_BY_EXT[getShareFileExt(name)] || ''
    files.push({
      id: createId(),
      serverId: null,
      name,
      size: Number.isFinite(sizeValue) && sizeValue > 0 ? Math.trunc(sizeValue) : 0,
      isImage,
      mimeType,
      ...(excludeFromMemory ? { excludeFromMemory: true } : {}),
    })
  }
  return files
}

/** 将 `TOOL_SEARCH` 片段还原为服务端工具调用 + 搜索结果块。 */
const buildShareSearchBlocks = (
  fragment: RawRecord,
  index: number,
  kind: 'search' | 'deep_search'
): ServerToolBlock[] => {
  const toolUseId = `imp_search_${index}`
  const queries = Array.isArray(fragment.queries)
    ? fragment.queries
        .filter((item): item is string => typeof item === 'string' && item.trim() !== '')
        .map((item) => item.trim())
    : []
  const useBlock: ServerToolUseBlock = {
    type: 'server_tool_use',
    id: toolUseId,
    name: 'deepseek_web_search',
    input: { action: 'search', queries },
    caller: { type: 'direct' },
    kind,
  }
  const rawResults = Array.isArray(fragment.results) ? fragment.results : []
  const items: WebSearchResult[] = []
  for (const raw of rawResults) {
    const r = asRecord(raw)
    if (!r) {
      continue
    }
    const url = asText(r.url).trim()
    if (!url) {
      continue
    }
    items.push({
      type: 'web_search_result',
      title: asText(r.title).trim() || url,
      url,
      snippet: asText(r.snippet),
      site_icon: asNullableText(r.site_icon),
      site_name: asNullableText(r.site_name),
      encrypted_content: asText(r.encrypted_content),
      page_age: asNullableText(r.published_at) ?? asNullableText(r.page_age),
    })
  }
  const failed = isFailedStatus(fragment.status)
  const errorItem: WebSearchToolResultError = {
    type: 'web_search_tool_result_error',
    error_code: 'unavailable',
  }
  return [
    useBlock,
    {
      type: 'web_search_tool_result',
      tool_use_id: toolUseId,
      kind,
      content: failed ? [...items, errorItem] : items,
    },
  ]
}

/** 将 `TOOL_OPEN` / `TOOL_FIND` 片段还原为打开网页或页内查找工具步骤。 */
const buildShareFetchBlocks = (
  fragment: RawRecord,
  index: number,
  action: 'open_page' | 'find_in_page'
): ServerToolBlock[] => {
  const toolUseId = `${action === 'find_in_page' ? 'imp_find' : 'imp_open'}_${index}`
  const url = asText(fragment.url).trim()
  const useBlock: ServerToolUseBlock = {
    type: 'server_tool_use',
    id: toolUseId,
    name: 'deepseek_web_search',
    input:
      action === 'find_in_page'
        ? { action, url, pattern: asText(fragment.pattern) }
        : { action, url },
    caller: { type: 'direct' },
    kind: 'deep_search',
  }
  const failed = isFailedStatus(fragment.status)
  const result: WebFetchToolResultBlock = failed
    ? {
        type: 'web_fetch_tool_result',
        tool_use_id: toolUseId,
        kind: 'deep_search',
        content: { type: 'web_fetch_tool_result_error', error_code: 'unavailable' },
      }
    : {
        type: 'web_fetch_tool_result',
        tool_use_id: toolUseId,
        kind: 'deep_search',
        content: {
          type: 'web_fetch_result',
          url,
          content: {
            type: 'document',
            source: { type: 'text', media_type: 'text/plain', data: '' },
            title: asNullableText(fragment.title),
          },
          published_at: asNullableText(fragment.published_at),
        },
      }
  return [useBlock, result]
}

/** 将 `READ_LINK` 片段的每个结果还原为阅读链接调用与带签名的抓取结果块。 */
const buildShareReadLinkBlocks = (fragment: RawRecord, index: number): ServerToolBlock[] => {
  const blocks: ServerToolBlock[] = []
  const results = Array.isArray(fragment.results) ? fragment.results : []
  for (let j = 0; j < results.length; j++) {
    const r = asRecord(results[j])
    if (!r) {
      continue
    }
    const toolUseId = `imp_rl_${index}_${j}`
    const url = asText(r.url).trim()
    const signature = asText(r.signature).trim()
    const title = asNullableText(r.title)
    blocks.push({
      type: 'server_tool_use',
      id: toolUseId,
      name: 'deepseek_read_url',
      input: { action: 'read_link', url },
      caller: { type: 'direct' },
      kind: 'read_link',
    })
    const failed = isFailedStatus(r.status) || !url
    blocks.push(
      failed
        ? {
            type: 'web_fetch_tool_result',
            tool_use_id: toolUseId,
            kind: 'read_link',
            content: { type: 'web_fetch_tool_result_error', error_code: 'unavailable' },
            ...(signature ? { signature } : {}),
          }
        : {
            type: 'web_fetch_tool_result',
            tool_use_id: toolUseId,
            kind: 'read_link',
            content: {
              type: 'web_fetch_result',
              url,
              content: {
                type: 'document',
                source: { type: 'text', media_type: 'text/plain', data: '' },
                title,
              },
              published_at: asNullableText(r.published_at),
            },
            ...(signature ? { signature } : {}),
          }
    )
  }
  return blocks
}

/**
 * 由分享接口的标题与原始消息列表构建完整连通的本地 `Session` 对象。
 */
export const buildSessionFromShare = (
  rawTitle: string | null | undefined,
  rawMessages: ShareMessage[]
): Session => {
  const now = Date.now()
  const idMap = new Map<number, string>()
  const messages: Message[] = []
  let firstUserText = ''

  // 先建完整父链。工具和系统事件仍可作为连接点，但不能成为本地消息的父 ID。
  const originals = new Map<number, ShareMessage>()
  for (const item of rawMessages) {
    const id = item?.message_id ?? item?.id
    if (typeof id !== 'number' || !Number.isSafeInteger(id) || originals.has(id)) {
      continue
    }
    originals.set(id, item)
    if (typeof item.role === 'string' && /^(USER|ASSISTANT)$/i.test(item.role)) {
      idMap.set(id, createId())
    }
  }
  const preceding = new Map<Message['role'], string>()
  const ancestor = (id: number, item: ShareMessage, role: string): string | null => {
    const seen = new Set([id])
    let parent = item.parent_id
    while (typeof parent === 'number' && !seen.has(parent)) {
      const mapped = idMap.get(parent)
      if (mapped) {
        return mapped
      }
      const skipped = originals.get(parent)
      if (!skipped) {
        break
      }
      seen.add(parent)
      parent = skipped.parent_id
    }
    if (parent === null || item.parent_id === null) {
      return null
    }
    return preceding.get(role === 'USER' ? 'assistant' : 'user') ?? null
  }

  const rawBuilt: Message[] = []
  for (const [numId, localId] of idMap) {
    const item = originals.get(numId)
    if (!item?.role) {
      continue
    }
    const createdAt = parseTimestampMs(item.inserted_at, now)
    const fragments = Array.isArray(item.fragments) ? item.fragments : []
    const role = item.role.toUpperCase()
    const parentId = ancestor(numId, item, role)
    preceding.set(role === 'USER' ? 'user' : 'assistant', localId)

    if (role === 'USER') {
      const content = fragments
        .filter((f) => f?.type === 'REQUEST' && typeof f.content === 'string')
        .map((f) => f.content ?? '')
        .join('\n')
        .trim()
      const files = fragments.flatMap((f) => {
        const record = asRecord(f)
        return record && asText(record.type).toUpperCase() === 'FILE'
          ? mapShareFiles(record.files)
          : []
      })
      if (!firstUserText && content) {
        firstUserText = content
      }
      const userMsg: UserMessage = {
        id: localId,
        parentId,
        role: 'user',
        content,
        files,
        createdAt,
      }
      rawBuilt.push(userMsg)
    } else if (role === 'ASSISTANT') {
      const blocks: ReplyBlock[] = []
      const hasDeepTool = fragments.some((f) => {
        const type = asText(f?.type).toUpperCase()
        return type === 'TOOL_OPEN' || type === 'TOOL_FIND'
      })
      for (let index = 0; index < fragments.length; index++) {
        const f = fragments[index]
        const record = asRecord(f)
        if (!record) {
          continue
        }
        const type = asText(record.type).toUpperCase()
        const content = asText(record.content)
        if (type === 'THINK') {
          if (!content) {
            continue
          }
          blocks.push({
            type: 'thinking',
            thinking: content,
            ...(typeof record.elapsed_secs === 'number' && Number.isFinite(record.elapsed_secs)
              ? { elapsedSeconds: record.elapsed_secs }
              : {}),
          })
        } else if (type === 'RESPONSE' && content) {
          blocks.push({ type: 'text', text: content })
        } else if (type === 'TEMPLATE_RESPONSE' && content) {
          blocks.push({ type: 'text', text: content, isTemplate: true })
        } else if (type === 'TOOL_SEARCH') {
          blocks.push(
            ...buildShareSearchBlocks(record, index, hasDeepTool ? 'deep_search' : 'search')
          )
        } else if (type === 'TOOL_OPEN') {
          blocks.push(...buildShareFetchBlocks(record, index, 'open_page'))
        } else if (type === 'TOOL_FIND') {
          blocks.push(...buildShareFetchBlocks(record, index, 'find_in_page'))
        } else if (type === 'READ_LINK') {
          blocks.push(...buildShareReadLinkBlocks(record, index))
        }
      }
      // 兼容不带 fragments 的旧分享消息结构。
      if (fragments.length === 0) {
        const reasoning = asText(item.reasoning_content)
        const content = asText(item.content)
        if (reasoning) {
          blocks.push({ type: 'thinking', thinking: reasoning })
        }
        if (content) {
          blocks.push({ type: 'text', text: content })
        }
      }
      const assistantMsg: AssistantMessage = {
        id: localId,
        parentId,
        role: 'assistant',
        createdAt,
        model: null,
        thinking: Boolean(item.thinking_enabled),
        search: Boolean(item.search_enabled),
        prefix: false,
        status: item.status === 'FAILED' ? 'error' : 'done',
        blocks,
      }
      rawBuilt.push(assistantMsg)
    }
  }

  // 拓扑排序（兼容父节点晚于子节点出现的乱序载荷），并修复同角色相邻/孤立助手根节点，保证导出再导入严格通过 toLocal 树校验
  const rawById = new Map(rawBuilt.map((m) => [m.id, m]))
  const visited = new Set<string>()
  const visiting = new Set<string>()
  const emittedById = new Map<string, Message>()

  const emitNormalized = (node: Message) => {
    if (visited.has(node.id)) {
      return
    }
    visiting.add(node.id)
    let resolvedParentId = node.parentId ?? null
    if (resolvedParentId) {
      const rawParent = rawById.get(resolvedParentId)
      if (!rawParent || visiting.has(resolvedParentId)) {
        resolvedParentId = null
      } else if (!visited.has(resolvedParentId)) {
        emitNormalized(rawParent)
      }
    }
    visiting.delete(node.id)
    visited.add(node.id)

    const parentNode = resolvedParentId ? emittedById.get(resolvedParentId) : undefined
    if (node.role === 'user') {
      let appendAfterUserId: string | null = null
      if (parentNode?.role === 'user') {
        appendAfterUserId = parentNode.id
      } else if (!parentNode && messages.length > 0) {
        // 同一分享载荷若含多个独立根，按到达顺序接到上一段已归一化对话之后，避免后出现的根及其整条回复链被隐藏。
        const previousTail = messages[messages.length - 1]
        if (previousTail.role === 'user') {
          appendAfterUserId = previousTail.id
        } else {
          resolvedParentId = previousTail.id
        }
      }
      if (appendAfterUserId) {
        const syntheticAssistant: AssistantMessage = {
          id: createId(),
          parentId: appendAfterUserId,
          role: 'assistant',
          createdAt: node.createdAt,
          model: null,
          thinking: false,
          search: false,
          prefix: false,
          status: 'stopped',
          blocks: [],
        }
        messages.push(syntheticAssistant)
        emittedById.set(syntheticAssistant.id, syntheticAssistant)
        resolvedParentId = syntheticAssistant.id
      }
    } else if (!parentNode || parentNode.role === 'assistant') {
      const previousTail = !parentNode ? messages[messages.length - 1] : undefined
      if (!parentNode && previousTail?.role === 'user') {
        resolvedParentId = previousTail.id
      } else {
        const attachmentParentId = parentNode?.id ?? previousTail?.id ?? null
        const syntheticUser: UserMessage = {
          id: createId(),
          parentId: attachmentParentId,
          role: 'user',
          content: '',
          files: [],
          createdAt: node.createdAt,
        }
        messages.push(syntheticUser)
        emittedById.set(syntheticUser.id, syntheticUser)
        resolvedParentId = syntheticUser.id
      }
    }

    const normalizedNode: Message = { ...node, parentId: resolvedParentId }
    messages.push(normalizedNode)
    emittedById.set(normalizedNode.id, normalizedNode)
  }

  for (const node of rawBuilt) {
    emitNormalized(node)
  }

  // 回填 selectedChildId 保证线性/分支链完整连通
  const byId = new Map(messages.map((m) => [m.id, m]))
  for (const m of messages) {
    if (m.parentId) {
      const parent = byId.get(m.parentId)
      if (parent) {
        parent.selectedChildId = m.id
      }
    }
  }

  const trimmedTitle = typeof rawTitle === 'string' ? rawTitle.trim() : ''
  const isGenericTitle =
    !trimmedTitle || trimmedTitle === 'Shared Conversation' || trimmedTitle === '来自分享的对话'
  const title = isGenericTitle
    ? firstUserText.replace(/\s+/g, ' ').slice(0, 28) || '分享导入的对话'
    : trimmedTitle

  const firstTs = messages[0]?.createdAt ?? now
  const lastTs = messages.at(-1)?.createdAt ?? now

  return {
    id: createId(),
    title,
    createdAt: firstTs,
    updatedAt: Math.max(now, lastTs),
    messages,
    rootMessageId: messages.find((m) => m.parentId === null)?.id ?? messages[0]?.id ?? null,
  }
}
