/**
 * 模块职责：实现 RankChord 统一通行证与 RankAI 托管网关的认证与账户生命周期控制器（邮箱验证码登录、密码+MFA 两步验证登录、单飞防重入令牌刷新、资料/头像修改、设备级托管 `rankaiApiKey` 置换、每日签到及双端吊销登出）。
 * 调用链与依赖：
 * - 上游由 `NativeRankChordLogin.ets`、`NativeRankAIBalance.ets`、设置页账户卡片及聊天主通道鉴权逻辑调用；
 * - 下游依赖 `NativeRankChordSessionStore.ets`（双槽位原子安全存储与世代校验）、`@kit.NetworkKit`（`http`）、`@kit.RemoteCommunicationKit`（`rcp` 支持 `PATCH` 与二进制头像上传）及 `@kit.ArkData` `preferences`。
 * 核心约束：
 * 1. 单飞并发合并（Single-Flight）：同一会话世代（`generation`）并发触发的 `refreshSession` 与 `exchangeManagedRankAIKey` 分别通过 `refreshFlights` / `exchangeFlights` 共享同一个在途 Promise，防止一次性 Refresh Token 被并发重放导致整会话吊销。
 * 2. 乐观状态防回退：拉取 `/account/me` 期间若用户已主动修改昵称或头像（`latest.user` 与快照不一致），放弃旧的拉取回写；登出操作先同步使本地会话世代失效再最佳努力异步吊销远端托管 Key 与 Refresh Token。
 */
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { deviceInfo } from '@kit.BasicServicesKit';
import { http } from '@kit.NetworkKit';
import { rcp } from '@kit.RemoteCommunicationKit';
import { NativeLocale } from './NativeLocation';
import {
  beginRankChordLogin, clearNativeRankChordSession, commitRankChordLogin, currentRankChordSession,
  loadNativeRankChordSession, NativeRankChordSession, NativeRankChordUser, RC_PREFS,
  setRankChordQuotaMode, updateRankChordSession,
} from './NativeRankChordSessionStore';

export {
  clearNativeRankChordSession, currentRankChordSession, loadNativeRankChordSession, NativeRankChordSession,
  NativeRankChordUser, setRankChordQuotaMode,
};

/** RankChord 通行证认证服务官方 HTTPS Origin。 */
export const RANKCHORD_ACCOUNT_ORIGIN: string = 'https://account.rankchord.com';
/** Nuwa 原生客户端向 RankChord 认证服务申报的固定 `client_id`。 */
export const RANKCHORD_CLIENT_ID: string = 'nuwa-app';
/** RankAI 模型与账单 API 网关官方 HTTPS Origin。 */
export const RANKAI_API_ORIGIN: string = 'https://api.rankai.rankchord.com';
/** RankAI 网页控制台跳转 URL。 */
export const RANKAI_CONSOLE_URL: string = 'https://rankai.rankchord.com';

const decoder = util.TextDecoder.create('utf-8');
const refreshFlights = new Map<number, Promise<NativeRankChordSession | null>>();
const exchangeFlights = new Map<number, Promise<NativeRankChordSession | null>>();

/** 发送邮箱登录一次性验证码后的有效期与重发冷却结果。 */
export interface NativeRankChordOtpSent {
  sent: boolean;
  expiresIn: number;
  cooldownSeconds: number;
}

/** 密码登录命中两步验证（MFA）时返回的挑战令牌、可用验证方式与脱敏邮箱。 */
export interface NativeRankChordMfaChallenge {
  mfaToken: string;
  methods: string[];
  maskedEmail: string;
}

/** 邮箱验证码登录完成后的会话快照及新注册用户标记。 */
export interface NativeRankChordAuthResult {
  session: NativeRankChordSession;
  isNewUser: boolean;
}

/** 密码登录结果（直接返回已提交会话，或指示进入 MFA 二次验证）。 */
export interface NativeRankChordPasswordResult {
  mfaRequired: boolean;
  session?: NativeRankChordSession;
  challenge?: NativeRankChordMfaChallenge;
}

/** RankAI 每日签到赠金领取结果。 */
export interface NativeRankChordCheckinOutcome {
  granted: boolean;
  alreadyClaimed: boolean;
  mode: string;
  grantedCreditsDisplay: string;
}

