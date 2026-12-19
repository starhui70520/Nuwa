/**
 * 模块职责：RankAI 用户中心与计费资产接口客户端，封装托管密钥确保、钱包构成、积分账单流水、模型调用明细、订阅套餐查询/激活码兑换/超额开关、用户专属模型价目表及 PDF 用量明细单跨端导出。
 * 调用链与依赖：被设置页「余额与套餐」面板各 Tab 组件调用；底层复用 `rankchordAccount.ts` 的 `rcRawRequest`、`exchangeRankAIManagedKey`、`requireCurrentRankChordSession` 以及 `nativeBridge.ts` 文件保存能力。
 * 核心约束：
 * - 所有接口统一通过 `rankAIManagedRequest` 携带设备专属 RankAI 托管 API Key（`Bearer`），遇 HTTP 401 自动强制重新换取一次托管 Key 并重试；
 * - 每次异步 I/O 前后均校验 `rcGeneration` 与当前托管 Key 一致性，若中途发生账号登出或切换立即抛 `409 account_changed`，杜绝跨账号写入计费模式或触发余额刷新；
 * - 金额与单价字段保留服务端高精度字符串，经 `formatRankAICredits` / `formatPriceCredits` 格式化展示以避免浮点数精度丢失。
 */
import { DeepSeekMigration, isNativeAndroid, isNativeIos } from '../nativeBridge.js'
import {
  isRankChordSignedIn,
  setRankChordDailyQuotaMode,
  useSettings,
} from '../settings.js'
import { refreshBalance } from './balance.js'
import {
  exchangeRankAIManagedKey,
  requireCurrentRankChordSession,
  parseJsonOrThrow,
  RANKAI_ORIGIN,
  RankChordApiError,
  rcRawRequest,
  type RawHttpResult,
} from './rankchordAccount.js'

/** RankAI 钱包中的单笔赠金批次信息。 */
export type RankAIGiftLot = {
  id: string
  remainingCredits: string
  expiresAt: string | null
  channelScope: string
  createdAt: string | null
}

/** RankAI 账户钱包完整资产与消耗统计模型。 */
export type RankAIWallet = {
  balanceCredits: string
  reservedCredits: string
  availableCredits: string
  cashAvailableCredits: string
  giftAvailableCredits: string
  legacyAvailableCredits: string
  packageAvailableCredits: string
  paidAvailableCredits: string
  billingMode: string
  unlimited: boolean
  planAllowOverage: boolean
  giftLots: RankAIGiftLot[]
  todayConsumedCredits: string | null
  monthConsumedCredits: string
  lifetimeConsumedCredits: string
}

/** RankAI 余额变动账单流水条目。 */
export type RankAIJournalEntry = {
  id: string
  kind: string
  deltaCredits: string
  balanceAfterCredits: string
  reason: string
  operation: string
  modelSlug: string
  createdAt: string
}

/** 单次模型调用的多模态 Token 与时长消耗明细。 */
export type RankAIInvocationUsage = {
  inputTokens: number
  outputTokens: number
  cachedInputTokens: number
  cacheCreationInputTokens: number
  reasoningTokens: number
  imageUnits: number
  audioSeconds: number
  videoSeconds: number
}

/** 模型调用查询区间内的聚合汇总指标。 */
export type RankAIInvocationSummary = {
  invocationCount: number
  succeededCount: number
  failedCount: number
  inputTokens: number
  outputTokens: number
  cachedInputTokens: number
  settledCredits: string
  averageDurationMs: number
}

/** 单条模型调用历史记录详情。 */
export type RankAIInvocationItem = {
  id: string
  apiTokenName: string
  logicalModel: string
  modelDisplayName: string
  modelKind: string
  status: string
  usage: RankAIInvocationUsage
  reservedCredits: string
  settledCredits: string
  errorCode: string | null
  startedAt: string
  completedAt: string | null
  durationMs: number | null
}

/** 模型调用记录游标分页响应结构。 */
export type RankAIInvocationPage = {
  from: string
  to: string
  summary: RankAIInvocationSummary
  items: RankAIInvocationItem[]
  nextCursor: string | null
}

