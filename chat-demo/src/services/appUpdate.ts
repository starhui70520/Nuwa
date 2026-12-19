/**
 * 模块职责：客户端版本读取、语义化版本号比较、远端发布源（`dl.rankchord.com`）新版本与历史更新日志查询、后台定时轮询与 Android 原生 APK 下载安装状态管理。
 * 调用链与依赖：在 `App.tsx` 挂载时通过 `startAppUpdateWatcher()` 启动后台守护；UI 层由 `AppUpdateModal.tsx` 与设置页「关于/检查更新」通过 `useAppUpdateStore`、`fetchReleaseHistory` 消费；Android 原生端调用 `DeepSeekMigration.getAppVersion` 与 `downloadAndInstallApk`。
 * 核心约束：
 * - `startAppUpdateWatcher` 自动后台探查仅在 Android 原生宿主（`isNativeAndroid()`）激活：冷启动即刻检查、切回前台按 10 分钟节流检查、前台运行每 30 分钟静默缓存不弹窗打断对话；
 * - 用户点击「暂不更新」关闭弹窗后对当前 `latestVersion` 记录 6 小时静默期（`DISMISS_SNOOZE_MS`），手动点击检查更新（`silent: false`）可穿透静默期；
 * - `compareVersions` 支持 `v` 前缀、不等长段号、预发布标签（正式版 > 预发布版）并忽略 `+build` 元数据，数值段去除前导零按十进制位数与字典序精确比较，不依赖易溢出的 `parseInt`。
 */
import { create } from 'zustand'
import { showToast } from '../components/base/toastState.js'
import { DeepSeekMigration, isNativeAndroid } from './nativeBridge.js'

const PORTAL_BASE_URL = 'https://dl.rankchord.com'
const PORTAL_RELEASES_URL = `${PORTAL_BASE_URL}/api/releases`
const LAST_AUTO_CHECK_KEY = 'nuwa_last_update_check_at'
const CACHED_UPDATE_KEY = 'nuwa_cached_pending_update'
const DISMISSED_UPDATE_KEY = 'nuwa_dismissed_update_prompt'
/** 运行期间定时探查间隔：30 分钟 */
const POLL_INTERVAL_MS = 30 * 60 * 1000
/** 切回前台时节流间隔：10 分钟 */
const RESUME_THROTTLE_MS = 10 * 60 * 1000
/** 用户点击“稍后再说”后，同一版本的静默期：6 小时 */
const DISMISS_SNOOZE_MS = 6 * 60 * 60 * 1000

/** 最新版本检查结果模型（含当前版本、远端最新版本、更新说明及 APK 直链）。 */
export type AppUpdateInfo = {
  currentVersion: string
  latestVersion: string
  hasUpdate: boolean
  notes: string
  releaseUrl: string
  apkUrl: string | null
}

/** 历史版本发布记录单条模型。 */
export type ReleaseHistoryItem = {
  id: string
  version: string
  changelog: string
  createdAt: string
}

type PortalReleaseItem = {
  id?: string
  platform?: string
  version?: string
  changelog?: string
  createdAt?: string
  published?: boolean
}

type PortalReleasesResponse = {
  latest?: {
    android?: PortalReleaseItem | null
  }
  releases?: PortalReleaseItem[]
}

/** 从构建注入的 meta 标签读取默认版本号 */
export const getWebAppVersion = (): string => {
  if (typeof document === 'undefined') {
    return '0.1.1'
  }
  return (
    document.querySelector('meta[name="application-version"]')?.getAttribute('content') || '0.1.1'
  )
}

/** 读取当前运行的客户端版本号（Android 原生优先读取 PackageInfo.versionName） */
export const getCurrentAppVersion = async (): Promise<string> => {
  if (isNativeAndroid()) {
    try {
      const info = await DeepSeekMigration.getAppVersion()
      if (info.versionName?.trim()) {
        return info.versionName.trim()
      }
    } catch {
      // 回退到 Web 注入版本
    }
  }
  return getWebAppVersion()
}

const normalizeVersion = (raw: string): string => raw.trim().replace(/^v/i, '')

