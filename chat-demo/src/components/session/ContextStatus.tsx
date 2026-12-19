/**
 * @file ContextStatus.tsx
 * @description 会话上下文水位指示器、会话级综合设置弹窗与自选轮次导出模块（模块职责：实时计算当前分支在 1M 上下文窗口中的 Token 压力水位并以四色圆环呈现；点击展开会话设置面板，统一管控 TTS 朗读静音、自动/手动上下文记忆压缩、跨会话接力 Handoff、记忆摘要增删改恢复及按轮次选择性导出 Markdown/ZIP）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`SessionView.tsx`（桌面端顶栏右侧挂载 `ContextStatus`）与 `MobileHeader.tsx`（消费 `getSessionPressureLevel` 并在单击标题胶囊时打开 `SessionSettingsModal`）。
 * - 下游依赖：`compaction.js` / `compactionConsent.js`、`backup.js`（`exportAndSaveSelectedRounds`）、`useChatStore`、`useReadAloud`、`useSettings`、`Modal` 与 `showToast`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 四色压力分级：按预计投影 Token 占 1,000,000 窗口比例划分 `green`（<50%）、`yellow`（50%-75%）、`orange`（75%-90%）、`red`（>=90%）；压缩执行中圆环切换为旋转动效。
 * - 隐私与平台授权守卫：开启自动压缩或对需授权渠道触发手动压缩前，强制弹出知情同意/单次授权二级确认 `Modal`（校验 `compactionScope` 一致性）；存在已撤销记忆时覆盖压缩前二次确认防误删。
 * - 无障碍语义：自动压缩开关使用 `role="switch"` + `aria-checked`，导出格式切换栏使用 `role="tablist"` / `role="tab"` + `aria-selected`。
 */
import {
  compactionScope,
  mayAutoCompact,
  needsCompactionConsent,
  setPlatformCompactionEnabled,
} from '../../services/chat/compactionConsent.js'
import clsx from 'clsx'
import { memo, useMemo, useState } from 'react'
import { useTranslate } from '../../i18n/index.js'
import {
  exportAndSaveSelectedRounds,
  type ExportDestination,
} from '../../services/chat/backup.js'
import { getVisibleMessages } from '../../services/chat/branches.js'
import {
  buildSessionHandoffText,
  inspectContextStats,
  retryCompactionTargets,
} from '../../services/chat/compaction.js'
import { getContextRounds, getReplyText } from '../../services/chat/reply.js'
import {
  clearSessionCompactions,
  compactSession,
  deleteCompactionSpan,
  restoreDisabledCompactions,
  setSessionAutoCompact,
  startHandoffSession,
  stopCompaction,
  updateCompactionSummary,
  useChatStore,
  warmSessionRuleDocs,
} from '../../services/chat/store.js'
import type { CompactionSpan, Session } from '../../services/chat/types.js'
import { setTtsMuted, useSettings } from '../../services/settings.js'
import { stopReadAloud, useReadAloud } from '../../services/speech/readAloud.js'
import { copyText } from '../../utils/clipboard.js'
import {
  IconCheckMark12,
  IconDownloadOutline16,
  IconSpeakerMutedOutline20,
  IconSpeakerOutline20,
} from '../base/icons.js'
import { Modal } from '../base/Modal.js'
import { showToast } from '../base/toastState.js'
import styles from './ContextStatus.module.css'

/** 将整数 Token 数量格式化为紧凑可读字符串（`<1k` 原样、`k` 保留 1 位小数、`M` 保留 2 位小数） */
const formatTokens = (tokens: number): string => {
  if (tokens >= 1_000_000) {
    return `${(tokens / 1_000_000).toFixed(2)}M`
  }
  if (tokens >= 1000) {
    return `${(tokens / 1000).toFixed(1)}k`
  }
  return String(tokens)
}

const RING_RADIUS = 7.5
const RING_CIRCUMFERENCE = 2 * Math.PI * RING_RADIUS
/** 进度环与进度条对应的满载上下文刻度（DeepSeek 1M 窗口） */
const DISPLAY_CONTEXT_WINDOW_TOKENS = 1_000_000

/** 上下文容量压力四色等级枚举 */
export type ContextPressureLevel = 'green' | 'yellow' | 'orange' | 'red'

