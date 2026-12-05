import { create } from 'zustand'
import type { TtsVoice } from './api/speech.js'
import { normalizeLocation, type UserLocation } from './location.js'
import { isLegacyWebView } from './nativeBridge.js'

export type Locale = 'zh-CN' | 'en-US'

/** 主题偏好；默认跟随系统 */
export type ThemePreference = 'light' | 'dark' | 'system'

/** 聊天正文字号（px）；默认 16px */
export const CHAT_FONT_SIZES = [12, 14, 16, 18, 20, 22] as const
export type ChatFontSize = (typeof CHAT_FONT_SIZES)[number]
export const DEFAULT_CHAT_FONT_SIZE: ChatFontSize = 16

/** API 接口协议 */
export type ApiProtocol = 'openai' | 'anthropic' | 'gemini'

/** 内置 RankAI 接口配置（免费上下文压缩 + 限时免费 DeepSeek 额度） */
export const RANKAI_BASE_URL = 'https://api.rankai.rankchord.com/v1'
export const RANKAI_MODEL = 'deepseek-v4.1-flash'
export const RANKAI_API_KEY = 'chd_cm6J1GxDVbfPvFKycJGi74TtbJbsmrpXi_HSpF3p1lc'

/** RankChord 账号统一身份中心 */
export const RANKCHORD_ACCOUNT_ORIGIN = 'https://account.rankchord.com'
export const RANKCHORD_CLIENT_ID = 'nuwa-app'

export type RankChordAccountUser = {
  id: string
  username: string
  can_change_username?: boolean
  nickname: string
  avatar_url: string | null
  primary_email: string
  gender?: string | null
  gender_custom?: string | null
  birthday?: string | null
  has_password?: boolean
  mfa_enabled?: boolean
  mfa_email_enabled?: boolean
  totp_enabled?: boolean
  status?: string
  created_at?: string
}

/** 当前鉴权模式：DeepSeek API 账号授权登录、RankChord 账号（RankAI）或 手动 API Key */
export type AuthMode = 'deepseek-account' | 'rankai-free' | 'api-key'

/** 本机设置，存 localStorage：鉴权凭据、API 配置、语言、主题、位置、朗读音色、深度思考与智能搜索开关、侧边栏收起状态 */
type Settings = {
  authMode: AuthMode
  dshToken: string | null
  dshAccountLabel: string | null
  rcAccessToken: string | null
  rcRefreshToken: string | null
  rcAccessExpiresAt: number
  rcSessionId: string | null
  rcUser: RankChordAccountUser | null
  rcRankaiApiKey: string | null
  rcRankaiKeyId: string | null
  rcDailyQuotaMode: string
  rcDeviceId: string
  legacyRankAIFreeNotice: boolean
  apiKey: string | null
  apiProtocol: ApiProtocol
  apiBaseUrl: string
  apiModel: string
  migrationPromptHandled: boolean
  showMigrationPrompt: boolean
  locale: Locale
  themePreference: ThemePreference
  chatFontSize: ChatFontSize
  location: UserLocation | null
  ttsVoice: TtsVoice
  ttsMuted: boolean
  speechEngine: SpeechEngine
  icloudAutoBackup: boolean
  /** 上下文自动压缩全局总开关（默认关闭；关闭后全局禁止自动压缩，不影响已有原文记录） */
  autoCompactEnabled: boolean
  thinking: boolean
  search: boolean
  siderCollapsed: boolean
}

const KEYS = {
  authMode: 'chat-demo:auth-mode',
  dshToken: 'chat-demo:dsh-token',
  dshAccountLabel: 'chat-demo:dsh-account-label',
  rcAccessToken: 'chat-demo:rc-access-token',
  rcRefreshToken: 'chat-demo:rc-refresh-token',
  rcAccessExpiresAt: 'chat-demo:rc-access-expires-at',
  rcSessionId: 'chat-demo:rc-session-id',
  rcUser: 'chat-demo:rc-user',
  rcRankaiApiKey: 'chat-demo:rc-rankai-api-key',
  rcRankaiKeyId: 'chat-demo:rc-rankai-key-id',
  rcDailyQuotaMode: 'chat-demo:rc-daily-quota-mode',
  rcDeviceId: 'chat-demo:rc-device-id',
  apiKey: 'chat-demo:api-key',
  apiProtocol: 'chat-demo:api-protocol',
  apiBaseUrl: 'chat-demo:api-base-url',
  apiModel: 'chat-demo:api-model',
  migrationPromptHandled: 'chat-demo:migration-prompt-handled',
  locale: 'chat-demo:locale',
  location: 'chat-demo:location',
  themePreference: 'chat-demo:theme-preference',
  chatFontSize: 'chat-demo:chat-font-size',
  ttsVoice: 'chat-demo:tts-voice',
  ttsMuted: 'chat-demo:tts-muted',
  speechEngine: 'chat-demo:speech-engine',
  icloudAutoBackup: 'chat-demo:icloud-auto-backup',
  autoCompactEnabled: 'chat-demo:auto-compact-enabled',
  thinking: 'chat-demo:thinking',
  search: 'chat-demo:search',
  siderCollapsed: 'chat-demo:sider-collapsed',
} as const

