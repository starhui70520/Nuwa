/**
 * 模块职责：RankChord 统一通行证认证与会话生命周期服务，涵盖邮箱验证码登录/自动注册、密码+2FA（TOTP/邮箱）登录、单飞 Refresh Token 轮换、个人资料与头像压缩上传、RankAI 设备托管 Key 换取/吊销及每日签到赠金。
 * 调用链与依赖：被 `App.tsx`（启动与回前台同步）、引导页、`RankChordAuthForm`、个人资料弹窗及 `rankaiAccount.ts` 调用；依赖 `rankChordSession.ts`（按世代单飞锁）、`nativeBridge.ts`（Android 原生 HTTP 绕过 CORS）、`settings.ts` 与 `balance.ts`。
 * 核心约束：
 * - Android 原生端统一走 `DeepSeekMigration.rankChordRequest` 原生 HTTP 通道，Web / iOS 端走 `fetch(..., { redirect: 'error' })`；
 * - Refresh Token 遵循严格单次轮换防重放协议：`refreshRankChordSession` 结合进程内 `perSessionFlight` 与跨标签页 Web Locks API（`nuwa-rankchord-refresh`）串行化刷新，收到 401 时立即清空本地登录态；
 * - 并发登录受递增 `loginAttempt` 与 `rcGeneration` 双重保护，过期登录响应一律抛 `409` 丢弃；
 * - 头像上传前在前端经 Canvas 居中裁剪至 `<= 512x512` 并优先编码为 WebP/JPEG（硬上限 `2 MiB`），以原始二进制请求体（非 multipart）直传。
 */
import { perSessionFlight } from '../rankChordSession.js'
import { showToast } from '../../components/base/toastState.js'
import { recordAppLog } from '../errorLog.js'
import { DeepSeekMigration, isNativeAndroid, isNativeIos } from '../nativeBridge.js'
import {
  clearRankChordAuth,
  hasPersonalRankAIKey,
  isRankAIDailyGrantMode,
  isRankChordSignedIn,
  isCurrentRankChordSession,
  RANKAI_BASE_URL,
  RANKCHORD_ACCOUNT_ORIGIN,
  RANKCHORD_CLIENT_ID,
  setRankChordAuth,
  setRankChordDailyQuotaMode,
  setRankChordRankAIKey,
  syncStoredRankChordSession,
  updateRankChordTokens,
  updateRankChordUser,
  useSettings,
  type RankChordAccountUser,
} from '../settings.js'
import { refreshBalance } from './balance.js'

/** RankAI 服务端去 `/v1` 后的根源地址（用于 `/v1/app/auth/exchange` 等接口拼接）。 */
export const RANKAI_ORIGIN = RANKAI_BASE_URL.replace(/\/v1\/?$/i, '')
const CHECKIN_CACHE_PREFIX = 'rankai_checkin_'
const PROFILE_SYNC_INTERVAL_MS = 5 * 60_000
const EXCHANGE_RETRY_COOLDOWN_MS = 60_000
const AVATAR_MAX_BYTES = 2 * 1024 * 1024

/** RankChord / RankAI 账号体系接口标准异常，携带 HTTP 状态码与业务错误码 `code`。 */
export class RankChordApiError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    message: string
  ) {
    super(message)
    this.name = 'RankChordApiError'
  }
}

/** 断言传入的会话世代 `generation` 仍与当前全局登录世代一致，否则抛出 `409 account_changed`。 */
export const requireCurrentRankChordSession = (generation: number) => {
  if (!isCurrentRankChordSession(generation)) {
    throw new RankChordApiError(409, 'account_changed', '账号状态已变化，请重试')
  }
}

let loginAttempt = 0

const startLogin = () => {
  const attempt = ++loginAttempt
  const { rcGeneration } = useSettings.getState()
  return () => {
    requireCurrentRankChordSession(rcGeneration)
    if (attempt !== loginAttempt) {
      throw new RankChordApiError(409, 'login_superseded', '请使用最新的登录请求')
    }
  }
}

/** 发送邮箱验证码接口的返回结构（含有效期与重发冷却秒数）。 */
export type SendEmailOtpResult = {
  sent: boolean
  expiresIn: number
  cooldownSeconds: number
}

/** 密码登录结果：无需 2FA 时直接返回用户信息，开启 2FA 时返回 `mfaToken` 与可用验证方式。 */
export type PasswordLoginResult =
  | {
      mfaRequired: false
      user: RankChordAccountUser
    }
  | {
      mfaRequired: true
      mfaToken: string
      methods: Array<'totp' | 'email'>
      maskedEmail: string
    }

