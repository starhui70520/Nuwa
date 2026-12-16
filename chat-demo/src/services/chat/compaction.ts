import { createId } from '../../utils/id.js'
import { streamRankAICompaction } from '../api/client.js'
import type { MessageParam, MessageStreamEvent, MessageUsage, StopReason } from '../api/types.js'
import { RANKAI_MODEL } from '../settings.js'
import { getContextRounds, getReplyText } from './reply.js'
import type {
  AssistantMessage,
  CompactionFailure,
  CompactionSource,
  CompactionSpan,
  FileAttachment,
  Message,
  Session,
  UserMessage,
} from './types.js'

/** 自动压缩时保护的最近原文轮数，确保文风、语气与近期细节原汁原味 */
export const PROTECTED_TAIL_ROUNDS = 8
/** 未压缩轮数达到该值时自动触发一次区块级 Compaction（兼顾 Prefix Cache 命中率） */
export const AUTO_COMPACT_UNCOMPACTED_ROUNDS = 20
/** 上下文输入 Token 达到该阈值时自动触发首次区块级 Compaction */
export const AUTO_COMPACT_TOKEN_THRESHOLD = 28_000
/** 已有阶段记忆后，按未压缩新增区间的增量 Token 触发，避免长会话每 6–8 轮高频反复压缩 */
export const AUTO_COMPACT_INCREMENTAL_TOKEN_THRESHOLD = 24_000
/** 极端超长上下文安全兜底阈值 */
export const AUTO_COMPACT_EMERGENCY_TOTAL_TOKENS = 64_000
/** 1M 通道回落退出迟滞阈值（低于 27k 自动恢复正常扩展模式） */
export const PROACTIVE_1M_RELEASE_TOKEN_THRESHOLD = 27_000
/** 自动压缩单次至少需要折叠的轮数，避免频繁碎块打碎缓存 */
const AUTO_MIN_COMPACTABLE_ROUNDS = 10
const AUTO_EMERGENCY_MIN_COMPACTABLE_ROUNDS = 6
/** 压缩块保活规则/参考附件上限与体积边界 */
export const MAX_CARRIED_COMPACTION_DOCS = 4
export const MAX_CARRIED_COMPACTION_IMAGES = 6
export const MAX_CARRIED_PLAIN_TEXT_DOC_BYTES = 40 * 1024
export const MAX_CARRIED_RULE_TEXT_DOC_BYTES = 80 * 1024
export const MAX_CARRIED_RICH_DOC_BYTES = 5 * 1024 * 1024
export const MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE = 6_000
export const MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK = 16_000

const RULE_ATTACHMENT_SIGNAL_RE =
  /格式|规则|要求|设定|人设|模板|注意事项|禁忌|文风|字数|环境描写|对话|提示词|指令|世界观|角色卡|背景|大纲|禁止|必须|不要|切记|规范|遵守|strict|rule|format|prompt|style|guideline/i
const RULE_REPLY_ACK_RE =
  /明白|收到|好的|严格遵守|严格按照|遵循|按照.{0,8}格式|记住|规则|要求|设定|环境描写|已了解/
const PLAIN_TEXT_DOC_EXTS = new Set([
  'txt', 'md', 'markdown', 'mkd', 'json', 'json5', 'jsonl', 'csv', 'tsv',
  'yaml', 'yml', 'toml', 'ini', 'cfg', 'conf', 'log', 'xml', 'html', 'htm',
  'srt', 'vtt', 'rst', 'adoc', 'org',
])
/** 单次压缩区块的最大轮数上限，保持高信息密度，避免单块压入过多章节丢失细节 */
const MAX_COMPACT_ROUNDS_PER_SPAN = 25
/** 单次压缩区块的最大估算 Token 上限（按 0.65 校准后对应约 4 万汉字） */
const MAX_COMPACT_TOKENS_PER_SPAN = 26_000
/** 手动批量追赶时，每块的最大轮数与估算 Token 上限（对应约 4.9 万汉字） */
const BATCH_MAX_ROUNDS_PER_SPAN = 40
const BATCH_MAX_TOKENS_PER_SPAN = 32_000
/** 手动触发时，对话较短也至少保留的近期原文轮数 */
const MANUAL_MIN_TAIL_ROUNDS = 2
/** 手动触发最少可折叠轮数 */
const MANUAL_MIN_COMPACTABLE_ROUNDS = 2
/** 传递给压缩提示词的既有记忆条数上限，避免超长对话几十段摘要把请求撑爆 */
const MAX_PREVIOUS_SUMMARIES_IN_PROMPT = 3
/** 交接记忆总字数上限，防止超长会话撑卡输入框或超窗 */
const MAX_HANDOFF_CHARS = 36_000
/** 交接记忆保留的近期原文轮数 */
const HANDOFF_TAIL_ROUNDS_WITH_MEMORY = 4
const HANDOFF_TAIL_ROUNDS_NO_MEMORY = 6
/** 服务端历史 usage 远低于本地还原后投影估算时的失效阈值（兼容旧版本已还原会话） */
const STALE_USAGE_RATIO_THRESHOLD = 0.3

export type CompactionOutcomeStatus =
  | 'success'
  | 'partial'
  | 'empty'
  | 'busy'
  | 'aborted'
  | 'failed'

export type CompactionOutcome = {
  status: CompactionOutcomeStatus
  succeeded: number
  failed: number
  total: number
  errorCode?: number
  errorMessage?: string
}

type ConversationScene = 'creative' | 'general'

const CREATIVE_SCENE_RE =
  /角色扮演|扮演|人设|世界观|小说|剧情|伏笔|口癖|第一章|第一卷|章节|主控|设定|修仙|穿越|重生|「[^」]{2,}」|『[^』]{2,}』|(?:他|她)[^。\n]{0,12}(?:说道|低声|轻笑|皱眉|冷声|问道)/

/** 纯本地轻量场景识别：自动区分「写作/角色扮演」与「通用/工作/问答」对话，支持继承会话级创作场景 */
const detectConversationScene = (
  rounds: [UserMessage, AssistantMessage][],
  sessionRounds?: [UserMessage, AssistantMessage][],
  activeCompactions?: ResolvedCompaction[]
): ConversationScene => {
  const scoreSample = (sample: [UserMessage, AssistantMessage][]): number => {
    let score = 0
    const headCount = Math.min(sample.length, 6)
    for (let i = 0; i < headCount; i++) {
      const [user, reply] = sample[i]
      const matches = `${user.content}\n${getReplyText(reply)}`.match(
        new RegExp(CREATIVE_SCENE_RE.source, 'g')
      )
      if (matches) {
        score += matches.length
        if (score >= 3) {return score}
      }
    }
    if (sample.length > headCount) {
      const tailStart = Math.max(headCount, sample.length - 4)
      for (let i = tailStart; i < sample.length; i++) {
        const [user, reply] = sample[i]
        const matches = `${user.content}\n${getReplyText(reply)}`.match(
          new RegExp(CREATIVE_SCENE_RE.source, 'g')
        )
        if (matches) {
          score += matches.length
          if (score >= 3) {return score}
        }
      }
    }
    return score
  }

  if (scoreSample(rounds) >= 3) {
    return 'creative'
  }
  if (activeCompactions?.some((item) => item.span.title.includes('剧情记忆'))) {
    return 'creative'
  }
  if (sessionRounds && sessionRounds !== rounds && scoreSample(sessionRounds) >= 3) {
    return 'creative'
  }
  return 'general'
}

const COMPACTION_SYSTEM_PROMPT_CREATIVE = `你是一位专业的小说编辑与剧情档案员，擅长为长篇写作与角色扮演整理高保真、低幻觉的记忆档案。
你必须严格遵守以下规则：
1. 忠实原文：严禁编造、脑补对话中未发生的事件、台词或心理活动。
2. 保留专有名词：所有人名、昵称、地名、组织、招式、道具、特定称呼与角色口癖必须原样保留。
3. 硬性规则零损耗：用户提出的任何格式规范、对话排版、环境/心理描写要求、字数或次数限制、人称视角、写作禁忌及附件中的规则，无论出现在开篇还是对话中途，必须逐条原样保留，严禁省略、合并或模糊概括。
4. 增量不重复（硬性规则除外）：若提供了既有记忆，剧情与状态仅总结本次新增片段，不要重复抄写未变化剧情；但本段出现或重申的任何格式、篇幅、禁忌等硬性写作约束仍须完整保留。
5. 直接输出记忆档案正文，不要输出任何开场白或元解释。`

const COMPACTION_SYSTEM_PROMPT_GENERAL = `你是一位严谨的对话上下文整理助手，擅长为长对话（日常咨询、学习、分析、技术协作等）提炼高保真、低冗余的阶段记忆。
你必须严格遵守以下规则：
1. 忠实原文：严禁编造对话中未出现的结论、数字、参数或事实。
2. 硬性规则零损耗：人名、项目名、文件路径、代码标识、明确的数字/日期、输出格式规范、字数/次数约束及附件里的要求，无论出现在开篇还是中途，必须逐条原样保留。
3. 增量不重复（硬性规范除外）：若提供了既有记忆，仅总结本次新增片段，不要重复抄写未变化内容；但本段出现或重申的输出格式与硬性约束必须完整保留。
4. 高信息密度：删去客套寒暄与重复解释，保留目标、已定结论、关键依据与待办事项。
5. 直接输出整理后的正文，不要输出任何开场白或元解释。`

