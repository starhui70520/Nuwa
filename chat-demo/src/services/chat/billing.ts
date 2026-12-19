/**
 * 模块职责：单条助手回复的 DeepSeek 官方分时段（高峰/空闲）与分模型档位（Flash/Pro）人民币费用估算及 1M 上下文窗口占用百分比计算。
 * 调用链与依赖：被消息气泡底部 Token 与费用详情浮层调用；依赖 `api/types.ts` 的 `MessageUsage` 与 `services/settings.ts` 渠道识别。
 * 核心约束：
 * - 时段严格按北京时间（`UTC+8`）判定：周一至周五（非法定节假日，或调休补班周末）`09:00-12:00` 与 `14:00-18:00` 为 `peak`，其余时段及法定节假日全天为半价 `off-peak`；
 * - 缓存未命中输入 Token = `input_tokens + cache_creation_input_tokens`，缓存命中输入 Token = `cache_read_input_tokens`；
 * - 上下文占用百分比以 `1,000,000` tokens 为基准封顶 `100%`。
 */
import type { MessageUsage } from '../api/types.js'
import { isUsingDeepSeekAccount, isUsingRankAIFree, useSettings } from '../settings.js'

type SettingsState = ReturnType<typeof useSettings.getState>

/** 计费时段枚举：`peak` 高峰标准价，`off-peak` 空闲五折优惠价。 */
export type BillingPeriod = 'peak' | 'off-peak'
/** 模型计费档位：`flash` 默认轻量档，`pro` 旗舰推理档。 */
export type BillingTier = 'flash' | 'pro'

/** 百万 Token 人民币单价三元组（缓存命中输入 / 缓存未命中输入 / 模型输出）。 */
export type TierPriceRates = {
  cacheHit: number
  cacheMiss: number
  output: number
}

/**
 * DeepSeek 官方价格表（元 / 百万 tokens）：
 * - flash: deepseek-flash / deepseek-v4.1-flash（及默认档）
 * - pro:   deepseek-v4-pro
 * 空闲时段价格为高峰时段价格的一半。
 */
const PEAK_RATES: Record<BillingTier, TierPriceRates> = {
  flash: {
    cacheHit: 0.04,
    cacheMiss: 2,
    output: 8,
  },
  pro: {
    cacheHit: 0.3,
    cacheMiss: 9,
    output: 27,
  },
}

const OFF_PEAK_RATES: Record<BillingTier, TierPriceRates> = {
  flash: {
    cacheHit: 0.02,
    cacheMiss: 1,
    output: 4,
  },
  pro: {
    cacheHit: 0.15,
    cacheMiss: 4.5,
    output: 13.5,
  },
}

/** 上下文窗口上限（1M tokens） */
const CONTEXT_WINDOW_TOKENS = 1_000_000

/**
 * 预留中国法定节假日/调休工作日日历服务接口：
 * 后续接入日历服务后调用 setChinaCalendarResolver 即可实时生效。
 * 返回 'holiday' 表示法定节假日（全天空闲），'workday' 表示调休补班日（按工作日计算），null 表示走默认周末规则。
 */
export type ChinaCalendarResolver = (beijingDateKey: string) => 'holiday' | 'workday' | null

let calendarResolver: ChinaCalendarResolver | null = null

/** 注入自定义中国法定节假日与调休补班日历解析器（传入 `null` 恢复默认周末规则）。 */
export const setChinaCalendarResolver = (resolver: ChinaCalendarResolver | null): void => {
  calendarResolver = resolver
}

/**
 * 按北京时间（UTC+8）判定指定时间戳属于高峰时段还是空闲时段：
 * 周一至周五（不含中国法定节假日）9:00-12:00、14:00-18:00 为高峰时段；
 * 其余时段（含周末及中国法定节假日全天）均为空闲时段。
 */
export const getBillingPeriod = (timestampMs: number): BillingPeriod => {
  const bj = new Date(timestampMs + 8 * 60 * 60 * 1000)
  const year = bj.getUTCFullYear()
  const month = String(bj.getUTCMonth() + 1).padStart(2, '0')
  const dayOfMonth = String(bj.getUTCDate()).padStart(2, '0')
  const dateKey = `${year}-${month}-${dayOfMonth}`

  const calendarDay = calendarResolver?.(dateKey) ?? null
  if (calendarDay === 'holiday') {
    return 'off-peak'
  }

  const weekday = bj.getUTCDay() // 0 = Sun, 6 = Sat
  const isWeekend = weekday === 0 || weekday === 6
  if (isWeekend && calendarDay !== 'workday') {
    return 'off-peak'
  }

  const hour = bj.getUTCHours()
  const isPeakHour = (hour >= 9 && hour < 12) || (hour >= 14 && hour < 18)
  return isPeakHour ? 'peak' : 'off-peak'
}

/**
 * 人民币计费仅适用于 DeepSeek 官方 / RankAI 白名单模型家族（`deepseek-chat`、`deepseek-reasoner`、
 * `deepseek-flash`、`deepseek-v4.1-flash`、`deepseek-v4-pro` 等 `deepseek-` 家族标识）。
 * 第三方历史消息的 `gemini-2.5-pro`、`o3-pro` 等模型不得仅因包含 `pro` 子串被误套官方费率。
 */
const DEEPSEEK_BILLABLE_MODEL_RE =
  /^deepseek-(?:chat|reasoner|flash|v\d+(?:\.\d+)*(?:-(?:flash|pro))?)$/

