/**
 * @file ChatInput.tsx
 * @description 核心聊天消息输入与多模态合成器组件（模块职责：统一承载草稿文本自适应输入、文件拖拽/粘贴/选择器上传、移动端最近相册抽屉、深度思考与联网搜索开关、语音转写输入、手表极简模式及消息发送/中止控制）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`Welcome`（新会话首页 `sessionId={null}`）与 `SessionView`（活动会话底部 `sessionId={activeId}`）。
 * - 下游依赖：`useDrafts` 草稿服务、`useUploads` 附件队列、`useChatStore` 发送/停止动作、`useVoiceInput` / `VoiceButton` / `Spectrum` 语音子系统、`DraftAttachments`、`DragMask` 及 `DeepSeekMigration` 原生相册桥接。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 外层 `ChatInput` 以 `sessionId` 派生 `key` 包裹内层 `Input`：切换会话时强制重建组件实例以释放录音、转写与临时 DOM 状态，而草稿文本与附件由 `useDrafts` 跨挂载保留。
 * - 通过隐藏 `.mirror` 镜像层同步撑开 `<textarea>` 自适应高度；桌面端细指针环境按 `Enter`（非 IME 组合态且未按 `Shift`）直接发送，粗指针/移动端/原生壳保留 `Enter` 换行。
 * - 存在排队中、上传中或上传失败的附件时锁定发送按钮（`canSend === false`），确保所有附件就绪后才提交会话快照。
 */
import clsx from 'clsx'
import { memo, useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react'
import {
  IconArrowUpBold16,
  IconCameraOutline22,
  IconCheckMark12,
  IconGlobeLanguageOutline14,
  IconImageOutline22,
  IconPaperclipOutline22,
  IconPlusCircleOutline22,
  IconStopFill16,
  IconThinkOutline14,
} from '../base/icons.js'
import { getActiveSecret, setSearch, setThinking, useSettings } from '../../services/settings.js'
import { DeepSeekMigration, isNativeAndroid, isNativeIos } from '../../services/nativeBridge.js'
import { useIsCompactWatch, useIsMobile } from '../../app/viewport.js'
import { sendMessage, stopReply, useChatStore } from '../../services/chat/store.js'
import {
  addDraftFiles,
  EMPTY_DRAFT,
  getDraft,
  prepareDraftMessage,
  readDraftPhoto,
  removeDraftAttachment,
  retryDraftAttachment,
  setDraftText,
  useDrafts,
} from '../../services/chat/drafts.js'
import { stopReadAloud } from '../../services/speech/readAloud.js'
import { registerModalBackHandler } from '../base/Modal.js'
import { Tooltip } from '../base/Tooltip.js'
import { ensureApiKey } from '../settings/settingsDialogState.js'
import { DragMask, useFileDrop } from './DragMask.js'
import { showToast } from '../base/toastState.js'
import { attachmentAccept, useUploads } from '../../services/attachments.js'
import { DraftAttachments } from './DraftAttachments.js'
import { useVoiceInput } from './useVoiceInput.js'
import { VoiceButton } from './VoiceButton.js'
import { Spectrum } from './Spectrum.js'
import { useTranslate } from '../../i18n/index.js'
import styles from './ChatInput.module.css'

/** 输入框：自适应高度的文本框 + 文件 + 深度思考与智能搜索开关 + 语音输入 + 发送 / 停止 */
export const ChatInput = memo(function ChatInput({ sessionId }: { sessionId: string | null }) {
  // 切换目标时释放录音、转写和 DOM 状态；文字与附件由草稿服务保留。
  return <Input key={sessionId === null ? 'new' : `session:${sessionId}`} sessionId={sessionId} />
})

/** 原生桥接返回的最近相册照片缩略图条目结构 */
type RecentPhotoItem = {
  id: string
  name: string
  mimeType: string
  thumbnail: string
}

/** 将原生相册读取返回的纯 Base64 字符串解码还原为浏览器 `File` 对象 */
const base64ToFile = (base64: string, name: string, mimeType: string): File => {
  const binary = atob(base64)
  const bytes = new Uint8Array(binary.length)
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i)
  }
  return new File([bytes], name, { type: mimeType || 'image/jpeg' })
}