/** 快速中英文 Token 估算（CJK 字符按 0.65 token、其余按 0.3 token 粗估） */
export const estimateTextTokens = (text: string): number => {
  if (!text) {
    return 0
  }
  let cjk = 0
  let other = 0
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i)
    if (
      (code >= 0x4e00 && code <= 0x9fff) ||
      (code >= 0x3400 && code <= 0x4dbf) ||
      (code >= 0x3000 && code <= 0x303f) ||
      (code >= 0xff00 && code <= 0xffef)
    ) {
      cjk += 1
    } else {
      other += 1
    }
  }
  return Math.max(1, Math.ceil(cjk * 0.65 + other * 0.3))
}

export const measuredInputTokens = (usage?: MessageUsage): number | undefined => {
  if (!usage) {
    return undefined
  }
  const total = (usage.input_tokens ?? 0) + (usage.cache_creation_input_tokens ?? 0)
    + (usage.cache_read_input_tokens ?? 0)
  return Number.isFinite(total) && total > 0 ? total : undefined
}

const estimateRoundTokens = ([user, reply]: [UserMessage, AssistantMessage]): number =>
  estimateTextTokens(user.content) + estimateTextTokens(getReplyText(reply)) + 16

export type ResolvedCompaction = {
  span: CompactionSpan
  startRoundIndex: number
  endRoundIndex: number
}

/**
 * 树状分支感知的压缩块解析：
 * 只有起止消息 ID 同时落在当前活跃分支路径上的压缩块才会生效，
 * 从而天然实现平行剧情分支之间的记忆隔离；若存在嵌套/重叠，优先保留更外层或更新的块。
 */
export const resolveActiveCompactions = (
  rounds: [UserMessage, AssistantMessage][],
  compactions?: CompactionSpan[]
): ResolvedCompaction[] => {
  if (!compactions || compactions.length === 0 || rounds.length === 0) {
    return []
  }
  const userIndexById = new Map<string, number>()
  const replyIndexById = new Map<string, number>()
  for (let i = 0; i < rounds.length; i++) {
    userIndexById.set(rounds[i][0].id, i)
    replyIndexById.set(rounds[i][1].id, i)
  }

  const matched: ResolvedCompaction[] = []
  for (const span of compactions) {
    if (span.disabled) {
      continue
    }
    const startRoundIndex = userIndexById.get(span.startMessageId)
    const endRoundIndex = replyIndexById.get(span.endMessageId)
    if (
      startRoundIndex !== undefined &&
      endRoundIndex !== undefined &&
      startRoundIndex <= endRoundIndex
    ) {
      matched.push({ span, startRoundIndex, endRoundIndex })
    }
  }
  if (matched.length <= 1) {
    return matched
  }

  // 起点升序 -> 覆盖跨度降序（优先外层合并块）-> 更新时间降序
  matched.sort((a, b) => {
    if (a.startRoundIndex !== b.startRoundIndex) {
      return a.startRoundIndex - b.startRoundIndex
    }
    const lenA = a.endRoundIndex - a.startRoundIndex
    const lenB = b.endRoundIndex - b.startRoundIndex
    if (lenA !== lenB) {
      return lenB - lenA
    }
    return b.span.updatedAt - a.span.updatedAt
  })

  const active: ResolvedCompaction[] = []
  let coveredUntil = -1
  for (const item of matched) {
    if (item.startRoundIndex > coveredUntil) {
      active.push(item)
      coveredUntil = item.endRoundIndex
    }
  }
  return active
}

/**
 * 解析当前活跃分支上被标记为「停用（不使用）」的历史记忆块，
 * 供 UI 展示恢复入口以及在用户再次点击「立即整理」前弹出覆盖确认。
 */
export const resolveDisabledCompactions = (
  rounds: [UserMessage, AssistantMessage][],
  compactions?: CompactionSpan[]
): ResolvedCompaction[] => {
  if (!compactions || compactions.length === 0 || rounds.length === 0) {
    return []
  }
  const userIndexById = new Map<string, number>()
  const replyIndexById = new Map<string, number>()
  for (let i = 0; i < rounds.length; i++) {
    userIndexById.set(rounds[i][0].id, i)
    replyIndexById.set(rounds[i][1].id, i)
  }
  const disabled: ResolvedCompaction[] = []
  for (const span of compactions) {
    if (!span.disabled) {
      continue
    }
    const startRoundIndex = userIndexById.get(span.startMessageId)
    const endRoundIndex = replyIndexById.get(span.endMessageId)
    if (
      startRoundIndex !== undefined &&
      endRoundIndex !== undefined &&
      startRoundIndex <= endRoundIndex
    ) {
      disabled.push({ span, startRoundIndex, endRoundIndex })
    }
  }
  disabled.sort((a, b) => a.startRoundIndex - b.startRoundIndex || b.span.updatedAt - a.span.updatedAt)
  return disabled
}

export type ProjectedContextItem =
  | { type: 'compaction'; span: CompactionSpan; carriedFiles?: FileAttachment[] }
  | { type: 'round'; user: UserMessage; reply: AssistantMessage }

type CarriedAttachmentCandidate = {
  spanIndex: number
  roundIndex: number
  fileOrder: number
  priority: number
  file: FileAttachment
}

const attachmentExtLower = (name: string): string => {
  const dot = name.lastIndexOf('.')
  return dot >= 0 && dot < name.length - 1 ? name.slice(dot + 1).toLowerCase() : ''
}

const attachmentDedupKey = (file: FileAttachment): string =>
  file.serverId && file.serverIdScope && (!file.expiresAt || file.expiresAt > Date.now())
    ? JSON.stringify([file.serverIdScope, file.serverId])
    : 'local:' + file.id

const isEligibleCarriedDoc = (file: FileAttachment, priority: number): boolean => {
  if (!Number.isFinite(file.size) || file.size <= 0) {
    return false
  }
  const ext = attachmentExtLower(file.name)
  if (PLAIN_TEXT_DOC_EXTS.has(ext)) {
    const limit = priority >= 3 ? MAX_CARRIED_RULE_TEXT_DOC_BYTES : MAX_CARRIED_PLAIN_TEXT_DOC_BYTES
    return file.size <= limit
  }
  return file.size <= MAX_CARRIED_RICH_DOC_BYTES
}

export const selectCarriedAttachmentsBySpan = (
  rounds: [UserMessage, AssistantMessage][],
  active: ResolvedCompaction[],
  currentFiles: FileAttachment[] = []
): Map<number, FileAttachment[]> => {
  const result = new Map<number, FileAttachment[]>()
  if (active.length === 0 || rounds.length === 0) {return result}
  const covered = new Uint8Array(rounds.length)
  for (const span of active) {
    covered.fill(1, span.startRoundIndex, span.endRoundIndex + 1)
  }
  // 保留本轮明确指定的每个附件，压缩段不再重复携带未压缩轮次或本轮已带的同一原件。
  const explicitIds = new Set(currentFiles.map((file) => file.id))
  const explicitKeys = new Set(currentFiles.map(attachmentDedupKey))
  for (let index = 0; index < rounds.length; index++) {
    if (!covered[index]) {
      for (const file of rounds[index][0].files) {
        explicitIds.add(file.id)
        explicitKeys.add(attachmentDedupKey(file))
      }
    }
  }
  const dedupedDocs = new Map<string, CarriedAttachmentCandidate>()
  const dedupedImgs = new Map<string, CarriedAttachmentCandidate>()

  for (let spanIndex = 0; spanIndex < active.length; spanIndex++) {
    const resolved = active[spanIndex]
    const upper = Math.min(resolved.endRoundIndex, rounds.length - 1)
    for (let rIdx = resolved.startRoundIndex; rIdx <= upper; rIdx++) {
      const [user, reply] = rounds[rIdx]
      const files = user.files
      if (!files || files.length === 0) {continue}
      const qTrim = user.content.trim()
      const replyHead = getReplyText(reply).trim().slice(0, 320)
      let roundPriority = 1
      if (RULE_ATTACHMENT_SIGNAL_RE.test(qTrim)) {
        roundPriority = 3
      } else if (rIdx < 3) {
        roundPriority = 2
      } else if (qTrim.length <= 40 && RULE_REPLY_ACK_RE.test(replyHead)) {
        roundPriority = 2
      }
      for (let fIdx = 0; fIdx < files.length; fIdx++) {
        const file = files[fIdx]
        const filePriority = RULE_ATTACHMENT_SIGNAL_RE.test(file.name) ? 3 : roundPriority
        if (!file.isImage && !isEligibleCarriedDoc(file, filePriority)) {continue}
        const key = attachmentDedupKey(file)
        if (explicitIds.has(file.id) || explicitKeys.has(key)) {continue}
        const map = file.isImage ? dedupedImgs : dedupedDocs
        const prev = map.get(key)
        const priority = prev ? Math.max(prev.priority, filePriority) : filePriority
        map.set(key, { spanIndex, roundIndex: rIdx, fileOrder: fIdx, priority, file })
      }
    }
  }

  if (dedupedDocs.size === 0 && dedupedImgs.size === 0) {return result}

  const rankCompare = (a: CarriedAttachmentCandidate, b: CarriedAttachmentCandidate) =>
    b.priority - a.priority || b.roundIndex - a.roundIndex || b.fileOrder - a.fileOrder

  const chosenDocs = Array.from(dedupedDocs.values()).sort(rankCompare).slice(0, MAX_CARRIED_COMPACTION_DOCS)
  const chosenImgs = Array.from(dedupedImgs.values()).sort(rankCompare).slice(0, MAX_CARRIED_COMPACTION_IMAGES)

  const buckets = new Map<number, CarriedAttachmentCandidate[]>()
  for (const c of [...chosenDocs, ...chosenImgs]) {
    const list = buckets.get(c.spanIndex) ?? []
    list.push(c)
    buckets.set(c.spanIndex, list)
  }
  for (const [sIdx, list] of buckets.entries()) {
    list.sort((a, b) => a.roundIndex - b.roundIndex || a.fileOrder - b.fileOrder)
    result.set(sIdx, list.map((c) => c.file))
  }
  return result
}

