/**
 * @file SettingsDialog.tsx
 * @description 全局应用设置中心弹窗与多级子页导航容器（模块职责：以分组卡片形式集中管理多渠道账号与自定义模型协议、RankAI 钱包入口、界面语言/亮暗主题/字号/地理位置、全局上下文自动压缩与平台授权、多端 TTS 音色与 ASR 语音引擎、版本检查更新/历史更新日志/问题反馈，以及一键迁移、分享链接导入、ZIP 导入导出、iOS iCloud 自动备份与全量清空等数据生命周期管理）。
 *
 * 调用链与组件层级：
 * - 上游调用方：应用根布局常驻挂载 `<SettingsDialog />`，由 `Sider`、`AssistantMessage`、`ChatInput`、`UserMessage` 等通过 `settingsDialogState.ts`（`openSettings` / `ensureApiKey`）唤起。
 * - 下游依赖：`Modal`、`Select`、`Button`、`ExportActionModal`、`ApiKeyField`、`RankChordAuthForm`、`RankAIBalancePage`、`FeedbackReportPage`、`useSettings`、`useChatStore`、`backup.js`、`migrationBridge.js`、`appUpdate.js` 与 `nativeBridge.js`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 跨开关任务保持：`useHistoryImport` 提升在外层 `SettingsDialog` 持有，确保用户在大型归档后台导入途中临时关闭又重开设置面板时仍能查看导入进度或中止任务；正在执行全量删除（`historyDelete.busy`）时禁止关闭弹窗。
 * - 移动端原生级手势与返回栈：移动端以底部抽屉形态呈现，支持顶栏或内容滚至顶部时的方向锁定跟手下拉（位移 >96px 或速度 >0.45px/ms 触发 240ms 平滑滑出退场）；子页打开时按 Esc 或 Android 物理返回键通过 `Modal.onBack` 优先退回 `root` 根页而非直接关闭整个设置。
 */
import {
  compactionScope,
  mayAutoCompact,
  needsCompactionConsent,
  setPlatformCompactionEnabled,
} from '../../services/chat/compactionConsent.js'
import clsx from 'clsx'
import { useCallback, useEffect, useRef, useState, useSyncExternalStore, type ReactNode } from 'react'
import { useIsMobile } from '../../app/viewport.js'
import { useTranslate, type TranslationKey, type TranslationMessage } from '../../i18n/index.js'
import {
  fetchReleaseHistory,
  getCurrentAppVersion,
  getWebAppVersion,
  useAppUpdateStore,
  type ReleaseHistoryItem,
} from '../../services/appUpdate.js'
import { refreshBalance, useBalance } from '../../services/api/balance.js'
import { canUseCloudAsr } from '../../services/api/speech.js'
import {
  logoutDeepSeekAccount,
  PlatformAuthUnavailableError,
  startDeepSeekAccountLogin,
} from '../../services/api/dshAuth.js'
import {
  getBeijingDateYmd,
  logoutRankChordAccount,
  RankChordApiError,
  updateRankChordProfile,
  uploadRankChordAvatar,
} from '../../services/api/rankchordAccount.js'
import logoUrl from '../../assets/logo.png'
import {
  BackupError,
  clearHistory,
  exportAndSaveHistory,
  importHistory,
  maybeAutoBackupToIcloud,
  type ExportDestination,
  type ExportFormat,
} from '../../services/chat/backup.js'
import { cancelAllAutoTitleJobs } from '../../services/chat/autoTitle.js'
import {
  hasDeferredMigration,
  hasUsedOneClickMigration,
  retryDeferredMigration,
  subscribeDeferredMigration,
  triggerOneClickMigration,
} from '../../services/chat/migrationBridge.js'
import { importFromLink } from '../../services/chat/history/importShareLink.js'
import {
  clearAllHistoryCompactions,
  disableAllAutoCompact,
  inspectAllSessionsCompaction,
  retryNativeCleanup,
  useChatStore,
} from '../../services/chat/store.js'
import { getRegionName, provinces, regionCodes } from '../../services/location.js'
import {
  CHAT_FONT_SIZES,
  DEFAULT_CHAT_FONT_SIZE,
  effectiveAutoGenerateTitle,
  enableRankAIFreeAuth,
  getRankChordDisplayName,
  isChineseBrowser,
  isRankChordSignedIn,
  isUsingDeepSeekAccount,
  isUsingRankAIFree,
  RANKCHORD_ACCOUNT_ORIGIN,
  clearApiKey,
  setApiModel as saveApiModel,
  setAuthMode,
  setAutoCompactEnabled,
  setAutoGenerateTitle,
  setChatFontSize,
  setIcloudAutoBackup,
  setIncludeTimeContext,
  setLocale,
  setLocation,
  setMaxOutputTokens,
  setSpeechEngine,
  setThemePreference,
  setTtsVoice,
  shouldShowRankAIGiftUi,
  useSettings,
  type ApiProtocol,
  type ChatFontSize,
  type SpeechEngine,
  type ThemePreference,
} from '../../services/settings.js'
import {
  DeepSeekMigration,
  getChromeMajorVersion,
  isLegacyWebView,
  isNativeAndroid,
  isNativeIos,
} from '../../services/nativeBridge.js'
import { handleExternalAnchorClick, openExternalUrl } from '../../services/externalLink.js'
import { Button } from '../base/Button.js'
import { ExportActionModal } from '../base/ExportActionModal.js'
import {
  IconChevronLeftOutline18,
  IconChevronRightOutline14,
  IconCloseOutline16,
  IconDataOutline16,
  IconDocOutline18,
  IconDownloadOutline16,
  IconFontSizeOutline18,
  IconGlobeOutline18,
  IconInfoCircleOutline18,
  IconLogoutOutline18,
  IconSparkleOutline18,
  IconSunOutline18,
  IconUploadOutline14,
  IconUserOutline18,
  IconVolumeOutline18,
  IconWalletOutline18,
} from '../base/icons.js'
import { Modal } from '../base/Modal.js'
import { Select } from '../base/Select.js'
import { showToast } from '../base/toastState.js'
import { ApiKeyConfirm, ApiKeyField, useApiKeyEditor } from './ApiKeyField.js'
import { FeedbackReportPage } from './FeedbackReportPage.js'
import { RankAIBalancePage } from './RankAIBalancePage.js'
import { RankChordAuthForm } from './RankChordAuthForm.js'
import styles from './Settings.module.css'
import { closeSettings, useSettingsDialog } from './settingsDialogState.js'

/** 设置弹窗内部多级导航页面标识 */
type SettingsPage = 'root' | 'account' | 'balance' | 'data' | 'changelog' | 'feedback'

/** DeepSeek 官方开发文档地址 */
const DOCS_URL = 'https://api-docs.deepseek.com/zh-cn/'
/** DeepSeek 开放平台充值页地址 */
const TOP_UP_URL = 'https://platform.deepseek.com/top_up'

/**
 * 原生 DeepSeek 风格设置面板：
 * - 根页面按「账户 / 应用 / 语音 / 关于 / 退出登录」分组卡片呈现；
 * - 点击「账号管理」「数据管理」进入子页，左上角提供返回按钮。
 */
export const SettingsDialog = () => {
  const open = useSettingsDialog((state) => state.open)
  // Keep the cancel handle and completion status when the dialog is reopened.
  const historyImport = useHistoryImport()
  return open ? <SettingsContent historyImport={historyImport} /> : null
}