const read = (key: string) => {
  try {
    return localStorage.getItem(key)
  } catch {
    return null
  }
}

const write = (key: string, value: string | null) => {
  try {
    if (value === null) {
      localStorage.removeItem(key)
    } else {
      localStorage.setItem(key, value)
    }
  } catch {
    // 存储不可用时只在内存中生效
  }
}

/** 位置选择模式跟随浏览器语言，与应用内选择的界面语言无关。 */
export const isChineseBrowser = (): boolean =>
  (typeof navigator === 'undefined' ? 'zh' : navigator.language).toLowerCase().startsWith('zh')

const initialLocale = (): Locale => {
  const saved = read(KEYS.locale)
  if (saved === 'zh-CN' || saved === 'en-US') {
    return saved
  }
  return isChineseBrowser() ? 'zh-CN' : 'en-US'
}

const initialLocation = (): UserLocation | null => {
  try {
    const location = normalizeLocation(JSON.parse(read(KEYS.location) ?? 'null'))
    if (!location) {
      return null
    }
    return isChineseBrowser()
      ? location.region === 'CN' && location.province
        ? location
        : null
      : { region: location.region }
  } catch {
    return null
  }
}

/** 未保存过时跟随系统 */
const initialThemePreference = (): ThemePreference => {
  const saved = read(KEYS.themePreference)
  return saved === 'light' || saved === 'dark' ? saved : 'system'
}

/** 未保存过时默认 16px */
const initialChatFontSize = (): ChatFontSize => {
  const saved = Number(read(KEYS.chatFontSize))
  return (CHAT_FONT_SIZES as readonly number[]).includes(saved)
    ? (saved as ChatFontSize)
    : DEFAULT_CHAT_FONT_SIZE
}

/** 未保存过时使用服务端默认音色 stella（海星） */
const initialTtsVoice = (): TtsVoice => (read(KEYS.ttsVoice) === 'tide' ? 'tide' : 'stella')

/** 语音引擎：auto 有 API Key 时云端、否则设备原生；native 强制原生（仅原生壳可选）；cloud 强制云端 */
export type SpeechEngine = 'auto' | 'native' | 'cloud'
const initialSpeechEngine = (): SpeechEngine => {
  const saved = read(KEYS.speechEngine)
  return saved === 'native' || saved === 'cloud' ? saved : 'auto'
}

const initialApiProtocol = (): ApiProtocol => {
  const saved = read(KEYS.apiProtocol)
  if (saved === 'anthropic' || saved === 'gemini') {
    return saved
  }
  return 'openai'
}

const initialDshToken = read(KEYS.dshToken)
const initialRcAccessToken = read(KEYS.rcAccessToken)
const initialRcRefreshToken = read(KEYS.rcRefreshToken)
const initialRcAccessExpiresAt = Number(read(KEYS.rcAccessExpiresAt) ?? '0') || 0
const initialRcSessionId = read(KEYS.rcSessionId)
const initialRcRankaiApiKey = read(KEYS.rcRankaiApiKey)
const initialRcRankaiKeyId = read(KEYS.rcRankaiKeyId)
const initialRcDailyQuotaMode = (read(KEYS.rcDailyQuotaMode) ?? 'unlimited').trim() || 'unlimited'