/** RankAI 每日签到接口结果结构。 */
export type RankAIDailyCheckinResult = {
  granted: boolean
  alreadyClaimed: boolean
  mode: string
  grantDate: string
  grantedCredits: string
  expiresAt: string | null
}

/** 跨端（Android 原生桥接 / Web Fetch）统一底层 HTTP 响应封装。 */
export type RawHttpResult = {
  status: number
  body: string
  bodyBase64?: string
  contentType: string
}

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === 'object' && value !== null

/** 分块将 `Uint8Array` 编码为标准 Base64 字符串（每块 32KB，避免超大数组展开爆调用栈）。 */
export const bytesToBase64 = (bytes: Uint8Array): string => {
  let binary = ''
  const chunk = 0x8000
  for (let i = 0; i < bytes.length; i += chunk) {
    const slice = bytes.subarray(i, Math.min(i + chunk, bytes.length))
    binary += String.fromCharCode(...slice)
  }
  return btoa(binary)
}

/** 跨端底层 HTTP 请求执行器：Android 端委托原生插件发起请求以规避 WebView CORS 限制，其余平台使用 `fetch`。 */
export const rcRawRequest = async (
  url: string,
  options: {
    method?: string
    headers?: Record<string, string>
    body?: string
    binaryBody?: Uint8Array
    responseBase64?: boolean
  } = {}
): Promise<RawHttpResult> => {
  const method = (options.method ?? 'GET').toUpperCase()
  const headers: Record<string, string> = {
    Accept: options.responseBase64 ? 'application/pdf, */*' : 'application/json',
    ...(options.headers ?? {}),
  }

  if (isNativeAndroid()) {
    try {
      return await DeepSeekMigration.rankChordRequest({
        url,
        method,
        headers,
        ...(options.responseBase64 ? { responseBase64: true } : {}),
        ...(options.binaryBody
          ? { bodyBase64: bytesToBase64(options.binaryBody) }
          : options.body !== undefined
            ? { body: options.body }
            : {}),
      })
    } catch (error) {
      const msg = error instanceof Error ? error.message : String(error)
      recordAppLog('error', 'rankchord.native_http', `${method} ${url}`, msg)
      throw new RankChordApiError(0, 'network_error', msg)
    }
  }

  try {
    let fetchBody: BodyInit | undefined
    if (options.binaryBody) {
      const copy = new Uint8Array(options.binaryBody.byteLength)
      copy.set(options.binaryBody)
      fetchBody = copy.buffer
    } else if (options.body !== undefined) {
      fetchBody = options.body
    }
    const response = await fetch(url, {
      method,
      headers,
      body: fetchBody,
      redirect: 'error',
    })
    const contentType = response.headers.get('Content-Type') ?? ''
    if (options.responseBase64 && response.ok) {
      const bytes = new Uint8Array(await response.arrayBuffer())
      return {
        status: response.status,
        body: '',
        bodyBase64: bytesToBase64(bytes),
        contentType,
      }
    }
    const text = await response.text().catch(() => '')
    return {
      status: response.status,
      body: text,
      contentType,
    }
  } catch (error) {
    const msg = error instanceof Error ? error.message : String(error)
    recordAppLog('error', 'rankchord.fetch', `${method} ${url}`, msg)
    throw new RankChordApiError(0, 'network_error', msg)
  }
}

/** 解析 `RawHttpResult` JSON 响应体；非 2xx 状态码提取服务端 `error.code/message` 并抛出 `RankChordApiError`。 */
export const parseJsonOrThrow = <T>(raw: RawHttpResult): T => {
  let parsed: unknown = null
  if (raw.body.trim()) {
    try {
      parsed = JSON.parse(raw.body) as unknown
    } catch {
      parsed = null
    }
  }
  if (raw.status < 200 || raw.status >= 300) {
    let code = `http_${raw.status}`
    let message = raw.body.trim() || `HTTP ${raw.status}`
    if (isRecord(parsed) && isRecord(parsed.error)) {
      if (typeof parsed.error.code === 'string' && parsed.error.code.trim()) {
        code = parsed.error.code.trim()
      }
      if (typeof parsed.error.message === 'string' && parsed.error.message.trim()) {
        message = parsed.error.message.trim()
      }
    }
    throw new RankChordApiError(raw.status, code, message)
  }
  return parsed as T
}