const versionParts = (version: string) => {
  const raw = normalizeVersion(version).split('+')[0]
  const [, number = '0', label] = /^(\d+(?:\.\d+)*)(?:-?(.+))?$/.exec(raw) ?? []
  return { core: number.split('.'), pre: label?.split('.') ?? [] }
}

const comparePart = (a: string, b: string): number => {
  const numericA = /^\d+$/.test(a)
  const numericB = /^\d+$/.test(b)
  if (numericA !== numericB) {
    return numericA ? -1 : 1
  }
  const x = numericA ? a.replace(/^0+(?=\d)/, '') : a
  const y = numericB ? b.replace(/^0+(?=\d)/, '') : b
  if (numericA && x.length !== y.length) {
    return x.length > y.length ? 1 : -1
  }
  return x === y ? 0 : x > y ? 1 : -1
}

/** 兼容 v 前缀和短版本号。正式版高于预发布版，构建元数据不参与排序。 */
export const compareVersions = (a: string, b: string): number => {
  const left = versionParts(a)
  const right = versionParts(b)
  for (let i = 0; i < Math.max(left.core.length, right.core.length); i++) {
    const order = comparePart(left.core[i] ?? '0', right.core[i] ?? '0')
    if (order) {
      return order
    }
  }
  if (!left.pre.length || !right.pre.length) {
    return left.pre.length === right.pre.length ? 0 : left.pre.length ? -1 : 1
  }
  for (let i = 0; i < Math.min(left.pre.length, right.pre.length); i++) {
    const order = comparePart(left.pre[i], right.pre[i])
    if (order) {
      return order
    }
  }
  return Math.sign(left.pre.length - right.pre.length)
}

const fetchPortalReleases = async (): Promise<PortalReleasesResponse> => {
  const res = await fetch(PORTAL_RELEASES_URL, {
    headers: { Accept: 'application/json' },
    cache: 'no-store',
  })
  if (!res.ok) {
    throw new Error(`Portal releases API ${res.status}`)
  }
  return (await res.json()) as PortalReleasesResponse
}

/** 从官网 MinIO 发布服务查询最新版本 */
export const fetchLatestAppUpdate = async (): Promise<AppUpdateInfo> => {
  const currentVersion = normalizeVersion(await getCurrentAppVersion())
  const data = await fetchPortalReleases()
  const latest =
    data.latest?.android ??
    data.releases?.find((item) => item.platform === 'android' && item.published !== false) ??
    null

  if (!latest) {
    return {
      currentVersion,
      latestVersion: currentVersion,
      hasUpdate: false,
      notes: '',
      releaseUrl: PORTAL_BASE_URL,
      apkUrl: null,
    }
  }

  const latestVersion = normalizeVersion(latest.version || currentVersion)
  const apkUrl = latest.id
    ? `${PORTAL_BASE_URL}/api/releases/${encodeURIComponent(latest.id)}/download`
    : null

  return {
    currentVersion,
    latestVersion,
    hasUpdate: compareVersions(latestVersion, currentVersion) > 0,
    notes: (latest.changelog || '').trim(),
    releaseUrl: PORTAL_BASE_URL,
    apkUrl,
  }
}

/** 获取历史版本更新日志列表（按发布时间倒序） */
export const fetchReleaseHistory = async (): Promise<ReleaseHistoryItem[]> => {
  const data = await fetchPortalReleases()
  const list = (data.releases ?? []).filter(
    (item) => item.platform === 'android' && item.published !== false && item.version
  )
  return list.map((item, index) => ({
    id: item.id || `${item.version}-${index}`,
    version: normalizeVersion(item.version || ''),
    changelog: (item.changelog || '').trim(),
    createdAt: item.createdAt || '',
  }))
}

type AppUpdateState = {
  modalUpdate: AppUpdateInfo | null
  checking: boolean
  downloading: boolean
  progress: number
  closeModal: () => void
  checkForUpdates: (options?: { silent?: boolean; promptOnFound?: boolean }) => Promise<void>
  installUpdate: () => Promise<void>
}

