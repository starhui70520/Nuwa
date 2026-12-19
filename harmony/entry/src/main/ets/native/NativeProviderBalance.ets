/**
 * 模块职责：统一查询、解析并按凭据绑定缓存多模型服务商（DeepSeek 官方账号/API、RankAI、OpenRouter、SiliconFlow 及兼容 OpenAI Dashboard 账单接口网关）的账户余额与赠金批次。
 * 调用链与依赖：
 * - 上游由侧边栏/设置页余额展示与 `NativeRankAIBalance.ets` 调用；
 * - 下游依赖 `@kit.NetworkKit`（`http` 零重定向 HTTPS 请求）、`@kit.ArkData`（`preferences` 绑定级余额缓存）及 `NativeCredentialBoundary.ets`。
 * 核心约束：
 * 1. 同源零重定向防泄密：所有 API Key 余额探测均通过 `normalizeOrigin` 限定在用户配置的同一安全 HTTPS Origin 内执行，且强制 `maxRedirects: 0`，杜绝重定向跨站泄露 `Authorization: Bearer` 密钥头。
 * 2. 凭据绑定隔离缓存：`NativeBalanceStore` 仅在缓存记录的 `binding` UUID 与当前活跃凭据绑定完全一致时才返回上次缓存金额，切换账号或密钥后旧缓存立即失效。
 * 3. 429 退避与 401 感知：自动解析 `Retry-After` 响应头阻止限流期间连续重试，并在 `x-dsh-auth-token` 收到 HTTP 401 时标记 `accountUnauthorized` 供上层引导重新登录。
 */
import { secureNativeKeyEndpoint } from './NativeCredentialBoundary';
import { url } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { http } from '@kit.NetworkKit';

const DEFAULT_API_ORIGIN: string = 'https://api.deepseek.com';
const DEFAULT_RETRY_AFTER_MS: number = 15000;
const BALANCE_PREFERENCES: string = 'nuwa_balance_cache';
const BALANCE_CACHE_KEY: string = 'latest_v1';
let balanceCacheWrites: Promise<void> = Promise.resolve();

/** 单笔具有有效期与适用渠道范围的赠送额度批次信息（如 RankAI 赠金包）。 */
export interface NativeGrantedCreditLot {
  id: string;
  remainingBalance: string;
  expiresAt: string | null;
  channelScope: string;
}

/** 归一化后的模型服务商账户余额视图模型（含币种、总余额、格式化展示串、可用标记及赠金/充值明细）。 */
export interface NativeDeepSeekBalance {
  currency: string;
  totalBalance: string;
  formatted: string;
  isAvailable: boolean;
  grantedBalance?: string;
  toppedUpBalance?: string;
  grantedLots?: NativeGrantedCreditLot[];
  dailyQuotaMode?: string;
  unlimited?: boolean;
}

type JsonRecord = Record<string, Object>;

interface NormalizedProviderBase {
  base: string;
  pathname: string;
  hostname: string;
}

interface BalanceCandidate {
  currency: string;
  total: string | number;
  granted?: string | number;
  toppedUp?: string | number;
  numeric: number;
}

interface CachedBalance {
  currency: string;
  totalBalance: string;
  isAvailable: boolean;
}

interface BalanceCache {
  binding: string;
  zhCN?: CachedBalance;
  enUS?: CachedBalance;
}

