/**
 * @fileoverview 跨端原生宿主桥接契约（Capacitor Android / iOS `DeepSeekMigration` 插件与 HarmonyOS `window.__NUWA_HARMONY__`）。
 *
 * 模块职责：
 * - 集中声明 Capacitor `DeepSeekMigration` 原生插件的全部 RPC 接口类型（一键导出浏览器、平台授权、ASR/TTS、APK 更新、流式后台保活、Android 原生会话保险库、流式 ZIP 导出、iCloud 备份、最近相册及免 CORS 代理请求）；
 * - 提供运行环境探测（`isNativeAndroid`、`isNativeIos`、`isLegacyWebView`）、流式防休眠开关及 Android 原生保险库（Native Vault）CRUD 封装；
 * - 定义 HarmonyOS WebView 注入的语音识别与语音合成桥接协议及递增请求 ID 生成器。
 *
 * 调用链与依赖：
 * - 上游：`services/chat/*`、`services/speech/*`、`services/api/*`、`services/settings.ts`、`services/externalLink.ts`、`services/errorLog.ts`；
 * - 下游：`@capacitor/core`（`Capacitor`、`registerPlugin`）。
 *
 * 核心约束：
 * - 原生保险库镜像写入（`saveSessionToNativeVault`）与流保活（`setNativeStreamKeepAlive`）为尽力而为的旁路增强，异常必须静默吞掉不得阻断 Web 主流程；
 * - 原生保险库删除与清空（`deleteSessionFromNativeVault` / `clearNativeVaultSessions`）则必须校验原生端返回的 `{ deleted: true }` 明确确认回执，未确认时抛错以便上层保留 `vaultDeletes` 墓碑防止旧会话诈尸恢复。
 */
import { Capacitor, registerPlugin } from '@capacitor/core'