const readCachedUpdate = (): AppUpdateInfo | null => {
  try {
    const raw = localStorage.getItem(CACHED_UPDATE_KEY)
    if (!raw) {
      return null
    }
    const parsed = JSON.parse(raw) as Partial<AppUpdateInfo>
    if (
      parsed &&
      typeof parsed.latestVersion === 'string' &&
      typeof parsed.currentVersion === 'string' &&
      parsed.hasUpdate
    ) {
      return {
        currentVersion: parsed.currentVersion,
        latestVersion: parsed.latestVersion,
        hasUpdate: true,
        notes: typeof parsed.notes === 'string' ? parsed.notes : '',
        releaseUrl: typeof parsed.releaseUrl === 'string' ? parsed.releaseUrl : PORTAL_BASE_URL,
        apkUrl: typeof parsed.apkUrl === 'string' ? parsed.apkUrl : null,
      }
    }
  } catch {
    // 忽略损坏缓存
  }
  return null
}

const writeCachedUpdate = (info: AppUpdateInfo | null): void => {
  try {
    if (info && info.hasUpdate) {
      localStorage.setItem(CACHED_UPDATE_KEY, JSON.stringify(info))
    } else {
      localStorage.removeItem(CACHED_UPDATE_KEY)
    }
  } catch {
    // 忽略存储受限
  }
}

const isVersionSnoozed = (version: string): boolean => {
  try {
    const raw = localStorage.getItem(DISMISSED_UPDATE_KEY)
    if (!raw) {
      return false
    }
    const parsed = JSON.parse(raw) as { version?: string; at?: number }
    if (
      parsed.version === normalizeVersion(version) &&
      typeof parsed.at === 'number' &&
      Date.now() - parsed.at < DISMISS_SNOOZE_MS
    ) {
      return true
    }
  } catch {
    // 忽略存储受限
  }
  return false
}

const markVersionDismissed = (version: string): void => {
  try {
    localStorage.setItem(
      DISMISSED_UPDATE_KEY,
      JSON.stringify({ version: normalizeVersion(version), at: Date.now() })
    )
  } catch {
    // 忽略存储受限
  }
}

/** 应用更新弹窗、后台检查与 Android APK 下载进度全局 Zustand Store。 */
export const useAppUpdateStore = create<AppUpdateState>((set, get) => ({
  modalUpdate: null,
  checking: false,
  downloading: false,
  progress: 0,

  closeModal: () => {
    const { downloading, modalUpdate } = get()
    if (!downloading) {
      if (modalUpdate) {
        markVersionDismissed(modalUpdate.latestVersion)
      }
      set({ modalUpdate: null, progress: 0 })
    }
  },

  checkForUpdates: async ({ silent = false, promptOnFound = true } = {}) => {
    if (get().checking) {
      return
    }
    set({ checking: true })
    try {
      const info = await fetchLatestAppUpdate()
      try {
        localStorage.setItem(LAST_AUTO_CHECK_KEY, String(Date.now()))
      } catch {
        // 忽略存储受限
      }
      if (info.hasUpdate) {
        writeCachedUpdate(info)
        const shouldPrompt =
          !silent || (promptOnFound && !isVersionSnoozed(info.latestVersion) && !get().modalUpdate)
        if (shouldPrompt) {
          set({ modalUpdate: info })
        }
      } else {
        writeCachedUpdate(null)
        if (!silent) {
          showToast({ key: 'updateAlreadyLatest' })
        }
      }
    } catch {
      if (!silent) {
        showToast({ key: 'updateCheckFailed', type: 'error' })
      }
    } finally {
      set({ checking: false })
    }
  },

  installUpdate: async () => {
    const update = get().modalUpdate
    if (!update || get().downloading) {
      return
    }

    if (!isNativeAndroid() || !update.apkUrl) {
      window.open(update.apkUrl || update.releaseUrl, '_blank', 'noopener,noreferrer')
      set({ modalUpdate: null })
      return
    }

    set({ downloading: true, progress: 0 })
    const onProgress = (event: Event) => {
      const detail = (event as CustomEvent<{ progress?: number }>).detail
      if (typeof detail?.progress === 'number' && Number.isFinite(detail.progress)) {
        set({ progress: Math.max(0, Math.min(100, Math.round(detail.progress))) })
      }
    }
    window.addEventListener('dsapp:update-progress', onProgress)

    try {
      const result = await DeepSeekMigration.downloadAndInstallApk({ url: update.apkUrl })
      if (result.needsInstallPermission) {
        showToast({ key: 'updatePermissionRequired' })
      } else if (result.started) {
        showToast({ key: 'updateDownloadStarted' })
        set({ modalUpdate: null })
      }
    } catch {
      showToast({ key: 'updateDownloadFailed', type: 'error' })
    } finally {
      window.removeEventListener('dsapp:update-progress', onProgress)
      set({ downloading: false, progress: 0 })
    }
  },
}))

