/**
 * @fileoverview 历史会话增量合并规划与大文件分块字节比对服务。
 *
 * 模块职责：
 * - 基于父路径编号与节点完整语义内容构建跨会话共享路径字典，规划同名会话导入时的处置策略（`skip` 跳过、`extend` 原地扩展或 `fork` 另存分叉）；
 * - 在 `extend` 扩展合并时保留本机共有节点上的附件上传凭据、拒答标记、Token 用量、手工编辑记忆及排除标记；
 * - 提供事务外分块（1 MiB/块）逐字节比对两个 `Blob` 是否完全一致的 `sameFileContents`。
 *
 * 调用链与依赖：
 * - 上游：`../db.ts`（`mergeStaging` 调用 `planHistoryMerge` 与 `sameFileContents`）、`./importArchive.ts`（重复附件核验调用 `sameFileContents`）；
 * - 下游：`../branches.js`（`normalizeSession`）、`../types.js`。
 *
 * 核心约束与 IndexedDB 事务边界：
 * - `planHistoryMerge` 为纯同步确定性计算，不依赖归档重排后的数字消息 ID，且遇到环、断链或同路径重复节点（`ambiguous`）时保守降级为 `fork` 以防覆盖用户数据；
 * - `sameFileContents` 涉及异步 `Blob.slice().arrayBuffer()`，严禁在 IndexedDB `readwrite` 事务内调用，否则会导致事务自动提交或抛出 `TransactionInactiveError`。
 */
import { normalizeSession } from '../branches.js'
import type { CompactionSpan, Message, Session } from '../types.js'

/** 会话消息树的路径索引快照，记录每条唯一内容路径对应的节点、出现频次与歧义标记。 */
type Paths = {
  nodes: Map<number, Message>
  counts: Map<number, number>
  ambiguous: boolean
}

/**
 * 两棵树共享路径编号。父路径编号与本节点完整内容共同决定子路径，
 * 不依赖归档重新分配的数字 ID，也不会把分隔符或哈希碰撞当作相同内容。
 */
const indexPaths = (
  session: Session,
  keys: Map<string, number>,
  incomingIds?: ReadonlySet<string>
): Paths => {
  const messages = normalizeSession(session).messages
  const byId = new Map(messages.map((item) => [item.id, item]))
  const paths = new Map<string, number>()
  const counts = new Map<number, number>()
  const nodes = new Map<number, Message>()
  let ambiguous = byId.size !== messages.length
  for (const message of messages) {
    if (paths.has(message.id)) {
      continue
    }
    const pending: Message[] = []
    const seen = new Set<string>()
    let cursor: Message | undefined = message
    while (cursor && !paths.has(cursor.id)) {
      if (seen.has(cursor.id) || (cursor.parentId && !byId.has(cursor.parentId))) {
        return { nodes, counts, ambiguous: true }
      }
      seen.add(cursor.id)
      pending.push(cursor)
      cursor = cursor.parentId ? byId.get(cursor.parentId) : undefined
    }
    let parent = cursor ? (paths.get(cursor.id) ?? 0) : 0
    for (let i = pending.length - 1; i >= 0; i--) {
      const item = pending[i]
      const key = JSON.stringify(
        item.role === 'user'
          ? [
              parent,
              item.role,
              item.content,
              item.files.map((f) => [
                // 重新导出后归档使用本地 ID。只有原始归档再次到来时才需要别名。
                f.archiveSourceId && incomingIds?.has(f.archiveSourceId) && !incomingIds.has(f.id)
                  ? f.archiveSourceId
                  : f.id,
                f.name,
                f.size,
                f.isImage,
              ]),
            ]
          : [
              parent,
              item.role,
              item.blocks
                .filter((b) => b.type === 'text')
                .map((b) => [b.text, Boolean(b.isTemplate)]),
            ]
      )
      const path = keys.get(key) ?? keys.size + 1
      keys.set(key, path)
      paths.set(item.id, path)
      if (nodes.has(path)) {
        ambiguous = true
      }
      counts.set(path, (counts.get(path) ?? 0) + 1)
      nodes.set(path, item)
      parent = path
    }
  }
  return { nodes, counts, ambiguous: ambiguous || paths.size !== messages.length }
}

/** 同 ID 会话的增量合并执行计划：`skip` 无新增内容、`fork` 存在冲突需分叉、`extend` 远端为本地严格超集可原地扩展。 */
type MergePlan =
  | { kind: 'skip' | 'fork' }
  | {
      kind: 'extend'
      session: Session
      sharedIds: Set<string>
      sharedFiles: Map<string, string>
      /** 本次从归档追加（非本机原有）的记忆块 ID，供附件碰撞改号后定向重写分类索引。 */
      appendedCompactionIds: Set<string>
    }

/** 判断树 `a` 是否包含树 `b` 中不存在或出现次数更多的消息路径。 */
const hasExtra = (a: Paths, b: Paths): boolean => {
  for (const [path, count] of a.counts) {
    if (count > (b.counts.get(path) ?? 0)) {
      return true
    }
  }
  return false
}

