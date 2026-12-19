/**
 * @fileoverview 客户端运行异常日志环形缓冲、敏感凭据脱敏与用户问题诊断上报服务。
 *
 * 模块职责：
 * - 维护持久化于 `localStorage`（上限 150 条）的应用错误/警告/关键链路日志环形缓冲区；
 * - 全局拦截 `window.error`、`unhandledrejection`、`console.error` 与 `console.warn`，对常见 API Key / Bearer Token 执行正则脱敏后落盘；
 * - 采集应用版本、运行平台（Web / Android / iOS / HarmonyOS）、屏幕视口、网络与当前协议模式等非隐私设备画像，随用户反馈单提交至诊断接口。
 *
 * 调用链与依赖：
 * - 上游：应用启动入口（`setupErrorLogging`）、各业务模块（`recordAppLog`）及设置页「问题反馈 / 错误日志」弹窗（`getAppLogs`、`clearAppLogs`、`submitIssueReport`）；
 * - 下游：`./appUpdate.js`（`getCurrentAppVersion`）、`./nativeBridge.js`、`./settings.js`。
 *
 * 核心约束：
 * - 日志读写全程包裹 `try / catch`，在隐私无痕模式或 `localStorage` 配额耗尽时自动降级为纯内存缓冲，绝不反向抛错干扰主业务或引发 `console.error` 递归死循环。
 */
import { getCurrentAppVersion } from './appUpdate.js'
import { isNativeAndroid, isNativeIos } from './nativeBridge.js'
import { useSettings } from './settings.js'

const STORAGE_KEY = 'nuwa:error-logs-v1'
const MAX_LOGS = 150
const REPORT_API_URL = 'https://dl.rankchord.com/api/reports'

/** 应用诊断日志级别。 */
export type AppLogLevel = 'error' | 'warn' | 'info'

/** 单条应用诊断日志记录结构。 */
export type AppLogEntry = {
  ts: string
  level: AppLogLevel
  source: string
  message: string
  detail?: string
}

/** 问题上报时附带的设备运行环境与当前协议配置画像。 */
export type AppDeviceInfo = {
  appVersion: string
  platform: string
  userAgent: string
  language: string
  screen: string
  viewport: string
  online: boolean
  timezone: string
  apiProtocol: string
  authMode: string
}

/** 问题反馈单提交成功后的服务端回执（受理编号与创建时间）。 */
export type IssueReportResult = {
  code: string
  createdAt: string
}

/** 问题反馈弹窗预设的故障分类选项。 */
export const ISSUE_TYPE_OPTIONS = [
  '页面白屏或闪退',
  '对话报错 / 无法回复',
  '语音或朗读异常',
  '一键导入记录失败',
  '文件 / 图片上传失败',
  '界面显示或排版异常',
  '其他问题',
] as const

const SECRET_KEY_NAMES =
  'x-api-key|x-goog-api-key|x-dsh-auth-token|apiKey|dshToken|access_token|refresh_token|rcAccessToken|rcRefreshToken|rcRankaiApiKey'

/** 对日志与诊断反馈文本执行敏感凭据脱敏（覆盖 sk-/chd_/Gemini AIza/URL key=/Bearer/OAuth 令牌）。 */
export const sanitizeLogText = (input: string, maxLen = 1000): string => {
  const masked = input
    .replace(/sk-[a-zA-Z0-9_-]{8,}/g, 'sk-***')
    .replace(/chd_[a-zA-Z0-9_-]{8,}/g, 'chd_***')
    .replace(/AIza[0-9A-Za-z_-]{30,}/g, 'AIza***')
    .replace(/([?&]key=)[^&\s"'#]+/gi, '$1***')
    .replace(/Bearer\s+[a-zA-Z0-9._~+/=-]{8,}/gi, 'Bearer ***')
    .replace(
      new RegExp(`(["']?(?:${SECRET_KEY_NAMES})["']?\\s*[:=]\\s*)(["'])[^"']*\\2`, 'gi'),
      '$1$2***$2'
    )
    .replace(
      new RegExp(`\\b(${SECRET_KEY_NAMES})(\\s*[:=]\\s*)[^\\s"',}&]+`, 'gi'),
      '$1$2***'
    )
  return masked.length > maxLen ? `${masked.slice(0, maxLen)}…` : masked
}

const sanitizeText = sanitizeLogText

const formatArg = (arg: unknown): string => {
  if (arg instanceof Error) {
    return `${arg.name}: ${arg.message}`
  }
  if (typeof arg === 'string') {
    return arg
  }
  try {
    return JSON.stringify(arg)
  } catch {
    return String(arg)
  }
}

let logsBuffer: AppLogEntry[] = []
let loaded = false
let installed = false

const loadBuffer = () => {
  if (loaded) {
    return
  }
  loaded = true
  try {
    const raw = localStorage.getItem(STORAGE_KEY)
    if (!raw) {
      return
    }
    const parsed: unknown = JSON.parse(raw)
    if (Array.isArray(parsed)) {
      logsBuffer = parsed
        .filter((item): item is AppLogEntry => Boolean(item && typeof item === 'object'))
        .slice(-MAX_LOGS)
    }
  } catch {
    logsBuffer = []
  }
}

const saveBuffer = () => {
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(logsBuffer.slice(-MAX_LOGS)))
  } catch {
    // 忽略 localStorage 满或隐私模式异常
  }
}

/** 记录一条脱敏后的应用诊断日志并同步写入环形持久化缓冲区。 */
export const recordAppLog = (
  level: AppLogLevel,
  source: string,
  message: string,
  detail?: string
): void => {
  loadBuffer()
  const entry: AppLogEntry = {
    ts: new Date().toISOString(),
    level,
    source: sanitizeText(source, 80),
    message: sanitizeText(message, 800),
    detail: detail ? sanitizeText(detail, 2500) : undefined,
  }
  logsBuffer.push(entry)
  if (logsBuffer.length > MAX_LOGS) {
    logsBuffer = logsBuffer.slice(-MAX_LOGS)
  }
  saveBuffer()
}