/** 检测当前主输入设备是否为触屏等粗指针 */
const isCoarsePointer = () =>
  typeof window !== 'undefined' &&
  typeof window.matchMedia === 'function' &&
  window.matchMedia('(pointer: coarse)').matches

/**
 * 草稿附件 ID -> 原生最近相册照片 ID 的跨挂载关联表。
 * 外层 `ChatInput` 在切换会话时通过 `key` 重建 `Input` 实例，模块级映射配合当前会话 `draft.attachments`
 * 派生选中态，确保切走再切回仍保留绿勾并可二次点击移除，且在草稿清空/发送后自动回收过期键。
 */
const attachmentPhotoIds = new Map<string, string>()

const pruneAttachmentPhotoIds = () => {
  if (attachmentPhotoIds.size === 0) {
    return
  }
  const liveAttachmentIds = new Set<string>()
  for (const draftItem of useDrafts.getState().drafts.values()) {
    for (const item of draftItem.attachments) {
      liveAttachmentIds.add(item.id)
    }
  }
  for (const attachmentId of attachmentPhotoIds.keys()) {
    if (!liveAttachmentIds.has(attachmentId)) {
      attachmentPhotoIds.delete(attachmentId)
    }
  }
}

/** 绑定单个会话（或新对话草稿）生命周期的输入框内部实现组件 */
const Input = ({ sessionId }: { sessionId: string | null }) => {
  const t = useTranslate()
  const draft = useDrafts((state) => state.drafts.get(sessionId) ?? EMPTY_DRAFT)
  const { text, attachments } = draft
  const setText = (value: string) => setDraftText(sessionId, value)
  const draftReady = useUploads((state) => prepareDraftMessage(draft, state.tasks) !== null)
  const streaming = useChatStore(
    (state) => sessionId !== null && Object.hasOwn(state.streaming, sessionId)
  )
  const accept = useSettings(attachmentAccept)
  const thinking = useSettings((state) => state.thinking)
  const importingHistory = useChatStore((state) => state.importingHistory)
  const isMobile = useIsMobile()
  const isCompactWatch = useIsCompactWatch()
  const [watchToolsOpen, setWatchToolsOpen] = useState(false)
  const [attachSheetOpen, setAttachSheetOpen] = useState(false)
  const [recentPhotos, setRecentPhotos] = useState<RecentPhotoItem[]>([])
  const [recentLoading, setRecentLoading] = useState(false)
  const [, setPhotoSyncTick] = useState(0)
  const search = useSettings((state) => state.search)
  const composerRootRef = useRef<HTMLDivElement>(null)
  const fileInputRef = useRef<HTMLInputElement>(null)
  const galleryInputRef = useRef<HTMLInputElement>(null)
  const cameraInputRef = useRef<HTMLInputElement>(null)
  const textareaRef = useRef<HTMLTextAreaElement>(null)
  const togglesRef = useRef<HTMLDivElement>(null)

  const isNativeMobile = isNativeAndroid() || isNativeIos()

  useEffect(() => {
    pruneAttachmentPhotoIds()
  }, [attachments])

  // 点击底栏与输入框外的空白区域，或按系统返回键时，收起移动端附件面板
  useEffect(() => {
    if (!isMobile || !attachSheetOpen) {
      return
    }
    const onPointerDown = (event: PointerEvent) => {
      const root = composerRootRef.current
      if (root && event.target instanceof Node && !root.contains(event.target)) {
        setAttachSheetOpen(false)
      }
    }
    document.addEventListener('pointerdown', onPointerDown, true)
    const unregisterBack = registerModalBackHandler(() => setAttachSheetOpen(false))
    return () => {
      document.removeEventListener('pointerdown', onPointerDown, true)
      unregisterBack()
    }
  }, [isMobile, attachSheetOpen])

  // 打开移动端附件面板时加载原生最近相册缩略图
  useEffect(() => {
    if (!attachSheetOpen) {
      return
    }
    if (!isMobile || !isNativeMobile) {
      return
    }
    let cancelled = false
    setRecentLoading(true)
    void DeepSeekMigration.getRecentPhotos({ limit: 16, requestPermission: true })
      .then((res) => {
        if (!cancelled) {
          setRecentPhotos(res?.permission === 'granted' && Array.isArray(res.items) ? res.items : [])
        }
      })
      .catch(() => {
        if (!cancelled) {
          setRecentPhotos([])
        }
      })
      .finally(() => {
        if (!cancelled) {
          setRecentLoading(false)
        }
      })
    return () => {
      cancelled = true
    }
  }, [attachSheetOpen, isMobile, isNativeMobile])

  useLayoutEffect(() => {
    const toggles = togglesRef.current
    if (!toggles) {
      return
    }

    const updateLabels = () => {
      toggles.classList.remove(styles.collapsedToggles)
      toggles.classList.toggle(styles.collapsedToggles, toggles.scrollWidth > toggles.clientWidth)
    }

    updateLabels()
    const observer = new ResizeObserver(updateLabels)
    observer.observe(toggles)
    return () => observer.disconnect()
  }, [t])

  const acceptFiles = (files: File[]) => {
    if (files.length === 0 || useChatStore.getState().importingHistory || !ensureApiKey()) {
      return
    }
    const error = addDraftFiles(sessionId, files, getActiveSecret())
    if (error) {
      showToast(error)
    }
  }
  const retryFile = useCallback(
    (id: string) => {
      if (!useChatStore.getState().importingHistory && ensureApiKey()) {
        retryDraftAttachment(sessionId, id, getActiveSecret())
      }
    },
    [sessionId]
  )
  const removeFile = useCallback(
    (id: string) => {
      if (!useChatStore.getState().importingHistory) {
        attachmentPhotoIds.delete(id)
        removeDraftAttachment(sessionId, id)
      }
    },
    [sessionId]
  )
  const dragging = useFileDrop(acceptFiles)

  /** 转写结果插入到光标处，并把光标移到插入内容之后 */
  const voice = useVoiceInput((transcript) => {
    const textarea = textareaRef.current
    const current = getDraft(sessionId).text
    const start = textarea?.selectionStart ?? current.length
    const end = textarea?.selectionEnd ?? current.length
    setText(current.slice(0, start) + transcript + current.slice(end))
    requestAnimationFrame(() => {
      textarea?.focus({ preventScroll: true })
      textarea?.setSelectionRange(start + transcript.length, start + transcript.length)
    })
  })

  // 欢迎页导入后会话 ID 不变，不能依赖卸载取消语音；订阅开始事件也覆盖快速完成的导入。
  const cancelVoice = voice.cancel
  useEffect(
    () =>
      useChatStore.subscribe((state, previous) => {
        if (state.importingHistory && !previous.importingHistory) {
          cancelVoice()
        }
      }),
    [cancelVoice]
  )

  // 移动端录音时用频谱替代输入框内容
  const recording = voice.status === 'recording'

  // 排队、上传中或上传失败的附件都留在输入框，全部上传成功后才能发送
  const canSend = !importingHistory && !streaming && voice.status === 'idle' && draftReady

  const send = () => {
    if (
      useChatStore.getState().importingHistory ||
      voice.status !== 'idle' ||
      !prepareDraftMessage(getDraft(sessionId), useUploads.getState().tasks)
    ) {
      return
    }
    // 文本与上传完成态由提交动作读取最新快照，不使用上一次渲染的草稿。
    if (!ensureApiKey() || !sendMessage(sessionId)) {
      return
    }
    stopReadAloud()
    setAttachSheetOpen(false)
    if (isMobile) {
      textareaRef.current?.blur()
    } else {
      textareaRef.current?.focus()
    }
  }

  const fileInputNode = (
    <>
      <input
        ref={fileInputRef}
        type="file"
        multiple
        hidden
        accept={accept}
        onChange={(event) => {
          acceptFiles(Array.from(event.target.files ?? []))
          event.target.value = ''
        }}
      />
      <input
        ref={galleryInputRef}
        type="file"
        multiple
        hidden
        accept="image/*"
        onChange={(event) => {
          acceptFiles(Array.from(event.target.files ?? []))
          event.target.value = ''
        }}
      />
      <input
        ref={cameraInputRef}
        type="file"
        hidden
        accept="image/*"
        capture="environment"
        onChange={(event) => {
          acceptFiles(Array.from(event.target.files ?? []))
          event.target.value = ''
        }}
      />
    </>
  )

  const voiceButtonNode = (
    <VoiceButton
      status={voice.status}
      disabled={!voice.available}
      seconds={voice.seconds}
      onClick={() => {
        setAttachSheetOpen(false)
        if (
          voice.status !== 'idle' ||
          (!useChatStore.getState().importingHistory && ensureApiKey())
        ) {
          void voice.toggle()
        }
      }}
    />
  )

  if (isCompactWatch) {
    const hasActiveTool = thinking || search
    return (
      <div
        className={clsx(
          styles.wrapper,
          sessionId === null ? styles.home : styles.session,
          styles.compactWatch
        )}
      >
        {fileInputNode}
        <DraftAttachments items={attachments} onRetry={retryFile} onRemove={removeFile} />
        {watchToolsOpen ? (
          <div className={styles.watchTools}>
            <button
              type="button"
              className={clsx(styles.toggle, thinking && styles.selected)}
              aria-label={t('thinkingSwitch')}
              aria-pressed={thinking}
              onClick={() => setThinking(!thinking)}
            >
              <IconThinkOutline14 />
            </button>
            <button
              type="button"
              className={clsx(styles.toggle, search && styles.selected)}
              aria-label={t('search')}
              aria-pressed={search}
              onClick={() => setSearch(!search)}
            >
              <IconGlobeLanguageOutline14 />
            </button>
            <button
              type="button"
              className={styles.actionCircle}
              aria-label={t('uploadFile')}
              disabled={importingHistory}
              onClick={() => {
                setWatchToolsOpen(false)
                if (ensureApiKey()) {
                  fileInputRef.current?.click()
                }
              }}
            >
              <IconPlusCircleOutline22 />
            </button>
          </div>
        ) : null}
        <div className={styles.watchBar}>
          <button
            type="button"
            className={clsx(
              styles.actionCircle,
              styles.watchPlusBtn,
              watchToolsOpen && styles.watchPlusOpen
            )}
            aria-label={t('uploadFile')}
            aria-expanded={watchToolsOpen}
            onClick={() => setWatchToolsOpen((open) => !open)}
          >
            <IconPlusCircleOutline22 />
            {hasActiveTool && !watchToolsOpen ? <span className={styles.watchDot} /> : null}
          </button>
          <div className={clsx(styles.textareaWrapper, styles.watchInputWrap)}>
            <textarea
              ref={textareaRef}
              className={clsx(styles.textarea, recording && styles.textareaHidden)}
              placeholder={t('chatInputPlaceholderChat')}
              rows={1}
              enterKeyHint="enter"
              autoFocus={false}
              disabled={importingHistory}
              value={text}
              onFocus={() => setWatchToolsOpen(false)}
              onChange={(event) => setText(event.target.value)}
              onKeyDown={(event) => {
                if (
                  !isMobile &&
                  !isCompactWatch &&
                  !isNativeAndroid() &&
                  !isNativeIos() &&
                  !isCoarsePointer() &&
                  event.key === 'Enter' &&
                  !event.shiftKey &&
                  !event.nativeEvent.isComposing
                ) {
                  event.preventDefault()
                  send()
                }
              }}
            />
            {recording ? (
              <Spectrum getAnalyser={voice.getAnalyser} getLevel={voice.getLevel} />
            ) : null}
            <div className={styles.mirror} aria-hidden>
              {`${text}\n`}
            </div>
          </div>
          {streaming && sessionId ? (
            <button
              type="button"
              className={styles.sendButton}
              aria-label={t('chatInputStopButtonTooltip')}
              onClick={() => {
                stopReadAloud()
                stopReply(sessionId)
              }}
            >
              <IconStopFill16 />
            </button>
          ) : canSend ? (
            <button
              type="button"
              className={styles.sendButton}
              aria-label={t('send')}
              onClick={send}
            >
              <IconArrowUpBold16 />
            </button>
          ) : (
            voiceButtonNode
          )}
        </div>
        {dragging ? <DragMask /> : null}
      </div>
    )
  }

  return (
    <div ref={composerRootRef} className={styles.composerRoot}>
      <div
        className={clsx(styles.wrapper, sessionId === null ? styles.home : styles.session)}
        onClick={(event) => {
          if (event.target === event.currentTarget) {
            textareaRef.current?.focus({ preventScroll: true })
          }
        }}
      >
        <DraftAttachments items={attachments} onRetry={retryFile} onRemove={removeFile} />
        <div className={styles.textareaWrapper}>
          <textarea
            ref={textareaRef}
            className={clsx(styles.textarea, recording && isMobile && styles.textareaHidden)}
            placeholder={t('chatInputPlaceholderChat')}
            rows={2}
            enterKeyHint={
              isMobile || isNativeAndroid() || isNativeIos() || isCoarsePointer()
                ? 'enter'
                : 'send'
            }
            // 移动端不自动聚焦，避免一打开就弹出键盘
            autoFocus={!isMobile}
            disabled={importingHistory}
            value={text}
            onFocus={() => setAttachSheetOpen(false)}
            onChange={(event) => setText(event.target.value)}
          onMouseDown={(event) => {
            // 首次点击时手动聚焦，避免 Safari 把整个页面滚到输入框位置。
            if (isMobile && event.button === 0 && document.activeElement !== event.currentTarget) {
              event.preventDefault()
              event.currentTarget.focus({ preventScroll: true })
            }
          }}
          onKeyDown={(event) => {
            const enterNewline =
              isMobile || isNativeAndroid() || isNativeIos() || isCoarsePointer()
            if (
              !enterNewline &&
              event.key === 'Enter' &&
              !event.shiftKey &&
              !event.nativeEvent.isComposing
            ) {
              event.preventDefault()
              send()
            }
          }}
          onPaste={(event) => {
            const files = Array.from(event.clipboardData.files)
            if (files.length > 0) {
              event.preventDefault()
              acceptFiles(files)
            }
          }}
        />
        {recording && isMobile ? (
          <Spectrum getAnalyser={voice.getAnalyser} getLevel={voice.getLevel} />
        ) : null}
        <div className={styles.mirror} aria-hidden>
          {`${text}\n`}
        </div>
      </div>
      <div className={styles.functionRow}>
        {/* 深度思考 / 智能搜索开关，tooltip 在按钮上方 */}
        <div ref={togglesRef} className={styles.toggles}>
          <Tooltip content={t('deactivatedThinkTooltip')}>
            <button
              type="button"
              className={clsx(styles.toggle, thinking && styles.selected)}
              aria-label={t('thinkingSwitch')}
              aria-pressed={thinking}
              onClick={() => setThinking(!thinking)}
            >
              <IconThinkOutline14 />
              <span className={styles.toggleLabel}>{t('thinkingSwitch')}</span>
            </button>
          </Tooltip>
          <Tooltip content={t('deactivatedSearchTooltip')}>
            <button
              type="button"
              className={clsx(styles.toggle, search && styles.selected)}
              aria-label={t('search')}
              aria-pressed={search}
              onClick={() => setSearch(!search)}
            >
              <IconGlobeLanguageOutline14 />
              <span className={styles.toggleLabel}>{t('search')}</span>
            </button>
          </Tooltip>
        </div>
        <div className={styles.right}>
          {fileInputNode}
          {(() => {
            const uploadButton = (
              <Tooltip content={t('uploadFile')}>
                <button
                  type="button"
                  className={clsx(
                    styles.actionCircle,
                    styles.attachToggle,
                    isMobile && attachSheetOpen && styles.attachToggleOpen
                  )}
                  aria-label={t('uploadFile')}
                  aria-expanded={isMobile ? attachSheetOpen : undefined}
                  disabled={importingHistory}
                  onClick={() => {
                    if (!ensureApiKey()) {
                      return
                    }
                    if (isMobile) {
                      textareaRef.current?.blur()
                      setAttachSheetOpen((open) => !open)
                    } else {
                      fileInputRef.current?.click()
                    }
                  }}
                >
                  <IconPlusCircleOutline22 />
                </button>
              </Tooltip>
            )
            if (streaming && sessionId) {
              return (
                <>
                  {uploadButton}
                  <button
                    type="button"
                    className={styles.sendButton}
                    aria-label={t('chatInputStopButtonTooltip')}
                    onClick={() => {
                      stopReadAloud()
                      stopReply(sessionId)
                    }}
                  >
                    <IconStopFill16 />
                  </button>
                </>
              )
            }
            if (!canSend && voice.status === 'idle') {
              return (
                <>
                  {uploadButton}
                  {voiceButtonNode}
                </>
              )
            }
            return (
              <>
                {voiceButtonNode}
                {uploadButton}
                <button
                  type="button"
                  className={clsx(styles.sendButton, !canSend && styles.disabled)}
                  aria-label={t('send')}
                  aria-disabled={!canSend}
                  onClick={send}
                >
                  <IconArrowUpBold16 />
                </button>
              </>
            )
          })()}
        </div>
      </div>
        {dragging ? <DragMask /> : null}
      </div>
      {isMobile && attachSheetOpen ? (
        <div className={styles.attachDrawer}>
          {isNativeMobile && (recentLoading || recentPhotos.length > 0) ? (
            <div className={styles.recentPhotosRow}>
              {recentLoading && recentPhotos.length === 0
                ? [0, 1, 2, 3].map((idx) => (
                    <div key={idx} className={clsx(styles.recentPhotoItem, styles.recentPhotoSkeleton)} />
                  ))
                : recentPhotos.map((photo) => {
                    const matchedAttachment = attachments.find(
                      (item) => attachmentPhotoIds.get(item.id) === photo.id
                    )
                    const mappedAttachmentId = matchedAttachment?.id
                    const picked = Boolean(mappedAttachmentId)
                    const picking = draft.pendingPhotos?.some((item) => item.photoId === photo.id)
                    return (
                      <button
                        key={photo.id}
                        type="button"
                        className={clsx(styles.recentPhotoItem, picking && styles.recentPhotoPicking)}
                        aria-label={photo.name}
                        aria-pressed={picked}
                        disabled={picking}
                        onClick={() => {
                          if (picking) {
                            return
                          }
                          if (picked && mappedAttachmentId) {
                            removeFile(mappedAttachmentId)
                            return
                          }
                          if (!ensureApiKey()) {
                            return
                          }
                          void readDraftPhoto(
                            sessionId,
                            photo.id,
                            async () => {
                              const result = await DeepSeekMigration.readRecentPhoto({ id: photo.id })
                              return base64ToFile(result.data, result.name, result.mimeType)
                            },
                            () => !useChatStore.getState().importingHistory
                          ).then(({ attachmentId, error }) => {
                            if (error) {
                              showToast({ ...error, type: 'error' })
                            } else if (attachmentId) {
                              pruneAttachmentPhotoIds()
                              attachmentPhotoIds.set(attachmentId, photo.id)
                              setPhotoSyncTick((tick) => tick + 1)
                            }
                          })
                        }}
                      >
                        <img src={photo.thumbnail} alt="" loading="lazy" />
                        <span
                          className={clsx(
                            styles.recentPhotoBadge,
                            picked && styles.recentPhotoBadgeSelected
                          )}
                        >
                          {picked ? <IconCheckMark12 /> : null}
                        </span>
                      </button>
                    )
                  })}
            </div>
          ) : null}
          <div className={styles.attachPanel} role="group" aria-label={t('uploadFile')}>
          <button
            type="button"
            className={styles.attachCard}
            onClick={() => {
              setAttachSheetOpen(false)
              if (ensureApiKey()) {
                cameraInputRef.current?.click()
              }
            }}
          >
            <span className={styles.attachCardIcon}>
              <IconCameraOutline22 />
            </span>
            <span className={styles.attachCardLabel}>{t('uploadCamera')}</span>
          </button>
          <button
            type="button"
            className={styles.attachCard}
            onClick={() => {
              setAttachSheetOpen(false)
              if (ensureApiKey()) {
                galleryInputRef.current?.click()
              }
            }}
          >
            <span className={styles.attachCardIcon}>
              <IconImageOutline22 />
            </span>
            <span className={styles.attachCardLabel}>{t('uploadGallery')}</span>
          </button>
          <button
            type="button"
            className={styles.attachCard}
            onClick={() => {
              setAttachSheetOpen(false)
              if (ensureApiKey()) {
                fileInputRef.current?.click()
              }
            }}
          >
            <span className={styles.attachCardIcon}>
              <IconPaperclipOutline22 />
            </span>
            <span className={styles.attachCardLabel}>{t('uploadDocument')}</span>
          </button>
          </div>
        </div>
      ) : null}
    </div>
  )
}
