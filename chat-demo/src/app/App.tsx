/**
 * 模块职责：Web / 混合端根视图组件，统筹鉴权路由分发、桌面/移动侧边栏布局、触摸手势抽屉、全局快捷键/返回键拦截、ZIP 拖拽导入与后台守护任务。
 * 调用链与依赖：由 `src/main.tsx` 挂载在 `ErrorBoundary` 内；下游驱动 `OnboardingScreen`、`Sider`/`MobileSider`、`SessionView`、`Welcome`、`SearchPanel`、`SettingsDialog`、`AppUpdateModal` 等视图及 `chat/store`、`backup`、`rankchordAccount`、`appUpdate` 等核心服务。
 * 核心约束：
 * - 未持有任何有效凭据（`!authenticated`）时仅渲染 `OnboardingScreen` 与 `Toast`，阻止会话主界面挂载；
 * - Android 物理返回键通过 `window.__NUWA_HANDLE_BACK__` 按「顶层弹窗 -> 移动侧边栏抽屉 -> 搜索面板」优先级消费；
 * - 移动端抽屉右滑展开/左滑收起手势须避让弹窗（`[role="dialog"]`）与内部横向可滚动容器（代码块/表格）；
 * - 切换活跃会话（`activeId`）时必须同步关闭搜索面板、停止 TTS 朗读并收起移动端抽屉。
 */
import { isArchiveDrag } from '../services/chat/fileDrop.js'
import clsx from 'clsx'
import { useEffect, useRef, useState } from 'react'
import { useTranslate } from '../i18n/index.js'
import { dismissLegacyRankAIFreeNotice, hasActiveCredential, useSettings } from '../services/settings.js'
import { isLegacyWebView } from '../services/nativeBridge.js'
import { useIsMobile, useMobileViewport, usePreventPageScroll } from './viewport.js'
import { bindMigrationBridge, runZipImport } from '../services/chat/migrationBridge.js'
import { maybeAutoBackupToIcloud } from '../services/chat/backup.js'
import {
  bindChatPersistence,
  initChat,
  retrySaveSessions,
  selectSession,
  useChatStore,
} from '../services/chat/store.js'
import { MigrationPromptModal } from '../components/onboarding/MigrationPromptModal.js'
import { OnboardingScreen } from '../components/onboarding/OnboardingScreen.js'
import { SearchPanel } from '../components/search/SearchPanel.js'
import { closeSearchPanel, useSearchPanel } from '../components/search/searchPanelState.js'
import { SessionView } from '../components/session/SessionView.js'
import { MobileHeader } from '../components/session/MobileHeader.js'
import { Welcome } from '../components/session/Welcome.js'
import { AppUpdateModal } from '../components/settings/AppUpdateModal.js'
import { SettingsDialog } from '../components/settings/SettingsDialog.js'
import { startAppUpdateWatcher } from '../services/appUpdate.js'
import { syncRankChordOnActive } from '../services/api/rankchordAccount.js'
import { Toast } from '../components/base/Toast.js'
import { showToast } from '../components/base/toastState.js'
import { onUploadNotice } from '../services/attachments.js'
import { Button } from '../components/base/Button.js'
import { handleTopModalBack, Modal } from '../components/base/Modal.js'
import { RankChordAuthForm } from '../components/settings/RankChordAuthForm.js'
import { stopReadAloud } from '../services/speech/readAloud.js'
import { CollapsedSider } from '../components/sider/CollapsedSider.js'
import {
  closeMobileSider,
  openMobileSider,
  setMobileSiderDrag,
  useMobileSider,
} from '../components/sider/mobileSiderState.js'
import { MobileSider, Sider } from '../components/sider/Sider.js'
import styles from './App.module.css'

/**
 * 应用顶层根组件：连接全局设置、会话仓库、移动端视觉视口适配与跨端生命周期副作用。
 */