/** RankChord / RankAI 接口返回非 2xx 或网络故障时抛出的结构化 API 异常。 */
export class NativeRankChordApiError extends Error {
  status: number;
  code: string;

  constructor(status: number, code: string, message: string) {
    super(message);
    this.status = status;
    this.code = code;
  }
}

interface ApiErrorInner {
  code?: string;
  message?: string;
}

interface ApiErrorEnvelope {
  error?: ApiErrorInner;
}

interface RawUserPayload {
  id?: string;
  username?: string;
  nickname?: string;
  avatar_url?: string | null;
  primary_email?: string;
}

interface RawMePayload {
  user?: RawUserPayload;
  id?: string;
  username?: string;
  nickname?: string;
  avatar_url?: string | null;
  primary_email?: string;
}

interface RawAuthPayload {
  access_token?: string;
  refresh_token?: string;
  expires_in?: number;
  session_id?: string;
  is_new_user?: boolean;
  mfa_required?: boolean;
  mfa_token?: string;
  methods?: string[];
  masked_email?: string;
  user?: RawUserPayload;
}

interface RawOtpPayload {
  sent?: boolean;
  expires_in?: number;
  cooldown_seconds?: number;
}

interface RawExchangePayload {
  api_key?: string;
  key_id?: string;
  app_daily_quota_mode?: string;
}

interface RawCheckinPayload {
  granted?: boolean;
  already_claimed?: boolean;
  already_checked_in?: boolean;
  mode?: string;
  grant_date?: string;
  granted_credits?: string | number;
  expires_at?: string | null;
}

interface SendEmailOtpBody {
  email: string;
  purpose: string;
}

interface VerifyEmailOtpBody {
  email: string;
  code: string;
  client_id: string;
  device_name: string;
  platform: string;
}

interface PasswordLoginBody {
  identifier: string;
  password: string;
  client_id: string;
  device_name: string;
  platform: string;
}

interface MfaSendCodeBody {
  mfa_token: string;
}

interface MfaVerifyBody {
  mfa_token: string;
  method: string;
  code: string;
}

interface RefreshBody {
  refresh_token: string;
}

interface LogoutBody {
  refresh_token: string;
  all_devices: boolean;
}

interface ExchangeBody {
  app_name: string;
  client_id: string;
  device_id: string;
  device_model: string;
  platform: string;
}

interface CheckinBody {
  channel: string;
}

interface UpdateProfileBody {
  nickname: string;
}

interface RawHttpResponse {
  status: number;
  body: string;
}

/** 判断给定配额模式是否属于每日签到领赠金模式（`daily_grant` 或 `daily_random`）。 */
export function isRankAIDailyGrantMode(mode: string | null | undefined): boolean {
  return mode === 'daily_grant' || mode === 'daily_random';
}

/** 按“昵称 -> 用户名 -> 主邮箱”优先级提取用户的展示名称。 */
export function rankChordDisplayName(user: NativeRankChordUser | null | undefined): string {
  if (!user) return '';
  if (user.nickname.trim()) return user.nickname.trim();
  if (user.username.trim()) return user.username.trim();
  return user.primaryEmail.trim();
}

/** 将毫秒时间戳格式化为北京时间（UTC+8）的 `YYYY-MM-DD` 日期字符串。 */
export function beijingDateYmd(now: number = Date.now()): string {
  const cst = new Date(now + 8 * 3600000);
  const year = cst.getUTCFullYear();
  const month = String(cst.getUTCMonth() + 1).padStart(2, '0');
  const day = String(cst.getUTCDate()).padStart(2, '0');
  return `${year}-${month}-${day}`;
}

/** 格式化赠金批次的到期时间（若在北京时间当日到期则显示“今日 24:00”）。 */
export function formatRankChordLotExpiry(expiresAt: string | null, locale: NativeLocale): string {
  if (!expiresAt) return '';
  const ts = Date.parse(expiresAt);
  if (!Number.isFinite(ts)) return '';
  if (beijingDateYmd(ts) === beijingDateYmd()) {
    return locale === 'en-US' ? 'today 24:00 CST' : '今日 24:00';
  }
  const cst = new Date(ts + 8 * 3600000);
  const mm = String(cst.getUTCMonth() + 1).padStart(2, '0');
  const dd = String(cst.getUTCDate()).padStart(2, '0');
  const hh = String(cst.getUTCHours()).padStart(2, '0');
  const min = String(cst.getUTCMinutes()).padStart(2, '0');
  return `${mm}-${dd} ${hh}:${min}`;
}

