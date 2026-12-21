/**
 * @fileoverview 归档扩展字段中的非破坏性上下文压缩记忆（`nuwa_compactions`）读写与锚点校验。
 *
 * 模块职责：
 * - 在导入阶段对归档会话 JSON 中的 `nuwa_compactions`、`nuwa_compactions_updated_at` 与 `nuwa_auto_compact` 做白名单容错解析；
 * - 利用迭代式 DFS 区间树编号（Euler Tour `start` / `end`）验证压缩块起止锚点在还原后的分支树上是否严格满足祖先-后代关系及轮数边界；
 * - 在完整备份导出阶段将本地消息 ID 映射为归档内的连续数字编号（`1..n`）写出。
 *
 * 调用链与依赖：
 * - 上游：`schema.ts`（`readSessionFile` 调用 `readArchiveMemory`）、`toLocal.ts`（`toLocalSession` 调用 `restoreMemory`）、`toArchive.ts`（`toSessionFile` 调用 `archiveMemory`）；
 * - 下游：`../types.js`（`CompactionSpan`、`Message`、`Session`）、`./format.js`（`SessionFile`）。
 *
 * 核心约束：
 * - 扩展记忆属于可选增强元数据：单条损坏或跨分支失锚的压缩块静默丢弃，绝不阻断会话正文导入；
 * - 外部归档带入 `nuwa_auto_compact: true` 时必须同时置位 `autoCompactNeedsConsent: true`，未经本机用户显式授权不得自动向平台发起压缩请求。
 */
import type { CompactionSpan, Message, Session } from '../types.js'
import type { SessionFile } from './format.js'

const count = (value: unknown): value is number =>
  typeof value === 'number' && Number.isSafeInteger(value) && value >= 0

const validText = (value: unknown, limit: number): value is string =>
  typeof value === 'string' && value.length <= limit && value.trim().length > 0

const VALID_DOC_TYPE_RE = /^(?:rule_or_persona|reference|one_off|rule_replace:[^\s"']{1,200})$/

const readFormatFingerprint = (raw: unknown) => {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    return undefined
  }
  const input = raw as Record<string, unknown>
  const result = {
    ...(input.heading === true ? { heading: true } : {}),
    ...(input.list === true ? { list: true } : {}),
    ...(input.table === true ? { table: true } : {}),
    ...(input.fencedCode === true ? { fencedCode: true } : {}),
    ...(input.mermaid === true ? { mermaid: true } : {}),
    ...(input.latex === true ? { latex: true } : {}),
  }
  return Object.keys(result).length > 0 ? result : undefined
}

const readDocTypes = (raw: unknown): Record<string, string> | undefined => {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    return undefined
  }
  const out: Record<string, string> = {}
  let entries = 0
  for (const [key, val] of Object.entries(raw as Record<string, unknown>)) {
    if (entries >= 64) {
      break
    }
    if (validText(key, 256) && typeof val === 'string' && VALID_DOC_TYPE_RE.test(val.trim())) {
      out[key.trim()] = val.trim()
      entries += 1
    }
  }
  return entries > 0 ? out : undefined
}

/** 白名单读取可选扩展。丢弃损坏的摘要时仍保留会话原文。 */
export const readArchiveMemory = (source: Record<string, unknown>) => {
  const result: CompactionSpan[] = []
  const seen = new Set<string>()
  if (Array.isArray(source.nuwa_compactions)) {
    for (const raw of source.nuwa_compactions) {
      if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
        continue
      }
      const m = raw as Record<string, unknown>
      if (
        !validText(m.id, 256) ||
        seen.has(m.id) ||
        !validText(m.startMessageId, 16) ||
        !validText(m.endMessageId, 16) ||
        !/^\d+$/.test(m.startMessageId) ||
        !/^\d+$/.test(m.endMessageId) ||
        !validText(m.title, 1024) ||
        !validText(m.summary, 128 * 1024) ||
        !count(m.coveredRounds) ||
        m.coveredRounds < 1 ||
        !count(m.originalTokensEstimate) ||
        !count(m.summaryTokensEstimate) ||
        !count(m.createdAt)
      ) {
        continue
      }
      seen.add(m.id)
      const keywords = Array.isArray(m.keywords)
        ? m.keywords.filter((word): word is string => validText(word, 128)).slice(0, 128)
        : []
      const docTypes = readDocTypes(m.docTypes)
      const formatFingerprint = readFormatFingerprint(m.formatFingerprint)
      result.push({
        id: m.id,
        title: m.title,
        summary: m.summary,
        startMessageId: m.startMessageId,
        endMessageId: m.endMessageId,
        coveredRounds: m.coveredRounds,
        originalTokensEstimate: m.originalTokensEstimate,
        summaryTokensEstimate: m.summaryTokensEstimate,
        createdAt: m.createdAt,
        updatedAt: count(m.updatedAt) ? m.updatedAt : m.createdAt,
        source: m.source === 'auto' ? 'auto' : 'manual',
        ...(keywords.length ? { keywords } : {}),
        ...(docTypes ? { docTypes } : {}),
        ...(formatFingerprint ? { formatFingerprint } : {}),
        ...(m.disabled === true ? { disabled: true } : {}),
        ...(m.editedByUser === true ? { editedByUser: true } : {}),
      })
    }
  }
  return {
    ...(result.length ? { nuwa_compactions: result } : {}),
    ...(count(source.nuwa_compactions_updated_at)
      ? { nuwa_compactions_updated_at: source.nuwa_compactions_updated_at }
      : {}),
    ...(typeof source.nuwa_auto_compact === 'boolean'
      ? { nuwa_auto_compact: source.nuwa_auto_compact }
      : {}),
  }
}