export const shouldRelease1MMode = (
  effectiveTokens: number,
  questionTokens: number,
  projectedItems: ProjectedContextItem[]
): boolean => {
  if (effectiveTokens + questionTokens >= PROACTIVE_1M_RELEASE_TOKEN_THRESHOLD) {
    return false
  }
  for (const item of projectedItems) {
    if (item.type === 'compaction' && item.carriedFiles?.some((f) => !f.isImage && f.size > MAX_CARRIED_PLAIN_TEXT_DOC_BYTES)) {
      return false
    }
  }
  return true
}

export const extractPlainTextFromWordXml = (
  xml: string,
  maxChars = MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE
): string | null => {
  if (!xml || maxChars <= 0) {return null}
  const parts: string[] = []
  let outLen = 0
  let consecutiveNewlines = 0
  let truncated = false
  const len = xml.length
  let i = 0
  const matchesAscii = (idx: number, pat: string): boolean => {
    if (idx + pat.length > len) {return false}
    for (let k = 0; k < pat.length; k++) {
      let c = xml.charCodeAt(idx + k)
      if (c >= 65 && c <= 90) {c += 32}
      if (c !== pat.charCodeAt(k)) {return false}
    }
    return true
  }
  const pushNewline = () => {
    if (outLen === 0 || consecutiveNewlines >= 2) {return}
    parts.push('\n')
    outLen += 1
    consecutiveNewlines += 1
  }
  const pushText = (chunk: string) => {
    if (!chunk) {return}
    parts.push(chunk)
    outLen += chunk.length
    consecutiveNewlines = 0
  }
  while (i < len) {
    if (outLen >= maxChars) {
      truncated = true
      break
    }
    const code = xml.charCodeAt(i)
    if (code === 60) {
      const closeIdx = xml.indexOf('>', i + 1)
      if (closeIdx < 0) {break}
      const tagStart = i + 1
      const tagLen = closeIdx - tagStart
      if (tagLen >= 3) {
        const c0 = xml.charCodeAt(tagStart)
        if (c0 === 47) {
          const a4 = tagStart + 4 < len ? xml.charCodeAt(tagStart + 4) : 0
          const a5 = tagStart + 5 < len ? xml.charCodeAt(tagStart + 5) : 0
          if (
            (tagLen >= 4 && matchesAscii(tagStart + 1, 'w:p') && (tagLen === 4 || a4 === 32 || a4 === 9)) ||
            (tagLen >= 5 && matchesAscii(tagStart + 1, 'w:tr') && (tagLen === 5 || a5 === 32 || a5 === 9))
          ) {
            pushNewline()
          }
        } else if (c0 === 119 || c0 === 87) {
          const a4 = tagStart + 4 < len ? xml.charCodeAt(tagStart + 4) : 0
          const a5 = tagStart + 5 < len ? xml.charCodeAt(tagStart + 5) : 0
          if (
            tagLen >= 4 &&
            (matchesAscii(tagStart, 'w:br') || matchesAscii(tagStart, 'w:cr')) &&
            (tagLen === 4 || a4 === 32 || a4 === 47 || a4 === 9)
          ) {
            pushNewline()
          } else if (tagLen >= 5 && matchesAscii(tagStart, 'w:tab') && (tagLen === 5 || a5 === 32 || a5 === 47 || a5 === 9)) {
            pushText('\t')
          }
        }
      }
      i = closeIdx + 1
    } else if (code === 38) {
      const semi = xml.indexOf(';', i + 1)
      if (semi > i + 1 && semi - i <= 12) {
        const ent = xml.slice(i + 1, semi)
        if (ent === 'amp') {
          pushText('&')
          i = semi + 1
        } else if (ent === 'lt') {
          pushText('<')
          i = semi + 1
        } else if (ent === 'gt') {
          pushText('>')
          i = semi + 1
        } else if (ent === 'quot') {
          pushText('"')
          i = semi + 1
        } else if (ent === 'apos') {
          pushText("'")
          i = semi + 1
        } else {
          const cp =
            ent.startsWith('#x') || ent.startsWith('#X')
              ? parseInt(ent.slice(2), 16)
              : ent.startsWith('#')
                ? parseInt(ent.slice(1), 10)
                : NaN
          if (!Number.isNaN(cp) && cp > 0 && cp <= 0x10ffff) {
            pushText(String.fromCodePoint(cp))
            i = semi + 1
          } else {
            pushText('&')
            i += 1
          }
        }
      } else {
        pushText('&')
        i += 1
      }
    } else if (code === 13) {
      i += 1
    } else if (code === 10) {
      pushNewline()
      i += 1
    } else {
      let end = i + 1
      const maxEnd = Math.min(len, i + (maxChars - outLen))
      while (end < maxEnd) {
        const nc = xml.charCodeAt(end)
        if (nc === 60 || nc === 38 || nc === 13 || nc === 10) {break}
        end += 1
      }
      pushText(xml.slice(i, end))
      i = end
    }
  }
  const cleaned = parts.join('').trim()
  if (!cleaned) {return null}
  return truncated ? `${cleaned}\n...[已截断]` : cleaned
}

/**
 * 将当前活跃分支的成对历史轮次投影为「冻结摘要块 + 未压缩原文轮次」序列。
 * 本地原消息完全无损，仅用于组装发给大模型的请求上下文。
 */
export const projectContextItems = (
  history: Message[],
  compactions?: CompactionSpan[],
  currentFiles: FileAttachment[] = []
): ProjectedContextItem[] => {
  const rounds = getContextRounds(history)
  const active = resolveActiveCompactions(rounds, compactions)
  if (active.length === 0) {
    return rounds.map(([user, reply]) => ({ type: 'round', user, reply }))
  }

  const carriedBySpanIdx = selectCarriedAttachmentsBySpan(rounds, active, currentFiles)
  const byStart = new Map<number, { resolved: ResolvedCompaction; spanIndex: number }>()
  for (let sIdx = 0; sIdx < active.length; sIdx++) {
    byStart.set(active[sIdx].startRoundIndex, { resolved: active[sIdx], spanIndex: sIdx })
  }

  const projected: ProjectedContextItem[] = []
  for (let i = 0; i < rounds.length; i++) {
    const hit = byStart.get(i)
    if (hit) {
      const carried = carriedBySpanIdx.get(hit.spanIndex)
      projected.push({
        type: 'compaction',
        span: hit.resolved.span,
        ...(carried && carried.length > 0 ? { carriedFiles: carried } : {}),
      })
      i = hit.resolved.endRoundIndex
      continue
    }
    const [user, reply] = rounds[i]
    projected.push({ type: 'round', user, reply })
  }
  return projected
}

/** 将压缩摘要块格式化为协议安全的 user/assistant 交替对，确保兼容所有 OpenAI/Anthropic 严格校验 */
export const toCompactionMessagePair = (
  span: CompactionSpan,
  carriedFiles?: FileAttachment[]
): [MessageParam, MessageParam] => {
  const footer =
    carriedFiles && carriedFiles.length > 0
      ? `以上是此前已整理的对话记忆，并随本段原样保留了此前发送的规则/参考附件（${carriedFiles.map((f) => f.name).join('、')}）。请严格遵循记忆与附件中的格式规范、字数/篇幅要求、设定、禁忌与上下文状态，自然承接后续对话。`
      : '以上是此前已整理的对话记忆，请严格遵循其中的设定、事实、约束与上下文状态，自然承接后续对话。'
  return [
    {
      role: 'user',
      content: `<context_memory title="${span.title}" rounds="${span.coveredRounds}">\n${span.summary.trim()}\n</context_memory>\n${footer}`,
    },
    {
      role: 'assistant',
      content: [{ type: 'text', text: '已载入此前记忆，我将保持上下文与设定连贯继续。' }],
    },
  ]
}

export type CompactionTarget = {
  rounds: [UserMessage, AssistantMessage][]
  startMessageId: string
  endMessageId: string
  startRoundNumber: number
  endRoundNumber: number
  scene: ConversationScene
  title: string
  originalTokensEstimate: number
  previousSummaries: CompactionSpan[]
  strippedPreviousSummaries?: boolean
}

type UncoveredRange = {
  start: number
  end: number
}

/**
 * 扫描 [0, limitExclusive) 区间内所有尚未被活跃压缩块覆盖的连续轮次区间。
 * 彻底消除「前面块失败或被撤销、后面块已压缩」导致的空洞永久跳过死锁。
 */