/** 用户订阅套餐详情及当前周期剩余额度。 */
export type RankAISubscription = {
  id: string
  planId: string
  name: string
  planKind: string
  quotaDisplayMode: 'explicit' | 'percentage' | 'hidden'
  discountBps: number
  discountModelSlugs: string[]
  status: 'active' | 'expired' | 'cancelled' | string
  monthlyCredits: string
  remainingCredits: string
  startsAt: string
  endsAt: string
  currentCycleEndsAt: string
}

/** 激活码兑换订阅套餐结果（含幂等重放标记 `replayed`）。 */
export type RankAIRedeemResult = {
  subscriptionId: string
  replayed: boolean
  endsAt: string
  currentCycleEndsAt: string
}

/** 模型长上下文阶梯定价档位。 */
export type RankAIContextTier = {
  minInputTokens: number
  inputTokenCredits: string
  cacheCreationTokenCredits: string
  cachedInputTokenCredits: string
  outputTokenCredits: string
  reasoningTokenCredits: string
}

/** 模型分时段或节假日折扣定价规则。 */
export type RankAITimePricingRule = {
  label: string
  startTime: string
  endTime: string
  multiplierBps: number
  dayScope: string
}

/** 当前用户授权可用的逻辑模型完整价目定义。 */
export type RankAIModelPrice = {
  logicalModelId: string
  slug: string
  publicName: string
  kind: string
  packageName: string
  channelCount: number
  inputTokenCredits: string
  cacheCreationTokenCredits: string
  cachedInputTokenCredits: string
  outputTokenCredits: string
  reasoningTokenCredits: string
  imageUnitCredits: string
  audioSecondCredits: string
  videoSecondCredits: string
  requestCredits: string
  minimumCredits: string
  contextTiers: RankAIContextTier[]
  timePricingRules: RankAITimePricingRule[]
}

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === 'object' && value !== null

const toStr = (value: unknown, fallback = ''): string => {
  if (typeof value === 'string') {
    return value
  }
  if (typeof value === 'number' && Number.isFinite(value)) {
    return String(value)
  }
  return fallback
}

const toNum = (value: unknown, fallback = 0): number => {
  if (typeof value === 'number' && Number.isFinite(value)) {
    return value
  }
  if (typeof value === 'string') {
    const parsed = Number(value.trim())
    if (Number.isFinite(parsed)) {
      return parsed
    }
  }
  return fallback
}

/** 将 Credits 字符串格式化为清晰的人民币数值字符串（至少保留 2 位，超小非零保留 4 位） */
export const formatRankAICredits = (raw: string | number | null | undefined): string => {
  const num = toNum(raw, Number.NaN)
  if (!Number.isFinite(num)) {
    return '0.00'
  }
  if (num !== 0 && Math.abs(num) < 0.01) {
    return num.toFixed(4).replace(/0+$/, '').replace(/\.$/, '')
  }
  return num.toFixed(2)
}

/** 格式化模型单价（去除末尾多余的 0，最少保留 2 位） */
export const formatPriceCredits = (raw: string | number | null | undefined): string => {
  const num = toNum(raw, Number.NaN)
  if (!Number.isFinite(num)) {
    return '0.00'
  }
  if (num === 0) {
    return '0'
  }
  if (Math.abs(num) < 0.01) {
    return num.toFixed(6).replace(/0+$/, '').replace(/\.$/, '')
  }
  const fixed = num.toFixed(4).replace(/0+$/, '').replace(/\.$/, '')
  const parts = fixed.split('.')
  if (parts.length === 1) {
    return `${parts[0]}.00`
  }
  if (parts[1].length === 1) {
    return `${parts[0]}.${parts[1]}0`
  }
  return fixed
}

/** 确保当前 RankChord 账号已持有设备专属 RankAI 托管 API Key */
export const ensurePersonalRankAIKey = async (forceExchange = false): Promise<string> => {
  const state = useSettings.getState()
  requireCurrentRankChordSession(state.rcGeneration)
  if (!isRankChordSignedIn(state)) {
    throw new RankChordApiError(401, 'unauthorized', '请先登录 RankChord 账号')
  }
  const existing = state.rcRankaiApiKey?.trim()
  if (existing && !forceExchange) {
    return existing
  }
  const ok = await exchangeRankAIManagedKey({ force: true, silent: false })
  requireCurrentRankChordSession(state.rcGeneration)
  const fresh = useSettings.getState().rcRankaiApiKey?.trim()
  if (ok && fresh) {
    return fresh
  }
  throw new RankChordApiError(
    401,
    'managed_key_unavailable',
    '暂未获取到当前设备的托管密钥，请检查网络或重新登录 RankChord 账号'
  )
}