/** 根据归一化压力比值（0~1）映射对应的四色等级 */
const getPressureLevel = (pressure: number): ContextPressureLevel => {
  if (pressure >= 0.9) {
    return 'red'
  }
  if (pressure >= 0.75) {
    return 'orange'
  }
  if (pressure >= 0.5) {
    return 'yellow'
  }
  return 'green'
}

/** 计算指定会话的上下文压力档位（供移动端顶栏状态点使用） */
export const getSessionPressureLevel = (session: Session): ContextPressureLevel => {
  const visible = getVisibleMessages(session)
  const base = inspectContextStats(visible, session.compactions, session.compactionsUpdatedAt)
  const pressure = Math.min(1, base.estimatedProjectedTokens / DISPLAY_CONTEXT_WINDOW_TOKENS)
  return getPressureLevel(pressure)
}

/** 会话设置弹窗内的单条已生效记忆压缩片段折叠/编辑项组件 */
const MemoryListItem = ({
  sessionId,
  span,
}: {
  sessionId: string
  span: CompactionSpan
}) => {
  const t = useTranslate()
  const [expanded, setExpanded] = useState(false)
  const [editing, setEditing] = useState(false)
  const [draft, setDraft] = useState(span.summary)

  return (
    <div className={styles.memoryItem}>
      <button
        type="button"
        className={styles.memoryHeader}
        aria-expanded={expanded}
        onClick={() => {
          setExpanded((prev) => !prev)
          if (expanded) {
            setEditing(false)
          }
        }}
      >
        <span className={styles.memoryTitleWrap}>
          <span className={styles.memoryTitle}>{span.title}</span>
          {span.editedByUser ? (
            <span className={styles.editedDot} title={t('compactMemoryEditedBadge')} />
          ) : null}
        </span>
        <span className={styles.memoryMeta}>
          {expanded ? t('compactMemoryCollapse') : t('compactMemoryExpand')}
        </span>
      </button>

      {expanded ? (
        <div className={styles.memoryBody}>
          {span.keywords && span.keywords.length > 0 ? (
            <div className={styles.keywordsRow}>
              {span.keywords.map((kw) => (
                <span key={kw} className={styles.keywordChip}>
                  {kw}
                </span>
              ))}
            </div>
          ) : null}

          {editing ? (
            <textarea
              className={styles.editor}
              value={draft}
              onChange={(event) => setDraft(event.target.value)}
            />
          ) : (
            <pre className={styles.summaryText}>{span.summary}</pre>
          )}

          <div className={styles.itemActions}>
            {editing ? (
              <>
                <button
                  type="button"
                  className={styles.btn}
                  onClick={() => {
                    setEditing(false)
                    setDraft(span.summary)
                  }}
                >
                  {t('compactMemoryCancel')}
                </button>
                <button
                  type="button"
                  className={clsx(styles.btn, styles.btnPrimary)}
                  onClick={() => {
                    const cleaned = draft.trim()
                    if (!cleaned) {
                      return
                    }
                    updateCompactionSummary(sessionId, span.id, cleaned)
                    setEditing(false)
                    showToast({ key: 'compactMemorySavedToast' })
                  }}
                >
                  {t('compactMemorySave')}
                </button>
              </>
            ) : (
              <>
                <button
                  type="button"
                  className={clsx(styles.btn, styles.btnGhostDanger)}
                  onClick={() => {
                    deleteCompactionSpan(sessionId, span.id)
                    showToast({ key: 'compactMemoryRestoredToast' })
                  }}
                >
                  {t('compactMemoryRestore')}
                </button>
                <button
                  type="button"
                  className={styles.btn}
                  onClick={() => {
                    setDraft(span.summary)
                    setEditing(true)
                  }}
                >
                  {t('compactMemoryEdit')}
                </button>
              </>
            )}
          </div>
        </div>
      ) : null}
    </div>
  )
}

/**
 * 嵌在右上角胶囊内的极简四色环形进度按钮 + 点击展开的「上下文记忆」面板。
 */
