import { Capacitor } from '@capacitor/core'
import { showToast } from '../../components/base/toastState.js'
import { checkPendingAndroidPlatformAuth, handleWebOAuthCallback } from '../api/dshAuth.js'
import { recordAppLog } from '../errorLog.js'
import { DeepSeekMigration, isNativeAndroid, isNativeIos } from '../nativeBridge.js'
import { setDeepSeekAccountAuth } from '../settings.js'
import { BackupError, importHistory, importHistoryFromBytes } from './backup.js'
import { PendingMigration } from './pendingMigration.js'

export { isNativeAndroid }

declare global {
  interface Window {
    __DSAPP_IMPORT_ZIP__?: (data: File | Uint8Array | ArrayBuffer, name?: string) => Promise<number>
    __NUWA_IMPORT_BASE64__?: (base64Data: string, name?: string) => Promise<number>
  }
}

const importFailureReason = (error: unknown) => {
  if (error instanceof BackupError) {
    return 'invalid-archive'
  }
  if (error instanceof Error && error.name === 'QuotaExceededError') {
    return 'storage-full'
  }
  if (error instanceof Error && /already in progress/i.test(error.message)) {
    return 'busy'
  }
  return 'import-failed'
}

/** 扩展只能凭持久化结果确认导入；无任务 ID 的旧入口仍可使用。 */
export const receiveZipMessage = async (
  event: MessageEvent,
  importZip = runZipImport
): Promise<void> => {
  if (event.source !== window || event.origin !== window.location.origin) {
    return
  }
  const data = event.data as {
    type?: string
    payload?: File | Uint8Array | ArrayBuffer
    name?: string
    requestId?: string
  } | null
  if (data?.type !== 'dsapp:import-zip') {
    return
  }
  const requestId = data.requestId
  if (
    requestId !== undefined &&
    (typeof requestId !== 'string' ||
      !/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(requestId))
  ) {
    return
  }
  const respond = (
    outcome: { ok: true; importedCount: number } | { ok: false; reason: string }
  ) => {
    if (requestId) {
      window.postMessage({ type: 'dsapp:import-result', requestId, ...outcome }, event.origin)
    }
  }
  if (
    !(
      data.payload instanceof File ||
      data.payload instanceof Uint8Array ||
      data.payload instanceof ArrayBuffer
    )
  ) {
    respond({ ok: false, reason: 'invalid-archive' })
    return
  }
  try {
    const importedCount = await importZip(
      data.payload,
      typeof data.name === 'string' ? data.name : undefined
    )
    respond({ ok: true, importedCount })
  } catch (error) {
    respond({ ok: false, reason: importFailureReason(error) })
  }
}

export const runZipImport = async (
  input: File | Uint8Array | ArrayBuffer,
  name?: string
): Promise<number> => {
  try {
    const count =
      input instanceof File ? await importHistory(input) : await importHistoryFromBytes(input, name)
    showToast(
      count === 1 ? { key: 'historyImportedOne' } : { key: 'historyImported', params: { count } }
    )
    return count
  } catch (error) {
    const reason = importFailureReason(error)
    recordAppLog('error', 'migration', 'ZIP import failed (' + reason + ')')
    ;(window as Window & { __NUWA_LAST_IMPORT_ERR__?: string }).__NUWA_LAST_IMPORT_ERR__ = reason
    showToast({
      key: error instanceof BackupError ? error.key : 'historyImportFailed',
      type: 'error',
    })
    throw error
  }
}

const nativeMigration = new PendingMigration(
  DeepSeekMigration,
  async (path) => {
    const response = await fetch(Capacitor.convertFileSrc(path), { cache: 'no-store' })
    if (!response.ok) {
      throw new Error('Pending export read failed')
    }
    return response.arrayBuffer()
  },
  runZipImport,
  (issue) => {
    recordAppLog('warn', 'migration', issue)
    showToast({
      key: issue === 'cleanup' ? 'migrationCleanupPending' : 'historyImportFailed',
      type: 'error',
    })
  }
)

export const hasDeferredMigration = nativeMigration.hasDeferred
export const subscribeDeferredMigration = nativeMigration.subscribe

const checkNativeMigration = async (retry: boolean): Promise<void> => {
  if (!isNativeAndroid() && !isNativeIos()) {
    return
  }
  try {
    await (retry ? nativeMigration.retryDeferred() : nativeMigration.check())
  } catch (error) {
    if (error instanceof BackupError) {
      showToast({ key: 'migrationDeferred', type: 'error' })
    }
    throw error
  }
}

/** 两端原生壳共享处理流程，保留既有调用方使用的入口名。 */
export const checkPendingAndroidMigration = () => checkNativeMigration(false)
export const retryDeferredMigration = () => checkNativeMigration(true)

