/**
 * 模块职责：DeepSeek 官方导出兼容暨 Nuwa 增强版历史会话 ZIP 归档（Export Format v3）的 JSON 序列化协议类型定义。
 * 调用链与依赖：被 `history/exportArchive.ts`、`history/toArchive.ts`、`history/importArchive.ts`、`history/fromArchive.ts` 共同引用作为导入导出的磁盘格式契约；依赖 `chat/types.ts` 的 `CompactionSpan`。
 * 核心约束：
 * - 保持与官方 `deepseek_data-<date>.zip` v3 结构 100% 双向兼容：会话消息以 `id`（会话内自增整数）与 `parent_id` 表达树拓扑，以 `current_message_id` 标识当前活跃叶子节点，时间戳统一采用 `Z` 结尾的 UTC RFC 3339 字符串；
 * - Nuwa 扩展字段统一使用 `nuwa_` 命名空间前缀（`nuwa_compactions`、`nuwa_compactions_updated_at`、`nuwa_auto_compact`、`nuwa_exclude_from_memory`）并设为可选，确保官方导出包可直接导入且 Nuwa 完整备份可无损往返恢复记忆摘要。
 */
import type { CompactionSpan } from '../types.js'

/**
 * 历史会话导出产物（deepseek_data-*.zip）的类型定义。
 *
 * - 时间均为 UTC RFC 3339、Z 结尾，小数秒精度不固定；
 * - 消息树按 id 排序和引用；
 * - 可空字段用 null 表示；可选字段允许缺省。
 */

/** 2026-11-11T02:33:23.270Z */
export type Iso8601Utc = string

/** 当前导出器产出的归档格式版本号常量（v3）。 */
export const EXPORT_FORMAT_VERSION = 3

/** manifest.json，ZIP 的第一个条目 */
export type Manifest = { export_format_version: typeof EXPORT_FORMAT_VERSION }

/** chat_session_index.json 的一项，只列出成功写出的会话；位于全部会话 JSON 之后、图片之前 */
export type SessionIndexEntry = {
  id: string
  title: string | null
  pinned: boolean
  pinned_at?: Iso8601Utc
  message_count: number
  inserted_at: Iso8601Utc
  updated_at: Iso8601Utc
}

/** chat_sessions/{session_id}.json */
export type SessionFile = {
  id: string
  title: string | null
  pinned: boolean
  pinned_at?: Iso8601Utc
  /** 用户当前停留的消息，线性化消息树的唯一依据 */
  current_message_id: number
  inserted_at: Iso8601Utc
  updated_at: Iso8601Utc
  /** 消息树，分支靠 parent_id */
  messages: ChatMessage[]
  nuwa_compactions?: CompactionSpan[]
  nuwa_compactions_updated_at?: number
  nuwa_auto_compact?: boolean
}

/** 归档内会话消息角色枚举。 */
export type ChatRole = 'USER' | 'ASSISTANT'

/** 归档内单条消息的完成/异常状态枚举。 */
export type ChatMessageStatus =
  | 'WIP'
  | 'FINISHED'
  | 'CONTENT_FILTER'
  | 'FAILED'
  | 'INCOMPLETE'
  | 'CONTEXT_LENGTH_EXCEEDED'
  | 'TIMEOUT'

export type ChatMessage = {
  /** 会话内自增 */
  id: number
  /** null 表示该会话的第一条 */
  parent_id: number | null
  role: ChatRole
  status: ChatMessageStatus
  thinking_enabled: boolean
  search_enabled: boolean
  /** 沿分支累计的上下文 token */
  accumulated_token_usage: number
  inserted_at: Iso8601Utc
  /** 按发生顺序排列 */
  fragments: Fragment[]
}

/** 用户的提问 */
export type RequestFragment = { type: 'REQUEST'; content: string }

/** 模型的回答，引用标记已剥除 */
export type ResponseFragment = { type: 'RESPONSE'; content: string }

/** 归档消息内单个思考过程片段（含思考正文与可选耗时秒数）。 */
export type ThinkFragment = {
  type: 'THINK'
  content: string
  /** 思考耗时（秒） */
  elapsed_secs: number | null
}

/** 服务端模板（过载、内容过滤、超长等），不能当正常回答放进上下文 */
export type TemplateResponseFragment = { type: 'TEMPLATE_RESPONSE'; content: string }

/** 归档提示条片段的视觉严重级别样式。 */
export type TipStyle = 'INFO' | 'WARNING' | 'CAUTION'