export const ContextStatus = memo(function ContextStatus({
  session,
  streaming,
}: {
  session: Session
  streaming: boolean
}) {
  const t = useTranslate()
  const [open, setOpen] = useState(false)
  const compactProgress = useChatStore((state) => state.compacting[session.id])
  const compacting = Boolean(compactProgress)

  const stats = useMemo(() => {
    const visible = getVisibleMessages(session)
    const base = inspectContextStats(visible, session.compactions, session.compactionsUpdatedAt)
    const pressure = Math.min(1, base.estimatedProjectedTokens / DISPLAY_CONTEXT_WINDOW_TOKENS)
    return {
      ...base,
      pressure,
    }
  }, [session])

  const globalAutoCompact = useSettings((state) => state.autoCompactEnabled && mayAutoCompact(state))
  const autoCompact = globalAutoCompact && session.autoCompact === true && !session.autoCompactNeedsConsent

  if (
    stats.totalRounds < 1 &&
    stats.activeCompactions.length === 0 &&
    !compacting &&
    !autoCompact
  ) {
    return null
  }

  const level = getPressureLevel(stats.pressure)
  const ringLevelClass =
    level === 'red'
      ? styles.levelRed
      : level === 'orange'
        ? styles.levelOrange
        : level === 'yellow'
          ? styles.levelYellow
          : styles.levelGreen

  const dashOffset = compacting
    ? RING_CIRCUMFERENCE * 0.65
    : RING_CIRCUMFERENCE * (1 - Math.max(0.08, stats.pressure))

  return (
    <>
      <button
        type="button"
        className={styles.trigger}
        aria-label={t('contextStatusModalTitle')}
        title={t('contextStatusCurrentTokens', { tokens: formatTokens(stats.estimatedProjectedTokens) })}
        onClick={() => setOpen(true)}
      >
        <svg
          width="20"
          height="20"
          viewBox="0 0 20 20"
          className={clsx(styles.ring, compacting && styles.ringSpinning)}
          aria-hidden
        >
          <circle
            cx="10"
            cy="10"
            r={RING_RADIUS}
            fill="none"
            strokeWidth="2.4"
            className={styles.ringTrack}
          />
          <circle
            cx="10"
            cy="10"
            r={RING_RADIUS}
            fill="none"
            strokeWidth="2.4"
            strokeDasharray={RING_CIRCUMFERENCE}
            strokeDashoffset={dashOffset}
            strokeLinecap="round"
            className={clsx(styles.ringFill, ringLevelClass)}
          />
        </svg>
      </button>

      {open ? (
        <SessionSettingsModal
          session={session}
          streaming={streaming}
          onClose={() => setOpen(false)}
        />
      ) : null}
    </>
  )
})