export const App = () => {
  const t = useTranslate()
  const isMobile = useIsMobile()
  const locale = useSettings((state) => state.locale)
  const authenticated = useSettings((state) => hasActiveCredential(state))
  const showMigrationPrompt = useSettings((state) => state.showMigrationPrompt)
  const legacyFreeNotice = useSettings((state) => state.legacyRankAIFreeNotice)
  const [rcUpgradeLoginOpen, setRcUpgradeLoginOpen] = useState(false)
  // 移动端侧边栏以独立抽屉管理开合状态
  const siderCollapsed = useSettings((state) => state.siderCollapsed) && !isMobile
  const ready = useChatStore((state) => state.ready)
  const initError = useChatStore((state) => state.initError)
  const saveError = useChatStore((state) => Object.values(state.sessionSaveErrors).some(Boolean))
  const importingHistory = useChatStore((state) => state.importingHistory)
  const importProgress = useChatStore((state) => state.importProgress)
  const session = useChatStore((state) =>
    state.activeId !== null && Object.hasOwn(state.sessionCache, state.activeId)
      ? state.sessionCache[state.activeId]
      : undefined
  )
  const sessionLoadError = useChatStore((state) =>
    state.activeId === null ? false : state.sessionLoadErrors[state.activeId] === true
  )
  const frameRef = useMobileViewport(isMobile)
  const streaming = useChatStore((state) =>
    state.activeId === null ? false : Object.hasOwn(state.streaming, state.activeId)
  )
  const activeId = useChatStore((state) => state.activeId)
  const mobileSiderOpen = useMobileSider((state) => state.open)
  const mobileSiderDrag = useMobileSider((state) => state.dragProgress)
  const [zipDragging, setZipDragging] = useState(false)
  const dragDepth = useRef(0)

  // Android 返回键 / 系统侧滑返回：按层级优先关闭最上层弹窗/设置 → 收起侧边栏 → 关闭搜索面板
  useEffect(() => {
    const win = window as Window & { __NUWA_HANDLE_BACK__?: () => boolean }
    win.__NUWA_HANDLE_BACK__ = () => {
      if (handleTopModalBack()) {
        return true
      }
      if (useMobileSider.getState().open) {
        closeMobileSider()
        return true
      }
      if (useSearchPanel.getState().entry !== null) {
        closeSearchPanel()
        return true
      }
      return false
    }
    return () => {
      delete win.__NUWA_HANDLE_BACK__
    }
  }, [])

  // 移动端侧边栏跟手滑动：右滑划入展开，左滑划出收起
  useEffect(() => {
    if (!isMobile || !authenticated) {
      return
    }
    const frame = frameRef.current
    if (!frame) {
      return
    }
    const getDrawerWidth = () => Math.min(window.innerWidth * 0.82, 310)
    const isHorizontallyScrollable = (node: EventTarget | null) => {
      let el = node instanceof HTMLElement ? node : null
      while (el && el !== frame) {
        if (el.scrollWidth > el.clientWidth + 4) {
          const overflowX = getComputedStyle(el).overflowX
          if (overflowX === 'auto' || overflowX === 'scroll') {
            return true
          }
        }
        el = el.parentElement
      }
      return false
    }

    let startX = 0
    let startY = 0
    let startTime = 0
    let initialOpen = false
    let tracking = false
    let dragging = false
    let latestProgress = 0

    const onTouchStart = (event: TouchEvent) => {
      if (event.touches.length !== 1) {
        tracking = false
        return
      }
      // 有弹窗打开时不拦截侧边栏滑动
      if (document.querySelector('[role="dialog"]')) {
        tracking = false
        return
      }
      const touch = event.touches[0]
      initialOpen = useMobileSider.getState().open
      // 关闭态：避免抢占横向滚动代码块/表格，且避开极边缘（<12px）交给系统手势；支持屏幕左侧 12~160px 或非横向滚动区右滑
      if (!initialOpen && isHorizontallyScrollable(event.target)) {
        tracking = false
        return
      }
      startX = touch.clientX
      startY = touch.clientY
      startTime = Date.now()
      tracking = true
      dragging = false
      latestProgress = initialOpen ? 1 : 0
    }

    const onTouchMove = (event: TouchEvent) => {
      if (!tracking || event.touches.length !== 1) {
        return
      }
      const touch = event.touches[0]
      const dx = touch.clientX - startX
      const dy = touch.clientY - startY
      if (!dragging) {
        if (Math.abs(dx) < 12 && Math.abs(dy) < 12) {
          return
        }
        // 纵向滚动为主则放弃横向手势
        if (Math.abs(dx) <= Math.abs(dy) * 1.25) {
          tracking = false
          return
        }
        // 关闭态只认向右滑，打开态只认向左滑
        if ((!initialOpen && dx <= 0) || (initialOpen && dx >= 0)) {
          tracking = false
          return
        }
        dragging = true
      }
      const width = getDrawerWidth()
      latestProgress = initialOpen
        ? Math.max(0, Math.min(1, 1 + dx / width))
        : Math.max(0, Math.min(1, dx / width))
      setMobileSiderDrag(latestProgress)
      if (event.cancelable) {
        event.preventDefault()
      }
    }

    const onTouchEnd = () => {
      if (!dragging) {
        tracking = false
        return
      }
      const elapsed = Math.max(1, Date.now() - startTime)
      const deltaProgress = latestProgress - (initialOpen ? 1 : 0)
      const velocity = (deltaProgress * getDrawerWidth()) / elapsed
      tracking = false
      dragging = false
      if (initialOpen) {
        if (latestProgress < 0.72 || velocity < -0.4) {
          closeMobileSider()
        } else {
          openMobileSider()
        }
      } else if (latestProgress > 0.28 || velocity > 0.4) {
        openMobileSider()
      } else {
        closeMobileSider()
      }
    }

    frame.addEventListener('touchstart', onTouchStart, { passive: true })
    frame.addEventListener('touchmove', onTouchMove, { passive: false })
    frame.addEventListener('touchend', onTouchEnd, { passive: true })
    frame.addEventListener('touchcancel', onTouchEnd, { passive: true })
    return () => {
      frame.removeEventListener('touchstart', onTouchStart)
      frame.removeEventListener('touchmove', onTouchMove)
      frame.removeEventListener('touchend', onTouchEnd)
      frame.removeEventListener('touchcancel', onTouchEnd)
    }
  }, [isMobile, authenticated, frameRef])

  usePreventPageScroll(isMobile)

  useEffect(() => {
    document.documentElement.lang = locale
  }, [locale])

  // 文件数、存储空间达到上限时，附件上只显示「上传失败」，原因用 toast 说明
  useEffect(() => onUploadNotice(showToast), [])
  useEffect(bindChatPersistence, [])

  // 搜索结果面板只属于当前会话
  useEffect(closeSearchPanel, [activeId])
  // 切换会话或退出登录（鉴权失效回落到登录页）时停止朗读，避免音频在登录页后台幽灵续播（FL-26）。
  useEffect(stopReadAloud, [activeId, authenticated])
  // 移动端选中会话、切换布局后收起抽屉
  useEffect(closeMobileSider, [activeId, isMobile])

  useEffect(() => {
    void initChat()
  }, [])

  useEffect(bindMigrationBridge, [])
  useEffect(() => {
    if (ready && !importingHistory) {
      void maybeAutoBackupToIcloud()
    }
  }, [ready, importingHistory])
  useEffect(() => {
    const stopUpdateWatcher = startAppUpdateWatcher()
    void syncRankChordOnActive()
    const onVisibility = () => {
      if (document.visibilityState === 'visible') {
        void syncRankChordOnActive()
      }
    }
    document.addEventListener('visibilitychange', onVisibility)
    return () => {
      document.removeEventListener('visibilitychange', onVisibility)
      stopUpdateWatcher()
    }
  }, [])

  useEffect(() => {
    const isFileDrag = (event: DragEvent) =>
      Array.from(event.dataTransfer?.types ?? []).includes('Files')

    const isZipFileDrag = (event: DragEvent) =>
      isFileDrag(event) && isArchiveDrag(event.dataTransfer)

    const resetDrag = () => {
      dragDepth.current = 0
      setZipDragging(false)
    }

    const onDragEnter = (event: DragEvent) => {
      if (!isZipFileDrag(event)) {
        return
      }
      event.preventDefault()
      dragDepth.current += 1
      setZipDragging(true)
    }

    const onDragOver = (event: DragEvent) => {
      if (isFileDrag(event)) {
        event.preventDefault()
      }
    }

    const onDragLeave = (event: DragEvent) => {
      const leftViewport =
        event.relatedTarget === null &&
        (event.clientX <= 0 ||
          event.clientY <= 0 ||
          event.clientX >= window.innerWidth ||
          event.clientY >= window.innerHeight)
      if (leftViewport) {
        resetDrag()
        return
      }
      if (!isZipFileDrag(event)) {
        return
      }
      dragDepth.current = Math.max(0, dragDepth.current - 1)
      if (dragDepth.current === 0) {
        setZipDragging(false)
      }
    }

    const onDrop = (event: DragEvent) => {
      const fileDrag = isFileDrag(event)
      resetDrag()
      if (!fileDrag) {
        return
      }
      const files = Array.from(event.dataTransfer?.files ?? [])
      const zip = files.find((file) => file.name.toLowerCase().endsWith('.zip'))
      if (zip) {
        event.preventDefault()
        void runZipImport(zip).catch(() => {})
      }
    }

    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === 'Escape' && dragDepth.current > 0) {
        resetDrag()
      }
    }

    const onVisibilityChange = () => {
      if (document.hidden) {
        resetDrag()
      }
    }

    window.addEventListener('dragenter', onDragEnter)
    window.addEventListener('dragover', onDragOver)
    window.addEventListener('dragleave', onDragLeave)
    window.addEventListener('drop', onDrop)
    window.addEventListener('dragend', resetDrag)
    window.addEventListener('blur', resetDrag)
    window.addEventListener('keydown', onKeyDown, true)
    document.addEventListener('visibilitychange', onVisibilityChange)
    return () => {
      window.removeEventListener('dragenter', onDragEnter)
      window.removeEventListener('dragover', onDragOver)
      window.removeEventListener('dragleave', onDragLeave)
      window.removeEventListener('drop', onDrop)
      window.removeEventListener('dragend', resetDrag)
      window.removeEventListener('blur', resetDrag)
      window.removeEventListener('keydown', onKeyDown, true)
      document.removeEventListener('visibilitychange', onVisibilityChange)
    }
  }, [])

  if (!authenticated) {
    return (
      <>
        <OnboardingScreen />
        <Toast />
      </>
    )
  }

  return (
    <>
      <div ref={frameRef} className={styles.frame}>
        {isMobile ? <MobileSider /> : siderCollapsed ? null : <Sider />}
        <main
          className={clsx(
            styles.main,
            isMobile && mobileSiderOpen && mobileSiderDrag === null && styles.mainPushed,
            isMobile && mobileSiderDrag !== null && styles.mainDragging
          )}
          style={
            isMobile && mobileSiderDrag !== null
              ? {
                  transform: `translateX(${mobileSiderDrag * Math.min(window.innerWidth * 0.82, 310)}px) scale(${1 - 0.05 * mobileSiderDrag})`,
                  borderRadius: `${24 * mobileSiderDrag}px`,
                }
              : undefined
          }
        >
          {isMobile && mobileSiderOpen ? (
            <div className={styles.pushedShield} onClick={closeMobileSider} />
          ) : null}
          {importingHistory ? (
            <div className={styles.importingBanner} role="status" aria-live="polite">
              <span>
                {importProgress?.phase === 'merging'
                  ? `正在写入本地数据库（共 ${importProgress.sessions} 个会话）…`
                  : importProgress && importProgress.sessions > 0
                    ? `正在导入历史对话 · 已读取 ${importProgress.sessions} 个会话${
                        importProgress.images > 0 ? `，${importProgress.images} 个附件` : ''
                      }…`
                    : t('importingHistoryBanner')}
              </span>
            </div>
          ) : null}
          {saveError ? (
            <div className={styles.saveError} role="alert">
              <span>{t('sessionSaveFailed')}</span>
              <Button
                variant="outlined"
                size="s"
                disabled={importingHistory}
                onClick={retrySaveSessions}
              >
                {t('retry')}
              </Button>
            </div>
          ) : null}
          <div className={styles.content}>
            {siderCollapsed ? <CollapsedSider /> : null}
            {!ready || (activeId !== null && !session) ? (
              <div className={styles.loadingView}>
                {isMobile ? <MobileHeader /> : null}
                <div className={styles.loadingState} role="status" aria-live="polite">
                  <span>
                    {(!ready ? initError : sessionLoadError)
                      ? t(!ready ? 'sessionListLoadFailed' : 'sessionLoadFailed')
                      : t('sessionLoading')}
                  </span>
                  {(!ready ? initError : sessionLoadError) ? (
                    <Button
                      variant="outlined"
                      size="m"
                      onClick={() => {
                        if (!ready) {
                          void initChat()
                        } else if (activeId !== null) {
                          selectSession(activeId)
                        }
                      }}
                    >
                      {t('retry')}
                    </Button>
                  ) : null}
                </div>
              </div>
            ) : session ? (
              <SessionView
                session={session}
                streaming={streaming}
                siderCollapsed={siderCollapsed}
              />
            ) : (
              <Welcome />
            )}
          </div>
        </main>
        <SearchPanel />
      </div>
      {showMigrationPrompt && !isLegacyWebView() ? <MigrationPromptModal /> : null}
      {legacyFreeNotice ? (
        <Modal
          title={t('legacyFreeUpgradeTitle')}
          onClose={dismissLegacyRankAIFreeNotice}
          footer={
            <>
              <Button variant="outlined" onClick={dismissLegacyRankAIFreeNotice}>
                {t('legacyFreeUpgradeLater')}
              </Button>
              <Button
                variant="primary"
                onClick={() => {
                  dismissLegacyRankAIFreeNotice()
                  setRcUpgradeLoginOpen(true)
                }}
              >
                {t('legacyFreeUpgradeLogin')}
              </Button>
            </>
          }
        >
          {t('legacyFreeUpgradeDesc')}
        </Modal>
      ) : null}
      {rcUpgradeLoginOpen ? (
        <Modal title={t('rcAccountLoginTitle')} onClose={() => setRcUpgradeLoginOpen(false)}>
          <RankChordAuthForm activate onSuccess={() => setRcUpgradeLoginOpen(false)} />
        </Modal>
      ) : null}
      <SettingsDialog />
      <AppUpdateModal />
      <Toast />
      {zipDragging ? (
        <div className={styles.dropOverlay}>
          <div className={styles.dropCard}>{t('migrationDropOverlay')}</div>
        </div>
      ) : null}
    </>
  )
}