/** 向 RankAI 发起托管 Key 鉴权请求；若遇 401 自动重新换取托管 Key 并重试一次 */
const rankAIManagedRequest = async (
  path: string,
  options: {
    method?: string
    headers?: Record<string, string>
    body?: string
    responseBase64?: boolean
  } = {}
): Promise<RawHttpResult> => {
  const { rcGeneration } = useSettings.getState()
  let apiKey = await ensurePersonalRankAIKey(false)
  const requireOwner = () => {
    requireCurrentRankChordSession(rcGeneration)
    if (useSettings.getState().rcRankaiApiKey?.trim() !== apiKey) {
      throw new RankChordApiError(409, 'account_changed', '账号状态已变化，请重试')
    }
  }
  requireOwner()
  const url = `${RANKAI_ORIGIN}${path}`
  const execute = (key: string) =>
    rcRawRequest(url, {
      ...options,
      headers: {
        ...(options.headers ?? {}),
        Authorization: `Bearer ${key}`,
      },
    })

  let raw = await execute(apiKey)
  requireOwner()
  if (raw.status === 401) {
    apiKey = await ensurePersonalRankAIKey(true)
    requireOwner()
    raw = await execute(apiKey)
    requireOwner()
  }
  return raw
}

/** GET /v1/user/wallet — 完整钱包构成详情 */
export const fetchRankAIWallet = async (): Promise<RankAIWallet> => {
  const { rcGeneration } = useSettings.getState()
  const raw = await rankAIManagedRequest('/v1/user/wallet', { method: 'GET' })
  const data = parseJsonOrThrow<Record<string, unknown>>(raw)
  const billingMode = toStr(data?.billing_mode, 'unlimited').trim() || 'unlimited'
  requireCurrentRankChordSession(rcGeneration)
  setRankChordDailyQuotaMode(billingMode)

  const rawLots = Array.isArray(data?.gift_lots) ? data.gift_lots : []
  const giftLots: RankAIGiftLot[] = []
  for (const item of rawLots) {
    if (!isRecord(item)) {
      continue
    }
    giftLots.push({
      id: toStr(item.id, String(giftLots.length)),
      remainingCredits: toStr(item.remaining_credits ?? item.remaining_balance, '0'),
      expiresAt: typeof item.expires_at === 'string' ? item.expires_at : null,
      channelScope: toStr(item.channel_scope, 'global'),
      createdAt: typeof item.created_at === 'string' ? item.created_at : null,
    })
  }

  return {
    balanceCredits: toStr(data?.balance_credits, '0'),
    reservedCredits: toStr(data?.reserved_credits, '0'),
    availableCredits: toStr(data?.available_credits, '0'),
    cashAvailableCredits: toStr(
      data?.cash_available_credits ?? data?.cash_remaining_credits,
      '0'
    ),
    giftAvailableCredits: toStr(
      data?.gift_available_credits ?? data?.gift_remaining_credits,
      '0'
    ),
    legacyAvailableCredits: toStr(
      data?.legacy_available_credits ?? data?.legacy_remaining_credits,
      '0'
    ),
    packageAvailableCredits: toStr(
      data?.package_available_credits ?? data?.package_remaining_credits,
      '0'
    ),
    paidAvailableCredits: toStr(
      data?.paid_available_credits ?? data?.paid_remaining_credits,
      '0'
    ),
    billingMode,
    unlimited: Boolean(data?.unlimited),
    planAllowOverage: Boolean(data?.plan_allow_overage),
    giftLots,
    todayConsumedCredits:
      data?.today_consumed_credits !== undefined && data?.today_consumed_credits !== null
        ? toStr(data.today_consumed_credits, '0')
        : null,
    monthConsumedCredits: toStr(data?.month_consumed_credits, '0'),
    lifetimeConsumedCredits: toStr(data?.lifetime_consumed_credits, '0'),
  }
}

