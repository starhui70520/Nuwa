/**
 * 模块职责：会话内多分支消息树（编辑重发/重新生成兄弟版本）的拓扑规范化、活跃路径线性化、零分配版本映射构建、版本切换与整会话深拷贝分支创建。
 * 调用链与依赖：被 `sessionStore.ts`、`compaction.ts`、`compactionCoordinator.ts`、`backup.ts` 及消息列表渲染层高频调用；依赖 `chat/reply.ts`（`settleReply`）与 `utils/id.ts`。
 * 核心约束：
 * - `getVisibleMessages` 通过 `byId.delete(id)` 防止历史损坏数据中的父子环路导致死循环，确保界面可见路径与发往模型的上下文路径 100% 同源；
 * - `buildMessageVersions` 使用 `WeakMap` 缓存上一次树拓扑快照：流式输出仅变更末条消息正文而未改变节点 ID 与 `parentId` 时直接复用原 `Map` 引用，避免长会话高频流式帧触发 O(N) 重分配与子组件无效重绘；
 * - `cloneSessionAsBranch` 为全部消息与 `CompactionSpan` 重新生成全新 UUID 并同步重映射 `rootMessageId`、`parentId`、`selectedChildId` 与压缩块起止消息锚点，同时复用底层本地附件 `file.id`（配合 IndexedDB `fileIds` 引用计数实现零磁盘冗余安全共享），并将源会话未结束的 `pending/streaming` 回复结算为 `stopped`。
 */
import { settleReply } from './reply.js'
import { createId } from '../../utils/id.js'
import type { CompactionSpan, Message, Session } from './types.js'

/** 将线性消息列表规范化为单分支，保留消息 ID、内容及时间。 */
export const normalizeSession = (session: Session): Session =>
  session.rootMessageId !== undefined
    ? session
    : {
        ...session,
        rootMessageId: session.messages[0]?.id ?? null,
        messages: session.messages.map((message, index, messages) => ({
          ...message,
          parentId: messages[index - 1]?.id ?? null,
          selectedChildId: messages[index + 1]?.id,
        })),
      }

/** 展示内容与请求上下文共用当前选中的分支路径。 */
export const getVisibleMessages = (session: Session): Message[] => {
  if (session.rootMessageId === undefined) {
    return session.messages
  }
  const byId = new Map<string, Message>()
  for (let i = 0; i < session.messages.length; i++) {
    const message = session.messages[i]
    byId.set(message.id, message)
  }
  const path: Message[] = []
  let id = session.rootMessageId
  while (id) {
    const message = byId.get(id)
    if (!message) {
      break
    }
    path.push(message)
    byId.delete(id)
    id = message.selectedChildId ?? null
  }
  return path
}

/** 单个消息节点在其同一父节点下的全部兄弟版本 ID 列表及当前选中下标（0-based）。 */
export type MessageVersions = { ids: string[]; index: number }

type TopologyEntry = { id: string; key: string | null | undefined }
const versionTopologyCache = new WeakMap<ReadonlyMap<string, MessageVersions>, TopologyEntry[]>()

