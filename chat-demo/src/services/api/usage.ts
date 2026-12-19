/**
 * 模块职责：流式响应中 Anthropic 与 OpenAI 兼容格式 Token 用量（`MessageUsage`）的安全增量读取与归并工具。
 * 调用链与依赖：被 `api/parseEvent.ts`、`api/openai.ts` 及聊天回复流归并器（`chat/reply.ts`）调用；依赖 `api/types.ts` 的 `MessageUsage`。
 * 核心约束：
 * - 仅接纳非负安全整数（`Number.isSafeInteger(v) && v >= 0`），绝不将缺失字段、`null` 或负数当作 `0` 覆盖已有累计值；
 * - `mergeOpenAIUsage` 自动兼容 OpenAI 标准 `prompt_tokens_details.cached_tokens` 与 DeepSeek `prompt_cache_hit_tokens`，并将 `input_tokens` 归一化为扣除缓存命中后的未命中输入 Token（`total - cached`，且 `cached <= total`），与 Anthropic 计费口径保持严格一致。
 */
import type { MessageUsage } from './types.js'

const count = (value: unknown): value is number =>
  typeof value === 'number' && Number.isSafeInteger(value) && value >= 0

/** 流里只更新本帧明确提供的字段。不把缺失值、null 或空对象当作零。 */
export const readUsagePatch = (input: unknown): Partial<MessageUsage> | undefined => {
  if (!input || typeof input !== 'object') {
    return undefined
  }
  const raw = input as Record<string, unknown>
  const patch: Partial<MessageUsage> = {}
  for (const key of [
    'input_tokens',
    'cache_creation_input_tokens',
    'cache_read_input_tokens',
    'output_tokens',
  ] as const) {
    const value = raw[key]
    if (count(value)) {
      patch[key] = value
    }
  }
  const tools = raw.server_tool_use as Record<string, unknown> | null
  if (tools && (count(tools.web_search_requests) || count(tools.tool_search))) {
    patch.server_tool_use = {
      web_search_requests: count(tools.web_search_requests) ? tools.web_search_requests : 0,
      tool_search: count(tools.tool_search) ? tools.tool_search : 0,
    }
  }
  return Object.keys(patch).length ? patch : undefined
}

/** 将本帧增量 `patch` 合并至既有 `MessageUsage`，首次收到有效补丁时自动以 `0` 初始化未出现的基础计数项。 */
export const mergeUsage = (
  previous?: MessageUsage,
  patch?: Partial<MessageUsage>
): MessageUsage | undefined => {
  if (!patch) {
    return previous
  }
  return {
    input_tokens: 0,
    cache_creation_input_tokens: 0,
    cache_read_input_tokens: 0,
    output_tokens: 0,
    ...previous,
    ...patch,
  }
}

/** 从累计用量中提取某一次模型请求自身的 Token 快照（忽略累计值之外的附加字段）。 */
const usageSnapshot = (usage: MessageUsage): NonNullable<MessageUsage['lastRequest']> => ({
  input_tokens: usage.input_tokens ?? 0,
  cache_creation_input_tokens: usage.cache_creation_input_tokens ?? 0,
  cache_read_input_tokens: usage.cache_read_input_tokens ?? 0,
  output_tokens: usage.output_tokens ?? 0,
})

/**
 * 合并续写多段请求的 Token 用量：
 * - 累计输入/缓存/输出 Token 与工具调用次数供计费与归档统计使用；
 * - `lastRequest` 仅保留最后一段请求自身的用量，供上下文窗口占用展示与实测输入口径使用；
 * - 任一段没有回报用量时保留已有基线，绝不因第 2 段失败或空 usage 清零首段消耗。
 */
export const accumulateContinuationUsage = (
  base?: MessageUsage,
  current?: MessageUsage
): MessageUsage | undefined => {
  if (!base) {
    return current
  }
  if (!current) {
    return base
  }
  const total: MessageUsage = {
    input_tokens: (base.input_tokens ?? 0) + (current.input_tokens ?? 0),
    cache_creation_input_tokens:
      (base.cache_creation_input_tokens ?? 0) + (current.cache_creation_input_tokens ?? 0),
    cache_read_input_tokens:
      (base.cache_read_input_tokens ?? 0) + (current.cache_read_input_tokens ?? 0),
    output_tokens: (base.output_tokens ?? 0) + (current.output_tokens ?? 0),
    // 分段累计的上下文占比只看最后一段请求；若最后一段自身也是续写则沿用其 lastRequest。
    lastRequest: current.lastRequest ?? usageSnapshot(current),
  }
  if (base.server_tool_use || current.server_tool_use) {
    total.server_tool_use = {
      web_search_requests:
        (base.server_tool_use?.web_search_requests ?? 0) +
        (current.server_tool_use?.web_search_requests ?? 0),
      tool_search:
        (base.server_tool_use?.tool_search ?? 0) + (current.server_tool_use?.tool_search ?? 0),
    }
  }
  return total
}

/** 将 OpenAI / DeepSeek Chat Completions 的 `usage` 字段归一化并合并为内部统一的 `MessageUsage`（区分缓存命中与未命中输入 Token）。 */
export const mergeOpenAIUsage = (
  previous: MessageUsage | undefined,
  raw: {
    prompt_tokens?: unknown
    completion_tokens?: unknown
    prompt_cache_hit_tokens?: unknown
    prompt_tokens_details?: { cached_tokens?: unknown } | null
  }
): MessageUsage | undefined => {
  const prompt = raw.prompt_tokens
  const output = raw.completion_tokens
  const cache = raw.prompt_tokens_details?.cached_tokens ?? raw.prompt_cache_hit_tokens
  if (!count(prompt) && !count(output) && !count(cache)) {
    return previous
  }
  const total = count(prompt)
    ? prompt
    : (previous?.input_tokens ?? 0) + (previous?.cache_read_input_tokens ?? 0)
  const cached = Math.min(total, count(cache) ? cache : (previous?.cache_read_input_tokens ?? 0))
  return {
    input_tokens: total - cached,
    cache_creation_input_tokens: 0,
    cache_read_input_tokens: cached,
    output_tokens: count(output) ? output : (previous?.output_tokens ?? 0),
  }
}
