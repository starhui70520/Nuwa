/**
 * 模块职责：多渠道账户余额查询、跨币种格式化、按凭据指纹隔离的本地缓存及回复后延迟结算补刷状态管理。
 * 调用链与依赖：上游被侧边栏余额徽标、设置页及回复完成流程（`refreshBalanceAfterReply`）调用；下游依赖 `settings.ts`、`providerSession.ts`、`credentialTag.ts`、`anthropic.ts` 与 `client.ts`。
 * 核心约束：
 * - 支持 RankAI 托管 Key（`/v1/user/balance`）、DeepSeek 账号（`x-dsh-auth-token` 请求 `/user/balance`）、DeepSeek API Key、OpenRouter（`/api/v1/credits`）、SiliconFlow（`/v1/user/info`）与 OpenAI Dashboard Billing 兼容网关；Google Gemini 与官方 Anthropic 直连无通用余额接口直接返回 `null`；
 * - 本地 `localStorage` 缓存与在途请求均绑定 `getCredentialTag` 哈希标签，切换账号/协议/BaseURL 时立即中止在途请求并清空旧渠道余额，严防跨账号串显或把旧响应的 `dailyQuotaMode` 写回新会话；
 * - 非强制刷新受 15 秒冷却期保护；回复结束后立即刷新并在 2.5s、12s 二次补刷以覆盖服务端异步计费入账延迟。
 */
import { sameActiveProvider } from './providerSession.js'
import { isOfficialAnthropic } from './anthropic.js'
import { shortHash } from './credentialTag.js'
import { create } from 'zustand'
import {
  hasActiveCredential,
  hasPersonalRankAIKey,
  isUsingDeepSeekAccount,
  isUsingRankAIFree,
  isCurrentProvider,
  isCurrentRankChordSession,
  RANKAI_BASE_URL,
  setRankChordDailyQuotaMode,
  useSettings,
} from '../settings.js'
import { API_ORIGIN, appendUrlPath, getBaseOrigin } from './client.js'

/** 单笔有效赠金批次（含剩余额度、过期时间与渠道适用范围）。 */
export type GrantedCreditLot = {
  id: string
  remainingBalance: string
  expiresAt: string | null
  channelScope: string
}

/** 归一化后的账户余额视图模型，供 UI 徽标与余额详情页直接渲染。 */
export type AccountBalance = {
  currency: string
  totalBalance: string
  grantedBalance?: string
  toppedUpBalance?: string
  grantedLots?: GrantedCreditLot[]
  dailyQuotaMode?: string
  unlimited?: boolean
  formatted: string
  isAvailable: boolean
}

type SettingsState = ReturnType<typeof useSettings.getState>

type CachedBalance = {
  tag: string
  balance: AccountBalance
}

const CACHE_KEY = 'chat-demo:balance-cache'
const REQUEST_TIMEOUT_MS = 10_000
const REFRESH_COOLDOWN_MS = 15_000
const POST_REPLY_REFRESH_DELAY_MS = 2500
/** DeepSeek 官方余额常有 5~15 秒延迟入账，二次补刷避免下次打开 App 时突降引发「不聊天也扣费」错觉 */
const POST_REPLY_SETTLE_REFRESH_DELAY_MS = 12_000

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === 'object' && value !== null

const normalizeOrigin = (rawBaseUrl: string): string => getBaseOrigin(rawBaseUrl)

/** 生成当前生效凭据的脱敏隔离标签（不含明文密钥），用于本地余额缓存与并发响应归属校验。 */
const getCredentialTag = (state: SettingsState = useSettings.getState()): string | null => {
  if (!hasActiveCredential(state)) {
    return null
  }
  if (isUsingRankAIFree(state)) {
    if (!hasPersonalRankAIKey(state)) {
      return null
    }
    const key = state.rcRankaiApiKey?.trim() ?? ''
    return `rc:${state.rcUser?.id ?? ''}:${shortHash(key)}`
  }
  if (isUsingDeepSeekAccount(state)) {
    const token = state.dshToken ?? ''
    return `dsh:${shortHash(token)}`
  }
  const key = state.apiKey ?? ''
  return `key:${shortHash(normalizeOrigin(state.apiBaseUrl))}:${state.apiProtocol}:${shortHash(key)}`
}