/** 设置中心主体视图组件（仅在弹窗打开期间挂载，承载手势关闭与子页面路由切换） */
const SettingsContent = ({
  historyImport,
}: {
  historyImport: ReturnType<typeof useHistoryImport>
}) => {
  const t = useTranslate()
  const isMobile = useIsMobile()
  const section = useSettingsDialog((state) => state.section)
  const requestId = useSettingsDialog((state) => state.requestId)
  const [page, setPage] = useState<SettingsPage>(() =>
    section === 'general' ? 'root' : section
  )
  const lastTargetRef = useRef({ requestId, section })

  useEffect(() => {
    if (
      lastTargetRef.current.requestId !== requestId ||
      lastTargetRef.current.section !== section
    ) {
      lastTargetRef.current = { requestId, section }
      setPage(section === 'general' ? 'root' : section)
    }
  }, [requestId, section])
  const apiKeyEditor = useApiKeyEditor()
  const historyDelete = useHistoryDelete()
  const vaultCleanupPending = useChatStore((state) => state.vaultCleanupPending)
  const replacingHistory = useChatStore((state) => state.importingHistory)
  const sessionCount = useChatStore((state) => state.sessions.length)
  const isAccount = useSettings((state) => isUsingDeepSeekAccount(state))
  const isRankAIFree = useSettings((state) => isUsingRankAIFree(state))
  const showRankAIGiftUi = useSettings((state) => shouldShowRankAIGiftUi(state))
  const rcUser = useSettings((state) => state.rcUser)
  const dshAccountLabel = useSettings((state) => state.dshAccountLabel)
  const apiModel = useSettings((state) => state.apiModel)
  const balance = useBalance((state) => state.balance)
  const historyBusy = historyImport.busy || historyDelete.busy || replacingHistory
  const [appVersion, setAppVersion] = useState(getWebAppVersion)
  const checkingUpdate = useAppUpdateStore((state) => state.checking)
  const checkForUpdates = useAppUpdateStore((state) => state.checkForUpdates)
  const harmonyBridge = typeof window === 'undefined' ? undefined : window.__NUWA_HARMONY__
  const [closing, setClosing] = useState(false)
  const closeTimerRef = useRef<number | null>(null)
  const dialogRef = useRef<HTMLDivElement>(null)
  const headerRef = useRef<HTMLDivElement>(null)
  const bodyRef = useRef<HTMLDivElement>(null)

  useEffect(() => {
    void getCurrentAppVersion().then(setAppVersion)
    void refreshBalance()
  }, [])

  useEffect(
    () => () => {
      if (closeTimerRef.current !== null) {
        window.clearTimeout(closeTimerRef.current)
      }
    },
    []
  )

  const requestClose = useCallback(() => {
    if (historyDelete.busy || closing) {
      return
    }
    const dialog = dialogRef.current
    if (dialog) {
      dialog.classList.remove(styles.dialogDragging)
    }
    setClosing(true)
    closeTimerRef.current = window.setTimeout(() => {
      closeTimerRef.current = null
      closeSettings()
    }, 240)
  }, [historyDelete.busy, closing])

  useEffect(() => {
    if (!isMobile || closing) {
      return
    }
    const dialog = dialogRef.current
    if (!dialog) {
      return
    }
    let startX = 0
    let startY = 0
    let startTime = 0
    let inHeader = false
    let canDrag = false
    let active = false
    let currentY = 0

    const onTouchStart = (event: TouchEvent) => {
      if (event.touches.length !== 1 || historyDelete.busy) {
        canDrag = false
        return
      }
      const touch = event.touches[0]
      const target = event.target as Node | null
      inHeader = Boolean(headerRef.current && target && headerRef.current.contains(target))
      const atTop = !bodyRef.current || bodyRef.current.scrollTop <= 1
      canDrag = inHeader || atTop
      active = false
      currentY = 0
      startX = touch.clientX
      startY = touch.clientY
      startTime = Date.now()
    }

    const onTouchMove = (event: TouchEvent) => {
      if (!canDrag || event.touches.length !== 1) {
        return
      }
      const touch = event.touches[0]
      const dx = touch.clientX - startX
      const dy = touch.clientY - startY
      if (!active) {
        const threshold = inHeader ? 3 : 5
        if (dy < threshold) {
          if (dy < -6) {
            canDrag = false
          }
          return
        }
        if (!inHeader && dy <= Math.abs(dx) * 1.15) {
          canDrag = false
          return
        }
        if (!inHeader && bodyRef.current && bodyRef.current.scrollTop > 1) {
          canDrag = false
          return
        }
        active = true
        dialog.classList.add(styles.dialogDragging)
        dialog.style.transition = 'none'
        const overlay = dialog.parentElement
        if (overlay) {
          overlay.style.transition = 'none'
        }
      }
      currentY = Math.max(0, dy)
      dialog.style.transform = `translateY(${currentY}px)`
      const overlay = dialog.parentElement
      if (overlay) {
        const progress = Math.min(1, currentY / Math.max(240, dialog.offsetHeight * 0.65))
        overlay.style.backgroundColor = `rgba(0, 0, 0, calc(var(--overlay-opacity) * ${(1 - progress).toFixed(3)}))`
      }
      if (event.cancelable) {
        event.preventDefault()
      }
    }

    const onTouchEnd = () => {
      if (!active) {
        canDrag = false
        return
      }
      const elapsed = Math.max(1, Date.now() - startTime)
      const velocity = currentY / elapsed
      active = false
      canDrag = false
      dialog.classList.remove(styles.dialogDragging)
      const overlay = dialog.parentElement
      if (currentY > 96 || velocity > 0.45) {
        // 直接从当前跟手位置平滑滑出到底部，不回弹闪跳
        dialog.style.transition = 'transform 0.24s cubic-bezier(0.32, 0.72, 0, 1)'
        dialog.style.transform = 'translateY(100%)'
        if (overlay) {
          overlay.style.transition = 'background-color 0.24s ease-out'
          overlay.style.backgroundColor = 'rgba(0, 0, 0, 0)'
        }
        requestClose()
      } else {
        dialog.style.transition = ''
        dialog.style.transform = ''
        if (overlay) {
          overlay.style.transition = 'background-color 0.26s ease-out'
          overlay.style.backgroundColor = ''
        }
      }
    }

    const onTouchCancel = () => {
      if (!active) {
        canDrag = false
        return
      }
      active = false
      canDrag = false
      currentY = 0
      dialog.classList.remove(styles.dialogDragging)
      dialog.style.transition = ''
      dialog.style.transform = ''
      const overlay = dialog.parentElement
      if (overlay) {
        overlay.style.transition = 'background-color 0.26s ease-out'
        overlay.style.backgroundColor = ''
      }
    }

    dialog.addEventListener('touchstart', onTouchStart, { passive: true })
    dialog.addEventListener('touchmove', onTouchMove, { passive: false })
    dialog.addEventListener('touchend', onTouchEnd, { passive: true })
    dialog.addEventListener('touchcancel', onTouchCancel, { passive: true })
    return () => {
      dialog.removeEventListener('touchstart', onTouchStart)
      dialog.removeEventListener('touchmove', onTouchMove)
      dialog.removeEventListener('touchend', onTouchEnd)
      dialog.removeEventListener('touchcancel', onTouchCancel)
    }
  }, [isMobile, closing, historyDelete.busy, requestClose])

  const accountSummary = isAccount
    ? dshAccountLabel || t('dshAccountLabel')
    : isRankAIFree
      ? getRankChordDisplayName(rcUser) || t('rcAccountLabel')
      : apiModel.trim() || t('settingsApiKeyMode')

  const pageTitle =
    page === 'account'
      ? t('settingsAccountManage')
      : page === 'balance'
        ? t('rankaiBalancePageTitle')
        : page === 'data'
          ? t('settingsDataManage')
          : page === 'changelog'
            ? t('settingsReleaseNotes')
            : page === 'feedback'
              ? t('feedbackPageTitle')
              : t('settings')

  const onSignOutAll = () => {
    void logoutDeepSeekAccount()
    void logoutRankChordAccount()
    clearApiKey()
    setAuthMode('signed-out')
    closeSettings()
  }

  return (
    <>
      <Modal
        title={pageTitle}
        hideHeader
        contentRef={dialogRef}
        className={clsx(styles.dialog, closing && styles.dialogClosing)}
        overlayClassName={clsx(closing && styles.overlayClosing)}
        mainClassName={styles.dialogMain}
        onClose={requestClose}
        onBack={() => {
          if (page !== 'root') {
            setPage('root')
            return
          }
          requestClose()
        }}
      >
        <div ref={headerRef} className={styles.sheetHeaderWrap}>
          <div className={styles.grabber} aria-hidden="true" />
          <div className={styles.sheetHeader}>
            {page === 'root' ? (
              <span className={styles.headerSpacer} />
            ) : (
              <button
                type="button"
                className={styles.headerButton}
                aria-label={t('dshBack')}
                onClick={() => setPage('root')}
              >
                <IconChevronLeftOutline18 />
              </button>
            )}
            <div className={styles.sheetTitle}>{pageTitle}</div>
            <button
              type="button"
              className={styles.headerButton}
              aria-label={t('close')}
              onClick={requestClose}
            >
              <IconCloseOutline16 />
            </button>
          </div>
        </div>

        <div ref={bodyRef} className={styles.content}>
          {page === 'root' ? (
            <>
              <div className={styles.groupTitle}>{t('settingsGroupAccount')}</div>
              <div className={styles.groupCard}>
                <button
                  type="button"
                  className={clsx(styles.groupRow, styles.groupRowButton)}
                  onClick={() => setPage('account')}
                >
                  <span className={styles.rowIcon}>
                    <IconUserOutline18 />
                  </span>
                  <span className={styles.rowLabel}>{t('settingsAccountManage')}</span>
                  <span className={styles.rowValue}>{accountSummary}</span>
                  <span className={styles.rowChevron}>
                    <IconChevronRightOutline14 />
                  </span>
                </button>
                <button
                  type="button"
                  className={clsx(styles.groupRow, styles.groupRowButton)}
                  onClick={() => {
                    if (isRankAIFree) {
                      setPage('balance')
                      return
                    }
                    openExternalUrl(TOP_UP_URL)
                  }}
                >
                  <span className={styles.rowIcon}>
                    <IconWalletOutline18 />
                  </span>
                  <span className={styles.rowLabel}>{t('settingsApiBalance')}</span>
                  {isRankAIFree && !showRankAIGiftUi ? (
                    <span className={styles.balanceBadge}>{t('settingsApiBalanceFree')}</span>
                  ) : balance ? (
                    <span
                      className={clsx(
                        styles.balanceBadge,
                        (!balance.isAvailable || Number(balance.totalBalance) <= 0) &&
                          styles.balanceBadgeLow
                      )}
                    >
                      {balance.formatted}
                    </span>
                  ) : (
                    <span className={styles.rowValue}>{t('settingsApiBalanceTopUp')}</span>
                  )}
                  <span className={styles.rowChevron}>
                    <IconChevronRightOutline14 />
                  </span>
                </button>
                <button
                  type="button"
                  className={clsx(styles.groupRow, styles.groupRowButton)}
                  onClick={() => setPage('data')}
                >
                  <span className={styles.rowIcon}>
                    <IconDataOutline16 />
                  </span>
                  <span className={styles.rowLabel}>{t('settingsDataManage')}</span>
                  <span className={styles.rowValue}>
                    {t('settingsSessionCount', { count: sessionCount })}
                  </span>
                  <span className={styles.rowChevron}>
                    <IconChevronRightOutline14 />
                  </span>
                </button>
              </div>

              <div className={styles.groupTitle}>{t('settingsGroupApp')}</div>
              <div className={styles.groupCard}>
                <div className={styles.groupRow}>
                  <span className={styles.rowIcon}>
                    <IconGlobeOutline18 />
                  </span>
                  <span className={styles.rowLabel}>{t('settingsLocalePreference')}</span>
                  <LocaleInlineSelect />
                </div>
                <div className={styles.groupRow}>
                  <span className={styles.rowIcon}>
                    <IconSunOutline18 />
                  </span>
                  <span className={styles.rowLabel}>{t('settingsAppearance')}</span>
                  <AppearanceInlineSelect />
                </div>
                <div className={styles.groupRow}>
                  <span className={styles.rowIcon}>
                    <IconFontSizeOutline18 />
                  </span>
                  <span className={styles.rowLabel}>{t('settingsFontSize')}</span>
                  <FontSizeInlineSelect />
                </div>
                <div className={clsx(styles.groupRow, styles.locationGroupRow)}>
                  <span className={styles.rowIcon}>
                    <IconSparkleOutline18 />
                  </span>
                  <span className={styles.rowLabel}>{t('settingsLocation')}</span>
                  <LocationInlineSelect />
                </div>
                <IncludeTimeContextRow />
                <MaxOutputTokensRow />
                <AutoGenerateTitleRow />
                <GlobalAutoCompactRow />
                <PlatformCompactionSwitch compact />
              </div>

              <div className={styles.groupTitle}>{t('settingsGroupVoice')}</div>
              <div className={styles.groupCard}>
                {harmonyBridge ? (
                  <div className={styles.groupRow}>
                    <span className={styles.rowIcon}>
                      <IconVolumeOutline18 />
                    </span>
                    <span className={styles.rowLabel}>{t('settingsSpeechEngine')}</span>
                    <span className={styles.rowValue}>{t('settingsSpeechEngineNative')}</span>
                  </div>
                ) : (
                  <>
                    <div className={styles.groupRow}>
                      <span className={styles.rowIcon}>
                        <IconVolumeOutline18 />
                      </span>
                      <span className={styles.rowLabel}>{t('settingsTtsVoice')}</span>
                      <TtsVoiceInlineSelect />
                    </div>
                    <SpeechEngineRow />
                    <AndroidSpeechServiceRow />
                  </>
                )}
              </div>
              <div className={styles.groupFooter}>
                {t(harmonyBridge ? 'settingsHarmonyVoiceHint' : 'settingsVoiceHint')}
              </div>

              <div className={styles.groupTitle}>{t('settingsGroupAbout')}</div>
              <div className={styles.groupCard}>
                <div className={styles.groupRow}>
                  <span className={styles.rowIcon}>
                    <IconInfoCircleOutline18 />
                  </span>
                  <span className={styles.rowLabel}>{t('settingsVersion')}</span>
                  <span className={styles.rowValue}>{appVersion}</span>
                </div>
                <button
                  type="button"
                  className={clsx(styles.groupRow, styles.groupRowButton)}
                  disabled={checkingUpdate}
                  onClick={() => void checkForUpdates()}
                >
                  <span className={styles.rowIcon}>
                    <IconDownloadOutline16 />
                  </span>
                  <span className={styles.rowLabel}>
                    {checkingUpdate ? t('settingsCheckingUpdate') : t('settingsCheckUpdate')}
                  </span>
                  <span className={styles.rowChevron}>
                    <IconChevronRightOutline14 />
                  </span>
                </button>
                <button
                  type="button"
                  className={clsx(styles.groupRow, styles.groupRowButton)}
                  onClick={() => setPage('changelog')}
                >
                  <span className={styles.rowIcon}>
                    <IconDocOutline18 />
                  </span>
                  <span className={styles.rowLabel}>{t('settingsReleaseNotes')}</span>
                  <span className={styles.rowChevron}>
                    <IconChevronRightOutline14 />
                  </span>
                </button>
                <button
                  type="button"
                  className={clsx(styles.groupRow, styles.groupRowButton)}
                  onClick={() => setPage('feedback')}
                >
                  <span className={styles.rowIcon}>
                    <IconInfoCircleOutline18 />
                  </span>
                  <span className={styles.rowLabel}>{t('settingsFeedbackEntry')}</span>
                  <span className={styles.rowChevron}>
                    <IconChevronRightOutline14 />
                  </span>
                </button>
                {harmonyBridge?.openPrivacyPolicy && (
                  <button
                    type="button"
                    className={clsx(styles.groupRow, styles.groupRowButton)}
                    onClick={() => harmonyBridge.openPrivacyPolicy?.()}
                  >
                    <span className={styles.rowIcon}>
                      <IconDocOutline18 />
                    </span>
                    <span className={styles.rowLabel}>{t('settingsPrivacyPolicy')}</span>
                    <span className={styles.rowChevron}>
                      <IconChevronRightOutline14 />
                    </span>
                  </button>
                )}
                <a
                  className={clsx(styles.groupRow, styles.groupRowButton)}
                  href={DOCS_URL}
                  target="_blank"
                  rel="noopener noreferrer"
                  onClick={(event) => handleExternalAnchorClick(event, DOCS_URL)}
                >
                  <span className={styles.rowIcon}>
                    <IconDocOutline18 />
                  </span>
                  <span className={styles.rowLabel}>{t('settingsDocs')}</span>
                  <span className={styles.rowChevron}>
                    <IconChevronRightOutline14 />
                  </span>
                </a>
              </div>

              <div className={clsx(styles.groupCard, styles.signOutCard)}>
                <button
                  type="button"
                  className={clsx(styles.groupRow, styles.groupRowButton)}
                  onClick={onSignOutAll}
                >
                  <span className={styles.rowIcon}>
                    <IconLogoutOutline18 />
                  </span>
                  <span className={styles.rowLabel}>{t('settingsSignOut')}</span>
                </button>
              </div>

              <div className={styles.complianceFooter}>
                <a
                  className={styles.icpLink}
                  href="https://beian.miit.gov.cn/"
                  target="_blank"
                  rel="noopener noreferrer"
                  onClick={(event) => handleExternalAnchorClick(event, 'https://beian.miit.gov.cn/')}
                >
                  粤ICP备2026010599号-2A
                </a>
                <div className={styles.aiDisclaimer}>{t('settingsAiDisclaimer')}</div>
              </div>
            </>
          ) : page === 'account' ? (
            <>
              <div className={styles.groupCard}>
                <RankChordAccountSetting />
                <DeepSeekAccountSetting />
              </div>
              <div className={clsx(styles.groupCard, styles.cardGap)}>
                <ApiProviderSettings form={apiKeyEditor.form} />
                <ApiKeyField editor={apiKeyEditor} />
              </div>
              {isMobile ? <ApiKeyConfirm editor={apiKeyEditor} /> : null}
              <div
                style={{
                  marginTop: '12px',
                  padding: '0 6px',
                  fontSize: '12px',
                  lineHeight: '18px',
                  color: 'var(--dsw-alias-label-tertiary, var(--dsw-alias-label-secondary, #888))',
                }}
              >
                {t('accountLocalHistoryNote')}
              </div>
            </>
          ) : page === 'balance' ? (
            <RankAIBalancePage />
          ) : page === 'changelog' ? (
            <ReleaseNotesPage />
          ) : page === 'feedback' ? (
            <FeedbackReportPage />
          ) : (
            <>
              <div className={styles.groupCard}>
                <OneClickMigrateSetting disabled={historyBusy} />
                <ShareLinkImportSetting disabled={historyBusy} />
                <ImportHistory historyImport={historyImport} disabled={historyBusy} />
                <ExportHistory disabled={historyBusy} />
                {isNativeIos() ? <IcloudAutoBackup disabled={historyBusy} /> : null}
              </div>
              <div className={clsx(styles.groupCard, styles.cardGap)}>
                <GlobalCompactionManagement disabled={historyBusy} />
              </div>
              <div className={clsx(styles.groupCard, styles.cardGap)}>
                {vaultCleanupPending ? (
                  <SettingCell
                    label={t('vaultCleanupPending')}
                    status={null}
                    action={
                      <Button size="m" disabled={historyBusy} onClick={() => void retryNativeCleanup()}>
                        {t('retry')}
                      </Button>
                    }
                  />
                ) : null}
                <SettingCell
                  label={t('deleteAllSessions')}
                  status={null}
                  action={
                    <Button
                      variant="dangerOutlined"
                      size="m"
                      className={styles.cellButton}
                      disabled={historyBusy}
                      onClick={historyDelete.open}
                    >
                      {t('delete')}
                    </Button>
                  }
                />
              </div>
            </>
          )}
        </div>
      </Modal>
      {historyImport.file ? <ImportConfirm historyImport={historyImport} /> : null}
      {historyDelete.opened ? <DeleteAllConfirm historyDelete={historyDelete} /> : null}
    </>
  )
}

