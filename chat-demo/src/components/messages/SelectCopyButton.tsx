/**
 * @file SelectCopyButton.tsx
 * @description 消息自由选择与按段裁剪复制图标按钮及弹窗组件（模块职责：在消息操作栏提供裁剪复制入口，弹窗支持只读文本框原生拖选与多段落一键点选合并复制）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`UserMessage.tsx` 与 `AssistantMessage.tsx`（紧邻 `CopyButton` 挂载）。
 * - 下游依赖：`Modal`、`Button`、`IconButton`、`IconSelectTextOutline16`、`IconCheckOutline16`、`copyText`、`showToast` 与 `utils/textSelection.js`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 「自由选择」模式使用 `<textarea readOnly>` 配合 `selectionchange` 实时同步桌面端与移动端触控选区范围；
 * - 「按段选取」模式仅在消息含 ≥ 2 个语义段落/行时呈现，支持跨段点选并按原文顺序合并复制。
 */
import clsx from 'clsx'
import { useCallback, useEffect, useMemo, useRef, useState } from 'react'
import { useTranslate } from '../../i18n/index.js'
import { copyText } from '../../utils/clipboard.js'
import {
  countDisplayChars,
  extractSelectedText,
  joinSelectedBlocks,
  splitSelectableBlocks,
  toggleBlockIndex,
} from '../../utils/textSelection.js'
import { Button } from '../base/Button.js'
import { IconButton } from '../base/IconButton.js'
import { IconCheckOutline16, IconSelectTextOutline16 } from '../base/icons.js'
import { Modal } from '../base/Modal.js'
import { showToast } from '../base/toastState.js'
import styles from './SelectCopyButton.module.css'

type SelectionTab = 'free' | 'paragraphs'

