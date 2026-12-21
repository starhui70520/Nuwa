/**
 * @fileoverview 聊天会话、树状分支消息、多模态附件、流式内容块与非破坏性剧情记忆压缩的核心领域类型定义。
 *
 * 模块职责：
 * - 定义持久化在 IndexedDB `sessions` / `sessionSummaries` 表及运行时 Zustand Store 中的核心数据结构；
 * - 提供轻量级会话摘要比较函数 `sameSummary` 与安全字段投影函数 `toSessionSummary`。
 *
 * 调用链与依赖：
 * - 上游：`services/chat/` 全子模块及所有聊天 UI 组件；
 * - 下游：`../../i18n/index.js`（`TranslationMessage`）、`../api/client.js`、`../api/types.js`。
 *
 * 核心约束：
 * - `Session.messages` 保存所有历史版本分支的完整节点池，界面与 API 上下文通过 `parentId` / `selectedChildId` 动态投影可见路径；
 * - `CompactionSpan` 为非破坏性区间覆盖元数据，严禁删改原消息节点，保证随时可软停用还原原文或无损导出。
 */
import type { TranslationMessage } from '../../i18n/index.js'
import type { ApiErrorKind } from '../api/client.js'
import type {
  ChatModel,
  MessageUsage,
  ServerToolBlock,
  StopDetails,
  StopReason,
  TextCitation,
} from '../api/types.js'

/**
 * 消息附件。id 是本地标识（IndexedDB files 表的主键，原件按它存储，所有引用同一 id 的消息共用一份），
 * 导入的附件沿用导出产物里的文件 ID；本地没有原件的附件只展示文件名，不进入请求。
 * serverId 是 Files API 返回的 file_id，导入的数据或尚未上传成功的文件为 null，发送前补传。
 */
export type FileAttachment = {
  id: string
  /** 原件 ID 冲突后保留的归档标识。只用于同一会话再次合并，不能用于读取原件或发送。 */
  archiveSourceId?: string
  serverId: string | null
  /** 记录 serverId 所属的上传渠道与账号指纹，跨渠道切换时自动隔离防止误用 */
  serverIdScope?: string
  /** 仅记录服务端返回的到期时间，毫秒。 */
  expiresAt?: number
  name: string
  size: number
  /** 附件类别；导入时沿用归档的 is_image，不由 MIME 识别结果决定。 */
  isImage: boolean
  /** 对话仍可查看原件。历史请求和摘要不再带入该附件。 */
  excludeFromMemory?: boolean
  /** 具体 MIME；导入时没有原件或无法识别的为空字符串，不影响图片身份。 */
  mimeType: string
}

/** 本地消息的分支关系；字段缺省时按线性消息列表处理。 */
type MessageBranch = {
  parentId?: string | null
  /** 当前选中的下一条消息；切换版本时保留每条分支原有的选择。 */
  selectedChildId?: string
}

/** 用户提问消息节点：包含提问文本、附件元数据列表与消息树父子连接指针。 */
export type UserMessage = MessageBranch & {
  id: string
  role: 'user'
  content: string
  files: FileAttachment[]
  createdAt: number
}

/** 思考块：thinking_delta 累积，签名随 signature_delta 到达；历史轮次的思考服务端会丢弃，不回传 */
export type ThinkingPart = {
  type: 'thinking'
  thinking: string
  signature?: string
  /** content_block_start 的时间；没有事件时间的历史块缺省 */
  startedAt?: number
  /** content_block_stop（或回复结束）的时间 */
  endedAt?: number
  /** 仅有耗时、没有事件时间时保存秒数。 */
  elapsedSeconds?: number
}

/** 文本块：text_delta 累积，citations_delta 追加引用 */
export type TextPart = {
  type: 'text'
  text: string
  citations?: TextCitation[]
  /** 服务端提示文案，仅用于展示，不作为模型回答参与上下文或续写。 */
  isTemplate?: boolean
}

