/**
 * @file ExportActionModal.tsx
 * @description 数据导出目标选择弹窗（模块职责：提供「发送到其他软件/系统分享」与「保存到本机」两种备份导出方式的交互选择面板）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`Sider`（单会话/批量导出）、`SettingsDialog`（全量聊天记录导出）等备份入口。
 * - 下游依赖：`Modal` 基础弹窗、`Button`、`icons`、`useTranslate` 国际化钩子及 `ExportDestination` 类型契约。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - `busy` 导出执行期间锁定遮罩/Esc 关闭与所有操作按钮，并根据 `activeMode` 将对应选项标题切换为「正在导出」状态提示，防止并发重入。
 * - 装饰性图标设置 `aria-hidden="true"`，由按钮内标题与描述文本向辅助技术提供完整标签。
 */
import { useState } from 'react'
import { clsx } from 'clsx'
import { useTranslate } from '../../i18n/index.js'
import type { ExportDestination, ExportFormat } from '../../services/chat/backup.js'
import { Button } from './Button.js'
import styles from './ExportActionModal.module.css'
import { IconDownloadOutline16, IconUploadOutline14 } from './icons.js'
import { Modal } from './Modal.js'

/** 导出方式与格式选择弹窗：支持切换 Nuwa 备份 (.zip) / Markdown 文档 (.md)，再选择系统分享或保存到本机 */
export const ExportActionModal = ({
  title,
  busy = false,
  activeMode = null,
  supportsMarkdown = true,
  onSelect,
  onClose,
}: {
  title: string
  busy?: boolean
  activeMode?: ExportDestination | null
  supportsMarkdown?: boolean
  onSelect: (mode: ExportDestination, format: ExportFormat) => void
  onClose: () => void
}) => {
  const t = useTranslate()
  const [format, setFormat] = useState<ExportFormat>('zip')
  const isMarkdown = supportsMarkdown && format === 'md'

  return (
    <Modal
      title={title}
      className={styles.modal}
      onClose={() => {
        if (!busy) {
          onClose()
        }
      }}
      footer={
        <Button variant="outlined" size="m" disabled={busy} onClick={onClose}>
          {t('cancel')}
        </Button>
      }
    >
      {supportsMarkdown ? (
        <div className={styles.formatTabs} role="tablist" aria-label={title}>
          <button
            type="button"
            role="tab"
            aria-selected={format === 'zip'}
            disabled={busy}
            className={clsx(styles.formatTab, format === 'zip' && styles.formatTabActive)}
            onClick={() => setFormat('zip')}
          >
            {t('exportFormatZip')}
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={format === 'md'}
            disabled={busy}
            className={clsx(styles.formatTab, format === 'md' && styles.formatTabActive)}
            onClick={() => setFormat('md')}
          >
            {t('exportFormatMarkdown')}
          </button>
        </div>
      ) : null}
      <div className={styles.options}>
        <button
          type="button"
          className={styles.optionBtn}
          disabled={busy}
          onClick={() => onSelect('share', isMarkdown ? 'md' : 'zip')}
        >
          <span className={styles.optionIcon} aria-hidden="true">
            <IconUploadOutline14 />
          </span>
          <span className={styles.optionBody}>
            <span className={styles.optionTitle}>
              {busy && activeMode === 'share' ? t('exporting') : t('exportOptionShare')}
            </span>
            <span className={styles.optionDesc}>
              {isMarkdown ? t('exportOptionShareMarkdownDesc') : t('exportOptionShareDesc')}
            </span>
          </span>
        </button>

        <button
          type="button"
          className={styles.optionBtn}
          disabled={busy}
          onClick={() => onSelect('save', isMarkdown ? 'md' : 'zip')}
        >
          <span className={styles.optionIcon} aria-hidden="true">
            <IconDownloadOutline16 />
          </span>
          <span className={styles.optionBody}>
            <span className={styles.optionTitle}>
              {busy && activeMode === 'save' ? t('exporting') : t('exportOptionSave')}
            </span>
            <span className={styles.optionDesc}>
              {isMarkdown ? t('exportOptionSaveMarkdownDesc') : t('exportOptionSaveDesc')}
            </span>
          </span>
        </button>
      </div>
    </Modal>
  )
}