const collectUncoveredRanges = (
  totalRounds: number,
  active: ResolvedCompaction[],
  limitExclusive: number
): UncoveredRange[] => {
  const limit = Math.max(0, Math.min(totalRounds, limitExclusive))
  if (limit === 0) {
    return []
  }
  const ranges: UncoveredRange[] = []
  let cursor = 0
  for (const item of active) {
    if (item.startRoundIndex >= limit) {
      break
    }
    if (item.startRoundIndex > cursor) {
      ranges.push({ start: cursor, end: Math.min(item.startRoundIndex - 1, limit - 1) })
    }
    cursor = Math.max(cursor, item.endRoundIndex + 1)
    if (cursor >= limit) {
      break
    }
  }
  if (cursor < limit) {
    ranges.push({ start: cursor, end: limit - 1 })
  }
  return ranges
}

const getManualTailKeep = (uncompactedCount: number): number =>
  uncompactedCount >= PROTECTED_TAIL_ROUNDS + MANUAL_MIN_COMPACTABLE_ROUNDS
    ? PROTECTED_TAIL_ROUNDS
    : MANUAL_MIN_TAIL_ROUNDS

const getRecentPreviousSummaries = (
  active: ResolvedCompaction[],
  beforeRoundIndex: number
): CompactionSpan[] => {
  const preceding = active
    .filter((item) => item.endRoundIndex < beforeRoundIndex)
    .map((item) => item.span)
  if (preceding.length <= MAX_PREVIOUS_SUMMARIES_IN_PROMPT) {
    return preceding
  }
  // 始终保留首段开篇核心设定/人设锚点 + 最近相邻阶段记忆，防止长对话后期丢失开篇人设与文风规则
  return [preceding[0], ...preceding.slice(-(MAX_PREVIOUS_SUMMARIES_IN_PROMPT - 1))]
}

export const resolveRecentPreviousSummaries = (
  visibleMessages: Message[],
  compactions: CompactionSpan[] | undefined,
  beforeRoundIndex: number
): CompactionSpan[] => {
  const rounds = getContextRounds(visibleMessages)
  const active = resolveActiveCompactions(rounds, compactions)
  return getRecentPreviousSummaries(active, beforeRoundIndex)
}

/** 旧估值仅为派生数据，按当前算法修复，不改变文本、人工编辑标记或变更时间。 */
export const refreshCompactionEstimates = (session: Session): Session => {
  if (!session.compactions?.length) {
    return session
  }
  let changed = false
  const compactions = session.compactions.map((span) => {
    const tokens = estimateTextTokens(span.summary)
    if (span.summaryTokensEstimate === tokens) {
      return span
    }
    changed = true
    return { ...span, summaryTokensEstimate: tokens }
  })
  return changed ? { ...session, compactions } : session
}

// 每次请求仅保留固定长度的记忆版本标记，防止长会话在每条回复中重复存储全部摘要 ID。
// 只用于判断 usage 是否来自当前版本，提交和合并仍严格比较原始记录。
const compactionRevision = (active: ResolvedCompaction[]): string => {
  let fingerprint = 2166136261
  for (const { span } of active) {
    const key = JSON.stringify([span.id, span.updatedAt, span.startMessageId, span.endMessageId])
    for (let i = 0; i < key.length; i++) {
      fingerprint = Math.imul(fingerprint ^ key.charCodeAt(i), 16777619)
    }
  }
  return active.length + '-' + (fingerprint >>> 0).toString(36)
}

/**
 * 估算当前活跃分支的上下文状态，供 UI 展示或判断是否需要自动压缩。
 */
export const inspectContextStats = (
  visibleMessages: Message[],
  compactions?: CompactionSpan[],
  compactionsUpdatedAt?: number
) => {
  const rounds = getContextRounds(visibleMessages)
  const active = resolveActiveCompactions(rounds, compactions)
  const disabled = resolveDisabledCompactions(rounds, compactions)

  // 逐轮判断是否已被任一活跃记忆块覆盖（兼容 3 路并发压缩乱序完成时的实时统计）
  const coveredRoundFlags = new Uint8Array(rounds.length)
  let latestCompactionTime = 0
  let summaryTokens = 0
  for (const item of active) {
    summaryTokens += estimateTextTokens(item.span.summary)
    if (item.span.updatedAt > latestCompactionTime) {
      latestCompactionTime = item.span.updatedAt
    }
    for (let i = item.startRoundIndex; i <= item.endRoundIndex; i++) {
      coveredRoundFlags[i] = 1
    }
  }

  let uncompactedCount = 0
  let uncompactedTokens = 0
  for (let i = 0; i < rounds.length; i++) {
    if (coveredRoundFlags[i] === 0) {
      uncompactedCount += 1
      uncompactedTokens += estimateRoundTokens(rounds[i])
    }
  }

  const estimatedProjectedTokens = summaryTokens + uncompactedTokens
  const compactionCutoff = Math.max(latestCompactionTime, compactionsUpdatedAt ?? 0)
  const revision = compactionRevision(active)
  const latestRequest = visibleMessages.findLast((item): item is AssistantMessage =>
    item.role === 'assistant' && (Boolean(item.requestContext) || Boolean(item.usage))
  )
  const lastRequestInput = measuredInputTokens(latestRequest?.usage)

  // 只有当最后一次服务端真实 usage 晚于最新一次压缩/还原变更时间，且未明显低于当前投影估算时，
  // 才采用服务端 usage；否则实时采用投影后的 estimatedProjectedTokens，避免还原原文后仍误显旧的低水位。
  let latestUsageInput: number | undefined
  for (let i = rounds.length - 1; i >= 0; i--) {
    const reply = rounds[i][1]
    const tokens = measuredInputTokens(reply.usage)
    if (tokens !== undefined) {
      const newerThanMutation = reply.requestContext
        ? reply.requestContext.revision === revision
        : compactionCutoff === 0 || reply.createdAt > compactionCutoff
      const consistentWithProjection =
        estimatedProjectedTokens === 0 ||
        tokens >= estimatedProjectedTokens * STALE_USAGE_RATIO_THRESHOLD
      if (newerThanMutation && consistentWithProjection) {
        latestUsageInput = tokens
      }
      break
    }
  }

  const effectiveTokens = latestUsageInput ?? estimatedProjectedTokens

  // 与 selectBatchCompactionTargets 使用完全一致的判定逻辑，保证按钮可用状态与实际可整理区块 100% 一致
  const tailKeep = getManualTailKeep(uncompactedCount)
  const protectedStart = Math.max(0, rounds.length - tailKeep)
  const canManualCompact = collectUncoveredRanges(rounds.length, active, protectedStart).some(
    (range) => range.end - range.start + 1 >= MANUAL_MIN_COMPACTABLE_ROUNDS
  )

  return {
    totalRounds: rounds.length,
    activeCompactions: active,
    disabledCompactions: disabled,
    uncompactedCount,
    uncompactedTokens,
    effectiveTokens,
    estimatedProjectedTokens,
    lastRequestInput,
    revision,
    uncoveredEarlier: coveredRoundFlags
      .subarray(0, (active.at(-1)?.endRoundIndex ?? -1) + 1)
      .reduce((sum, flag) => sum + (flag ? 0 : 1), 0),
    canManualCompact,
  }
}

const meetsAutoCompactionTrigger = (
  stats: ReturnType<typeof inspectContextStats>,
  compactableCount: number
): boolean => {
  const autoTokenTriggered =
    stats.activeCompactions.length === 0
      ? stats.effectiveTokens >= AUTO_COMPACT_TOKEN_THRESHOLD
      : stats.uncompactedTokens >= AUTO_COMPACT_INCREMENTAL_TOKEN_THRESHOLD
  if (
    (stats.uncompactedCount >= AUTO_COMPACT_UNCOMPACTED_ROUNDS || autoTokenTriggered) &&
    compactableCount >= AUTO_MIN_COMPACTABLE_ROUNDS
  ) {
    return true
  }
  return (
    stats.effectiveTokens >= AUTO_COMPACT_EMERGENCY_TOTAL_TOKENS &&
    compactableCount >= AUTO_EMERGENCY_MIN_COMPACTABLE_ROUNDS
  )
}

/**
 * 选取下一个待压缩的连续对话区块：
 * - 自动模式：严格保护最近 PROTECTED_TAIL_ROUNDS 轮原文，扫描所有未覆盖空洞区间，仅在达到增量轮数或增量 Token 阈值时折叠一块；
 * - 手动模式：对话较长时保留 PROTECTED_TAIL_ROUNDS 轮，对话较短时至少保留 MANUAL_MIN_TAIL_ROUNDS 轮，优先补齐最早的未覆盖区间。
 */
export const selectCompactionTarget = (
  visibleMessages: Message[],
  compactions: CompactionSpan[] | undefined,
  source: CompactionSource,
  compactionsUpdatedAt?: number
): CompactionTarget | null => {
  const rounds = getContextRounds(visibleMessages)
  const active = resolveActiveCompactions(rounds, compactions)
  const stats = inspectContextStats(visibleMessages, compactions, compactionsUpdatedAt)

  if (source === 'auto') {
    const protectedStart = Math.max(0, rounds.length - PROTECTED_TAIL_ROUNDS)
    const ranges = collectUncoveredRanges(rounds.length, active, protectedStart).filter(
      (range) => range.end - range.start + 1 >= MANUAL_MIN_COMPACTABLE_ROUNDS
    )
    const compactableCount = ranges.reduce((sum, r) => sum + (r.end - r.start + 1), 0)
    if (ranges.length === 0 || !meetsAutoCompactionTrigger(stats, compactableCount)) {
      return null
    }
    const first = ranges[0]
    return buildTarget(
      rounds.slice(first.start, first.end + 1),
      first.start,
      getRecentPreviousSummaries(active, first.start),
      MAX_COMPACT_ROUNDS_PER_SPAN,
      MAX_COMPACT_TOKENS_PER_SPAN,
      rounds,
      active
    )
  }

  const tailKeep = getManualTailKeep(stats.uncompactedCount)
  const protectedStart = Math.max(0, rounds.length - tailKeep)
  const first = collectUncoveredRanges(rounds.length, active, protectedStart).find(
    (range) => range.end - range.start + 1 >= MANUAL_MIN_COMPACTABLE_ROUNDS
  )
  if (!first) {
    return null
  }
  return buildTarget(
    rounds.slice(first.start, first.end + 1),
    first.start,
    getRecentPreviousSummaries(active, first.start),
    MAX_COMPACT_ROUNDS_PER_SPAN,
    MAX_COMPACT_TOKENS_PER_SPAN,
    rounds,
    active
  )
}