const formatReleaseDate = (iso: string) => {
  if (!iso) {
    return ''
  }
  const date = new Date(iso)
  return Number.isNaN(date.getTime()) ? '' : date.toLocaleDateString()
}

/** 历史版本更新日志列表页（从官网发布接口读取） */
const ReleaseNotesPage = () => {
  const t = useTranslate()
  const [items, setItems] = useState<ReleaseHistoryItem[]>([])
  const [loading, setLoading] = useState(true)
  const [failed, setFailed] = useState(false)
  const [reloadKey, setReloadKey] = useState(0)

  useEffect(() => {
    let active = true
    setLoading(true)
    setFailed(false)
    void fetchReleaseHistory()
      .then((list) => {
        if (active) {
          setItems(list)
        }
      })
      .catch(() => {
        if (active) {
          setFailed(true)
        }
      })
      .finally(() => {
        if (active) {
          setLoading(false)
        }
      })
    return () => {
      active = false
    }
  }, [reloadKey])

  if (loading) {
    return <div className={styles.releaseStatus}>{t('releaseNotesLoading')}</div>
  }

  if (failed) {
    return (
      <div className={styles.releaseStatus}>
        <div>{t('releaseNotesLoadFailed')}</div>
        <Button size="m" onClick={() => setReloadKey((n) => n + 1)}>
          {t('retry')}
        </Button>
      </div>
    )
  }

  if (items.length === 0) {
    return <div className={styles.releaseStatus}>{t('releaseNotesEmpty')}</div>
  }

  return (
    <div className={styles.releaseList}>
      {items.map((item) => (
        <div key={item.id} className={clsx(styles.groupCard, styles.releaseItem)}>
          <div className={styles.releaseHeader}>
            <span className={styles.releaseVersion}>v{item.version}</span>
            <span className={styles.releaseDate}>{formatReleaseDate(item.createdAt)}</span>
          </div>
          <p className={styles.releaseNotes}>{item.changelog || t('updateNoNotes')}</p>
        </div>
      ))}
    </div>
  )
}

/** 删除确认保留在设置之上；失败可重试，成功只关闭确认弹窗。 */
const DeleteAllConfirm = ({
  historyDelete,
}: {
  historyDelete: ReturnType<typeof useHistoryDelete>
}) => {
  const t = useTranslate()
  return (
    <Modal
      title={t('deleteAllSessionsModalTitle')}
      className={styles.deleteConfirm}
      onClose={historyDelete.cancel}
      footer={
        <div className={styles.deleteActions} aria-busy={historyDelete.busy}>
          <Button
            variant="outlined"
            autoFocus
            disabled={historyDelete.busy}
            onClick={historyDelete.cancel}
          >
            {t('cancel')}
          </Button>
          <Button
            variant="danger"
            disabled={historyDelete.busy}
            onClick={() => void historyDelete.confirm()}
          >
            {t(historyDelete.busy ? 'historyDeleting' : 'deleteAllSessions')}
          </Button>
        </div>
      }
    >
      {t('deleteAllSessionsModalDescription')}
    </Modal>
  )
}

