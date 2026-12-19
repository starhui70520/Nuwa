/**
 * 模块职责：实现 RankAI 托管通道的钱包与账单数据客户端（`NativeRankAIBalanceClient`）及五合一“额度与账单中心”视图组件（`NativeRankAIBalanceView`：概览、套餐兑换与超额顺延、流水账单、调用明细分页、专属模型阶梯/分时价目表与 PDF 对账单导出）。
 * 调用链与依赖：
 * - 上游由设置页或账号余额详情页挂载 `NativeRankAIBalanceView`；
 * - 下游依赖 `@kit.RemoteCommunicationKit`（`rcp` 零重定向请求）、`@kit.CoreFileKit`（保存 PDF）、`@kit.ShareKit`（分享 PDF）、`NativeRankChordAccount.ets`（托管密钥自动置换与每日签到）、`NativeFileSystem.ets`、`NativeImmersiveUI.ets` 与 `NativeLocation.ets`。
 * 核心约束：
 * 1. 托管密钥懒置换与 401 自愈：所有 RankAI 用户账单接口统一使用设备绑定的 `rankaiApiKey` 鉴权；若密钥缺失或返回 HTTP 401，自动调用 `exchangeManagedRankAIKey(..., force=true)` 刷新托管密钥并透明重试一次，同时在每次跨异步点通过 `currentRankChordSession` 强校验会话世代未切换。
 * 2. 东八区时间对齐：每日签到、账单短日期与“本月”PDF 导出起点均严格按北京时间（UTC+8）自然日/自然月零点对齐。
 */
import { common } from '@kit.AbilityKit';
import { uniformTypeDescriptor } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { rcp } from '@kit.RemoteCommunicationKit';
import { systemShare } from '@kit.ShareKit';
import { ensureNativeDirectory } from './NativeFileSystem';
import { NATIVE_CARD_CLICK_EFFECT, NATIVE_PILL_CLICK_EFFECT, triggerNativeHaptic } from './NativeImmersiveUI';
import { NativeLocale } from './NativeLocation';
import {
  beijingDateYmd,
  isRankAIDailyGrantMode,
  NativeRankChordApiError,
  NativeRankChordController,
  NativeRankChordSession,
  RANKAI_API_ORIGIN,
  RANKAI_CONSOLE_URL,
  currentRankChordSession,
  setRankChordQuotaMode,
} from './NativeRankChordAccount';

type BalanceTabId = 'overview' | 'subscriptions' | 'journal' | 'invocations' | 'prices';
type PdfRangeId = '7d' | '30d' | 'month';

/** 单笔 RankAI 有效赠金批次记录。 */
export interface NativeRankAIGiftLot {
  id: string;
  remainingCredits: string;
  expiresAt: string;
  channelScope: string;
}

/** RankAI 钱包全景状态（总可用、充值、赠金、预扣、计费模式、超额顺延开关、赠金批次及今日/本月/累计消耗）。 */
export interface NativeRankAIWallet {
  balanceCredits: string;
  reservedCredits: string;
  availableCredits: string;
  cashAvailableCredits: string;
  giftAvailableCredits: string;
  billingMode: string;
  unlimited: boolean;
  planAllowOverage: boolean;
  giftLots: NativeRankAIGiftLot[];
  todayConsumedCredits: string;
  hasTodayConsumed: boolean;
  monthConsumedCredits: string;
  lifetimeConsumedCredits: string;
}

/** 单条余额变动流水账单条目。 */
export interface NativeRankAIJournalEntry {
  id: string;
  kind: string;
  deltaCredits: string;
  balanceAfterCredits: string;
  detail: string;
  createdAt: string;
}

/** 模型调用记录列表顶部的汇总统计指标。 */
export interface NativeRankAIInvocationSummary {
  invocationCount: number;
  succeededCount: number;
  failedCount: number;
  inputTokens: number;
  outputTokens: number;
  cachedInputTokens: number;
  settledCredits: string;
}

/** 单次模型调用明细记录（模型名、状态、输入/输出/缓存命中 Token、结算金额、错误码与耗时）。 */
export interface NativeRankAIInvocationItem {
  id: string;
  logicalModel: string;
  modelDisplayName: string;
  status: string;
  inputTokens: number;
  outputTokens: number;
  cachedInputTokens: number;
  settledCredits: string;
  errorCode: string;
  startedAt: string;
  durationMs: number;
}

/** 模型调用记录游标分页响应。 */
export interface NativeRankAIInvocationPage {
  summary: NativeRankAIInvocationSummary;
  items: NativeRankAIInvocationItem[];
  nextCursor: string;
}

/** 用户已开通或历史订阅套餐条目。 */
export interface NativeRankAISubscription {
  id: string;
  name: string;
  quotaDisplayMode: string;
  discountBps: number;
  status: string;
  monthlyCredits: string;
  remainingCredits: string;
  endsAt: string;
  currentCycleEndsAt: string;
}

/** 激活码兑换订阅套餐结果（含幂等重放标记 `replayed`）。 */
export interface NativeRankAIRedeemResult {
  subscriptionId: string;
  replayed: boolean;
}

/** 模型长上下文阶梯定价档位。 */
export interface NativeRankAIContextTier {
  minInputTokens: number;
  inputTokenCredits: string;
  outputTokenCredits: string;
}

/** 模型分时段或节假日倍率折扣规则。 */
export interface NativeRankAITimePricingRule {
  label: string;
  startTime: string;
  endTime: string;
  multiplierBps: number;
}

/** 单个已授权逻辑模型的完整价目表配置。 */
export interface NativeRankAIModelPrice {
  id: string;
  slug: string;
  publicName: string;
  kind: string;
  packageName: string;
  inputTokenCredits: string;
  cachedInputTokenCredits: string;
  outputTokenCredits: string;
  reasoningTokenCredits: string;
  requestCredits: string;
  contextTiers: NativeRankAIContextTier[];
  timePricingRules: NativeRankAITimePricingRule[];
}

interface RawErrorDetail {
  code?: string;
  message?: string;
}

interface RawErrorEnvelope {
  error?: RawErrorDetail;
}

interface RawGiftLot {
  id?: string;
  remaining_credits?: string | number;
  remaining_balance?: string | number;
  expires_at?: string | null;
  channel_scope?: string;
}

interface RawWallet {
  balance_credits?: string | number;
  reserved_credits?: string | number;
  available_credits?: string | number;
  cash_available_credits?: string | number;
  cash_remaining_credits?: string | number;
  gift_available_credits?: string | number;
  gift_remaining_credits?: string | number;
  billing_mode?: string;
  unlimited?: boolean;
  plan_allow_overage?: boolean;
  gift_lots?: RawGiftLot[];
  today_consumed_credits?: string | number | null;
  month_consumed_credits?: string | number;
  lifetime_consumed_credits?: string | number;
}

interface RawJournalFacts {
  reason?: string;
  operation?: string;
  model_slug?: string;
  logical_model?: string;
}

interface RawJournalItem {
  id?: string;
  kind?: string;
  delta_credits?: string | number;
  balance_after_credits?: string | number;
  facts?: RawJournalFacts;
  created_at?: string;
}

interface RawInvocationUsage {
  input_tokens?: number;
  output_tokens?: number;
  cached_input_tokens?: number;
}

interface RawInvocationSummary {
  invocation_count?: number;
  succeeded_count?: number;
  failed_count?: number;
  input_tokens?: number;
  output_tokens?: number;
  cached_input_tokens?: number;
  settled_credits?: string | number;
}

interface RawInvocationItem {
  id?: string;
  logical_model?: string;
  model_display_name?: string;
  status?: string;
  usage?: RawInvocationUsage;
  settled_credits?: string | number;
  error_code?: string | null;
  started_at?: string;
  duration_ms?: number | null;
}

interface RawInvocationPage {
  summary?: RawInvocationSummary;
  items?: RawInvocationItem[];
  next_cursor?: string | null;
}

interface RawSubscription {
  id?: string;
  name?: string;
  quota_display_mode?: string;
  discount_bps?: number;
  status?: string;
  monthly_credits?: string | number;
  remaining_credits?: string | number;
  ends_at?: string;
  current_cycle_ends_at?: string;
}

interface RawRedeemResponse {
  subscription_id?: string;
  replayed?: boolean;
}

interface RawOverageResponse {
  plan_allow_overage?: boolean;
}

interface RawContextTier {
  min_input_tokens?: number;
  input_token_credits?: string | number;
  output_token_credits?: string | number;
}

interface RawTimePricingRule {
  label?: string;
  start_time?: string;
  end_time?: string;
  multiplier_bps?: number;
}

interface RawModelPrice {
  logical_model_id?: string;
  slug?: string;
  public_name?: string;
  kind?: string;
  package_name?: string;
  input_token_credits?: string | number;
  cached_input_token_credits?: string | number;
  output_token_credits?: string | number;
  reasoning_token_credits?: string | number;
  request_credits?: string | number;
  context_tiers?: RawContextTier[];
  time_pricing_rules?: RawTimePricingRule[];
}