/** Capacitor `DeepSeekMigration` 原生插件完整方法签名定义。 */
export type DeepSeekMigrationPlugin = {
  openExportBrowser: (options?: {
    clearSession?: boolean
    forceReExport?: boolean
  }) => Promise<{ filePath?: string; fileName?: string; exportId?: string } | undefined>
  consumePendingExport: (options?: { excludeExportIds?: string[] }) => Promise<{
    hasPending: boolean
    filePath?: string
    fileName?: string
    exportId?: string
  }>
  clearPendingExport: (options: { filePath: string; exportId?: string }) =>
    Promise<{ cleared: boolean; hasPending?: boolean } | undefined>
  startPlatformAuth: () => Promise<{ token?: string; accountLabel?: string | null } | undefined>
  consumePendingPlatformAuth: () => Promise<{
    hasPending: boolean
    token?: string
    accountLabel?: string
  }>
  logoutPlatformAuth: (options: { token: string }) => Promise<void>
  ensureMicrophonePermission: () => Promise<{ granted: boolean }>
  startSpeechRecognition: (options: { locale: string }) => Promise<void>
  stopSpeechRecognition: () => Promise<{ text: string }>
  cancelSpeechRecognition: () => Promise<void>
  getAppVersion: () => Promise<{ versionName: string; versionCode: number }>
  downloadAndInstallApk: (options: { url: string }) => Promise<{
    started: boolean
    needsInstallPermission?: boolean
  }>
  speakText: (options: { text: string; locale: string; voice?: string }) => Promise<{
    utteranceId: string
  }>
  stopSpeaking: () => Promise<void>
  updateReadAloudNotification: (options: { line: string }) => Promise<void>
  clearReadAloudNotification: () => Promise<void>
  setSystemBarsStyle: (options: { dark: boolean }) => Promise<void>
  setStreamKeepAlive: (options: { active: boolean }) => Promise<void>
  vaultSaveSession: (options: { id: string; json: string }) => Promise<void>
  vaultDeleteSession: (options: { id: string }) => Promise<{ deleted: boolean } | undefined>
  vaultClearSessions: () => Promise<{ deleted: boolean } | undefined>
  vaultListSessionIds: () => Promise<{ ids: string[] }>
  vaultReadSession: (options: { id: string }) => Promise<{ json?: string }>
  getSpeechEngineInfo: () => Promise<{
    brand: string
    osLabel: string
    isHyperOs: boolean
    isFlyme?: boolean
    asrEngine: string
    asrLabel: string
    ttsEngine: string
    ttsLabel: string
  }>
  openSystemTtsSettings: () => Promise<void>
  prepareExternalUrls: (options: { urls: string[] }) => Promise<void>
  openExternalUrl: (options: { url: string; dark?: boolean }) => Promise<void>
  openQQGroup: (options: { groupNumber: string }) => Promise<{ opened: boolean }>
  saveFileToDocuments: (options: {
    name: string
    data: string
    mode?: 'save' | 'share'
  }) => Promise<{ presented: boolean; savedPath?: string }>
  exportZipBegin: (options: {
    name: string
    mode?: 'save' | 'share'
  }) => Promise<{ exportId: string }>
  exportZipOpenEntry: (options: {
    exportId: string
    entryName: string
    compress?: boolean
  }) => Promise<void>
  exportZipWriteChunk: (options: {
    exportId: string
    dataBase64?: string
    dataUtf8?: string
  }) => Promise<void>
  exportZipCloseEntry: (options: { exportId: string }) => Promise<void>
  exportZipFinish: (options: {
    exportId: string
  }) => Promise<{ presented: boolean; savedPath?: string }>
  exportZipAbort: (options: { exportId: string }) => Promise<void>
  icloudStatus: () => Promise<{ available: boolean }>
  icloudBackupNow: (options: { name: string; data: string }) => Promise<{ path: string }>
  fetchShareContent: (options: { shareId: string }) => Promise<{ status: number; body: string }>
  downloadRemoteFile: (options: { url: string }) => Promise<{
    status: number
    filePath: string
    fileName: string
    contentType: string
    finalUrl: string
  }>
  cleanupRemoteFile?: (options: { filePath: string }) => Promise<void>
  getRecentPhotos: (options?: { limit?: number; requestPermission?: boolean }) => Promise<{
    permission: 'granted' | 'denied'
    items: Array<{
      id: string
      name: string
      mimeType: string
      thumbnail: string
    }>
  }>
  readRecentPhoto: (options: { id: string }) => Promise<{
    name: string
    mimeType: string
    data: string
  }>
  getDeviceDisplayName: () => Promise<{
    deviceName: string
    platform: string
  }>
  rankChordRequest: (options: {
    url: string
    method?: string
    headers?: Record<string, string>
    body?: string
    bodyBase64?: string
    responseBase64?: boolean
  }) => Promise<{
    status: number
    body: string
    bodyBase64?: string
    contentType: string
  }>
}

/** 注册后的 Capacitor `DeepSeekMigration` 原生插件单例。 */
export const DeepSeekMigration = registerPlugin<DeepSeekMigrationPlugin>('DeepSeekMigration')

/** 判断当前是否运行于 Capacitor Android 原生宿主内。 */
export const isNativeAndroid = (): boolean =>
  Capacitor.isNativePlatform() && Capacitor.getPlatform() === 'android'

/** 判断当前是否运行于 Capacitor iOS 原生宿主内。 */
export const isNativeIos = (): boolean =>
  Capacitor.isNativePlatform() && Capacitor.getPlatform() === 'ios'

/** 在流式回复或上下文整理期间通知原生层开启/关闭后台保活与防休眠 */
export const setNativeStreamKeepAlive = (active: boolean): void => {
  if (!isNativeAndroid() && !isNativeIos()) {
    return
  }
  void DeepSeekMigration.setStreamKeepAlive({ active }).catch(() => {})
}

/** Android 原生沙盒会话保险库：异步镜像写入，抵御 WebView IndexedDB 损坏或配额驱逐 */
export const saveSessionToNativeVault = (id: string, json: string): void => {
  if (!isNativeAndroid() || !id || !json) {
    return
  }
  void DeepSeekMigration.vaultSaveSession({ id, json }).catch(() => {})
}