function parseUserPayload(raw?: RawUserPayload): NativeRankChordUser {
  if (!raw || typeof raw.id !== 'string' || !raw.id.trim()) {
    throw new NativeRankChordApiError(500, 'invalid_response', '账号信息格式异常');
  }
  return {
    id: raw.id,
    username: typeof raw.username === 'string' ? raw.username : '',
    nickname: typeof raw.nickname === 'string' ? raw.nickname : '',
    avatarUrl: typeof raw.avatar_url === 'string' ? raw.avatar_url : '',
    primaryEmail: typeof raw.primary_email === 'string' ? raw.primary_email : '',
  };
}

function parseApiError(status: number, body: string): NativeRankChordApiError {
  let code = `http_${status}`;
  let message = body.trim() || `请求失败 (HTTP ${status})`;
  try {
    const parsed = JSON.parse(body) as ApiErrorEnvelope;
    if (parsed?.error?.code) code = parsed.error.code;
    if (parsed?.error?.message) message = parsed.error.message;
  } catch {
    // Non-JSON error body.
  }
  return new NativeRankChordApiError(status, code, message);
}

function formatCreditsNumeric(raw: string | number | undefined): string {
  if (raw === undefined) return '';
  const num = typeof raw === 'number' ? raw : Number(raw.trim());
  if (!Number.isFinite(num) || num <= 0) return '';
  if (num < 0.01) {
    return num.toFixed(4).replace(/0+$/, '').replace(/\.$/, '');
  }
  return num.toFixed(2);
}

/**
 * RankChord 账号鉴权、令牌轮换、资料维护与 RankAI 托管密钥管理控制器。
 */
export class NativeRankChordController {
  private lastExchangeGeneration: number = -1;
  private lastProfileGeneration: number = -1;
  private lastExchangeAttemptAt: number = 0;
  private lastProfileSyncAt: number = 0;
  private readonly checkinInFlight = new Set<number>();

  private async getDeviceId(context: common.UIAbilityContext): Promise<string> {
    const store = await preferences.getPreferences(context, RC_PREFS);
    const existing = await store.get('deviceId', '') as string;
    if (existing) return existing;
    const created = util.generateRandomUUID(true);
    await store.put('deviceId', created);
    await store.flush();
    return created;
  }

  private deviceModel(): string {
    return (deviceInfo.marketName || 'HarmonyOS').trim() || 'HarmonyOS';
  }

  private async requestHttp(
    urlStr: string,
    method: http.RequestMethod,
    headers: Record<string, string>,
    body?: string
  ): Promise<RawHttpResponse> {
    const req = http.createHttp();
    try {
      const merged: Record<string, string> = {};
      merged['Accept'] = 'application/json';
      const keys = Object.keys(headers);
      for (let i = 0; i < keys.length; i++) {
        merged[keys[i]] = headers[keys[i]];
      }
      const response = await req.request(urlStr, {
        method: method,
        header: merged,
        extraData: body,
        connectTimeout: 15000,
        readTimeout: 20000,
        maxRedirects: 0,
        expectDataType: http.HttpDataType.STRING,
      });
      const rawBody = typeof response.result === 'string' ? response.result : JSON.stringify(response.result ?? '');
      return { status: response.responseCode, body: rawBody };
    } catch {
      throw new NativeRankChordApiError(0, 'network_error', '网络异常，请检查你的网络状况');
    } finally {
      req.destroy();
    }
  }