interface RedeemPayload {
  code: string;
}

interface OveragePayload {
  plan_allow_overage: boolean;
}

interface RcpResult {
  status: number;
  text: string;
  bytes: ArrayBuffer | null;
}

interface TabOption {
  id: BalanceTabId;
  zh: string;
  en: string;
}

interface PdfRangeOption {
  id: PdfRangeId;
  zh: string;
  en: string;
}

const BALANCE_TABS: TabOption[] = [
  { id: 'overview', zh: '概览', en: 'Overview' },
  { id: 'subscriptions', zh: '套餐', en: 'Plans' },
  { id: 'journal', zh: '账单', en: 'Billing' },
  { id: 'invocations', zh: '调用', en: 'Usage' },
  { id: 'prices', zh: '价格', en: 'Pricing' },
];

const PDF_RANGES: PdfRangeOption[] = [
  { id: '7d', zh: '近 7 天', en: 'Last 7d' },
  { id: '30d', zh: '近 30 天', en: 'Last 30d' },
  { id: 'month', zh: '本月', en: 'This Month' },
];

function asStr(raw: string | number | null | undefined, fallback: string = ''): string {
  if (typeof raw === 'string') return raw;
  if (typeof raw === 'number' && Number.isFinite(raw)) return String(raw);
  return fallback;
}

function asNum(raw: number | null | undefined, fallback: number = 0): number {
  return typeof raw === 'number' && Number.isFinite(raw) ? raw : fallback;
}

function formatCredits(raw: string): string {
  const num = Number(raw.trim());
  if (!Number.isFinite(num)) return '0.00';
  if (num !== 0 && Math.abs(num) < 0.01) {
    return num.toFixed(4).replace(/0+$/, '').replace(/\.$/, '');
  }
  return num.toFixed(2);
}

function formatPrice(raw: string): string {
  const num = Number(raw.trim());
  if (!Number.isFinite(num)) return '0.00';
  if (num === 0) return '0';
  if (Math.abs(num) < 0.01) {
    return num.toFixed(6).replace(/0+$/, '').replace(/\.$/, '');
  }
  const fixed = num.toFixed(4).replace(/0+$/, '').replace(/\.$/, '');
  const parts = fixed.split('.');
  if (parts.length === 1) return `${parts[0]}.00`;
  if (parts[1].length === 1) return `${parts[0]}.${parts[1]}0`;
  return fixed;
}

function formatCompactTokens(value: number): string {
  if (!Number.isFinite(value) || value <= 0) return '0';
  if (value >= 1000000) {
    return `${(value / 1000000).toFixed(2).replace(/\.?0+$/, '')}M`;
  }
  if (value >= 1000) {
    return `${(value / 1000).toFixed(1).replace(/\.0$/, '')}K`;
  }
  return String(Math.round(value));
}

function formatDateShort(iso: string): string {
  if (!iso) return '';
  const ts = Date.parse(iso);
  if (!Number.isFinite(ts)) return iso;
  const cst = new Date(ts + 8 * 3600000);
  const curYear = new Date(Date.now() + 8 * 3600000).getUTCFullYear();
  const y = cst.getUTCFullYear();
  const mm = String(cst.getUTCMonth() + 1).padStart(2, '0');
  const dd = String(cst.getUTCDate()).padStart(2, '0');
  const hh = String(cst.getUTCHours()).padStart(2, '0');
  const min = String(cst.getUTCMinutes()).padStart(2, '0');
  return y === curYear ? `${mm}-${dd} ${hh}:${min}` : `${y}-${mm}-${dd} ${hh}:${min}`;
}

function parseRcpError(status: number, body: string): NativeRankChordApiError {
  let code = `http_${status}`;
  let message = body.trim() || `HTTP ${status}`;
  try {
    const parsed = JSON.parse(body) as RawErrorEnvelope;
    if (parsed.error?.code) code = parsed.error.code;
    if (parsed.error?.message) message = parsed.error.message;
  } catch {
    // Fallback to raw HTTP status message.
  }
  return new NativeRankChordApiError(status, code, message);
}

/**
 * RankAI 钱包、套餐、账单、调用记录、模型定价与 PDF 用量对账单 API 客户端。
 */
export class NativeRankAIBalanceClient {
  private controller: NativeRankChordController = new NativeRankChordController();

  private async rcpFetch(
    url: string,
    method: string,
    headers: rcp.RequestHeaders,
    body?: string,
    binary: boolean = false
  ): Promise<RcpResult> {
    if (!canIUse('SystemCapability.Collaboration.RemoteCommunication')) {
      throw new NativeRankChordApiError(0, 'rcp_unavailable', '当前系统暂不支持该网络能力');
    }
    const configuration: rcp.Configuration = {
      transfer: {
        autoRedirect: false,
        timeout: { connectMs: 15000, inactivityMs: 45000, transferMs: binary ? 60000 : 30000 },
      },
    };
    const request = new rcp.Request(url, method, headers, body);
    let session: rcp.Session | undefined;
    try {
      session = rcp.createSession({ requestConfiguration: configuration });
      const response = await session.fetch(request);
      const status = response.statusCode;
      if (binary && status >= 200 && status < 300) {
        return {
          status: status,
          text: '',
          bytes: response.body ?? null,
        };
      }
      const text = response.toString() ?? '';
      return { status: status, text: text, bytes: null };
    } catch {
      throw new NativeRankChordApiError(0, 'network_error', '网络异常，请检查你的网络状况');
    } finally {
      try {
        session?.close();
      } catch {
        // Ignore close race.
      }
    }
  }

  private async ensureSessionKey(
    context: common.UIAbilityContext,
    session: NativeRankChordSession | null,
    forceExchange: boolean,
    onSessionUpdated: (next: NativeRankChordSession) => void
  ): Promise<NativeRankChordSession> {
    const active = currentRankChordSession(session);
    if (!active) {
      throw new NativeRankChordApiError(401, 'unauthorized', '请先登录 RankChord 账号');
    }
    if (active.rankaiApiKey.trim() && (!forceExchange || active.rankaiApiKey !== session?.rankaiApiKey)) {
      return active;
    }
    const updated = await this.controller.exchangeManagedRankAIKey(context, active, true);
    if (updated && currentRankChordSession(updated) && updated.rankaiApiKey.trim().length > 0) {
      onSessionUpdated(updated);
      return updated;
    }
    throw new NativeRankChordApiError(
      401,
      'managed_key_unavailable',
      '暂未获取到当前设备的托管密钥，请检查网络或重新登录 RankChord 账号'
    );
  }

  private async managedCall(
    context: common.UIAbilityContext,
    session: NativeRankChordSession | null,
    onSessionUpdated: (next: NativeRankChordSession) => void,
    path: string,
    method: string,
    body?: string,
    binary: boolean = false
  ): Promise<RcpResult> {
    let active = await this.ensureSessionKey(context, session, false, onSessionUpdated);
    const buildHeaders = (key: string): rcp.RequestHeaders => {
      if (body !== undefined) {
        return {
          'authorization': `Bearer ${key}`,
          'accept': binary ? 'application/pdf' : 'application/json',
          'content-type': 'application/json',
        };
      }
      return {
        'authorization': `Bearer ${key}`,
        'accept': binary ? 'application/pdf' : 'application/json',
      };
    };
    const url = `${RANKAI_API_ORIGIN}${path}`;
    const requireActive = (): void => {
      if (!currentRankChordSession(active)) throw new NativeRankChordApiError(401, 'user_changed', '登录状态已变化');
    };
    requireActive();
    let res = await this.rcpFetch(url, method, buildHeaders(active.rankaiApiKey.trim()), body, binary);
    if (res.status === 401) {
      active = await this.ensureSessionKey(context, active, true, onSessionUpdated);
      requireActive();
      res = await this.rcpFetch(url, method, buildHeaders(active.rankaiApiKey.trim()), body, binary);
    }
    requireActive();
    if (res.status < 200 || res.status >= 300) {
      throw parseRcpError(res.status, res.text);
    }
    return res;
  }