const useHistoryDelete = () => {
  const [opened, setOpened] = useState(false)
  const [busy, setBusy] = useState(false)
  const deleting = useRef(false)

  const confirm = async () => {
    if (deleting.current) {
      return
    }
    deleting.current = true
    setBusy(true)
    try {
      await clearHistory()
      setOpened(false)
      showToast(useChatStore.getState().vaultCleanupPending
        ? { key: 'vaultCleanupPending', type: 'error' }
        : { key: 'historyDeleted' })
    } catch {
      showToast({ key: 'historyDeleteFailed', type: 'error' })
    } finally {
      deleting.current = false
      setBusy(false)
    }
  }

  return {
    opened,
    busy,
    open: () => setOpened(true),
    cancel: () => {
      if (!deleting.current) {
        setOpened(false)
      }
    },
    confirm,
  }
}

const showLegacyWebViewToast = () => {
  const version = getChromeMajorVersion()
  if (version !== null) {
    showToast({
      key: 'legacyWebViewUnavailable',
      params: { version: String(version) },
      type: 'error',
    })
  } else {
    showToast({ key: 'legacyWebViewUnavailableGeneric', type: 'error' })
  }
}

/** DeepSeek 官方账号登录、启用切换与退出设置行组件 */
const DeepSeekAccountSetting = () => {
  const t = useTranslate()
  const authMode = useSettings((state) => state.authMode)
  const dshToken = useSettings((state) => state.dshToken)
  const dshAccountLabel = useSettings((state) => state.dshAccountLabel)
  const [busy, setBusy] = useState(false)
  const legacyWebView = isLegacyWebView()

  const onSignIn = async () => {
    if (legacyWebView) {
      showLegacyWebViewToast()
      return
    }
    if (busy) {
      return
    }
    setBusy(true)
    try {
      await startDeepSeekAccountLogin()
    } catch (error) {
      if (error instanceof PlatformAuthUnavailableError) {
        window.open('https://platform.deepseek.com/api_keys', '_blank', 'noopener,noreferrer')
        showToast({ key: 'onboardingWebFallbackHint' })
      } else {
        showToast({
          key: 'apiKeyVerificationFailed',
          params: { message: error instanceof Error ? error.message : String(error) },
          type: 'error',
        })
      }
    } finally {
      setBusy(false)
    }
  }

  const labelText = dshAccountLabel || t('dshAccountLabel')
  const description = dshToken
    ? authMode === 'deepseek-account'
      ? t('dshAccountActive', { name: labelText })
      : authMode === 'rankai-free'
        ? t('dshAccountInactiveRankAI')
        : t('dshAccountInactive')
    : t('dshAccountSignedOutDesc')

  return (
    <SettingCell
      label={t('dshAccountLabel')}
      description={description}
      status={null}
      action={
        dshToken ? (
          <div className={styles.actionGroup}>
            {authMode !== 'deepseek-account' ? (
              <Button
                variant="outlined"
                size="s"
                onClick={() => {
                  setAuthMode('deepseek-account')
                  void refreshBalance({ force: true })
                }}
              >
                {t('dshAccountEnableButton')}
              </Button>
            ) : null}
            <Button
              variant="dangerOutlined"
              size="s"
              onClick={() => void logoutDeepSeekAccount()}
            >
              {t('dshAccountSignOutButton')}
            </Button>
          </div>
        ) : (
          <Button
            variant={legacyWebView ? 'outlined' : 'primary'}
            size="m"
            className={clsx(styles.cellButton, legacyWebView && styles.legacyDisabledButton)}
            disabled={!legacyWebView && busy}
            aria-disabled={legacyWebView || busy}
            onClick={() => void onSignIn()}
          >
            {t('dshAccountSignInButton')}
          </Button>
        )
      }
    />
  )
}

const formatLotExpiryLabel = (expiresAt: string | null, locale: string): string | null => {
  if (!expiresAt) {
    return null
  }
  const ts = Date.parse(expiresAt)
  if (!Number.isFinite(ts)) {
    return null
  }
  const todayCst = getBeijingDateYmd()
  const lotCst = getBeijingDateYmd(ts)
  if (lotCst === todayCst) {
    return locale.toLowerCase().startsWith('zh') ? '今日 24:00' : 'today 24:00 CST'
  }
  const cst = new Date(ts + 8 * 3600_000)
  const mm = String(cst.getUTCMonth() + 1).padStart(2, '0')
  const dd = String(cst.getUTCDate()).padStart(2, '0')
  const hh = String(cst.getUTCHours()).padStart(2, '0')
  const min = String(cst.getUTCMinutes()).padStart(2, '0')
  return `${mm}-${dd} ${hh}:${min}`
}

/** RankChord 免费额度账号登录、资料头像编辑、赠金过期提醒与退出设置行组件 */
const RankChordAccountSetting = () => {
  const t = useTranslate()
  const locale = useSettings((state) => state.locale)
  const signedIn = useSettings((state) => isRankChordSignedIn(state))
  const isActive = useSettings((state) => isUsingRankAIFree(state))
  const showGiftUi = useSettings((state) => shouldShowRankAIGiftUi(state))
  const rcUser = useSettings((state) => state.rcUser)
  const balance = useBalance((state) => state.balance)
  const [loginOpen, setLoginOpen] = useState(false)
  const [profileOpen, setProfileOpen] = useState(false)
  const [nickname, setNickname] = useState('')
  const [savingProfile, setSavingProfile] = useState(false)
  const [uploadingAvatar, setUploadingAvatar] = useState(false)
  const [profileError, setProfileError] = useState<string | null>(null)
  const avatarInputRef = useRef<HTMLInputElement>(null)

  const displayName = getRankChordDisplayName(rcUser) || t('rcAccountLabel')
  const soonestExpiringLot =
    showGiftUi && isActive && balance?.grantedLots
      ? balance.grantedLots.find((lot) => Boolean(lot.expiresAt) && Number(lot.remainingBalance) > 0)
      : undefined
  const soonestExpiryText = soonestExpiringLot
    ? formatLotExpiryLabel(soonestExpiringLot.expiresAt, locale)
    : null

  const openProfileModal = () => {
    setNickname(rcUser?.nickname ?? '')
    setProfileError(null)
    setProfileOpen(true)
  }

  const onSaveProfile = async () => {
    const clean = nickname.trim()
    if (!clean || savingProfile) {
      return
    }
    setSavingProfile(true)
    setProfileError(null)
    try {
      await updateRankChordProfile({ nickname: clean })
      showToast({ key: 'rcAccountProfileSaved' })
      setProfileOpen(false)
    } catch (error) {
      setProfileError(
        error instanceof RankChordApiError
          ? error.message
          : error instanceof Error
            ? error.message
            : t('unknownError')
      )
    } finally {
      setSavingProfile(false)
    }
  }

  const onAvatarSelected = async (file: File) => {
    if (uploadingAvatar) {
      return
    }
    setUploadingAvatar(true)
    setProfileError(null)
    try {
      await uploadRankChordAvatar(file)
      showToast({ key: 'rcAccountAvatarUpdated' })
    } catch (error) {
      setProfileError(
        error instanceof RankChordApiError
          ? error.message
          : error instanceof Error
            ? error.message
            : t('unknownError')
      )
    } finally {
      setUploadingAvatar(false)
    }
  }

  const statusText = signedIn
    ? isActive
      ? t('rcAccountActive', { name: rcUser?.primary_email || displayName })
      : t('rcAccountInactive')
    : t('rcAccountSignedOutDesc')

  return (
    <>
      <div className={clsx(styles.cell, styles.row)}>
        <div className={styles.text}>
          <div className={styles.label}>
            {signedIn ? (
              <span className={styles.rcIdentityRow}>
                <img
                  src={rcUser?.avatar_url || logoUrl}
                  alt=""
                  className={styles.rcAvatar}
                />
                <span>{displayName}</span>
                {!showGiftUi ? (
                  <span className={styles.limitedBadge}>{t('rankaiFreeLimitedBadge')}</span>
                ) : null}
              </span>
            ) : (
              <span className={styles.labelWithBadge}>
                <span>{t('rcAccountLabel')}</span>
                <span className={styles.limitedBadge}>{t('rankaiFreeLimitedBadge')}</span>
              </span>
            )}
          </div>
          <div className={styles.description}>{statusText}</div>
          {showGiftUi && isActive && balance?.grantedBalance !== undefined && balance?.toppedUpBalance !== undefined ? (
            <div className={styles.rcBalanceSub}>
              {t('rankaiBalanceBreakdown', {
                granted: balance.grantedBalance,
                toppedUp: balance.toppedUpBalance,
              })}
            </div>
          ) : null}
          {soonestExpiringLot && soonestExpiryText ? (
            <div className={styles.rcExpiringHint}>
              {t('rankaiBalanceExpiringSoon', {
                amount: soonestExpiringLot.remainingBalance,
                time: soonestExpiryText,
              })}
            </div>
          ) : null}
        </div>
        {signedIn ? (
          <div className={styles.actionGroup}>
            {!isActive ? (
              <Button
                variant="outlined"
                size="s"
                onClick={() => {
                  if (enableRankAIFreeAuth()) {
                    void refreshBalance({ force: true })
                    showToast({ key: 'rankaiFreeEnabledToast' })
                  }
                }}
              >
                {t('dshAccountEnableButton')}
              </Button>
            ) : (
              <Button variant="outlined" size="s" onClick={openProfileModal}>
                {t('rcAccountEditProfileButton')}
              </Button>
            )}
            <Button
              variant="dangerOutlined"
              size="s"
              onClick={() => {
                void logoutRankChordAccount()
                showToast({ key: 'rcAccountLogoutSuccess' })
              }}
            >
              {t('dshAccountSignOutButton')}
            </Button>
          </div>
        ) : (
          <Button
            variant="primary"
            size="m"
            className={styles.cellButton}
            onClick={() => setLoginOpen(true)}
          >
            {t('rcAccountSignInButton')}
          </Button>
        )}
      </div>

      {loginOpen ? (
        <Modal
          title={t('rcAccountLoginTitle')}
          onClose={() => setLoginOpen(false)}
        >
          <RankChordAuthForm activate onSuccess={() => setLoginOpen(false)} />
        </Modal>
      ) : null}

      {profileOpen && rcUser ? (
        <Modal
          title={t('rcAccountProfileTitle')}
          onClose={() => {
            if (!savingProfile && !uploadingAvatar) {
              setProfileOpen(false)
            }
          }}
          footer={
            <>
              <Button
                variant="outlined"
                size="m"
                disabled={savingProfile || uploadingAvatar}
                onClick={() => setProfileOpen(false)}
              >
                {t('cancel')}
              </Button>
              <Button
                variant="primary"
                size="m"
                disabled={savingProfile || uploadingAvatar || !nickname.trim()}
                onClick={() => void onSaveProfile()}
              >
                {t('compactMemorySave')}
              </Button>
            </>
          }
        >
          <div className={styles.rcProfileModalBody}>
            <div className={styles.rcAvatarRow}>
              <img
                src={rcUser.avatar_url || logoUrl}
                alt=""
                className={styles.rcAvatarLarge}
              />
              <div className={styles.rcProfileMeta}>
                <Button
                  variant="outlined"
                  size="s"
                  disabled={uploadingAvatar}
                  onClick={() => avatarInputRef.current?.click()}
                >
                  {uploadingAvatar ? t('rcAccountAvatarUploading') : t('rcAccountAvatarUpload')}
                </Button>
                <div className={styles.rcProfileEmail}>
                  {rcUser.username ? `@${rcUser.username}` : rcUser.primary_email}
                </div>
                <input
                  ref={avatarInputRef}
                  type="file"
                  accept="image/webp,image/png,image/jpeg"
                  hidden
                  onChange={(event) => {
                    const file = event.target.files?.[0]
                    event.target.value = ''
                    if (file) {
                      void onAvatarSelected(file)
                    }
                  }}
                />
              </div>
            </div>

            <div className={styles.apiKey}>
              <div className={styles.label}>{t('rcAccountNicknameLabel')}</div>
              <div className={styles.apiKeyInput}>
                <input
                  type="text"
                  maxLength={32}
                  placeholder={t('rcAccountNicknamePlaceholder')}
                  value={nickname}
                  onChange={(event) => {
                    setNickname(event.target.value)
                    if (profileError) {
                      setProfileError(null)
                    }
                  }}
                />
              </div>
            </div>

            {profileError ? <div className={styles.error}>{profileError}</div> : null}

            <a
              className={styles.rcWebLink}
              href={RANKCHORD_ACCOUNT_ORIGIN}
              target="_blank"
              rel="noopener noreferrer"
              onClick={(event) => handleExternalAnchorClick(event, RANKCHORD_ACCOUNT_ORIGIN)}
            >
              {t('rcAccountManageSecurity')} →
            </a>
          </div>
        </Modal>
      ) : null}
    </>
  )
}