/** GET /v1/user/credits/journal — 余额流水与账单明细 */
export const fetchRankAIJournal = async (): Promise<RankAIJournalEntry[]> => {
  const raw = await rankAIManagedRequest('/v1/user/credits/journal', { method: 'GET' })
  const data = parseJsonOrThrow<unknown>(raw)
  const list = Array.isArray(data)
    ? data
    : isRecord(data) && Array.isArray(data.items)
      ? data.items
      : []

  const entries: RankAIJournalEntry[] = []
  for (const item of list) {
    if (!isRecord(item)) {
      continue
    }
    const facts = isRecord(item.facts) ? item.facts : null
    entries.push({
      id: toStr(item.id, String(entries.length)),
      kind: toStr(item.kind, 'adjustment'),
      deltaCredits: toStr(item.delta_credits, '0'),
      balanceAfterCredits: toStr(item.balance_after_credits, '0'),
      reason: facts ? toStr(facts.reason, '') : '',
      operation: facts ? toStr(facts.operation, '') : '',
      modelSlug: facts ? toStr(facts.model_slug ?? facts.logical_model, '') : '',
      createdAt: toStr(item.created_at, ''),
    })
  }
  return entries
}

/** GET /v1/user/invocations — 模型调用历史记录 */
export const fetchRankAIInvocations = async (params?: {
  from?: string
  to?: string
  model?: string
  status?: string
  limit?: number
  cursor?: string | null
}): Promise<RankAIInvocationPage> => {
  const search = new URLSearchParams()
  if (params?.from) {
    search.set('from', params.from)
  }
  if (params?.to) {
    search.set('to', params.to)
  }
  if (params?.model) {
    search.set('model', params.model)
  }
  if (params?.status) {
    search.set('status', params.status)
  }
  search.set('limit', String(params?.limit ?? 30))
  if (params?.cursor) {
    search.set('cursor', params.cursor)
  }

  const raw = await rankAIManagedRequest(`/v1/user/invocations?${search.toString()}`, {
    method: 'GET',
  })
  const data = parseJsonOrThrow<Record<string, unknown>>(raw)
  const sum = isRecord(data?.summary) ? data.summary : {}
  const rawItems = Array.isArray(data?.items) ? data.items : []
  const items: RankAIInvocationItem[] = []

  for (const entry of rawItems) {
    if (!isRecord(entry)) {
      continue
    }
    const usage = isRecord(entry.usage) ? entry.usage : {}
    items.push({
      id: toStr(entry.id, String(items.length)),
      apiTokenName: toStr(entry.api_token_name, ''),
      logicalModel: toStr(entry.logical_model, ''),
      modelDisplayName: toStr(entry.model_display_name ?? entry.logical_model, ''),
      modelKind: toStr(entry.model_kind, 'chat'),
      status: toStr(entry.status, 'unknown'),
      usage: {
        inputTokens: toNum(usage.input_tokens, 0),
        outputTokens: toNum(usage.output_tokens, 0),
        cachedInputTokens: toNum(usage.cached_input_tokens, 0),
        cacheCreationInputTokens: toNum(usage.cache_creation_input_tokens, 0),
        reasoningTokens: toNum(usage.reasoning_tokens, 0),
        imageUnits: toNum(usage.image_units, 0),
        audioSeconds: toNum(usage.audio_seconds, 0),
        videoSeconds: toNum(usage.video_seconds, 0),
      },
      reservedCredits: toStr(entry.reserved_credits, '0'),
      settledCredits: toStr(entry.settled_credits, '0'),
      errorCode: typeof entry.error_code === 'string' && entry.error_code ? entry.error_code : null,
      startedAt: toStr(entry.started_at, ''),
      completedAt: typeof entry.completed_at === 'string' ? entry.completed_at : null,
      durationMs:
        typeof entry.duration_ms === 'number' && Number.isFinite(entry.duration_ms)
          ? entry.duration_ms
          : null,
    })
  }

  return {
    from: toStr(data?.from, ''),
    to: toStr(data?.to, ''),
    summary: {
      invocationCount: toNum(sum.invocation_count, 0),
      succeededCount: toNum(sum.succeeded_count, 0),
      failedCount: toNum(sum.failed_count, 0),
      inputTokens: toNum(sum.input_tokens, 0),
      outputTokens: toNum(sum.output_tokens, 0),
      cachedInputTokens: toNum(sum.cached_input_tokens, 0),
      settledCredits: toStr(sum.settled_credits, '0'),
      averageDurationMs: toNum(sum.average_duration_ms, 0),
    },
    items,
    nextCursor: typeof data?.next_cursor === 'string' && data.next_cursor ? data.next_cursor : null,
  }
}