const parseAccountUser = (raw: unknown): RankChordAccountUser => {
  if (!isRecord(raw) || typeof raw.id !== 'string' || !raw.id.trim()) {
    throw new RankChordApiError(500, 'invalid_response', 'Missing user payload')
  }
  return {
    id: raw.id,
    username: typeof raw.username === 'string' ? raw.username : '',
    can_change_username:
      typeof raw.can_change_username === 'boolean' ? raw.can_change_username : undefined,
    nickname: typeof raw.nickname === 'string' ? raw.nickname : '',
    avatar_url: typeof raw.avatar_url === 'string' && raw.avatar_url.trim() ? raw.avatar_url : null,
    primary_email: typeof raw.primary_email === 'string' ? raw.primary_email : '',
    gender: typeof raw.gender === 'string' ? raw.gender : null,
    gender_custom: typeof raw.gender_custom === 'string' ? raw.gender_custom : null,
    birthday: typeof raw.birthday === 'string' ? raw.birthday : null,
    has_password: typeof raw.has_password === 'boolean' ? raw.has_password : undefined,
    mfa_enabled: typeof raw.mfa_enabled === 'boolean' ? raw.mfa_enabled : undefined,
    mfa_email_enabled:
      typeof raw.mfa_email_enabled === 'boolean' ? raw.mfa_email_enabled : undefined,
    totp_enabled: typeof raw.totp_enabled === 'boolean' ? raw.totp_enabled : undefined,
    status: typeof raw.status === 'string' ? raw.status : undefined,
    created_at: typeof raw.created_at === 'string' ? raw.created_at : undefined,
  }
}

let cachedDeviceMeta: { deviceName: string; platform: string } | null = null

const getDeviceMeta = async (): Promise<{ deviceName: string; platform: string }> => {
  if (cachedDeviceMeta) {
    return cachedDeviceMeta
  }
  if (isNativeAndroid()) {
    try {
      const info = await DeepSeekMigration.getDeviceDisplayName()
      if (info?.deviceName?.trim()) {
        cachedDeviceMeta = {
          deviceName: info.deviceName.trim(),
          platform: info.platform?.trim() || 'android',
        }
        return cachedDeviceMeta
      }
    } catch {
      // 忽略低版本壳未实现
    }
    cachedDeviceMeta = { deviceName: 'Android', platform: 'android' }
    return cachedDeviceMeta
  }
  if (isNativeIos()) {
    cachedDeviceMeta = { deviceName: 'iPhone', platform: 'ios' }
    return cachedDeviceMeta
  }
  const ua = typeof navigator !== 'undefined' ? navigator.userAgent : ''
  const deviceName = /Windows/i.test(ua)
    ? 'Windows Browser'
    : /Macintosh|Mac OS X/i.test(ua)
      ? 'macOS Browser'
      : /Android/i.test(ua)
        ? 'Android Browser'
        : /iPhone|iPad/i.test(ua)
          ? 'iOS Browser'
          : 'Web Browser'
  cachedDeviceMeta = { deviceName, platform: 'web' }
  return cachedDeviceMeta
}

type AuthTokenPayload = {
  access_token?: string
  refresh_token?: string
  expires_in?: number
  session_id?: string
  is_new_user?: boolean
  user?: unknown
}

const applyAuthPayload = (
  payload: AuthTokenPayload,
  activate: boolean
): { user: RankChordAccountUser; isNewUser: boolean } => {
  if (
    typeof payload.access_token !== 'string' ||
    !payload.access_token ||
    typeof payload.refresh_token !== 'string' ||
    !payload.refresh_token
  ) {
    throw new RankChordApiError(500, 'invalid_response', 'Missing access/refresh tokens')
  }
  const user = parseAccountUser(payload.user)
  setRankChordAuth({
    accessToken: payload.access_token,
    refreshToken: payload.refresh_token,
    expiresIn: typeof payload.expires_in === 'number' ? payload.expires_in : 900,
    sessionId: typeof payload.session_id === 'string' ? payload.session_id : null,
    user,
    activate,
  })
  return { user, isNewUser: Boolean(payload.is_new_user) }
}

const postLoginBootstrap = async (): Promise<void> => {
  const { rcGeneration } = useSettings.getState()
  await exchangeRankAIManagedKey({ silent: true })
  if (!isCurrentRankChordSession(rcGeneration)) {return}
  await runRankAIDailyCheckin({ silent: false })
  if (isCurrentRankChordSession(rcGeneration)) {void refreshBalance({ force: true })}
}

/** 发送 6 位邮箱登录/注册验证码 */
export const sendRankChordEmailOtp = async (email: string): Promise<SendEmailOtpResult> => {
  const raw = await rcRawRequest(`${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/email/send-code`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ email: email.trim(), purpose: 'login' }),
  })
  const data = parseJsonOrThrow<{
    sent?: boolean
    expires_in?: number
    cooldown_seconds?: number
  }>(raw)
  return {
    sent: Boolean(data?.sent ?? true),
    expiresIn: typeof data?.expires_in === 'number' ? data.expires_in : 300,
    cooldownSeconds: typeof data?.cooldown_seconds === 'number' ? data.cooldown_seconds : 60,
  }
}