/** 服务端工具调用与结果块按协议原样保存；历史请求只回传 read_link 调用与结果 */
export type ReplyBlock = ThinkingPart | TextPart | ServerToolBlock

/**
 * pending：已发出请求，还没收到事件；streaming：正在接收；
 * done：收到 message_stop；stopped：用户停止或页面关闭；error：请求或流出错
 */
export type ReplyStatus = 'pending' | 'streaming' | 'done' | 'stopped' | 'error'

/** 助手回复消息节点：包含模型配置快照、流状态、思考/工具/文本内容块序列、Token 用量、回溯记忆及结构化错误信息。 */
export type AssistantMessage = MessageBranch & {
  id: string
  role: 'assistant'
  createdAt: number
  /** 未记录模型时为 null，续写使用当前默认模型。 */
  model: ChatModel | null
  /** 请求时是否开启深度思考 */
  thinking?: boolean
  /** 请求时是否声明 deepseek_web_search；关闭时仍声明 deepseek_read_url */
  search?: boolean
  /** 本轮请求的系统信息快照；各回答版本独立保存，续写沿用。历史消息中缺省的快照保持为空。 */
  latestReminder?: string
  /** 是否允许作为续写前缀；仍需满足回复状态与内容限制。 */
  prefix: boolean
  status: ReplyStatus
  /** 可识别的内容块按接收顺序排列；续写产生的块追加在已有块之后 */
  blocks: ReplyBlock[]
  stopReason?: StopReason
  stopDetails?: StopDetails
  /** 本次请求实际使用的压缩版本，不以回复创建时间推断自动整理的先后。 */
  requestContext?: { id: string; revision: string; historyEstimate: number; batchId?: string }
  /** 最近一次请求的用量，续写后更新 */
  usage?: MessageUsage
  /** 本次请求未能携带的历史附件数（不含压缩筛选之外的附件）。 */
  omittedHistoryFiles?: number
  /** 本条回复计费来源：RankAI 免费额度或 DeepSeek 官方计费 */
  billingSource?: 'deepseek' | 'rankai'
  /** 本轮请求自动回溯的历史原文轮次（同时保留 blockText 供后续轮次复原字节级前缀以命中 Prefix Cache） */
  recalledMemory?: {
    roundNumbers: number[]
    spanTitles: string[]
    blockText?: string
  }
  error?: {
    /** upload：发送前补传附件失败，请求没有发出 */
    kind: ApiErrorKind | 'upload'
    message: string
    status?: number
    localMessage?: TranslationMessage
    /** 仅 upload：重新上传是否可能成功（网络、限流、服务端繁忙）；过大、格式不支持为 false */
    retryable?: boolean
    /** 仅 upload：失败前是否处于续写流程；重试上传时据此恢复续写前缀与累计用量基线 */
    isContinuation?: boolean
  }
}

/** 会话消息联合类型（用户提问或助手回复）。 */
export type Message = UserMessage | AssistantMessage

/** 上下文压缩触发来源 */
export type CompactionSource = 'auto' | 'manual'

/**
 * 由压缩前原文计算的格式指纹。只记录确实出现在输入中的格式，
 * 用于拒绝把代码围栏、表格或公式改写成自然语言说明的摘要。
 */
export type CompactionFormatFingerprint = {
  heading?: boolean
  list?: boolean
  table?: boolean
  fencedCode?: boolean
  mermaid?: boolean
  latex?: boolean
}

/**
 * 非破坏性剧情记忆压缩块（借鉴 DeepSeek Harness 的 surfaceOp 区间替换思想）：
 * 本地消息树保持完整，仅在组装 API 请求时将 [startMessageId..endMessageId] 投影替换为该摘要。
 */
