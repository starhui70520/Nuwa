/**
 * @file Sider.tsx
 * @description 桌面端主侧边栏与移动端推拉抽屉会话导航中心（模块职责：编排新建对话、标题同步过滤 + IndexedDB 全文异步防抖检索、按置顶与自然日跨午夜自动刷新的时间分组列表、滚动增量分页渲染、批量多选置顶/导出/删除及底部账号资料与实时余额入口）。
 *
 * 调用链与组件层级：
 * - 上游调用方：应用根布局（桌面端常驻挂载 `<Sider />`，移动端底层挂载 `<MobileSider />`）。
 * - 下游依赖：`useChatStore`、`searchSessionIdsByContent`（`db.js`）、`groupSessions`、`exportAndSaveSessions`、`useBalance` / `refreshBalance`、`useSettings`、`SessionItem`、`ExportActionModal`、`Modal` 与 `openSettings`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 双阶段无阻塞检索：输入搜索词立即同步过滤标题命中项，同时经 180ms（低端设备 200ms）防抖 + `AbortController` 启动 IndexedDB 消息正文流式检索，关键字变更时旧批次结果即时作废。
 * - 增量虚拟窗口与跨天自动刷新：列表按每批 60 条（低端设备 30 条）懒加载，首屏未撑满视口时自动补批；精准定时至本地午夜 00:00 及页面恢复可见/聚焦时重算「今天/昨天/7天内」分组并刷新余额。
 * - 移动端抽屉无障碍：`MobileSider` 在收起且非拖拽态下标注 `aria-hidden={true}`，抽屉关闭时自动退出批量多选模式并回收分页上限。
 */
import clsx from 'clsx'
import { useEffect, useMemo, useRef, useState } from 'react'
import { isLowPerfDevice } from '../../app/devicePerf.js'
import logoUrl from '../../assets/logo.png'
import { useTranslate } from '../../i18n/index.js'
import { refreshBalance, useBalance } from '../../services/api/balance.js'
import { openExternalUrl } from '../../services/externalLink.js'
import {
  exportAndSaveSessions,
  type ExportDestination,
  type ExportFormat,
} from '../../services/chat/backup.js'
import { searchSessionIdsByContent } from '../../services/chat/db.js'
import { groupSessions } from '../../services/chat/sessionGroups.js'
import { newChat, removeSession, setSessionsPinned, useChatStore } from '../../services/chat/store.js'
import type { SessionSummary } from '../../services/chat/types.js'
import {
  getRankChordDisplayName,
  isUsingDeepSeekAccount,
  isUsingRankAIFree,
  setSiderCollapsed,
  shouldShowRankAIGiftUi,
  useSettings,
} from '../../services/settings.js'
import { Button } from '../base/Button.js'
import { ExportActionModal } from '../base/ExportActionModal.js'
import { IconButton } from '../base/IconButton.js'
import {
  IconCloseFill14,
  IconCloseOutline16,
  IconDownloadOutline16,
  IconEllipsisOutline16,
  IconPanelLeftOutline16,
  IconPinOutline16,
  IconSearchOutline16,
  IconTrashOutline16,
  NewChatIcon,
} from '../base/icons.js'
import { Modal } from '../base/Modal.js'
import { showToast } from '../base/toastState.js'
import { openSettings } from '../settings/settingsDialogState.js'
import { closeMobileSider, useMobileSider } from './mobileSiderState.js'
import { SessionItem } from './SessionItem.js'
import styles from './Sider.module.css'

/** 根据设备性能档位返回侧边栏会话列表单批渲染与全文检索的条数上限 */
const getSiderBatchSize = () => (isLowPerfDevice() ? 30 : 60)