const capCompactionSlice = (
  slice: [UserMessage, AssistantMessage][],
  maxRounds = MAX_COMPACT_ROUNDS_PER_SPAN,
  maxTokens = MAX_COMPACT_TOKENS_PER_SPAN
): [UserMessage, AssistantMessage][] => {
  const capped: [UserMessage, AssistantMessage][] = []
  let tokens = 0
  for (const round of slice) {
    const roundTokens = estimateRoundTokens(round)
    if (
      capped.length >= MANUAL_MIN_COMPACTABLE_ROUNDS &&
      (capped.length >= maxRounds || tokens + roundTokens > maxTokens)
    ) {
      break
    }
    capped.push(round)
    tokens += roundTokens
  }
  return capped
}

const buildTarget = (
  rawSlice: [UserMessage, AssistantMessage][],
  startOffset: number,
  previousSummaries: CompactionSpan[],
  maxRounds = MAX_COMPACT_ROUNDS_PER_SPAN,
  maxTokens = MAX_COMPACT_TOKENS_PER_SPAN,
  sessionRounds?: [UserMessage, AssistantMessage][],
  activeCompactions?: ResolvedCompaction[]
): CompactionTarget => {
  const slice = capCompactionSlice(rawSlice, maxRounds, maxTokens)
  const startRoundNumber = startOffset + 1
  const endRoundNumber = startOffset + slice.length
  const scene = detectConversationScene(slice, sessionRounds, activeCompactions)
  const originalTokensEstimate = slice.reduce((sum, round) => sum + estimateRoundTokens(round), 0)
  return {
    rounds: slice,
    startMessageId: slice[0][0].id,
    endMessageId: slice[slice.length - 1][1].id,
    startRoundNumber,
    endRoundNumber,
    scene,
    title:
      scene === 'creative'
        ? `第 ${startRoundNumber}–${endRoundNumber} 轮剧情记忆`
        : `第 ${startRoundNumber}–${endRoundNumber} 轮对话记忆`,
    originalTokensEstimate,
    previousSummaries,
  }
}

/**
 * 为发送前自动压缩选取渐进式待压缩区块列表：
 * - 按 25 轮 / 26K tokens 粒度从最早未压缩区间开始折叠；
 * - 一旦剩余未压缩轮数 < 20 且投影估算 Token < 28K 即停止，最大化保留中近期原文与 Prefix Cache。
 */
export const selectAutoCompactionTargets = (
  visibleMessages: Message[],
  compactions: CompactionSpan[] | undefined,
  compactionsUpdatedAt?: number
): CompactionTarget[] => {
  const stats = inspectContextStats(visibleMessages, compactions, compactionsUpdatedAt)
  const rounds = getContextRounds(visibleMessages)
  const active = stats.activeCompactions
  const protectedStart = Math.max(0, rounds.length - PROTECTED_TAIL_ROUNDS)
  const ranges = collectUncoveredRanges(rounds.length, active, protectedStart).filter(
    (range) => range.end - range.start + 1 >= MANUAL_MIN_COMPACTABLE_ROUNDS
  )
  const compactableCount = ranges.reduce((sum, r) => sum + (r.end - r.start + 1), 0)
  if (ranges.length === 0 || !meetsAutoCompactionTrigger(stats, compactableCount)) {
    return []
  }

  let remainingUncompacted = stats.uncompactedCount
  let remainingUncompactedTokens = stats.uncompactedTokens
  let remainingEffectiveTokens = stats.effectiveTokens
  const targets: CompactionTarget[] = []

  for (const range of ranges) {
    const rangeSlice = rounds.slice(range.start, range.end + 1)
    let cursor = 0
    while (cursor < rangeSlice.length) {
      const remaining = rangeSlice.slice(cursor)
      if (remaining.length < MANUAL_MIN_COMPACTABLE_ROUNDS) {
        break
      }
      let target = buildTarget(
        remaining,
        range.start + cursor,
        getRecentPreviousSummaries(active, range.start + cursor),
        MAX_COMPACT_ROUNDS_PER_SPAN,
        MAX_COMPACT_TOKENS_PER_SPAN,
        rounds,
        active
      )
      const leftover = remaining.length - target.rounds.length
      if (leftover === 1 && target.rounds.length > MANUAL_MIN_COMPACTABLE_ROUNDS) {
        target = buildTarget(
          remaining.slice(0, target.rounds.length - 1),
          range.start + cursor,
          getRecentPreviousSummaries(active, range.start + cursor),
          target.rounds.length - 1,
          MAX_COMPACT_TOKENS_PER_SPAN,
          rounds,
          active
        )
      }
      targets.push(target)
      remainingUncompacted = Math.max(0, remainingUncompacted - target.rounds.length)
      remainingUncompactedTokens = Math.max(0, remainingUncompactedTokens - target.originalTokensEstimate)
      remainingEffectiveTokens = Math.max(0, remainingEffectiveTokens - target.originalTokensEstimate + 900)
      const stillNeedsTokens =
        remainingUncompactedTokens >= AUTO_COMPACT_INCREMENTAL_TOKEN_THRESHOLD ||
        remainingEffectiveTokens >= AUTO_COMPACT_EMERGENCY_TOTAL_TOKENS
      if (remainingUncompacted < AUTO_COMPACT_UNCOMPACTED_ROUNDS && !stillNeedsTokens) {
        return targets
      }
      cursor += target.rounds.length
    }
  }
  return targets
}

/**
 * 为手动「一键整理」生成全部待压缩区块列表：
 * - 全量扫描保护尾部之前的所有未覆盖连续区间（包括此前失败或被撤销留下的前部空洞）；
 * - 导入的几百/上千轮超长历史自动按 40 轮 / 32K tokens 切分成多块，兼顾摘要保真度与整理速度。
 */
export const selectBatchCompactionTargets = (
  visibleMessages: Message[],
  compactions: CompactionSpan[] | undefined
): CompactionTarget[] => {
  const rounds = getContextRounds(visibleMessages)
  const active = resolveActiveCompactions(rounds, compactions)
  const coveredCount = active.reduce((sum, item) => sum + (item.endRoundIndex - item.startRoundIndex + 1), 0)
  const uncompactedCount = Math.max(0, rounds.length - coveredCount)
  const tailKeep = getManualTailKeep(uncompactedCount)
  const protectedStart = Math.max(0, rounds.length - tailKeep)
  const ranges = collectUncoveredRanges(rounds.length, active, protectedStart)
  if (ranges.length === 0) {
    return []
  }

  const targets: CompactionTarget[] = []
  for (const range of ranges) {
    const rangeSlice = rounds.slice(range.start, range.end + 1)
    if (rangeSlice.length < MANUAL_MIN_COMPACTABLE_ROUNDS) {
      continue
    }
    let cursor = 0
    while (cursor < rangeSlice.length) {
      const remaining = rangeSlice.slice(cursor)
      if (remaining.length < MANUAL_MIN_COMPACTABLE_ROUNDS) {
        break
      }
      const chunkStart = range.start + cursor
      let target = buildTarget(
        remaining,
        chunkStart,
        getRecentPreviousSummaries(active, chunkStart),
        BATCH_MAX_ROUNDS_PER_SPAN,
        BATCH_MAX_TOKENS_PER_SPAN,
        rounds,
        active
      )
      // 避免区间末尾恰好余下 1 轮孤立轮次无法成块：若当前块 > 2 轮且剩余恰好 1 轮，让出 1 轮凑成 2 轮尾块
      const leftover = remaining.length - target.rounds.length
      if (leftover === 1 && target.rounds.length > MANUAL_MIN_COMPACTABLE_ROUNDS) {
        target = buildTarget(
          remaining.slice(0, target.rounds.length - 1),
          chunkStart,
          getRecentPreviousSummaries(active, chunkStart),
          target.rounds.length - 1,
          BATCH_MAX_TOKENS_PER_SPAN,
          rounds,
          active
        )
      }
      targets.push(target)
      cursor += target.rounds.length
    }
  }
  return targets
}

export class CompactionRejected extends Error {
  constructor(readonly reason: CompactionFailure['reason']) {
    super(reason)
    this.name = 'CompactionRejected'
  }
}