/** 从 Android 原生保险库删除指定会话文件；原生层未明确返回 `deleted: true` 时抛错触发墓碑重试机制。 */
export const deleteSessionFromNativeVault = async (id: string): Promise<void> => {
  if (!isNativeAndroid() || !id) {
    return
  }
  if (!(await DeepSeekMigration.vaultDeleteSession({ id }))?.deleted) {
    throw new Error('Native vault deletion was not confirmed')
  }
}

/** 清空 Android 原生保险库中的全部会话备份文件；未收到明确确认回执时抛错。 */
export const clearNativeVaultSessions = async (): Promise<void> => {
  if (isNativeAndroid() && !(await DeepSeekMigration.vaultClearSessions())?.deleted) {
    throw new Error('Native vault cleanup was not confirmed')
  }
}

/** 列出 Android 原生保险库中现存的全部会话 ID（异常时降级返回空数组）。 */
export const listNativeVaultSessionIds = async (): Promise<string[]> => {
  if (!isNativeAndroid()) {
    return []
  }
  try {
    const res = await DeepSeekMigration.vaultListSessionIds()
    return Array.isArray(res?.ids) ? res.ids.filter((id): id is string => typeof id === 'string') : []
  } catch {
    return []
  }
}

/** 读取 Android 原生保险库中指定会话的原始 JSON 字符串（不存在或异常时返回 `null`）。 */
export const readSessionFromNativeVault = async (id: string): Promise<string | null> => {
  if (!isNativeAndroid() || !id) {
    return null
  }
  try {
    const res = await DeepSeekMigration.vaultReadSession({ id })
    return typeof res?.json === 'string' && res.json.length > 0 ? res.json : null
  } catch {
    return null
  }
}

const MIN_MODERN_WEBVIEW_CHROME_MAJOR = 80

/** 从浏览器 `navigator.userAgent` 提取 Chromium 内核主版本号（非 Chromium 内核返回 `null`）。 */
export const getChromeMajorVersion = (): number | null => {
  if (typeof navigator === 'undefined') {
    return null
  }
  const match = navigator.userAgent.match(/Chrome\/(\d+)/)
  if (!match) {
    return null
  }
  const major = Number.parseInt(match[1], 10)
  return Number.isFinite(major) ? major : null
}

/** 检测是否为不支持 DeepSeek 官方现代网页（如登录/一键迁移）的老版本 WebView */
export const isLegacyWebView = (): boolean => {
  const major = getChromeMajorVersion()
  return major !== null && major < MIN_MODERN_WEBVIEW_CHROME_MAJOR
}

/** HarmonyOS 宿主注入的全局语音识别（ASR）与语音朗读（TTS）桥接对象接口。 */
export type HarmonySpeechBridge = {
  startSpeechRecognition?: (id: string, locale: string) => void
  stopSpeechRecognition?: (id: string) => void
  cancelSpeechRecognition?: (id: string) => void
  speakText?: (id: string, text: string, locale: string) => void
  stopSpeaking?: (id: string) => void
}

/** HarmonyOS 原生语音识别错误分类码。 */
export type HarmonyAsrError = 'permission-denied' | 'unavailable' | 'failed'
/** HarmonyOS 原生语音识别状态自定义事件载荷。 */
export type HarmonyAsrEvent =
  | { id: string; state: 'started' }
  | { id: string; state: 'done'; text?: string }
  | { id: string; state: 'error'; code?: HarmonyAsrError }

/** HarmonyOS 原生语音朗读状态自定义事件载荷。 */
export type HarmonyTtsEvent = { id: string; state: 'playing' | 'done' | 'error' }

/** 获取当前宿主注入的 HarmonyOS 语音桥接对象（非 HarmonyOS 环境返回 `undefined`）。 */
export const getHarmonySpeechBridge = (): HarmonySpeechBridge | undefined =>
  typeof window === 'undefined' ? undefined : window.__NUWA_HARMONY__

let nextHarmonySpeechId = 0
/** 生成单调唯一的时间戳前缀 HarmonyOS 语音调用会话 ID。 */
export const createHarmonySpeechId = (): string => `${Date.now()}-${++nextHarmonySpeechId}`