/** 历史数据一键迁移与延迟迁移重试设置行组件 */
const OneClickMigrateSetting = ({ disabled }: { disabled: boolean }) => {
  const t = useTranslate()
  const [choosingAccount, setChoosingAccount] = useState(false)
  const [retrying, setRetrying] = useState(false)
  const deferred = useSyncExternalStore(subscribeDeferredMigration, hasDeferredMigration)
  const hasSessions = useChatStore((state) => state.sessions.length > 0)
  const legacyWebView = isLegacyWebView()

  const launch = (options: { clearSession?: boolean; forceReExport?: boolean }) => {
    setChoosingAccount(false)
    closeSettings()
    void triggerOneClickMigration(options).catch(() => {})
  }

  return (
    <>
      <SettingCell
        label={t('historyOneClickImportLabel')}
        description={t('historyOneClickImportDesc')}
        status={null}
        action={
          <Button
            variant={legacyWebView ? 'outlined' : 'primary'}
            size="m"
            className={clsx(styles.cellButton, legacyWebView && styles.legacyDisabledButton)}
            disabled={!legacyWebView && disabled}
            aria-disabled={legacyWebView || disabled}
            onClick={() => {
              if (legacyWebView) {
                showLegacyWebViewToast()
                return
              }
              if (isNativeAndroid() && (hasUsedOneClickMigration() || hasSessions)) {
                setChoosingAccount(true)
                return
              }
              launch({ clearSession: false, forceReExport: false })
            }}
          >
            {t('historyOneClickImportBtn')}
          </Button>
        }
      />
      {deferred && (isNativeAndroid() || isNativeIos()) ? (
        <SettingCell
          label={t('migrationDeferredLabel')}
          description={t('migrationDeferredDesc')}
          status={null}
          action={
            <Button
              size="m"
              disabled={disabled || retrying}
              onClick={() => {
                setRetrying(true)
                void retryDeferredMigration().catch(() => {}).finally(() => setRetrying(false))
              }}
            >
              {t('retry')}
            </Button>
          }
        />
      ) : null}
      {choosingAccount ? (
        <Modal
          title={t('historyMigrationAccountTitle')}
          onClose={() => setChoosingAccount(false)}
        >
          <p className={styles.modalText}>{t('historyMigrationAccountDesc')}</p>
          <div className={styles.migrationChoiceActions}>
            <Button
              variant="primary"
              onClick={() => launch({ clearSession: false, forceReExport: true })}
            >
              {t('historyMigrationReExport')}
            </Button>
            <Button
              variant="outlined"
              onClick={() => launch({ clearSession: false, forceReExport: false })}
            >
              {t('historyMigrationContinueAccount')}
            </Button>
            <Button
              variant="outlined"
              onClick={() => launch({ clearSession: true, forceReExport: false })}
            >
              {t('historyMigrationSwitchAccount')}
            </Button>
          </div>
        </Modal>
      ) : null}
    </>
  )
}

/** 自定义 API 协议（OpenAI / Anthropic / Gemini）、Base URL 与模型名称联动配置组件 */
const ApiProviderSettings = ({ form }: { form: ReturnType<typeof useApiKeyEditor>['form'] }) => {
  const t = useTranslate()
  const { apiProtocol, apiBaseUrl, apiModel, setApiProtocol, setApiBaseUrl, setApiModel } = form

  return (
    <>
      <SettingCell
        label={t('apiProtocolLabel')}
        status={null}
        action={
          <Select
            variant="inline"
            ariaLabel={t('apiProtocolLabel')}
            value={apiProtocol}
            options={[
              { value: 'openai', label: t('apiProtocolOpenAI') },
              { value: 'anthropic', label: t('apiProtocolAnthropic') },
              { value: 'gemini', label: t('apiProtocolGemini') },
            ]}
            onChange={(value) => {
              const nextProtocol = value as ApiProtocol
              setApiProtocol(nextProtocol)
              const base = apiBaseUrl.trim().toLowerCase()
              const model = apiModel.trim()
              if (nextProtocol === 'gemini') {
                if (
                  !base ||
                  base.includes('api.deepseek.com') ||
                  base.includes('api.openai.com') ||
                  base.includes('api.anthropic.com')
                ) {
                  setApiBaseUrl('https://generativelanguage.googleapis.com')
                }
                if (!model || /^(?:deepseek|gpt|claude)-/i.test(model)) {
                  setApiModel('gemini-flash-latest')
                }
              } else if (
                nextProtocol === 'anthropic' &&
                (!base || base.includes('api.deepseek.com') || base.includes('generativelanguage.googleapis.com')) &&
                (!model || model === 'deepseek-chat' || /^gemini-/i.test(model))
              ) {
                if (base.includes('generativelanguage.googleapis.com')) {
                  setApiBaseUrl('https://api.deepseek.com')
                }
                setApiModel('deepseek-flash')
              } else if (nextProtocol === 'openai' && base.includes('generativelanguage.googleapis.com')) {
                setApiBaseUrl('https://api.deepseek.com')
                if (/^gemini-/i.test(model)) {
                  setApiModel('deepseek-chat')
                }
              }
            }}
          />
        }
      />
      <div className={styles.cell}>
        <div className={styles.apiKey}>
          <div className={styles.label}>{t('apiBaseUrlLabel')}</div>
          <div className={styles.apiKeyInput}>
            <input
              type="url"
              placeholder={t('apiBaseUrlPlaceholder')}
              autoComplete="off"
              spellCheck={false}
              value={apiBaseUrl}
              onChange={(event) => setApiBaseUrl(event.target.value)}
            />
          </div>
        </div>
      </div>
      <div className={styles.cell}>
        <div className={styles.apiKey}>
          <div className={styles.label}>{t('apiModelLabel')}</div>
          <div className={styles.apiKeyInput}>
            <input
              type="text"
              placeholder={t('apiModelPlaceholder')}
              autoComplete="off"
              spellCheck={false}
              value={apiModel}
              onChange={(event) => {
                if (!form.bindingChanged && !form.verifying) {
                  saveApiModel(event.target.value)
                }
                setApiModel(event.target.value)
              }}
            />
          </div>
        </div>
      </div>
    </>
  )
}

/** 地理位置内联选择器（中文浏览器环境展示省/市二级联动，国际环境展示国家/地区列表） */
const LocationInlineSelect = () => {
  const t = useTranslate()
  const locale = useSettings((state) => state.locale)
  const location = useSettings((state) => state.location)
  const province =
    location?.region === 'CN'
      ? provinces.find((item) => item.code === location.province)
      : undefined

  return (
    <div className={styles.inlineLocation}>
      {isChineseBrowser() ? (
        <>
          <Select
            variant="inline"
            ariaLabel={t('settingsLocationProvince')}
            className={styles.inlineSelectClamp}
            value={province?.code ?? ''}
            placeholder={t('settingsLocationProvince')}
            options={provinces.map((item) => ({ value: item.code, label: item.name }))}
            onChange={(value) => {
              if (value !== province?.code) {
                setLocation({ region: 'CN', province: value })
              }
            }}
          />
          <Select
            variant="inline"
            ariaLabel={t('settingsLocationCity')}
            className={styles.inlineSelectClamp}
            value={province ? (location?.city ?? '') : ''}
            disabled={!province?.cities.length}
            placeholder={t('settingsLocationCity')}
            options={
              province?.cities.map((item) => ({ value: item.code, label: item.name })) ?? []
            }
            onChange={(value) => {
              if (province) {
                setLocation({ region: 'CN', province: province.code, city: value })
              }
            }}
          />
        </>
      ) : (
        <Select
          variant="inline"
          ariaLabel={t('settingsLocationRegion')}
          className={styles.inlineSelectClamp}
          value={location?.region ?? ''}
          placeholder={t('settingsLocationRegion')}
          options={regionCodes
            .map((code) => ({ value: code, label: getRegionName(code, locale) }))
            .sort((a, b) => a.label.localeCompare(b.label, locale))}
          onChange={(value) => setLocation({ region: value })}
        />
      )}
    </div>
  )
}