/** 消息树 DFS 区间锚点：利用先序 `start` 与后序 `end` 序号在 O(1) 时间内判定祖先关系。 */
type Anchor = {
  role: Message['role']
  depth: number
  start: number
  end: number
  children: Anchor[]
}

/** 已校验的消息树按父节点在前排列。迭代编号让分支祖先关系可以直接比较。 */
const indexAnchors = (messages: Message[]) => {
  const anchors = new Map<string, Anchor>()
  const stack: Anchor[] = []
  for (const message of messages) {
    const parent = message.parentId && anchors.get(message.parentId)
    const node: Anchor = {
      role: message.role,
      depth: parent ? parent.depth + 1 : 0,
      start: 0,
      end: 0,
      children: [],
    }
    anchors.set(message.id, node)
    if (parent) {
      parent.children.push(node)
    } else {
      stack.push(node)
    }
  }
  let sequence = 0
  while (stack.length) {
    const node = stack.pop()
    if (!node) {
      break
    }
    if (node.start) {
      node.end = ++sequence
    } else {
      node.start = ++sequence
      stack.push(node)
      for (const child of node.children) {
        stack.push(child)
      }
    }
  }
  return anchors
}

/**
 * 在消息树构建完成后校验并还原压缩记忆与自动压缩偏好，过滤起止角色不符或跨分支失锚的无效区间。
 */
export const restoreMemory = (file: SessionFile, messages: Message[]): Partial<Session> => {
  const anchors = file.nuwa_compactions?.length ? indexAnchors(messages) : undefined
  const compactions = file.nuwa_compactions?.filter((span) => {
    const start = anchors?.get(span.startMessageId)
    const end = anchors?.get(span.endMessageId)
    return (
      start?.role === 'user' &&
      end?.role === 'assistant' &&
      start.start < end.start &&
      start.end > end.end &&
      span.coveredRounds <= (end.depth - start.depth + 1) / 2
    )
  })
  return {
    ...(compactions?.length ? { compactions } : {}),
    ...(file.nuwa_compactions_updated_at !== undefined
      ? { compactionsUpdatedAt: file.nuwa_compactions_updated_at }
      : {}),
    // 归档记录原偏好。自动发送至平台压缩需本机授权。
    ...(file.nuwa_auto_compact !== undefined
      ? {
          autoCompact: file.nuwa_auto_compact,
          ...(file.nuwa_auto_compact ? { autoCompactNeedsConsent: true } : {}),
        }
      : {}),
  }
}

/** 本机完整备份才含记忆正文。编号必须与当前归档中的实际消息编号一致。 */
export const archiveMemory = (session: Session, ids: ReadonlyMap<string, number>) => {
  const spans = session.compactions?.flatMap((m) => {
    const start = ids.get(m.startMessageId)
    const end = ids.get(m.endMessageId)
    if (start === undefined || end === undefined) {
      return []
    }
    return [
      {
        id: m.id,
        startMessageId: String(start),
        endMessageId: String(end),
        title: m.title,
        summary: m.summary,
        coveredRounds: m.coveredRounds,
        originalTokensEstimate: m.originalTokensEstimate,
        summaryTokensEstimate: m.summaryTokensEstimate,
        createdAt: m.createdAt,
        updatedAt: m.updatedAt,
        source: m.source,
        ...(m.keywords?.length ? { keywords: m.keywords } : {}),
        ...(m.docTypes && Object.keys(m.docTypes).length > 0 ? { docTypes: m.docTypes } : {}),
        ...(m.formatFingerprint && Object.values(m.formatFingerprint).some(Boolean)
          ? { formatFingerprint: m.formatFingerprint }
          : {}),
        ...(m.editedByUser ? { editedByUser: true } : {}),
        ...(m.disabled ? { disabled: true } : {}),
      },
    ]
  })
  return {
    ...(spans?.length ? { nuwa_compactions: spans } : {}),
    ...(session.compactionsUpdatedAt !== undefined
      ? { nuwa_compactions_updated_at: session.compactionsUpdatedAt }
      : {}),
    ...(session.autoCompact !== undefined ? { nuwa_auto_compact: session.autoCompact } : {}),
  }
}