/** 只为上次失败、仍在当前分支且没有新摘要覆盖的确切区间生成重试计划。 */
export const retryCompactionTargets = (visible: Message[], session: Session): CompactionTarget[] => {
  const report = session.compactionReport
  if (!report?.failures.length || !visible.some((item) => item.id === report.endMessageId)) {
    return []
  }
  const rounds = getContextRounds(visible)
  const active = resolveActiveCompactions(rounds, session.compactions)
  const starts = new Map(rounds.map(([user], i) => [user.id, i]))
  const ends = new Map(rounds.map(([, reply], i) => [reply.id, i]))
  const retry: CompactionTarget[] = []
  for (const entry of report.failures) {
    const start = starts.get(entry.startMessageId)
    const end = ends.get(entry.endMessageId)
    if (start === undefined || end === undefined || start >= end ||
      active.some((range) => range.startRoundIndex <= end && range.endRoundIndex >= start)) {
      continue
    }
    retry.push(buildTarget(rounds.slice(start, end + 1), start, getRecentPreviousSummaries(active, start),
      end - start + 1, Number.MAX_SAFE_INTEGER, rounds, active))
  }
  return retry.sort((a, b) => a.startRoundNumber - b.startRoundNumber)
}

/** 仅允许本批次的并行提交，不接受分支改变、正文更新或人工编辑后的过时结果。 */
export const isCurrentCompactionTarget = (
  target: CompactionTarget, visible: Message[], branch: Message[],
  current: Session, expectedSpans: CompactionSpan[] | undefined
): boolean => {
  if (current.compactions !== expectedSpans || visible.length !== branch.length ||
    visible.some((item, index) => item.id !== branch[index].id)) {
    return false
  }
  const rounds = getContextRounds(visible)
  return target.rounds.every(([user, reply], index) => {
    const live = rounds[target.startRoundNumber - 1 + index]
    return live?.[0] === user && live[1] === reply
  })
}

/** 单块摘要请求命中 HTTP 400 / 413 时，自动对半拆分为两个合规子块，避免单块超窗卡死 */
export const splitCompactionTarget = (
  target: CompactionTarget
): [CompactionTarget, CompactionTarget] | null => {
  if (target.rounds.length < MANUAL_MIN_COMPACTABLE_ROUNDS * 2) {
    return null
  }
  const mid = Math.floor(target.rounds.length / 2)
  const startOffset = target.startRoundNumber - 1
  const left = buildTarget(
    target.rounds.slice(0, mid),
    startOffset,
    target.previousSummaries,
    mid,
    Number.MAX_SAFE_INTEGER
  )
  const right = buildTarget(
    target.rounds.slice(mid),
    startOffset + mid,
    [],
    target.rounds.length - mid,
    Number.MAX_SAFE_INTEGER
  )
  return [left, right]
}

const truncateForHandoff = (text: string, maxChars: number): string => {
  const cleaned = text.trim()
  if (cleaned.length <= maxChars) {
    return cleaned
  }
  const headLen = Math.floor(maxChars * 0.45)
  const tailLen = maxChars - headLen - 16
  return `${cleaned.slice(0, headLen)}\n…（中间省略）…\n${cleaned.slice(-Math.max(100, tailLen))}`
}

/**
 * 纯本地 0 费用拼装「交接记忆提示词」：
 * - 将所有已整理记忆（超长时优先保留首段核心设定 + 最近阶段记忆）与最后几轮近期原文拼接；
 * - 用户可一键复制或带入全新对话输入框，原对话即使超 1M 上限或离线也能随时无痛续聊。
 */
export const buildSessionHandoffText = (
  visibleMessages: Message[],
  compactions?: CompactionSpan[]
): string => {
  const rounds = getContextRounds(visibleMessages)
  const active = resolveActiveCompactions(rounds, compactions)
  if (rounds.length === 0 && active.length === 0) {
    return ''
  }

  const scene = detectConversationScene(rounds.slice(-6))
  const intro =
    scene === 'creative'
      ? '以下是我从上一个对话整理带过来的核心记忆与近期剧情衔接，请先阅读并严格继承其中的人设、世界观、关系状态与约定，不要编造未发生的内容；确认接收后请简短回应，我们从这里继续：'
      : '以下是我从上一个对话整理带过来的阶段记忆与近期上下文，请先阅读并继承其中的背景、已定结论、约束条件与偏好；确认接收后请简短回应，我们从这里继续：'

  const sections: string[] = [intro]
  let remainingBudget = MAX_HANDOFF_CHARS - intro.length

  // 先预留近期原文衔接预算，确保最贴近当前场景的几轮永远完整保留
  const coveredSet = new Set<number>()
  for (const item of active) {
    for (let i = item.startRoundIndex; i <= item.endRoundIndex; i++) {
      coveredSet.add(i)
    }
  }
  const uncompactedIndices: number[] = []
  for (let i = 0; i < rounds.length; i++) {
    if (!coveredSet.has(i)) {
      uncompactedIndices.push(i)
    }
  }
  const tailLimit =
    active.length > 0 ? HANDOFF_TAIL_ROUNDS_WITH_MEMORY : HANDOFF_TAIL_ROUNDS_NO_MEMORY
  const tailIndices =
    uncompactedIndices.length > 0
      ? uncompactedIndices.slice(-tailLimit)
      : rounds.map((_, idx) => idx).slice(-tailLimit)
  const maxMsgChars = active.length > 0 ? 1_200 : 1_500

  let tailSection = ''
  if (tailIndices.length > 0) {
    const tailBody = tailIndices
      .map((idx) => {
        const [user, reply] = rounds[idx]
        const userText = truncateForHandoff(user.content || '（附件消息）', maxMsgChars)
        const replyText = truncateForHandoff(getReplyText(reply), maxMsgChars)
        return `--- 第 ${idx + 1} 轮 ---\n【用户】${userText}\n【助手】${replyText}`
      })
      .join('\n\n')
    tailSection = `## 近期原文衔接\n${tailBody}`
    remainingBudget = Math.max(4_000, remainingBudget - tailSection.length - 64)
  }

  if (active.length > 0) {
    const formattedSpans = active.map(
      (item) => `### ${item.span.title}\n${item.span.summary.trim()}`
    )
    const totalChars = formattedSpans.reduce((sum, block) => sum + block.length + 2, 0)
    let memoryBody: string
    if (totalChars <= remainingBudget) {
      memoryBody = formattedSpans.join('\n\n')
    } else {
      // 超长历史优先保留第 1 段（开篇核心设定/背景）与最新的若干段记忆
      const pickedTail: string[] = []
      const firstBlock = formattedSpans[0]
      let used = firstBlock.length + 64
      for (let i = formattedSpans.length - 1; i >= 1; i--) {
        const block = formattedSpans[i]
        if (used + block.length + 2 > remainingBudget && pickedTail.length > 0) {
          break
        }
        pickedTail.unshift(block)
        used += block.length + 2
      }
      const omittedCount = Math.max(0, formattedSpans.length - 1 - pickedTail.length)
      const parts = [firstBlock]
      if (omittedCount > 0) {
        parts.push(`（中间已省略 ${omittedCount} 段较早阶段记忆，如需完整细节可随时回原对话查阅）`)
      }
      parts.push(...pickedTail)
      memoryBody = parts.join('\n\n')
    }
    sections.push(`## 已整理阶段记忆（共 ${active.length} 段）\n${memoryBody}`)
  }

  if (tailSection) {
    sections.push(tailSection)
  }

  return sections.join('\n\n')
}

const formatTranscriptForCompaction = (
  target: CompactionTarget,
  extractedFileTexts?: Map<string, string>
): string => {
  const sections: string[] = []

  if (target.previousSummaries.length > 0) {
    const prevText = target.previousSummaries
      .map((item) => `[${item.title}]\n${item.summary}`)
      .join('\n\n')
    sections.push(`【既有记忆（仅供参考，请勿重复抄写未变化剧情；若本段重申或补充了硬性格式/写作规则仍须完整记录）】\n${prevText}`)
  }

  const isOpeningBlock = target.startRoundNumber === 1
  let remainingAttachmentBudget = MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK
  const transcript = target.rounds
    .map(([user, reply], idx) => {
      const roundNo = target.startRoundNumber + idx
      const rawUser = user.content.trim()
      const attachmentNotes: string[] = []
      for (const file of user.files ?? []) {
        if (!file.isImage && extractedFileTexts && remainingAttachmentBudget > 256) {
          const extracted = extractedFileTexts.get(file.id)?.trim() ?? ''
          if (extracted) {
            const cap = Math.min(MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE, remainingAttachmentBudget)
            const clamped = extracted.length <= cap ? extracted : `${extracted.slice(0, cap)}\n...[已截断]`
            remainingAttachmentBudget = Math.max(0, remainingAttachmentBudget - clamped.length)
            attachmentNotes.push(`【附带文档：《${file.name}》内容】\n${clamped}`)
            continue
          }
        }
        if (file.isImage) {
          attachmentNotes.push(`【附带图片：《${file.name}》（原图已随记忆保留，请结合对话记录其中提及的规则或要点）】`)
        } else {
          attachmentNotes.push(`【附带文档：《${file.name}》（原文件已随记忆保留，请结合对话记录其中提及的规则或要点）】`)
        }
      }
      const userParts: string[] = []
      if (rawUser) {userParts.push(rawUser)}
      if (attachmentNotes.length > 0) {userParts.push(attachmentNotes.join('\n\n'))}
      const userText = userParts.length > 0 ? userParts.join('\n\n') : '（附件消息）'
      const replyText = getReplyText(reply).trim()
      return `--- 第 ${roundNo} 轮 ---\n【用户】\n${userText}\n\n【助手】\n${replyText}`
    })
    .join('\n\n')

  sections.push(
    `【本次需要整理的对话片段（第 ${target.startRoundNumber}–${target.endRoundNumber} 轮）】\n${transcript}`
  )

  if (target.scene === 'creative') {
    sections.push(
      `请按以下结构输出整理后的记忆档案（无内容的条目可省略）：
### 0. 硬性格式、篇幅与写作约束（逐条原样保留对话及附件中的对话格式、环境描写、字数/次数限制、视角与禁忌，无论首段或中途补发均禁止省略或改写）
- ...
### 1. 核心设定与人设锚点${isOpeningBlock ? '（完整提炼角色性格、称呼、口癖、文风要求与世界观规则）' : '（仅记录本段新增或变更的设定）'}
- ...
### 2. 剧情脉络
- ...
### 3. 人物状态与关系变化
- 角色名：当前位置 / 状态 / 关系变化 / 秘密
### 4. 关键物品、约定与未回收伏笔
- ...
### 5. 尾声衔接锚点
- （本片段结束时的精确时间、地点、在场人物与动作）

最后另起一行，列出 5–12 个本段最核心的专有名词、人名、地点或道具关键词（用顿号分隔）：
<!-- KEYWORDS: 关键词1、关键词2、关键词3 -->`
    )
  } else {
    sections.push(
      `请按以下结构输出整理后的阶段记忆（无内容的条目可省略）：
### 0. 硬性格式、输出规范与约束（逐条原样保留对话及附件中的格式模板、字数/次数限制与禁止项，无论首段或中途补发均禁止省略或改写）
- ...
### 1. 核心目标与约束偏好${isOpeningBlock ? '（提炼用户背景、核心需求、格式或风格要求）' : '（仅记录本段新增或变更的要求）'}
- ...
### 2. 已确认的结论与关键事实
- ...
### 3. 重要细节（数据 / 专有名词 / 路径 / 决策依据）
- ...
### 4. 未决问题与后续衔接点
- ...

最后另起一行，列出 5–12 个本段最核心的专有名词、主题或实体关键词（用顿号分隔）：
<!-- KEYWORDS: 关键词1、关键词2、关键词3 -->`
    )
  }

  return sections.join('\n\n')
}

