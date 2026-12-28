/**
 * 模块职责：实现 DeepSeek 开放平台原生 OAuth2 + PKCE（S256）账号授权初始化、本地回环重定向校验、授权码换取令牌（`auth_exchange`）、取消授权与远端登出控制器。
 * 调用链与依赖：
 * - 上游由账号登录流程与 `NativeOAuthLoopbackServer.ets` / 内嵌授权 WebView 调用；
 * - 下游依赖 `@kit.CryptoArchitectureKit`（CSPRNG 随机挑战与 SHA-256 摘要）、`@kit.NetworkKit`（`http` 零重定向直连请求）、`@kit.ArkData`（持久化稳定 `deviceId`）与 `@kit.BasicServicesKit`（设备型号读取）。
 * 核心约束：
 * 1. PKCE 与回调地址白名单：每次登录生成 32 字节随机 `verifier` 与 `state`；`redirectUri` 严格限定为 `http://127.0.0.1:<1024..65535>/oauth/callback`；服务端返回的 `authorize_url` 强校验为 `https://platform.deepseek.com/dsh/authorize*` 且禁止非 443 端口与内嵌凭据。
 * 2. 世代号防重入与取消：所有网络请求携带单调递增的 `generation` 并设置 `maxRedirects: 0`；取消登录时立即销毁在途 HTTP 请求并异步发送 `auth_cancel` 作废授权会话。
 */
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { url, util } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';

const PLATFORM_ORIGIN: string = 'https://platform.deepseek.com';
const CLIENT_VERSION: string = '0.2.2';
const DEVICE_PREFERENCES: string = 'nuwa_native_account';

/** PKCE 登录初始化成功后返回的受信任授权页地址及预期本地回环回调 URI。 */
export interface NativeDeepSeekAuthChallenge {
  authorizeUrl: string;
  redirectUri: string;
}

/** 换取令牌成功后返回的 DeepSeek 账号凭据与脱敏展示标签（昵称/手机/邮箱）。 */
export interface NativeDeepSeekAccount {
  token: string;
  label: string;
  email?: string;
}

/** 授权码换取账号令牌阶段失败时抛出的专用异常类型。 */
export class NativeDeepSeekExchangeError extends Error {
  constructor(message: string) {
    super(message);
  }
}

interface PlatformUserProfile {
  name?: string;
}

interface PlatformUser {
  id_profile?: PlatformUserProfile;
  mobile?: string;
  mobile_number?: string;
  email?: string;
}

interface PlatformBizData {
  authorize_url?: string;
  authorize_id?: string;
  token?: string;
  user?: PlatformUser;
}

interface PlatformData {
  biz_code?: number;
  biz_msg?: string;
  biz_data?: PlatformBizData;
}

interface PlatformEnvelope {
  code?: number;
  data?: PlatformData;
}

interface AuthInitBody {
  code_challenge: string;
  code_challenge_method: string;
  state: string;
  redirect_uri: string;
  locale: string;
  login_source: string;
}

interface AuthExchangeBody {
  code: string;
  code_verifier: string;
  redirect_uri: string;
  device_id: string;
  device_model: string;
  os_version: string;
}

interface AuthCancelBody {
  authorize_id: string;
  code_verifier: string;
}

type AuthMethod = 'auth_init' | 'auth_exchange' | 'auth_cancel';

const toBase64Url = (bytes: Uint8Array): string => {
  const helper = new util.Base64Helper();
  return helper.encodeToStringSync(bytes).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
};

const randomBase64Url = (byteCount: number): string => {
  const random = cryptoFramework.createRandom();
  const bytes = random.generateRandomSync(byteCount);
  return toBase64Url(bytes.data);
};

const sha256Base64Url = async (value: string): Promise<string> => {
  const encoded = new Uint8Array(value.length);
  for (let index = 0; index < value.length; index++) {
    encoded[index] = value.charCodeAt(index) & 0xff;
  }
  const digest = cryptoFramework.createMd('SHA256');
  await digest.update({ data: encoded });
  const result = await digest.digest();
  return toBase64Url(result.data);
};