/** 校验邮箱验证码并完成登录/自动注册 */
export const verifyRankChordEmailOtp = async (
  email: string,
  code: string,
  options?: { activate?: boolean }
): Promise<{ user: RankChordAccountUser; isNewUser: boolean }> => {
  const requireLogin = startLogin()
  const meta = await getDeviceMeta()
  const raw = await rcRawRequest(`${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/email/verify`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      email: email.trim(),
      code: code.trim(),
      client_id: RANKCHORD_CLIENT_ID,
      device_name: meta.deviceName,
      platform: meta.platform,
    }),
  })
  requireLogin()
  const data = parseJsonOrThrow<AuthTokenPayload>(raw)
  const result = applyAuthPayload(data, options?.activate !== false)
  void postLoginBootstrap()
  return result
}

/** 密码登录（邮箱或用户名，自动识别是否需要 2FA） */
export const loginRankChordPassword = async (
  identifier: string,
  password: string,
  options?: { activate?: boolean }
): Promise<PasswordLoginResult> => {
  const requireLogin = startLogin()
  const meta = await getDeviceMeta()
  const raw = await rcRawRequest(`${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/password/login`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      identifier: identifier.trim(),
      password,
      client_id: RANKCHORD_CLIENT_ID,
      device_name: meta.deviceName,
      platform: meta.platform,
    }),
  })
  requireLogin()
  const data = parseJsonOrThrow<
    AuthTokenPayload & {
      mfa_required?: boolean
      mfa_token?: string
      methods?: string[]
      masked_email?: string
    }
  >(raw)

  if (data?.mfa_required) {
    const methods = Array.isArray(data.methods)
      ? data.methods.filter((m): m is 'totp' | 'email' => m === 'totp' || m === 'email')
      : (['totp', 'email'] as Array<'totp' | 'email'>)
    return {
      mfaRequired: true,
      mfaToken: typeof data.mfa_token === 'string' ? data.mfa_token : '',
      methods: methods.length > 0 ? methods : ['totp'],
      maskedEmail: typeof data.masked_email === 'string' ? data.masked_email : '',
    }
  }

  const { user } = applyAuthPayload(data, options?.activate !== false)
  void postLoginBootstrap()
  return { mfaRequired: false, user }
}

/** 发送两步验证邮箱验证码 */
export const sendRankChordMfaEmailOtp = async (
  mfaToken: string
): Promise<{ sent: boolean; cooldownSeconds: number }> => {
  const raw = await rcRawRequest(`${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/mfa/send-email-code`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ mfa_token: mfaToken }),
  })
  const data = parseJsonOrThrow<{ sent?: boolean; cooldown_seconds?: number }>(raw)
  return {
    sent: Boolean(data?.sent ?? true),
    cooldownSeconds: typeof data?.cooldown_seconds === 'number' ? data.cooldown_seconds : 60,
  }
}

/** 完成两步验证并换取登录令牌 */
export const verifyRankChordMfa = async (
  mfaToken: string,
  method: 'totp' | 'email',
  code: string,
  options?: { activate?: boolean }
): Promise<{ user: RankChordAccountUser }> => {
  const requireLogin = startLogin()
  const raw = await rcRawRequest(`${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/mfa/verify`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      mfa_token: mfaToken,
      method,
      code: code.trim(),
    }),
  })
  requireLogin()
  const data = parseJsonOrThrow<AuthTokenPayload>(raw)
  const { user } = applyAuthPayload(data, options?.activate !== false)
  void postLoginBootstrap()
  return { user }
}

/** 单飞互斥锁（Single-Flight Mutex）：严格遵守 Refresh Token 轮换与防重放要求 */
const refreshFlight = perSessionFlight<string | null>()

/**
 * 刷新或复用有效的 RankChord Access Token（距过期 >60s 且非强制时直接返回内存缓存，否则走跨标签单飞锁轮换 Refresh Token）。
 */