const KEYWORDS_LINE_RE = /\n*<!--\s*KEYWORDS:\s*([^\n]*?)\s*-->\s*$/i

const parseSummaryAndKeywords = (raw: string): { summary: string; keywords: string[] } => {
  const trimmed = raw.trim()
  const match = KEYWORDS_LINE_RE.exec(trimmed)
  if (!match) {
    return { summary: trimmed, keywords: [] }
  }
  const summary = trimmed.slice(0, match.index).trim()
  const keywords = match[1]
    .split(/[、,，/｜|]+/)
    .map((item) => item.trim())
    .filter((item) => item.length >= 2 && item.length <= 24)
  return { summary, keywords: Array.from(new Set(keywords)) }
}

export const readCompactionSummary = async (
  events: AsyncIterable<MessageStreamEvent>,
  signal: AbortSignal
) => {
  let raw = ''
  let reason: StopReason | undefined
  let complete = false
  for await (const event of events) {
    if (event.type === 'content_block_delta' && event.delta.type === 'text_delta') {
      raw += event.delta.text
    } else if (event.type === 'message_delta') {
      reason = event.delta.stop_reason ?? reason
    } else if (event.type === 'message_stop') {
      complete = true
    }
  }
  if (signal.aborted || !complete || reason !== 'end_turn') {
    throw new CompactionRejected('truncated')
  }
  const parsed = parseSummaryAndKeywords(raw)
  if (!parsed.summary) {
    throw new CompactionRejected('empty')
  }
  return parsed
}

/** 收益校验包含协议中实际发送的摘要包装、确认回复和与原问答相同的轮次开销。 */
export const estimateWrappedSummary = (span: CompactionSpan, target: CompactionTarget) => {
  const carried = selectCarriedAttachmentsBySpan(target.rounds,
    [{ span, startRoundIndex: 0, endRoundIndex: target.rounds.length - 1 }]).get(0)
  return toCompactionMessagePair(span, carried).reduce((tokens, message) => {
    const text = typeof message.content === 'string'
      ? message.content
      : message.content.map((block) => block.type === 'text' ? block.text : '').join('')
    return tokens + estimateTextTokens(text)
  }, 16)
}

/** 统一调用内置 RankAI 免费接口生成结构化记忆摘要（关闭深度思考，不消耗用户自有额度） */
export const generateCompactionSpan = async (
  target: CompactionTarget,
  source: CompactionSource,
  signal: AbortSignal,
  readAttachmentText?: (file: FileAttachment) => Promise<string | null>
): Promise<CompactionSpan> => {
  const model = RANKAI_MODEL
  let extractedFileTexts: Map<string, string> | undefined
  if (readAttachmentText) {
    const map = new Map<string, string>()
    let remaining = MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK
    for (const [user] of target.rounds) {
      if (remaining <= 256) {break}
      for (const file of user.files ?? []) {
        if (remaining <= 256) {break}
        if (file.isImage || map.has(file.id)) {continue}
        try {
          const text = await readAttachmentText(file)
          if (text?.trim()) {
            const trimmed = text.trim()
            map.set(file.id, trimmed)
            remaining = Math.max(0, remaining - Math.min(trimmed.length, MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE))
          }
        } catch {
          // 单个附件解析失败不阻断整体记忆整理
        }
      }
    }
    if (map.size > 0) {extractedFileTexts = map}
  }
  const promptText = formatTranscriptForCompaction(target, extractedFileTexts)
  const events = streamRankAICompaction(
    {
      model,
      system:
        target.scene === 'creative'
          ? COMPACTION_SYSTEM_PROMPT_CREATIVE
          : COMPACTION_SYSTEM_PROMPT_GENERAL,
      messages: [{ role: 'user', content: promptText }],
      thinking: { type: 'disabled' },
    },
    signal
  )

  const { summary: cleaned, keywords } = await readCompactionSummary(events, signal)
  const now = Date.now()
  const span: CompactionSpan = {
    id: createId(),
    startMessageId: target.startMessageId,
    endMessageId: target.endMessageId,
    title: target.title,
    summary: cleaned,
    ...(keywords.length > 0 ? { keywords } : {}),
    source,
    coveredRounds: target.rounds.length,
    originalTokensEstimate: target.originalTokensEstimate,
    summaryTokensEstimate: estimateTextTokens(cleaned),
    model,
    createdAt: now,
    updatedAt: now,
  }
  if (estimateWrappedSummary(span, target) >= target.originalTokensEstimate) {
    throw new CompactionRejected('noGain')
  }
  return span
}

// ---------- V1 纯本地 0 延迟记忆回溯（Zone 4 单轮临时注入） ----------

const RECALL_STOP_WORDS = new Set([
  '我们', '你们', '他们', '自己', '这个', '那个', '什么', '怎么', '为什么', '可以', '已经',
  '还是', '但是', '因为', '所以', '如果', '然后', '现在', '觉得', '知道', '看着', '抬头',
  '低声', '问道', '笑着', '摇头', '点头', '时候', '地方', '东西', '一下', '一点', '有些',
  '有点', '好像', '刚才', '其实', '不是', '没有', '不会', '不能', '应该', '可能', '这么',
  '那么', '这里', '那里', '出来', '进去',
])

const RECALL_INTENT_RE =
  /记得|记不记得|来着|当初|之前|最早|上次|那次|那块|那半张|那个|刻着|写着|发誓|答应|说过|原话|临终|临走|叫什么|具体|背错|暗号|押的|真名|付出|失去|记得吗/