const formatNumericAmount = (raw: string | number): string | null => {
  const numeric = typeof raw === 'number' ? raw : Number(raw.trim())
  if (!Number.isFinite(numeric)) {
    return null
  }
  if (typeof raw === 'string' && /^-?\d+\.\d{2}$/.test(raw.trim())) {
    return raw.trim()
  }
  if (numeric !== 0 && Math.abs(numeric) < 0.01) {
    return numeric.toFixed(4).replace(/0+$/, '').replace(/\.$/, '')
  }
  return numeric.toFixed(2)
}

const buildAccountBalance = (
  currency: string,
  rawTotal: string | number,
  isAvailable: boolean,
  extra?: Partial<
    Pick<
      AccountBalance,
      'grantedBalance' | 'toppedUpBalance' | 'grantedLots' | 'dailyQuotaMode' | 'unlimited'
    >
  >
): AccountBalance | null => {
  const amount = formatNumericAmount(rawTotal)
  if (!amount) {
    return null
  }

  const upperCurrency = currency.trim().toUpperCase()
  let formatted: string
  if (upperCurrency === 'CNY' || upperCurrency === 'RMB') {
    formatted = `¥${amount}`
  } else if (upperCurrency === 'USD') {
    formatted = `$${amount}`
  } else if (upperCurrency === 'EUR') {
    formatted = `€${amount}`
  } else {
    formatted = `${upperCurrency} ${amount}`
  }

  return {
    currency: upperCurrency,
    totalBalance: amount,
    formatted,
    isAvailable,
    ...extra,
  }
}

/** 解析 DeepSeek / RankAI 兼容的 `balance_infos` + `granted_lots` 响应体，按当前语言优先选取 CNY 或 USD。 */
const parseDeepSeekBalance = (payload: unknown, locale: string): AccountBalance | null => {
  if (!isRecord(payload) || !Array.isArray(payload.balance_infos)) {
    return null
  }
  const candidates: Array<{
    currency: string
    total: string | number
    granted?: string | number
    toppedUp?: string | number
    numeric: number
  }> = []
  for (const item of payload.balance_infos) {
    if (!isRecord(item) || typeof item.currency !== 'string') {
      continue
    }
    const total = item.total_balance
    if (typeof total !== 'string' && typeof total !== 'number') {
      continue
    }
    const numeric = typeof total === 'number' ? total : Number(total.trim())
    if (!Number.isFinite(numeric)) {
      continue
    }
    candidates.push({
      currency: item.currency,
      total,
      granted:
        typeof item.granted_balance === 'string' || typeof item.granted_balance === 'number'
          ? item.granted_balance
          : undefined,
      toppedUp:
        typeof item.topped_up_balance === 'string' || typeof item.topped_up_balance === 'number'
          ? item.topped_up_balance
          : undefined,
      numeric,
    })
  }
  if (candidates.length === 0) {
    return null
  }

  const preferredCurrency = locale.toLowerCase().startsWith('zh') ? 'CNY' : 'USD'
  const positive = candidates.filter((entry) => entry.numeric > 0)
  const pool = positive.length > 0 ? positive : candidates
  const chosen =
    pool.find((entry) => entry.currency.trim().toUpperCase() === preferredCurrency) ?? pool[0]
  if (!chosen) {
    return null
  }
  const isAvailable =
    typeof payload.is_available === 'boolean' ? payload.is_available : chosen.numeric > 0

  const grantedLots: GrantedCreditLot[] = []
  if (Array.isArray(payload.granted_lots)) {
    for (const rawLot of payload.granted_lots) {
      if (!isRecord(rawLot)) {
        continue
      }
      // 兼容服务端实际字段 remaining_balance 与文档字段 remaining_credits
      const rawRem = rawLot.remaining_balance ?? rawLot.remaining_credits
      if (typeof rawRem !== 'string' && typeof rawRem !== 'number') {
        continue
      }
      const formattedRem = formatNumericAmount(rawRem)
      if (!formattedRem) {
        continue
      }
      grantedLots.push({
        id: typeof rawLot.id === 'string' ? rawLot.id : String(grantedLots.length),
        remainingBalance: formattedRem,
        expiresAt: typeof rawLot.expires_at === 'string' ? rawLot.expires_at : null,
        channelScope: typeof rawLot.channel_scope === 'string' ? rawLot.channel_scope : 'global',
      })
    }
  }

  const grantedBalance =
    chosen.granted !== undefined ? (formatNumericAmount(chosen.granted) ?? undefined) : undefined
  const toppedUpBalance =
    chosen.toppedUp !== undefined ? (formatNumericAmount(chosen.toppedUp) ?? undefined) : undefined
  const dailyQuotaMode =
    typeof payload.app_daily_quota_mode === 'string' && payload.app_daily_quota_mode.trim()
      ? payload.app_daily_quota_mode.trim()
      : undefined
  const unlimited = typeof payload.unlimited === 'boolean' ? payload.unlimited : undefined

  return buildAccountBalance(chosen.currency, chosen.total, isAvailable, {
    ...(grantedBalance !== undefined ? { grantedBalance } : {}),
    ...(toppedUpBalance !== undefined ? { toppedUpBalance } : {}),
    ...(grantedLots.length > 0 ? { grantedLots } : {}),
    ...(dailyQuotaMode !== undefined ? { dailyQuotaMode } : {}),
    ...(unlimited !== undefined ? { unlimited } : {}),
  })
}

