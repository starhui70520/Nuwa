/**
 * @file UserMessage.tsx
 * @description 用户已发送消息卡片与分叉重编辑组件（模块职责：展示用户消息关联的图片/文档附件网格、文本气泡、复制/重编辑按钮与版本分支切换器，并支持原地展开自适应高度编辑器创建新对话分支）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`MessageList.tsx`（遍历可见消息流中的 `role === 'user'` 节点）。
 * - 下游依赖：`MessageFile`、`CopyButton`、`BranchSwitcher`、`editMessage` / `retryUpload`（`services/chat/store.js`）、`ensureApiKey` 与 `stopReadAloud`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 高度上限自适应：进入 `editing` 编辑态后在 `useLayoutEffect` 中按 `scrollHeight` 动态调整 `<textarea>` 高度，封顶 202px 后转为内部滚动。
 * - 快捷键与发送守卫：非 IME 组合态下按 `Escape` 退出编辑，桌面端按 `Enter`（不含 `Shift`/`Ctrl`）提交编辑并自动创建新消息分支；流式生成忙态（`busy`）或文本为空且无附件时锁定发送。
 */
import { useTranslate } from '../../i18n/index.js'
import clsx from 'clsx'
import { memo, useLayoutEffect, useRef, useState } from 'react'
import { useIsMobile } from '../../app/viewport.js'
import { isNativeAndroid, isNativeIos } from '../../services/nativeBridge.js'
import { IconEditOutline16 } from '../base/icons.js'
import { editMessage, retryUpload } from '../../services/chat/store.js'
import { stopReadAloud } from '../../services/speech/readAloud.js'
import type { UserMessage as UserMessageType } from '../../services/chat/types.js'
import { Button } from '../base/Button.js'
import { IconButton } from '../base/IconButton.js'
import { ensureApiKey } from '../settings/settingsDialogState.js'
import {
  BranchSwitcher,
  type MessageVersions,
  type SelectMessageVersion,
} from './BranchSwitcher.js'
import { MessageFile } from './MessageFile.js'
import { CopyButton } from './CopyButton.js'
import { SelectCopyButton } from './SelectCopyButton.js'
import styles from './UserMessage.module.css'

/** 检测当前主输入设备是否为触屏等粗指针（涵盖横屏平板与触屏设备） */
const isCoarsePointer = () =>
  typeof window !== 'undefined' &&
  typeof window.matchMedia === 'function' &&
  window.matchMedia('(pointer: coarse)').matches

/** 用户提问气泡与内联分支编辑器组件 */
export const UserMessage = memo(function UserMessage({
  sessionId,
  message,
  retryUploadId,
  isFirst,
  isLast,
  busy,
  versions,
  onSelectVersion,
  onDeleteBranch,
  onPruneOtherBranches,
}: {
  sessionId: string
  message: UserMessageType
  /** 回答因补传附件失败可重试时为该回答 id */
  retryUploadId: string | null
  isFirst: boolean
  isLast: boolean
  busy: boolean
  versions: MessageVersions
  onSelectVersion: SelectMessageVersion
  onDeleteBranch?: (messageId: string) => void
  onPruneOtherBranches?: (messageId: string) => void
}) {
  const t = useTranslate()
  const [editing, setEditing] = useState(false)
  const [draft, setDraft] = useState(message.content)
  const textareaRef = useRef<HTMLTextAreaElement>(null)
  const isMobile = useIsMobile()
  const canSend = !busy && (draft.trim() !== '' || message.files.length > 0)

  useLayoutEffect(() => {
    const textarea = textareaRef.current
    if (editing && textarea) {
      textarea.style.height = 'auto'
      textarea.style.height = `${Math.min(textarea.scrollHeight, 202)}px`
    }
  }, [editing, draft])

  const sendEdit = () => {
    if (canSend && ensureApiKey() && editMessage(sessionId, message.id, draft.trim())) {
      stopReadAloud()
      setEditing(false)
    }
  }

  return (
    <div className={clsx(styles.container, isFirst && styles.isFirst)}>
      {message.files.length > 0 ? (
        <div
          className={clsx(
            styles.files,
            message.files.some((file) => !file.isImage) && styles.filesWithDocuments
          )}
        >
          {message.files.map((file) => (
            <MessageFile
              key={file.id}
              file={file}
              onRetry={retryUploadId ? () => retryUpload(sessionId, retryUploadId) : null}
            />
          ))}
        </div>
      ) : null}
      {editing ? (
        <div className={styles.editor}>
          <textarea
            ref={textareaRef}
            className={styles.textarea}
            aria-label={t('editMessage')}
            autoFocus
            rows={1}
            value={draft}
            disabled={busy}
            onChange={(event) => setDraft(event.target.value)}
            onKeyDown={(event) => {
              if (event.nativeEvent.isComposing) {
                return
              }
              const enterNewline =
                isMobile || isNativeAndroid() || isNativeIos() || isCoarsePointer()
              if (event.key === 'Escape') {
                setEditing(false)
              } else if (
                event.key === 'Enter' &&
                !event.shiftKey &&
                !event.ctrlKey &&
                !enterNewline
              ) {
                event.preventDefault()
                sendEdit()
              }
            }}
          />
          <div className={styles.editorActions}>
            <Button size="s" variant="outlined" onClick={() => setEditing(false)}>
              {t('cancel')}
            </Button>
            <Button size="s" disabled={!canSend} onClick={sendEdit}>
              {t('send')}
            </Button>
          </div>
        </div>
      ) : (
        <>
          {message.content ? <div className={styles.bubble}>{message.content}</div> : null}
          <div className={styles.bottom}>
            <div className={clsx(styles.actions, isLast && styles.alwaysShow)}>
              {message.content ? <CopyButton text={message.content} /> : null}
              {message.content ? <SelectCopyButton text={message.content} /> : null}
              <IconButton
                icon={<IconEditOutline16 />}
                tooltip={t('editMessage')}
                tooltipPlacement="bottom"
                disabled={busy}
                onClick={() => {
                  setDraft(message.content)
                  setEditing(true)
                }}
              />
            </div>
            <BranchSwitcher
              versions={versions}
              disabled={busy}
              onSelect={onSelectVersion}
              onDeleteCurrent={onDeleteBranch}
              onPruneOthers={onPruneOtherBranches}
            />
          </div>
        </>
      )}
    </div>
  )
})