const LocaleInlineSelect = () => {
  const t = useTranslate()
  const locale = useSettings((state) => state.locale)
  return (
    <Select
      variant="inline"
      ariaLabel={t('settingsLocalePreference')}
      value={locale}
      options={[
        { value: 'zh-CN', label: t('settingsLocaleZhCN'), lang: 'zh-CN' },
        { value: 'en-US', label: t('settingsLocaleEnUS'), lang: 'en' },
      ]}
      onChange={setLocale}
    />
  )
}

const AppearanceInlineSelect = () => {
  const t = useTranslate()
  const themePreference = useSettings((state) => state.themePreference)
  return (
    <Select
      variant="inline"
      ariaLabel={t('settingsAppearance')}
      value={themePreference}
      options={[
        { value: 'system', label: t('settingsAppearanceSystem') },
        { value: 'light', label: t('avatarMenuSettingsDialogThemeSelectLightOption') },
        { value: 'dark', label: t('avatarMenuSettingsDialogThemeSelectDarkOption') },
      ]}
      onChange={(value) => setThemePreference(value as ThemePreference)}
    />
  )
}

const FontSizeInlineSelect = () => {
  const t = useTranslate()
  const chatFontSize = useSettings((state) => state.chatFontSize)
  return (
    <Select
      variant="inline"
      ariaLabel={t('settingsFontSize')}
      value={String(chatFontSize)}
      options={CHAT_FONT_SIZES.map((size) => ({
        value: String(size),
        label:
          size === DEFAULT_CHAT_FONT_SIZE
            ? t('settingsFontSizeDefault', { size })
            : `${size}px`,
      }))}
      onChange={(value) => setChatFontSize(Number(value) as ChatFontSize)}
    />
  )
}

/** 语音引擎行：仅原生壳且当前生效凭据支持云端 ASR 时提供选择（否则固定走设备原生） */
const SpeechEngineRow = () => {
  const t = useTranslate()
  const cloudAsrAvailable = useSettings(() => canUseCloudAsr())
  if ((!isNativeAndroid() && !isNativeIos()) || !cloudAsrAvailable) {
    return null
  }
  return (
    <div className={styles.groupRow}>
      <span className={styles.rowIcon}>
        <IconVolumeOutline18 />
      </span>
      <span className={styles.rowLabel}>{t('settingsSpeechEngine')}</span>
      <SpeechEngineInlineSelect />
    </div>
  )
}

/** 安卓系统语音服务探测与快捷设置跳转（HyperOS / ColorOS / OriginOS 等） */
const AndroidSpeechServiceRow = () => {
  const t = useTranslate()
  const [info, setInfo] = useState<{
    osLabel: string
    asrLabel: string
    ttsLabel: string
  } | null>(null)

  useEffect(() => {
    if (!isNativeAndroid()) {
      return
    }
    let cancelled = false
    void DeepSeekMigration.getSpeechEngineInfo()
      .then((res) => {
        if (!cancelled) {
          setInfo(res)
        }
      })
      .catch(() => {})
    return () => {
      cancelled = true
    }
  }, [])

  if (!isNativeAndroid()) {
    return null
  }

  const engineLabel = info ? info.asrLabel || info.ttsLabel : ''
  const valueText = info
    ? engineLabel
      ? `${engineLabel} · ${info.osLabel}`
      : t('settingsAndroidSpeechUnavailable')
    : ''

  return (
    <button
      type="button"
      className={clsx(styles.groupRow, styles.groupRowButton)}
      onClick={() => void DeepSeekMigration.openSystemTtsSettings().catch(() => {})}
    >
      <span className={styles.rowIcon}>
        <IconVolumeOutline18 />
      </span>
      <span className={styles.rowLabel}>{t('settingsAndroidSpeechService')}</span>
      {valueText ? <span className={styles.rowValue}>{valueText}</span> : null}
      <span className={styles.rowChevron}>
        <IconChevronRightOutline14 />
      </span>
    </button>
  )
}

/** 语音引擎：auto 有 API Key 时云端、否则设备原生；仅在原生壳且有 Key 时提供选择 */
const SpeechEngineInlineSelect = () => {
  const t = useTranslate()
  const speechEngine = useSettings((state) => state.speechEngine)
  return (
    <Select
      variant="inline"
      ariaLabel={t('settingsSpeechEngine')}
      value={speechEngine}
      options={[
        { value: 'auto', label: t('settingsSpeechEngineAuto') },
        { value: 'native', label: t('settingsSpeechEngineNative') },
        { value: 'cloud', label: t('settingsSpeechEngineCloud') },
      ]}
      onChange={(value) => setSpeechEngine(value as SpeechEngine)}
    />
  )
}

/** 朗读音色：stella（海星，女声）/ tide（暗潮，男声） */
const TtsVoiceInlineSelect = () => {
  const t = useTranslate()
  const ttsVoice = useSettings((state) => state.ttsVoice)
  return (
    <Select
      variant="inline"
      ariaLabel={t('settingsTtsVoice')}
      value={ttsVoice}
      options={[
        { value: 'stella', label: t('settingsTtsVoiceStella') },
        { value: 'tide', label: t('settingsTtsVoiceTide') },
      ]}
      onChange={setTtsVoice}
    />
  )
}

/** 覆盖导入的二次确认，叠在设置弹窗上 */
const ImportConfirm = ({
  historyImport,
}: {
  historyImport: ReturnType<typeof useHistoryImport>
}) => {
  const t = useTranslate()
  return (
    <Modal
      title={t('historyImportConfirmTitle')}
      className={styles.importConfirm}
      onClose={historyImport.cancel}
      footer={
        <>
          <Button variant="outlined" size="m" autoFocus onClick={historyImport.cancel}>
            {t('cancel')}
          </Button>
          <Button variant="dangerOutlined" size="m" onClick={() => void historyImport.confirm()}>
            {t('historyImportConfirm')}
          </Button>
        </>
      }
    >
      <div className={styles.importConfirmText}>{t('historyImportConfirmDescription')}</div>
    </Modal>
  )
}

/** `reason` 为失败原因的文案 key，展示时按当前语言翻译后填入 `message` 参数。 */
type Status = (TranslationMessage & { error?: boolean; reason?: TranslationKey }) | null

/** 导出失败附带原因：预期的错误用对应文案作原因，其他错误用错误信息。 */
const errorStatus = (key: TranslationKey, error: unknown): Status => ({
  key,
  ...(error instanceof BackupError
    ? { reason: error.key }
    : { params: { message: error instanceof Error ? error.message : String(error) } }),
  error: true,
})

/** 设置项标准左右分栏布局单元组件（左侧标题与状态/描述，右侧交互控件） */
const SettingCell = ({
  label,
  description,
  status,
  action,
  className,
}: {
  label: ReactNode
  description?: string
  status: Status
  action: ReactNode
  className?: string
}) => {
  const t = useTranslate()
  return (
    <div className={clsx(styles.cell, styles.row, className)}>
      <div className={styles.text}>
        <div className={styles.label}>{label}</div>
        {status || description ? (
          <div className={clsx(styles.description, status?.error && styles.error)}>
            {status
              ? t(status.key, status.reason ? { message: t(status.reason) } : status.params)
              : description}
          </div>
        ) : null}
      </div>
      {action}
    </div>
  )
}

/** 选文件后先提示合并；确认后才检查文件并执行导入，任何错误都提示导入失败。 */
const useHistoryImport = () => {
  const [file, setFile] = useState<File | null>(null)
  const [busy, setBusy] = useState(false)
  const [status, setStatus] = useState<Status>(null)
  const importing = useRef<AbortController | null>(null)

  const confirm = async () => {
    if (!file || importing.current) {
      return
    }
    const controller = new AbortController()
    importing.current = controller
    setFile(null)
    setBusy(true)
    setStatus(null)
    try {
      const count = await importHistory(file, controller.signal)
      setStatus({ key: count === 1 ? 'historyImportedOne' : 'historyImported', params: { count } })
    } catch {
      if (!controller.signal.aborted) {
        setStatus({ key: 'historyImportFailed', error: true })
      }
    } finally {
      importing.current = null
      setBusy(false)
    }
  }

  return {
    file,
    busy,
    status,
    select: setFile,
    cancel: () => setFile(null),
    abort: () => importing.current?.abort(),
    confirm,
  }
}