const fetchJson = async (
  url: string,
  headers: Record<string, string>,
  signal: AbortSignal
): Promise<unknown> => {
  if (signal.aborted || !isCurrentProvider()) {
    return null
  }
  const controller = new AbortController()
  const onAbort = () => controller.abort()
  signal.addEventListener('abort', onAbort, { once: true })
  const timer = window.setTimeout(() => controller.abort(), REQUEST_TIMEOUT_MS)
  try {
    const response = await fetch(url, {
      method: 'GET',
      redirect: 'error',
      headers,
      signal: controller.signal,
    })
    if (!response.ok) {
      return null
    }
    return (await response.json()) as unknown
  } catch {
    return null
  } finally {
    window.clearTimeout(timer)
    signal.removeEventListener('abort', onAbort)
  }
}

const toYmd = (timestamp: number): string => {
  const date = new Date(timestamp)
  const year = date.getFullYear()
  const month = String(date.getMonth() + 1).padStart(2, '0')
  const day = String(date.getDate()).padStart(2, '0')
  return `${year}-${month}-${day}`
}

/** 按当前全局设置自动路由并拉取对应渠道的账户余额。 */
const fetchBalanceForCurrentSettings = async (
  signal: AbortSignal
): Promise<AccountBalance | null> => {
  const state = useSettings.getState()
  if (!hasActiveCredential(state)) {
    return null
  }

  if (isUsingRankAIFree(state)) {
    if (!hasPersonalRankAIKey(state)) {
      return null
    }
    const rankaiKey = state.rcRankaiApiKey?.trim() ?? ''
    if (!rankaiKey) {
      return null
    }
    const rankaiOrigin = normalizeOrigin(RANKAI_BASE_URL)
    const authHeaders = { Authorization: `Bearer ${rankaiKey}` }
    const payload =
      (await fetchJson(appendUrlPath(rankaiOrigin, '/v1/user/balance'), authHeaders, signal)) ??
      (await fetchJson(appendUrlPath(rankaiOrigin, '/user/balance'), authHeaders, signal))
    return parseDeepSeekBalance(payload, state.locale)
  }

  if (isUsingDeepSeekAccount(state)) {
    const token = state.dshToken ?? ''
    // DeepSeek API 账号授权令牌需通过 x-dsh-auth-token 查询余额（Bearer 会返回 401）
    const payload = await fetchJson(
      `${API_ORIGIN}/user/balance`,
      { 'x-dsh-auth-token': token },
      signal
    )
    return parseDeepSeekBalance(payload, state.locale)
  }

  if (
    state.apiProtocol === 'gemini' ||
    (state.apiProtocol === 'anthropic' && isOfficialAnthropic(state.apiBaseUrl))
  ) {
    return null
  }

  const origin = normalizeOrigin(state.apiBaseUrl)
  const authHeaders = { Authorization: `Bearer ${state.apiKey ?? ''}` }

  const deepseekPayload =
    (await fetchJson(appendUrlPath(origin, '/user/balance'), authHeaders, signal)) ??
    (await fetchJson(appendUrlPath(origin, '/v1/user/balance'), authHeaders, signal))
  const direct = parseDeepSeekBalance(deepseekPayload, state.locale)
  if (direct) {
    return direct
  }

  const lowerOrigin = origin.toLowerCase()
  if (lowerOrigin.includes('openrouter.ai')) {
    const payload = await fetchJson(appendUrlPath(origin, '/api/v1/credits'), authHeaders, signal)
    const dataNode = isRecord(payload) && isRecord(payload.data) ? payload.data : payload
    if (
      isRecord(dataNode) &&
      typeof dataNode.total_credits === 'number' &&
      typeof dataNode.total_usage === 'number'
    ) {
      const remaining = dataNode.total_credits - dataNode.total_usage
      return buildAccountBalance('USD', remaining, remaining > 0)
    }
    return null
  }

  if (lowerOrigin.includes('siliconflow')) {
    const payload = await fetchJson(appendUrlPath(origin, '/v1/user/info'), authHeaders, signal)
    const dataNode = isRecord(payload) && isRecord(payload.data) ? payload.data : payload
    if (
      isRecord(dataNode) &&
      (typeof dataNode.totalBalance === 'string' || typeof dataNode.totalBalance === 'number')
    ) {
      const numeric = Number(dataNode.totalBalance)
      return buildAccountBalance('CNY', dataNode.totalBalance, numeric > 0)
    }
    return null
  }

  const subscription = await fetchJson(
    appendUrlPath(origin, '/v1/dashboard/billing/subscription'),
    authHeaders,
    signal
  )
  if (
    !isRecord(subscription) ||
    typeof subscription.hard_limit_usd !== 'number' ||
    !Number.isFinite(subscription.hard_limit_usd) ||
    subscription.hard_limit_usd <= 0 ||
    subscription.hard_limit_usd >= 10_000_000
  ) {
    return null
  }

  const now = Date.now()
  const startDate = toYmd(now - 99 * 86_400_000)
  const endDate = toYmd(now + 86_400_000)
  const usage = await fetchJson(
    appendUrlPath(origin, '/v1/dashboard/billing/usage', {
      start_date: startDate,
      end_date: endDate,
    }),
    authHeaders,
    signal
  )
  if (
    !isRecord(usage) ||
    typeof usage.total_usage !== 'number' ||
    !Number.isFinite(usage.total_usage)
  ) {
    return null
  }
  const remaining = subscription.hard_limit_usd - usage.total_usage / 100
  return buildAccountBalance('USD', remaining, remaining > 0)
}