/** 一次遍历收集兄弟版本；流式正文更新仅变更末条内容而树拓扑未变时零分配复用旧 Map。 */
export const buildMessageVersions = (
  session: Session,
  previous: ReadonlyMap<string, MessageVersions>
): ReadonlyMap<string, MessageVersions> => {
  const messages = session.messages
  const isFlat = session.rootMessageId === undefined
  const prevTopology = versionTopologyCache.get(previous)
  if (prevTopology && prevTopology.length === messages.length) {
    let sameTopology = true
    for (let i = 0; i < messages.length; i++) {
      const message = messages[i]
      const key = isFlat ? message.id : message.parentId
      const prev = prevTopology[i]
      if (prev.id !== message.id || prev.key !== key) {
        sameTopology = false
        break
      }
    }
    if (sameTopology) {
      return previous
    }
  }

  const topology = new Array<TopologyEntry>(messages.length)
  const groups = new Map<string | null | undefined, string[]>()
  for (let i = 0; i < messages.length; i++) {
    const message = messages[i]
    const key = isFlat ? message.id : message.parentId
    topology[i] = { id: message.id, key }
    const ids = groups.get(key)
    if (ids) {
      ids.push(message.id)
    } else {
      groups.set(key, [message.id])
    }
  }

  const versions = new Map<string, MessageVersions>()
  let unchanged = previous.size === messages.length
  for (const ids of groups.values()) {
    const cachedIds = previous.get(ids[0])?.ids
    const stableIds =
      cachedIds?.length === ids.length && ids.every((id, index) => id === cachedIds[index])
        ? cachedIds
        : ids
    for (let index = 0; index < ids.length; index++) {
      const id = ids[index]
      const cached = previous.get(id)
      const version =
        cached?.ids === stableIds && cached.index === index ? cached : { ids: stableIds, index }
      versions.set(id, version)
      if (version !== cached) {
        unchanged = false
      }
    }
  }
  const result = unchanged ? previous : versions
  versionTopologyCache.set(result, topology)
  return result
}

/** 新消息挂在指定父节点下，并选择新分支；原节点与其后续对话保持不变。 */
export const appendBranch = (
  original: Session,
  parentId: string | null,
  messages: Message[]
): Session => {
  const session = normalizeSession(original)
  const first = messages[0]
  if (!first) {
    return session
  }
  return {
    ...session,
    rootMessageId: parentId === null ? first.id : session.rootMessageId,
    messages: [
      ...session.messages.map((message) =>
        message.id === parentId ? { ...message, selectedChildId: first.id } : message
      ),
      ...messages.map((message, index) => ({
        ...message,
        parentId: messages[index - 1]?.id ?? parentId,
        selectedChildId: messages[index + 1]?.id,
      })),
    ],
  }
}

/** 仅允许切换当前路径上某一节点的兄弟版本，恢复该版本已选中的后续分支。 */
export const selectVersion = (original: Session, messageId: string): Session => {
  const session = normalizeSession(original)
  const message = session.messages.find((item) => item.id === messageId)
  if (!message || !getVisibleMessages(session).some((item) => item.parentId === message.parentId)) {
    return original
  }
  return {
    ...session,
    rootMessageId: message.parentId === null ? message.id : session.rootMessageId,
    messages: session.messages.map((item) =>
      item.id === message.parentId ? { ...item, selectedChildId: message.id } : item
    ),
  }
}

const removeSubtrees = (
  session: Session,
  rootIdsToRemove: ReadonlySet<string>,
  resolvedParent: string | null,
  nextSelectedId: string,
  now: number
): { session: Session; removedCount: number } => {
  const childrenByParent = new Map<string, string[]>()
  for (const msg of session.messages) {
    if (msg.parentId) {
      const list = childrenByParent.get(msg.parentId)
      if (list) {
        list.push(msg.id)
      } else {
        childrenByParent.set(msg.parentId, [msg.id])
      }
    }
  }
  const removedIds = new Set<string>(rootIdsToRemove)
  const queue = Array.from(rootIdsToRemove)
  let head = 0
  while (head < queue.length) {
    const cur = queue[head++]
    const children = childrenByParent.get(cur)
    if (!children) {
      continue
    }
    for (const cid of children) {
      if (!removedIds.has(cid)) {
        removedIds.add(cid)
        queue.push(cid)
      }
    }
  }
  const surviving: Message[] = []
  for (const msg of session.messages) {
    if (removedIds.has(msg.id)) {
      continue
    }
    if (msg.id === resolvedParent) {
      surviving.push({ ...msg, selectedChildId: nextSelectedId })
    } else if (msg.selectedChildId && removedIds.has(msg.selectedChildId)) {
      surviving.push({ ...msg, selectedChildId: undefined })
    } else {
      surviving.push(msg)
    }
  }
  const nextRoot =
    resolvedParent === null || !session.rootMessageId || removedIds.has(session.rootMessageId)
      ? nextSelectedId
      : session.rootMessageId
  let nextCompactions = session.compactions
  let compactionsUpdatedAt = session.compactionsUpdatedAt
  if (session.compactions?.length) {
    const filtered = session.compactions.filter(
      (span) => !removedIds.has(span.startMessageId) && !removedIds.has(span.endMessageId)
    )
    if (filtered.length !== session.compactions.length) {
      nextCompactions = filtered.length > 0 ? filtered : undefined
      compactionsUpdatedAt = now
    }
  }
  return {
    session: {
      ...session,
      rootMessageId: nextRoot,
      messages: surviving,
      compactions: nextCompactions,
      compactionsUpdatedAt,
      updatedAt: now,
    },
    removedCount: removedIds.size,
  }
}

