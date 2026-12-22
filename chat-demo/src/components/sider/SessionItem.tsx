/**
 * @file SessionItem.tsx
 * @description 侧边栏单条历史会话列表项组件（模块职责：承载会话切换、置顶角标展示、批量多选勾选、原地重命名编辑，以及包含置顶/创建分支副本/多选/重命名/单会话导出/删除的上下文菜单）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`Sider.tsx`（按时间与置顶分组遍历渲染会话摘要列表）。
 * - 下游依赖：`selectSession` / `renameSession` / `togglePinSession` / `branchSession`（`services/chat/store.js`）、`exportAndSaveSession`（`backup.js`）、`Menu`、`ExportActionModal` 与 `closeMobileSider`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 多端菜单呼出：桌面端支持点击右侧三点按钮或鼠标右键 `onContextMenu`；移动端支持 450ms 单指长按（移动超过 10px 自动取消，触发时伴随 12ms 触觉震动并通过 `longPressTriggeredRef` 吃掉紧随其后的合成 `click` 事件）。
 * - 重入防抖：派生分支副本（`branchingRef`）与单会话导出（`exportingRef`）均由同步 Ref 互斥锁保护，防止异步落盘期间连点重复创建或重复导出。
 */
import clsx from 'clsx'
import { memo, useEffect, useRef, useState } from 'react'
import { useTranslate } from '../../i18n/index.js'
import {
  IconBranchOutline16,
  IconCheckMark12,
  IconDownloadOutline16,
  IconEditOutline16,
  IconEllipsisOutline16,
  IconMultiSelectOutline16,
  IconPinOutline16,
  IconSparkleOutline18,
  IconTrashOutline16,
} from '../base/icons.js'
import {
  exportAndSaveSession,
  type ExportDestination,
  type ExportFormat,
} from '../../services/chat/backup.js'
import {
  branchSession,
  regenerateSessionTitle,
  renameSession,
  selectSession,
  togglePinSession,
} from '../../services/chat/store.js'
import type { SessionSummary } from '../../services/chat/types.js'
import { ExportActionModal } from '../base/ExportActionModal.js'
import { IconButton } from '../base/IconButton.js'
import { Menu } from '../base/Menu.js'
import { showToast } from '../base/toastState.js'
import { closeMobileSider } from './mobileSiderState.js'
import styles from './SessionItem.module.css'