/** 绑定跨端导入与登录桥接（桌面端 Tauri / 移动端 Capacitor / 浏览器插件统一入口） */
export const bindMigrationBridge = (): (() => void) => {
  window.__DSAPP_IMPORT_ZIP__ = (data, name) => runZipImport(data, name)
  window.__NUWA_IMPORT_BASE64__ = (base64Data, name) => {
    const binary = atob(base64Data)
    const bytes = new Uint8Array(binary.length)
    for (let i = 0; i < binary.length; i++) {
      bytes[i] = binary.charCodeAt(i)
    }
    return runZipImport(bytes, name)
  }

  const handleMessage = (event: MessageEvent) => {
    void receiveZipMessage(event)
  }

  const handleVisibility = () => {
    if (document.visibilityState === 'visible') {
      void checkPendingAndroidPlatformAuth().catch(() => {})
      void checkPendingAndroidMigration().catch(() => {})
    }
  }

  const handleNativeResume = () => {
    void checkPendingAndroidPlatformAuth().catch(() => {})
    void checkPendingAndroidMigration().catch(() => {})
  }

  const handleHarmonyAuth = (event: Event) => {
    const detail = (event as CustomEvent<{ token?: string; accountLabel?: string | null }>).detail
    if (detail?.token) {
      setDeepSeekAccountAuth(detail.token, detail.accountLabel ?? null)
      showToast({ key: 'dshLoginSuccess' })
    }
  }

  const handleHarmonyAuthError = (event: Event) => {
    const detail = (event as CustomEvent<{ message?: string }>).detail
    if (detail?.message) {
      showToast({
        key: 'apiKeyVerificationFailed',
        params: { message: detail.message },
        type: 'error',
      })
      return
    }
    showToast({ key: 'dshLoginFailed', type: 'error' })
  }

  window.addEventListener('message', handleMessage)
  document.addEventListener('visibilitychange', handleVisibility)
  window.addEventListener('focus', handleVisibility)
  window.addEventListener('dsapp:native-resume', handleNativeResume)
  window.addEventListener('nuwa:harmony-auth', handleHarmonyAuth)
  window.addEventListener('nuwa:harmony-auth-error', handleHarmonyAuthError)
  void handleWebOAuthCallback().catch(() => {})
  void checkPendingAndroidPlatformAuth().catch(() => {})
  void checkPendingAndroidMigration().catch(() => {})

  return () => {
    delete window.__DSAPP_IMPORT_ZIP__
    delete window.__NUWA_IMPORT_BASE64__
    window.removeEventListener('message', handleMessage)
    document.removeEventListener('visibilitychange', handleVisibility)
    window.removeEventListener('focus', handleVisibility)
    window.removeEventListener('dsapp:native-resume', handleNativeResume)
    window.removeEventListener('nuwa:harmony-auth', handleHarmonyAuth)
    window.removeEventListener('nuwa:harmony-auth-error', handleHarmonyAuthError)
  }
}

const ONE_CLICK_MIGRATION_USED_KEY = 'nuwa:one_click_migration_used'

export const hasUsedOneClickMigration = (): boolean => {
  try {
    return localStorage.getItem(ONE_CLICK_MIGRATION_USED_KEY) === '1'
  } catch {
    return false
  }
}

const markOneClickMigrationUsed = () => {
  try {
    localStorage.setItem(ONE_CLICK_MIGRATION_USED_KEY, '1')
  } catch {
    // 忽略存储受限
  }
}

export type OneClickMigrationOptions = {
  clearSession?: boolean
  forceReExport?: boolean
}

/** Android 通常在 resume 时回传，iOS 会直接回调。文件身份始终以原生待办为准。 */
export const launchAndroidMigrationBrowser = async (
  options?: OneClickMigrationOptions
): Promise<void> => {
  const result = await DeepSeekMigration.openExportBrowser(options)
  if (result?.filePath) {
    await checkPendingAndroidMigration()
  }
}

export const launchIosMigrationBrowser = launchAndroidMigrationBrowser

/** 跨端统一一键迁移入口 */
export const triggerOneClickMigration = async (
  options?: OneClickMigrationOptions
): Promise<void> => {
  if (isNativeAndroid()) {
    markOneClickMigrationUsed()
    await launchAndroidMigrationBrowser(options)
    return
  }
  if (isNativeIos()) {
    markOneClickMigrationUsed()
    await launchIosMigrationBrowser(options)
    return
  }
  if (window.__NUWA_HARMONY__?.openExportBrowser) {
    window.__NUWA_HARMONY__.openExportBrowser()
    return
  }
  window.open('https://chat.deepseek.com/', '_blank', 'noopener,noreferrer')
  showToast({ key: 'migrationGuideDropHint' })
}