/** 统一的「会话设置」弹窗：整合语音朗读静音、上下文水位与自动压缩开关、记忆片段管理 */
export const SessionSettingsModal = ({
  session,
  streaming = false,
  onClose,
}: {
  session?: Session
  streaming?: boolean
  onClose: () => void
}) => {
  const t = useTranslate()
  const reading = useReadAloud((state) => state.status !== 'idle')
  const ttsMuted = useSettings((state) => state.ttsMuted)
  const globalAutoCompact = useSettings((state) => state.autoCompactEnabled && mayAutoCompact(state))
  const needsConsent = useSettings(needsCompactionConsent)
  const speakerActive = reading || !ttsMuted
  const compactProgress = useChatStore((state) =>
    session ? state.compacting[session.id] : undefined
  )
  const compacting = Boolean(compactProgress)
  const importingHistory = useChatStore((state) => state.importingHistory)
  const autoCompact = globalAutoCompact && session?.autoCompact === true && !session.autoCompactNeedsConsent
  const [selectiveExportOpen, setSelectiveExportOpen] = useState(false)
  const [confirmRestoreAllOpen, setConfirmRestoreAllOpen] = useState(false)
  const [confirmOverwriteDisabledOpen, setConfirmOverwriteDisabledOpen] = useState(false)
  const [confirmAutoCompactOnOpen, setConfirmAutoCompactOnOpen] = useState(false)
  const [manualApproval, setManualApproval] = useState<{
    id: string; scope: string; purgeDisabled: boolean; retryOnly: boolean
  } | null>(null)

  const stats = useMemo(() => {
    if (!session) {
      return null
    }
    const visible = getVisibleMessages(session)
    const base = inspectContextStats(visible, session.compactions, session.compactionsUpdatedAt)
    const compactedRounds = base.totalRounds - base.uncompactedCount
    const lastReport = session.compactionReport
    const report = lastReport && visible.some((item) => item.id === lastReport.endMessageId)
      ? lastReport : undefined
    const retries = report?.failures.length ? retryCompactionTargets(visible, session) : []
    const pressure = Math.min(1, base.estimatedProjectedTokens / DISPLAY_CONTEXT_WINDOW_TOKENS)
    return {
      ...base,
      compactedRounds,
      pressure,
      report,
      retries,
    }
  }, [session])

  const level = stats ? getPressureLevel(stats.pressure) : 'green'
  const barLevelClass =
    level === 'red'
      ? styles.barRed
      : level === 'orange'
        ? styles.barOrange
        : level === 'yellow'
          ? styles.barYellow
          : styles.barGreen

  const runManualCompact = (purgeDisabled: boolean, retryOnly = false, approval?: string) => {
    if (!session) {
      return
    }
    if (!mayAutoCompact() && !approval) {
      const scope = compactionScope()
      if (scope) {setManualApproval({ id: session.id, scope, purgeDisabled, retryOnly })}
      return
    }
    void compactSession(session.id, 'manual', undefined, undefined, purgeDisabled, retryOnly, approval).then(
      (outcome) => {
        if (outcome.status === 'busy') {
          return
        }
        if (outcome.status === 'success') {
          showToast({ key: 'compactMemorySuccess' })
        } else if (outcome.status === 'empty') {
          showToast({ key: 'compactMemoryEmpty' })
        } else if (outcome.status === 'aborted') {
          if (outcome.succeeded > 0) {
            showToast({
              key: 'compactMemoryStoppedPartial',
              params: { succeeded: outcome.succeeded },
            })
          } else {
            showToast({ key: 'compactMemoryAborted' })
          }
        } else if (outcome.status === 'partial') {
          showToast({
            key: 'compactMemoryPartial',
            params: {
              succeeded: outcome.succeeded,
              total: outcome.total,
              reason: outcome.errorMessage || t('compactMemoryFailed'),
            },
            type: 'error',
          })
        } else {
          showToast({
            key: 'compactMemoryFailedDetail',
            params: { reason: outcome.errorMessage || t('compactMemoryFailed') },
            type: 'error',
          })
        }
      }
    )
  }

  const onToggleSpeaker = () => {
    if (reading) {
      stopReadAloud()
      setTtsMuted(true)
      return
    }
    const next = !ttsMuted
    setTtsMuted(next)
    showToast({ key: next ? 'ttsMuteToggleOn' : 'ttsMuteToggleOff' })
  }

  return (
    <Modal
      title="会话设置"
      closable
      className={styles.modal}
      mainClassName={styles.modalMain}
      onClose={onClose}
      footer={
        session && stats ? (
          <div className={styles.modalFooter}>
            <span className={styles.footerHint}>
              {compactProgress
                ? compactProgress.total > 1
                  ? t('compactMemoryProgress', {
                      done: compactProgress.done,
                      total: compactProgress.total,
                    })
                  : t('compactMemoryRunning')
                : stats.canManualCompact
                  ? t('contextStatusAutoHint')
                  : t('contextStatusUpToDate')}
            </span>
            {compacting ? (
              <button
                type="button"
                className={clsx(styles.btn, styles.btnGhostDanger)}
                onClick={() => stopCompaction(session.id)}
              >
                {t('compactMemoryStopButton')}
              </button>
            ) : (
              <button
                type="button"
                className={clsx(styles.btn, styles.btnPrimary)}
                disabled={streaming || importingHistory || !stats.canManualCompact}
                onClick={() => {
                  if (stats.disabledCompactions.length > 0) {
                    setConfirmOverwriteDisabledOpen(true)
                    return
                  }
                  runManualCompact(false)
                }}
              >
                {t('compactMemoryNowButton')}
              </button>
            )}
          </div>
        ) : undefined
      }
    >
      <div className={styles.quickRow}>
        <div className={styles.quickInfo}>
          <span className={styles.quickTitle}>语音朗读</span>
          <span className={styles.quickDesc}>
            {reading ? '正在朗读当前回复' : ttsMuted ? '已静音，不会自动播报' : '已开启，可朗读回复'}
          </span>
        </div>
        <button
          type="button"
          className={clsx(styles.btn, speakerActive && styles.btnPrimary)}
          onClick={onToggleSpeaker}
        >
          <span className={styles.btnIcon} aria-hidden="true">
            {speakerActive ? <IconSpeakerOutline20 /> : <IconSpeakerMutedOutline20 />}
          </span>
          <span>{reading ? '停止朗读' : ttsMuted ? '已静音' : '已开启'}</span>
        </button>
      </div>

      <div className={styles.divider} />

      {session && stats ? (
        <>
          <div className={styles.overview}>
            <div className={styles.tokenLine}>
              {t('contextStatusCurrentTokens', { tokens: formatTokens(stats.estimatedProjectedTokens) })}
            </div>
            <div className={styles.subMeta}>
              {stats.lastRequestInput === undefined
                ? t('contextStatusInputUnavailable')
                : t('contextStatusLastInput', { tokens: stats.lastRequestInput.toLocaleString() })}
            </div>
            <div className={styles.barTrack}>
              <div
                className={clsx(styles.barFill, barLevelClass)}
                style={{ width: `${Math.max(4, Math.round(stats.pressure * 100))}%` }}
              />
            </div>
            <div className={styles.subMeta}>
              {t('contextStatusBreakdown', {
                total: stats.totalRounds,
                compacted: stats.compactedRounds,
                tail: stats.uncompactedCount,
              })}
            </div>
            {stats.uncoveredEarlier > 0 ? (
              <div className={styles.subMeta}>
                {t('contextStatusGaps', { count: stats.uncoveredEarlier })}
              </div>
            ) : null}
            <div className={styles.subMeta}>{t('contextEstimateScope')}</div>
            {stats.report && !compacting ? (
              <div className={styles.subMeta}>
                {t('contextCompactionResult', {
                  succeeded: stats.report.succeeded, total: stats.report.total,
                  before: formatTokens(stats.report.before), after: formatTokens(stats.report.after),
                })}
              </div>
            ) : null}
            {stats.retries.length && !compacting ? (
              <div className={styles.settingRow}>
                <div className={styles.settingText}>
                  <div className={styles.settingDesc}>
                    {t('compactRetainedRounds', {
                      rounds: stats.retries.map((range) => `${range.startRoundNumber}–${range.endRoundNumber}`).join(', '),
                    })}
                  </div>
                </div>
                <button
                  type="button"
                  className={styles.btn}
                  disabled={streaming || importingHistory}
                  onClick={() => runManualCompact(false, true)}
                >
                  {t('compactRetryRetained')}
                </button>
              </div>
            ) : null}
          </div>

          <div className={styles.divider} />

          <div className={styles.settingRow}>
            <div className={styles.settingText}>
              <div className={styles.settingTitle}>{t('contextStatusAutoCompactLabel')}</div>
              <div className={styles.settingDesc}>{t('contextStatusAutoCompactDesc')}</div>
            </div>
            <button
              type="button"
              role="switch"
              aria-checked={autoCompact}
              aria-label={t('contextStatusAutoCompactLabel')}
              className={clsx(styles.switchTrack, autoCompact && styles.switchTrackOn)}
              onClick={() => {
                if (autoCompact) {
                  setSessionAutoCompact(session.id, false)
                  showToast({ key: 'contextStatusAutoCompactOffToast' })
                  return
                }
                setConfirmAutoCompactOnOpen(true)
              }}
            >
              <span className={styles.switchThumb} />
            </button>
          </div>

          <div className={styles.divider} />

          <div className={styles.quickRow}>
            <div className={styles.quickInfo}>
              <span className={styles.quickTitle}>{t('selectiveExportLabel')}</span>
              <span className={styles.quickDesc}>{t('selectiveExportDesc')}</span>
            </div>
            <button
              type="button"
              className={styles.btn}
              disabled={streaming || importingHistory || stats.totalRounds === 0}
              onClick={() => setSelectiveExportOpen(true)}
            >
              <span className={styles.btnIcon} aria-hidden="true">
                <IconDownloadOutline16 />
              </span>
              <span>{t('selectiveExportBtn')}</span>
            </button>
          </div>

          <div className={styles.divider} />

          <div className={styles.quickBlock}>
            <div className={styles.quickInfo}>
              <span className={styles.quickTitle}>{t('handoffLabel')}</span>
              <span className={styles.quickDesc}>
                {stats.activeCompactions.length > 0
                  ? t('handoffDescWithMemory', { count: stats.activeCompactions.length })
                  : t('handoffDescNoMemory')}
              </span>
            </div>
            <div className={styles.quickActions}>
              <button
                type="button"
                className={styles.btn}
                disabled={streaming || importingHistory || stats.totalRounds === 0}
                onClick={() => {
                  const visible = getVisibleMessages(session)
                  // 先预热规则原文锚定缓存，确保复制出的交接文本与请求投影同样包含全程生效的规则原文（FL-28）。
                  void warmSessionRuleDocs(session.id, visible, session.compactions).then(() => {
                    const text = buildSessionHandoffText(visible, session.compactions)
                    if (!text) {
                      return
                    }
                    void copyText(text).then((copied) => {
                      showToast({
                        key: copied ? 'handoffCopiedToast' : 'handoffCopyFailedToast',
                        ...(copied ? {} : { type: 'error' as const }),
                      })
                    })
                  })
                }}
              >
                {t('handoffCopyBtn')}
              </button>
              <button
                type="button"
                className={clsx(styles.btn, styles.btnPrimary)}
                disabled={streaming || importingHistory || stats.totalRounds === 0}
                onClick={() => {
                  void startHandoffSession(session.id).then((started) => {
                    if (started) {
                      onClose()
                      showToast({ key: 'handoffNewChatToast' })
                    }
                  })
                }}
              >
                {t('handoffNewChatBtn')}
              </button>
            </div>
          </div>

          <div className={styles.divider} />

          <div className={styles.sectionHeaderRow}>
            <div className={styles.sectionTitle}>
              {t('contextStatusMemoryListTitle', { count: stats.activeCompactions.length })}
            </div>
            {stats.activeCompactions.length > 0 ? (
              <button
                type="button"
                className={clsx(styles.btn, styles.btnGhostDanger)}
                disabled={streaming || importingHistory}
                onClick={() => setConfirmRestoreAllOpen(true)}
              >
                {t('compactMemoryRestoreAll')}
              </button>
            ) : null}
          </div>

          {stats.disabledCompactions.length > 0 ? (
            <div className={styles.undoBanner}>
              <span className={styles.undoBannerText}>
                {t('compactMemoryUndoRestoreHint', { count: stats.disabledCompactions.length })}
              </span>
              <button
                type="button"
                className={clsx(styles.btn, styles.btnPrimary)}
                disabled={streaming || importingHistory || compacting}
                onClick={() => {
                  const count = restoreDisabledCompactions(session.id)
                  if (count > 0) {
                    showToast({
                      key: 'compactMemoryUndoRestoreToast',
                      params: { count },
                    })
                  }
                }}
              >
                {t('compactMemoryUndoRestoreBtn', { count: stats.disabledCompactions.length })}
              </button>
            </div>
          ) : null}

          {stats.activeCompactions.length === 0 ? (
            <div className={styles.emptyState}>
              {autoCompact ? t('contextStatusMemoryEmpty') : t('contextStatusMemoryEmptyManual')}
            </div>
          ) : (
            <div className={styles.memoryList}>
              {stats.activeCompactions.map(({ span }) => (
                <MemoryListItem key={span.id} sessionId={session.id} span={span} />
              ))}
            </div>
          )}
        </>
      ) : (
        <div className={styles.emptyState}>
          开始对话后，这里将实时显示上下文水位、自动压缩与记忆管理。
        </div>
      )}
      {selectiveExportOpen && session ? (
        <SelectiveRoundsExportModal
          session={session}
          onClose={() => setSelectiveExportOpen(false)}
        />
      ) : null}
      {confirmRestoreAllOpen && session && stats ? (
        <Modal
          title={t('compactMemoryRestoreAllConfirmTitle')}
          closable
          className={styles.modal}
          onClose={() => setConfirmRestoreAllOpen(false)}
          footer={
            <div className={styles.exportFooterBtns}>
              <button
                type="button"
                className={styles.btn}
                onClick={() => setConfirmRestoreAllOpen(false)}
              >
                {t('compactMemoryCancel')}
              </button>
              <button
                type="button"
                className={clsx(styles.btn, styles.btnDanger)}
                onClick={() => {
                  const count = clearSessionCompactions(session.id)
                  setConfirmRestoreAllOpen(false)
                  if (count > 0) {
                    showToast({ key: 'compactMemoryRestoreAllToastUndoHint' })
                  }
                }}
              >
                {t('compactMemoryRestoreAllConfirmBtn')}
              </button>
            </div>
          }
        >
          <p className={styles.confirmBody}>
            {t('compactMemoryRestoreAllConfirmDesc', {
              spans: stats.activeCompactions.length,
              rounds: stats.compactedRounds,
            })}
          </p>
        </Modal>
      ) : null}
      {confirmOverwriteDisabledOpen && session && stats ? (
        <Modal
          title={t('compactOverwriteDisabledConfirmTitle')}
          closable
          className={styles.modal}
          onClose={() => setConfirmOverwriteDisabledOpen(false)}
          footer={
            <div className={styles.exportFooterBtns}>
              <button
                type="button"
                className={styles.btn}
                onClick={() => setConfirmOverwriteDisabledOpen(false)}
              >
                {t('compactMemoryCancel')}
              </button>
              <button
                type="button"
                className={clsx(styles.btn, styles.btnDanger)}
                onClick={() => {
                  setConfirmOverwriteDisabledOpen(false)
                  runManualCompact(true)
                }}
              >
                {t('compactOverwriteDisabledConfirmBtn')}
              </button>
            </div>
          }
        >
          <p className={styles.confirmBody}>
            {t('compactOverwriteDisabledConfirmDesc', {
              count: stats.disabledCompactions.length,
            })}
          </p>
        </Modal>
      ) : null}
      {manualApproval && session?.id === manualApproval.id ? (
        <Modal
          title={t('compactMemoryButton')}
          closable
          className={styles.modal}
          onClose={() => setManualApproval(null)}
          footer={
            <div className={styles.exportFooterBtns}>
              <button type="button" className={styles.btn} onClick={() => setManualApproval(null)}>
                {t('cancel')}
              </button>
              <button
                type="button"
                className={clsx(styles.btn, styles.btnPrimary)}
                onClick={() => {
                  setManualApproval(null)
                  if (manualApproval.scope === compactionScope()) {
                    runManualCompact(manualApproval.purgeDisabled, manualApproval.retryOnly, manualApproval.scope)
                  }
                }}
              >
                {t('platformCompactionAllowOnce')}
              </button>
            </div>
          }
        >
          <p className={styles.confirmBody}>{t('platformCompactionOnce')}</p>
        </Modal>
      ) : null}
      {confirmAutoCompactOnOpen && session ? (
        <Modal
          title={t('autoCompactCautionTitle')}
          closable
          className={styles.modal}
          onClose={() => setConfirmAutoCompactOnOpen(false)}
          footer={
            <div className={styles.exportFooterBtns}>
              <button
                type="button"
                className={styles.btn}
                onClick={() => setConfirmAutoCompactOnOpen(false)}
              >
                {t('compactMemoryCancel')}
              </button>
              <button
                type="button"
                className={clsx(styles.btn, styles.btnPrimary)}
                onClick={() => {
                  setConfirmAutoCompactOnOpen(false)
                  if (needsConsent) {setPlatformCompactionEnabled(true)}
                  setSessionAutoCompact(session.id, true)
                  showToast({ key: 'contextStatusAutoCompactOnToast' })
                }}
              >
                {t('autoCompactCautionConfirmBtn')}
              </button>
            </div>
          }
        >
          <p className={styles.confirmBody}>{t('autoCompactCautionDesc')}</p>
          {needsConsent && <p className={styles.confirmBody}>{t('platformCompactionNotice')}</p>}
        </Modal>
      ) : null}
    </Modal>
  )
}