  async fetchWallet(
    context: common.UIAbilityContext,
    session: NativeRankChordSession | null,
    onSessionUpdated: (next: NativeRankChordSession) => void
  ): Promise<NativeRankAIWallet> {
    const res = await this.managedCall(context, session, onSessionUpdated, '/v1/user/wallet', 'GET');
    const raw = JSON.parse(res.text) as RawWallet;
    const mode = (raw.billing_mode ?? '').trim() || (raw.unlimited === true ? 'unlimited' : '');
    if (!session) throw new NativeRankChordApiError(401, 'unauthorized', '请先登录 RankChord 账号');
    const latest = await setRankChordQuotaMode(context, session, mode);
    if (!latest || !currentRankChordSession(latest)) {
      throw new NativeRankChordApiError(401, 'user_changed', '登录状态已变化');
    }
    onSessionUpdated(latest);

    const lots: NativeRankAIGiftLot[] = [];
    const rawLots = raw.gift_lots ?? [];
    for (let i = 0; i < rawLots.length; i++) {
      const lot = rawLots[i];
      lots.push({
        id: lot.id ?? String(i),
        remainingCredits: asStr(lot.remaining_credits ?? lot.remaining_balance, '0'),
        expiresAt: lot.expires_at ?? '',
        channelScope: lot.channel_scope ?? 'global',
      });
    }
    const hasToday = raw.today_consumed_credits !== undefined && raw.today_consumed_credits !== null;
    return {
      balanceCredits: asStr(raw.balance_credits, '0'),
      reservedCredits: asStr(raw.reserved_credits, '0'),
      availableCredits: asStr(raw.available_credits, '0'),
      cashAvailableCredits: asStr(raw.cash_available_credits ?? raw.cash_remaining_credits, '0'),
      giftAvailableCredits: asStr(raw.gift_available_credits ?? raw.gift_remaining_credits, '0'),
      billingMode: mode || latest.dailyQuotaMode,
      unlimited: raw.unlimited === true,
      planAllowOverage: raw.plan_allow_overage === true,
      giftLots: lots,
      todayConsumedCredits: hasToday ? asStr(raw.today_consumed_credits, '0') : '0',
      hasTodayConsumed: hasToday,
      monthConsumedCredits: asStr(raw.month_consumed_credits, '0'),
      lifetimeConsumedCredits: asStr(raw.lifetime_consumed_credits, '0'),
    };
  }

  async fetchJournal(
    context: common.UIAbilityContext,
    session: NativeRankChordSession | null,
    onSessionUpdated: (next: NativeRankChordSession) => void
  ): Promise<NativeRankAIJournalEntry[]> {
    const res = await this.managedCall(context, session, onSessionUpdated, '/v1/user/credits/journal', 'GET');
    const list = JSON.parse(res.text) as RawJournalItem[];
    const entries: NativeRankAIJournalEntry[] = [];
    if (Array.isArray(list)) {
      for (let i = 0; i < list.length; i++) {
        const item = list[i];
        const parts: string[] = [];
        const slug = item.facts?.model_slug ?? item.facts?.logical_model ?? '';
        const reason = item.facts?.reason ?? item.facts?.operation ?? '';
        if (slug) parts.push(slug);
        if (reason) parts.push(reason);
        entries.push({
          id: item.id ?? String(i),
          kind: item.kind ?? 'adjustment',
          deltaCredits: asStr(item.delta_credits, '0'),
          balanceAfterCredits: asStr(item.balance_after_credits, '0'),
          detail: parts.join(' · '),
          createdAt: item.created_at ?? '',
        });
      }
    }
    return entries;
  }

  async fetchInvocations(
    context: common.UIAbilityContext,
    session: NativeRankChordSession | null,
    onSessionUpdated: (next: NativeRankChordSession) => void,
    limit: number = 30,
    cursor: string = ''
  ): Promise<NativeRankAIInvocationPage> {
    const query = cursor
      ? `limit=${limit}&cursor=${encodeURIComponent(cursor)}`
      : `limit=${limit}`;
    const res = await this.managedCall(context, session, onSessionUpdated, `/v1/user/invocations?${query}`, 'GET');
    const raw = JSON.parse(res.text) as RawInvocationPage;
    const sum = raw.summary;
    const rawItems = raw.items ?? [];
    const items: NativeRankAIInvocationItem[] = [];
    for (let i = 0; i < rawItems.length; i++) {
      const entry = rawItems[i];
      items.push({
        id: entry.id ?? String(i),
        logicalModel: entry.logical_model ?? '',
        modelDisplayName: entry.model_display_name ?? entry.logical_model ?? '',
        status: entry.status ?? 'unknown',
        inputTokens: asNum(entry.usage?.input_tokens, 0),
        outputTokens: asNum(entry.usage?.output_tokens, 0),
        cachedInputTokens: asNum(entry.usage?.cached_input_tokens, 0),
        settledCredits: asStr(entry.settled_credits, '0'),
        errorCode: entry.error_code ?? '',
        startedAt: entry.started_at ?? '',
        durationMs: asNum(entry.duration_ms, -1),
      });
    }
    return {
      summary: {
        invocationCount: asNum(sum?.invocation_count, 0),
        succeededCount: asNum(sum?.succeeded_count, 0),
        failedCount: asNum(sum?.failed_count, 0),
        inputTokens: asNum(sum?.input_tokens, 0),
        outputTokens: asNum(sum?.output_tokens, 0),
        cachedInputTokens: asNum(sum?.cached_input_tokens, 0),
        settledCredits: asStr(sum?.settled_credits, '0'),
      },
      items: items,
      nextCursor: raw.next_cursor ?? '',
    };
  }

  async fetchSubscriptions(
    context: common.UIAbilityContext,
    session: NativeRankChordSession | null,
    onSessionUpdated: (next: NativeRankChordSession) => void
  ): Promise<NativeRankAISubscription[]> {
    const res = await this.managedCall(context, session, onSessionUpdated, '/v1/user/subscriptions', 'GET');
    const list = JSON.parse(res.text) as RawSubscription[];
    const subs: NativeRankAISubscription[] = [];
    if (Array.isArray(list)) {
      for (let i = 0; i < list.length; i++) {
        const item = list[i];
        subs.push({
          id: item.id ?? String(i),
          name: item.name ?? 'RankAI Plan',
          quotaDisplayMode: item.quota_display_mode ?? 'explicit',
          discountBps: asNum(item.discount_bps, 0),
          status: item.status ?? 'active',
          monthlyCredits: asStr(item.monthly_credits, '0'),
          remainingCredits: asStr(item.remaining_credits, '0'),
          endsAt: item.ends_at ?? '',
          currentCycleEndsAt: item.current_cycle_ends_at ?? '',
        });
      }
    }
    return subs;
  }

  async redeemSubscription(
    context: common.UIAbilityContext,
    session: NativeRankChordSession | null,
    onSessionUpdated: (next: NativeRankChordSession) => void,
    code: string
  ): Promise<NativeRankAIRedeemResult> {
    const payload: RedeemPayload = { code: code.trim() };
    const res = await this.managedCall(
      context,
      session,
      onSessionUpdated,
      '/v1/user/subscriptions/redeem',
      'POST',
      JSON.stringify(payload)
    );
    const parsed = JSON.parse(res.text) as RawRedeemResponse;
    return {
      subscriptionId: parsed.subscription_id ?? '',
      replayed: parsed.replayed === true,
    };
  }

  async updateOverageSetting(
    context: common.UIAbilityContext,
    session: NativeRankChordSession | null,
    onSessionUpdated: (next: NativeRankChordSession) => void,
    planAllowOverage: boolean
  ): Promise<boolean> {
    const payload: OveragePayload = { plan_allow_overage: planAllowOverage };
    const res = await this.managedCall(
      context,
      session,
      onSessionUpdated,
      '/v1/user/subscriptions/settings',
      'PATCH',
      JSON.stringify(payload)
    );
    const parsed = JSON.parse(res.text) as RawOverageResponse;
    return parsed.plan_allow_overage !== undefined ? parsed.plan_allow_overage : planAllowOverage;
  }

  async fetchModelPrices(
    context: common.UIAbilityContext,
    session: NativeRankChordSession | null,
    onSessionUpdated: (next: NativeRankChordSession) => void
  ): Promise<NativeRankAIModelPrice[]> {
    const res = await this.managedCall(context, session, onSessionUpdated, '/v1/user/model-prices', 'GET');
    const list = JSON.parse(res.text) as RawModelPrice[];
    const models: NativeRankAIModelPrice[] = [];
    if (Array.isArray(list)) {
      for (let i = 0; i < list.length; i++) {
        const item = list[i];
        const tiers: NativeRankAIContextTier[] = [];
        const rawTiers = item.context_tiers ?? [];
        for (let t = 0; t < rawTiers.length; t++) {
          tiers.push({
            minInputTokens: asNum(rawTiers[t].min_input_tokens, 0),
            inputTokenCredits: asStr(rawTiers[t].input_token_credits, '0'),
            outputTokenCredits: asStr(rawTiers[t].output_token_credits, '0'),
          });
        }
        const rules: NativeRankAITimePricingRule[] = [];
        const rawRules = item.time_pricing_rules ?? [];
        for (let r = 0; r < rawRules.length; r++) {
          rules.push({
            label: rawRules[r].label ?? '',
            startTime: rawRules[r].start_time ?? '',
            endTime: rawRules[r].end_time ?? '',
            multiplierBps: asNum(rawRules[r].multiplier_bps, 10000),
          });
        }
        const slug = item.slug ?? '';
        models.push({
          id: `${item.logical_model_id ?? String(i)}-${slug}`,
          slug: slug,
          publicName: item.public_name ?? slug,
          kind: item.kind ?? 'chat',
          packageName: item.package_name ?? '',
          inputTokenCredits: asStr(item.input_token_credits, '0'),
          cachedInputTokenCredits: asStr(item.cached_input_token_credits, '0'),
          outputTokenCredits: asStr(item.output_token_credits, '0'),
          reasoningTokenCredits: asStr(item.reasoning_token_credits, '0'),
          requestCredits: asStr(item.request_credits, '0'),
          contextTiers: tiers,
          timePricingRules: rules,
        });
      }
    }
    return models;
  }

