/**
 * @fileoverview 全局客户端设置与多鉴权渠道（DeepSeek 账号 / RankChord RankAI / 自定义 API Key）状态中心（Zustand `useSettings`）。
 *
 * 模块职责：
 * - 统一持久化并管理当前激活鉴权模式（`authMode`）、DeepSeek 账户令牌、RankChord 统一身份会话（`RankChordSession`）、自定义 API 网关（`openai` / `anthropic` / `gemini`）三元组；
 * - 管理界面语言、地理位置、深浅色主题、聊天字号、TTS 音色与静音偏好、语音引擎模式、iCloud 自动备份、上下文自动压缩总开关及思考/联网搜索默认开关；
 * - 监听跨标签页 `window.storage` 事件，实时同步其他标签页的退登、令牌轮换或网关切换并递增 `rcGeneration` 使本页旧请求立即失效。
 *
 * 调用链与依赖：
 * - 上游：全局 UI 设置面板、鉴权登录流程、`services/chat/*`、`services/api/*`、`services/speech/*`、`services/errorLog.ts`；
 * - 下游：`./rankChordSession.js`（原子账号快照存储）、`./location.js`、`./nativeBridge.js`。
 *
 * 核心约束与计费/凭据安全边界：
 * - 单一账号失效或主动退出（`deactivate`）时只能回落到 `'signed-out'`，严禁自动激活本机保存的另一付费 API Key 或其他账号；
 * - `saveVerifiedApiKey` 变更网关地址与协议期间必须先将 `localStorage` 中的 `apiKey` 置空再顺序写入目标端点，回滚失败时强制失效残缺配置，杜绝旧密钥被发往新网关（防凭据泄露）。
 */
import { createRankChordStorage, SESSION_KEY, SIGNED_OUT, type RankChordSession } from './rankChordSession.js'
import { create } from 'zustand'
import type { TtsVoice } from './api/speech.js'
import { normalizeLocation, type UserLocation } from './location.js'
import { isLegacyWebView } from './nativeBridge.js'
import { createId } from '../utils/id.js'

/** 界面支持的本地化语言代码。 */
export type Locale = 'zh-CN' | 'en-US'

/** 主题偏好；默认跟随系统 */
export type ThemePreference = 'light' | 'dark' | 'system'

/** 聊天正文字号（px）；默认 16px */
export const CHAT_FONT_SIZES = [12, 14, 16, 18, 20, 22] as const
/** 允许选择的聊天正文字号联合类型。 */
export type ChatFontSize = (typeof CHAT_FONT_SIZES)[number]
/** 默认聊天正文字号（16px）。 */
export const DEFAULT_CHAT_FONT_SIZE: ChatFontSize = 16

/** API 接口协议 */
export type ApiProtocol = 'openai' | 'anthropic' | 'gemini'
/** 自定义 API 接入点配置三元组（协议类型、Base URL 与默认模型名）。 */
export type ApiProvider = { apiProtocol: ApiProtocol; apiBaseUrl: string; apiModel: string }

/** 内置凭据只用于平台承担费用的上下文压缩。普通聊天使用登录账号的个人托管凭据。 */
export const RANKAI_BASE_URL = 'https://api.rankai.rankchord.com/v1'
/** RankAI 托管渠道默认聊天与上下文压缩模型标识。 */
export const RANKAI_MODEL = 'deepseek-v4.1-flash'
/** RankAI 渠道默认对话标题生成模型标识（未开通返回 404 时自动回退主模型）。 */
export const RANKAI_TITLE_MODEL = 'MiniCPM-V-4.7-35B-A3B'
/** 平台承担费用的上下文记忆压缩专用内置凭据。 */
export const RANKAI_API_KEY = 'chd_cm6J1GxDVbfPvFKycJGi74TtbJbsmrpXi_HSpF3p1lc'

/** RankChord 账号统一身份中心 */
export const RANKCHORD_ACCOUNT_ORIGIN = 'https://account.rankchord.com'
/** 当前客户端在 RankChord OAuth 体系中的注册应用标识。 */
export const RANKCHORD_CLIENT_ID = 'nuwa-app'