/** 自选本对话中的任意轮次，导出为可读 Markdown 文本或可重新导入的 Nuwa ZIP 备份包 */
const SelectiveRoundsExportModal = ({
  session,
  onClose,
}: {
  session: Session
  onClose: () => void
}) => {
  const t = useTranslate()
  const rounds = useMemo(() => getContextRounds(getVisibleMessages(session)), [session])
  const [selected, setSelected] = useState<Set<number>>(
    () => new Set(rounds.map((_, idx) => idx))
  )
  const [format, setFormat] = useState<'md' | 'zip'>('md')
  const [busyMode, setBusyMode] = useState<ExportDestination | null>(null)

  const toggleRound = (index: number) => {
    setSelected((prev) => {
      const next = new Set(prev)
      if (next.has(index)) {
        next.delete(index)
      } else {
        next.add(index)
      }
      return next
    })
  }

  const runExport = async (mode: ExportDestination) => {
    if (selected.size === 0 || busyMode !== null) {
      return
    }
    setBusyMode(mode)
    try {
      const res = await exportAndSaveSelectedRounds(session.id, selected, format, mode)
      onClose()
      if (res.savedPath) {
        showToast({ key: 'historyExportSaved', params: { path: res.savedPath } })
      } else if (mode === 'save') {
        showToast({ key: 'selectiveExportDone' })
      }
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error)
      showToast({ key: 'historyExportFailed', params: { message }, type: 'error' })
    } finally {
      setBusyMode(null)
    }
  }

  return (
    <Modal
      title={t('selectiveExportTitle')}
      closable
      className={styles.modal}
      mainClassName={styles.modalMain}
      onClose={() => {
        if (busyMode === null) {
          onClose()
        }
      }}
      footer={
        <div className={styles.exportFooterBtns}>
          <button
            type="button"
            className={styles.btn}
            disabled={selected.size === 0 || busyMode !== null}
            onClick={() => void runExport('share')}
          >
            {busyMode === 'share' ? t('exporting') : t('selectiveExportShare')}
          </button>
          <button
            type="button"
            className={clsx(styles.btn, styles.btnPrimary)}
            disabled={selected.size === 0 || busyMode !== null}
            onClick={() => void runExport('save')}
          >
            {busyMode === 'save' ? t('exporting') : t('selectiveExportSave')}
          </button>
        </div>
      }
    >
      <div className={styles.formatTabs} role="tablist">
        <button
          type="button"
          role="tab"
          aria-selected={format === 'md'}
          className={clsx(styles.formatTab, format === 'md' && styles.formatTabActive)}
          onClick={() => setFormat('md')}
        >
          {t('selectiveExportFormatMd')}
        </button>
        <button
          type="button"
          role="tab"
          aria-selected={format === 'zip'}
          className={clsx(styles.formatTab, format === 'zip' && styles.formatTabActive)}
          onClick={() => setFormat('zip')}
        >
          {t('selectiveExportFormatZip')}
        </button>
      </div>

      <div className={styles.selectExportToolbar}>
        <span className={styles.sectionTitle}>
          {t('selectiveExportSelectedCount', {
            selected: selected.size,
            total: rounds.length,
          })}
        </span>
        <div className={styles.selectExportActions}>
          <button
            type="button"
            className={styles.btn}
            onClick={() => setSelected(new Set(rounds.map((_, idx) => idx)))}
          >
            {t('selectiveExportSelectAll')}
          </button>
          <button type="button" className={styles.btn} onClick={() => setSelected(new Set())}>
            {t('selectiveExportClearAll')}
          </button>
        </div>
      </div>

      {rounds.length === 0 ? (
        <div className={styles.emptyState}>{t('selectiveExportEmpty')}</div>
      ) : (
        <div className={styles.roundList}>
          {rounds.map(([user, reply], index) => {
            const checked = selected.has(index)
            const userPreview =
              user.content.trim() ||
              (user.files.length > 0 ? `[附件: ${user.files.map((f) => f.name).join('、')}]` : '…')
            const replyPreview = getReplyText(reply).trim().slice(0, 100)
            return (
              <button
                key={user.id}
                type="button"
                className={clsx(styles.roundItem, checked && styles.roundItemSelected)}
                onClick={() => toggleRound(index)}
              >
                <span
                  className={clsx(styles.roundCheck, checked && styles.roundCheckSelected)}
                  aria-hidden="true"
                >
                  {checked ? <IconCheckMark12 /> : null}
                </span>
                <span className={styles.roundContent}>
                  <span className={styles.roundMeta}>第 {index + 1} 轮</span>
                  <span className={styles.roundPreview}>{userPreview}</span>
                  {replyPreview ? (
                    <span className={styles.roundReplyPreview}>{replyPreview}</span>
                  ) : null}
                </span>
              </button>
            )
          })}
        </div>
      )}
    </Modal>
  )
}
