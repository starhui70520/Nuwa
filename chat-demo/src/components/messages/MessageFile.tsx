/**
 * @file MessageFile.tsx
 * @description 已发送用户消息内的图片与文档附件渲染组件（模块职责：从 IndexedDB 异步读取附件二进制原件，按图片缩略图或 `FileCard` 文档卡片展示，支持补传进度/失败重试、全屏图片预览及文档导出保存）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`UserMessage.tsx`（遍历渲染用户消息携带的 `message.files` 列表）。
 * - 下游依赖：`loadMessageFile`（`services/chat/store.js`）、`saveMessageDocument`（文档另存为/分享）、`useUploads`、`ImagePreviewModal`、`FileCard` 与 `Tooltip`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 资源生命周期：`useFileUrl` 为图片 Blob 创建 `URL.createObjectURL` 并在组件卸载或 `id` 切换时严格调用 `URL.revokeObjectURL` 释放浏览器内存；利用 `cancelled` 标志规避异步竞态。
 * - 失效补传反馈：当历史附件尚无 `serverId` 而触发后台重新上传时，在原图缩略图之上叠加半透明加载蒙层或可点击重试蒙层，避免视觉闪白。
 */
import clsx from 'clsx'
import { useEffect, useState } from 'react'
import { useTranslate } from '../../i18n/index.js'
import { useUploads } from '../../services/attachments.js'
import { saveMessageDocument } from '../../services/chat/messageDocument.js'
import { loadMessageFile } from '../../services/chat/store.js'
import { showToast } from '../base/toastState.js'
import type { FileAttachment } from '../../services/chat/types.js'
import { IconPhotoErrorFill20, IconRefreshOutline16 } from '../base/icons.js'
import { ImagePreviewModal } from '../base/ImagePreviewModal.js'
import { Tooltip } from '../base/Tooltip.js'
import { FileCard } from '../files/FileCard.js'
import styles from './MessageFile.module.css'

/** 从待存队列或主库读取原件，undefined 表示加载中，null 表示原件缺失。 */
const useFileUrl = (id: string, isImage: boolean) => {
  const [fileUrl, setFileUrl] = useState<{
    id: string
    url: string | null
    document?: Blob
  } | null>(null)
  useEffect(() => {
    let objectUrl: string | null = null
    let cancelled = false
    loadMessageFile(id)
      .catch(() => undefined)
      .then((blob) => {
        if (!cancelled) {
          objectUrl = blob && isImage ? URL.createObjectURL(blob) : null
          setFileUrl({ id, url: objectUrl, document: !isImage ? blob : undefined })
        }
      })
    return () => {
      cancelled = true
      if (objectUrl) {
        URL.revokeObjectURL(objectUrl)
      }
    }
  }, [id, isImage])
  return fileUrl?.id === id ? fileUrl : undefined
}

/** 历史或失效附件的补传状态：只在还没有 serverId 时显示 */
const useUploadState = (file: FileAttachment) =>
  useUploads((state) => {
    if (file.serverId) {
      return null
    }
    const task = state.tasks[file.id]
    return task?.status === 'uploading' || task?.status === 'error' ? task : null
  })

/**
 * 消息里的附件：
 * - 图片：纯图片显示 120×120 缩略图，与文件混排时为 64×64；上传中显示 loading 蒙层，
 *   上传失败显示品牌色描边 + 中心重试图标（可重试）或 photo-error 图标（不可重试）。
 * - 文件：显示文件卡片。
 */
export const MessageFile = ({
  file,
  onRetry,
}: {
  file: FileAttachment
  /** 本条消息补传失败且可重试时提供 */
  onRetry: (() => void) | null
}) => {
  const t = useTranslate()
  const original = useFileUrl(file.id, file.isImage)
  const url = original?.url
  const documentFile = original?.document
  const [failedUrl, setFailedUrl] = useState<string | null>(null)
  const [previewOpen, setPreviewOpen] = useState(false)
  const upload = useUploadState(file)
  const uploading = upload?.status === 'uploading'
  const failed = upload?.status === 'error'
  const retryable = failed && upload.retryable
  const errorText = failed ? t(upload.error.key, upload.error.params) : undefined

  const retry = retryable ? onRetry : null

  if (file.isImage && url !== null) {
    const preview = url ? (
      failedUrl === url ? (
        <span className={styles.failedIcon} role="img" aria-label={file.name}>
          <IconPhotoErrorFill20 />
        </span>
      ) : (
        <img src={url} alt={file.name} onError={() => setFailedUrl(url)} />
      )
    ) : null

    // 上传中：本地原件已在 IndexedDB，先垫在蒙层下显示，避免只有一块灰色占位
    if (uploading) {
      return (
        <div className={clsx(styles.image, styles.imageThumb)} title={file.name}>
          {preview}
          <div className={styles.overlay}>
            <span className={styles.spinner} />
          </div>
        </div>
      )
    }

    // 「上传失败」只显示状态，其余原因写在图片底部的渐变上
    const reason =
      errorText && errorText !== t('uploadFileStatusFailed') ? (
        <span className={styles.reason}>{errorText}</span>
      ) : null

    // 上传失败不可重试：保留缩略图，底部渐变显示原因
    if (failed && !retry) {
      return (
        <div
          className={clsx(styles.image, styles.imageThumb)}
          title={errorText}
          aria-label={errorText}
        >
          {preview ?? (
            <span className={styles.failedIcon}>
              <IconPhotoErrorFill20 />
            </span>
          )}
          {reason}
        </div>
      )
    }

    // 上传失败可重试：缩略图 + 红色描边 + 蒙层重试图标，原因在底部
    if (failed && retry) {
      const retryLabel = t('uploadRetry', { message: errorText ?? t('uploadFileStatusFailed') })
      return (
        <Tooltip content={retryLabel}>
          <button
            type="button"
            className={clsx(styles.image, styles.imageThumb, styles.retryImage)}
            aria-label={retryLabel}
            onClick={retry}
          >
            {preview}
            <div className={clsx(styles.overlay, styles.retryOverlay)}>
              <IconRefreshOutline16 />
            </div>
            {reason}
          </button>
        </Tooltip>
      )
    }

    // 正常态：应用内全屏预览（支持系统返回键关闭与超长图缩放滚动）
    return url ? (
      <>
        <button
          type="button"
          className={clsx(styles.image, styles.imageThumb)}
          title={file.name}
          aria-label={file.name}
          onClick={() => setPreviewOpen(true)}
        >
          {preview}
        </button>
        {previewOpen ? (
          <ImagePreviewModal src={url} name={file.name} onClose={() => setPreviewOpen(false)} />
        ) : null}
      </>
    ) : (
      // 原件还没加载出来（极短暂）
      <div className={styles.image} />
    )
  }

  return (
    <FileCard
      name={file.name}
      size={file.size}
      status={uploading ? 'uploading' : failed ? 'error' : 'done'}
      error={errorText}
      onRetry={retry ?? undefined}
      onOpen={documentFile && !upload ? () => {
        void saveMessageDocument(file.name, documentFile).catch(() => {
          showToast({ key: 'attachmentSaveFailed', type: 'error' })
        })
      } : undefined}
    />
  )
}