const extractUserLabel = (user?: PlatformUser): string => {
  if (user?.id_profile?.name && user.id_profile.name.trim()) {
    return user.id_profile.name.trim();
  }
  if (user?.mobile && user.mobile.trim()) {
    return user.mobile.trim();
  }
  if (user?.mobile_number && user.mobile_number.trim()) {
    return user.mobile_number.trim();
  }
  if (user?.email && user.email.trim()) {
    return user.email.trim();
  }
  return 'DeepSeek API 账号';
};

const platformHeaders = (locale: string): Record<string, string> => {
  const offsetSeconds = -new Date().getTimezoneOffset() * 60;
  const headers: Record<string, string> = {};
  headers['User-Agent'] =
    'Mozilla/5.0 (Phone; OpenHarmony 5.0) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36';
  headers['Accept'] = 'application/json, text/plain, */*';
  headers['Origin'] = PLATFORM_ORIGIN;
  headers['Referer'] = `${PLATFORM_ORIGIN}/`;
  headers['x-client-bundle-id'] = '';
  headers['x-client-platform'] = 'web';
  headers['x-client-version'] = CLIENT_VERSION;
  headers['x-client-locale'] = locale.toLowerCase().startsWith('zh') ? 'zh_CN' : 'en_US';
  headers['x-client-timezone-offset'] = String(offsetSeconds);
  headers['Content-Type'] = 'application/json';
  return headers;
};

const readQueryParameter = (target: string, name: string): string => {
  const queryStart = target.indexOf('?');
  if (queryStart < 0) {
    return '';
  }
  const hashStart = target.indexOf('#', queryStart);
  const query = hashStart >= 0 ? target.slice(queryStart + 1, hashStart) : target.slice(queryStart + 1);
  const pairs = query.split('&');
  for (let index = 0; index < pairs.length; index++) {
    const equals = pairs[index].indexOf('=');
    const key = equals >= 0 ? pairs[index].slice(0, equals) : pairs[index];
    if (decodeURIComponent(key) === name) {
      const rawValue = equals >= 0 ? pairs[index].slice(equals + 1) : '';
      return decodeURIComponent(rawValue.replace(/\+/g, ' '));
    }
  }
  return '';
};

/**
 * DeepSeek 原生 PKCE 账号授权状态机与网络传输控制器。
 * 同时供内嵌授权页与系统浏览器回环监听模式复用，统一执行 `authorizeUrl` 域名强校验与 `state` 防 CSRF 比对。
 */
export class NativeDeepSeekAccountController {
  private locale: string = 'zh_CN';
  private verifier: string = '';
  private state: string = '';
  private redirectUri: string = '';
  private authorizeId: string = '';
  private completed: boolean = false;
  private exchanging: boolean = false;
  private generation: number = 0;
  private activeRequest?: http.HttpRequest;
  private context?: common.UIAbilityContext;

  /**
   * 启动新一轮 PKCE 登录挑战：中止旧流程，生成 `verifier`/`state` 并调用平台 `auth_init` 获取授权 URL。
   */
  async startLogin(context: common.UIAbilityContext, locale: string, browserCallback?: string): Promise<NativeDeepSeekAuthChallenge> {
    this.cancel();
    if (browserCallback !== undefined) {
      const address = /^http:\/\/127\.0\.0\.1:(\d{1,5})\/oauth\/callback$/.exec(browserCallback);
      const port = Number(address?.[1] ?? 0);
      if (!address || port < 1024 || port > 65535) throw new Error('授权回调地址无效');
    }
    this.context = context;
    const attempt = ++this.generation;
    this.locale = locale.toLowerCase().startsWith('zh') ? 'zh_CN' : 'en_US';
    this.verifier = randomBase64Url(32);
    this.state = randomBase64Url(32);
    this.completed = false;
    this.exchanging = false;
    const port = 30000 + Math.floor(Math.random() * 25000);
    this.redirectUri = browserCallback ?? `http://127.0.0.1:${port}/oauth/callback`;
    try {
      const challenge = await sha256Base64Url(this.verifier);
      if (attempt !== this.generation) throw new Error('登录已取消');
      const body: AuthInitBody = {
        code_challenge: challenge,
        code_challenge_method: 'S256',
        state: this.state,
        redirect_uri: this.redirectUri,
        locale: this.locale,
        login_source: 'web',
      };
      const result = await this.postPlatform('auth_init', JSON.stringify(body), attempt);
      if (attempt !== this.generation) {
        throw new Error('登录已取消');
      }
      const authorizeUrl = result.authorize_url ?? '';
      this.authorizeId = result.authorize_id ?? '';
      this.assertAuthorizeUrl(authorizeUrl);
      return { authorizeUrl, redirectUri: this.redirectUri };
    } catch (error) {
      if (attempt === this.generation) {
        this.clearFlow();
      }
      throw error instanceof Error ? error : new Error('DeepSeek 登录初始化失败');
    }
  }

