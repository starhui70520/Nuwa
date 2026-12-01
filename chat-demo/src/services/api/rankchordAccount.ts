import { showToast } from '../../components/base/toastState.js'
import { recordAppLog } from '../errorLog.js'
import { DeepSeekMigration, isNativeAndroid, isNativeIos } from '../nativeBridge.js'
import {
  clearRankChordAuth,
  hasPersonalRankAIKey,
  isRankAIDailyGrantMode,
  isRankChordSignedIn,
  RANKAI_BASE_URL,
  RANKCHORD_ACCOUNT_ORIGIN,
  RANKCHORD_CLIENT_ID,
  setRankChordAuth,
  setRankChordDailyQuotaMode,
  setRankChordRankAIKey,
  updateRankChordTokens,
  updateRankChordUser,
  useSettings,
  type RankChordAccountUser,
} from '../settings.js'
import { refreshBalance } from './balance.js'

export const RANKAI_ORIGIN = RANKAI_BASE_URL.replace(/\/v1\/?$/i, '')
const CHECKIN_CACHE_PREFIX = 'rankai_checkin_'
const PROFILE_SYNC_INTERVAL_MS = 5 * 60_000
const EXCHANGE_RETRY_COOLDOWN_MS = 60_000
const AVATAR_MAX_BYTES = 2 * 1024 * 1024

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

export type SendEmailOtpResult = {
  sent: boolean
  expiresIn: number
  cooldownSeconds: number
}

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

export type RankAIDailyCheckinResult = {
  granted: boolean
  alreadyClaimed: boolean
  mode: string
  grantDate: string
  grantedCredits: string
  expiresAt: string | null
}

export type RawHttpResult = {
  status: number
  body: string
  bodyBase64?: string
  contentType: string
}

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === 'object' && value !== null

export const bytesToBase64 = (bytes: Uint8Array): string => {
  let binary = ''
  const chunk = 0x8000
  for (let i = 0; i < bytes.length; i += chunk) {
    const slice = bytes.subarray(i, Math.min(i + chunk, bytes.length))
    binary += String.fromCharCode(...slice)
  }
  return btoa(binary)
}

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
  await exchangeRankAIManagedKey({ silent: true })
  await runRankAIDailyCheckin({ silent: false })
  void refreshBalance({ force: true })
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
  const raw = await rcRawRequest(`${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/mfa/verify`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      mfa_token: mfaToken,
      method,
      code: code.trim(),
    }),
  })
  const data = parseJsonOrThrow<AuthTokenPayload>(raw)
  const { user } = applyAuthPayload(data, options?.activate !== false)
  void postLoginBootstrap()
  return { user }
}

/** 单飞互斥锁（Single-Flight Mutex）：严格遵守 Refresh Token 轮换与防重放要求 */
let refreshFlight: Promise<string | null> | null = null

export const refreshRankChordSession = async (force = false): Promise<string | null> => {
  const state = useSettings.getState()
  if (!state.rcRefreshToken) {
    return null
  }
  if (!force && state.rcAccessToken && state.rcAccessExpiresAt - Date.now() > 60_000) {
    return state.rcAccessToken
  }
  if (refreshFlight) {
    return refreshFlight
  }

  const refreshToken = state.rcRefreshToken
  refreshFlight = (async () => {
    try {
      const raw = await rcRawRequest(`${RANKCHORD_ACCOUNT_ORIGIN}/api/v1/auth/refresh`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ refresh_token: refreshToken }),
      })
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
      if (error instanceof RankChordApiError && error.status === 401) {
        recordAppLog('warn', 'rankchord.refresh', `Session invalidated (${error.code})`, error.message)
        clearRankChordAuth()
        return null
      }
      recordAppLog(
        'error',
        'rankchord.refresh',
        'Refresh token request failed',
        error instanceof Error ? error.message : String(error)
      )
      return null
    }
  })().finally(() => {
    refreshFlight = null
  })

  return refreshFlight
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
  let token = await refreshRankChordSession(false)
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
  if (raw.status === 401) {
    token = await refreshRankChordSession(true)
    if (!token) {
      throw new RankChordApiError(401, 'invalid_refresh_token', '登录态已过期，请重新登录')
    }
    raw = await execute(token)
  }
  return parseJsonOrThrow<T>(raw)
}