  private buildSession(payload: RawAuthPayload, prev: NativeRankChordSession | null): NativeRankChordSession {
    const accessToken = payload.access_token ?? '';
    const refreshToken = payload.refresh_token ?? '';
    if (!accessToken || !refreshToken) {
      throw new NativeRankChordApiError(500, 'invalid_response', '服务端未返回有效登录令牌');
    }
    const user = parseUserPayload(payload.user);
    const sameUser = prev !== null && prev.user.id === user.id;
    const expiresIn = typeof payload.expires_in === 'number' && payload.expires_in > 0 ? payload.expires_in : 900;
    return {
      generation: 0,
      accessToken: accessToken,
      refreshToken: refreshToken,
      accessExpiresAt: Date.now() + Math.max(60, expiresIn) * 1000,
      sessionId: payload.session_id ?? (sameUser ? prev.sessionId : ''),
      user: user,
      rankaiApiKey: sameUser ? prev.rankaiApiKey : '',
      rankaiKeyId: sameUser ? prev.rankaiKeyId : '',
      dailyQuotaMode: sameUser ? prev.dailyQuotaMode : '',
    };
  }

  async sendEmailOtp(email: string): Promise<NativeRankChordOtpSent> {
    const headers: Record<string, string> = {};
    headers['Content-Type'] = 'application/json';
    const body: SendEmailOtpBody = { email: email.trim(), purpose: 'login' };
    const res = await this.requestHttp(
      `${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/email/send-code`,
      http.RequestMethod.POST,
      headers,
      JSON.stringify(body)
    );
    if (res.status < 200 || res.status >= 300) {
      throw parseApiError(res.status, res.body);
    }
    const parsed = JSON.parse(res.body) as RawOtpPayload;
    return {
      sent: parsed.sent !== false,
      expiresIn: typeof parsed.expires_in === 'number' ? parsed.expires_in : 300,
      cooldownSeconds: typeof parsed.cooldown_seconds === 'number' ? parsed.cooldown_seconds : 60,
    };
  }

  async verifyEmailOtp(
    context: common.UIAbilityContext,
    email: string,
    code: string,
    prev: NativeRankChordSession | null
  ): Promise<NativeRankChordAuthResult> {
    const attempt = beginRankChordLogin();
    const headers: Record<string, string> = {};
    headers['Content-Type'] = 'application/json';
    const body: VerifyEmailOtpBody = {
      email: email.trim(),
      code: code.trim(),
      client_id: RANKCHORD_CLIENT_ID,
      device_name: this.deviceModel(),
      platform: 'harmonyos',
    };
    const res = await this.requestHttp(
      `${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/email/verify`,
      http.RequestMethod.POST,
      headers,
      JSON.stringify(body)
    );
    if (res.status < 200 || res.status >= 300) {
      throw parseApiError(res.status, res.body);
    }
    const parsed = JSON.parse(res.body) as RawAuthPayload;
    const session = await commitRankChordLogin(context, this.buildSession(parsed, prev), attempt);
    return { session: session, isNewUser: parsed.is_new_user === true };
  }

  async loginPassword(
    context: common.UIAbilityContext,
    identifier: string,
    password: string,
    prev: NativeRankChordSession | null
  ): Promise<NativeRankChordPasswordResult> {
    const attempt = beginRankChordLogin();
    const headers: Record<string, string> = {};
    headers['Content-Type'] = 'application/json';
    const body: PasswordLoginBody = {
      identifier: identifier.trim(),
      password: password,
      client_id: RANKCHORD_CLIENT_ID,
      device_name: this.deviceModel(),
      platform: 'harmonyos',
    };
    const res = await this.requestHttp(
      `${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/password/login`,
      http.RequestMethod.POST,
      headers,
      JSON.stringify(body)
    );
    if (res.status < 200 || res.status >= 300) {
      throw parseApiError(res.status, res.body);
    }
    const parsed = JSON.parse(res.body) as RawAuthPayload;
    if (parsed.mfa_required === true) {
      const methods: string[] = [];
      if (Array.isArray(parsed.methods)) {
        for (let i = 0; i < parsed.methods.length; i++) {
          if (parsed.methods[i] === 'totp' || parsed.methods[i] === 'email') {
            methods.push(parsed.methods[i]);
          }
        }
      }
      if (methods.length === 0) methods.push('totp');
      return {
        mfaRequired: true,
        challenge: {
          mfaToken: parsed.mfa_token ?? '',
          methods: methods,
          maskedEmail: parsed.masked_email ?? '',
        },
      };
    }
    const session = await commitRankChordLogin(context, this.buildSession(parsed, prev), attempt);
    return { mfaRequired: false, session: session };
  }