  /** 校验目标 URL 是否精确匹配当前登录挑战绑定的本地回环回调协议、主机、端口与路径。 */
  isRedirect(target: string): boolean {
    if (!target || !this.redirectUri) {
      return false;
    }
    try {
      const targetUrl = url.URL.parseURL(target);
      const redirect = url.URL.parseURL(this.redirectUri);
      return targetUrl.protocol === 'http:' && targetUrl.hostname === '127.0.0.1' && !targetUrl.username &&
        !targetUrl.password && !targetUrl.hash && targetUrl.port === redirect.port && targetUrl.pathname === '/oauth/callback';
    } catch {
      return false;
    }
  }

  /** 校验目标回调 URL 的 `state` 参数是否匹配当前挑战，且互斥携带 `code` 或 `error`。 */
  canHandleRedirect(target: string): boolean {
    if (!this.isRedirect(target) || this.exchanging || this.completed || !this.state) return false;
    try {
      if (readQueryParameter(target, 'state') !== this.state) return false;
      return !!readQueryParameter(target, 'code') !== !!readQueryParameter(target, 'error');
    } catch {
      return false;
    }
  }

  /** 判断授权回调 URL 是否携带用户拒绝或平台返回的 `error` 参数。 */
  isDeclinedRedirect(target: string): boolean {
    return !!readQueryParameter(target, 'error');
  }

  /**
   * 消费已校验的回环重定向 URL，读取持久化设备 ID 并调用 `auth_exchange` 换取 DeepSeek 账号令牌。
   */
  async handleRedirect(target: string): Promise<NativeDeepSeekAccount | null> {
    if (!this.isRedirect(target) || this.exchanging || this.completed) {
      return null;
    }
    if (!this.canHandleRedirect(target)) throw new Error('授权回调校验失败');
    if (this.isDeclinedRedirect(target)) throw new Error('DeepSeek 授权已取消');
    const code = readQueryParameter(target, 'code');
    this.exchanging = true;
    const attempt = this.generation;
    const context = this.context;
    if (!context) {
      this.exchanging = false;
      throw new Error('登录上下文不可用');
    }
    try {
      const deviceId = await this.getDeviceId(context);
      if (attempt !== this.generation) return null;
      const body: AuthExchangeBody = {
        code: code,
        code_verifier: this.verifier,
        redirect_uri: this.redirectUri,
        device_id: deviceId,
        device_model: deviceInfo.marketName || 'HarmonyOS',
        os_version: deviceInfo.osFullName || 'HarmonyOS',
      };
      const result = await this.postPlatform('auth_exchange', JSON.stringify(body), attempt);
      if (attempt !== this.generation) {
        return null;
      }
      const token = result.token ?? '';
      if (!token) {
        throw new Error('DeepSeek 未返回账号令牌');
      }
      const account: NativeDeepSeekAccount = {
        token: token, label: extractUserLabel(result.user), email: result.user?.email?.trim() ?? '',
      };
      this.completed = true;
      this.clearFlow();
      return account;
    } catch (error) {
      if (attempt !== this.generation) return null;
      this.exchanging = false;
      throw new NativeDeepSeekExchangeError(error instanceof Error ? error.message : '换取 DeepSeek 账号令牌失败');
    }
  }