export const refreshRankChordSession = async (force = false): Promise<string | null> => {
  // 进入刷新前先采纳兄弟标签页已写入的较新快照；若是同账号例行轮换，会把全新 Access Token 同步进内存。
  syncStoredRankChordSession()
  const state = useSettings.getState()
  if (!state.rcRefreshToken || !isCurrentRankChordSession(state.rcGeneration)) {
    return null
  }
  if (!force && state.rcAccessToken && state.rcAccessExpiresAt - Date.now() > 60_000) {
    return state.rcAccessToken
  }
  const { rcGeneration, rcRefreshToken: refreshToken } = state
  const isCurrent = () => isCurrentRankChordSession(rcGeneration) &&
    useSettings.getState().rcRefreshToken === refreshToken
  const refresh = async () => {
    // 跨标签锁排队期间前序标签页可能已完成轮换：先同步快照，若已换成同账号新鲜 Access Token 则直接复用，绝不再拿已作废的 Refresh Token 重放。
    syncStoredRankChordSession()
    const latest = useSettings.getState()
    if (!isCurrentRankChordSession(rcGeneration) || latest.rcLoginId !== state.rcLoginId) {
      return null
    }
    if (latest.rcRefreshToken !== refreshToken) {
      return latest.rcAccessToken && latest.rcAccessExpiresAt - Date.now() > 60_000
        ? latest.rcAccessToken
        : null
    }
    if (!isCurrent()) {return null}
    try {
      const raw = await rcRawRequest(`${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/refresh`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ refresh_token: refreshToken }),
      })
      if (!isCurrent()) {return null}
      const data = parseJsonOrThrow<AuthTokenPayload>(raw)
      if (!data.access_token || !data.refresh_token) {
        return null
      }
      const parsedUser = isRecord(data.user) && typeof data.user.id === 'string'
        ? parseAccountUser(data.user)
        : null
      // 原子持久化新的 Access + Refresh Token，再放行等待方
      updateRankChordTokens({
        accessToken: data.access_token,
        refreshToken: data.refresh_token,
        expiresIn: typeof data.expires_in === 'number' ? data.expires_in : 900,
        sessionId: typeof data.session_id === 'string' ? data.session_id : null,
        user: parsedUser,
      })
      return data.access_token
    } catch (error) {
      if (!isCurrent()) {return null}
      if (error instanceof RankChordApiError && error.status === 401) {
        recordAppLog('warn', 'rankchord.refresh', 'Session invalidated')
        clearRankChordAuth()
        return null
      }
      recordAppLog('error', 'rankchord.refresh', 'Refresh token request failed')
      return null
    }
  }
  return refreshFlight(rcGeneration, () =>
    typeof navigator !== 'undefined' && navigator.locks
      ? navigator.locks.request('nuwa-rankchord-refresh', refresh)
      : refresh()
  )
}

/** 携带 RankChord Access Token 的鉴权请求，遇 401 自动通过单飞锁刷新并重试一次 */
const rankChordAuthRequest = async <T>(
  path: string,
  options: {
    method?: string
    headers?: Record<string, string>
    body?: string
    binaryBody?: Uint8Array
  } = {}
): Promise<T> => {
  const { rcGeneration } = useSettings.getState()
  let token = await refreshRankChordSession(false)
  requireCurrentRankChordSession(rcGeneration)
  if (!token) {
    throw new RankChordApiError(401, 'unauthorized', '请重新登录 RankChord 账号')
  }
  const url = `${RANKCHORD_ACCOUNT_ORIGIN}${path}`
  const execute = (accessToken: string) =>
    rcRawRequest(url, {
      ...options,
      headers: {
        ...(options.headers ?? {}),
        Authorization: `Bearer ${accessToken}`,
      },
    })

  let raw = await execute(token)
  requireCurrentRankChordSession(rcGeneration)
  if (raw.status === 401) {
    token = await refreshRankChordSession(token === useSettings.getState().rcAccessToken)
    requireCurrentRankChordSession(rcGeneration)
    if (!token) {
      throw new RankChordApiError(401, 'invalid_refresh_token', '登录态已过期，请重新登录')
    }
    raw = await execute(token)
    requireCurrentRankChordSession(rcGeneration)
  }
  return parseJsonOrThrow<T>(raw)
}

/** 拉取最新 RankChord 账号资料并更新本地缓存 */
export const fetchRankChordMe = async (): Promise<RankChordAccountUser | null> => {
  const { rcGeneration } = useSettings.getState()
  if (!isRankChordSignedIn()) {
    return null
  }
  const data = await rankChordAuthRequest<{ user?: unknown; session_id?: string }>(
    '/api/v1/account/me',
    { method: 'GET' }
  )
  const user = parseAccountUser(data?.user ?? data)
  requireCurrentRankChordSession(rcGeneration)
  updateRankChordUser(user)
  return user
}