const initialRcUser = (): RankChordAccountUser | null => {
  const raw = read(KEYS.rcUser)
  if (!raw) {
    return null
  }
  try {
    const parsed = JSON.parse(raw) as Partial<RankChordAccountUser>
    if (parsed && typeof parsed.id === 'string' && parsed.id.trim()) {
      return {
        id: parsed.id,
        username: typeof parsed.username === 'string' ? parsed.username : '',
        can_change_username: parsed.can_change_username,
        nickname: typeof parsed.nickname === 'string' ? parsed.nickname : '',
        avatar_url: typeof parsed.avatar_url === 'string' ? parsed.avatar_url : null,
        primary_email: typeof parsed.primary_email === 'string' ? parsed.primary_email : '',
        gender: parsed.gender ?? null,
        gender_custom: parsed.gender_custom ?? null,
        birthday: parsed.birthday ?? null,
        has_password: parsed.has_password,
        mfa_enabled: parsed.mfa_enabled,
        mfa_email_enabled: parsed.mfa_email_enabled,
        totp_enabled: parsed.totp_enabled,
        status: parsed.status,
        created_at: parsed.created_at,
      }
    }
  } catch {
    // 忽略损坏缓存
  }
  return null
}

const initialRcDeviceId = (): string => {
  const saved = read(KEYS.rcDeviceId)
  if (saved && saved.trim()) {
    return saved.trim()
  }
  const generated =
    typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
      ? crypto.randomUUID()
      : `nuwa-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 12)}`
  write(KEYS.rcDeviceId, generated)
  return generated
}

const parsedInitialRcUser = initialRcUser()
const initialRcSignedIn = Boolean(
  (initialRcRefreshToken || initialRcAccessToken) && parsedInitialRcUser?.id
)
const savedInitialAuthMode = read(KEYS.authMode)
const initialLegacyRankAIFreeNotice =
  savedInitialAuthMode === 'rankai-free' && !initialRcSignedIn

const initialAuthMode = (): AuthMode => {
  const saved = savedInitialAuthMode
  if (saved === 'rankai-free' && initialRcSignedIn) {
    return 'rankai-free'
  }
  if (saved === 'deepseek-account' && initialDshToken) {
    return 'deepseek-account'
  }
  if (saved === 'api-key') {
    return 'api-key'
  }
  if (initialRcSignedIn) {
    return 'rankai-free'
  }
  return initialDshToken ? 'deepseek-account' : 'api-key'
}

export const useSettings = create<Settings>(() => ({
  authMode: initialAuthMode(),
  dshToken: initialDshToken,
  dshAccountLabel: read(KEYS.dshAccountLabel),
  rcAccessToken: initialRcAccessToken,
  rcRefreshToken: initialRcRefreshToken,
  rcAccessExpiresAt: initialRcAccessExpiresAt,
  rcSessionId: initialRcSessionId,
  rcUser: parsedInitialRcUser,
  rcRankaiApiKey: initialRcRankaiApiKey,
  rcRankaiKeyId: initialRcRankaiKeyId,
  rcDailyQuotaMode: initialRcDailyQuotaMode,
  rcDeviceId: initialRcDeviceId(),
  legacyRankAIFreeNotice: initialLegacyRankAIFreeNotice,
  apiKey: read(KEYS.apiKey),
  apiProtocol: initialApiProtocol(),
  apiBaseUrl: read(KEYS.apiBaseUrl) ?? 'https://api.deepseek.com',
  apiModel: read(KEYS.apiModel) ?? 'deepseek-chat',
  migrationPromptHandled: read(KEYS.migrationPromptHandled) === 'true',
  showMigrationPrompt: false,
  locale: initialLocale(),
  location: initialLocation(),
  themePreference: initialThemePreference(),
  chatFontSize: initialChatFontSize(),
  ttsVoice: initialTtsVoice(),
  ttsMuted: read(KEYS.ttsMuted) !== 'false',
  speechEngine: initialSpeechEngine(),
  icloudAutoBackup: read(KEYS.icloudAutoBackup) === 'true',
  autoCompactEnabled: read(KEYS.autoCompactEnabled) === 'true',
  thinking: read(KEYS.thinking) === 'true',
  search: read(KEYS.search) === 'true',
  siderCollapsed: read(KEYS.siderCollapsed) === 'true',
}))

export const isRankChordSignedIn = (state: Settings = useSettings.getState()): boolean =>
  Boolean((state.rcRefreshToken || state.rcAccessToken) && state.rcUser?.id)

export const hasPersonalRankAIKey = (state: Settings = useSettings.getState()): boolean =>
  isRankChordSignedIn(state) && Boolean(state.rcRankaiApiKey?.trim())