/**
 * 对比本地既有会话与待导入同 ID 会话的消息树结构，生成无损增量合并方案（`skip` / `extend` / `fork`）。
 */
export const planHistoryMerge = (existing: Session, incoming: Session): MergePlan => {
  const keys = new Map<string, number>()
  const incomingIds = new Set<string>()
  for (const message of incoming.messages) {
    if (message.role === 'user') {
      for (const file of message.files) {
        incomingIds.add(file.id)
      }
    }
  }
  const local = indexPaths(existing, keys, incomingIds)
  const remote = indexPaths(incoming, keys)
  if (!hasExtra(remote, local)) {
    return { kind: 'skip' }
  }
  if (hasExtra(local, remote) || local.ambiguous || remote.ambiguous) {
    return { kind: 'fork' }
  }
  const ids = new Map<string, string>()
  const shared = new Map<string, Message>()
  const sharedFiles = new Map<string, string>()
  for (const [path, old] of local.nodes) {
    const next = remote.nodes.get(path)
    if (!next) {
      return { kind: 'fork' }
    }
    if (old.role === 'user' && next.role === 'user') {
      for (const [index, file] of old.files.entries()) {
        sharedFiles.set(file.id, next.files[index].id)
      }
    }
    ids.set(old.id, next.id)
    shared.set(next.id, old)
  }
  const compactions: CompactionSpan[] = []
  for (const span of existing.compactions ?? []) {
    const startMessageId = ids.get(span.startMessageId)
    const endMessageId = ids.get(span.endMessageId)
    if (!startMessageId || !endMessageId) {
      return { kind: 'fork' }
    }
    compactions.push({ ...span, startMessageId, endMessageId })
  }
  // 已有本机记忆（包括停用或手工编辑）时，只有完全落在新增节点里的记忆可以追加。
  const localSpanIds = new Set(compactions.map((span) => span.id))
  const appendedCompactionIds = new Set<string>()
  for (const span of incoming.compactions ?? []) {
    if (!localSpanIds.size || (!shared.has(span.startMessageId) && !localSpanIds.has(span.id))) {
      compactions.push(span)
      appendedCompactionIds.add(span.id)
    }
  }
  // 保留本机公共节点的附件绑定、拒答状态、用量等归档中没有的信息。
  const report = existing.compactionReport
  const reportEnd = report && ids.get(report.endMessageId)
  const messages = incoming.messages.map((next) => {
    const old = shared.get(next.id)
    if (!old) {
      return next
    }
    const common = {
      ...old,
      id: next.id,
      parentId: next.parentId,
      selectedChildId: next.selectedChildId,
    }
    if (common.role === 'user' && next.role === 'user') {
      common.files = common.files.map((file, i) =>
        next.files[i].excludeFromMemory ? { ...file, excludeFromMemory: true } : file
      )
    }
    return common
  })
  return {
    kind: 'extend',
    sharedIds: new Set(shared.keys()),
    sharedFiles,
    appendedCompactionIds,
    session: {
      ...incoming,
      messages,
      ...(existing.excludedHistoryImages
        ? { excludedHistoryImages: existing.excludedHistoryImages }
        : {}),
      ...(report && reportEnd
        ? {
            compactionReport: {
              ...report,
              endMessageId: reportEnd,
              failures: report.failures.flatMap((entry) => {
                const startMessageId = ids.get(entry.startMessageId)
                const endMessageId = ids.get(entry.endMessageId)
                return startMessageId && endMessageId
                  ? [{ ...entry, startMessageId, endMessageId }]
                  : []
              }),
            },
          }
        : {}),
      ...(existing.archiveForkIds ? { archiveForkIds: existing.archiveForkIds } : {}),
      ...(existing.pinnedAt && !incoming.pinnedAt ? { pinnedAt: existing.pinnedAt } : {}),
      ...(existing.autoCompact !== undefined
        ? {
            autoCompact: existing.autoCompact,
            autoCompactNeedsConsent: existing.autoCompactNeedsConsent,
          }
        : {}),
      ...(compactions.length ? { compactions } : {}),
      ...(existing.compactionsUpdatedAt
        ? {
            compactionsUpdatedAt: Math.max(
              existing.compactionsUpdatedAt,
              incoming.compactionsUpdatedAt ?? 0
            ),
          }
        : {}),
    },
  }
}

/** Blob 异步读取不能放在 IndexedDB 写事务中。按块逐字节比较，文件再大也无需一次展开。 */
export const sameFileContents = async (a: Blob, b: Blob, signal?: AbortSignal) => {
  if (a.size !== b.size) {
    return false
  }
  const chunk = 1024 * 1024
  for (let offset = 0; offset < a.size; offset += chunk) {
    signal?.throwIfAborted()
    const left = new Uint8Array(await a.slice(offset, offset + chunk).arrayBuffer())
    const right = new Uint8Array(await b.slice(offset, offset + chunk).arrayBuffer())
    for (let i = 0; i < left.length; i++) {
      if (left[i] !== right[i]) {
        return false
      }
    }
  }
  return true
}
