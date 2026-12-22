/**
 * @file AssistantMessage.tsx
 * @description AI 助手单条回复综合视图组件（模块职责：编排跨轮记忆召回徽标、深度思考与联网搜索工具时间线 `ReplyArea`、主回复 Markdown 正文、上下文自动压缩状态、错误与安全拒答提示、历史图片省略恢复入口、搜索网页汇总胶囊及底部版本分支/复制/朗读/计费/重试/续写操作栏）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`MessageList.tsx`（遍历可见消息流中的 `role === 'assistant'` 节点）。
 * - 下游依赖：`useReplyView`、`ReplyArea`、`Markdown`、`BranchSwitcher`、`CopyButton`、`ReadAloudButton`、`ReplyBillingButton`、`toggleSearchPanel`、`describeReply` 与 `useChatStore`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 安全拒答协议（`stopReason === 'refusal'`）：按协议丢弃已流式下发的思考链与半截正文，仅展示合规模板答复，并禁用重新生成与朗读入口。
 * - 外链预热优化：流式完成后在非低性能设备上调用 `prewarmExternalUrls` 预热前 4 条引用来源域名连接，降低用户点击角标时的首屏打开延迟。
 * - 最新一条回复（`isLast`）常显底部操作栏；长回复因长度截断且满足 `canContinueReply` 时额外提供「继续生成」按钮。
 */
import { useTranslate } from '../../i18n/index.js'
import clsx from 'clsx'
import { memo, useEffect } from 'react'
import { isLowPerfDevice } from '../../app/devicePerf.js'
import { IconRefreshOutline16, IconWarningOutline16 } from '../base/icons.js'
import { describeReply } from '../../services/chat/describe.js'
import { canContinueReply, isUsableReply } from '../../services/chat/reply.js'
import { continueReply, regenerateReply, restoreExcludedImages, useChatStore } from '../../services/chat/store.js'
import { prewarmExternalUrls } from '../../services/externalLink.js'
import { stopReadAloud } from '../../services/speech/readAloud.js'
import type { AssistantMessage as AssistantMessageType } from '../../services/chat/types.js'
import { openSettings } from '../settings/settingsDialogState.js'
import { IconButton } from '../base/IconButton.js'
import { Button } from '../base/Button.js'
import { Markdown } from '../markdown/Markdown.js'
import { SiteThumbnails } from '../search/SiteLogo.js'
import { toggleSearchPanel, useSearchPanel } from '../search/searchPanelState.js'
import { ReadAloudButton } from './ReadAloudButton.js'
import { ReplyBillingButton } from './ReplyBillingModal.js'
import { CopyButton } from './CopyButton.js'
import { SelectCopyButton } from './SelectCopyButton.js'
import { ReplyArea } from './ReplyArea.js'
import { useReplyView } from './useReplyView.js'
import {
  BranchSwitcher,
  type MessageVersions,
  type SelectMessageVersion,
} from './BranchSwitcher.js'
import styles from './AssistantMessage.module.css'

/** DeepSeek 开放平台余额充值跳转地址（余额不足错误提示条快捷入口） */
const TOP_UP_URL = 'https://platform.deepseek.com/top_up'

