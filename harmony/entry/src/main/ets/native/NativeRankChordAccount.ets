import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { http } from '@kit.NetworkKit';
import { rcp } from '@kit.RemoteCommunicationKit';
import { NativeLocale } from './NativeLocation';

export const RANKCHORD_ACCOUNT_ORIGIN: string = 'https://account.rankchord.com';
export const RANKCHORD_CLIENT_ID: string = 'nuwa-app';
export const RANKAI_API_ORIGIN: string = 'https://api.rankai.rankchord.com';
export const RANKAI_CONSOLE_URL: string = 'https://rankai.rankchord.com';

const RC_PREFS: string = 'nuwa_native_rankchord';
const RC_REFRESH_ALIAS: string = 'nuwa_rc_refresh_token';
const RC_ACCESS_ALIAS: string = 'nuwa_rc_access_token';
const RC_RANKAI_KEY_ALIAS: string = 'nuwa_rc_rankai_key';
const ASSET_NOT_FOUND: number = 24000002;
const MAX_SECRET_BYTES: number = 1024;
const encoder = new util.TextEncoder();
const decoder = util.TextDecoder.create('utf-8');

export interface NativeRankChordUser {
  id: string;
  username: string;
  nickname: string;
  avatarUrl: string;
  primaryEmail: string;
}

export interface NativeRankChordSession {
  accessToken: string;
  refreshToken: string;
  accessExpiresAt: number;
  sessionId: string;
  user: NativeRankChordUser;
  rankaiApiKey: string;
  rankaiKeyId: string;
  dailyQuotaMode: string;
}

export interface NativeRankChordOtpSent {
  sent: boolean;
  expiresIn: number;
  cooldownSeconds: number;
}

export interface NativeRankChordMfaChallenge {
  mfaToken: string;
  methods: string[];
  maskedEmail: string;
}

export interface NativeRankChordAuthResult {
  session: NativeRankChordSession;
  isNewUser: boolean;
}

export interface NativeRankChordPasswordResult {
  mfaRequired: boolean;
  session?: NativeRankChordSession;
  challenge?: NativeRankChordMfaChallenge;
}

export interface NativeRankChordCheckinOutcome {
  granted: boolean;
  alreadyClaimed: boolean;
  mode: string;
  grantedCreditsDisplay: string;
}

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

export function isRankAIDailyGrantMode(mode: string | null | undefined): boolean {
  return mode === 'daily_grant' || mode === 'daily_random';
}

export function rankChordDisplayName(user: NativeRankChordUser | null | undefined): string {
  if (!user) return '';
  if (user.nickname.trim()) return user.nickname.trim();
  if (user.username.trim()) return user.username.trim();
  return user.primaryEmail.trim();
}

export function beijingDateYmd(now: number = Date.now()): string {
  const cst = new Date(now + 8 * 3600000);
  const year = cst.getUTCFullYear();
  const month = String(cst.getUTCMonth() + 1).padStart(2, '0');
  const day = String(cst.getUTCDate()).padStart(2, '0');
  return `${year}-${month}-${day}`;
}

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

function cloneSession(source: NativeRankChordSession): NativeRankChordSession {
  const user: NativeRankChordUser = {
    id: source.user.id,
    username: source.user.username,
    nickname: source.user.nickname,
    avatarUrl: source.user.avatarUrl,
    primaryEmail: source.user.primaryEmail,
  };
  return {
    accessToken: source.accessToken,
    refreshToken: source.refreshToken,
    accessExpiresAt: source.accessExpiresAt,
    sessionId: source.sessionId,
    user: user,
    rankaiApiKey: source.rankaiApiKey,
    rankaiKeyId: source.rankaiKeyId,
    dailyQuotaMode: source.dailyQuotaMode,
  };
}