  async sendMfaEmailCode(mfaToken: string): Promise<number> {
    const headers: Record<string, string> = {};
    headers['Content-Type'] = 'application/json';
    const body: MfaSendCodeBody = { mfa_token: mfaToken };
    const res = await this.requestHttp(
      `${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/mfa/send-email-code`,
      http.RequestMethod.POST,
      headers,
      JSON.stringify(body)
    );
    if (res.status < 200 || res.status >= 300) {
      throw parseApiError(res.status, res.body);
    }
    const parsed = JSON.parse(res.body) as RawOtpPayload;
    return typeof parsed.cooldown_seconds === 'number' ? parsed.cooldown_seconds : 60;
  }

  async verifyMfa(
    context: common.UIAbilityContext,
    mfaToken: string,
    method: string,
    code: string,
    prev: NativeRankChordSession | null
  ): Promise<NativeRankChordSession> {
    const attempt = beginRankChordLogin();
    const headers: Record<string, string> = {};
    headers['Content-Type'] = 'application/json';
    const body: MfaVerifyBody = {
      mfa_token: mfaToken,
      method: method,
      code: code.trim(),
    };
    const res = await this.requestHttp(
      `${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/mfa/verify`,
      http.RequestMethod.POST,
      headers,
      JSON.stringify(body)
    );
    if (res.status < 200 || res.status >= 300) {
      throw parseApiError(res.status, res.body);
    }
    const parsed = JSON.parse(res.body) as RawAuthPayload;
    const session = await commitRankChordLogin(context, this.buildSession(parsed, prev), attempt);
    return session;
  }

  async refreshSession(
    context: common.UIAbilityContext,
    current: NativeRankChordSession,
    force: boolean = false
  ): Promise<NativeRankChordSession | null> {
    const active = currentRankChordSession(current);
    if (!active) return null;
    // A delayed 401 may describe a token which another controller already rotated.
    if (active.refreshToken !== current.refreshToken || active.accessToken !== current.accessToken) return active;
    const existing = refreshFlights.get(active.generation);
    if (existing) return existing;
    if (!force && active.accessToken && active.accessExpiresAt - Date.now() > 60000) return active;
    if (!active.refreshToken) {
      if (!force && active.accessToken && active.accessExpiresAt > Date.now()) return active;
      await clearNativeRankChordSession(context);
      return null;
    }
    const flight = this.executeRefresh(context, active);
    refreshFlights.set(active.generation, flight);
    try {
      return await flight;
    } finally {
      if (refreshFlights.get(active.generation) === flight) refreshFlights.delete(active.generation);
    }
  }

  private async executeRefresh(
    context: common.UIAbilityContext,
    snapshot: NativeRankChordSession
  ): Promise<NativeRankChordSession | null> {
    try {
      const headers: Record<string, string> = {};
      headers['Content-Type'] = 'application/json';
      const body: RefreshBody = { refresh_token: snapshot.refreshToken };
      const res = await this.requestHttp(
        `${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/refresh`,
        http.RequestMethod.POST,
        headers,
        JSON.stringify(body)
      );
      const latest = currentRankChordSession(snapshot);
      if (!latest || latest.refreshToken !== snapshot.refreshToken) return latest;
      if (res.status === 401) {
        await clearNativeRankChordSession(context);
        return null;
      }
      if (res.status < 200 || res.status >= 300) return latest;
      const parsed = JSON.parse(res.body) as RawAuthPayload;
      if (!parsed.access_token || !parsed.refresh_token) return latest;
      const user = parsed.user?.id ? parseUserPayload(parsed.user) : null;
      if (user && user.id !== latest.user.id) return null;
      const expiresIn = typeof parsed.expires_in === 'number' && parsed.expires_in > 0 ? parsed.expires_in : 900;
      return await updateRankChordSession(context, snapshot, (next: NativeRankChordSession): void => {
        next.accessToken = parsed.access_token ?? '';
        next.refreshToken = parsed.refresh_token ?? '';
        next.accessExpiresAt = Date.now() + Math.max(60, expiresIn) * 1000;
        if (parsed.session_id) next.sessionId = parsed.session_id;
        if (user) next.user = user;
      }, true);
    } catch {
      return currentRankChordSession(snapshot);
    }
  }