/** 递归删除指定兄弟分支及其子孙消息，自动切换至相邻保留分支并清理失效压缩跨度（同级版本数 < 2 时无操作）。 */
export const deleteBranch = (
  original: Session,
  targetMessageId: string,
  now = Date.now()
): { session: Session; removedCount: number } => {
  const session = normalizeSession(original)
  const validIds = new Set(session.messages.map((item) => item.id))
  const target = session.messages.find((item) => item.id === targetMessageId)
  if (!target) {
    return { session: original, removedCount: 0 }
  }
  const resolvedParent = target.parentId && validIds.has(target.parentId) ? target.parentId : null
  const siblings = session.messages.filter(
    (item) => (item.parentId && validIds.has(item.parentId) ? item.parentId : null) === resolvedParent
  )
  if (siblings.length < 2) {
    return { session: original, removedCount: 0 }
  }
  const targetIdx = siblings.findIndex((item) => item.id === targetMessageId)
  if (targetIdx < 0) {
    return { session: original, removedCount: 0 }
  }
  const fallbackId = targetIdx > 0 ? siblings[targetIdx - 1].id : siblings[targetIdx + 1].id
  return removeSubtrees(session, new Set([targetMessageId]), resolvedParent, fallbackId, now)
}

/** 仅保留指定兄弟分支（及其后代），批量裁剪同一父节点下所有其余冗余兄弟分支并清理失效压缩跨度。 */
export const pruneOtherBranches = (
  original: Session,
  keepMessageId: string,
  now = Date.now()
): { session: Session; removedCount: number } => {
  const session = normalizeSession(original)
  const validIds = new Set(session.messages.map((item) => item.id))
  const keep = session.messages.find((item) => item.id === keepMessageId)
  if (!keep) {
    return { session: original, removedCount: 0 }
  }
  const resolvedParent = keep.parentId && validIds.has(keep.parentId) ? keep.parentId : null
  const otherRoots = new Set(
    session.messages
      .filter(
        (item) =>
          (item.parentId && validIds.has(item.parentId) ? item.parentId : null) === resolvedParent &&
          item.id !== keepMessageId
      )
      .map((item) => item.id)
  )
  if (otherRoots.size === 0) {
    return { session: original, removedCount: 0 }
  }
  return removeSubtrees(session, otherRoots, resolvedParent, keepMessageId, now)
}

const BRANCH_SUFFIX_RE = /\s*·\s*(?:分支|Branch)(?:\s+\d+)?$/i

/** 生成不重复的分支标题，避免反复创建分支时出现「对话 · 分支 · 分支」叠层 */
export const makeUniqueBranchTitle = (
  sourceTitle: string,
  existingTitles: ReadonlySet<string>,
  untitledFallback: string,
  branchSuffix: string
): string => {
  const cleaned = sourceTitle.trim().replace(BRANCH_SUFFIX_RE, '').trim()
  const base = cleaned || untitledFallback
  const first = `${base} · ${branchSuffix}`
  if (!existingTitles.has(first)) {
    return first
  }
  let index = 2
  while (existingTitles.has(`${first} ${index}`)) {
    index += 1
  }
  return `${first} ${index}`
}