const extractRecallTerms = (text: string): string[] => {
  const terms = new Set<string>()
  for (const m of text.matchAll(/[A-Za-z0-9][A-Za-z0-9._-]{1,}/g)) {
    terms.add(m[0].toLowerCase())
  }
  for (const m of text.matchAll(/[「『“"]([^「『“"」』”]{2,12})[」』”"]/g)) {
    const phrase = m[1].trim()
    if (phrase && !RECALL_STOP_WORDS.has(phrase)) {
      terms.add(phrase)
    }
  }
  for (const m of text.matchAll(/[\u4e00-\u9fff]{2,}/g)) {
    const seg = m[0]
    for (let n = 2; n <= 3; n++) {
      for (let i = 0; i <= seg.length - n; i++) {
        const gram = seg.slice(i, i + n)
        if (!RECALL_STOP_WORDS.has(gram)) {
          terms.add(gram)
        }
      }
    }
  }
  return Array.from(terms)
}

const cropAroundHit = (text: string, lowerTerms: string[], maxLen: number): string => {
  if (text.length <= maxLen) {
    return text
  }
  const lower = text.toLowerCase()
  let earliestHit = -1
  for (const term of lowerTerms) {
    const pos = lower.indexOf(term)
    if (pos >= 0 && (earliestHit === -1 || pos < earliestHit)) {
      earliestHit = pos
    }
  }
  if (earliestHit <= Math.floor(maxLen / 2)) {
    return text.slice(0, maxLen)
  }
  const start = Math.min(text.length - maxLen, Math.max(0, earliestHit - Math.floor(maxLen / 3)))
  return `${start > 0 ? '…' : ''}${text.slice(start, start + maxLen)}`
}

const extractFocusedSnippet = (text: string, terms: string[], maxLen = 700): string => {
  const trimmed = text.trim()
  if (trimmed.length <= maxLen) {
    return trimmed
  }
  const lowerTerms = terms.map((t) => t.toLowerCase())
  const paras = trimmed.split(/\r?\n+/).filter((p) => p.length > 0)
  if (paras.length <= 1) {
    return cropAroundHit(trimmed, lowerTerms, maxLen)
  }
  let bestIdx = paras.length - 1
  let bestHits = -1
  for (let i = 0; i < paras.length; i++) {
    const lower = paras[i].toLowerCase()
    let hits = 0
    for (const term of lowerTerms) {
      if (lower.includes(term)) {
        hits += 1
      }
    }
    if (hits >= bestHits) {
      bestHits = hits
      bestIdx = i
    }
  }
  const slice = paras.slice(Math.max(0, bestIdx - 1), bestIdx + 2).join('\n')
  return cropAroundHit(slice, lowerTerms, maxLen)
}

export type RecalledMemoryResult = {
  blockText: string
  roundNumbers: number[]
  spanTitles: string[]
}

/**
 * V1 纯本地 0 延迟记忆回溯：
 * 仅在当前分支存在已折叠 CompactionSpan 时生效；
 * 在已折叠区间内做 IDF 加权检索，命中后截取聚焦原文切片供 Zone 4 单轮临时注入，绝不破坏 Prefix Cache。
 */
export const recallRelevantHistory = (
  queryText: string,
  history: Message[],
  compactions?: CompactionSpan[]
): RecalledMemoryResult | null => {
  const trimmedQuery = queryText.trim()
  if (!trimmedQuery || !compactions || compactions.length === 0) {
    return null
  }
  const rounds = getContextRounds(history)
  const active = resolveActiveCompactions(rounds, compactions)
  if (active.length === 0) {
    return null
  }

  // 收集所有被折叠覆盖的轮次（带 1-based 轮号与所属摘要标题）
  const covered: Array<{
    roundNumber: number
    spanTitle: string
    userText: string
    replyText: string
    docLower: string
  }> = []
  const coveredIndexes = new Set<number>()
  const allKeywords = new Set<string>()

  for (const item of active) {
    for (const kw of item.span.keywords ?? []) {
      allKeywords.add(kw.toLowerCase())
    }
    for (let i = item.startRoundIndex; i <= item.endRoundIndex; i++) {
      coveredIndexes.add(i)
      const [user, reply] = rounds[i]
      const userText = user.content.trim()
      const replyText = getReplyText(reply).trim()
      covered.push({
        roundNumber: i + 1,
        spanTitle: item.span.title,
        userText,
        replyText,
        docLower: `${userText}\n${replyText}`.toLowerCase(),
      })
    }
  }

  if (covered.length === 0) {
    return null
  }

  const tailParts: string[] = []
  const alreadyRecalledInTail = new Set<number>()
  for (let i = 0; i < rounds.length; i++) {
    if (!coveredIndexes.has(i)) {
      tailParts.push(rounds[i][0].content, getReplyText(rounds[i][1]))
      const recalled = rounds[i][1].recalledMemory
      if (recalled?.blockText) {
        for (const num of recalled.roundNumbers ?? []) {
          alreadyRecalledInTail.add(num)
        }
      }
    }
  }
  const tailLower = tailParts.join('\n').toLowerCase()

  const hasIntent = RECALL_INTENT_RE.test(trimmedQuery)
  const queryTerms = extractRecallTerms(trimmedQuery)
  if (queryTerms.length === 0) {
    return null
  }

  const hitIndexKeyword = queryTerms.some((term) => {
    const lower = term.toLowerCase()
    return allKeywords.has(lower) && !tailLower.includes(lower)
  })

  // 无回溯意图且未命中摘要专有索引词：直接 0.1ms 跳过，杜绝日常续写与干扰词误触发
  if (!hasIntent && !hitIndexKeyword) {
    return null
  }

  const N = covered.length
  const maxDf = Math.max(3, Math.floor(N * 0.12))
  const usefulTerms: Array<{ lower: string; weight: number }> = []

  for (const term of queryTerms) {
    const lower = term.toLowerCase()
    let df = 0
    for (let i = 0; i < N; i++) {
      if (covered[i].docLower.includes(lower)) {
        df += 1
      }
    }
    if (df > 0 && df <= maxDf) {
      const idf = Math.log((N + 1) / (df + 0.5)) + 0.5
      const lengthBoost = term.length >= 3 ? 1.5 : 1.0
      const indexBoost = allKeywords.has(lower) ? 1.6 : 1.0
      const tailPenalty = tailLower.includes(lower) ? 0.35 : 1.0
      usefulTerms.push({ lower, weight: idf * lengthBoost * indexBoost * tailPenalty })
    }
  }

  if (usefulTerms.length === 0) {
    return null
  }

  const scored: Array<{ entry: (typeof covered)[number]; score: number }> = []
  for (let i = 0; i < N; i++) {
    // 同轮去重：当前未压缩尾部里已经回溯过的历史轮次不再重复注入，既省 Token 又保缓存
    if (alreadyRecalledInTail.has(covered[i].roundNumber)) {
      continue
    }
    let score = 0
    const doc = covered[i].docLower
    for (const t of usefulTerms) {
      if (doc.includes(t.lower)) {
        score += t.weight
      }
    }
    if (score > 0) {
      scored.push({ entry: covered[i], score })
    }
  }

  scored.sort((a, b) => b.score - a.score)
  const threshold = N >= 30 ? 8.0 : 4.2
  const top = scored
    .filter((item) => item.score >= threshold)
    .slice(0, 2)
    .map((item) => item.entry)
    .sort((a, b) => a.roundNumber - b.roundNumber)

  if (top.length === 0) {
    return null
  }

  const snippets = top.map(
    (entry) =>
      `[第 ${entry.roundNumber} 轮原始片段 · ${entry.spanTitle}]\n用户：${extractFocusedSnippet(entry.userText, queryTerms)}\n助手：${extractFocusedSnippet(entry.replyText, queryTerms)}`
  )

  return {
    blockText: `<recalled_memory note="以下仅是较早时间点的历史原文切片，仅供核对具体细节；人物当前关系与场景状态请严格以近期对话为准">\n${snippets.join('\n\n')}\n</recalled_memory>`,
    roundNumbers: top.map((entry) => entry.roundNumber),
    spanTitles: Array.from(new Set(top.map((entry) => entry.spanTitle))),
  }
}

/** 辅助：从 Session 上新增或更新某条 CompactionSpan；可选同时真正清除已停用的旧记忆 */
export const upsertCompactionSpan = (
  session: Session,
  span: CompactionSpan,
  options?: { replacedMessageIds?: ReadonlySet<string> }
): Session => {
  const existing = (session.compactions ?? []).filter(
    (item) => !(item.disabled && !item.editedByUser &&
      options?.replacedMessageIds?.has(item.startMessageId) &&
      options.replacedMessageIds.has(item.endMessageId))
  )
  const cleanSpan: CompactionSpan = span.disabled ? { ...span, disabled: undefined } : span
  const index = existing.findIndex((item) => item.id === cleanSpan.id)
  const next =
    index >= 0
      ? existing.map((item, i) => (i === index ? cleanSpan : item))
      : [...existing, cleanSpan]
  return { ...session, compactions: next, compactionsUpdatedAt: Date.now() }
}

/** 软停用单条记忆块（仅标记 disabled=true，不真删除，随时可恢复） */
export const disableCompactionSpan = (session: Session, spanId: string): Session => {
  const existing = session.compactions
  if (!existing || existing.length === 0) {
    return session
  }
  let changed = false
  const next = existing.map((item) => {
    if (item.id === spanId && !item.disabled) {
      changed = true
      return { ...item, disabled: true }
    }
    return item
  })
  if (!changed) {
    return session
  }
  return { ...session, compactions: next, compactionsUpdatedAt: Date.now() }
}

/** 软停用会话内全部启用中的记忆块（不真删除，同时暂停本会话自动压缩） */
export const disableAllCompactions = (session: Session, now = Date.now()): Session => {
  const existing = session.compactions
  if (!existing || existing.length === 0) {
    return session.autoCompact ? { ...session, autoCompact: false } : session
  }
  let disabledAny = false
  const next = existing.map((item) => {
    if (!item.disabled) {
      disabledAny = true
      return { ...item, disabled: true }
    }
    return item
  })
  if (!disabledAny && !session.autoCompact) {
    return session
  }
  return {
    ...session,
    autoCompact: false,
    compactions: next,
    ...(disabledAny ? { compactionsUpdatedAt: now } : {}),
  }
}

/** 一键重新启用会话内所有被软停用的记忆块（0 延迟无损恢复） */
export const enableDisabledCompactions = (session: Session, now = Date.now()): Session => {
  const existing = session.compactions
  if (!existing || existing.length === 0) {
    return session
  }
  let enabledAny = false
  const next = existing.map((item) => {
    if (item.disabled) {
      enabledAny = true
      const restored = { ...item }
      delete restored.disabled
      return restored
    }
    return item
  })
  if (!enabledAny) {
    return session
  }
  return { ...session, compactions: next, compactionsUpdatedAt: now }
}

export const removeCompactionSpan = (session: Session, spanId: string): Session => {
  const existing = session.compactions
  if (!existing || existing.length === 0) {
    return session
  }
  const next = existing.filter((item) => item.id !== spanId)
  return {
    ...session,
    compactions: next.length > 0 ? next : undefined,
    compactionsUpdatedAt: Date.now(),
  }
}