  private async updateUser(
    context: common.UIAbilityContext, source: NativeRankChordSession, user: NativeRankChordUser
  ): Promise<NativeRankChordSession> {
    if (user.id !== source.user.id) throw new NativeRankChordApiError(401, 'user_changed', '账号信息已变化');
    const updated = await updateRankChordSession(context, source, (latest: NativeRankChordSession): void => {
      latest.user = user;
    });
    if (!updated) throw new NativeRankChordApiError(401, 'user_changed', '登录状态已变化');
    return updated;
  }

  async fetchMe(
    context: common.UIAbilityContext,
    current: NativeRankChordSession,
    force: boolean = false
  ): Promise<NativeRankChordSession | null> {
    if (!force && this.lastProfileGeneration === current.generation && Date.now() - this.lastProfileSyncAt < 300000) {
      return currentRankChordSession(current);
    }
    this.lastProfileGeneration = current.generation;
    this.lastProfileSyncAt = Date.now();
    let active = await this.refreshSession(context, current, false);
    if (!active) return null;

    const doFetch = async (token: string): Promise<RawHttpResponse> => {
      const headers: Record<string, string> = {};
      headers['Authorization'] = `Bearer ${token}`;
      return this.requestHttp(`${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/account/me`, http.RequestMethod.GET, headers);
    };

    try {
      let res = await doFetch(active.accessToken);
      if (res.status === 401) {
        active = await this.refreshSession(context, active, true);
        if (!active) return null;
        res = await doFetch(active.accessToken);
      }
      if (res.status < 200 || res.status >= 300) return currentRankChordSession(active);
      const parsed = JSON.parse(res.body) as RawMePayload;
      const user = parseUserPayload(parsed.user ?? parsed);
      // A newer explicit profile edit wins over an earlier fetch.
      const latest = currentRankChordSession(active);
      if (!latest || latest.user.nickname !== active.user.nickname || latest.user.avatarUrl !== active.user.avatarUrl) {
        return latest;
      }
      return await this.updateUser(context, active, user);
    } catch {
      return currentRankChordSession(active);
    }
  }

  private async requestRcp(
    urlStr: string,
    method: string,
    headers: rcp.RequestHeaders,
    content?: rcp.RequestContent
  ): Promise<RawHttpResponse> {
    if (!canIUse('SystemCapability.Collaboration.RemoteCommunication')) {
      throw new NativeRankChordApiError(0, 'network_error', '当前系统环境不支持此网络请求');
    }
    const session = rcp.createSession({
      requestConfiguration: {
        transfer: {
          autoRedirect: false,
          timeout: { connectMs: 15000, inactivityMs: 25000, transferMs: 30000 },
        },
      },
    });
    try {
      const req = new rcp.Request(urlStr, method, headers, content);
      const res = await session.fetch(req);
      const bodyStr = res.body ? decoder.decodeToString(new Uint8Array(res.body)) : '';
      return { status: res.statusCode, body: bodyStr };
    } catch {
      throw new NativeRankChordApiError(0, 'network_error', '网络异常，请检查你的网络状况');
    } finally {
      try {
        session.close();
      } catch {
        // Ignore close race.
      }
    }
  }

  async updateProfile(
    context: common.UIAbilityContext,
    current: NativeRankChordSession,
    nickname: string
  ): Promise<NativeRankChordSession> {
    let active = await this.refreshSession(context, current, false);
    if (!active) {
      throw new NativeRankChordApiError(401, 'unauthorized', '登录状态已过期，请重新登录');
    }
    const payload: UpdateProfileBody = { nickname: nickname.trim() };
    const bodyJson = JSON.stringify(payload);
    const sendOnce = async (token: string): Promise<RawHttpResponse> => {
      const headers: rcp.RequestHeaders = {
        'accept': 'application/json',
        'content-type': 'application/json',
        'authorization': `Bearer ${token}`,
      };
      return this.requestRcp(`${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/account/profile`, 'PATCH', headers, bodyJson);
    };
    let res = await sendOnce(active.accessToken);
    if (res.status === 401) {
      active = await this.refreshSession(context, active, true);
      if (!active) {
        throw new NativeRankChordApiError(401, 'unauthorized', '登录状态已过期，请重新登录');
      }
      res = await sendOnce(active.accessToken);
    }
    if (res.status < 200 || res.status >= 300) {
      throw parseApiError(res.status, res.body);
    }
    const parsed = JSON.parse(res.body) as RawMePayload;
    const user = parseUserPayload(parsed.user ?? parsed);
    return this.updateUser(context, active, user);
  }

