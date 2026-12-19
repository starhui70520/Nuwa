/**
 * @file FileCard.tsx
 * @description 通用文档附件卡片组件（模块职责：统一展示非图片类或无缩略图文件的类型图标、文件名、扩展名与体积，以及上传中/失败重试/移除/打开预览等交互态）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`DraftAttachments.tsx`（草稿待发送附件，传入 `onRemove`/`onRetry`）与 `MessageFile.tsx`（已发送历史消息附件，传入 `onOpen`）。
 * - 下游依赖：`FileIcon`（按扩展名着色图标）、`formatSize` / `getExtension`（`attachments.ts`）、`useTranslate` 与 `icons`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 交互分流：`status === 'error'` 时点击卡片触发 `onRetry`，`status === 'done'` 时触发 `onOpen`；右上角移除按钮显式调用 `event.stopPropagation()` 防止误触整卡点击。
 * - 视觉约束：仅在草稿可编辑/可重试态（`onRemove || onRetry`）下为错误文件渲染红色失败边框；历史消息中不可重试的异常附件保持常规边框与状态副标题。
 */
import clsx from 'clsx'
import type { ReactNode } from 'react'
import { useTranslate } from '../../i18n/index.js'
import { formatSize, getExtension } from '../../services/attachments.js'
import { IconCloseFill14, IconRefreshOutline16 } from '../base/icons.js'
import { FileIcon } from './FileIcon.js'
import styles from './FileCard.module.css'

/**
 * 文档文件卡片：图标 + 文件名 + 「扩展名 大小」或状态文案。
 * 输入框内失败时描边和说明标红；可重试时显示刷新图标，不可重试时常显红色删除按钮。
 * 消息里的不可重试文件保留普通边框和状态说明。
 */
export const FileCard = ({
  name,
  size,
  status = 'done',
  error,
  onRetry,
  onRemove,
  onOpen,
}: {
  name: string
  size: number
  status?: 'uploading' | 'done' | 'error'
  error?: string
  onRetry?: () => void
  onRemove?: () => void
  onOpen?: () => void
}) => {
  const t = useTranslate()
  const ext = getExtension(name)
  let icon: ReactNode = <FileIcon ext={ext} />
  let description = [ext, formatSize(size)].filter(Boolean).join(' ')
  if (status === 'uploading') {
    icon = <span className={styles.spinner} />
    description = t('uploadFileStatusUploading')
  } else if (status === 'error') {
    // 不可重试（过大、格式不支持）时保留文件图标并显示原因
    if (onRetry) {
      icon = <IconRefreshOutline16 />
    }
    description = error ?? t('uploadFileStatusFailed')
  }
  const onClick = status === 'error' ? onRetry : status === 'done' ? onOpen : undefined
  return (
    <div
      className={clsx(
        styles.card,
        onRemove && styles.editable,
        status === 'error' && (onRemove || onRetry) && styles.failed,
        onClick && styles.clickable
      )}
      title={
        status === 'error'
          ? onRetry
            ? t('uploadRetry', { message: description })
            : description
          : name
      }
      onClick={onClick}
    >
      <div className={clsx(styles.icon, status === 'error' && onRetry && styles.retry)}>{icon}</div>
      <div className={styles.content}>
        <div className={styles.caption}>{name}</div>
        <div className={styles.subCaption}>{description}</div>
      </div>
      {onRemove ? (
        <button
          type="button"
          className={clsx(styles.remove, status === 'error' && !onRetry && styles.invalidRemove)}
          aria-label={t('delete')}
          onClick={(event) => {
            event.stopPropagation()
            onRemove()
          }}
        >
          <IconCloseFill14 />
        </button>
      ) : null}
    </div>
  )
}
