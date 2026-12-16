import { normalizeSession } from '../branches.js'
import type { Message, Session } from '../types.js'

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

type MergePlan =
  | { kind: 'skip' | 'fork' }
  | { kind: 'extend'; session: Session; sharedIds: Set<string>; sharedFiles: Map<string, string> }

const hasExtra = (a: Paths, b: Paths): boolean => {
  for (const [path, count] of a.counts) {
    if (count > (b.counts.get(path) ?? 0)) {
      return true
    }
  }
  return false
}

export const planHistoryMerge = (
  existing: Session,
  incoming: Session
): MergePlan => {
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
  const compactions = []
  for (const span of existing.compactions ?? []) {
    const startMessageId = ids.get(span.startMessageId)
    const endMessageId = ids.get(span.endMessageId)
    if (!startMessageId || !endMessageId) {
      return { kind: 'fork' }
    }
    compactions.push({ ...span, startMessageId, endMessageId })
  }
  // 保留本机公共节点的附件绑定、拒答状态、用量等归档中没有的信息。
  const report = existing.compactionReport
  const reportEnd = report && ids.get(report.endMessageId)
  const messages = incoming.messages.map((next) => {
    const old = shared.get(next.id)
    return old
      ? { ...old, id: next.id, parentId: next.parentId, selectedChildId: next.selectedChildId }
      : next
  })
  return {
    kind: 'extend',
    sharedIds: new Set(shared.keys()),
    sharedFiles,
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
      ...(existing.autoCompact !== undefined ? { autoCompact: existing.autoCompact } : {}),
      ...(compactions.length ? { compactions } : {}),
      ...(existing.compactionsUpdatedAt
        ? { compactionsUpdatedAt: existing.compactionsUpdatedAt }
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