/** GET /v1/user/subscriptions — 我的订阅套餐列表 */
export const fetchRankAISubscriptions = async (): Promise<RankAISubscription[]> => {
  const raw = await rankAIManagedRequest('/v1/user/subscriptions', { method: 'GET' })
  const data = parseJsonOrThrow<unknown>(raw)
  const list = Array.isArray(data)
    ? data
    : isRecord(data) && Array.isArray(data.items)
      ? data.items
      : []

  const subs: RankAISubscription[] = []
  for (const item of list) {
    if (!isRecord(item)) {
      continue
    }
    const rawMode = toStr(item.quota_display_mode, 'explicit')
    const quotaDisplayMode: 'explicit' | 'percentage' | 'hidden' =
      rawMode === 'percentage' || rawMode === 'hidden' ? rawMode : 'explicit'
    const discountModelSlugs = Array.isArray(item.discount_model_slugs)
      ? item.discount_model_slugs.filter((s): s is string => typeof s === 'string')
      : []

    subs.push({
      id: toStr(item.id, String(subs.length)),
      planId: toStr(item.plan_id, ''),
      name: toStr(item.name, 'RankAI Plan'),
      planKind: toStr(item.plan_kind, 'quota'),
      quotaDisplayMode,
      discountBps: toNum(item.discount_bps, 0),
      discountModelSlugs,
      status: toStr(item.status, 'active'),
      monthlyCredits: toStr(item.monthly_credits, '0'),
      remainingCredits: toStr(item.remaining_credits, '0'),
      startsAt: toStr(item.starts_at, ''),
      endsAt: toStr(item.ends_at, ''),
      currentCycleEndsAt: toStr(item.current_cycle_ends_at, ''),
    })
  }
  return subs
}

/** POST /v1/user/subscriptions/redeem — 激活码兑换订阅套餐 */
export const redeemRankAISubscription = async (code: string): Promise<RankAIRedeemResult> => {
  const { rcGeneration } = useSettings.getState()
  const raw = await rankAIManagedRequest('/v1/user/subscriptions/redeem', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ code: code.trim() }),
  })
  const data = parseJsonOrThrow<Record<string, unknown>>(raw)
  requireCurrentRankChordSession(rcGeneration)
  void refreshBalance({ force: true })
  return {
    subscriptionId: toStr(data?.subscription_id, ''),
    replayed: Boolean(data?.replayed),
    endsAt: toStr(data?.ends_at, ''),
    currentCycleEndsAt: toStr(data?.current_cycle_ends_at, ''),
  }
}

/** PATCH /v1/user/subscriptions/settings — 套餐超额顺延扣余额开关 */
export const updateRankAISubscriptionSettings = async (
  planAllowOverage: boolean
): Promise<boolean> => {
  const raw = await rankAIManagedRequest('/v1/user/subscriptions/settings', {
    method: 'PATCH',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ plan_allow_overage: planAllowOverage }),
  })
  const data = parseJsonOrThrow<Record<string, unknown>>(raw)
  return Boolean(data?.plan_allow_overage ?? planAllowOverage)
}