async function readAssetSecret(alias: string): Promise<string> {
  const query: asset.AssetMap = new Map();
  query.set(asset.Tag.ALIAS, encoder.encodeInto(alias));
  query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
  try {
    const records = await asset.query(query);
    const secret = records[0]?.get(asset.Tag.SECRET);
    if (secret instanceof Uint8Array && secret.length > 0) {
      return decoder.decodeToString(secret);
    }
    return '';
  } catch (error) {
    if ((error as BusinessError).code === ASSET_NOT_FOUND) {
      return '';
    }
    return '';
  }
}

async function writeAssetSecret(alias: string, value: string): Promise<void> {
  const aliasBytes = encoder.encodeInto(alias);
  const query: asset.AssetMap = new Map();
  query.set(asset.Tag.ALIAS, aliasBytes);
  if (!value) {
    try {
      await asset.remove(query);
    } catch {
      // Ignore missing record when clearing.
    }
    return;
  }
  const secretBytes = encoder.encodeInto(value);
  if (secretBytes.length > MAX_SECRET_BYTES) {
    // Skip persisting oversized short-lived token; refresh token will regenerate it.
    return;
  }
  const attrs: asset.AssetMap = new Map();
  attrs.set(asset.Tag.SECRET, secretBytes);
  try {
    await asset.update(query, attrs);
  } catch (error) {
    if ((error as BusinessError).code !== ASSET_NOT_FOUND) {
      return;
    }
    attrs.set(asset.Tag.ALIAS, aliasBytes);
    attrs.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
    try {
      await asset.add(attrs);
    } catch {
      // Best-effort secure persistence.
    }
  }
}

let rankChordStorageQueue: Promise<void> = Promise.resolve();

function queueRankChordStorage<T>(operation: () => Promise<T>): Promise<T> {
  const result = rankChordStorageQueue.then<T>(operation);
  rankChordStorageQueue = result.then<void, void>(() => {}, () => {});
  return result;
}

export function loadNativeRankChordSession(
  context: common.UIAbilityContext
): Promise<NativeRankChordSession | null> {
  return queueRankChordStorage<NativeRankChordSession | null>(async (): Promise<NativeRankChordSession | null> => {
    try {
      const store = await preferences.getPreferences(context, RC_PREFS);
      const rawUser = await store.get('user', '') as string;
      if (!rawUser) return null;
      const parsedUser = JSON.parse(rawUser) as NativeRankChordUser;
      if (!parsedUser || typeof parsedUser.id !== 'string' || !parsedUser.id.trim()) {
        return null;
      }
      const refreshToken = await readAssetSecret(RC_REFRESH_ALIAS);
      const accessToken = await readAssetSecret(RC_ACCESS_ALIAS);
      if (!refreshToken && !accessToken) {
        return null;
      }
      const rankaiApiKey = await readAssetSecret(RC_RANKAI_KEY_ALIAS);
      const accessExpiresAt = await store.get('accessExpiresAt', 0) as number;
      const sessionId = await store.get('sessionId', '') as string;
      const rankaiKeyId = await store.get('rankaiKeyId', '') as string;
      const storedMode = (await store.get('dailyQuotaMode', 'unlimited') as string).trim();
      return {
        accessToken: accessToken,
        refreshToken: refreshToken,
        accessExpiresAt: accessExpiresAt,
        sessionId: sessionId,
        user: {
          id: parsedUser.id,
          username: parsedUser.username || '',
          nickname: parsedUser.nickname || '',
          avatarUrl: parsedUser.avatarUrl || '',
          primaryEmail: parsedUser.primaryEmail || '',
        },
        rankaiApiKey: rankaiApiKey,
        rankaiKeyId: rankaiKeyId,
        dailyQuotaMode: storedMode || 'unlimited',
      };
    } catch {
      return null;
    }
  });
}