/** 读取当前缓冲区的全部应用诊断日志浅拷贝副本。 */
export const getAppLogs = (): AppLogEntry[] => {
  loadBuffer()
  return [...logsBuffer]
}

/** 清空内存与 `localStorage` 中的全部应用诊断日志。 */
export const clearAppLogs = (): void => {
  logsBuffer = []
  loaded = true
  try {
    localStorage.removeItem(STORAGE_KEY)
  } catch {
    // ignore
  }
}

/** 安装全局未捕获异常、Promise 拒绝及 `console.error` / `console.warn` 拦截钩子（幂等单次生效）。 */
export const setupErrorLogging = (): void => {
  if (installed || typeof window === 'undefined') {
    return
  }
  installed = true
  loadBuffer()

  window.addEventListener('error', (event) => {
    const err = event.error instanceof Error ? event.error : null
    const msg = event.message || err?.message || 'Uncaught window error'
    const loc = event.filename ? `${event.filename}:${event.lineno}:${event.colno}` : ''
    const detail = [loc, err?.stack].filter(Boolean).join('\n') || undefined
    recordAppLog('error', 'window.error', msg, detail)
  })

  window.addEventListener('unhandledrejection', (event) => {
    const reason = event.reason
    const msg = reason instanceof Error ? `${reason.name}: ${reason.message}` : formatArg(reason)
    const detail = reason instanceof Error ? reason.stack : undefined
    recordAppLog('error', 'unhandledrejection', msg, detail)
  })

  // oxlint-disable-next-line no-console
  const origError = console.error.bind(console)
  // oxlint-disable-next-line no-console
  console.error = (...args: unknown[]) => {
    try {
      const msg = args.map(formatArg).join(' ')
      const firstErr = args.find((a): a is Error => a instanceof Error)
      recordAppLog('error', 'console.error', msg, firstErr?.stack)
    } catch {
      // ignore
    }
    origError(...args)
  }

  // oxlint-disable-next-line no-console
  const origWarn = console.warn.bind(console)
  // oxlint-disable-next-line no-console
  console.warn = (...args: unknown[]) => {
    try {
      const msg = args.map(formatArg).join(' ')
      recordAppLog('warn', 'console.warn', msg)
    } catch {
      // ignore
    }
    origWarn(...args)
  }
}

const detectPlatformName = (): string => {
  if (isNativeAndroid()) {
    return 'android'
  }
  if (isNativeIos()) {
    return 'ios'
  }
  if (typeof window !== 'undefined' && window.__NUWA_HARMONY__) {
    return 'harmony'
  }
  return 'web'
}

/** 异步采集当前客户端版本号、系统平台、屏幕/视口尺寸、时区与当前鉴权协议模式。 */
export const collectDeviceInfo = async (): Promise<AppDeviceInfo> => {
  const appVersion = await getCurrentAppVersion()
  const settings = useSettings.getState()
  const dpr = typeof window !== 'undefined' ? window.devicePixelRatio || 1 : 1
  const screen =
    typeof window !== 'undefined' && window.screen
      ? `${window.screen.width}x${window.screen.height}@${dpr.toFixed(2)}`
      : 'unknown'
  const viewport =
    typeof window !== 'undefined' ? `${window.innerWidth}x${window.innerHeight}` : 'unknown'
  let timezone = 'unknown'
  try {
    timezone = Intl.DateTimeFormat().resolvedOptions().timeZone || 'unknown'
  } catch {
    // ignore
  }

  return {
    appVersion,
    platform: detectPlatformName(),
    userAgent: typeof navigator !== 'undefined' ? navigator.userAgent : 'unknown',
    language: typeof navigator !== 'undefined' ? navigator.language : 'unknown',
    screen,
    viewport,
    online: typeof navigator !== 'undefined' ? navigator.onLine : true,
    timezone,
    apiProtocol: settings.apiProtocol,
    authMode: settings.authMode,
  }
}

/** 向诊断后端提交用户问题反馈单（可按用户意愿决定是否附带设备环境信息与本地日志）。 */
export const submitIssueReport = async (params: {
  issueType: string
  description: string
  contact?: string
  includeLogs?: boolean
}): Promise<IssueReportResult> => {
  const includeDiagnostics = params.includeLogs !== false
  const deviceInfo = includeDiagnostics ? await collectDeviceInfo() : undefined
  const logs = includeDiagnostics
    ? getAppLogs().map((entry) => ({
        ...entry,
        source: sanitizeText(entry.source, 80),
        message: sanitizeText(entry.message, 800),
        ...(entry.detail ? { detail: sanitizeText(entry.detail, 2500) } : {}),
      }))
    : []

  const response = await fetch(REPORT_API_URL, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({
      issueType: sanitizeText(params.issueType.trim(), 120),
      description: sanitizeText(params.description.trim(), 4000),
      contact: params.contact?.trim() ? sanitizeText(params.contact.trim(), 200) : undefined,
      ...(deviceInfo ? { deviceInfo } : {}),
      logs,
    }),
  })

  let data: { code?: string; createdAt?: string; error?: string } = {}
  try {
    data = (await response.json()) as typeof data
  } catch {
    // ignore non-json
  }

  if (!response.ok || !data.code) {
    throw new Error(data.error || `上报失败（HTTP ${response.status}）`)
  }

  return {
    code: data.code,
    createdAt: data.createdAt || new Date().toISOString(),
  }
}