/** 更新 RankChord 账号资料（如昵称、清空头像） */
export const updateRankChordProfile = async (patch: {
  nickname?: string
  avatar_url?: string
  gender?: string
  gender_custom?: string
  birthday?: string
}): Promise<RankChordAccountUser> => {
  const { rcGeneration } = useSettings.getState()
  const data = await rankChordAuthRequest<unknown>('/api/v1/account/profile', {
    method: 'PATCH',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(patch),
  })
  const user = parseAccountUser(isRecord(data) && 'user' in data ? data.user : data)
  requireCurrentRankChordSession(rcGeneration)
  updateRankChordUser(user)
  return user
}

const compressAvatarToBinary = async (
  file: Blob
): Promise<{ bytes: Uint8Array; contentType: string }> => {
  const allowedTypes = new Set(['image/webp', 'image/png', 'image/jpeg'])
  if (typeof document !== 'undefined' && typeof Image !== 'undefined') {
    try {
      const objectUrl = URL.createObjectURL(file)
      try {
        const img = await new Promise<HTMLImageElement>((resolve, reject) => {
          const el = new Image()
          el.onload = () => resolve(el)
          el.onerror = () => reject(new Error('Image load failed'))
          el.src = objectUrl
        })
        const size = Math.min(512, Math.max(img.naturalWidth, img.naturalHeight, 1))
        const canvas = document.createElement('canvas')
        canvas.width = size
        canvas.height = size
        const ctx = canvas.getContext('2d')
        if (ctx) {
          const minSide = Math.min(img.naturalWidth, img.naturalHeight)
          const sx = Math.floor((img.naturalWidth - minSide) / 2)
          const sy = Math.floor((img.naturalHeight - minSide) / 2)
          ctx.drawImage(img, sx, sy, minSide, minSide, 0, 0, size, size)
          const blob = await new Promise<Blob | null>((resolve) => {
            canvas.toBlob(
              (result) => {
                if (result && result.size <= AVATAR_MAX_BYTES) {
                  resolve(result)
                  return
                }
                canvas.toBlob((jpeg) => resolve(jpeg), 'image/jpeg', 0.85)
              },
              'image/webp',
              0.86
            )
          })
          if (blob && blob.size > 0 && blob.size <= AVATAR_MAX_BYTES) {
            const ct = allowedTypes.has(blob.type) ? blob.type : 'image/jpeg'
            return { bytes: new Uint8Array(await blob.arrayBuffer()), contentType: ct }
          }
        }
      } finally {
        URL.revokeObjectURL(objectUrl)
      }
    } catch {
      // 压缩失败则回退原图上传
    }
  }
  const rawBytes = new Uint8Array(await file.arrayBuffer())
  if (rawBytes.byteLength > AVATAR_MAX_BYTES) {
    throw new RankChordApiError(413, 'avatar_too_large', '头像图片不能超过 2 MB')
  }
  const contentType = allowedTypes.has(file.type) ? file.type : 'image/jpeg'
  return { bytes: rawBytes, contentType }
}

/** 上传新头像（RankChord Account 接受原始图片二进制 Body，非 multipart） */
export const uploadRankChordAvatar = async (file: File | Blob): Promise<RankChordAccountUser> => {
  const { rcGeneration } = useSettings.getState()
  const { bytes, contentType } = await compressAvatarToBinary(file)
  requireCurrentRankChordSession(rcGeneration)
  const data = await rankChordAuthRequest<unknown>('/api/v1/account/avatar', {
    method: 'POST',
    headers: { 'Content-Type': contentType },
    binaryBody: bytes,
  })
  const user = parseAccountUser(isRecord(data) && 'user' in data ? data.user : data)
  requireCurrentRankChordSession(rcGeneration)
  updateRankChordUser(user)
  return user
}

const exchangeFlight = perSessionFlight<boolean>()
let lastExchangeGeneration = -1
let lastExchangeAttemptAt = 0

/**
 * 向 RankAI 后端换取当前设备专属托管 API Key（managed_by_app = "Nuwa"）。
 * 交换失败时保持未就绪状态，不使用压缩通道。
 */