  async uploadAvatar(
    context: common.UIAbilityContext,
    current: NativeRankChordSession,
    imageBytes: ArrayBuffer,
    mimeType: string = 'image/jpeg'
  ): Promise<NativeRankChordSession> {
    if (imageBytes.byteLength > 2 * 1024 * 1024) {
      throw new NativeRankChordApiError(413, 'avatar_too_large', '头像图片不能超过 2 MB');
    }
    let active = await this.refreshSession(context, current, false);
    if (!active) {
      throw new NativeRankChordApiError(401, 'unauthorized', '登录状态已过期，请重新登录');
    }
    const sendOnce = async (token: string): Promise<RawHttpResponse> => {
      const headers: rcp.RequestHeaders = {
        'accept': 'application/json',
        'content-type': mimeType,
        'authorization': `Bearer ${token}`,
      };
      return this.requestRcp(`${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/account/avatar`, 'POST', headers, imageBytes);
    };
    let res = await sendOnce(active.accessToken);
    if (res.status === 401) {
      active = await this.refreshSession(context, active, true);
      if (!active) {
        throw new NativeRankChordApiError(401, 'unauthorized', '登录状态已过期，请重新登录');
      }
      res = await sendOnce(active.accessToken);
    }
    if (res.status < 200 || res.status >= 300) {
      throw parseApiError(res.status, res.body);
    }
    const parsed = JSON.parse(res.body) as RawMePayload;
    const user = parseUserPayload(parsed.user ?? parsed);
    return this.updateUser(context, active, user);
  }

  async exchangeManagedRankAIKey(
    context: common.UIAbilityContext,
    current: NativeRankChordSession,
    force: boolean = false
  ): Promise<NativeRankChordSession | null> {
    const latest = currentRankChordSession(current);
    if (!latest) return null;
    if (force && current.rankaiApiKey !== latest.rankaiApiKey && latest.rankaiApiKey) return latest;
    const existing = exchangeFlights.get(latest.generation);
    if (existing) return existing;
    if (!force && this.lastExchangeGeneration === latest.generation &&
      Date.now() - this.lastExchangeAttemptAt < 60000) return latest;
    this.lastExchangeGeneration = latest.generation;
    this.lastExchangeAttemptAt = Date.now();
    const flight = this.executeExchange(context, latest);
    exchangeFlights.set(latest.generation, flight);
    try {
      return await flight;
    } finally {
      if (exchangeFlights.get(latest.generation) === flight) exchangeFlights.delete(latest.generation);
    }
  }

  private async executeExchange(
    context: common.UIAbilityContext, current: NativeRankChordSession
  ): Promise<NativeRankChordSession | null> {
    try {
      let active = await this.refreshSession(context, current, false);
      if (!active) return null;
      const deviceId = await this.getDeviceId(context);
      if (!currentRankChordSession(active)) return null;
      const body: ExchangeBody = {
        app_name: 'Nuwa',
        client_id: RANKCHORD_CLIENT_ID,
        device_id: deviceId,
        device_model: this.deviceModel(),
        platform: 'harmonyos',
      };
      const payload = JSON.stringify(body);
      const sendOnce = async (token: string): Promise<RawHttpResponse> => {
        const headers: Record<string, string> = {};
        headers['Content-Type'] = 'application/json';
        headers['Authorization'] = `Bearer ${token}`;
        return this.requestHttp(`${RANKAI_API_ORIGIN}/v1/app/auth/exchange`, http.RequestMethod.POST, headers, payload);
      };
      let res = await sendOnce(active.accessToken);
      if (res.status === 401) {
        active = await this.refreshSession(context, active, true);
        if (!active) return null;
        res = await sendOnce(active.accessToken);
      }
      if (res.status < 200 || res.status >= 300) return currentRankChordSession(active);
      const parsed = JSON.parse(res.body) as RawExchangePayload;
      const key = typeof parsed.api_key === 'string' ? parsed.api_key.trim() : '';
      if (!key) return currentRankChordSession(active);
      return await updateRankChordSession(context, active, (next: NativeRankChordSession): void => {
        next.rankaiApiKey = key;
        next.rankaiKeyId = typeof parsed.key_id === 'string' ? parsed.key_id.trim() : '';
        if (typeof parsed.app_daily_quota_mode === 'string' && parsed.app_daily_quota_mode.trim()) {
          next.dailyQuotaMode = parsed.app_daily_quota_mode.trim();
        }
      });
    } catch {
      return currentRankChordSession(current);
    }
  }