export const isRankAIDailyGrantMode = (mode?: string | null): boolean =>
  mode === 'daily_grant' || mode === 'daily_random'

/** 赠金/余额数字展示严格由服务端 app_daily_quota_mode 控制；限时免费期（unlimited）对外隐藏 */
export const shouldShowRankAIGiftUi = (state: Settings = useSettings.getState()): boolean =>
  hasPersonalRankAIKey(state) &&
  (state.rcDailyQuotaMode === 'daily_grant' ||
    state.rcDailyQuotaMode === 'strict_billing' ||
    state.rcDailyQuotaMode === 'daily_random')

export const getRankChordDisplayName = (user: RankChordAccountUser | null): string => {
  if (!user) {
    return ''
  }
  return user.nickname?.trim() || user.username?.trim() || user.primary_email?.trim() || ''
}

export const isUsingDeepSeekAccount = (state: Settings = useSettings.getState()): boolean =>
  state.authMode === 'deepseek-account' && Boolean(state.dshToken)

export const isUsingRankAIFree = (state: Settings = useSettings.getState()): boolean =>
  state.authMode === 'rankai-free' && isRankChordSignedIn(state)

export const hasActiveCredential = (state: Settings = useSettings.getState()): boolean =>
  isUsingDeepSeekAccount(state) || isUsingRankAIFree(state) || Boolean(state.apiKey)

export const getActiveRankAISecret = (state: Settings = useSettings.getState()): string =>
  state.rcRankaiApiKey?.trim() || RANKAI_API_KEY

export const getActiveSecret = (state: Settings = useSettings.getState()): string =>
  isUsingDeepSeekAccount(state)
    ? (state.dshToken ?? '')
    : isUsingRankAIFree(state)
      ? getActiveRankAISecret(state)
      : (state.apiKey ?? '')

export const setLocale = (locale: Locale) => {
  write(KEYS.locale, locale)
  useSettings.setState({ locale })
}

export const setLocation = (value: UserLocation | null) => {
  const location = normalizeLocation(value)
  write(KEYS.location, location ? JSON.stringify(location) : null)
  useSettings.setState({ location })
}

export const setThemePreference = (themePreference: ThemePreference) => {
  write(KEYS.themePreference, themePreference)
  useSettings.setState({ themePreference })
}

export const setChatFontSize = (chatFontSize: ChatFontSize) => {
  write(KEYS.chatFontSize, String(chatFontSize))
  useSettings.setState({ chatFontSize })
}

export const setTtsVoice = (ttsVoice: TtsVoice) => {
  write(KEYS.ttsVoice, ttsVoice)
  useSettings.setState({ ttsVoice })
}

export const setSpeechEngine = (speechEngine: SpeechEngine) => {
  write(KEYS.speechEngine, speechEngine)
  useSettings.setState({ speechEngine })
}

export const setIcloudAutoBackup = (icloudAutoBackup: boolean) => {
  write(KEYS.icloudAutoBackup, String(icloudAutoBackup))
  useSettings.setState({ icloudAutoBackup })
}

export const setAutoCompactEnabled = (autoCompactEnabled: boolean) => {
  write(KEYS.autoCompactEnabled, String(autoCompactEnabled))
  useSettings.setState({ autoCompactEnabled })
}

export const setTtsMuted = (ttsMuted: boolean) => {
  write(KEYS.ttsMuted, String(ttsMuted))
  useSettings.setState({ ttsMuted })
}

export const setApiKey = (apiKey: string | null) => {
  write(KEYS.apiKey, apiKey)
  if (apiKey) {
    write(KEYS.authMode, 'api-key')
    const handled = useSettings.getState().migrationPromptHandled || isLegacyWebView()
    if (handled && !useSettings.getState().migrationPromptHandled) {
      write(KEYS.migrationPromptHandled, 'true')
    }
    useSettings.setState({
      apiKey,
      authMode: 'api-key',
      legacyRankAIFreeNotice: false,
      ...(handled ? { migrationPromptHandled: true, showMigrationPrompt: false } : { showMigrationPrompt: true }),
    })
    return
  }
  useSettings.setState({ apiKey })
}