export const exchangeRankAIManagedKey = async (options?: {
  force?: boolean
  silent?: boolean
}): Promise<boolean> => {
  if (!isRankChordSignedIn()) {
    return false
  }
  const { rcGeneration } = useSettings.getState()
  return exchangeFlight(rcGeneration, async () => {
    if (!isCurrentRankChordSession(rcGeneration)) {return false}
    if (!options?.force && lastExchangeGeneration === rcGeneration &&
      Date.now() - lastExchangeAttemptAt < EXCHANGE_RETRY_COOLDOWN_MS) {
      return hasPersonalRankAIKey()
    }
    lastExchangeGeneration = rcGeneration
    lastExchangeAttemptAt = Date.now()
    try {
      let token = await refreshRankChordSession(false)
      if (!token || !isCurrentRankChordSession(rcGeneration)) {
        return false
      }
      const meta = await getDeviceMeta()
      if (!isCurrentRankChordSession(rcGeneration)) {return false}
      const deviceId = useSettings.getState().rcDeviceId
      const payload = JSON.stringify({
        app_name: 'Nuwa',
        client_id: RANKCHORD_CLIENT_ID,
        device_id: deviceId,
        device_model: meta.deviceName,
        platform: meta.platform,
      })

      const requestOnce = (accessToken: string) =>
        rcRawRequest(`${RANKAI_ORIGIN}/v1/app/auth/exchange`, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            Authorization: `Bearer ${accessToken}`,
          },
          body: payload,
        })

      let raw = await requestOnce(token)
      if (!isCurrentRankChordSession(rcGeneration)) {return false}
      if (raw.status === 401) {
        token = await refreshRankChordSession(token === useSettings.getState().rcAccessToken)
        if (!token || !isCurrentRankChordSession(rcGeneration)) {
          return false
        }
        raw = await requestOnce(token)
        if (!isCurrentRankChordSession(rcGeneration)) {return false}
      }

      if (raw.status === 404 || raw.status === 405 || raw.status === 501) {
        return false
      }

      const data = parseJsonOrThrow<{
        api_key?: string
        key_id?: string
        app_daily_quota_mode?: string
      }>(raw)
      if (typeof data?.api_key === 'string' && data.api_key.trim()) {
        setRankChordRankAIKey(
          data.api_key.trim(),
          typeof data.key_id === 'string' ? data.key_id : null,
          typeof data.app_daily_quota_mode === 'string' ? data.app_daily_quota_mode : null
        )
        return true
      }
      return false
    } catch {
      if (!options?.silent && isCurrentRankChordSession(rcGeneration)) {
        recordAppLog('warn', 'rankai.exchange', 'Managed key exchange failed')
      }
      return false
    }
  })
}

/** 退出登录时尽力吊销当前设备的 RankAI 托管 API Key */
export const revokeRankAIManagedKey = async (apiKey: string | null): Promise<void> => {
  const clean = apiKey?.trim()
  if (!clean) {
    return
  }
  try {
    await rcRawRequest(`${RANKAI_ORIGIN}/v1/app/auth/revoke`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${clean}`,
      },
      body: '{}',
    })
  } catch {
    // 尽力吊销，不阻塞退出
  }
}

/** 北京时间（UTC+8）自然日 YYYY-MM-DD */
export const getBeijingDateYmd = (now = Date.now()): string => {
  const cst = new Date(now + 8 * 3600_000)
  const y = cst.getUTCFullYear()
  const m = String(cst.getUTCMonth() + 1).padStart(2, '0')
  const d = String(cst.getUTCDate()).padStart(2, '0')
  return `${y}-${m}-${d}`
}

const formatCreditsDisplay = (raw: string | number | undefined): string => {
  const num = typeof raw === 'number' ? raw : Number(String(raw ?? '').trim())
  if (!Number.isFinite(num) || num <= 0) {
    return ''
  }
  return num < 0.01 ? num.toFixed(4).replace(/0+$/, '').replace(/\.$/, '') : num.toFixed(2)
}

let checkinGeneration: number | undefined

/**
 * 每日首次打开签到与随机赠金（POST /v1/user/checkin）。
 * - 仅在已换取到个人托管 Key 时执行；
 * - 同步服务端 `mode`（app_daily_quota_mode）；
 * - 仅当服务端明确处于 `daily_random` 模式且实际发放赠金时弹出提示并刷新余额，限时免费期完全隐藏。
 */
export const runRankAIDailyCheckin = async (options?: {
  force?: boolean
  silent?: boolean
}): Promise<RankAIDailyCheckinResult | null> => {
  const state = useSettings.getState()
  if (!hasPersonalRankAIKey(state) || !state.rcUser?.id || checkinGeneration === state.rcGeneration) {
    return null
  }
  const userId = state.rcUser.id
  const apiKey = state.rcRankaiApiKey?.trim() ?? ''
  if (!apiKey) {
    return null
  }
  const cstDate = getBeijingDateYmd()
  const cacheKey = `${CHECKIN_CACHE_PREFIX}${userId}`

  if (!options?.force) {
    try {
      if (localStorage.getItem(cacheKey) === cstDate) {
        return null
      }
    } catch {
      // 忽略存储读取异常
    }
  }

  if (!isCurrentRankChordSession(state.rcGeneration)) {
    return null
  }
  checkinGeneration = state.rcGeneration
  try {
    const requestCheckin = (managedKey: string) =>
      rcRawRequest(`${RANKAI_ORIGIN}/v1/user/checkin`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${managedKey}`,
        },
        body: JSON.stringify({ channel: 'app' }),
      })

    let activeKey = apiKey
    let raw = await requestCheckin(activeKey)
    if (!isCurrentRankChordSession(state.rcGeneration)) {
      return null
    }
    if (raw.status === 401) {
      const refreshed = await exchangeRankAIManagedKey({ force: true, silent: true })
      const nextKey = useSettings.getState().rcRankaiApiKey?.trim() ?? ''
      if (!refreshed || !nextKey || !isCurrentRankChordSession(state.rcGeneration)) {
        return null
      }
      activeKey = nextKey
      raw = await requestCheckin(activeKey)
    }
    if (
      !isCurrentRankChordSession(state.rcGeneration) ||
      (useSettings.getState().rcRankaiApiKey?.trim() ?? '') !== activeKey
    ) {
      return null
    }
    if (raw.status < 200 || raw.status >= 300) {
      return null
    }
    const data = parseJsonOrThrow<{
      granted?: boolean
      already_claimed?: boolean
      already_checked_in?: boolean
      mode?: string
      grant_date?: string
      granted_credits?: string | number
      expires_at?: string | null
    }>(raw)

    const mode = typeof data?.mode === 'string' && data.mode.trim() ? data.mode.trim() : 'unlimited'
    setRankChordDailyQuotaMode(mode)

    const granted = Boolean(data?.granted)
    const alreadyClaimed = Boolean(data?.already_claimed ?? data?.already_checked_in)
    const grantedCredits =
      typeof data?.granted_credits === 'number'
        ? String(data.granted_credits)
        : typeof data?.granted_credits === 'string'
          ? data.granted_credits
          : '0'

    if (granted || alreadyClaimed) {
      try {
        localStorage.setItem(cacheKey, cstDate)
      } catch {
        // 忽略存储写入异常
      }
    }

    if (isRankAIDailyGrantMode(mode) && granted) {
      const display = formatCreditsDisplay(grantedCredits)
      void refreshBalance({ force: true })
      if (display && !options?.silent) {
        showToast({ key: 'rankaiCheckinGrantedToast', params: { amount: display } })
      }
    }

    return {
      granted,
      alreadyClaimed,
      mode,
      grantDate: typeof data?.grant_date === 'string' ? data.grant_date : cstDate,
      grantedCredits,
      expiresAt: typeof data?.expires_at === 'string' ? data.expires_at : null,
    }
  } catch {
    // 签到失败静默忽略，不阻塞首页渲染
    return null
  } finally {
    if (checkinGeneration === state.rcGeneration) {checkinGeneration = undefined}
  }
}