export function saveNativeRankChordSession(
  context: common.UIAbilityContext,
  session: NativeRankChordSession | null
): Promise<void> {
  return queueRankChordStorage<void>(async (): Promise<void> => {
    const store = await preferences.getPreferences(context, RC_PREFS);
    if (!session) {
      await Promise.allSettled([
        writeAssetSecret(RC_REFRESH_ALIAS, ''),
        writeAssetSecret(RC_ACCESS_ALIAS, ''),
        writeAssetSecret(RC_RANKAI_KEY_ALIAS, ''),
      ]);
      await store.put('user', '');
      await store.put('accessExpiresAt', 0);
      await store.put('sessionId', '');
      await store.put('rankaiKeyId', '');
      await store.put('dailyQuotaMode', 'unlimited');
      await store.flush();
      return;
    }
    await Promise.allSettled([
      writeAssetSecret(RC_REFRESH_ALIAS, session.refreshToken),
      writeAssetSecret(RC_ACCESS_ALIAS, session.accessToken),
      writeAssetSecret(RC_RANKAI_KEY_ALIAS, session.rankaiApiKey),
    ]);
    await store.put('user', JSON.stringify(session.user));
    await store.put('accessExpiresAt', session.accessExpiresAt);
    await store.put('sessionId', session.sessionId);
    await store.put('rankaiKeyId', session.rankaiKeyId);
    await store.put('dailyQuotaMode', session.dailyQuotaMode || 'unlimited');
    await store.flush();
  });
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

export class NativeRankChordController {
  private refreshFlight: Promise<NativeRankChordSession | null> | null = null;
  private exchangeInFlight: boolean = false;
  private lastExchangeAttemptAt: number = 0;
  private lastProfileSyncAt: number = 0;
  private checkinInFlight: boolean = false;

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
      accessToken: accessToken,
      refreshToken: refreshToken,
      accessExpiresAt: Date.now() + Math.max(60, expiresIn) * 1000,
      sessionId: payload.session_id ?? (sameUser ? prev.sessionId : ''),
      user: user,
      rankaiApiKey: sameUser ? prev.rankaiApiKey : '',
      rankaiKeyId: sameUser ? prev.rankaiKeyId : '',
      dailyQuotaMode: sameUser ? prev.dailyQuotaMode : 'unlimited',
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
    const session = this.buildSession(parsed, prev);
    await saveNativeRankChordSession(context, session);
    return { session: session, isNewUser: parsed.is_new_user === true };
  }

  async loginPassword(
    context: common.UIAbilityContext,
    identifier: string,
    password: string,
    prev: NativeRankChordSession | null
  ): Promise<NativeRankChordPasswordResult> {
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
    const session = this.buildSession(parsed, prev);
    await saveNativeRankChordSession(context, session);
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
    const session = this.buildSession(parsed, prev);
    await saveNativeRankChordSession(context, session);
    return session;
  }

  /** 单飞互斥锁（Single-Flight Mutex）：严格遵守 Refresh Token 轮换与重放保护 */
  async refreshSession(
    context: common.UIAbilityContext,
    current: NativeRankChordSession,
    force: boolean = false
  ): Promise<NativeRankChordSession | null> {
    if (!current.refreshToken) {
      return null;
    }
    if (!force && current.accessToken && current.accessExpiresAt - Date.now() > 60000) {
      return current;
    }
    if (this.refreshFlight) {
      return this.refreshFlight;
    }
    const snapshot = cloneSession(current);
    const flight = this.executeRefresh(context, snapshot);
    this.refreshFlight = flight;
    try {
      return await flight;
    } finally {
      if (this.refreshFlight === flight) {
        this.refreshFlight = null;
      }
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
      if (res.status === 401) {
        await saveNativeRankChordSession(context, null);
        return null;
      }
      if (res.status < 200 || res.status >= 300) {
        return snapshot;
      }
      const parsed = JSON.parse(res.body) as RawAuthPayload;
      if (!parsed.access_token || !parsed.refresh_token) {
        return snapshot;
      }
      const next = cloneSession(snapshot);
      next.accessToken = parsed.access_token;
      next.refreshToken = parsed.refresh_token;
      const expiresIn = typeof parsed.expires_in === 'number' && parsed.expires_in > 0 ? parsed.expires_in : 900;
      next.accessExpiresAt = Date.now() + Math.max(60, expiresIn) * 1000;
      if (parsed.session_id) next.sessionId = parsed.session_id;
      if (parsed.user && parsed.user.id) {
        next.user = parseUserPayload(parsed.user);
      }
      await saveNativeRankChordSession(context, next);
      return next;
    } catch {
      return snapshot;
    }
  }

  async fetchMe(
    context: common.UIAbilityContext,
    current: NativeRankChordSession,
    force: boolean = false
  ): Promise<NativeRankChordSession | null> {
    if (!force && Date.now() - this.lastProfileSyncAt < 300000) {
      return current;
    }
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
      if (res.status < 200 || res.status >= 300) {
        return active;
      }
      const parsed = JSON.parse(res.body) as RawMePayload;
      const user = parseUserPayload(parsed.user ?? parsed);
      const next = cloneSession(active);
      next.user = user;
      await saveNativeRankChordSession(context, next);
      return next;
    } catch {
      return active;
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
    const next = cloneSession(active);
    next.user = user;
    await saveNativeRankChordSession(context, next);
    return next;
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
    const next = cloneSession(active);
    next.user = user;
    await saveNativeRankChordSession(context, next);
    return next;
  }

  async exchangeManagedRankAIKey(
    context: common.UIAbilityContext,
    current: NativeRankChordSession,
    force: boolean = false
  ): Promise<NativeRankChordSession | null> {
    if (this.exchangeInFlight) return current;
    if (!force && Date.now() - this.lastExchangeAttemptAt < 60000) return current;
    this.lastExchangeAttemptAt = Date.now();
    this.exchangeInFlight = true;
    try {
      let active = await this.refreshSession(context, current, false);
      if (!active) return null;
      const deviceId = await this.getDeviceId(context);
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
      if (res.status === 404 || res.status === 405 || res.status === 501) {
        return active;
      }
      if (res.status < 200 || res.status >= 300) {
        return active;
      }
      const parsed = JSON.parse(res.body) as RawExchangePayload;
      if (typeof parsed.api_key === 'string' && parsed.api_key.trim()) {
        const next = cloneSession(active);
        next.rankaiApiKey = parsed.api_key.trim();
        next.rankaiKeyId = typeof parsed.key_id === 'string' ? parsed.key_id.trim() : '';
        if (typeof parsed.app_daily_quota_mode === 'string' && parsed.app_daily_quota_mode.trim()) {
          next.dailyQuotaMode = parsed.app_daily_quota_mode.trim();
        }
        await saveNativeRankChordSession(context, next);
        return next;
      }
      return active;
    } catch {
      return current;
    } finally {
      this.exchangeInFlight = false;
    }
  }

  async runDailyCheckin(
    context: common.UIAbilityContext,
    current: NativeRankChordSession,
    force: boolean = false
  ): Promise<NativeRankChordCheckinOutcome | null> {
    const apiKey = current.rankaiApiKey.trim();
    if (!apiKey || !current.user.id || this.checkinInFlight) {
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
    this.checkinInFlight = true;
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
      const parsed = JSON.parse(res.body) as RawCheckinPayload;
      const mode = typeof parsed.mode === 'string' && parsed.mode.trim() ? parsed.mode.trim() : 'unlimited';
      const granted = parsed.granted === true;
      const alreadyClaimed = parsed.already_claimed === true || parsed.already_checked_in === true;
      if (granted || alreadyClaimed) {
        await store.put(cacheKey, cstDate);
        await store.flush();
      }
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
      this.checkinInFlight = false;
    }
  }

  async logout(
    context: common.UIAbilityContext,
    session: NativeRankChordSession | null,
    allDevices: boolean = false
  ): Promise<void> {
    await saveNativeRankChordSession(context, null).catch(() => {});
    if (!session) return;

    const managedKey = session.rankaiApiKey.trim();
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

    if (session.refreshToken) {
      const logoutHeaders: Record<string, string> = {};
      logoutHeaders['Content-Type'] = 'application/json';
      if (session.accessToken) {
        logoutHeaders['Authorization'] = `Bearer ${session.accessToken}`;
      }
      const body: LogoutBody = {
        refresh_token: session.refreshToken,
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
