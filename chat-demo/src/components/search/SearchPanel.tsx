import clsx from 'clsx'
import { useCallback, useEffect, useRef, useState, type TouchEvent } from 'react'
import { createPortal } from 'react-dom'
import { useIsMobile } from '../../app/viewport.js'
import { useTranslate } from '../../i18n/index.js'
import { IconCloseOutline16 } from '../base/icons.js'
import { IconButton } from '../base/IconButton.js'
import { registerModalBackHandler } from '../base/Modal.js'
import { closeSearchPanel, useSearchPanel } from './searchPanelState.js'
import { SourceCard } from './SourceCard.js'
import styles from './SearchPanel.module.css'

/**
 * 「搜索结果」面板：
 * - 桌面端停靠在右侧；
 * - 移动端以与「设置」一致的底部抽屉（遮罩 + 圆角顶栏 + 拖手 + 下滑关闭 + 返回键关闭）呈现。
 */
export const SearchPanel = () => {
  const t = useTranslate()
  const isMobile = useIsMobile()
  const entry = useSearchPanel((state) => state.entry)
  const sources = useSearchPanel((state) => state.sources)
  const [closing, setClosing] = useState(false)
  const [dragY, setDragY] = useState(0)
  const [dragging, setDragging] = useState(false)
  const dragStartYRef = useRef<number | null>(null)
  const contentRef = useRef<HTMLDivElement | null>(null)
  const closeTimerRef = useRef<number | null>(null)

  const handleClose = useCallback(() => {
    if (!isMobile) {
      closeSearchPanel()
      return
    }
    if (closing) {
      return
    }
    setClosing(true)
    setDragging(false)
    setDragY(0)
    closeTimerRef.current = window.setTimeout(() => {
      closeTimerRef.current = null
      setClosing(false)
      closeSearchPanel()
    }, 220)
  }, [closing, isMobile])

  useEffect(() => {
    setClosing(false)
    setDragging(false)
    setDragY(0)
    if (closeTimerRef.current !== null) {
      window.clearTimeout(closeTimerRef.current)
      closeTimerRef.current = null
    }
  }, [entry])

  useEffect(() => {
    if (!entry || !isMobile) {
      return
    }
    return registerModalBackHandler(handleClose)
  }, [entry, isMobile, handleClose])

  useEffect(
    () => () => {
      if (closeTimerRef.current !== null) {
        window.clearTimeout(closeTimerRef.current)
      }
    },
    []
  )

  if (!entry) {
    return null
  }

  if (!isMobile) {
    return (
      <aside className={styles.panel}>
        <div className={styles.header}>
          <div role="heading" className={styles.title}>
            {t('searchResult')}
          </div>
          <IconButton
            icon={<IconCloseOutline16 />}
            aria-label={t('close')}
            onClick={closeSearchPanel}
          />
        </div>
        <div className={styles.content}>
          {sources.map((source) => (
            <SourceCard key={source.url} source={source} className={styles.item} showIndex />
          ))}
        </div>
      </aside>
    )
  }

  const onTouchStart = (event: TouchEvent<HTMLDivElement>, allowFromContent: boolean) => {
    if (event.touches.length !== 1) {
      return
    }
    if (allowFromContent && (contentRef.current?.scrollTop ?? 0) > 2) {
      return
    }
    dragStartYRef.current = event.touches[0].clientY
  }

  const onTouchMove = (event: TouchEvent<HTMLDivElement>) => {
    if (dragStartYRef.current === null || event.touches.length !== 1) {
      return
    }
    const delta = event.touches[0].clientY - dragStartYRef.current
    if (delta > 0) {
      setDragging(true)
      setDragY(delta)
    } else if (dragging) {
      setDragY(0)
    }
  }

  const onTouchEnd = () => {
    if (dragStartYRef.current === null) {
      return
    }
    dragStartYRef.current = null
    if (dragY > 90) {
      handleClose()
    } else {
      setDragging(false)
      setDragY(0)
    }
  }

  const backdropProgress = dragging ? Math.max(0, 1 - dragY / 320) : 1

  return createPortal(
    <div
      className={clsx(styles.sheetOverlay, closing && styles.sheetOverlayClosing)}
      style={
        dragging
          ? { backgroundColor: `rgba(0, 0, 0, ${(0.36 * backdropProgress).toFixed(3)})` }
          : undefined
      }
      onClick={(event) => {
        if (event.target === event.currentTarget) {
          handleClose()
        }
      }}
    >
      <div
        className={clsx(
          styles.sheet,
          dragging && styles.sheetDragging,
          closing && styles.sheetClosing
        )}
        style={dragging && dragY > 0 ? { transform: `translateY(${dragY}px)` } : undefined}
        role="dialog"
        aria-modal="true"
        aria-label={t('searchResult')}
      >
        <div
          className={styles.sheetTop}
          onTouchStart={(event) => onTouchStart(event, false)}
          onTouchMove={onTouchMove}
          onTouchEnd={onTouchEnd}
          onTouchCancel={onTouchEnd}
        >
          <div className={styles.grabber} aria-hidden />
          <div className={styles.sheetHeader}>
            <div role="heading" className={styles.sheetTitle}>
              {t('searchResult')}
              {sources.length > 1 ? ` (${sources.length})` : ''}
            </div>
            <button
              type="button"
              className={styles.sheetCloseButton}
              aria-label={t('close')}
              onClick={handleClose}
            >
              <IconCloseOutline16 />
            </button>
          </div>
        </div>
        <div
          ref={contentRef}
          className={clsx(styles.content, styles.sheetContent)}
          onTouchStart={(event) => onTouchStart(event, true)}
          onTouchMove={onTouchMove}
          onTouchEnd={onTouchEnd}
          onTouchCancel={onTouchEnd}
        >
          {sources.map((source) => (
            <SourceCard key={source.url} source={source} className={styles.item} showIndex />
          ))}
        </div>
      </div>
    </div>,
    document.body
  )
}