/** 展开的侧边栏：搜索框 / 会话列表 / 底部账号入口 */
export const Sider = ({ mobile = false }: { mobile?: boolean }) => {
  const t = useTranslate()
  const sessions = useChatStore((state) => state.sessions)
  const activeId = useChatStore((state) => state.activeId)
  const isAccount = useSettings((state) => isUsingDeepSeekAccount(state))
  const isRankAIFree = useSettings((state) => isUsingRankAIFree(state))
  const showRankAIGiftUi = useSettings((state) => shouldShowRankAIGiftUi(state))
  const rcUser = useSettings((state) => state.rcUser)
  const dshAccountLabel = useSettings((state) => state.dshAccountLabel)
  const apiModel = useSettings((state) => state.apiModel)
  const balance = useBalance((state) => state.balance)
  const mobileOpen = useMobileSider((state) => state.open)
  const [now, setNow] = useState(Date.now)
  const [query, setQuery] = useState('')
  const [contentSearch, setContentSearch] = useState<{
    titles: SessionSummary[]
    matches: SessionSummary[] | null
    fetchedLimit: number
    exhausted: boolean
  } | null>(null)
  const contentSearchRef = useRef(contentSearch)
  contentSearchRef.current = contentSearch
  const [deleting, setDeleting] = useState<SessionSummary | null>(null)
  const [deletePending, setDeletePending] = useState(false)
  const [selectMode, setSelectMode] = useState(false)
  const [selectedIds, setSelectedIds] = useState<Set<string>>(() => new Set())
  const [batchDeleting, setBatchDeleting] = useState(false)
  const [batchExportOpen, setBatchExportOpen] = useState(false)
  const [batchExportMode, setBatchExportMode] = useState<ExportDestination | null>(null)
  const [renderLimit, setRenderLimit] = useState(getSiderBatchSize)
  const listRef = useRef<HTMLDivElement | null>(null)

  const normalizedQuery = query.trim().toLowerCase()
  const titleMatches = useMemo(() => {
    if (!normalizedQuery) {
      return sessions
    }
    const untitled = t('untitledChat')
    return sessions.filter((session) =>
      (session.title || untitled).toLowerCase().includes(normalizedQuery)
    )
  }, [sessions, normalizedQuery, t])

  useEffect(() => {
    setRenderLimit(getSiderBatchSize())
  }, [normalizedQuery])

  const searchLimit = Math.max(60, renderLimit + 30)

  useEffect(() => {
    if (!normalizedQuery || titleMatches.length === sessions.length) {
      setContentSearch(null)
      return
    }
    const existing = contentSearchRef.current
    const isPagination = existing?.titles === titleMatches && existing.matches !== null
    if (
      isPagination &&
      existing &&
      (existing.exhausted ||
        (existing.matches?.length ?? 0) >= searchLimit ||
        existing.fetchedLimit >= searchLimit)
    ) {
      return
    }
    const controller = new AbortController()
    const debounceMs = isPagination ? 0 : isLowPerfDevice() ? 200 : 180
    const timer = setTimeout(() => {
      const titleMatched = new Set(titleMatches.map((session) => session.id))
      const showPreview = (matches: SessionSummary[]) => {
        if (!controller.signal.aborted) {
          setContentSearch((prev) => ({
            titles: titleMatches,
            matches:
              prev?.titles === titleMatches && (prev.matches?.length ?? 0) > matches.length
                ? prev.matches
                : matches,
            fetchedLimit: searchLimit,
            exhausted: false,
          }))
        }
      }
      void searchSessionIdsByContent(normalizedQuery, controller.signal, titleMatched, sessions, {
        limit: searchLimit,
        show: showPreview,
      })
        .then((ids) => {
          if (controller.signal.aborted) {
            return
          }
          const matches = ids.size
            ? sessions.filter((session) => ids.has(session.id) || titleMatched.has(session.id))
            : titleMatches
          const exhausted =
            ids.size < searchLimit && matches.length !== searchLimit
          setContentSearch({
            titles: titleMatches,
            matches,
            fetchedLimit: Math.max(searchLimit, matches.length),
            exhausted: matches.length !== searchLimit && ids.size !== searchLimit ? true : exhausted,
          })
        })
        .catch(() => {
          if (!controller.signal.aborted) {
            setContentSearch({
              titles: titleMatches,
              matches: null,
              fetchedLimit: searchLimit,
              exhausted: true,
            })
          }
        })
    }, debounceMs)
    return () => {
      clearTimeout(timer)
      controller.abort()
    }
  }, [normalizedQuery, sessions, titleMatches, searchLimit])

  // 关键字或会话目录变化时，上一轮结果立即失效，标题仍可直接显示。
  const currentSearch = contentSearch?.titles === titleMatches ? contentSearch : null
  const filteredSessions = currentSearch?.matches ?? titleMatches
  const hasMoreSearchMatches = Boolean(
    currentSearch?.matches && !currentSearch.exhausted
  )

  const visibleSessions = useMemo(
    () =>
      filteredSessions.length > renderLimit
        ? filteredSessions.slice(0, renderLimit)
        : filteredSessions,
    [filteredSessions, renderLimit]
  )

  const groups = useMemo(() => groupSessions(visibleSessions, now, t), [visibleSessions, now, t])

  // 大屏或低性能档位初始 30 条尚未填满视口时自动补齐，避免无法触发滚动导致剩余对话不可见
  useEffect(() => {
    if (renderLimit >= filteredSessions.length && !hasMoreSearchMatches) {
      return
    }
    const el = listRef.current
    if (!el || el.clientHeight === 0) {
      return
    }
    if (el.scrollHeight - el.scrollTop - el.clientHeight < 320) {
      const step = getSiderBatchSize()
      const cap = hasMoreSearchMatches ? sessions.length : filteredSessions.length
      if (renderLimit < cap) {
        setRenderLimit((prev) => Math.min(cap, prev + step))
      }
    }
  }, [renderLimit, filteredSessions.length, hasMoreSearchMatches, sessions.length, mobileOpen])

  useEffect(() => {
    let timer: ReturnType<typeof setTimeout>
    const refresh = () => {
      clearTimeout(timer)
      const time = Date.now()
      setNow(time)
      const midnight = new Date(time).setHours(24, 0, 0, 0)
      timer = setTimeout(refresh, midnight - time)
    }
    const onVisibilityChange = () => {
      if (document.visibilityState === 'visible') {
        refresh()
        void refreshBalance()
      }
    }
    const onFocus = () => {
      refresh()
      void refreshBalance()
    }
    refresh()
    void refreshBalance()
    document.addEventListener('visibilitychange', onVisibilityChange)
    window.addEventListener('focus', onFocus)
    return () => {
      clearTimeout(timer)
      document.removeEventListener('visibilitychange', onVisibilityChange)
      window.removeEventListener('focus', onFocus)
    }
  }, [])

  useEffect(() => {
    if (!mobile || mobileOpen) {
      void refreshBalance()
    }
    if (mobile && !mobileOpen) {
      setSelectMode(false)
      setSelectedIds(new Set())
      setRenderLimit(getSiderBatchSize())
    }
  }, [mobile, mobileOpen])

  const validSelectedIds = useMemo(() => {
    if (!selectMode || selectedIds.size === 0) {
      return []
    }
    const existing = new Set(sessions.map((session) => session.id))
    return Array.from(selectedIds).filter((id) => existing.has(id))
  }, [selectMode, selectedIds, sessions])

  const allSelectedPinned = useMemo(() => {
    if (validSelectedIds.length === 0) {
      return false
    }
    const byId = new Map(sessions.map((session) => [session.id, session]))
    return validSelectedIds.every((id) => Boolean(byId.get(id)?.pinnedAt))
  }, [validSelectedIds, sessions])

  const enterSelectMode = (initialId: string) => {
    setSelectMode(true)
    setSelectedIds(new Set([initialId]))
  }

  const exitSelectMode = () => {
    setSelectMode(false)
    setSelectedIds(new Set())
  }

  const toggleSelectedId = (id: string) => {
    setSelectedIds((prev) => {
      const next = new Set(prev)
      if (next.has(id)) {
        next.delete(id)
      } else {
        next.add(id)
      }
      return next
    })
  }

  const onBatchPin = () => {
    if (validSelectedIds.length === 0) {
      return
    }
    setSessionsPinned(validSelectedIds, !allSelectedPinned)
    exitSelectMode()
  }

  const onBatchExport = async (mode: ExportDestination, format: ExportFormat) => {
    if (validSelectedIds.length === 0 || batchExportMode !== null) {
      return
    }
    setBatchExportMode(mode)
    try {
      const res = await exportAndSaveSessions(validSelectedIds, mode, format)
      setBatchExportOpen(false)
      exitSelectMode()
      if (res.savedPath) {
        showToast({ key: 'historyExportSaved', params: { path: res.savedPath } })
      } else if (mode === 'save') {
        showToast({ key: 'sessionExported' })
      }
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error)
      showToast({ key: 'historyExportFailed', params: { message }, type: 'error' })
    } finally {
      setBatchExportMode(null)
    }
  }

  const profileName = isAccount
    ? dshAccountLabel || t('dshAccountLabel')
    : isRankAIFree
      ? getRankChordDisplayName(rcUser) || t('rcAccountLabel')
      : apiModel.trim() || t('appName')
  const profileAvatarUrl = isRankAIFree && rcUser?.avatar_url ? rcUser.avatar_url : logoUrl
  const visibleBalance = isRankAIFree && !showRankAIGiftUi ? null : balance
  const onOpenBalance = () => {
    if (isRankAIFree) {
      openSettings('balance')
      return
    }
    openExternalUrl('https://platform.deepseek.com/top_up')
  }

  return (
    <div className={clsx(styles.sider, mobile && styles.mobile)}>
      {selectMode ? (
        <div className={styles.selectHeader}>
          <div className={styles.selectTitle}>
            {t('siderSelectedCount', { count: validSelectedIds.length })}
          </div>
          <button
            type="button"
            className={styles.selectClose}
            aria-label={t('close')}
            onClick={exitSelectMode}
          >
            <IconCloseOutline16 />
          </button>
        </div>
      ) : (
        <>
          {!mobile ? (
            <>
              <div className={styles.top}>
                <div className={styles.brand}>
                  <img src={logoUrl} alt="" className={styles.brandLogo} />
                  <div className={styles.appName}>{t('appName')}</div>
                </div>
                <IconButton
                  size="m"
                  icon={<IconPanelLeftOutline16 />}
                  tooltip={t('collapseSiderbarButton')}
                  tooltipPlacement="bottom"
                  onClick={() => setSiderCollapsed(true)}
                />
              </div>
              <button
                type="button"
                className={styles.newChat}
                onClick={() => {
                  newChat()
                  closeMobileSider()
                }}
              >
                <span className={styles.newChatIcon}>
                  <NewChatIcon />
                </span>
                {t('newChat')}
              </button>
            </>
          ) : null}

          <div className={styles.searchWrap}>
            <span className={styles.searchIcon}>
              <IconSearchOutline16 />
            </span>
            <input
              type="search"
              className={styles.searchInput}
              placeholder={t('siderSearchPlaceholder')}
              value={query}
              onChange={(event) => setQuery(event.target.value)}
            />
            {query ? (
              <button
                type="button"
                className={styles.searchClear}
                aria-label={t('close')}
                onClick={() => setQuery('')}
              >
                <IconCloseFill14 />
              </button>
            ) : null}
          </div>
        </>
      )}

      <div className={styles.listWrap}>
        {sessions.length === 0 ? (
          <div className={styles.emptyState}>
            <div className={styles.emptyTitle}>{t('siderEmptyTitle')}</div>
            <div className={styles.emptySubtitle}>{t('siderEmptySubtitle')}</div>
            <button
              type="button"
              className={styles.emptyAction}
              onClick={() => {
                newChat({ silentIfAlreadyNew: mobile })
                closeMobileSider()
              }}
            >
              {t('newChat')}
            </button>
          </div>
        ) : filteredSessions.length === 0 ? (
          <div className={styles.emptySearch} role="status">
            {!currentSearch
              ? t('siderSearching')
              : currentSearch.matches
                ? t('siderSearchEmpty')
                : t('siderSearchFailed')}
          </div>
        ) : (
          <div
            ref={listRef}
            className={styles.list}
            onScroll={(event) => {
              if (renderLimit >= filteredSessions.length && !hasMoreSearchMatches) {
                return
              }
              const el = event.currentTarget
              if (el.scrollHeight - el.scrollTop - el.clientHeight < 320) {
                const step = getSiderBatchSize()
                const cap = hasMoreSearchMatches ? sessions.length : filteredSessions.length
                if (renderLimit < cap) {
                  setRenderLimit((prev) => Math.min(cap, prev + step))
                }
              }
            }}
          >
            {groups.map((group) => (
              <div key={group.key} className={styles.section}>
                <div className={styles.sectionHeader}>{group.label}</div>
                {group.sessions.map((session) => (
                  <SessionItem
                    key={session.id}
                    session={session}
                    active={session.id === activeId}
                    selectMode={selectMode}
                    selected={selectedIds.has(session.id)}
                    onToggleSelect={() => toggleSelectedId(session.id)}
                    onEnterSelect={() => enterSelectMode(session.id)}
                    onDelete={() => setDeleting(session)}
                  />
                ))}
              </div>
            ))}
          </div>
        )}
      </div>

      <div className={styles.bottom}>
        {selectMode ? (
          <div className={styles.selectBar}>
            <button
              type="button"
              className={styles.selectAction}
              disabled={validSelectedIds.length === 0}
              onClick={onBatchPin}
            >
              <IconPinOutline16 />
              <span>
                {allSelectedPinned
                  ? t('sessionItemMenuUnpinOption')
                  : t('sessionItemMenuPinOption')}
              </span>
            </button>
            <span className={styles.selectDivider} aria-hidden="true" />
            <button
              type="button"
              className={styles.selectAction}
              disabled={validSelectedIds.length === 0 || batchExportMode !== null}
              onClick={() => setBatchExportOpen(true)}
            >
              <IconDownloadOutline16 />
              <span>{t('siderBatchExport')}</span>
            </button>
            <span className={styles.selectDivider} aria-hidden="true" />
            <button
              type="button"
              className={clsx(styles.selectAction, styles.selectActionDanger)}
              disabled={validSelectedIds.length === 0}
              onClick={() => setBatchDeleting(true)}
            >
              <IconTrashOutline16 />
              <span>{t('delete')}</span>
            </button>
          </div>
        ) : (
          <div className={styles.settings} onClick={() => openSettings('general')}>
            <button
              type="button"
              className={styles.settingsTrigger}
              onClick={(event) => {
                event.stopPropagation()
                openSettings('general')
              }}
            >
              <img src={profileAvatarUrl} alt="" className={styles.profileAvatar} />
              <span className={styles.settingsLabel}>{profileName}</span>
            </button>
            {visibleBalance ? (
              <button
                type="button"
                className={clsx(
                  styles.profileBalance,
                  (!visibleBalance.isAvailable || Number(visibleBalance.totalBalance) <= 0) &&
                    styles.profileBalanceLow
                )}
                title={t('accountBalanceTooltip', { amount: visibleBalance.formatted })}
                onClick={(event) => {
                  event.stopPropagation()
                  onOpenBalance()
                }}
              >
                {visibleBalance.formatted}
              </button>
            ) : null}
            <span className={styles.profileMore} aria-hidden="true">
              <IconEllipsisOutline16 />
            </span>
          </div>
        )}
      </div>

      {batchExportOpen ? (
        <ExportActionModal
          title={t('siderBatchExportTitle', { count: validSelectedIds.length })}
          busy={batchExportMode !== null}
          activeMode={batchExportMode}
          onSelect={(mode, format) => void onBatchExport(mode, format)}
          onClose={() => setBatchExportOpen(false)}
        />
      ) : null}

      {batchDeleting ? (
        <Modal
          title={t('deleteBatchSessionsTitle', { count: validSelectedIds.length })}
          onClose={() => {
            if (!deletePending) {
              setBatchDeleting(false)
            }
          }}
          footer={
            <>
              <Button
                variant="outlined"
                disabled={deletePending}
                onClick={() => setBatchDeleting(false)}
              >
                {t('cancel')}
              </Button>
              <Button
                variant="danger"
                disabled={deletePending}
                onClick={async () => {
                  setDeletePending(true)
                  try {
                    let anyFailed = false
                    for (const id of validSelectedIds) {
                      const ok = await removeSession(id)
                      if (!ok) {
                        anyFailed = true
                      }
                    }
                    setBatchDeleting(false)
                    exitSelectMode()
                    if (anyFailed) {
                      showToast({ key: 'sessionDeleteFailed', type: 'error' })
                    }
                  } finally {
                    setDeletePending(false)
                  }
                }}
              >
                {t('delete')}
              </Button>
            </>
          }
        >
          {t('deleteBatchSessionsDescription')}
        </Modal>
      ) : null}

      {deleting ? (
        <Modal
          title={t('deleteSessionModalContentTitle')}
          onClose={() => {
            if (!deletePending) {
              setDeleting(null)
            }
          }}
          footer={
            <>
              <Button variant="outlined" disabled={deletePending} onClick={() => setDeleting(null)}>
                {t('cancel')}
              </Button>
              <Button
                variant="danger"
                disabled={deletePending}
                onClick={async () => {
                  setDeletePending(true)
                  try {
                    if (await removeSession(deleting.id)) {
                      setDeleting(null)
                    } else {
                      showToast({ key: 'sessionDeleteFailed', type: 'error' })
                    }
                  } finally {
                    setDeletePending(false)
                  }
                }}
              >
                {t('delete')}
              </Button>
            </>
          }
        >
          {t('deleteSessionWithFilesDescription')}
        </Modal>
      ) : null}
    </div>
  )
}

/** 移动端推拉式抽屉：位于主卡片层下方，支持点击开关与手指跟手划入/划出 */
export const MobileSider = () => {
  const open = useMobileSider((state) => state.open)
  const dragProgress = useMobileSider((state) => state.dragProgress)
  const dragging = dragProgress !== null
  const style = dragging
    ? {
        opacity: dragProgress,
        visibility: 'visible' as const,
        transform: `translateX(${(dragProgress - 1) * 24}px)`,
        transition: 'none',
      }
    : undefined
  return (
    <div
      className={clsx(styles.drawer, open && styles.drawerOpen)}
      style={style}
      aria-hidden={!open && !dragging}
    >
      <Sider mobile />
    </div>
  )
}