/** GET /v1/user/model-prices — 当前用户专属折后模型价格 */
export const fetchRankAIModelPrices = async (): Promise<RankAIModelPrice[]> => {
  const raw = await rankAIManagedRequest('/v1/user/model-prices', { method: 'GET' })
  const data = parseJsonOrThrow<unknown>(raw)
  const list = Array.isArray(data)
    ? data
    : isRecord(data) && Array.isArray(data.items)
      ? data.items
      : []

  const models: RankAIModelPrice[] = []
  for (const item of list) {
    if (!isRecord(item)) {
      continue
    }
    const rawTiers = Array.isArray(item.context_tiers) ? item.context_tiers : []
    const contextTiers: RankAIContextTier[] = []
    for (const tier of rawTiers) {
      if (!isRecord(tier)) {
        continue
      }
      contextTiers.push({
        minInputTokens: toNum(tier.min_input_tokens, 0),
        inputTokenCredits: toStr(tier.input_token_credits, '0'),
        cacheCreationTokenCredits: toStr(tier.cache_creation_token_credits, '0'),
        cachedInputTokenCredits: toStr(tier.cached_input_token_credits, '0'),
        outputTokenCredits: toStr(tier.output_token_credits, '0'),
        reasoningTokenCredits: toStr(tier.reasoning_token_credits, '0'),
      })
    }

    const rawRules = Array.isArray(item.time_pricing_rules) ? item.time_pricing_rules : []
    const timePricingRules: RankAITimePricingRule[] = []
    for (const rule of rawRules) {
      if (!isRecord(rule)) {
        continue
      }
      timePricingRules.push({
        label: toStr(rule.label, ''),
        startTime: toStr(rule.start_time, ''),
        endTime: toStr(rule.end_time, ''),
        multiplierBps: toNum(rule.multiplier_bps, 10000),
        dayScope: toStr(rule.day_scope, 'all'),
      })
    }

    models.push({
      logicalModelId: toStr(item.logical_model_id, String(models.length)),
      slug: toStr(item.slug, ''),
      publicName: toStr(item.public_name ?? item.slug, ''),
      kind: toStr(item.kind, 'chat'),
      packageName: toStr(item.package_name, ''),
      channelCount: toNum(item.channel_count, 0),
      inputTokenCredits: toStr(item.input_token_credits, '0'),
      cacheCreationTokenCredits: toStr(item.cache_creation_token_credits, '0'),
      cachedInputTokenCredits: toStr(item.cached_input_token_credits, '0'),
      outputTokenCredits: toStr(item.output_token_credits, '0'),
      reasoningTokenCredits: toStr(item.reasoning_token_credits, '0'),
      imageUnitCredits: toStr(item.image_unit_credits, '0'),
      audioSecondCredits: toStr(item.audio_second_credits, '0'),
      videoSecondCredits: toStr(item.video_second_credits, '0'),
      requestCredits: toStr(item.request_credits, '0'),
      minimumCredits: toStr(item.minimum_credits, '0'),
      contextTiers,
      timePricingRules,
    })
  }
  return models
}

const base64ToBlob = (base64: string, mimeType: string): Blob => {
  const binary = atob(base64)
  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i += 1) {
    bytes[i] = binary.charCodeAt(i)
  }
  return new Blob([bytes], { type: mimeType })
}

/** GET /v1/user/usage-statement.pdf — 导出 PDF 用量明细单并原生保存或分享 */
export const exportRankAIUsageStatementPdf = async (params: {
  from?: string
  to?: string
  fileName: string
  mode: 'save' | 'share'
}): Promise<{ savedPath?: string }> => {
  const search = new URLSearchParams()
  if (params.from) {
    search.set('from', params.from)
  }
  if (params.to) {
    search.set('to', params.to)
  }
  const query = search.toString()
  const path = query ? `/v1/user/usage-statement.pdf?${query}` : '/v1/user/usage-statement.pdf'

  const raw = await rankAIManagedRequest(path, {
    method: 'GET',
    headers: { Accept: 'application/pdf' },
    responseBase64: true,
  })
  if (raw.status < 200 || raw.status >= 300) {
    parseJsonOrThrow<never>(raw)
  }
  const base64 = raw.bodyBase64?.trim()
  if (!base64) {
    throw new RankChordApiError(500, 'empty_pdf', '未获取到有效的 PDF 用量明细单')
  }

  if (isNativeAndroid() || isNativeIos()) {
    const res = await DeepSeekMigration.saveFileToDocuments({
      name: params.fileName,
      data: base64,
      mode: params.mode,
    })
    return { savedPath: res?.savedPath }
  }

  const blob = base64ToBlob(base64, 'application/pdf')
  if (
    params.mode === 'share' &&
    typeof navigator !== 'undefined' &&
    typeof navigator.share === 'function'
  ) {
    const pdfFile = new File([blob], params.fileName, { type: 'application/pdf' })
    const canShareFiles =
      typeof navigator.canShare !== 'function' || navigator.canShare({ files: [pdfFile] })
    if (canShareFiles) {
      try {
        await navigator.share({ files: [pdfFile], title: params.fileName })
        return {}
      } catch (error) {
        if (error instanceof DOMException && error.name === 'AbortError') {
          return {}
        }
        // 浏览器系统分享不可用或被拒绝时回退为本地下载
      }
    }
  }
  const url = URL.createObjectURL(blob)
  try {
    const a = document.createElement('a')
    a.href = url
    a.download = params.fileName
    document.body.appendChild(a)
    a.click()
    a.remove()
  } finally {
    setTimeout(() => URL.revokeObjectURL(url), 10_000)
  }
  return {}
}