  async exportUsagePdf(
    context: common.UIAbilityContext,
    session: NativeRankChordSession | null,
    onSessionUpdated: (next: NativeRankChordSession) => void,
    range: PdfRangeId,
    mode: 'save' | 'share'
  ): Promise<boolean> {
    const now = new Date();
    const toIso = now.toISOString();
    let fromDate: Date;
    if (range === '7d') {
      fromDate = new Date(now.getTime() - 7 * 24 * 3600000);
    } else if (range === 'month') {
      const cstNow = new Date(now.getTime() + 8 * 3600000);
      const cstStartUtc = Date.UTC(cstNow.getUTCFullYear(), cstNow.getUTCMonth(), 1, 0, 0, 0) - 8 * 3600000;
      fromDate = new Date(cstStartUtc);
    } else {
      fromDate = new Date(now.getTime() - 30 * 24 * 3600000);
    }
    const query = `from=${encodeURIComponent(fromDate.toISOString())}&to=${encodeURIComponent(toIso)}`;
    const res = await this.managedCall(
      context,
      session,
      onSessionUpdated,
      `/v1/user/usage-statement.pdf?${query}`,
      'GET',
      undefined,
      true
    );
    if (!res.bytes || res.bytes.byteLength === 0) {
      throw new NativeRankChordApiError(500, 'empty_pdf', '未获取到有效的 PDF 用量明细单');
    }
    const stamp = beijingDateYmd(now.getTime());
    const fileName = `rankai-usage-${range}-${stamp}.pdf`;

    if (mode === 'save') {
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [fileName];
      const uris = await new picker.DocumentViewPicker(context).save(options);
      if (!uris[0]) {
        return false;
      }
      const target = await fileIo.open(uris[0], fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try {
        await fileIo.write(target.fd, res.bytes);
      } finally {
        await fileIo.close(target);
      }
      return true;
    }

    const dir = (context.cacheDir || context.filesDir) + '/rankai-statements';
    await ensureNativeDirectory(dir);
    const tempPath = `${dir}/${util.generateRandomUUID(true).slice(0, 8)}-${fileName}`;
    const file = await fileIo.open(tempPath, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
    try {
      await fileIo.write(file.fd, res.bytes);
    } finally {
      await fileIo.close(file);
    }
    const sharedData = new systemShare.SharedData({
      utd: uniformTypeDescriptor.UniformDataType.PDF,
      uri: fileUri.getUriFromPath(tempPath),
      title: fileName,
      description: 'RankAI PDF Usage Statement',
      label: 'FILE',
    });
    const controller = new systemShare.ShareController(sharedData);
    await controller.show(context, {
      selectionMode: systemShare.SelectionMode.SINGLE,
      previewMode: systemShare.SharePreviewMode.DETAIL,
    });
    return true;
  }
}

/**
 * RankAI 账户额度、套餐兑换、流水账单、调用历史与模型价目五标签页管理视图组件。
 */
@Component
export struct NativeRankAIBalanceView {
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop compact: boolean = false;
  @Prop fontScale: number = 1;
  @Prop session: NativeRankChordSession | null = null;
  onSessionUpdated: (next: NativeRankChordSession) => void = () => {};
  onRefreshBalance: () => void = () => {};
  onOpenLink: (url: string) => void = () => {};
  onToast: (message: string) => void = () => {};

  @State private tab: BalanceTabId = 'overview';
  @State private wallet: NativeRankAIWallet | null = null;
  @State private walletLoading: boolean = true;
  @State private walletError: string = '';
  @State private checkingIn: boolean = false;
  @State private checkedInToday: boolean = false;
  @State private pdfRange: PdfRangeId = '30d';
  @State private pdfBusy: boolean = false;

  @State private subsLoaded: boolean = false;
  @State private subs: NativeRankAISubscription[] = [];
  @State private subsLoading: boolean = false;
  @State private subsError: string = '';
  @State private redeemCode: string = '';
  @State private redeeming: boolean = false;
  @State private togglingOverage: boolean = false;

  @State private journalLoaded: boolean = false;
  @State private journal: NativeRankAIJournalEntry[] = [];
  @State private journalLoading: boolean = false;
  @State private journalError: string = '';

  @State private invLoaded: boolean = false;
  @State private invSummary: NativeRankAIInvocationSummary | null = null;
  @State private invItems: NativeRankAIInvocationItem[] = [];
  @State private invNextCursor: string = '';
  @State private invLoading: boolean = false;
  @State private invLoadingMore: boolean = false;
  @State private invError: string = '';

  @State private pricesLoaded: boolean = false;
  @State private prices: NativeRankAIModelPrice[] = [];
  @State private pricesLoading: boolean = false;
  @State private pricesError: string = '';
  @State private priceSearch: string = '';

  private client: NativeRankAIBalanceClient = new NativeRankAIBalanceClient();
  private accountController: NativeRankChordController = new NativeRankChordController();

  aboutToAppear(): void {
    void this.loadWallet();
  }

  private host(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private text(zh: string, en: string): string {
    return this.locale === 'zh-CN' ? zh : en;
  }

  private fs(size: number): number {
    return (this.compact ? size * 14 / 16 : size) * this.fontScale;
  }

  private errMsg(err: Error): string {
    if (err instanceof NativeRankChordApiError && err.message) return err.message;
    return err.message || this.text('请求失败，请稍后重试', 'Request failed. Please try again.');
  }

  private selectTab(next: BalanceTabId): void {
    this.tab = next;
    if (next === 'subscriptions' && !this.subsLoaded && !this.subsLoading) {
      void this.loadSubscriptions();
    } else if (next === 'journal' && !this.journalLoaded && !this.journalLoading) {
      void this.loadJournal();
    } else if (next === 'invocations' && !this.invLoaded && !this.invLoading) {
      void this.loadInvocations();
    } else if (next === 'prices' && !this.pricesLoaded && !this.pricesLoading) {
      void this.loadPrices();
    }
  }

  private async loadWallet(): Promise<void> {
    this.walletLoading = true;
    this.walletError = '';
    try {
      this.wallet = await this.client.fetchWallet(this.host(), this.session, this.onSessionUpdated);
      this.onRefreshBalance();
    } catch (error) {
      this.walletError = this.errMsg(error as Error);
    } finally {
      this.walletLoading = false;
    }
  }

  private async triggerCheckin(): Promise<void> {
    if (!this.session || this.checkingIn) return;
    this.checkingIn = true;
    try {
      const outcome = await this.accountController.runDailyCheckin(this.host(), this.session, true);
      if (outcome && outcome.granted) {
        this.checkedInToday = true;
        if (outcome.grantedCreditsDisplay) {
          this.onToast(this.text(
            `今日首次登录已获赠 ¥${outcome.grantedCreditsDisplay}，当日 24:00 前有效`,
            `Daily gift received: ¥${outcome.grantedCreditsDisplay} (valid until 24:00 CST)`
          ));
        }
        void this.loadWallet();
      } else if (outcome && outcome.alreadyClaimed) {
        this.checkedInToday = true;
        this.onToast(this.text('今日已领取过签到赠金', 'Already claimed today’s check-in grant'));
      }
    } finally {
      this.checkingIn = false;
    }
  }

  private async exportPdf(mode: 'save' | 'share'): Promise<void> {
    if (this.pdfBusy) return;
    this.pdfBusy = true;
    try {
      const saved = await this.client.exportUsagePdf(
        this.host(),
        this.session,
        this.onSessionUpdated,
        this.pdfRange,
        mode
      );
      if (saved && mode === 'save') {
        this.onToast(this.text('已保存 PDF 用量明细单', 'PDF usage statement saved'));
      }
    } catch (error) {
      this.onToast(this.text(`导出失败：${this.errMsg(error as Error)}`, `Export failed: ${this.errMsg(error as Error)}`));
    } finally {
      this.pdfBusy = false;
    }
  }

  private async loadSubscriptions(): Promise<void> {
    this.subsLoading = true;
    this.subsError = '';
    try {
      this.subs = await this.client.fetchSubscriptions(this.host(), this.session, this.onSessionUpdated);
      this.subsLoaded = true;
    } catch (error) {
      this.subsError = this.errMsg(error as Error);
    } finally {
      this.subsLoading = false;
    }
  }

  private async submitRedeem(): Promise<void> {
    const clean = this.redeemCode.trim();
    if (!clean || this.redeeming) return;
    this.redeeming = true;
    try {
      const res = await this.client.redeemSubscription(this.host(), this.session, this.onSessionUpdated, clean);
      this.redeemCode = '';
      this.onToast(res.replayed
        ? this.text('该激活码此前已在当前账号生效', 'This code was already activated on your account')
        : this.text('套餐兑换成功', 'Subscription activated'));
      void this.loadSubscriptions();
      void this.loadWallet();
    } catch (error) {
      this.onToast(this.errMsg(error as Error));
    } finally {
      this.redeeming = false;
    }
  }

  private async toggleOverage(next: boolean): Promise<void> {
    if (!this.wallet || this.togglingOverage) return;
    this.togglingOverage = true;
    try {
      const confirmed = await this.client.updateOverageSetting(
        this.host(),
        this.session,
        this.onSessionUpdated,
        next
      );
      const cur = this.wallet;
      this.wallet = {
        balanceCredits: cur.balanceCredits,
        reservedCredits: cur.reservedCredits,
        availableCredits: cur.availableCredits,
        cashAvailableCredits: cur.cashAvailableCredits,
        giftAvailableCredits: cur.giftAvailableCredits,
        billingMode: cur.billingMode,
        unlimited: cur.unlimited,
        planAllowOverage: confirmed,
        giftLots: cur.giftLots,
        todayConsumedCredits: cur.todayConsumedCredits,
        hasTodayConsumed: cur.hasTodayConsumed,
        monthConsumedCredits: cur.monthConsumedCredits,
        lifetimeConsumedCredits: cur.lifetimeConsumedCredits,
      };
      this.onToast(this.text('超额顺延设置已更新', 'Overage setting updated'));
    } catch (error) {
      this.onToast(this.errMsg(error as Error));
    } finally {
      this.togglingOverage = false;
    }
  }

  private async loadJournal(): Promise<void> {
    this.journalLoading = true;
    this.journalError = '';
    try {
      this.journal = await this.client.fetchJournal(this.host(), this.session, this.onSessionUpdated);
      this.journalLoaded = true;
    } catch (error) {
      this.journalError = this.errMsg(error as Error);
    } finally {
      this.journalLoading = false;
    }
  }

  private async loadInvocations(): Promise<void> {
    this.invLoading = true;
    this.invError = '';
    try {
      const page = await this.client.fetchInvocations(this.host(), this.session, this.onSessionUpdated, 30, '');
      this.invSummary = page.summary;
      this.invItems = page.items;
      this.invNextCursor = page.nextCursor;
      this.invLoaded = true;
    } catch (error) {
      this.invError = this.errMsg(error as Error);
    } finally {
      this.invLoading = false;
    }
  }

  private async loadMoreInvocations(): Promise<void> {
    if (!this.invNextCursor || this.invLoadingMore) return;
    this.invLoadingMore = true;
    try {
      const page = await this.client.fetchInvocations(
        this.host(),
        this.session,
        this.onSessionUpdated,
        30,
        this.invNextCursor
      );
      const merged: NativeRankAIInvocationItem[] = [];
      for (let i = 0; i < this.invItems.length; i++) merged.push(this.invItems[i]);
      for (let i = 0; i < page.items.length; i++) merged.push(page.items[i]);
      this.invItems = merged;
      this.invNextCursor = page.nextCursor;
    } catch (error) {
      this.onToast(this.errMsg(error as Error));
    } finally {
      this.invLoadingMore = false;
    }
  }

  private async loadPrices(): Promise<void> {
    this.pricesLoading = true;
    this.pricesError = '';
    try {
      this.prices = await this.client.fetchModelPrices(this.host(), this.session, this.onSessionUpdated);
      this.pricesLoaded = true;
    } catch (error) {
      this.pricesError = this.errMsg(error as Error);
    } finally {
      this.pricesLoading = false;
    }
  }

  private filteredPrices(): NativeRankAIModelPrice[] {
    const q = this.priceSearch.trim().toLowerCase();
    if (!q) return this.prices;
    const out: NativeRankAIModelPrice[] = [];
    for (let i = 0; i < this.prices.length; i++) {
      const item = this.prices[i];
      if (item.publicName.toLowerCase().includes(q) ||
        item.slug.toLowerCase().includes(q) ||
        item.packageName.toLowerCase().includes(q)) {
        out.push(item);
      }
    }
    return out;
  }

  private modeBadgeText(): string {
    if (!this.wallet?.billingMode) return this.text('计费模式待确认', 'Billing mode pending');
    if (this.wallet.billingMode === 'unlimited') {
      return this.text('免费使用中', 'Free access');
    }
    if (isRankAIDailyGrantMode(this.wallet.billingMode)) {
      return this.text('每日签到赠金模式', 'Daily check-in grant mode');
    }
    return this.text('按量计费模式', 'Pay-as-you-go mode');
  }

  private journalKindLabel(kind: string): string {
    switch (kind) {
      case 'grant': return this.text('赠金/充值', 'Grant / Top-up');
      case 'reserve': return this.text('调用预扣', 'Reserved');
      case 'settle': return this.text('调用扣费', 'Usage Charge');
      case 'release': return this.text('预扣退还', 'Released');
      case 'reversal': return this.text('退款冲正', 'Refund');
      case 'expire': return this.text('赠金过期', 'Expired');
      default: return this.text('余额调整', 'Adjustment');
    }
  }

  @Builder
  private statCard(label: string, value: string) {
    Column({ space: 4 }) {
      Text(label).fontSize(this.fs(12)).fontColor($r('app.color.native_chat_secondary'))
      Text(value).fontSize(this.fs(16)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .layoutWeight(1).alignItems(HorizontalAlign.Start).padding(12).borderRadius(14)
    .backgroundColor($r('app.color.native_chat_surface'))
  }

  build() {
    Column({ space: 12 }) {
      // 5-Tab Bar
      Scroll() {
        Row({ space: 6 }) {
          ForEach(BALANCE_TABS, (item: TabOption) => {
            Button(this.text(item.zh, item.en), { type: ButtonType.Normal })
              .height(32).padding({ left: 12, right: 12 }).borderRadius(10)
              .fontSize(this.fs(13))
              .fontWeight(this.tab === item.id ? FontWeight.Medium : FontWeight.Regular)
              .fontColor(this.tab === item.id ? $r('app.color.native_chat_primary') : $r('app.color.native_chat_secondary'))
              .backgroundColor(this.tab === item.id ? $r('app.color.native_chat_surface') : Color.Transparent)
              .onClick(() => {
                triggerNativeHaptic('light');
                this.selectTab(item.id);
              })
          }, (item: TabOption): string => item.id)
        }
        .padding(4)
      }
      .scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
      .width('100%').borderRadius(14).backgroundColor('#14808080')

      if (this.tab === 'overview') {
        if (this.walletError) {
          Row({ space: 8 }) {
            Text(this.walletError).layoutWeight(1).fontSize(this.fs(12)).fontColor('#DC2626')
            Button(this.text('重试', 'Retry'), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .fontSize(this.fs(12)).onClick(() => { void this.loadWallet(); })
          }
          .width('100%').padding(12).borderRadius(12).backgroundColor('#14DC2626')
        }

        // Hero Wallet Card
        Column({ space: 10 }) {
          Row() {
            Text(this.modeBadgeText()).fontSize(this.fs(12)).fontColor(Color.White)
              .padding({ left: 10, right: 10, top: 4, bottom: 4 }).borderRadius(100)
              .backgroundColor('#33FFFFFF')
            Blank()
            Button(this.walletLoading ? '...' : this.text('刷新', 'Refresh'), { type: ButtonType.Capsule })
              .height(26).padding({ left: 10, right: 10 }).fontSize(this.fs(12))
              .fontColor(Color.White).backgroundColor('#2BFFFFFF')
              .enabled(!this.walletLoading)
              .onClick(() => { void this.loadWallet(); })
          }
          .width('100%')

          Column({ space: 2 }) {
            Text(this.text('总可用余额', 'Available Balance')).fontSize(this.fs(12)).fontColor('#D9FFFFFF')
            Text(this.wallet ? `¥${formatCredits(this.wallet.availableCredits)}` : '--')
              .fontSize(this.fs(28)).fontWeight(FontWeight.Bold).fontColor(Color.White)
          }
          .width('100%').alignItems(HorizontalAlign.Start)

          Divider().color('#33FFFFFF')

          Row({ space: 8 }) {
            Column({ space: 2 }) {
              Text(this.text('充值余额', 'Topped-up')).fontSize(this.fs(11)).fontColor('#CCFFFFFF')
              Text(this.wallet ? `¥${formatCredits(this.wallet.cashAvailableCredits)}` : '--')
                .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(Color.White)
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)

            Column({ space: 2 }) {
              Text(this.text('赠金余额', 'Granted')).fontSize(this.fs(11)).fontColor('#CCFFFFFF')
              Text(this.wallet ? `¥${formatCredits(this.wallet.giftAvailableCredits)}` : '--')
                .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(Color.White)
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)

            Column({ space: 2 }) {
              Text(this.text('预扣中', 'Reserved')).fontSize(this.fs(11)).fontColor('#CCFFFFFF')
              Text(this.wallet ? `¥${formatCredits(this.wallet.reservedCredits)}` : '--')
                .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor(Color.White)
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          }
          .width('100%')

          if (this.wallet && isRankAIDailyGrantMode(this.wallet.billingMode)) {
            Button(this.checkedInToday
              ? this.text('今日已签到', 'Checked in today')
              : this.text('立即签到领赠金', 'Daily Check-in'), { type: ButtonType.Normal })
              .height(34).padding({ left: 14, right: 14 }).borderRadius(10)
              .fontSize(this.fs(13)).fontWeight(FontWeight.Medium)
              .fontColor('#1D4ED8').backgroundColor(Color.White)
              .enabled(!this.checkingIn && !this.checkedInToday)
              .onClick(() => { void this.triggerCheckin(); })
          }
        }
        .width('100%').padding(16).borderRadius(18).alignItems(HorizontalAlign.Start)
        .linearGradient({ angle: 135, colors: [['#2563EB', 0.0], ['#4F46E5', 1.0]] })

        if (this.wallet) {
          Row({ space: 8 }) {
            if (this.wallet.hasTodayConsumed) {
              this.statCard(this.text('今日消耗', 'Today'), `¥${formatCredits(this.wallet.todayConsumedCredits)}`)
            }
            this.statCard(this.text('本月消耗', 'This Month'), `¥${formatCredits(this.wallet.monthConsumedCredits)}`)
            this.statCard(this.text('累计消耗', 'Lifetime'), `¥${formatCredits(this.wallet.lifetimeConsumedCredits)}`)
          }
          .width('100%')
        }

        // Gift Lots
        Column({ space: 8 }) {
          Text(this.text('有效赠金批次', 'Active Grant Lots'))
            .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
          if (this.wallet && this.wallet.giftLots.length > 0) {
            ForEach(this.wallet.giftLots, (lot: NativeRankAIGiftLot, idx: number) => {
              if (idx > 0) Divider().color($r('app.color.native_chat_stroke'))
              Row({ space: 8 }) {
                Column({ space: 2 }) {
                  Text(lot.channelScope === 'global' ? this.text('通用赠金', 'General Grant') : lot.channelScope)
                    .fontSize(this.fs(14)).fontColor($r('app.color.native_chat_primary'))
                  Text(lot.expiresAt
                    ? this.text(`${formatDateShort(lot.expiresAt)} 到期`, `Expires ${formatDateShort(lot.expiresAt)}`)
                    : this.text('长期有效', 'No expiry'))
                    .fontSize(this.fs(12)).fontColor($r('app.color.native_chat_secondary'))
                }.layoutWeight(1).alignItems(HorizontalAlign.Start)
                Text(`¥${formatCredits(lot.remainingCredits)}`)
                  .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor('#16A34A')
              }
              .width('100%').padding({ top: 4, bottom: 4 })
            }, (lot: NativeRankAIGiftLot): string => lot.id)
          } else {
            Text(this.walletLoading ? '...' : this.text('当前暂无待到期的赠金批次', 'No expiring grant lots right now'))
              .width('100%').textAlign(TextAlign.Center).padding({ top: 12, bottom: 12 })
              .fontSize(this.fs(13)).fontColor($r('app.color.native_chat_secondary'))
          }
        }
        .width('100%').padding(14).borderRadius(16).alignItems(HorizontalAlign.Start)
        .backgroundColor($r('app.color.native_chat_surface'))

        // PDF Export Card
        Column({ space: 10 }) {
          Text(this.text('导出 PDF 用量明细单', 'Export PDF Usage Statement'))
            .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
          Text(this.text('生成官方 PDF 用量报告，支持保存到本机或系统分享', 'Generate an official PDF usage report to save or share'))
            .fontSize(this.fs(12)).fontColor($r('app.color.native_chat_secondary'))
          Row({ space: 6 }) {
            ForEach(PDF_RANGES, (item: PdfRangeOption) => {
              Button(this.text(item.zh, item.en), { type: ButtonType.Capsule })
                .height(28).padding({ left: 12, right: 12 }).fontSize(this.fs(12))
                .fontColor(this.pdfRange === item.id ? '#2563EB' : $r('app.color.native_chat_secondary'))
                .backgroundColor(this.pdfRange === item.id ? '#1A2563EB' : '#12808080')
                .clickEffect(NATIVE_PILL_CLICK_EFFECT)
                .onClick(() => { this.pdfRange = item.id; })
            }, (item: PdfRangeOption): string => item.id)
          }
          Row({ space: 8 }) {
            Button(this.pdfBusy ? this.text('生成中...', 'Exporting...') : this.text('保存 PDF', 'Save PDF'),
              { type: ButtonType.Normal })
              .layoutWeight(1).height(38).borderRadius(10).fontSize(this.fs(13)).fontWeight(FontWeight.Medium)
              .fontColor(Color.White).backgroundColor('#2563EB')
              .enabled(!this.pdfBusy)
              .onClick(() => { void this.exportPdf('save'); })
            Button(this.text('分享 PDF', 'Share PDF'), { type: ButtonType.Normal })
              .layoutWeight(1).height(38).borderRadius(10).fontSize(this.fs(13)).fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.native_chat_primary')).backgroundColor('#14808080')
              .enabled(!this.pdfBusy)
              .onClick(() => { void this.exportPdf('share'); })
          }
          .width('100%')
        }
        .width('100%').padding(14).borderRadius(16).alignItems(HorizontalAlign.Start)
        .backgroundColor($r('app.color.native_chat_surface'))
      } else if (this.tab === 'subscriptions') {
        // Redeem Card
        Column({ space: 8 }) {
          Text(this.text('激活码兑换套餐', 'Redeem Activation Code'))
            .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
          Row({ space: 8 }) {
            TextInput({
              text: this.redeemCode,
              placeholder: this.text('输入激活码，如 RANK-XXXX', 'Enter activation code'),
            })
              .layoutWeight(1).height(38).fontSize(this.fs(14))
              .onChange((val: string) => { this.redeemCode = val; })
            Button(this.redeeming ? '...' : this.text('立即兑换', 'Redeem'), { type: ButtonType.Normal })
              .height(38).padding({ left: 14, right: 14 }).borderRadius(10)
              .fontSize(this.fs(13)).fontWeight(FontWeight.Medium)
              .fontColor(Color.White).backgroundColor('#2563EB')
              .enabled(!this.redeeming && this.redeemCode.trim().length > 0)
              .onClick(() => { void this.submitRedeem(); })
          }
          .width('100%')
        }
        .width('100%').padding(14).borderRadius(16).alignItems(HorizontalAlign.Start)
        .backgroundColor($r('app.color.native_chat_surface'))

        if (this.wallet) {
          Row({ space: 12 }) {
            Column({ space: 2 }) {
              Text(this.text('套餐用尽后自动顺延扣余额', 'Fall back to wallet balance on overage'))
                .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
              Text(this.text('关闭时，月度套餐额度耗尽后将暂停调用', 'When off, requests pause once monthly quota is exhausted'))
                .fontSize(this.fs(12)).fontColor($r('app.color.native_chat_secondary'))
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
            Toggle({ type: ToggleType.Switch, isOn: this.wallet.planAllowOverage })
              .enabled(!this.togglingOverage)
              .onChange((isOn: boolean) => { void this.toggleOverage(isOn); })
          }
          .width('100%').padding(14).borderRadius(16).backgroundColor($r('app.color.native_chat_surface'))
        }

        Column({ space: 10 }) {
          Row() {
            Text(this.text('我的订阅套餐', 'My Subscriptions'))
              .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
            Blank()
            Button(this.text('刷新', 'Refresh'), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .fontSize(this.fs(12)).enabled(!this.subsLoading)
              .onClick(() => { void this.loadSubscriptions(); })
          }.width('100%')

          if (this.subsError) {
            Text(this.subsError).fontSize(this.fs(12)).fontColor('#DC2626')
          } else if (this.subsLoading && !this.subsLoaded) {
            Text('...').width('100%').textAlign(TextAlign.Center).padding(12).fontColor($r('app.color.native_chat_secondary'))
          } else if (this.subs.length === 0) {
            Text(this.text('暂无订阅套餐，可在上方输入激活码开通', 'No subscriptions yet'))
              .width('100%').textAlign(TextAlign.Center).padding(14)
              .fontSize(this.fs(13)).fontColor($r('app.color.native_chat_secondary'))
          } else {
            ForEach(this.subs, (sub: NativeRankAISubscription) => {
              Column({ space: 6 }) {
                Row({ space: 6 }) {
                  Text(sub.name).layoutWeight(1).fontSize(this.fs(14)).fontWeight(FontWeight.Medium)
                    .fontColor($r('app.color.native_chat_primary')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  if (sub.discountBps > 0 && sub.discountBps < 10000) {
                    Text(this.text(`${(sub.discountBps / 1000).toFixed(1).replace(/\.0$/, '')}折`,
                      `${Math.round((10000 - sub.discountBps) / 100)}% OFF`))
                      .fontSize(this.fs(10)).fontWeight(FontWeight.Medium)
                      .fontColor('#D97706')
                      .padding({ left: 6, right: 6, top: 2, bottom: 2 }).borderRadius(100)
                      .backgroundColor('#1AF59E0B')
                  }
                  Text(sub.status === 'active'
                    ? this.text('生效中', 'Active')
                    : (sub.status === 'cancelled' ? this.text('已取消', 'Cancelled') : this.text('已过期', 'Expired')))
                    .fontSize(this.fs(11))
                    .fontColor(sub.status === 'active' ? '#16A34A' : $r('app.color.native_chat_secondary'))
                    .padding({ left: 8, right: 8, top: 2, bottom: 2 }).borderRadius(100)
                    .backgroundColor(sub.status === 'active' ? '#1A16A34A' : '#14808080')
                }.width('100%')

                if (sub.quotaDisplayMode !== 'hidden' && Number(sub.monthlyCredits) > 0) {
                  Text(sub.quotaDisplayMode === 'percentage'
                    ? this.text(
                        `本周期剩余 ${Math.max(0, Math.min(100, Math.round(Number(sub.remainingCredits) / Number(sub.monthlyCredits) * 100)))}%`,
                        `Remaining ${Math.max(0, Math.min(100, Math.round(Number(sub.remainingCredits) / Number(sub.monthlyCredits) * 100)))}%`
                      )
                    : this.text(
                        `本周期剩余 ¥${formatCredits(sub.remainingCredits)} / ¥${formatCredits(sub.monthlyCredits)}`,
                        `Remaining ¥${formatCredits(sub.remainingCredits)} / ¥${formatCredits(sub.monthlyCredits)}`
                      ))
                    .fontSize(this.fs(12)).fontColor($r('app.color.native_chat_secondary'))
                  Progress({
                    value: Math.max(0, Number(sub.remainingCredits)),
                    total: Math.max(1, Number(sub.monthlyCredits)),
                    type: ProgressType.Linear,
                  }).width('100%').height(6).color('#2563EB')
                }

                if (sub.currentCycleEndsAt) {
                  Text(this.text(`周期重置：${formatDateShort(sub.currentCycleEndsAt)}`,
                    `Cycle resets: ${formatDateShort(sub.currentCycleEndsAt)}`))
                    .fontSize(this.fs(11)).fontColor($r('app.color.native_chat_secondary'))
                }
                if (sub.endsAt) {
                  Text(this.text(`有效期至：${formatDateShort(sub.endsAt)}`, `Expires: ${formatDateShort(sub.endsAt)}`))
                    .fontSize(this.fs(11)).fontColor($r('app.color.native_chat_secondary'))
                }
              }
              .width('100%').padding(12).borderRadius(12).alignItems(HorizontalAlign.Start)
              .backgroundColor('#0D808080')
            }, (sub: NativeRankAISubscription): string => sub.id)
          }
        }
        .width('100%').padding(14).borderRadius(16).alignItems(HorizontalAlign.Start)
        .backgroundColor($r('app.color.native_chat_surface'))
      } else if (this.tab === 'journal') {
        Column({ space: 8 }) {
          Row() {
            Text(this.text('余额流水与账单', 'Billing Journal'))
              .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
            Blank()
            Button(this.text('刷新', 'Refresh'), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .fontSize(this.fs(12)).enabled(!this.journalLoading)
              .onClick(() => { void this.loadJournal(); })
          }.width('100%')

          if (this.journalError) {
            Text(this.journalError).fontSize(this.fs(12)).fontColor('#DC2626')
          } else if (this.journalLoading && !this.journalLoaded) {
            Text('...').width('100%').textAlign(TextAlign.Center).padding(12).fontColor($r('app.color.native_chat_secondary'))
          } else if (this.journal.length === 0) {
            Text(this.text('暂无余额账单流水', 'No billing records yet'))
              .width('100%').textAlign(TextAlign.Center).padding(16)
              .fontSize(this.fs(13)).fontColor($r('app.color.native_chat_secondary'))
          } else {
            ForEach(this.journal, (entry: NativeRankAIJournalEntry, idx: number) => {
              if (idx > 0) Divider().color($r('app.color.native_chat_stroke'))
              Row({ space: 8 }) {
                Column({ space: 2 }) {
                  Text(this.journalKindLabel(entry.kind))
                    .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
                  if (entry.detail) {
                    Text(entry.detail).fontSize(this.fs(12)).fontColor($r('app.color.native_chat_secondary'))
                      .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                  Text(formatDateShort(entry.createdAt)).fontSize(this.fs(11)).fontColor($r('app.color.native_chat_secondary'))
                }.layoutWeight(1).alignItems(HorizontalAlign.Start)

                Column({ space: 2 }) {
                  Text(`${Number(entry.deltaCredits) > 0 ? '+' : (Number(entry.deltaCredits) < 0 ? '-' : '')}¥${formatCredits(String(Math.abs(Number(entry.deltaCredits) || 0)))}`)
                    .fontSize(this.fs(14)).fontWeight(FontWeight.Medium)
                    .fontColor(Number(entry.deltaCredits) > 0 ? '#16A34A' : $r('app.color.native_chat_primary'))
                  Text(this.text(`余额 ¥${formatCredits(entry.balanceAfterCredits)}`, `After ¥${formatCredits(entry.balanceAfterCredits)}`))
                    .fontSize(this.fs(11)).fontColor($r('app.color.native_chat_secondary'))
                }.alignItems(HorizontalAlign.End)
              }
              .width('100%').padding({ top: 6, bottom: 6 })
            }, (entry: NativeRankAIJournalEntry): string => entry.id)
          }
        }
        .width('100%').padding(14).borderRadius(16).alignItems(HorizontalAlign.Start)
        .backgroundColor($r('app.color.native_chat_surface'))
      } else if (this.tab === 'invocations') {
        if (this.invSummary) {
          Column({ space: 8 }) {
            Row({ space: 8 }) {
              this.statCard(this.text('调用次数', 'Requests'), String(this.invSummary.invocationCount))
              this.statCard(this.text('实扣费用', 'Settled'), `¥${formatCredits(this.invSummary.settledCredits)}`)
            }.width('100%')
            Row({ space: 8 }) {
              this.statCard(
                this.text('总 Token', 'Tokens'),
                formatCompactTokens(this.invSummary.inputTokens + this.invSummary.outputTokens)
              )
              this.statCard(
                this.text('成功/失败', 'OK / Fail'),
                `${this.invSummary.succeededCount} / ${this.invSummary.failedCount}`
              )
            }.width('100%')
          }.width('100%')
        }

        Column({ space: 8 }) {
          Row() {
            Text(this.text('模型调用记录', 'Invocation History'))
              .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
            Blank()
            Button(this.text('刷新', 'Refresh'), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .fontSize(this.fs(12)).enabled(!this.invLoading)
              .onClick(() => { void this.loadInvocations(); })
          }.width('100%')

          if (this.invError) {
            Text(this.invError).fontSize(this.fs(12)).fontColor('#DC2626')
          } else if (this.invLoading && !this.invLoaded) {
            Text('...').width('100%').textAlign(TextAlign.Center).padding(12).fontColor($r('app.color.native_chat_secondary'))
          } else if (this.invItems.length === 0) {
            Text(this.text('近期暂无模型调用记录', 'No recent model invocations'))
              .width('100%').textAlign(TextAlign.Center).padding(16)
              .fontSize(this.fs(13)).fontColor($r('app.color.native_chat_secondary'))
          } else {
            ForEach(this.invItems, (item: NativeRankAIInvocationItem, idx: number) => {
              if (idx > 0) Divider().color($r('app.color.native_chat_stroke'))
              Row({ space: 8 }) {
                Column({ space: 2 }) {
                  Row({ space: 6 }) {
                    Text(item.modelDisplayName || item.logicalModel)
                      .fontSize(this.fs(14)).fontWeight(FontWeight.Medium)
                      .fontColor($r('app.color.native_chat_primary')).maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(item.status === 'succeeded' || item.status === 'completed'
                      ? this.text('成功', 'OK')
                      : (item.status === 'failed' || item.status === 'blocked' ? this.text('失败', 'Fail') : this.text('进行中', 'Run')))
                      .fontSize(this.fs(10))
                      .fontColor(item.status === 'succeeded' || item.status === 'completed' ? '#16A34A' : '#DC2626')
                      .padding({ left: 6, right: 6, top: 1, bottom: 1 }).borderRadius(100)
                      .backgroundColor(item.status === 'succeeded' || item.status === 'completed' ? '#1A16A34A' : '#1ADC2626')
                  }
                  Text(`In ${formatCompactTokens(item.inputTokens)}${item.cachedInputTokens > 0 ? ` (Hit ${formatCompactTokens(item.cachedInputTokens)})` : ''} · Out ${formatCompactTokens(item.outputTokens)}${item.durationMs >= 0 ? ` · ${(item.durationMs / 1000).toFixed(1)}s` : ''}`)
                    .fontSize(this.fs(12)).fontColor($r('app.color.native_chat_secondary'))
                  Text(`${formatDateShort(item.startedAt)}${item.errorCode ? ` · ${item.errorCode}` : ''}`)
                    .fontSize(this.fs(11)).fontColor($r('app.color.native_chat_secondary'))
                }.layoutWeight(1).alignItems(HorizontalAlign.Start)

                Text(`¥${formatCredits(item.settledCredits)}`)
                  .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
              }
              .width('100%').padding({ top: 6, bottom: 6 })
            }, (item: NativeRankAIInvocationItem): string => item.id)

            if (this.invNextCursor.length > 0) {
              Button(this.invLoadingMore ? this.text('加载中...', 'Loading...') : this.text('加载更多', 'Load more'),
                { type: ButtonType.Normal })
                .width('100%').height(36).borderRadius(10).margin({ top: 6 })
                .fontSize(this.fs(13)).fontColor('#2563EB').backgroundColor('#12808080')
                .enabled(!this.invLoadingMore)
                .onClick(() => { void this.loadMoreInvocations(); })
            }
          }
        }
        .width('100%').padding(14).borderRadius(16).alignItems(HorizontalAlign.Start)
        .backgroundColor($r('app.color.native_chat_surface'))
      } else {
        // Model Prices Tab
        Column({ space: 10 }) {
          Row() {
            Text(this.text('专属模型价目', 'Model Pricing'))
              .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
            Blank()
            Text(this.text('元 / 百万 Token', 'CNY / 1M tokens'))
              .fontSize(this.fs(11)).fontColor($r('app.color.native_chat_secondary'))
          }.width('100%')

          TextInput({
            text: this.priceSearch,
            placeholder: this.text('搜索模型名称或标识...', 'Search model name or slug...'),
          })
            .width('100%').height(36).fontSize(this.fs(13))
            .onChange((val: string) => { this.priceSearch = val; })

          if (this.pricesError) {
            Text(this.pricesError).fontSize(this.fs(12)).fontColor('#DC2626')
          } else if (this.pricesLoading && !this.pricesLoaded) {
            Text('...').width('100%').textAlign(TextAlign.Center).padding(12).fontColor($r('app.color.native_chat_secondary'))
          } else if (this.filteredPrices().length === 0) {
            Text(this.text('当前账号暂无已授权模型价目', 'No authorized model pricing available'))
              .width('100%').textAlign(TextAlign.Center).padding(16)
              .fontSize(this.fs(13)).fontColor($r('app.color.native_chat_secondary'))
          } else {
            ForEach(this.filteredPrices(), (model: NativeRankAIModelPrice) => {
              Column({ space: 6 }) {
                Row({ space: 6 }) {
                  Column({ space: 2 }) {
                    Text(model.publicName).fontSize(this.fs(14)).fontWeight(FontWeight.Medium)
                      .fontColor($r('app.color.native_chat_primary')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(model.packageName ? `${model.slug} · ${model.packageName}` : model.slug)
                      .fontSize(this.fs(11)).fontColor($r('app.color.native_chat_secondary')).maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }.layoutWeight(1).alignItems(HorizontalAlign.Start)
                  Text(model.kind).fontSize(this.fs(11)).fontColor($r('app.color.native_chat_secondary'))
                    .padding({ left: 8, right: 8, top: 2, bottom: 2 }).borderRadius(100).backgroundColor('#14808080')
                }.width('100%')

                Row({ space: 12 }) {
                  Text(`${this.text('输入', 'In')} ¥${formatPrice(model.inputTokenCredits)}`)
                    .layoutWeight(1).fontSize(this.fs(12)).fontColor($r('app.color.native_chat_primary'))
                  Text(`${this.text('输出', 'Out')} ¥${formatPrice(model.outputTokenCredits)}`)
                    .layoutWeight(1).fontSize(this.fs(12)).fontColor($r('app.color.native_chat_primary'))
                }.width('100%')

                Row({ space: 12 }) {
                  Text(`${this.text('缓存命中', 'Cache')} ¥${formatPrice(model.cachedInputTokenCredits)}`)
                    .layoutWeight(1).fontSize(this.fs(12)).fontColor($r('app.color.native_chat_secondary'))
                  if (Number(model.reasoningTokenCredits) > 0) {
                    Text(`${this.text('思考', 'Reasoning')} ¥${formatPrice(model.reasoningTokenCredits)}`)
                      .layoutWeight(1).fontSize(this.fs(12)).fontColor($r('app.color.native_chat_secondary'))
                  }
                  if (Number(model.requestCredits) > 0) {
                    Text(`${this.text('按次', 'Req')} ¥${formatPrice(model.requestCredits)}/req`)
                      .fontSize(this.fs(12)).fontColor($r('app.color.native_chat_secondary'))
                  }
                }.width('100%')

                if (model.contextTiers.length > 0) {
                  Column({ space: 2 }) {
                    Text(this.text('阶梯上下文定价', 'Context Tiers'))
                      .fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
                    ForEach(model.contextTiers, (tier: NativeRankAIContextTier, idx: number) => {
                      Text(`≥ ${formatCompactTokens(tier.minInputTokens)}: ${this.text('输入', 'In')} ¥${formatPrice(tier.inputTokenCredits)} / ${this.text('输出', 'Out')} ¥${formatPrice(tier.outputTokenCredits)}`)
                        .fontSize(this.fs(11)).fontColor($r('app.color.native_chat_secondary'))
                    }, (_tier: NativeRankAIContextTier, idx: number): string => String(idx))
                  }
                  .width('100%').padding(8).borderRadius(8).alignItems(HorizontalAlign.Start).backgroundColor('#0A808080')
                }

                if (model.timePricingRules.length > 0) {
                  Column({ space: 2 }) {
                    Text(this.text('时段 / 节假日折扣', 'Time & Holiday Discounts'))
                      .fontSize(this.fs(11)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
                    ForEach(model.timePricingRules, (rule: NativeRankAITimePricingRule, idx: number) => {
                      Text(`${rule.label ? `${rule.label} ` : ''}${rule.startTime}-${rule.endTime} · ${(rule.multiplierBps / 10000).toFixed(2).replace(/\.?0+$/, '')}x`)
                        .fontSize(this.fs(11)).fontColor('#2563EB')
                    }, (_rule: NativeRankAITimePricingRule, idx: number): string => String(idx))
                  }
                  .width('100%').padding(8).borderRadius(8).alignItems(HorizontalAlign.Start).backgroundColor('#122563EB')
                }
              }
              .width('100%').padding(12).borderRadius(12).alignItems(HorizontalAlign.Start)
              .backgroundColor('#0D808080')
            }, (model: NativeRankAIModelPrice): string => model.id)
          }
        }
        .width('100%').padding(14).borderRadius(16).alignItems(HorizontalAlign.Start)
        .backgroundColor($r('app.color.native_chat_surface'))
      }

      // Bottom "More Features -> RankAI Web Console" Card
      Button({ type: ButtonType.Normal }) {
        Row({ space: 10 }) {
          Column({ space: 2 }) {
            Text(this.text('更多功能', 'More Features'))
              .fontSize(this.fs(14)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
            Text(this.text('前往 RankAI 网页控制台进行充值、发票或高级管理', 'Open RankAI web console for top-up & advanced settings'))
              .fontSize(this.fs(12)).fontColor($r('app.color.native_chat_secondary'))
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Image($r('app.media.native_chevron_right')).width(14).height(14)
        }
        .width('100%').padding(14)
      }
      .width('100%').padding(0).borderRadius(16).backgroundColor($r('app.color.native_chat_surface'))
      .clickEffect(NATIVE_CARD_CLICK_EFFECT)
      .onClick(() => {
        triggerNativeHaptic('light');
        this.onOpenLink(RANKAI_CONSOLE_URL);
      })
    }
    .width('100%')
  }
}