/** 若本地已有探查到的新版本且未被静默忽略，进入应用时直接弹窗提示 */
const promptCachedUpdateIfNeeded = async (): Promise<void> => {
  const cached = readCachedUpdate()
  if (!cached || isVersionSnoozed(cached.latestVersion)) {
    return
  }
  const currentVersion = normalizeVersion(await getCurrentAppVersion())
  if (compareVersions(cached.latestVersion, currentVersion) <= 0) {
    writeCachedUpdate(null)
    return
  }
  const state = useAppUpdateStore.getState()
  if (!state.modalUpdate && !state.downloading) {
    useAppUpdateStore.setState({
      modalUpdate: { ...cached, currentVersion },
    })
  }
}

const getLastAutoCheckAt = (): number => {
  try {
    const raw = localStorage.getItem(LAST_AUTO_CHECK_KEY)
    const parsed = raw ? Number.parseInt(raw, 10) : 0
    return Number.isFinite(parsed) ? parsed : 0
  } catch {
    return 0
  }
}

/**
 * 启动应用更新定时探查与进入前台提示：
 * - 冷启动进入应用时：先展示已探查到的待更新版本，并立即静默拉取最新一次；
 * - 切回前台（native-resume / visibilitychange）时：若有待更新版本直接提示，距上次探查满 10 分钟则重新探查；
 * - 运行期间每 30 分钟后台静默探查一次并缓存，不打断当前对话，下次进入/切回应用时提示。
 */
export const startAppUpdateWatcher = (): (() => void) => {
  if (!isNativeAndroid()) {
    return () => {}
  }

  // 1. 冷启动进入应用：优先提示上次探查缓存的新版本，并立即做一次最新探查
  void promptCachedUpdateIfNeeded().then(() => {
    void useAppUpdateStore.getState().checkForUpdates({ silent: true, promptOnFound: true })
  })

  // 2. 切回应用前台时：有待更新则提示；距上次探查超过节流窗口则顺便探查
  const onEnterApp = () => {
    if (typeof document !== 'undefined' && document.visibilityState === 'hidden') {
      return
    }
    void promptCachedUpdateIfNeeded()
    if (Date.now() - getLastAutoCheckAt() >= RESUME_THROTTLE_MS) {
      void useAppUpdateStore.getState().checkForUpdates({ silent: true, promptOnFound: true })
    }
  }

  const onVisibilityChange = () => {
    if (document.visibilityState === 'visible') {
      onEnterApp()
    }
  }

  window.addEventListener('dsapp:native-resume', onEnterApp)
  document.addEventListener('visibilitychange', onVisibilityChange)

  // 3. 运行期间定时探查（30 分钟一次，仅缓存不打断当前操作，进入/切回应用时弹出提示）
  const timer = window.setInterval(() => {
    if (document.visibilityState === 'visible') {
      void useAppUpdateStore.getState().checkForUpdates({ silent: true, promptOnFound: false })
    }
  }, POLL_INTERVAL_MS)

  return () => {
    window.clearInterval(timer)
    window.removeEventListener('dsapp:native-resume', onEnterApp)
    document.removeEventListener('visibilitychange', onVisibilityChange)
  }
}