/** 侧边栏单条历史会话条目组件 */
export const SessionItem = memo(function SessionItem({
  session,
  active,
  selectMode = false,
  selected = false,
  onToggleSelect,
  onEnterSelect,
  onDelete,
}: {
  session: SessionSummary
  active: boolean
  selectMode?: boolean
  selected?: boolean
  onToggleSelect?: () => void
  onEnterSelect?: () => void
  onDelete: () => void
}) {
  const t = useTranslate()
  const [editing, setEditing] = useState(false)
  const [menuOpen, setMenuOpen] = useState(false)
  const [exportModalOpen, setExportModalOpen] = useState(false)
  const [exportMode, setExportMode] = useState<ExportDestination | null>(null)
  const exportingRef = useRef(false)
  const branchingRef = useRef(false)
  const retitlingRef = useRef(false)
  const longPressTimerRef = useRef<number | null>(null)
  const longPressTriggeredRef = useRef(false)
  const touchStartRef = useRef<{ x: number; y: number } | null>(null)
  const displayTitle = session.title || t('untitledChat')

  const handleBranch = () => {
    if (branchingRef.current) {
      return
    }
    branchingRef.current = true
    void (async () => {
      try {
        const created = await branchSession(session.id)
        if (created) {
          closeMobileSider()
          showToast({ key: 'sessionBranchedToast', params: { title: created.title } })
        }
      } catch {
        showToast({ key: 'sessionBranchFailedToast', type: 'error' })
      } finally {
        branchingRef.current = false
      }
    })()
  }

  const handleAutoTitle = () => {
    if (retitlingRef.current) {
      return
    }
    retitlingRef.current = true
    showToast({ key: 'aiGeneratingTitleToast' })
    void (async () => {
      try {
        const result = await regenerateSessionTitle(session.id)
        if (result === 'no_content') {
          showToast({ key: 'aiTitleNoContentToast' })
        } else if (result === 'failed') {
          showToast({ key: 'aiTitleFailedToast', type: 'error' })
        } else {
          showToast({ key: 'aiTitleUpdatedToast', params: { title: result.title } })
        }
      } catch {
        showToast({ key: 'aiTitleFailedToast', type: 'error' })
      } finally {
        retitlingRef.current = false
      }
    })()
  }

  const handleExport = (mode: ExportDestination, format: ExportFormat) => {
    if (exportingRef.current) {
      return
    }
    exportingRef.current = true
    setExportMode(mode)
    void (async () => {
      try {
        const res = await exportAndSaveSession(session.id, mode, format)
        setExportModalOpen(false)
        if (res.savedPath) {
          showToast({ key: 'historyExportSaved', params: { path: res.savedPath } })
        } else if (mode === 'save') {
          showToast({ key: 'sessionExported' })
        }
      } catch (error) {
        const message = error instanceof Error ? error.message : String(error)
        showToast({ key: 'historyExportFailed', params: { message }, type: 'error' })
      } finally {
        exportingRef.current = false
        setExportMode(null)
      }
    })()
  }

  const clearLongPress = () => {
    if (longPressTimerRef.current !== null) {
      window.clearTimeout(longPressTimerRef.current)
      longPressTimerRef.current = null
    }
    touchStartRef.current = null
  }

  useEffect(() => () => clearLongPress(), [])

  if (editing && !selectMode) {
    const finish = (title: string) => {
      setEditing(false)
      if (title.trim() && title.trim() !== displayTitle) {
        renameSession(session.id, title.trim())
      }
    }
    return (
      <input
        className={styles.renameInput}
        defaultValue={displayTitle}
        autoFocus
        onFocus={(event) => event.target.select()}
        onBlur={(event) => finish(event.target.value)}
        onKeyDown={(event) => {
          if (event.key === 'Enter' && !event.nativeEvent.isComposing) {
            finish(event.currentTarget.value)
          } else if (event.key === 'Escape') {
            setEditing(false)
          }
        }}
      />
    )
  }

  const handleActivate = () => {
    if (longPressTriggeredRef.current) {
      longPressTriggeredRef.current = false
      return
    }
    if (selectMode) {
      onToggleSelect?.()
      return
    }
    selectSession(session.id)
    closeMobileSider()
  }

  return (
    <div
      className={clsx(
        styles.item,
        !selectMode && active && styles.active,
        !selectMode && menuOpen && styles.menuOpen
      )}
      onTouchStart={(event) => {
        if (selectMode || event.touches.length !== 1) {
          return
        }
        const touch = event.touches[0]
        touchStartRef.current = { x: touch.clientX, y: touch.clientY }
        longPressTriggeredRef.current = false
        longPressTimerRef.current = window.setTimeout(() => {
          longPressTimerRef.current = null
          longPressTriggeredRef.current = true
          if (typeof navigator !== 'undefined' && typeof navigator.vibrate === 'function') {
            navigator.vibrate(12)
          }
          setMenuOpen(true)
        }, 450)
      }}
      onTouchMove={(event) => {
        if (!touchStartRef.current || event.touches.length !== 1) {
          clearLongPress()
          return
        }
        const touch = event.touches[0]
        if (
          Math.abs(touch.clientX - touchStartRef.current.x) > 10 ||
          Math.abs(touch.clientY - touchStartRef.current.y) > 10
        ) {
          clearLongPress()
        }
      }}
      onTouchEnd={clearLongPress}
      onTouchCancel={clearLongPress}
      onContextMenu={(event) => {
        if (selectMode) {
          return
        }
        event.preventDefault()
        clearLongPress()
        setMenuOpen(true)
      }}
      onClick={handleActivate}
    >
      <div
        className={styles.itemMain}
        role={selectMode ? 'checkbox' : 'button'}
        aria-checked={selectMode ? selected : undefined}
        aria-current={!selectMode && active ? 'page' : undefined}
        tabIndex={0}
        onKeyDown={(event) => {
          if (event.key === 'Enter' || event.key === ' ') {
            event.preventDefault()
            event.stopPropagation()
            handleActivate()
          }
        }}
      >
        {selectMode ? (
          <span
            className={clsx(styles.checkbox, selected && styles.checkboxChecked)}
            aria-hidden="true"
          >
            {selected ? <IconCheckMark12 /> : null}
          </span>
        ) : null}
        {session.pinnedAt ? (
          <span className={styles.pinBadge} aria-hidden="true">
            <IconPinOutline16 />
          </span>
        ) : null}
        <div className={styles.title}>{displayTitle}</div>
      </div>
      {!selectMode ? (
        <div
          className={styles.action}
          onClick={(event) => event.stopPropagation()}
          onTouchStart={(event) => event.stopPropagation()}
        >
          <Menu
            open={menuOpen}
            onOpenChange={setMenuOpen}
            options={[
              {
                key: 'pin',
                label: session.pinnedAt
                  ? t('sessionItemMenuUnpinOption')
                  : t('sessionItemMenuPinOption'),
                icon: <IconPinOutline16 />,
                onSelect: () => togglePinSession(session.id),
              },
              {
                key: 'branch',
                label: t('sessionItemMenuBranchOption'),
                icon: <IconBranchOutline16 />,
                onSelect: handleBranch,
              },
              ...(onEnterSelect
                ? [
                    {
                      key: 'select',
                      label: t('sessionItemMenuSelectOption'),
                      icon: <IconMultiSelectOutline16 />,
                      onSelect: onEnterSelect,
                    },
                  ]
                : []),
              {
                key: 'rename',
                label: t('sessionItemMenuRenameOption'),
                icon: <IconEditOutline16 />,
                onSelect: () => setEditing(true),
              },
              {
                key: 'autoTitle',
                label: t('sessionItemMenuAutoTitleOption'),
                icon: <IconSparkleOutline18 />,
                onSelect: handleAutoTitle,
              },
              {
                key: 'export',
                label: t('sessionItemMenuExportOption'),
                icon: <IconDownloadOutline16 />,
                onSelect: () => setExportModalOpen(true),
              },
              {
                key: 'delete',
                label: t('delete'),
                icon: <IconTrashOutline16 />,
                danger: true,
                onSelect: onDelete,
              },
            ]}
          >
            {({ toggle }) => (
              <IconButton icon={<IconEllipsisOutline16 />} aria-label={t('more')} onClick={toggle} />
            )}
          </Menu>
        </div>
      ) : null}
      {exportModalOpen ? (
        <ExportActionModal
          title={t('sessionItemMenuExportOption')}
          busy={exportMode !== null}
          activeMode={exportMode}
          onSelect={handleExport}
          onClose={() => setExportModalOpen(false)}
        />
      ) : null}
    </div>
  )
})
