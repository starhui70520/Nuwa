/**
 * @file AppUpdateModal.tsx
 * @description 跨端应用新版本发现与内联 APK 下载安装弹窗（模块职责：订阅 `useAppUpdateStore` 的待提示更新信息，展示当前版本与最新版本对比、Release Notes 更新说明，并在 Android 原生壳下呈现 APK 下载进度条与直接调起安装）。
 *
 * 调用链与组件层级：
 * - 上游调用方：应用根视图常驻挂载（由启动自动检查更新或设置页手动检查更新触发打开）。
 * - 下游依赖：`useAppUpdateStore`（`services/appUpdate.js`）、`isNativeAndroid`（`nativeBridge.js`）、`Modal`、`Button` 与 `useTranslate`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 下载锁止保护：`downloading === true` 期间隐藏标题栏关闭按钮并禁用「稍后更新」与主操作按钮，防止下载中断导致半截包状态不一致；非 Android APK 直装场景自动切换按钮文案为跳转外部发布页。
 */
import { useTranslate } from '../../i18n/index.js'
import { useAppUpdateStore } from '../../services/appUpdate.js'
import { isNativeAndroid } from '../../services/nativeBridge.js'
import { Button } from '../base/Button.js'
import { Modal } from '../base/Modal.js'
import styles from './AppUpdateModal.module.css'

/** 应用版本升级提示与下载进度模态框组件 */
export const AppUpdateModal = () => {
  const t = useTranslate()
  const modalUpdate = useAppUpdateStore((state) => state.modalUpdate)
  const downloading = useAppUpdateStore((state) => state.downloading)
  const progress = useAppUpdateStore((state) => state.progress)
  const closeModal = useAppUpdateStore((state) => state.closeModal)
  const installUpdate = useAppUpdateStore((state) => state.installUpdate)

  if (!modalUpdate) {
    return null
  }

  const canDirectInstall = isNativeAndroid() && Boolean(modalUpdate.apkUrl)

  return (
    <Modal
      title={t('updateModalTitle', { version: modalUpdate.latestVersion })}
      className={styles.modal}
      closable={!downloading}
      onClose={closeModal}
    >
      <div className={styles.body}>
        <div className={styles.meta}>
          <div>{t('updateCurrentVersion', { version: modalUpdate.currentVersion })}</div>
          <div>{t('updateLatestVersion', { version: modalUpdate.latestVersion })}</div>
        </div>
        <div className={styles.notes}>{modalUpdate.notes || t('updateNoNotes')}</div>
        {downloading ? (
          <div className={styles.progressWrap}>
            <div className={styles.progressTrack}>
              <div className={styles.progressBar} style={{ width: `${progress}%` }} />
            </div>
            <div className={styles.progressText}>{t('updateDownloading', { progress })}</div>
          </div>
        ) : null}
        <div className={styles.actions}>
          <Button variant="outlined" disabled={downloading} onClick={closeModal}>
            {t('updateLater')}
          </Button>
          <Button
            variant="primary"
            disabled={downloading}
            onClick={() => void installUpdate()}
          >
            {downloading
              ? t('updateDownloading', { progress })
              : canDirectInstall
                ? t('updateNow')
                : t('updateOpenRelease')}
          </Button>
        </div>
      </div>
    </Modal>
  )
}