function isRecord(value: Object | null): boolean {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function asRecord(value: Object | null): JsonRecord | null {
  return isRecord(value) ? value as JsonRecord : null;
}

function finiteAmount(value: Object | null): number | null {
  if (typeof value === 'number') {
    return Number.isFinite(value) ? value : null;
  }
  if (typeof value === 'string' && value.trim().length > 0) {
    const parsed = Number(value.trim());
    return Number.isFinite(parsed) ? parsed : null;
  }
  return null;
}

function formatRawAmount(total: string | number): string | null {
  const numeric = typeof total === 'number' ? total : Number(total.trim());
  if (!Number.isFinite(numeric)) {
    return null;
  }
  if (typeof total === 'string' && /^-?\d+\.\d{2}$/.test(total.trim())) {
    return total.trim();
  }
  if (numeric !== 0 && Math.abs(numeric) < 0.01) {
    return numeric.toFixed(4).replace(/0+$/, '').replace(/\.$/, '');
  }
  return numeric.toFixed(2);
}

function buildBalance(currency: string, total: string | number, available: boolean): NativeDeepSeekBalance | null {
  const amount = formatRawAmount(total);
  if (amount === null) {
    return null;
  }
  return displayBalance(currency, amount, available);
}

function displayBalance(currency: string, amount: string, available: boolean): NativeDeepSeekBalance {
  const upperCurrency = currency.trim().toUpperCase();
  let formatted: string;
  if (upperCurrency === 'CNY' || upperCurrency === 'RMB') {
    formatted = `¥${amount}`;
  } else if (upperCurrency === 'USD') {
    formatted = `$${amount}`;
  } else if (upperCurrency === 'EUR') {
    formatted = `€${amount}`;
  } else {
    formatted = `${upperCurrency} ${amount}`;
  }
  return { currency: upperCurrency, totalBalance: amount, formatted: formatted, isAvailable: available };
}

function isBalanceBinding(binding: string): boolean {
  return /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(binding);
}

function cachedBalance(value: Object | null): CachedBalance | undefined {
  const entry = asRecord(value);
  if (!entry || typeof entry.currency !== 'string' || !/^[A-Z]{3}$/.test(entry.currency) ||
    typeof entry.totalBalance !== 'string' || entry.totalBalance.length > 32 ||
    !/^-?\d+(?:\.\d{1,4})?$/.test(entry.totalBalance) ||
    !Number.isFinite(Number(entry.totalBalance)) || typeof entry.isAvailable !== 'boolean') return undefined;
  return { currency: entry.currency, totalBalance: entry.totalBalance, isAvailable: entry.isAvailable };
}

async function readBalanceCache(store: preferences.Preferences, binding: string): Promise<BalanceCache | null> {
  try {
    const raw = await store.get(BALANCE_CACHE_KEY, '');
    if (typeof raw !== 'string' || !raw || raw.length > 1024) return null;
    const cache = asRecord(JSON.parse(raw) as Object);
    if (!cache || cache.binding !== binding) return null;
    return { binding, zhCN: cachedBalance(cache.zhCN ?? null), enUS: cachedBalance(cache.enUS ?? null) };
  } catch {
    return null;
  }
}

function queueBalanceCacheWrite(write: () => Promise<void>): Promise<void> {
  balanceCacheWrites = balanceCacheWrites.then(write).catch(() => {});
  return balanceCacheWrites;
}

/**
 * 按当前凭据绑定（`binding`）与界面语言（`zh-CN` / `en-US`）持久化最近一次成功查询到的余额快照。
 */
export class NativeBalanceStore {
  /** 读取与当前 `binding` 匹配的缓存余额（若绑定已变更或无有效记录则返回 `null`）。 */
  async load(context: common.UIAbilityContext, binding: string, locale: string): Promise<NativeDeepSeekBalance | null> {
    if (!isBalanceBinding(binding)) return null;
    try {
      await balanceCacheWrites;
      const store = await preferences.getPreferences(context, BALANCE_PREFERENCES);
      const cache = await readBalanceCache(store, binding);
      const balance = locale === 'zh-CN' ? (cache?.zhCN ?? cache?.enUS) : (cache?.enUS ?? cache?.zhCN);
      return balance ? displayBalance(balance.currency, balance.totalBalance, balance.isAvailable) : null;
    } catch {
      return null;
    }
  }

  /** 将最新查询到的合法余额写入对应语言槽位并串行刷盘。 */
  save(context: common.UIAbilityContext, binding: string, locale: string, balance: NativeDeepSeekBalance): Promise<void> {
    const entry = cachedBalance(balance);
    if (!isBalanceBinding(binding) || !entry) return Promise.resolve();
    return queueBalanceCacheWrite(async (): Promise<void> => {
      const store = await preferences.getPreferences(context, BALANCE_PREFERENCES);
      const cache: BalanceCache = await readBalanceCache(store, binding) ?? { binding };
      if (locale === 'zh-CN') cache.zhCN = entry;
      else cache.enUS = entry;
      await store.put(BALANCE_CACHE_KEY, JSON.stringify(cache));
      await store.flush();
    });
  }

  /** 清除本地持久化的余额缓存（传入 `binding` 时仅当缓存仍属于该绑定才执行清理）。 */
  clear(context: common.UIAbilityContext, binding: string = ''): Promise<void> {
    return queueBalanceCacheWrite(async (): Promise<void> => {
      const store = await preferences.getPreferences(context, BALANCE_PREFERENCES);
      if (binding && !(await readBalanceCache(store, binding))) return;
      await store.delete(BALANCE_CACHE_KEY);
      await store.flush();
    });
  }
}

function normalizeOrigin(baseUrl: string): NormalizedProviderBase | null {
  const trimmed = baseUrl.trim();
  if (!secureNativeKeyEndpoint(trimmed)) return null;
  try {
    const parsed = url.URL.parseURL(trimmed);
    if (parsed.protocol !== 'https:' || !parsed.hostname || parsed.username || parsed.password) {
      return null;
    }
    let pathname = parsed.pathname.replace(/\/+$/, '');
    pathname = pathname.replace(/\/(?:v1|anthropic(?:\/v1)?)$/i, '');
    parsed.pathname = pathname.length > 0 ? pathname : '/';
    parsed.search = '';
    parsed.hash = '';
    return {
      base: parsed.href.replace(/\/+$/, ''),
      pathname: parsed.pathname.replace(/\/+$/, ''),
      hostname: parsed.hostname.toLowerCase(),
    };
  } catch {
    return null;
  }
}

function retryAfterMs(headers: Object): number {
  const fields = asRecord(headers);
  if (!fields) return DEFAULT_RETRY_AFTER_MS;
  for (const name of Object.keys(fields)) {
    if (name.toLowerCase() !== 'retry-after') continue;
    const raw = fields[name];
    const value = Array.isArray(raw) ? (raw as Object[])[0] : raw;
    if (typeof value !== 'string' && typeof value !== 'number') break;
    const retry = String(value).trim();
    const delay = /^\d+$/.test(retry) ? Number(retry) * 1000 : Date.parse(retry) - Date.now();
    if (Number.isFinite(delay)) return Math.max(1000, delay);
    break;
  }
  return DEFAULT_RETRY_AFTER_MS;
}

/**
 * 单次可取消的服务商余额 HTTP 查询请求控制器。
 */
export class NativeBalanceRequest {
  private request?: http.HttpRequest;
  private cancelled: boolean = false;
  retryAfterMs: number = 0;
  accountUnauthorized: boolean = false;

  /** 根据传入的 DeepSeek 账号令牌或自配 API Key 自动路由查询并解析账户余额。 */
  async fetch(baseUrl: string, apiKey: string, accountToken: string, locale: string): Promise<NativeDeepSeekBalance | null> {
    const token = accountToken.trim();
    if (token) {
      if (/[\r\n]/.test(token)) return null;
      const header: Record<string, string> = {};
      header['x-dsh-auth-token'] = token;
      return parseDeepSeekBalance(await this.getJson(DEFAULT_API_ORIGIN, '/user/balance', header), locale);
    }
    return fetchNativeProviderBalance(this, baseUrl, apiKey, locale);
  }

  /** 立即取消正在进行的余额 HTTP 请求并释放底层连接句柄。 */
  cancel(): void {
    this.cancelled = true;
    const request = this.request;
    this.request = undefined;
    if (request) this.release(request);
  }

  async getJson(origin: string, path: string, header: Record<string, string>): Promise<Object | null> {
    if (this.cancelled || this.retryAfterMs) return null;
    let request: http.HttpRequest | undefined;
    try {
      request = http.createHttp();
      this.request = request;
      const response = await request.request(`${origin}${path}`, {
        method: http.RequestMethod.GET,
        header: header,
        usingCache: false,
        connectTimeout: 10000,
        readTimeout: 10000,
        expectDataType: http.HttpDataType.STRING,
        maxRedirects: 0,
      });
      if (response.responseCode === 401 && header['x-dsh-auth-token']) this.accountUnauthorized = true;
      if (response.responseCode === 429) this.retryAfterMs = retryAfterMs(response.header);
      if (response.responseCode < 200 || response.responseCode >= 300) return null;
      const raw = typeof response.result === 'string' ? response.result : JSON.stringify(response.result);
      return JSON.parse(raw) as Object;
    } catch {
      return null;
    } finally {
      if (request && this.request === request) {
        this.request = undefined;
        this.release(request);
      }
    }
  }

  private release(request: http.HttpRequest): void {
    try {
      request.destroy();
    } catch {
      // The system can close a request while the page is cancelling it.
    }
  }
}

function parseDeepSeekBalance(value: Object | null, locale: string): NativeDeepSeekBalance | null {
  const payload = asRecord(value);
  if (!payload || !Array.isArray(payload.balance_infos)) {
    return null;
  }
  const candidates: BalanceCandidate[] = [];
  const infos = payload.balance_infos as Array<Object>;
  for (let index = 0; index < infos.length; index++) {
    const info = asRecord(infos[index]);
    if (!info || typeof info.currency !== 'string' ||
      (typeof info.total_balance !== 'string' && typeof info.total_balance !== 'number')) {
      continue;
    }
    const numeric = finiteAmount(info.total_balance);
    if (numeric !== null) {
      const granted = (typeof info.granted_balance === 'string' || typeof info.granted_balance === 'number')
        ? info.granted_balance as string | number : undefined;
      const toppedUp = (typeof info.topped_up_balance === 'string' || typeof info.topped_up_balance === 'number')
        ? info.topped_up_balance as string | number : undefined;
      candidates.push({
        currency: info.currency,
        total: info.total_balance as string | number,
        granted: granted,
        toppedUp: toppedUp,
        numeric: numeric,
      });
    }
  }
  if (candidates.length === 0) {
    return null;
  }
  const positive: BalanceCandidate[] = [];
  for (let index = 0; index < candidates.length; index++) {
    if (candidates[index].numeric > 0) {
      positive.push(candidates[index]);
    }
  }
  const pool = positive.length > 0 ? positive : candidates;
  const preferred = locale.toLowerCase().startsWith('zh') ? 'CNY' : 'USD';
  let chosen = pool[0];
  for (let index = 0; index < pool.length; index++) {
    if (pool[index].currency.trim().toUpperCase() === preferred) {
      chosen = pool[index];
      break;
    }
  }
  const available = typeof payload.is_available === 'boolean' ? payload.is_available : chosen.numeric > 0;
  const base = buildBalance(chosen.currency, chosen.total, available);
  if (!base) {
    return null;
  }
  if (chosen.granted !== undefined) {
    const formattedGranted = formatRawAmount(chosen.granted);
    if (formattedGranted !== null) base.grantedBalance = formattedGranted;
  }
  if (chosen.toppedUp !== undefined) {
    const formattedTopped = formatRawAmount(chosen.toppedUp);
    if (formattedTopped !== null) base.toppedUpBalance = formattedTopped;
  }
  if (Array.isArray(payload.granted_lots)) {
    const rawLots = payload.granted_lots as Array<Object>;
    const lots: NativeGrantedCreditLot[] = [];
    for (let index = 0; index < rawLots.length; index++) {
      const lot = asRecord(rawLots[index]);
      if (!lot) continue;
      // 兼容服务端实际字段 remaining_balance 与文档字段 remaining_credits
      const rawRem = lot.remaining_balance !== undefined ? lot.remaining_balance : lot.remaining_credits;
      if (typeof rawRem !== 'string' && typeof rawRem !== 'number') continue;
      const formattedRem = formatRawAmount(rawRem as string | number);
      if (formattedRem === null) continue;
      lots.push({
        id: typeof lot.id === 'string' ? lot.id : String(index),
        remainingBalance: formattedRem,
        expiresAt: typeof lot.expires_at === 'string' ? lot.expires_at : null,
        channelScope: typeof lot.channel_scope === 'string' ? lot.channel_scope : 'global',
      });
    }
    if (lots.length > 0) base.grantedLots = lots;
  }
  if (typeof payload.app_daily_quota_mode === 'string' && payload.app_daily_quota_mode.trim().length > 0) {
    base.dailyQuotaMode = payload.app_daily_quota_mode.trim();
  }
  if (typeof payload.unlimited === 'boolean') {
    base.unlimited = payload.unlimited;
  }
  return base;
}

function toYmd(timestamp: number): string {
  const date = new Date(timestamp);
  const month = String(date.getMonth() + 1).padStart(2, '0');
  const day = String(date.getDate()).padStart(2, '0');
  return `${date.getFullYear()}-${month}-${day}`;
}

/**
 * Read a provider balance using the active API-key origin. Every request stays
 * on that HTTPS origin, disables redirects, and returns null for unsupported or
 * unavailable provider endpoints.
 */
async function fetchNativeProviderBalance(
  request: NativeBalanceRequest,
  baseUrl: string,
  apiKey: string,
  locale: string,
): Promise<NativeDeepSeekBalance | null> {
  const key = apiKey.trim();
  if (!key || /[\r\n]/.test(key)) {
    return null;
  }
  const normalized = normalizeOrigin(baseUrl);
  if (!normalized) {
    return null;
  }
  const base = normalized.base;
  const header: Record<string, string> = {};
  header['Authorization'] = `Bearer ${key}`;

  if (normalized.hostname.includes('rankai.rankchord.com')) {
    const rankaiV1 = parseDeepSeekBalance(await request.getJson(base, '/v1/user/balance', header), locale);
    if (rankaiV1) {
      return rankaiV1;
    }
    const rankaiDirect = parseDeepSeekBalance(await request.getJson(base, '/user/balance', header), locale);
    if (rankaiDirect) {
      return rankaiDirect;
    }
    return null;
  }

  if (normalized.hostname.includes('openrouter.ai')) {
    const creditsPath = normalized.pathname.endsWith('/api') ? '/v1/credits' : '/api/v1/credits';
    const payload = asRecord(await request.getJson(base, creditsPath, header));
    const data = payload && asRecord(payload.data) ? asRecord(payload.data) : payload;
    if (!data) {
      return null;
    }
    const credits = finiteAmount(data.total_credits);
    const usage = finiteAmount(data.total_usage);
    if (credits === null || usage === null) {
      return null;
    }
    const remaining = credits - usage;
    return buildBalance('USD', remaining, remaining > 0);
  }

  if (normalized.hostname.includes('siliconflow')) {
    const payload = asRecord(await request.getJson(base, '/v1/user/info', header));
    const data = payload && asRecord(payload.data) ? asRecord(payload.data) : payload;
    if (!data || (typeof data.totalBalance !== 'string' && typeof data.totalBalance !== 'number')) {
      return null;
    }
    const amount = finiteAmount(data.totalBalance);
    if (amount === null) {
      return null;
    }
    return buildBalance('CNY', data.totalBalance as string | number, amount > 0);
  }

  const deepSeek = await request.getJson(base, '/user/balance', header);
  const directBalance = parseDeepSeekBalance(deepSeek, locale);
  if (directBalance) {
    return directBalance;
  }
  const v1Balance = parseDeepSeekBalance(await request.getJson(base, '/v1/user/balance', header), locale);
  if (v1Balance) {
    return v1Balance;
  }

  const subscription = asRecord(await request.getJson(base, '/v1/dashboard/billing/subscription', header));
  if (!subscription || typeof subscription.hard_limit_usd !== 'number' ||
    !Number.isFinite(subscription.hard_limit_usd) || subscription.hard_limit_usd <= 0 ||
    subscription.hard_limit_usd >= 10_000_000) {
    return null;
  }
  const now = Date.now();
  const startDate = toYmd(now - 99 * 86_400_000);
  const endDate = toYmd(now + 86_400_000);
  const usagePath = `/v1/dashboard/billing/usage?start_date=${startDate}&end_date=${endDate}`;
  const usage = asRecord(await request.getJson(base, usagePath, header));
  if (!usage || typeof usage.total_usage !== 'number' || !Number.isFinite(usage.total_usage)) {
    return null;
  }
  const remaining = subscription.hard_limit_usd - usage.total_usage / 100;
  return buildBalance('USD', remaining, remaining > 0);
}