const readCachedBalance = (expectedTag: string | null): AccountBalance | null => {
  if (!expectedTag) {
    return null
  }
  try {
    const raw = localStorage.getItem(CACHE_KEY)
    if (!raw) {
      return null
    }
    const parsed: unknown = JSON.parse(raw)
    if (!isRecord(parsed) || parsed.tag !== expectedTag || !isRecord(parsed.balance)) {
      return null
    }
    const {
      currency,
      totalBalance,
      formatted,
      isAvailable,
      grantedBalance,
      toppedUpBalance,
      grantedLots,
      dailyQuotaMode,
      unlimited,
    } = parsed.balance
    if (
      typeof currency !== 'string' ||
      typeof totalBalance !== 'string' ||
      typeof formatted !== 'string' ||
      typeof isAvailable !== 'boolean'
    ) {
      return null
    }
    return {
      currency,
      totalBalance,
      formatted,
      isAvailable,
      ...(typeof grantedBalance === 'string' ? { grantedBalance } : {}),
      ...(typeof toppedUpBalance === 'string' ? { toppedUpBalance } : {}),
      ...(Array.isArray(grantedLots) ? { grantedLots: grantedLots as GrantedCreditLot[] } : {}),
      ...(typeof dailyQuotaMode === 'string' ? { dailyQuotaMode } : {}),
      ...(typeof unlimited === 'boolean' ? { unlimited } : {}),
    }
  } catch {
    return null
  }
}