const SelectCopyModal = ({ text, onClose }: { text: string; onClose: () => void }) => {
  const t = useTranslate()
  const blocks = useMemo(() => splitSelectableBlocks(text), [text])
  const supportsParagraphs = blocks.items.length >= 2

  const [activeTab, setActiveTab] = useState<SelectionTab>('free')
  const [range, setRange] = useState<{ start: number; end: number }>({ start: 0, end: 0 })
  const [selectedBlocks, setSelectedBlocks] = useState<number[]>([])
  const textareaRef = useRef<HTMLTextAreaElement>(null)

  const syncTextareaSelection = useCallback(() => {
    const el = textareaRef.current
    if (!el) {
      return
    }
    const start = el.selectionStart ?? 0
    const end = el.selectionEnd ?? 0
    setRange((prev) => (prev.start === start && prev.end === end ? prev : { start, end }))
  }, [])

  useEffect(() => {
    if (activeTab !== 'free') {
      return
    }
    const onSelectionChange = () => {
      if (document.activeElement === textareaRef.current) {
        syncTextareaSelection()
      }
    }
    document.addEventListener('selectionchange', onSelectionChange)
    return () => document.removeEventListener('selectionchange', onSelectionChange)
  }, [activeTab, syncTextareaSelection])

  const selectedFreeText = useMemo(
    () => extractSelectedText(text, range.start, range.end),
    [text, range.start, range.end]
  )
  const selectedBlockText = useMemo(
    () => joinSelectedBlocks(blocks, selectedBlocks),
    [blocks, selectedBlocks]
  )
  const activeSelectedText = activeTab === 'free' ? selectedFreeText : selectedBlockText
  const selectedCharCount = useMemo(
    () => countDisplayChars(activeSelectedText),
    [activeSelectedText]
  )
  const isAllFreeSelected =
    activeTab === 'free' && text.length > 0 && selectedFreeText.length >= text.length

  const hintText =
    activeTab === 'free'
      ? selectedCharCount > 0
        ? t('selectTextSelectedChars', { count: selectedCharCount })
        : t('selectTextHintFree')
      : selectedBlocks.length > 0
        ? t('selectTextSelectedBlocks', {
            blocks: selectedBlocks.length,
            chars: selectedCharCount,
          })
        : t('selectTextHintParagraphs')

  const showClearSecondary =
    activeTab === 'free' ? isAllFreeSelected : selectedBlocks.length > 0

  const handleSecondaryClick = () => {
    if (activeTab === 'free') {
      const el = textareaRef.current
      if (isAllFreeSelected) {
        el?.setSelectionRange(0, 0)
        setRange({ start: 0, end: 0 })
      } else {
        el?.focus()
        el?.setSelectionRange(0, text.length)
        setRange({ start: 0, end: text.length })
      }
      return
    }
    if (selectedBlocks.length > 0) {
      setSelectedBlocks([])
    } else {
      setSelectedBlocks(blocks.items.map((_, idx) => idx))
    }
  }

  const handlePrimaryCopy = async () => {
    const payload = activeSelectedText || text
    if (!payload) {
      onClose()
      return
    }
    if (!(await copyText(payload))) {
      showToast({ key: 'copyFailed' })
      return
    }
    showToast({ key: 'copied' })
    onClose()
  }

  return (
    <Modal
      title={
        <span className={styles.titleRow}>
          <IconSelectTextOutline16 />
          <span>{t('selectText')}</span>
        </span>
      }
      closable
      className={styles.modal}
      mainClassName={styles.main}
      onClose={onClose}
      footer={
        <div className={styles.footer}>
          <Button
            variant="outlined"
            size="m"
            className={styles.footerSecondary}
            onClick={handleSecondaryClick}
          >
            {showClearSecondary ? t('selectTextClear') : t('selectTextAll')}
          </Button>
          <Button
            variant="primary"
            size="m"
            className={styles.footerPrimary}
            onClick={() => void handlePrimaryCopy()}
          >
            {activeSelectedText
              ? t('selectTextCopySelectedCount', { count: selectedCharCount })
              : t('selectTextCopyAll')}
          </Button>
        </div>
      }
    >
      {supportsParagraphs ? (
        <div className={styles.tabs} role="tablist" aria-label={t('selectText')}>
          <button
            type="button"
            role="tab"
            aria-selected={activeTab === 'free'}
            className={clsx(styles.tab, activeTab === 'free' && styles.tabActive)}
            onClick={() => setActiveTab('free')}
          >
            {t('selectTextFree')}
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={activeTab === 'paragraphs'}
            className={clsx(styles.tab, activeTab === 'paragraphs' && styles.tabActive)}
            onClick={() => setActiveTab('paragraphs')}
          >
            {t('selectTextParagraphs')}
          </button>
        </div>
      ) : null}

      <div className={clsx(styles.hint, selectedCharCount > 0 && styles.hintActive)}>
        {hintText}
      </div>

      <div className={styles.surface}>
        {activeTab === 'free' || !supportsParagraphs ? (
          <textarea
            ref={textareaRef}
            className={styles.textarea}
            aria-label={t('selectText')}
            readOnly
            value={text}
            onSelect={syncTextareaSelection}
            onMouseUp={syncTextareaSelection}
            onKeyUp={syncTextareaSelection}
            onTouchEnd={syncTextareaSelection}
          />
        ) : (
          <div className={styles.paragraphList}>
            {blocks.items.map((paragraph, idx) => {
              const selected = selectedBlocks.includes(idx)
              return (
                <button
                  key={`${idx}-${paragraph.length}`}
                  type="button"
                  role="checkbox"
                  aria-checked={selected}
                  className={clsx(
                    styles.paragraphCard,
                    selected && styles.paragraphCardSelected
                  )}
                  onClick={() => setSelectedBlocks((prev) => toggleBlockIndex(prev, idx))}
                >
                  <span
                    className={clsx(styles.checkbox, selected && styles.checkboxSelected)}
                    aria-hidden="true"
                  >
                    {selected ? <IconCheckOutline16 /> : null}
                  </span>
                  <span className={styles.paragraphText}>{paragraph}</span>
                </button>
              )
            })}
          </div>
        )}
      </div>
    </Modal>
  )
}

/** 消息自由选择/裁剪复制图标按钮 */
export const SelectCopyButton = ({ text }: { text: string }) => {
  const t = useTranslate()
  const [open, setOpen] = useState(false)

  if (!text.trim()) {
    return null
  }

  return (
    <>
      <IconButton
        icon={<IconSelectTextOutline16 />}
        tooltip={t('selectText')}
        tooltipPlacement="bottom"
        onClick={() => setOpen(true)}
      />
      {open ? <SelectCopyModal text={text} onClose={() => setOpen(false)} /> : null}
    </>
  )
}