/** 拉取最新 RankChord 账号资料并更新本地缓存 */
export const fetchRankChordMe = async (): Promise<RankChordAccountUser | null> => {
  if (!isRankChordSignedIn()) {
    return null
  }
  const data = await rankChordAuthRequest<{ user?: unknown; session_id?: string }>(
    '/api/v1/account/me',
    { method: 'GET' }
  )
  const user = parseAccountUser(data?.user ?? data)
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
  const data = await rankChordAuthRequest<unknown>('/api/v1/account/profile', {
    method: 'PATCH',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(patch),
  })
  const user = parseAccountUser(isRecord(data) && 'user' in data ? data.user : data)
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
  const { bytes, contentType } = await compressAvatarToBinary(file)
  const data = await rankChordAuthRequest<unknown>('/api/v1/account/avatar', {
    method: 'POST',
    headers: { 'Content-Type': contentType },
    binaryBody: bytes,
  })
  const user = parseAccountUser(isRecord(data) && 'user' in data ? data.user : data)
  updateRankChordUser(user)
  return user
}

let exchangeFlight: Promise<boolean> | null = null
let lastExchangeAttemptAt = 0

/**
 * 向 RankAI 后端换取当前设备专属托管 API Key（managed_by_app = "Nuwa"）。
 * 若后端尚未部署 `/v1/app/auth/exchange`（404），静默保持过渡期回退 Key，待后端上线后自动无缝切换。
 */
export const exchangeRankAIManagedKey = async (options?: {
  force?: boolean
  silent?: boolean
}): Promise<boolean> => {
  if (!isRankChordSignedIn()) {
    return false
  }
  if (exchangeFlight) {
    return exchangeFlight
  }
  if (!options?.force && Date.now() - lastExchangeAttemptAt < EXCHANGE_RETRY_COOLDOWN_MS) {
    return hasPersonalRankAIKey()
  }
  lastExchangeAttemptAt = Date.now()

  exchangeFlight = (async () => {
    try {
      let token = await refreshRankChordSession(false)
      if (!token) {
        return false
      }
      const meta = await getDeviceMeta()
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
      if (raw.status === 401) {
        token = await refreshRankChordSession(true)
        if (!token) {
          return false
        }
        raw = await requestOnce(token)
      }

      if (raw.status === 404 || raw.status === 405 || raw.status === 501) {
        // 后端尚未上线托管换取接口，静默保持过渡期回退 Key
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
    } catch (error) {
      if (!options?.silent) {
        recordAppLog(
          'warn',
          'rankai.exchange',
          'Managed key exchange failed',
          error instanceof Error ? error.message : String(error)
        )
      }
      return false
    }
  })().finally(() => {
    exchangeFlight = null
  })

  return exchangeFlight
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

let checkinInFlight = false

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
  if (!hasPersonalRankAIKey(state) || !state.rcUser?.id || checkinInFlight) {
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

  checkinInFlight = true
  try {
    const raw = await rcRawRequest(`${RANKAI_ORIGIN}/v1/user/checkin`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${apiKey}`,
      },
      body: JSON.stringify({ channel: 'app' }),
    })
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
    checkinInFlight = false
  }
}

let lastProfileSyncAt = 0

/** App 启动 / 从后台切回前台时的静默同步：懒补换托管 Key + 每日签到 + 定期同步资料 */
export const syncRankChordOnActive = async (): Promise<void> => {
  const state = useSettings.getState()
  if (!isRankChordSignedIn(state)) {
    return
  }
  if (!state.rcRankaiApiKey) {
    await exchangeRankAIManagedKey({ silent: true })
  }
  if (hasPersonalRankAIKey()) {
    await runRankAIDailyCheckin({ silent: false })
  }
  if (Date.now() - lastProfileSyncAt >= PROFILE_SYNC_INTERVAL_MS) {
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