/** 通过 DeepSeek 分享链接或官方数据导出 ZIP 下载链接直接导入对话 */
const ShareLinkImportSetting = ({ disabled }: { disabled: boolean }) => {
  const t = useTranslate()
  const [opened, setOpened] = useState(false)
  const [linkText, setLinkText] = useState('')
  const [busy, setBusy] = useState(false)
  const [stageText, setStageText] = useState('')
  const [errorText, setErrorText] = useState<string | null>(null)

  const onClose = () => {
    if (!busy) {
      setOpened(false)
      setErrorText(null)
    }
  }

  const onConfirm = async () => {
    if (busy) {
      return
    }
    setBusy(true)
    setStageText('正在识别链接…')
    setErrorText(null)
    try {
      const result = await importFromLink(linkText, (stage) => setStageText(stage))
      setOpened(false)
      setLinkText('')
      closeSettings()
      if (result.kind === 'archive') {
        showToast(
          result.count === 1
            ? { key: 'historyImportedOne' }
            : { key: 'historyImported', params: { count: result.count } }
        )
      } else {
        showToast({
          key: 'historyImportedOne',
          params: { count: 1 },
        })
      }
    } catch (error) {
      setErrorText(error instanceof Error ? error.message : '导入失败，请检查链接是否有效')
    } finally {
      setBusy(false)
      setStageText('')
    }
  }

  return (
    <>
      <SettingCell
        label="通过链接导入"
        description="粘贴 DeepSeek 分享链接或官方数据导出 ZIP 下载链接，直接导入对话"
        status={null}
        action={
          <Button
            variant="outlined"
            size="m"
            className={styles.cellButton}
            disabled={disabled || busy}
            onClick={() => {
              setErrorText(null)
              setOpened(true)
            }}
          >
            导入链接
          </Button>
        }
      />
      {opened ? (
        <Modal
          title="通过 DeepSeek 链接导入"
          className={styles.importConfirm}
          onClose={onClose}
          footer={
            <>
              <Button variant="outlined" size="m" disabled={busy} onClick={onClose}>
                {t('cancel')}
              </Button>
              <Button
                variant="primary"
                size="m"
                disabled={busy || !linkText.trim()}
                onClick={() => void onConfirm()}
              >
                {busy ? stageText || '导入中…' : '确认导入'}
              </Button>
            </>
          }
        >
          <div className={styles.shareLinkModalBody}>
            <textarea
              className={styles.shareLinkInput}
              rows={3}
              placeholder="粘贴 DeepSeek 分享链接（如 chat.deepseek.com/share/...）或官方数据导出 ZIP 下载链接"
              value={linkText}
              disabled={busy}
              onChange={(event) => {
                setLinkText(event.target.value)
                if (errorText) {
                  setErrorText(null)
                }
              }}
            />
            {errorText ? <div className={styles.error}>{errorText}</div> : null}
          </div>
        </Modal>
      ) : null}
    </>
  )
}

/** 增量导入历史对话 */
const ImportHistory = ({
  historyImport,
  disabled,
}: {
  historyImport: ReturnType<typeof useHistoryImport>
  disabled: boolean
}) => {
  const t = useTranslate()
  const inputRef = useRef<HTMLInputElement>(null)
  const importingHistory = useChatStore((state) => state.importingHistory)
  const importProgress = useChatStore((state) => state.importProgress)

  const progressDesc = importingHistory
    ? importProgress?.phase === 'merging'
      ? `正在写入本地数据库（已处理 ${importProgress.mergedSessions ?? 0} / ${importProgress.sessions} 个会话）…`
      : importProgress && importProgress.sessions > 0
        ? `正在导入：已读取 ${importProgress.sessions} 个会话${
            importProgress.images > 0 ? `，${importProgress.images} 个附件` : ''
          }…`
        : '正在解析归档文件，请稍候…'
    : t('historyImportDescription')

  return (
    <SettingCell
      label={t('historyImport')}
      description={progressDesc}
      status={importingHistory ? null : historyImport.status}
      action={
        <>
          <Button
            variant="outlined"
            size="m"
            className={clsx(styles.cellButton, styles.uploadButton)}
            disabled={disabled && !historyImport.busy}
            onClick={historyImport.busy ? historyImport.abort : () => inputRef.current?.click()}
          >
            {!historyImport.busy && <IconUploadOutline14 />}
            {historyImport.busy ? t('cancel') : importingHistory ? '导入中…' : t('upload')}
          </Button>
          <input
            ref={inputRef}
            type="file"
            accept=".zip,application/zip,application/x-zip-compressed"
            hidden
            onChange={(event) => {
              const file = event.target.files?.[0]
              event.target.value = ''
              if (file) {
                historyImport.select(file)
              }
            }}
          />
        </>
      }
    />
  )
}

/** 将全部会话及图片导出为 ZIP 文件，支持发送其他软件或保存到本机 */
const ExportHistory = ({ disabled }: { disabled: boolean }) => {
  const t = useTranslate()
  const empty = useChatStore((state) => state.sessions.length === 0)
  const [modalOpen, setModalOpen] = useState(false)
  const [exportMode, setExportMode] = useState<ExportDestination | null>(null)
  const [status, setStatus] = useState<Status>(null)
  const busy = exportMode !== null

  const onExport = async (mode: ExportDestination, format: ExportFormat) => {
    setExportMode(mode)
    setStatus(null)
    try {
      const res = await exportAndSaveHistory(mode, format)
      setModalOpen(false)
      if (res.savedPath) {
        setStatus({ key: 'historyExportSaved', params: { path: res.savedPath } })
      }
    } catch (error) {
      setStatus(errorStatus('historyExportFailed', error))
    } finally {
      setExportMode(null)
    }
  }

  return (
    <>
      <SettingCell
        label={t('exportAllLabel')}
        description={isNativeIos() ? t('historyExportDescriptionIos') : t('historyExportDescription')}
        status={status}
        action={
          <Button
            variant="outlined"
            size="m"
            className={styles.cellButton}
            disabled={disabled || busy || empty}
            onClick={() => setModalOpen(true)}
          >
            <IconDownloadOutline16 />
            {isNativeIos() ? t('exportAllSaveToIcloud') : t('exportAllDownload')}
          </Button>
        }
      />
      {modalOpen ? (
        <ExportActionModal
          title={t('exportAllLabel')}
          busy={busy}
          activeMode={exportMode}
          onSelect={(mode, format) => void onExport(mode, format)}
          onClose={() => setModalOpen(false)}
        />
      ) : null}
    </>
  )
}

/** 平台级上下文压缩知情同意开关组件（支持应用组紧凑行与数据管理页完整行双形态） */
const PlatformCompactionSwitch = ({ compact = false }: { compact?: boolean }) => {
  const t = useTranslate()
  const [pending, setPending] = useState<string | null>(null)
  const visible = useSettings(needsCompactionConsent)
  const enabled = useSettings(mayAutoCompact)
  if (!visible) {return null}
  const action = (
    <>
    <button
      type="button"
      role="switch"
      aria-checked={enabled}
      aria-label={t('platformCompactionLabel')}
      className={clsx(styles.switchTrack, enabled && styles.switchTrackOn)}
      onClick={() => {
        if (enabled) {
          setPlatformCompactionEnabled(false)
        } else {
          setPending(compactionScope())
        }
      }}
    >
      <span className={styles.switchThumb} />
    </button>
    {pending && (
      <Modal
        title={t('platformCompactionLabel')}
        className={styles.deleteConfirm}
        onClose={() => setPending(null)}
        footer={
          <div className={styles.deleteActions}>
            <Button variant="outlined" onClick={() => setPending(null)}>{t('cancel')}</Button>
            <Button variant="primary" onClick={() => {
              if (pending === compactionScope()) {setPlatformCompactionEnabled(true)}
              setPending(null)
            }}>{t('autoCompactCautionConfirmBtn')}</Button>
          </div>
        }
      >
        {t('platformCompactionNotice')}
      </Modal>
    )}
    </>
  )
  return compact ? (
    <div className={styles.groupRow}>
      <span className={styles.rowIcon}><IconDocOutline18 /></span>
      <span className={styles.rowLabel}>{t('platformCompactionLabel')}</span>
      {action}
    </div>
  ) : (
    <SettingCell
      label={t('platformCompactionLabel')}
      description={t('platformCompactionNotice')}
      status={null}
      action={action}
    />
  )
}

/** 应用设置分组内的“附带日期与环境上下文”开关行组件 */
const IncludeTimeContextRow = () => {
  const t = useTranslate()
  const enabled = useSettings((state) => state.includeTimeContext)

  return (
    <div className={styles.groupRow} title={t('settingsIncludeTimeContextHint')}>
      <span className={styles.rowIcon}>
        <IconSparkleOutline18 />
      </span>
      <span className={styles.rowLabel}>{t('settingsIncludeTimeContextLabel')}</span>
      <button
        type="button"
        role="switch"
        aria-checked={enabled}
        aria-label={t('settingsIncludeTimeContextLabel')}
        className={clsx(styles.switchTrack, enabled && styles.switchTrackOn)}
        onClick={() => setIncludeTimeContext(!enabled)}
      >
        <span className={styles.switchThumb} />
      </button>
    </div>
  )
}

const MAX_OUTPUT_TOKEN_PRESETS = ['4096', '8192', '16384', '32768', '65536', '131072'] as const

/** 应用设置分组内的“最大输出 Token”预设与自定义配置行组件 */
const MaxOutputTokensRow = () => {
  const t = useTranslate()
  const value = useSettings((state) => state.maxOutputTokens)
  const [customOpen, setCustomOpen] = useState(false)
  const [draft, setDraft] = useState(value ? String(value) : '')

  const selectedValue =
    value === null
      ? 'default'
      : (MAX_OUTPUT_TOKEN_PRESETS as readonly string[]).includes(String(value))
        ? String(value)
        : 'custom'

  const options = [
    { value: 'default', label: t('settingsMaxOutputTokensDefault') },
    ...MAX_OUTPUT_TOKEN_PRESETS.map((preset) => ({ value: preset, label: preset })),
    {
      value: 'custom',
      label:
        selectedValue === 'custom' && value !== null
          ? `${value} (${t('settingsMaxOutputTokensCustom')})`
          : t('settingsMaxOutputTokensCustom'),
    },
  ]

  const applyCustom = () => {
    const trimmed = draft.trim()
    if (!trimmed) {
      setMaxOutputTokens(null)
      setCustomOpen(false)
      return
    }
    const parsed = Number.parseInt(trimmed, 10)
    if (!Number.isFinite(parsed) || parsed < 256 || parsed > 131_072) {
      showToast({ key: 'settingsMaxOutputTokensInvalid', type: 'error' })
      return
    }
    setMaxOutputTokens(parsed)
    setCustomOpen(false)
  }

  return (
    <>
      <div className={styles.groupRow} title={t('settingsMaxOutputTokensHint')}>
        <span className={styles.rowIcon}>
          <IconSparkleOutline18 />
        </span>
        <span className={styles.rowLabel}>{t('settingsMaxOutputTokensLabel')}</span>
        <Select
          variant="inline"
          ariaLabel={t('settingsMaxOutputTokensLabel')}
          value={selectedValue}
          options={options}
          onChange={(next) => {
            if (next === 'default') {
              setMaxOutputTokens(null)
              setCustomOpen(false)
              return
            }
            if (next === 'custom') {
              setDraft(value ? String(value) : '')
              setCustomOpen(true)
              return
            }
            setMaxOutputTokens(Number.parseInt(next, 10))
            setCustomOpen(false)
          }}
        />
      </div>
      {customOpen ? (
        <div className={styles.groupRow} style={{ gap: 8 }}>
          <input
            type="text"
            inputMode="numeric"
            value={draft}
            placeholder={t('settingsMaxOutputTokensPlaceholder')}
            aria-label={t('settingsMaxOutputTokensLabel')}
            style={{
              flex: 1,
              height: 32,
              padding: '0 10px',
              borderRadius: 8,
              border: '1px solid var(--dsw-alias-border-l2)',
              background: 'var(--dsw-alias-bg-base)',
              color: 'var(--dsw-alias-label-primary)',
              fontSize: '0.875rem',
            }}
            onChange={(event) => setDraft(event.target.value.replace(/[^0-9]/g, '').slice(0, 6))}
            onKeyDown={(event) => {
              if (event.key === 'Enter') {
                applyCustom()
              } else if (event.key === 'Escape') {
                setCustomOpen(false)
              }
            }}
          />
          <Button size="s" onClick={applyCustom}>
            {t('settingsMaxOutputTokensApply')}
          </Button>
        </div>
      ) : null}
    </>
  )
}