/**
 * 深拷贝完整会话作为独立分支：
 * - 所有消息与压缩块重新分配独立 ID，严格保持消息树分支拓扑与压缩记忆锚点一致；
 * - 复用本地附件 ID（删除任一分支时按引用计数安全清理，0 磁盘冗余拷贝）；
 * - 若源会话存在流式进行中的消息，在分支内规范为 stopped，避免分支卡死在假流式状态。
 */
export const cloneSessionAsBranch = (
  source: Session,
  existingTitles: ReadonlySet<string>,
  options: {
    untitledFallback: string
    branchSuffix: string
    now?: number
  }
): Session => {
  const now = options.now ?? Date.now()
  const idMap = new Map<string, string>()
  for (let i = 0; i < source.messages.length; i++) {
    idMap.set(source.messages[i].id, createId())
  }

  const remapOptionalId = (id: string | null | undefined): string | null | undefined => {
    if (id === null || id === undefined) {
      return id
    }
    return idMap.get(id) ?? id
  }

  const messages: Message[] = source.messages.map((msg) => {
    const newId = idMap.get(msg.id) ?? createId()
    const parentId = remapOptionalId(msg.parentId)
    const selectedChildId = msg.selectedChildId ? idMap.get(msg.selectedChildId) : undefined
    const branchFields = {
      ...(parentId !== undefined ? { parentId } : {}),
      ...(selectedChildId !== undefined ? { selectedChildId } : {}),
    }

    if (msg.role === 'user') {
      return {
        ...msg,
        ...branchFields,
        id: newId,
        files: msg.files.map((file) => ({ ...file })),
      }
    }

    const status = msg.status === 'pending' || msg.status === 'streaming' ? 'stopped' : msg.status
    const settled = settleReply(msg, status, now, msg.error)
    return {
      ...settled,
      ...branchFields,
      id: newId,
      status,
      blocks: settled.blocks.map((block) =>
        block.type === 'text' && block.citations
          ? { ...block, citations: block.citations.map((c) => ({ ...c })) }
          : { ...block }
      ),
      ...(msg.usage ? { usage: { ...msg.usage } } : {}),
      ...(msg.recalledMemory
        ? {
            recalledMemory: {
              ...msg.recalledMemory,
              roundNumbers: [...msg.recalledMemory.roundNumbers],
              spanTitles: [...msg.recalledMemory.spanTitles],
            },
          }
        : {}),
      ...(msg.error ? { error: { ...msg.error } } : {}),
    }
  })

  let compactions: CompactionSpan[] | undefined
  if (source.compactions && source.compactions.length > 0) {
    const remapped: CompactionSpan[] = []
    for (const span of source.compactions) {
      const startMessageId = idMap.get(span.startMessageId)
      const endMessageId = idMap.get(span.endMessageId)
      if (!startMessageId || !endMessageId) {
        continue
      }
      remapped.push({
        ...span,
        id: createId(),
        startMessageId,
        endMessageId,
        ...(span.keywords ? { keywords: [...span.keywords] } : {}),
        ...(span.docTypes ? { docTypes: { ...span.docTypes } } : {}),
      })
    }
    if (remapped.length > 0) {
      compactions = remapped
    }
  }

  const rootMessageId =
    source.rootMessageId === undefined
      ? undefined
      : source.rootMessageId === null
        ? null
        : (idMap.get(source.rootMessageId) ?? null)

  return {
    id: createId(),
    title: makeUniqueBranchTitle(
      source.title,
      existingTitles,
      options.untitledFallback,
      options.branchSuffix
    ),
    createdAt: now,
    updatedAt: now,
    messages,
    ...(rootMessageId !== undefined ? { rootMessageId } : {}),
    ...(compactions ? { compactions } : {}),
    ...(source.excludedHistoryImages
      ? { excludedHistoryImages: source.excludedHistoryImages.map((item) => ({ ...item })) }
      : {}),
    ...(source.compactionsUpdatedAt ? { compactionsUpdatedAt: source.compactionsUpdatedAt } : {}),
    ...(source.autoCompact !== undefined ? { autoCompact: source.autoCompact } : {}),
    ...(source.autoCompactNeedsConsent ? { autoCompactNeedsConsent: true } : {}),
  }
}