/** AI 助手消息卡片组件 */
export const AssistantMessage = memo(function AssistantMessage({
  sessionId,
  message,
  isLast,
  streaming,
  busy,
  versions,
  onSelectVersion,
  onDeleteBranch,
  onPruneOtherBranches,
}: {
  sessionId: string
  message: AssistantMessageType
  isLast: boolean
  streaming: boolean
  busy: boolean
  versions: MessageVersions
  onSelectVersion: SelectMessageVersion
  onDeleteBranch?: (messageId: string) => void
  onPruneOtherBranches?: (messageId: string) => void
}) {
  const t = useTranslate()
  const view = useReplyView(message, streaming)
  const summaryEntry = `${message.id}-summary`
  const isSummaryActive = useSearchPanel((state) => state.entry === summaryEntry)
  const notice = streaming ? null : describeReply(message)
  // 安全拒绝：已下发的思考与正文按协议丢弃，只显示模板答复。
  const refused = message.stopReason === 'refusal'
  const answer = refused ? null : view.answer
  const responseText = [answer?.text, notice?.presentation === 'response' ? notice.text : null]
    .filter(Boolean)
    .join('\n\n')
  const copyText = responseText || notice?.text
  const compactProgress = useChatStore((state) =>
    streaming ? state.compacting[sessionId] : undefined
  )
  const hasExcludedImages = useChatStore((state) =>
    Boolean(message.omittedHistoryFiles && state.sessionCache[sessionId]?.excludedHistoryImages?.length)
  )
  const compactingBeforeReply = Boolean(compactProgress) && !answer
  const waiting =
    streaming && !compactingBeforeReply && view.steps.length === 0 && !view.answer && !message.thinking

  useEffect(() => {
    if (streaming || isLowPerfDevice()) {
      return
    }
    const items = view.sources.length > 0 ? view.sources : view.searchResults
    if (items.length === 0) {
      return
    }
    prewarmExternalUrls(items.slice(0, 4).map((item) => item.url))
  }, [streaming, view.sources, view.searchResults])

  return (
    <div className={styles.message}>
      {message.recalledMemory && message.recalledMemory.roundNumbers.length > 0 ? (
        <div
          className={styles.recalledBadge}
          title={message.recalledMemory.spanTitles.join(' · ')}
        >
          {t('recalledMemoryBadge', {
            rounds: message.recalledMemory.roundNumbers.join('、'),
          })}
        </div>
      ) : null}
      {refused ? null : (
        <ReplyArea
          message={message}
          view={view}
          streaming={streaming}
          hasResponse={!!responseText}
        />
      )}
      {answer ? (
        <Markdown
          className="ds-assistant-message-main-content"
          content={answer.markdown}
          loading={streaming}
          cacheKey={message.id}
          disableLink={false}
          sources={view.sources}
        />
      ) : null}
      {compactingBeforeReply && compactProgress ? (
        <div className={styles.compactingStatus}>
          <span className={styles.compactingSpinner} aria-hidden />
          <span>
            {compactProgress.total > 1
              ? t('replyCompactingContextProgress', {
                  done: compactProgress.done,
                  total: compactProgress.total,
                })
              : t('replyCompactingContext')}
          </span>
        </div>
      ) : null}
      {waiting ? (
        <div className={styles.waiting}>
          {[0, 1, 2].map((index) => (
            <span key={index} className={styles.waitingDot} />
          ))}
        </div>
      ) : null}
      {notice?.presentation === 'response' ? (
        <Markdown
          className="ds-assistant-message-main-content"
          content={notice.text}
          loading={false}
          cacheKey={`${message.id}-template`}
          disableLink={false}
        />
      ) : notice ? (
        <div className={styles.notice}>
          <IconWarningOutline16 />
          <span>
            {notice.text}
            {notice.action === 'apiKey' ? (
              <>
                {' '}
                <button
                  type="button"
                  className={styles.noticeAction}
                  onClick={() => openSettings('account')}
                >
                  {t('changeApiKey')}
                </button>
              </>
            ) : null}
            {notice.action === 'topUp' ? (
              <>
                {' '}
                <a
                  className={styles.noticeAction}
                  href={TOP_UP_URL}
                  target="_blank"
                  rel="noreferrer"
                >
                  {t('topUp')}
                </a>
              </>
            ) : null}
          </span>
        </div>
      ) : null}
      {!streaming && !isUsableReply(message) ? (
        <div className={styles.notice}>{t('replyNotReplayed')}</div>
      ) : null}
      {!streaming && message.omittedHistoryFiles ? (
        <div className={styles.notice}>
          <span>
            {t('historyFilesOmitted', { count: message.omittedHistoryFiles })}
            {hasExcludedImages ? (
              <button
                type="button"
                className={styles.noticeAction}
                disabled={busy}
                onClick={() => restoreExcludedImages(sessionId)}
              >
                {t('restoreExcludedImages')}
              </button>
            ) : null}
          </span>
        </div>
      ) : null}
      {!streaming && !refused && view.searchResults.length > 0 ? (
        <div
          className={clsx(styles.summary, isSummaryActive && styles.summaryActive)}
          onClick={() => toggleSearchPanel(summaryEntry, view.searchResults)}
        >
          <SiteThumbnails sources={view.searchResults} />
          <span>
            {t(
              view.searchResults.length === 1 ? 'messageSearchSummary' : 'messageSearchSummaries',
              { count: view.searchResults.length }
            )}
          </span>
        </div>
      ) : null}
      {streaming ? null : (
        <div className={styles.bottom}>
          <BranchSwitcher
            versions={versions}
            disabled={busy}
            onSelect={onSelectVersion}
            onDeleteCurrent={onDeleteBranch}
            onPruneOthers={onPruneOtherBranches}
          />
          <div className={clsx(styles.actions, isLast && styles.alwaysShow)}>
            {copyText ? <CopyButton text={copyText} /> : null}
            {copyText ? <SelectCopyButton text={copyText} /> : null}
            {responseText && !refused ? (
              <ReadAloudButton messageId={message.id} text={responseText} />
            ) : null}
            <ReplyBillingButton message={message} />
            <IconButton
              icon={<IconRefreshOutline16 />}
              tooltip={t('regenerate')}
              tooltipPlacement="bottom"
              disabled={busy || refused}
              onClick={() => {
                stopReadAloud()
                regenerateReply(sessionId, message.id)
              }}
            />
          </div>
          {isLast && canContinueReply(message) ? (
            <Button
              variant="outlined"
              size="s"
              className={styles.continueButton}
              disabled={busy}
              onClick={() => {
                stopReadAloud()
                continueReply(sessionId, message.id)
              }}
            >
              {t('continueGenerating')}
            </Button>
          ) : null}
        </div>
      )}
    </div>
  )
})