/** 应用设置分组内的首轮自动生成对话标题开关行组件 */
const AutoGenerateTitleRow = () => {
  const t = useTranslate()
  const enabled = useSettings(effectiveAutoGenerateTitle)

  return (
    <div className={styles.groupRow} title={t('settingsAutoGenerateTitleHint')}>
      <span className={styles.rowIcon}>
        <IconSparkleOutline18 />
      </span>
      <span className={styles.rowLabel}>{t('settingsAutoGenerateTitleLabel')}</span>
      <button
        type="button"
        role="switch"
        aria-checked={enabled}
        aria-label={t('settingsAutoGenerateTitleLabel')}
        className={clsx(styles.switchTrack, enabled && styles.switchTrackOn)}
        onClick={() => {
          const next = !enabled
          setAutoGenerateTitle(next)
          if (!next) {
            cancelAllAutoTitleJobs()
          }
        }}
      >
        <span className={styles.switchThumb} />
      </button>
    </div>
  )
}

/** 应用设置分组内的全局上下文自动压缩快捷开关行组件 */
const GlobalAutoCompactRow = () => {
  const t = useTranslate()
  const needsConsent = useSettings(needsCompactionConsent)
  const enabled = useSettings((state) => state.autoCompactEnabled)
  const [busy, setBusy] = useState(false)
  const [confirmOnOpen, setConfirmOnOpen] = useState(false)

  const onToggle = () => {
    if (busy) {
      return
    }
    if (enabled) {
      setBusy(true)
      void disableAllAutoCompact()
        .then(() => {
          showToast({ key: 'settingsAutoCompactOffToast' })
        })
        .finally(() => setBusy(false))
      return
    }
    setConfirmOnOpen(true)
  }

  return (
    <>
      <div className={styles.groupRow}>
        <span className={styles.rowIcon}>
          <IconDocOutline18 />
        </span>
        <span className={styles.rowLabel}>{t('settingsAutoCompactLabel')}</span>
        <button
          type="button"
          role="switch"
          aria-checked={enabled}
          aria-label={t('settingsAutoCompactLabel')}
          disabled={busy}
          className={clsx(styles.switchTrack, enabled && styles.switchTrackOn)}
          onClick={onToggle}
        >
          <span className={styles.switchThumb} />
        </button>
      </div>
      {confirmOnOpen ? (
        <Modal
          title={t('autoCompactCautionTitle')}
          className={styles.deleteConfirm}
          onClose={() => setConfirmOnOpen(false)}
          footer={
            <div className={styles.deleteActions}>
              <Button variant="outlined" onClick={() => setConfirmOnOpen(false)}>
                {t('cancel')}
              </Button>
              <Button
                variant="primary"
                onClick={() => {
                  setConfirmOnOpen(false)
                  if (needsConsent) {setPlatformCompactionEnabled(true)}
                  setAutoCompactEnabled(true)
                  showToast({ key: 'settingsAutoCompactOnToast' })
                }}
              >
                {t('autoCompactCautionConfirmBtn')}
              </Button>
            </div>
          }
        >
          {t('autoCompactCautionDesc')}
          {needsConsent && <p>{t('platformCompactionNotice')}</p>}
        </Modal>
      ) : null}
    </>
  )
}

/** 数据管理页内的「上下文自动压缩与记忆」总控：支持开关启停（开启前风险提醒）+ 无损停用全部历史压缩块 */
const GlobalCompactionManagement = ({ disabled }: { disabled: boolean }) => {
  const t = useTranslate()
  const needsConsent = useSettings(needsCompactionConsent)
  const enabled = useSettings((state) => state.autoCompactEnabled)
  const [stats, setStats] = useState<{ withAutoCompact: number; withCompactions: number } | null>(
    null
  )
  const [busy, setBusy] = useState(false)
  const [confirmOpen, setConfirmOpen] = useState(false)
  const [confirmOnOpen, setConfirmOnOpen] = useState(false)

  const reloadStats = useCallback(() => {
    void inspectAllSessionsCompaction()
      .then((res) => setStats(res))
      .catch(() => {})
  }, [])

  useEffect(() => {
    reloadStats()
  }, [reloadStats])

  const onToggleGlobal = async () => {
    if (busy || disabled) {
      return
    }
    if (enabled) {
      setBusy(true)
      try {
        await disableAllAutoCompact()
        showToast({ key: 'settingsAutoCompactOffToast' })
        reloadStats()
      } finally {
        setBusy(false)
      }
      return
    }
    setConfirmOnOpen(true)
  }

  const onConfirmClearAll = async () => {
    if (busy) {
      return
    }
    setBusy(true)
    try {
      const count = await clearAllHistoryCompactions()
      setConfirmOpen(false)
      reloadStats()
      if (count > 0) {
        showToast({ key: 'settingsClearAllCompactionsDone', params: { count } })
      } else {
        showToast({ key: 'settingsClearAllCompactionsNone' })
      }
    } finally {
      setBusy(false)
    }
  }

  const clearDesc = stats
    ? `${t('settingsClearAllCompactionsDesc')}（当前 ${stats.withCompactions} 个对话含压缩记忆）`
    : t('settingsClearAllCompactionsDesc')

  return (
    <>
      <SettingCell
        label={t('settingsAutoCompactLabel')}
        description={enabled ? t('settingsAutoCompactDescOn') : t('settingsAutoCompactDescOff')}
        status={null}
        action={
          <button
            type="button"
            role="switch"
            aria-checked={enabled}
            aria-label={t('settingsAutoCompactLabel')}
            disabled={disabled || busy}
            className={clsx(styles.switchTrack, enabled && styles.switchTrackOn)}
            onClick={() => void onToggleGlobal()}
          >
            <span className={styles.switchThumb} />
          </button>
        }
      />
      <PlatformCompactionSwitch />
      <SettingCell
        label={t('settingsClearAllCompactionsLabel')}
        description={clearDesc}
        status={null}
        action={
          <Button
            variant="outlined"
            size="m"
            className={styles.cellButton}
            disabled={disabled || busy}
            onClick={() => setConfirmOpen(true)}
          >
            {t('settingsClearAllCompactionsBtn')}
          </Button>
        }
      />
      {confirmOnOpen ? (
        <Modal
          title={t('autoCompactCautionTitle')}
          className={styles.deleteConfirm}
          onClose={() => setConfirmOnOpen(false)}
          footer={
            <div className={styles.deleteActions}>
              <Button variant="outlined" onClick={() => setConfirmOnOpen(false)}>
                {t('cancel')}
              </Button>
              <Button
                variant="primary"
                onClick={() => {
                  setConfirmOnOpen(false)
                  if (needsConsent) {setPlatformCompactionEnabled(true)}
                  setAutoCompactEnabled(true)
                  showToast({ key: 'settingsAutoCompactOnToast' })
                  reloadStats()
                }}
              >
                {t('autoCompactCautionConfirmBtn')}
              </Button>
            </div>
          }
        >
          {t('autoCompactCautionDesc')}
          {needsConsent && <p>{t('platformCompactionNotice')}</p>}
        </Modal>
      ) : null}
      {confirmOpen ? (
        <Modal
          title={t('settingsClearAllCompactionsConfirmTitle')}
          className={styles.deleteConfirm}
          onClose={() => {
            if (!busy) {
              setConfirmOpen(false)
            }
          }}
          footer={
            <div className={styles.deleteActions}>
              <Button variant="outlined" disabled={busy} onClick={() => setConfirmOpen(false)}>
                {t('cancel')}
              </Button>
              <Button variant="primary" disabled={busy} onClick={() => void onConfirmClearAll()}>
                {t('settingsClearAllCompactionsBtn')}
              </Button>
            </div>
          }
        >
          {t('settingsClearAllCompactionsConfirmDesc')}
        </Modal>
      ) : null}
    </>
  )
}

/** iCloud 自动备份开关（iOS）：开启后每次进入应用把最新快照写入 ubiquity container */
const IcloudAutoBackup = ({ disabled }: { disabled: boolean }) => {
  const t = useTranslate()
  const enabled = useSettings((state) => state.icloudAutoBackup)
  const [available, setAvailable] = useState<boolean | null>(null)
  const [busy, setBusy] = useState(false)

  useEffect(() => {
    void DeepSeekMigration.icloudStatus()
      .then((res) => setAvailable(res.available))
      .catch(() => setAvailable(false))
  }, [])

  const onToggle = async () => {
    if (!enabled && available === false) {
      showToast({ key: 'icloudBackupUnavailable' })
      return
    }
    setBusy(true)
    try {
      setIcloudAutoBackup(!enabled)
      if (!enabled) {
        void maybeAutoBackupToIcloud()
      }
    } finally {
      setBusy(false)
    }
  }

  return (
    <SettingCell
      label={t('icloudAutoBackup')}
      description={t('icloudAutoBackupDescription')}
      status={null}
      action={
        <Button
          variant="outlined"
          size="m"
          className={styles.cellButton}
          disabled={disabled || busy}
          onClick={() => void onToggle()}
        >
          {t(enabled ? 'icloudBackupOn' : 'icloudBackupOff')}
        </Button>
      }
    />
  )
}