let lastProfileSyncAt = 0
let lastProfileGeneration = -1

/** App 启动 / 从后台切回前台时的静默同步：懒补换托管 Key + 每日签到 + 定期同步资料 */
export const syncRankChordOnActive = async (): Promise<void> => {
  const state = useSettings.getState()
  if (!isRankChordSignedIn(state)) {
    return
  }
  if (!state.rcRankaiApiKey) {
    await exchangeRankAIManagedKey({ silent: true })
  }
  if (!isCurrentRankChordSession(state.rcGeneration)) {return}
  if (hasPersonalRankAIKey()) {
    await runRankAIDailyCheckin({ silent: false })
  }
  if (!isCurrentRankChordSession(state.rcGeneration)) {return}
  if (lastProfileGeneration !== state.rcGeneration || Date.now() - lastProfileSyncAt >= PROFILE_SYNC_INTERVAL_MS) {
    lastProfileGeneration = state.rcGeneration
    lastProfileSyncAt = Date.now()
    void fetchRankChordMe().catch(() => {})
  }
}

/** 退出 RankChord 账号：先清空本地态确保 UI 立刻响应，同时尽力吊销托管 Key 与远端会话 */
export const logoutRankChordAccount = async (options?: {
  allDevices?: boolean
}): Promise<void> => {
  const state = useSettings.getState()
  const accessToken = state.rcAccessToken
  const refreshToken = state.rcRefreshToken
  const managedKey = state.rcRankaiApiKey
  clearRankChordAuth()

  await Promise.allSettled([
    revokeRankAIManagedKey(managedKey),
    refreshToken
      ? rcRawRequest(`${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/logout`, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            ...(accessToken ? { Authorization: `Bearer ${accessToken}` } : {}),
          },
          body: JSON.stringify({
            refresh_token: refreshToken,
            all_devices: Boolean(options?.allDevices),
          }),
        })
      : Promise.resolve(),
  ])
}