/** 文案使用导出时的兜底语言（en） */
export type TipFragment = { type: 'TIP'; content: string; style: TipStyle }

/** 内容风险提示条，保留原回答内容 */
export type ContentRiskFragment = { type: 'CONTENT_RISK'; content: string; style: TipStyle }

/** 文件因超长仅被部分读取时的比例提示片段。 */
export type PartialFileReadFragment = {
  type: 'PARTIAL_FILE_READ'
  /** 截断后占原文的百分比，0–100 */
  ratio: number
}

/** 归档内单条网页搜索命中结果结构。 */
export type SearchResult = {
  url: string
  title: string
  snippet: string
  published_at: Iso8601Utc | null
  site_name: string | null
  /** 可选的站点图标。 */
  site_icon?: string | null
}

/** 普通搜索与边想边搜共用的搜索片段，包含可见结果 */
export type ToolSearchFragment = {
  type: 'TOOL_SEARCH'
  queries: string[]
  results: SearchResult[]
  /** 可选的搜索状态；FINISHED 允许空结果 */
  status?: SearchStatus
  /** 可选的模型推理轮次编号 */
  stage_id?: number
  /** 部分产物携带的分组标识，原样保留 */
  group_id?: number
}

/** 搜索片段执行状态枚举。 */
export type SearchStatus = 'WIP' | 'FINISHED' | 'FAILED'

/** 深度搜索打开网页片段的执行状态枚举。 */
export type ToolOpenStatus = 'WIP' | 'FINISHED' | 'FAILED'

/** 边想边搜里打开的页面；页面信息同时为 null 时只有动作、没有内容 */
export type ToolOpenFragment = {
  type: 'TOOL_OPEN'
  status: ToolOpenStatus
  url: string | null
  title: string | null
  snippet?: string | null
  site_name?: string | null
  published_at: Iso8601Utc | null
  stage_id?: number
  group_id?: number
}

/** 深度搜索页面内关键词查找片段的执行状态枚举。 */
export type ToolFindStatus = 'WIP' | 'FINISHED' | 'NO_RESULT' | 'FAILED'

/** 页面内查找，查找词可选 */
export type ToolFindFragment = {
  type: 'TOOL_FIND'
  status: ToolFindStatus
  pattern?: string
  stage_id?: number
  group_id?: number
}

/** 阅读链接结果：可选的 url/title 用于展示；signature 由服务端解密恢复正文 */
export type ReadLinkResult = {
  url?: string
  title?: string | null
  signature: string
}

/** 阅读链接片段容器，保存本轮抓取成功的加密页面签名列表。 */
export type ReadLinkFragment = { type: 'READ_LINK'; results: ReadLinkResult[] }

/** 归档内单个上传文件或图片的元数据与导出路径条目。 */
export type FileEntry = {
  /** 不带 file- 前缀的 UUID */
  id: string
  /** 用户上传时的文件名 */
  file_name: string
  file_size: number
  token_usage: number | null
  inserted_at: Iso8601Utc
  /** 图片导出成功时为 ZIP 条目名，否则为 null；条目也可能不存在 */
  export_path: string | null
  is_image: boolean
  nuwa_exclude_from_memory?: boolean
  width: number | null
  height: number | null
}

/** 非图片文件只有元数据，本体不在产物里 */
export type FileFragment = { type: 'FILE'; files: FileEntry[] }

/** 图搜片段执行状态枚举（复用 `SearchStatus`）。 */
export type ImageSearchStatus = SearchStatus

/** 归档内单条图像搜索命中结果结构。 */
export type ImageSearchResult = {
  title: string
  source_page_url: string
  snippet: string
  site_name: string | null
  published_at: Iso8601Utc | null
}

/** 图搜结果元数据，支持可选的 image_indexes */
export type ToolImageSearchFragment = {
  type: 'TOOL_IMAGE_SEARCH'
  status: ImageSearchStatus
  image_indexes?: number[]
  results: ImageSearchResult[]
  stage_id?: number
  group_id?: number
}

/** 归档消息 `fragments` 数组支持的所有片段可辨识联合类型。 */
export type Fragment =
  | RequestFragment
  | ResponseFragment
  | ThinkFragment
  | TemplateResponseFragment
  | TipFragment
  | ContentRiskFragment
  | PartialFileReadFragment
  | ToolSearchFragment
  | ToolOpenFragment
  | ToolFindFragment
  | ReadLinkFragment
  | FileFragment
  | ToolImageSearchFragment
