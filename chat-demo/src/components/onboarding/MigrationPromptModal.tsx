/**
 * @file MigrationPromptModal.tsx
 * @description 首次启动或升级后的历史会话一键迁移与 ZIP 备份导入引导弹窗（模块职责：引导用户通过原生桥接一键迁移旧版数据或手动选择本地 `.zip` 导出包恢复聊天记录）。
 *
 * 调用链与组件层级：
 * - 上游调用方：应用根视图（当设置项中待展示迁移提示标志激活时挂载）。
 * - 下游依赖：`triggerOneClickMigration` / `runZipImport`（`services/chat/migrationBridge.js`）、`dismissMigrationPrompt`（`services/settings.js`）、`Modal` 与 `Button`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 用户点击「一键迁移」、「稍后」或成功选定本地 ZIP 文件后立即调用 `dismissMigrationPrompt()` 持久化关闭提示态，避免重复打扰；隐藏 `<input type="file">` 在读取后重置 `value = ''` 支持重复选同一文件。
 */
import { useRef } from 'react'
import logoUrl from '../../assets/logo.png'
import { useTranslate } from '../../i18n/index.js'
import { runZipImport, triggerOneClickMigration } from '../../services/chat/migrationBridge.js'
import { dismissMigrationPrompt } from '../../services/settings.js'
import { Button } from '../base/Button.js'
import { Modal } from '../base/Modal.js'
import styles from './MigrationPromptModal.module.css'

/** 历史会话数据迁移引导弹窗组件 */
export const MigrationPromptModal = () => {
  const t = useTranslate()
  const fileRef = useRef<HTMLInputElement>(null)

  return (
    <Modal title={t('migrationPromptTitle')} className={styles.modal} onClose={dismissMigrationPrompt}>
      <div className={styles.body}>
        <img src={logoUrl} alt="Nuwa" className={styles.logo} />
        <div className={styles.description}>{t('migrationPromptDescription')}</div>
        <div className={styles.actions}>
          <Button
            variant="primary"
            block
            onClick={() => {
              dismissMigrationPrompt()
              void triggerOneClickMigration().catch(() => {})
            }}
          >
            {t('migrationPromptOneClick')}
          </Button>
          <Button variant="outlined" block onClick={() => fileRef.current?.click()}>
            {t('migrationPromptUploadZip')}
          </Button>
          <Button variant="outlined" block onClick={dismissMigrationPrompt}>
            {t('migrationPromptLater')}
          </Button>
        </div>
        <input
          ref={fileRef}
          type="file"
          accept=".zip,application/zip,application/x-zip-compressed"
          hidden
          onChange={(event) => {
            const file = event.target.files?.[0]
            event.target.value = ''
            if (file) {
              dismissMigrationPrompt()
              void runZipImport(file).catch(() => {})
            }
          }}
        />
      </div>
    </Modal>
  )
}