const writeCachedBalance = (entry: CachedBalance | null) => {
  try {
    if (!entry) {
      localStorage.removeItem(CACHE_KEY)
    } else {
      localStorage.setItem(CACHE_KEY, JSON.stringify(entry))
    }
  } catch {
    // 存储不可用时仅在内存中生效
  }
}

const initialTag = getCredentialTag()

/** 全局账户余额 Zustand Store（首屏同步水合匹配当前凭据标签的本地缓存）。 */
export const useBalance = create<{ balance: AccountBalance | null; loading: boolean }>(() => ({
  balance: readCachedBalance(initialTag),
  loading: false,
}))

let lastTag: string | null = initialTag
let lastFetchedAt = 0
let activeRequest: { tag: string; controller: AbortController } | null = null
let postReplyTimer = 0
let postReplySettleTimer = 0

/** 刷新当前生效凭据的账户余额；冷却期内非强制调用会跳过重复请求 */
export const refreshBalance = async (options?: { force?: boolean }): Promise<void> => {
  const state = useSettings.getState()
  const tag = getCredentialTag(state)
  if (!tag) {
    activeRequest?.controller.abort()
    activeRequest = null
    lastFetchedAt = 0
    writeCachedBalance(null)
    useBalance.setState({ balance: null, loading: false })
    return
  }

  if (!options?.force) {
    if (activeRequest && activeRequest.tag === tag) {
      return
    }
    if (
      Date.now() - lastFetchedAt < REFRESH_COOLDOWN_MS &&
      useBalance.getState().balance !== null
    ) {
      return
    }
  }

  if (activeRequest) {
    activeRequest.controller.abort()
    activeRequest = null
  }

  const controller = new AbortController()
  activeRequest = { tag, controller }
  useBalance.setState({ loading: true })

  try {
    const next = await fetchBalanceForCurrentSettings(controller.signal)
    if (controller.signal.aborted || getCredentialTag() !== tag || !isCurrentProvider()) {
      return
    }
    if (next) {
      if (isUsingRankAIFree(state)) {
        if (!isCurrentRankChordSession(state.rcGeneration)) {
          return
        }
        if (next.dailyQuotaMode) {
          try {
            setRankChordDailyQuotaMode(next.dailyQuotaMode)
          } catch {
            // 额度与持久化的账号状态必须一致。
            return
          }
        }
      }
      lastFetchedAt = Date.now()
      writeCachedBalance({ tag, balance: next })
      useBalance.setState({ balance: next, loading: false })
    } else {
      useBalance.setState({ loading: false })
    }
  } finally {
    if (activeRequest?.controller === controller) {
      activeRequest = null
      if (getCredentialTag() === tag) {
        useBalance.setState((state) => (state.loading ? { loading: false } : state))
      }
    }
  }
}

/** 每次回复结束后刷新余额，并在 2.5s 与 12s 补刷两次以覆盖服务端延迟计费入账 */
export const refreshBalanceAfterReply = (): void => {
  window.clearTimeout(postReplyTimer)
  window.clearTimeout(postReplySettleTimer)
  void refreshBalance({ force: true })
  postReplyTimer = window.setTimeout(() => {
    void refreshBalance({ force: true })
  }, POST_REPLY_REFRESH_DELAY_MS)
  postReplySettleTimer = window.setTimeout(() => {
    void refreshBalance({ force: true })
  }, POST_REPLY_SETTLE_REFRESH_DELAY_MS)
}

useSettings.subscribe((state, previous) => {
  const nextTag = getCredentialTag(state)
  if (nextTag === lastTag && sameActiveProvider(state, previous)) {
    return
  }
  lastTag = nextTag
  lastFetchedAt = 0
  clearTimeout(postReplyTimer)
  clearTimeout(postReplySettleTimer)
  activeRequest?.controller.abort()
  activeRequest = null
  if (!nextTag) {
    writeCachedBalance(null)
    useBalance.setState({ balance: null, loading: false })
    return
  }
  useBalance.setState({ balance: null, loading: false })
  if (typeof window !== 'undefined') {
    void refreshBalance({ force: true })
  }
})