export const setDeepSeekAccountAuth = (dshToken: string, dshAccountLabel: string | null) => {
  write(KEYS.dshToken, dshToken)
  write(KEYS.dshAccountLabel, dshAccountLabel)
  write(KEYS.authMode, 'deepseek-account')
  const handled = useSettings.getState().migrationPromptHandled || isLegacyWebView()
  if (handled && !useSettings.getState().migrationPromptHandled) {
    write(KEYS.migrationPromptHandled, 'true')
  }
  useSettings.setState({
    dshToken,
    dshAccountLabel,
    authMode: 'deepseek-account',
    legacyRankAIFreeNotice: false,
    ...(handled ? { migrationPromptHandled: true, showMigrationPrompt: false } : { showMigrationPrompt: true }),
  })
}

export const clearDeepSeekAccountAuth = () => {
  write(KEYS.dshToken, null)
  write(KEYS.dshAccountLabel, null)
  const state = useSettings.getState()
  const nextAuthMode: AuthMode =
    state.authMode === 'rankai-free' && isRankChordSignedIn(state)
      ? 'rankai-free'
      : !state.apiKey && isRankChordSignedIn(state)
        ? 'rankai-free'
        : 'api-key'
  write(KEYS.authMode, nextAuthMode)
  useSettings.setState({
    dshToken: null,
    dshAccountLabel: null,
    authMode: nextAuthMode,
  })
}

export const setRankChordAuth = (params: {
  accessToken: string
  refreshToken: string
  expiresIn: number
  sessionId?: string | null
  user: RankChordAccountUser
  activate?: boolean
}) => {
  const prev = useSettings.getState()
  const sameUser = prev.rcUser?.id === params.user.id
  const expiresAt = Date.now() + Math.max(60, params.expiresIn || 900) * 1000
  const sessionId = params.sessionId ?? prev.rcSessionId ?? null
  write(KEYS.rcAccessToken, params.accessToken)
  write(KEYS.rcRefreshToken, params.refreshToken)
  write(KEYS.rcAccessExpiresAt, String(expiresAt))
  write(KEYS.rcSessionId, sessionId)
  write(KEYS.rcUser, JSON.stringify(params.user))
  if (!sameUser) {
    write(KEYS.rcRankaiApiKey, null)
    write(KEYS.rcRankaiKeyId, null)
    write(KEYS.rcDailyQuotaMode, 'unlimited')
  }
  const shouldActivate = params.activate !== false
  if (shouldActivate) {
    write(KEYS.authMode, 'rankai-free')
  }
  const handled = prev.migrationPromptHandled || isLegacyWebView()
  if (shouldActivate && handled && !prev.migrationPromptHandled) {
    write(KEYS.migrationPromptHandled, 'true')
  }
  useSettings.setState({
    rcAccessToken: params.accessToken,
    rcRefreshToken: params.refreshToken,
    rcAccessExpiresAt: expiresAt,
    rcSessionId: sessionId,
    rcUser: params.user,
    legacyRankAIFreeNotice: false,
    ...(sameUser
      ? {}
      : {
          rcRankaiApiKey: null,
          rcRankaiKeyId: null,
          rcDailyQuotaMode: 'unlimited',
        }),
    ...(shouldActivate
      ? {
          authMode: 'rankai-free' as AuthMode,
          ...(handled
            ? { migrationPromptHandled: true, showMigrationPrompt: false }
            : { showMigrationPrompt: true }),
        }
      : {}),
  })
}

export const updateRankChordTokens = (params: {
  accessToken: string
  refreshToken: string
  expiresIn: number
  sessionId?: string | null
  user?: RankChordAccountUser | null
}) => {
  const prev = useSettings.getState()
  const expiresAt = Date.now() + Math.max(60, params.expiresIn || 900) * 1000
  const sessionId = params.sessionId ?? prev.rcSessionId ?? null
  const nextUser = params.user ?? prev.rcUser
  write(KEYS.rcAccessToken, params.accessToken)
  write(KEYS.rcRefreshToken, params.refreshToken)
  write(KEYS.rcAccessExpiresAt, String(expiresAt))
  write(KEYS.rcSessionId, sessionId)
  if (nextUser) {
    write(KEYS.rcUser, JSON.stringify(nextUser))
  }
  useSettings.setState({
    rcAccessToken: params.accessToken,
    rcRefreshToken: params.refreshToken,
    rcAccessExpiresAt: expiresAt,
    rcSessionId: sessionId,
    ...(nextUser ? { rcUser: nextUser } : {}),
  })
}

export const updateRankChordUser = (user: RankChordAccountUser) => {
  write(KEYS.rcUser, JSON.stringify(user))
  useSettings.setState({ rcUser: user })
}