/** 判断模型标识是否属于可按 DeepSeek 官方 / RankAI 人民币价目估算的白名单家族。 */
export const isDeepSeekBillableModel = (model: string | null | undefined): boolean => {
  const normalized = (model ?? '').trim().toLowerCase()
  return DEEPSEEK_BILLABLE_MODEL_RE.test(normalized)
}

/** 根据模型名匹配价格档位：仅 DeepSeek 白名单家族中的 pro 档位走 deepseek-v4-pro，其余走 flash 档 */
export const resolveBillingTier = (model: string | null | undefined): BillingTier => {
  const normalized = (model ?? '').trim().toLowerCase()
  if (DEEPSEEK_BILLABLE_MODEL_RE.test(normalized) && /-pro(?:$|[-.])/.test(normalized)) {
    return 'pro'
  }
  return 'flash'
}

/** 当前设置是否属于支持计费估算的渠道（DeepSeek 账号 / DeepSeek 官方 API / RankAI 免费额度） */
export const isBillingSupportedSettings = (settings: SettingsState): boolean => {
  if (isUsingDeepSeekAccount(settings) || isUsingRankAIFree(settings)) {
    return true
  }
  const baseUrl = settings.apiBaseUrl.trim().toLowerCase()
  return !baseUrl || baseUrl.includes('deepseek.com')
}

/**
 * 单条回复是否展示人民币计费入口：
 * - 有 `usage` 是前提；
 * - 明确标记为 `rankai` / `deepseek` 来源的回复始终支持；
 * - 历史消息缺失 `billingSource` 时不得回退当前全局设置（否则会把第三方 Claude/GPT/Gemini 历史回复显示成人民币账单），
 *   仅当 `model` 确属 DeepSeek / RankAI 白名单家族时才支持估算。
 */
export const isReplyBillingSupported = (message: {
  model?: string | null
  billingSource?: 'deepseek' | 'rankai'
  usage?: unknown
}): boolean => {
  if (!message.usage) {
    return false
  }
  if (message.billingSource === 'rankai' || message.billingSource === 'deepseek') {
    return true
  }
  return isDeepSeekBillableModel(message.model)
}

/** 格式化人民币金额（去掉多余尾随 0，最多保留 8 位小数，如 0.01247408 / 0.000778 / 0） */
export const formatCny = (amount: number): string => {
  if (!Number.isFinite(amount) || amount <= 0) {
    return '0'
  }
  return amount.toFixed(8).replace(/\.?0+$/, '')
}

/** 格式化单价（如 0.02 / 0.3 / 1 / 4.5 / 27） */
export const formatUnitPrice = (price: number): string => {
  if (!Number.isFinite(price) || price <= 0) {
    return '0'
  }
  return Number.isInteger(price) ? String(price) : price.toFixed(4).replace(/\.?0+$/, '')
}

/** 单条助手回复的分项 Token 计数、适用费率、分项费用（元）及上下文窗口占用估算结果。 */
export type ReplyBillingEstimate = {
  tier: BillingTier
  period: BillingPeriod
  isFree: boolean
  rates: TierPriceRates
  cacheHitTokens: number
  cacheMissTokens: number
  outputTokens: number
  cacheHitCost: number
  cacheMissCost: number
  outputCost: number
  totalCost: number
  totalContextTokens: number
  contextPercent: number
}

/** 根据本轮 `MessageUsage`、模型名与消息创建时间戳计算分时段人民币费用估算明细。 */
export const calculateReplyBilling = ({
  usage,
  model,
  timestampMs,
  isFree,
}: {
  usage: MessageUsage
  model: string | null | undefined
  timestampMs: number
  isFree: boolean
}): ReplyBillingEstimate => {
  const tier = resolveBillingTier(model)
  const period = getBillingPeriod(timestampMs)
  const rates = period === 'peak' ? PEAK_RATES[tier] : OFF_PEAK_RATES[tier]

  // 费用与分项用量按多段续写累计后的 usage 计算；上下文窗口占用只看最后一次模型请求自身的输入与输出，
  // 避免续写时把首段请求重复计入上下文占比（FL-13）。
  const cacheHitTokens = Math.max(0, usage.cache_read_input_tokens || 0)
  const cacheMissTokens = Math.max(
    0,
    (usage.input_tokens || 0) + (usage.cache_creation_input_tokens || 0)
  )
  const outputTokens = Math.max(0, usage.output_tokens || 0)

  const cacheHitCost = (cacheHitTokens / 1_000_000) * rates.cacheHit
  const cacheMissCost = (cacheMissTokens / 1_000_000) * rates.cacheMiss
  const outputCost = (outputTokens / 1_000_000) * rates.output
  const totalCost = cacheHitCost + cacheMissCost + outputCost

  const contextUsage = usage.lastRequest ?? usage
  const contextCacheHitTokens = Math.max(0, contextUsage.cache_read_input_tokens || 0)
  const contextCacheMissTokens = Math.max(
    0,
    (contextUsage.input_tokens || 0) + (contextUsage.cache_creation_input_tokens || 0)
  )
  const contextOutputTokens = Math.max(0, contextUsage.output_tokens || 0)
  const totalContextTokens = contextCacheHitTokens + contextCacheMissTokens + contextOutputTokens
  const contextPercent = Math.min(100, Math.round((totalContextTokens / CONTEXT_WINDOW_TOKENS) * 100))

  return {
    tier,
    period,
    isFree,
    rates,
    cacheHitTokens,
    cacheMissTokens,
    outputTokens,
    cacheHitCost,
    cacheMissCost,
    outputCost,
    totalCost,
    totalContextTokens,
    contextPercent,
  }
}