export type CompactionSpan = {
  id: string
  /** 覆盖区间的首条消息 ID（UserMessage） */
  startMessageId: string
  /** 覆盖区间的末条消息 ID（AssistantMessage） */
  endMessageId: string
  /** 折叠卡片标题，如「第 1–12 轮剧情记忆」 */
  title: string
  /** 写作/角色扮演结构化记忆正文，支持用户直接编辑 */
  summary: string
  /** 本段核心专有名词/物品/地点索引词，供纯本地 0 延迟回溯使用 */
  keywords?: string[]
  /** 压缩模型顺带输出的文本附件类型分类映射（rule_or_persona | rule_replace:<oldKey> | reference | one_off） */
  docTypes?: Record<string, string>
  /** 压缩前原文中必须保持的 Markdown/公式格式指纹 */
  formatFingerprint?: CompactionFormatFingerprint
  /** 是否经用户手动编辑（编辑后锁定内容） */
  editedByUser?: boolean
  /** 软停用标记：还原原文/停用时仅标记为不使用，不真删除；仅在用户确认再次整理且新记忆落盘时覆盖真删除 */
  disabled?: boolean
  source: CompactionSource
  coveredRounds: number
  originalTokensEstimate: number
  summaryTokensEstimate: number
  model?: string
  createdAt: number
  updatedAt: number
}

/** 单段记忆压缩失败记录（起止消息锚点与具体失败原因分类）。 */
export type CompactionFailure = {
  startMessageId: string
  endMessageId: string
  reason: 'truncated' | 'empty' | 'noGain' | 'format' | 'changed' | 'request' | 'cancelled'
}

/** 最近一次上下文记忆整理批次的执行统计报告。 */
export type CompactionReport = {
  id: string
  before: number
  after: number
  succeeded: number
  total: number
  endMessageId: string
  failures: CompactionFailure[]
}

/** 完整聊天会话实体（持久化于 IndexedDB `sessions` 表及原生保险库镜像）。 */
export type Session = {
  id: string
  title: string
  createdAt: number
  updatedAt: number
  /** 包含所有分支的消息，按创建顺序存储。 */
  messages: Message[]
  /** 非破坏性上下文压缩块列表；按分支路径锚定，不影响原消息展示与导出。 */
  compactions?: CompactionSpan[]
  compactionReport?: CompactionReport
  /** 仅兼容旧版存档，允许清除。发送时不再读取跨轮排除名单。 */
  excludedHistoryImages?: { scope: string; serverId: string }[]
  /** 最近一次变更压缩记忆（新增/编辑/单条撤销/全部还原/撤销还原）的时间戳，用于避免沿用还原前的旧服务端 usage */
  compactionsUpdatedAt?: number
  /** 是否允许发送前自动压缩上下文；缺省或 false 表示默认不自动压缩。 */
  autoCompact?: boolean
  /** 导入的自动压缩偏好必须经本机用户确认。 */
  autoCompactNeedsConsent?: boolean
  /** undefined 表示线性消息列表；null 表示空会话。 */
  rootMessageId?: string | null
  /** 同一原会话已接纳的分叉，仅本地保存，用于重复导入去重。 */
  archiveForkIds?: string[]
  /** 置顶时间戳（毫秒）；缺省或 undefined 表示未置顶。 */
  pinnedAt?: number
}

/** 会话列表元数据；消息只在打开会话时加载。 */
export type SessionSummary = Pick<Session, 'id' | 'title' | 'createdAt' | 'updatedAt' | 'pinnedAt'>

/** 比较两条会话摘要的所有列表展示与排序决定字段是否完全相等。 */
export const sameSummary = (a: SessionSummary, b: SessionSummary) =>
  a.id === b.id &&
  a.title === b.title &&
  a.createdAt === b.createdAt &&
  a.updatedAt === b.updatedAt &&
  a.pinnedAt === b.pinnedAt

/** 显式提取字段，避免将完整会话的消息带进列表。 */
export const toSessionSummary = (session: SessionSummary): SessionSummary => ({
  id: session.id,
  title: session.title,
  createdAt: session.createdAt,
  updatedAt: session.updatedAt,
  ...(session.pinnedAt ? { pinnedAt: session.pinnedAt } : {}),
})