export const setRankChordRankAIKey = (
  apiKey: string | null,
  keyId?: string | null,
  dailyQuotaMode?: string | null
) => {
  const cleanKey = apiKey?.trim() || null
  const cleanId = keyId?.trim() || null
  write(KEYS.rcRankaiApiKey, cleanKey)
  write(KEYS.rcRankaiKeyId, cleanId)
  const patch: Partial<Settings> = {
    rcRankaiApiKey: cleanKey,
    rcRankaiKeyId: cleanId,
  }
  if (typeof dailyQuotaMode === 'string' && dailyQuotaMode.trim()) {
    const mode = dailyQuotaMode.trim()
    write(KEYS.rcDailyQuotaMode, mode)
    patch.rcDailyQuotaMode = mode
  }
  useSettings.setState(patch)
}

export const setRankChordDailyQuotaMode = (mode: string) => {
  const clean = mode.trim() || 'unlimited'
  if (useSettings.getState().rcDailyQuotaMode === clean) {
    return
  }
  write(KEYS.rcDailyQuotaMode, clean)
  useSettings.setState({ rcDailyQuotaMode: clean })
}

export const clearRankChordAuth = () => {
  write(KEYS.rcAccessToken, null)
  write(KEYS.rcRefreshToken, null)
  write(KEYS.rcAccessExpiresAt, null)
  write(KEYS.rcSessionId, null)
  write(KEYS.rcUser, null)
  write(KEYS.rcRankaiApiKey, null)
  write(KEYS.rcRankaiKeyId, null)
  write(KEYS.rcDailyQuotaMode, null)
  const state = useSettings.getState()
  const nextAuthMode: AuthMode =
    state.authMode === 'rankai-free'
      ? state.dshToken
        ? 'deepseek-account'
        : 'api-key'
      : state.authMode
  write(KEYS.authMode, nextAuthMode)
  useSettings.setState({
    rcAccessToken: null,
    rcRefreshToken: null,
    rcAccessExpiresAt: 0,
    rcSessionId: null,
    rcUser: null,
    rcRankaiApiKey: null,
    rcRankaiKeyId: null,
    rcDailyQuotaMode: 'unlimited',
    authMode: nextAuthMode,
  })
}

export const enableRankAIFreeAuth = (): boolean => {
  if (!isRankChordSignedIn()) {
    return false
  }
  write(KEYS.authMode, 'rankai-free')
  useSettings.setState({ authMode: 'rankai-free' })
  return true
}

export const disableRankAIFreeAuth = () => {
  const nextAuthMode: AuthMode = useSettings.getState().dshToken ? 'deepseek-account' : 'api-key'
  write(KEYS.authMode, nextAuthMode)
  useSettings.setState({ authMode: nextAuthMode })
}

export const setAuthMode = (authMode: AuthMode) => {
  write(KEYS.authMode, authMode)
  useSettings.setState({ authMode })
}

export const dismissLegacyRankAIFreeNotice = () => {
  const state = useSettings.getState()
  if (!isRankChordSignedIn(state) && state.authMode !== 'rankai-free') {
    write(KEYS.authMode, state.authMode)
  }
  useSettings.setState({ legacyRankAIFreeNotice: false })
}

export const dismissMigrationPrompt = () => {
  write(KEYS.migrationPromptHandled, 'true')
  useSettings.setState({ migrationPromptHandled: true, showMigrationPrompt: false })
}

export const setApiProtocol = (apiProtocol: ApiProtocol) => {
  write(KEYS.apiProtocol, apiProtocol)
  useSettings.setState({ apiProtocol })
}

export const setApiBaseUrl = (apiBaseUrl: string) => {
  write(KEYS.apiBaseUrl, apiBaseUrl)
  useSettings.setState({ apiBaseUrl })
}

export const setApiModel = (apiModel: string) => {
  write(KEYS.apiModel, apiModel)
  useSettings.setState({ apiModel })
}

export const setThinking = (thinking: boolean) => {
  write(KEYS.thinking, String(thinking))
  useSettings.setState({ thinking })
}

export const setSearch = (search: boolean) => {
  write(KEYS.search, String(search))
  useSettings.setState({ search })
}

export const setSiderCollapsed = (siderCollapsed: boolean) => {
  write(KEYS.siderCollapsed, String(siderCollapsed))
  useSettings.setState({ siderCollapsed })
}