  async runDailyCheckin(
    context: common.UIAbilityContext,
    current: NativeRankChordSession,
    force: boolean = false
  ): Promise<NativeRankChordCheckinOutcome | null> {
    const active = currentRankChordSession(current);
    const apiKey = active?.rankaiApiKey.trim() ?? '';
    if (!active || !apiKey || this.checkinInFlight.has(current.generation)) {
      return null;
    }
    const cstDate = beijingDateYmd();
    const cacheKey = `checkin_${current.user.id}`;
    const store = await preferences.getPreferences(context, RC_PREFS);
    if (!force) {
      const lastDate = await store.get(cacheKey, '') as string;
      if (lastDate === cstDate) {
        return null;
      }
    }
    if (this.checkinInFlight.has(current.generation) || currentRankChordSession(current)?.rankaiApiKey !== apiKey) return null;
    this.checkinInFlight.add(current.generation);
    try {
      const headers: Record<string, string> = {};
      headers['Content-Type'] = 'application/json';
      headers['Authorization'] = `Bearer ${apiKey}`;
      const body: CheckinBody = { channel: 'app' };
      const res = await this.requestHttp(
        `${RANKAI_API_ORIGIN}/v1/user/checkin`,
        http.RequestMethod.POST,
        headers,
        JSON.stringify(body)
      );
      if (res.status < 200 || res.status >= 300) {
        return null;
      }
      if (!currentRankChordSession(current)) return null;
      const parsed = JSON.parse(res.body) as RawCheckinPayload;
      const mode = typeof parsed.mode === 'string' && parsed.mode.trim() ? parsed.mode.trim() : 'unlimited';
      const granted = parsed.granted === true;
      const alreadyClaimed = parsed.already_claimed === true || parsed.already_checked_in === true;
      if (granted || alreadyClaimed) {
        await store.put(cacheKey, cstDate);
        await store.flush();
      }
      if (!currentRankChordSession(current)) return null;
      const display = isRankAIDailyGrantMode(mode) && granted ? formatCreditsNumeric(parsed.granted_credits) : '';
      return {
        granted: granted,
        alreadyClaimed: alreadyClaimed,
        mode: mode,
        grantedCreditsDisplay: display,
      };
    } catch {
      return null;
    } finally {
      this.checkinInFlight.delete(current.generation);
    }
  }

  async logout(
    context: common.UIAbilityContext,
    session: NativeRankChordSession | null,
    allDevices: boolean = false
  ): Promise<void> {
    const latest = currentRankChordSession(session);
    if (session && !latest) return;
    await clearNativeRankChordSession(context);
    if (!latest) return;

    const managedKey = latest.rankaiApiKey.trim();
    if (managedKey) {
      const revokeHeaders: Record<string, string> = {};
      revokeHeaders['Content-Type'] = 'application/json';
      revokeHeaders['Authorization'] = `Bearer ${managedKey}`;
      void this.requestHttp(
        `${RANKAI_API_ORIGIN}/v1/app/auth/revoke`,
        http.RequestMethod.POST,
        revokeHeaders,
        '{}'
      ).catch(() => {});
    }

    if (latest.refreshToken) {
      const logoutHeaders: Record<string, string> = {};
      logoutHeaders['Content-Type'] = 'application/json';
      if (latest.accessToken) {
        logoutHeaders['Authorization'] = `Bearer ${latest.accessToken}`;
      }
      const body: LogoutBody = {
        refresh_token: latest.refreshToken,
        all_devices: allDevices,
      };
      void this.requestHttp(
        `${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/logout`,
        http.RequestMethod.POST,
        logoutHeaders,
        JSON.stringify(body)
      ).catch(() => {});
    }
  }
}