  /** 取消当前未完成的登录流程，推进世代号使在途响应失效，并最佳努力通知服务端销毁 `authorize_id`。 */
  cancel(): void {
    this.generation++;
    const request = this.activeRequest;
    this.activeRequest = undefined;
    if (request) {
      try {
        request.destroy();
      } catch {
        // The request may have completed just before cancellation.
      }
    }
    const authorizeId = this.authorizeId;
    const verifier = this.verifier;
    const locale = this.locale;
    this.clearFlow();
    if (authorizeId && verifier) {
      const body: AuthCancelBody = { authorize_id: authorizeId, code_verifier: verifier };
      void this.postPlatform('auth_cancel', JSON.stringify(body), this.generation, false, locale).catch(() => {});
    }
  }

  /** 调用平台远端登出接口吊销给定令牌（忽略网络异常，确保不阻塞本机凭据清理）。 */
  async logout(token: string, locale: string): Promise<void> {
    if (!token) {
      return;
    }
    const request = http.createHttp();
    try {
      const headers = platformHeaders(locale);
      headers['x-dsh-auth-token'] = token;
      await request.request(`${PLATFORM_ORIGIN}/auth-api/v0/users/logout`, {
        method: http.RequestMethod.POST,
        header: headers,
        maxRedirects: 0,
        connectTimeout: 10000,
        readTimeout: 10000,
      });
    } catch {
      // Local logout should not depend on a remote revocation request succeeding.
    } finally {
      request.destroy();
    }
  }

  private async getDeviceId(context: common.UIAbilityContext): Promise<string> {
    const store = await preferences.getPreferences(context, DEVICE_PREFERENCES);
    const stored = await store.get('deviceId', '') as string;
    if (stored) {
      return stored;
    }
    const created = util.generateRandomUUID(true);
    await store.put('deviceId', created);
    await store.flush();
    return created;
  }

  private assertAuthorizeUrl(target: string): void {
    let parsed: url.URL;
    try {
      parsed = url.URL.parseURL(target);
    } catch {
      throw new Error('DeepSeek 返回的授权地址无效');
    }
    if (parsed.protocol !== 'https:' || parsed.hostname !== 'platform.deepseek.com' ||
      (parsed.pathname !== '/dsh/authorize' && !parsed.pathname.startsWith('/dsh/authorize/')) ||
        parsed.username || parsed.password || (!!parsed.port && parsed.port !== '443')) {
      throw new Error('DeepSeek 返回了不受信任的授权地址');
    }
  }

  private async postPlatform(method: AuthMethod, body: string, attempt: number,
    cancellable: boolean = true, locale: string = this.locale): Promise<PlatformBizData> {
    if (attempt !== this.generation) {
      throw new Error('登录已取消');
    }
    const request = http.createHttp();
    if (cancellable) {
      this.activeRequest = request;
    }
    try {
      const response = await request.request(`${PLATFORM_ORIGIN}/auth-api/v0/dsh/${method}`, {
        method: http.RequestMethod.POST,
        header: platformHeaders(locale),
        extraData: body,
        maxRedirects: 0,
        connectTimeout: 15000,
        readTimeout: 15000,
        expectDataType: http.HttpDataType.STRING,
      });
      if (attempt !== this.generation) {
        throw new Error('登录已取消');
      }
      if (response.responseCode === 429) {
        throw new Error('操作过于频繁，请稍后再试 (HTTP 429)');
      }
      if (response.responseCode < 200 || response.responseCode >= 300) {
        throw new Error(`DeepSeek 账号请求失败 (HTTP ${response.responseCode})`);
      }
      const raw = typeof response.result === 'string' ? response.result : JSON.stringify(response.result);
      const envelope = JSON.parse(raw) as PlatformEnvelope;
      if (envelope.code !== 0 || !envelope.data || envelope.data.biz_code !== 0 || !envelope.data.biz_data) {
        throw new Error(envelope.data?.biz_msg || 'DeepSeek 账号请求失败');
      }
      return envelope.data.biz_data;
    } finally {
      if (this.activeRequest === request) {
        this.activeRequest = undefined;
      }
      request.destroy();
    }
  }

  private clearFlow(): void {
    this.verifier = '';
    this.state = '';
    this.redirectUri = '';
    this.authorizeId = '';
    this.exchanging = false;
  }
}