/** RankChord 统一身份中心返回的用户账户资料结构。 */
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
export type AuthMode = 'deepseek-account' | 'rankai-free' | 'api-key' | 'signed-out'

/** 本机设置，存 localStorage：鉴权凭据、API 配置、语言、主题、位置、朗读音色、深度思考与智能搜索开关、侧边栏收起状态 */
type Settings = RankChordSession & {
  rcGeneration: number
  authMode: AuthMode
  dshToken: string | null
  dshAccountLabel: string | null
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
  /** 首轮完成后自动生成对话标题开关（`null` 表示未显式设置：仅 DeepSeek 官方账号默认开启，其他渠道默认关闭以防额外扣费） */
  autoGenerateTitle: boolean | null
  /** 是否向模型注入当前日期、星期与位置等环境上下文（`latest_reminder`）；默认开启，创作/角色扮演可关闭 */
  includeTimeContext: boolean
  /** 用户可选的单次回复最大输出 Token 上限（256–131072；`null` 表示跟随模型默认，不影响压缩与标题总结） */
  maxOutputTokens: number | null
  platformCompactionScope: string | null
  thinking: boolean
  search: boolean
  siderCollapsed: boolean
}

const KEYS = {
  authMode: 'chat-demo:auth-mode',
  dshToken: 'chat-demo:dsh-token',
  dshAccountLabel: 'chat-demo:dsh-account-label',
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
  autoGenerateTitle: 'chat-demo:auto-generate-title',
  includeTimeContext: 'chat-demo:include-time-context',
  maxOutputTokens: 'chat-demo:max-output-tokens',
  platformCompactionScope: 'chat-demo:platform-compaction-v1',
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

const readApiProfile = () => ({
  ...decodeApiProfile(read(KEYS.apiKey)),
})

/** 自定义 API 网关绑定的唯一原子存储键：密钥、协议、地址与模型作为同一份 JSON 一次写入。 */
export const API_PROFILE_KEY = KEYS.apiKey

/** 解码单键 JSON 绑定；旧版分散键（含直接以 api-key 明文存储的旧值）仅作只读兼容回退。 */
function decodeApiProfile(raw: string | null) {
  if (raw !== null && raw.trim().startsWith('{')) {
    try {
      const stored = JSON.parse(raw) as Partial<Record<keyof ApiProfile, unknown>> | null
      if (stored && typeof stored === 'object' && !Array.isArray(stored)) {
        const apiKey = typeof stored.apiKey === 'string' ? stored.apiKey : null
        const apiProtocol: ApiProtocol = stored.apiProtocol === 'anthropic' || stored.apiProtocol === 'gemini'
          ? stored.apiProtocol
          : 'openai'
        const apiBaseUrl = typeof stored.apiBaseUrl === 'string' ? stored.apiBaseUrl : ''
        const apiModel = typeof stored.apiModel === 'string' ? stored.apiModel : ''
        return { apiKey, apiProtocol, apiBaseUrl, apiModel }
      }
    } catch {
      // 损坏的新格式按无凭据处理，绝不回退读取可能残留的旧密钥。
      return { apiKey: null, apiProtocol: 'openai' as ApiProtocol, apiBaseUrl: '', apiModel: '' }
    }
  }
  return {
    apiKey: raw,
    apiProtocol: initialApiProtocol(),
    apiBaseUrl: read(KEYS.apiBaseUrl) ?? 'https://api.deepseek.com',
    apiModel: read(KEYS.apiModel) ?? 'deepseek-chat',
  }
}

type ApiProfile = {
  apiKey: string | null
  apiProtocol: ApiProtocol
  apiBaseUrl: string
  apiModel: string
}

/** 单次 setItem 原子提交完整绑定，随后清除不再参与读取的旧版分散键。 */
const commitApiProfile = (profile: ApiProfile) => {
  localStorage.setItem(KEYS.apiKey, JSON.stringify(profile))
  for (const key of [KEYS.apiProtocol, KEYS.apiBaseUrl, KEYS.apiModel]) {
    try {
      localStorage.removeItem(key)
    } catch {
      // 新绑定已原子生效，旧键即使残留也不会被读取。
    }
  }
}
const sameApiBinding = (a: ReturnType<typeof readApiProfile>, b: ReturnType<typeof readApiProfile>) =>
  a.apiKey === b.apiKey && a.apiBaseUrl === b.apiBaseUrl && a.apiProtocol === b.apiProtocol
let observedApiProfile = readApiProfile()
let observedDshToken = read(KEYS.dshToken)
const rankChordStorage = createRankChordStorage({
  getItem: (key) => localStorage.getItem(key),
  setItem: (key, value) => localStorage.setItem(key, value),
  removeItem: (key) => localStorage.removeItem(key),
})
const initialAccount = rankChordStorage.load()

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

const savedInitialAuthMode = read(KEYS.authMode)
const initialLegacyRankAIFreeNotice =
  savedInitialAuthMode === 'rankai-free' && !initialAccount.rcUser && read(SESSION_KEY) === null

const initialAuthMode = (): AuthMode => {
  const saved = savedInitialAuthMode
  // Keep an explicit choice even if its credential expired. Older clients with
  // no choice recorded may resume only an unambiguous account.
  if (saved === 'api-key' || saved === 'rankai-free' || saved === 'deepseek-account') {
    return saved
  }
  if (saved !== null) {
    return 'signed-out'
  }
  const available: AuthMode[] = []
  if (initialAccount.rcUser) {
    available.push('rankai-free')
  }
  if (observedDshToken?.trim()) {
    available.push('deepseek-account')
  }
  if (observedApiProfile.apiKey?.trim() && observedApiProfile.apiBaseUrl.trim()) {
    available.push('api-key')
  }
  return available.length === 1 ? available[0] : 'signed-out'
}

const initialAutoGenerateTitle = (): boolean | null => {
  const saved = read(KEYS.autoGenerateTitle)
  if (saved === 'true') {
    return true
  }
  if (saved === 'false') {
    return false
  }
  return null
}

const normalizeMaxOutputTokens = (value: number | null | undefined): number | null => {
  if (typeof value !== 'number' || !Number.isFinite(value)) {
    return null
  }
  const rounded = Math.floor(value)
  if (rounded < 256 || rounded > 131_072) {
    return null
  }
  return rounded
}

const initialMaxOutputTokens = (): number | null => {
  const saved = read(KEYS.maxOutputTokens)
  if (!saved) {
    return null
  }
  return normalizeMaxOutputTokens(Number.parseInt(saved, 10))
}

/** 全局客户端设置与鉴权状态 Zustand Store 实例。 */
export const useSettings = create<Settings>(() => ({
  authMode: initialAuthMode(),
  dshToken: observedDshToken,
  dshAccountLabel: read(KEYS.dshAccountLabel),
  ...initialAccount,
  rcGeneration: 0,
  rcDeviceId: initialRcDeviceId(),
  legacyRankAIFreeNotice: initialLegacyRankAIFreeNotice,
  ...observedApiProfile,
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
  autoGenerateTitle: initialAutoGenerateTitle(),
  includeTimeContext: read(KEYS.includeTimeContext) !== 'false',
  maxOutputTokens: initialMaxOutputTokens(),
  platformCompactionScope: read(KEYS.platformCompactionScope),
  thinking: read(KEYS.thinking) === 'true',
  search: read(KEYS.search) === 'true',
  siderCollapsed: read(KEYS.siderCollapsed) === 'true',
}))

/** 判断当前是否已登录有效的 RankChord 账号。 */
export const isRankChordSignedIn = (state: Settings = useSettings.getState()): boolean =>
  Boolean((state.rcRefreshToken || state.rcAccessToken) && state.rcUser?.id)

/** 判断当前已登录的 RankChord 账号是否已签发个人托管 RankAI API Key。 */
export const hasPersonalRankAIKey = (state: Settings = useSettings.getState()): boolean =>
  isRankChordSignedIn(state) && Boolean(state.rcRankaiApiKey?.trim())

/** 判断给定每日配额模式是否属于每日赠金或随机赠金模式。 */
export const isRankAIDailyGrantMode = (mode?: string | null): boolean =>
  mode === 'daily_grant' || mode === 'daily_random'

/** 赠金/余额数字展示严格由服务端 app_daily_quota_mode 控制；限时免费期（unlimited）对外隐藏 */
export const shouldShowRankAIGiftUi = (state: Settings = useSettings.getState()): boolean =>
  hasPersonalRankAIKey(state) &&
  (state.rcDailyQuotaMode === 'daily_grant' ||
    state.rcDailyQuotaMode === 'strict_billing' ||
    state.rcDailyQuotaMode === 'daily_random')

/** 按「昵称 -> 用户名 -> 主邮箱」优先级提取 RankChord 账号展示名称。 */
export const getRankChordDisplayName = (user: RankChordAccountUser | null): string => {
  if (!user) {
    return ''
  }
  return user.nickname?.trim() || user.username?.trim() || user.primary_email?.trim() || ''
}

/** 判断当前激活渠道是否为已持有令牌的 DeepSeek 官方账号模式。 */
export const isUsingDeepSeekAccount = (state: Settings = useSettings.getState()): boolean =>
  state.authMode === 'deepseek-account' && Boolean(state.dshToken?.trim())

/** 判断当前激活渠道是否为已登录的 RankChord（RankAI）托管模式。 */
export const isUsingRankAIFree = (state: Settings = useSettings.getState()): boolean =>
  state.authMode === 'rankai-free' && isRankChordSignedIn(state)

/** 判断当前选择的鉴权模式下是否具备可发起模型请求的有效凭据。 */
export const hasActiveCredential = (state: Settings = useSettings.getState()): boolean =>
  isUsingDeepSeekAccount(state) || isUsingRankAIFree(state) ||
  (state.authMode === 'api-key' && Boolean(state.apiKey?.trim() && state.apiBaseUrl.trim()))

/** 读取当前 RankAI 托管模式下的个人 API Key（未激活时返回空串）。 */
export const getActiveRankAISecret = (state: Settings = useSettings.getState()): string =>
  isUsingRankAIFree(state) ? state.rcRankaiApiKey?.trim() ?? '' : ''

/** 读取当前激活渠道对应的请求鉴权密钥或令牌（无有效渠道时返回空串）。 */
export const getActiveSecret = (state: Settings = useSettings.getState()): string =>
  isUsingDeepSeekAccount(state)
    ? (state.dshToken ?? '')
    : isUsingRankAIFree(state)
      ? getActiveRankAISecret(state)
      : state.authMode === 'api-key' && state.apiBaseUrl.trim() ? (state.apiKey ?? '') : ''

/** 更新并持久化界面显示语言。 */
export const setLocale = (locale: Locale) => {
  write(KEYS.locale, locale)
  useSettings.setState({ locale })
}

/** 校验、更新并持久化用户地理位置（传入 `null` 清除位置）。 */
export const setLocation = (value: UserLocation | null) => {
  const location = normalizeLocation(value)
  write(KEYS.location, location ? JSON.stringify(location) : null)
  useSettings.setState({ location })
}

/** 更新并持久化深浅色主题偏好。 */
export const setThemePreference = (themePreference: ThemePreference) => {
  write(KEYS.themePreference, themePreference)
  useSettings.setState({ themePreference })
}

/** 更新并持久化聊天正文字号。 */
export const setChatFontSize = (chatFontSize: ChatFontSize) => {
  write(KEYS.chatFontSize, String(chatFontSize))
  useSettings.setState({ chatFontSize })
}

/** 更新并持久化云端/原生语音朗读音色偏好。 */
export const setTtsVoice = (ttsVoice: TtsVoice) => {
  write(KEYS.ttsVoice, ttsVoice)
  useSettings.setState({ ttsVoice })
}

/** 更新并持久化语音识别与朗读引擎选择策略（自动 / 原生 / 云端）。 */
export const setSpeechEngine = (speechEngine: SpeechEngine) => {
  write(KEYS.speechEngine, speechEngine)
  useSettings.setState({ speechEngine })
}

/** 更新并持久化 iOS iCloud 自动备份开关。 */
export const setIcloudAutoBackup = (icloudAutoBackup: boolean) => {
  write(KEYS.icloudAutoBackup, String(icloudAutoBackup))
  useSettings.setState({ icloudAutoBackup })
}

/** 更新并持久化上下文自动压缩全局总开关。 */
export const setAutoCompactEnabled = (autoCompactEnabled: boolean) => {
  write(KEYS.autoCompactEnabled, String(autoCompactEnabled))
  useSettings.setState({ autoCompactEnabled })
}

/** 更新并持久化朗读静音开关状态。 */
export const setTtsMuted = (ttsMuted: boolean) => {
  write(KEYS.ttsMuted, String(ttsMuted))
  useSettings.setState({ ttsMuted })
}

/** 原子保存已通过连通性校验的自定义 API Key 与协议网关配置，并切换为 `api-key` 鉴权模式。 */
export const saveVerifiedApiKey = (apiKey: string, provider: ApiProvider) => {
  const { apiProtocol, apiBaseUrl, apiModel } = provider
  const previous = readApiProfile()
  if (!sameApiBinding(previous, observedApiProfile)) {
    syncStoredApiProfile()
    throw new Error('API configuration changed in another tab')
  }
  // 密钥与目标网关在同一份 JSON 中一次提交：写入失败时旧绑定原样保留，兄弟标签页也绝不可能看到空密钥中间态。
  commitApiProfile({ apiKey, apiBaseUrl, apiProtocol, apiModel })
  observedApiProfile = readApiProfile()
  write(KEYS.authMode, 'api-key')
  const handled = useSettings.getState().migrationPromptHandled || isLegacyWebView()
  if (handled && !useSettings.getState().migrationPromptHandled) {
    write(KEYS.migrationPromptHandled, 'true')
  }
  useSettings.setState({
    apiKey, apiProtocol, apiBaseUrl, apiModel,
    authMode: 'api-key',
    legacyRankAIFreeNotice: false,
    ...(handled ? { migrationPromptHandled: true, showMigrationPrompt: false } : { showMigrationPrompt: true }),
  })
}

/** 清除已保存的自定义 API Key，并在当前处于 `api-key` 模式时退回未登录态。 */
export const clearApiKey = () => {
  const previous = readApiProfile()
  try {
    commitApiProfile({ ...previous, apiKey: null })
  } catch {
    // 存储空间不足时仍必须解绑旧密钥，不能让它继续随旧端点生效。
    for (const key of [KEYS.apiKey, KEYS.apiProtocol, KEYS.apiBaseUrl, KEYS.apiModel]) {
      try {
        localStorage.removeItem(key)
      } catch {
        // 尽力清理；下方按存储现状同步内存态。
      }
    }
  }
  observedApiProfile = readApiProfile()
  useSettings.setState({ apiKey: null, ...deactivate('api-key') })
}

/** 保存 DeepSeek 账号登录令牌与展示标签，并切换至 `deepseek-account` 鉴权模式。 */
export const setDeepSeekAccountAuth = (dshToken: string, dshAccountLabel: string | null) => {
  write(KEYS.dshToken, dshToken)
  observedDshToken = read(KEYS.dshToken)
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

/** 退出 DeepSeek 账号登录并清理本地令牌（若其他标签页已变更则改为同步最新存储态）。 */
export const clearDeepSeekAccountAuth = () => {
  if (read(KEYS.dshToken) !== observedDshToken) {
    syncStoredDeepSeekAccount()
    return
  }
  write(KEYS.dshToken, null)
  write(KEYS.dshAccountLabel, null)
  observedDshToken = read(KEYS.dshToken)
  useSettings.setState({
    dshToken: null,
    dshAccountLabel: null,
    ...deactivate('deepseek-account'),
  })
}

/** Losing one account must never activate a saved (possibly paid) alternative. */
const deactivate = (mode: AuthMode, persist = true) => {
  const stored = read(KEYS.authMode)
  if (persist && (stored === mode || (stored === null && useSettings.getState().authMode === mode))) {
    write(KEYS.authMode, 'signed-out')
  }
  return useSettings.getState().authMode === mode
    ? { authMode: 'signed-out' as const, legacyRankAIFreeNotice: false, showMigrationPrompt: false }
    : {}
}

/** 从 `localStorage` 同步其他标签页变更后的 DeepSeek 账号令牌状态。 */
export const syncStoredDeepSeekAccount = () => {
  const token = read(KEYS.dshToken)
  if (token === observedDshToken) {return}
  observedDshToken = token
  const valid = Boolean(token?.trim())
  useSettings.setState({
    dshToken: token,
    dshAccountLabel: valid ? read(KEYS.dshAccountLabel) : null,
    // 兄弟标签页重新登录写入新的有效令牌时只同步凭据，不把本页踢成未登录；仅真正退出才停用。
    ...(valid ? {} : deactivate('deepseek-account', true)),
  })
}

/** 从 `localStorage` 同步其他标签页变更后的自定义 API Key 与网关配置。 */
export const syncStoredApiProfile = () => {
  const next = readApiProfile()
  const changed = !sameApiBinding(observedApiProfile, next)
  if (!changed && observedApiProfile.apiModel === next.apiModel) {return}
  observedApiProfile = next
  // 新绑定是完整有效的凭据（例如跨标签页更新 Key/重登）时仅更新凭据；只有凭据被清空才降级为未登录。
  const cleared = changed && !next.apiKey?.trim()
  useSettings.setState({ ...next, ...(cleared ? deactivate('api-key', true) : {}) })
}

/** 校验给定的 RankChord 登录世代号是否仍为当前页与持久化存储中的最新有效会话。 */
export const isCurrentRankChordSession = (generation: number): boolean =>
  useSettings.getState().rcGeneration === generation && rankChordStorage.isCurrent()

/** A storage event may arrive after the next request starts in another tab. */
export const isCurrentProvider = (state: Settings = useSettings.getState()): boolean => {
  const storedAuthMode = read(KEYS.authMode)
  if (storedAuthMode !== null && storedAuthMode !== state.authMode) {
    return false
  }
  if (!hasActiveCredential(state)) {
    return false
  }
  switch (state.authMode) {
    case 'rankai-free': return isCurrentRankChordSession(state.rcGeneration)
    case 'deepseek-account': return observedDshToken === read(KEYS.dshToken)
    case 'api-key': return sameApiBinding(observedApiProfile, readApiProfile())
    case 'signed-out': return false
  }
}

/** 采纳其他标签页显式写入的鉴权模式；无效或缺失的存储值保持当前页状态不变。 */
export const syncStoredAuthMode = () => {
  const storedAuthMode = read(KEYS.authMode)
  if (storedAuthMode !== 'api-key' && storedAuthMode !== 'rankai-free' &&
      storedAuthMode !== 'deepseek-account' && storedAuthMode !== 'signed-out') {
    return
  }
  if (useSettings.getState().authMode === storedAuthMode) {
    return
  }
  useSettings.setState({ authMode: storedAuthMode, legacyRankAIFreeNotice: false })
}

const saveRankChordPatch = (patch: Partial<RankChordSession>) => {
  const prev = useSettings.getState()
  if (!isRankChordSignedIn(prev)) {
    return
  }
  rankChordStorage.save({ ...prev, ...patch })
  useSettings.setState(patch)
}

/** 其他标签页的退出、重新登录、令牌轮换均使当前页的旧请求失效。 */
export const syncStoredRankChordSession = () => {
  if (rankChordStorage.isCurrent()) {return}
  const account = rankChordStorage.load()
  const state = useSettings.getState()
  // 例行令牌轮换且账号、登录世代与托管密钥均未变时只同步令牌，不递增 rcGeneration；仅登出、换号、重登或密钥变更才失效旧请求。
  const sameLogin = Boolean(
    account.rcUser?.id &&
      state.rcUser?.id === account.rcUser.id &&
      account.rcLoginId &&
      account.rcLoginId === state.rcLoginId &&
      account.rcRankaiApiKey === state.rcRankaiApiKey
  )
  useSettings.setState({
    ...account,
    rcGeneration: sameLogin ? state.rcGeneration : state.rcGeneration + 1,
    ...(!account.rcUser || state.rcUser?.id !== account.rcUser.id
      ? deactivate('rankai-free', !account.rcUser) : {}),
  })
}

if (typeof window !== 'undefined') {
  window.addEventListener?.('storage', (event) => {
    if (event.key === SESSION_KEY || event.key === null) {syncStoredRankChordSession()}
    if (event.key === KEYS.dshToken || event.key === null) {syncStoredDeepSeekAccount()}
    if (event.key === KEYS.authMode || event.key === null) {syncStoredAuthMode()}
    if (event.key === null || event.key === KEYS.apiKey || event.key === KEYS.apiBaseUrl ||
        event.key === KEYS.apiProtocol || event.key === KEYS.apiModel) {
      syncStoredApiProfile()
    }
    if (event.key === KEYS.platformCompactionScope || event.key === null) {
      useSettings.setState({ platformCompactionScope: read(KEYS.platformCompactionScope) })
    }
  })
}

/** 写入全新登录的 RankChord 账号与令牌对，递增会话世代号并按需激活 `rankai-free` 模式。 */
export const setRankChordAuth = (params: {
  accessToken: string
  refreshToken: string
  expiresIn: number
  sessionId?: string | null
  user: RankChordAccountUser
  activate?: boolean
}) => {
  const prev = useSettings.getState()
  const expiresAt = Date.now() + Math.max(60, params.expiresIn || 900) * 1000
  const sessionId = params.sessionId ?? null
  const account: RankChordSession = {
    rcAccessToken: params.accessToken,
    rcRefreshToken: params.refreshToken,
    rcAccessExpiresAt: expiresAt,
    rcSessionId: sessionId,
    rcUser: params.user,
    rcRankaiApiKey: null,
    rcRankaiKeyId: null,
    rcDailyQuotaMode: 'unlimited',
    rcLoginId: createId(),
  }
  rankChordStorage.save(account)
  const shouldActivate = params.activate !== false
  if (shouldActivate) {
    write(KEYS.authMode, 'rankai-free')
  }
  const handled = prev.migrationPromptHandled || isLegacyWebView()
  if (shouldActivate && handled && !prev.migrationPromptHandled) {
    write(KEYS.migrationPromptHandled, 'true')
  }
  useSettings.setState({
    ...account,
    rcGeneration: prev.rcGeneration + 1,
    legacyRankAIFreeNotice: false,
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

/** 在同一 RankChord 用户会话内原地更新轮换后的 Access / Refresh 令牌对与过期时间。 */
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
  if (!nextUser?.id || nextUser.id !== prev.rcUser?.id || !params.accessToken || !params.refreshToken) {
    throw new Error('Invalid account refresh')
  }
  saveRankChordPatch({
    rcAccessToken: params.accessToken,
    rcRefreshToken: params.refreshToken,
    rcAccessExpiresAt: expiresAt,
    rcSessionId: sessionId,
    ...(nextUser ? { rcUser: nextUser } : {}),
  })
}

/** 更新当前已登录 RankChord 用户的个人档案字段（用户 ID 不一致时拒绝写入）。 */
export const updateRankChordUser = (user: RankChordAccountUser) => {
  if (!user.id || user.id !== useSettings.getState().rcUser?.id) {
    throw new Error('Account changed')
  }
  saveRankChordPatch({ rcUser: user })
}

/** 更新当前 RankChord 账号关联的个人托管 RankAI API Key 及配额模式。 */
export const setRankChordRankAIKey = (
  apiKey: string | null,
  keyId?: string | null,
  dailyQuotaMode?: string | null
) => {
  const cleanKey = apiKey?.trim() || null
  const cleanId = keyId?.trim() || null
  const patch: Partial<RankChordSession> = {
    rcRankaiApiKey: cleanKey,
    rcRankaiKeyId: cleanId,
  }
  if (typeof dailyQuotaMode === 'string' && dailyQuotaMode.trim()) {
    const mode = dailyQuotaMode.trim()
    patch.rcDailyQuotaMode = mode
  }
  saveRankChordPatch(patch)
}

/** 更新服务端下发的 RankAI 每日额度展示模式。 */
export const setRankChordDailyQuotaMode = (mode: string) => {
  const clean = mode.trim() || 'unlimited'
  if (useSettings.getState().rcDailyQuotaMode === clean) {
    return
  }
  saveRankChordPatch({ rcDailyQuotaMode: clean })
}

/** 退出当前 RankChord 账号登录，清空持久化凭据并递增世代号中止在途请求。 */
export const clearRankChordAuth = () => {
  if (!rankChordStorage.isCurrent()) {
    syncStoredRankChordSession()
    return
  }
  rankChordStorage.save(SIGNED_OUT)
  const state = useSettings.getState()
  useSettings.setState({
    ...SIGNED_OUT,
    rcGeneration: state.rcGeneration + 1,
    ...deactivate('rankai-free'),
  })
}

/** 在已登录 RankChord 账号的前提下激活 `rankai-free` 鉴权模式，未登录时返回 `false`。 */
export const enableRankAIFreeAuth = (): boolean => {
  if (!isRankChordSignedIn()) {
    return false
  }
  setAuthMode('rankai-free')
  return true
}

/** 显式切换并持久化当前激活的鉴权模式。 */
export const setAuthMode = (authMode: AuthMode) => {
  write(KEYS.authMode, authMode)
  useSettings.setState({ authMode, legacyRankAIFreeNotice: false })
}

/** 关闭旧版免登录 RankAI 升级提示；若当前仍未登录账号则同步回退至 `signed-out`。 */
export const dismissLegacyRankAIFreeNotice = () => {
  const state = useSettings.getState()
  if (state.legacyRankAIFreeNotice && !isRankChordSignedIn(state)) {
    setAuthMode('signed-out')
    return
  }
  useSettings.setState({ legacyRankAIFreeNotice: false })
}

/** 关闭首次登录后的历史对话迁移引导提示并标记为已处理。 */
export const dismissMigrationPrompt = () => {
  write(KEYS.migrationPromptHandled, 'true')
  useSettings.setState({ migrationPromptHandled: true, showMigrationPrompt: false })
}

/** 更新并持久化自定义 API 模式下的目标模型名称。 */
export const setApiModel = (apiModel: string) => {
  const previous = readApiProfile()
  if (!sameApiBinding(previous, observedApiProfile)) {
    syncStoredApiProfile()
    throw new Error('API configuration changed in another tab')
  }
  // 新格式只在单键 JSON 中读取模型；若仍写旧 KEYS.apiModel，刷新后模型会被旧快照覆盖。
  commitApiProfile({ ...previous, apiModel })
  observedApiProfile = readApiProfile()
  useSettings.setState({ apiModel })
}

/** 更新并持久化深度思考开关状态。 */
export const setThinking = (thinking: boolean) => {
  write(KEYS.thinking, String(thinking))
  useSettings.setState({ thinking })
}

/** 更新并持久化智能联网搜索开关状态。 */
export const setSearch = (search: boolean) => {
  write(KEYS.search, String(search))
  useSettings.setState({ search })
}

/** 更新并持久化侧边栏折叠收起状态。 */
export const setSiderCollapsed = (siderCollapsed: boolean) => {
  write(KEYS.siderCollapsed, String(siderCollapsed))
  useSettings.setState({ siderCollapsed })
}

/** 更新并持久化已获用户授权的平台自动记忆压缩渠道作用域。 */
export const setPlatformCompactionScope = (scope: string | null) => {
  write(KEYS.platformCompactionScope, scope)
  useSettings.setState({ platformCompactionScope: scope })
}

/** 计算当前渠道下是否启用首轮自动生成对话标题：未显式设置时仅对零额外请求开销的 DeepSeek 官方账号默认开启。 */
export const effectiveAutoGenerateTitle = (state: Settings = useSettings.getState()): boolean =>
  state.autoGenerateTitle ?? true

/** 更新并持久化首轮自动生成对话标题开关。 */
export const setAutoGenerateTitle = (autoGenerateTitle: boolean) => {
  write(KEYS.autoGenerateTitle, String(autoGenerateTitle))
  useSettings.setState({ autoGenerateTitle })
}

/** 更新并持久化是否向模型注入当前日期、星期与环境上下文开关。 */
export const setIncludeTimeContext = (includeTimeContext: boolean) => {
  write(KEYS.includeTimeContext, String(includeTimeContext))
  useSettings.setState({ includeTimeContext })
}

/** 更新并持久化模型单次回复最大输出 Token 上限（256–131072；传入 `null` 恢复跟随模型默认）。 */
export const setMaxOutputTokens = (value: number | null) => {
  const maxOutputTokens = normalizeMaxOutputTokens(value)
  write(KEYS.maxOutputTokens, maxOutputTokens === null ? null : String(maxOutputTokens))
  useSettings.setState({ maxOutputTokens })
}
