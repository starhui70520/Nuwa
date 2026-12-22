/**
 * @file MessageList.tsx
 * @description 会话消息流双向分批虚拟窗口与智能吸底滚动容器（模块职责：承载活动会话的可见分支消息序列、内联记忆压缩条与底部输入区插槽，管理流式自动贴底、向上/向下增量分页补偿、分支切换视口锚定及顶栏一键回顶/回底协调）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`SessionView.tsx`（传入当前 `session`、`streaming` 状态、底部 `ChatInput` 页脚及供顶栏消费的 `scrollToTopRef`）。
 * - 下游依赖：`getVisibleMessages` / `buildMessageVersions`（分支解析）、`resolveActiveCompactions`（记忆压缩区间匹配）、`UserMessage`、`AssistantMessage`、`CompactionCard` 与 `ScrollToBottomContext`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 性能分页窗口：常规设备按每批 40 条（低性能设备 20 条）做窗口裁剪；顶部 prepend 更早消息后在 `useLayoutEffect` 中按 `scrollHeight` 增量补偿 `scrollTop`，双击顶栏跳顶则直接切换为 `anchor: 'top'` 首屏窗口，杜绝超长对话一次性挂载上千 DOM 节点导致主线程冻结。
 * - 智能吸底（Sticky Scroll）：距底部小于 40px 时自动开启跟随，仅在用户主动上滑（`el.scrollTop < scrollTopRef.current`）时解除跟随；`ResizeObserver` 同时监听内容列与视口层以适配软键盘弹起与输入框增高。
 * - 跨断点滚动层切换：桌面端在 `.container` 滚动、移动端在 `.scroll` 内层滚动，断点切换时自动迁移 `scrollTop` 保持阅读位置。
 */
import clsx from 'clsx'
import { Fragment, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react'
import { isLowPerfDevice } from '../../app/devicePerf.js'
import { useIsMobile } from '../../app/viewport.js'
import { useTranslate } from '../../i18n/index.js'
import {
  buildMessageVersions,
  getVisibleMessages,
  type MessageVersions,
} from '../../services/chat/branches.js'
import { resolveActiveCompactions } from '../../services/chat/compaction.js'
import { getContextRounds } from '../../services/chat/reply.js'
import {
  deleteMessageBranch,
  pruneOtherMessageBranches,
  selectMessageVersion,
} from '../../services/chat/store.js'
import type { CompactionSpan, Message, Session } from '../../services/chat/types.js'
import { closeSearchPanel } from '../search/searchPanelState.js'
import { AssistantMessage } from './AssistantMessage.js'
import { CompactionCard } from './CompactionCard.js'
import { ScrollToBottomContext } from './scrollContext.js'
import { UserMessage } from './UserMessage.js'

/**
 * 会话共用可重试的附件上传失败入口，覆盖当前提问与历史消息中的附件。
 * 点击后按失败的回答重新补传附件并请求。
 */
const getUploadRetryId = (messages: Message[], streaming: boolean) => {
  const last = messages.at(-1)
  return !streaming &&
    last?.role === 'assistant' &&
    last.status === 'error' &&
    last.error?.kind === 'upload' &&
    last.error.retryable
    ? last.id
    : null
}
import styles from './MessageList.module.css'

/** 距底部小于该值时视为在底部，流式内容增长时跟随 */
const STICKY_THRESHOLD = 40
/** 超长对话分批渲染，低性能设备缩减首屏与增量窗口降低 DOM 挂载开销与内存占用 */
const getVisibleBatchCount = () => (isLowPerfDevice() ? 20 : 40)
/** 滚动距顶/距底小于该像素阈值时自动触发上一批/下一批历史消息增量加载 */
const LOAD_MORE_THRESHOLD = 260
/** 无多分支版本时的静态空版本对象（复用引用避免破坏子组件 `memo`） */
const EMPTY_VERSIONS: MessageVersions = { ids: [], index: -1 }

/** 会话消息流主列表组件 */
export const MessageList = ({
  session,
  streaming,
  footer,
  scrollToTopRef,
}: {
  session: Session
  streaming: boolean
  footer: React.ReactNode
  scrollToTopRef?: React.MutableRefObject<(() => void) | null>
}) => {
  const t = useTranslate()
  const isMobile = useIsMobile()
  const scrollRef = useRef<HTMLDivElement>(null)
  const contentRef = useRef<HTMLDivElement>(null)
  const stickyRef = useRef(true)
  const scrollTopRef = useRef(0)
  const restoreScrollRef = useRef<{ messageId: string; top: number } | null>(null)
  const prependAnchorRef = useRef<{ prevHeight: number; prevTop: number } | null>(null)
  const jumpTopPendingRef = useRef(false)
  const jumpBottomPendingRef = useRef(false)
  const [visibleWindow, setVisibleWindow] = useState<{
    sessionId: string
    anchor: 'bottom' | 'top'
    count: number
  }>(() => ({
    sessionId: session.id,
    anchor: 'bottom',
    count: getVisibleBatchCount(),
  }))
  const activeWindow =
    visibleWindow.sessionId === session.id
      ? visibleWindow
      : { sessionId: session.id, anchor: 'bottom' as const, count: getVisibleBatchCount() }

  const messages = useMemo(() => getVisibleMessages(session), [session])
  const startIndex =
    activeWindow.anchor === 'top' ? 0 : Math.max(0, messages.length - activeWindow.count)
  const endIndex =
    activeWindow.anchor === 'top'
      ? Math.min(messages.length, activeWindow.count)
      : messages.length
  const hiddenAboveCount = startIndex
  const hiddenBelowCount = Math.max(0, messages.length - endIndex)
  const hiddenAboveCountRef = useRef(hiddenAboveCount)
  hiddenAboveCountRef.current = hiddenAboveCount
  const hiddenBelowCountRef = useRef(hiddenBelowCount)
  hiddenBelowCountRef.current = hiddenBelowCount
  const visibleMessages = useMemo(
    () =>
      startIndex > 0 || endIndex < messages.length
        ? messages.slice(startIndex, endIndex)
        : messages,
    [messages, startIndex, endIndex]
  )
  const [previousVersions, setPreviousVersions] = useState(() =>
    buildMessageVersions(session, new Map())
  )
  const versions = useMemo(
    () => buildMessageVersions(session, previousVersions),
    [session, previousVersions]
  )
  if (versions !== previousVersions) {
    setPreviousVersions(versions)
  }
  const lastMessageId = messages.at(-1)?.id

  const loadOlderMessages = useCallback(() => {
    if (hiddenAboveCountRef.current <= 0) {
      return
    }
    const el = scrollRef.current
    if (el) {
      prependAnchorRef.current = { prevHeight: el.scrollHeight, prevTop: el.scrollTop }
    }
    stickyRef.current = false
    const batch = getVisibleBatchCount()
    setVisibleWindow((prev) => ({
      sessionId: session.id,
      anchor: 'bottom',
      count:
        (prev.sessionId === session.id && prev.anchor === 'bottom' ? prev.count : batch) + batch,
    }))
  }, [session.id])

  const loadNewerMessages = useCallback(() => {
    if (hiddenBelowCountRef.current <= 0) {
      return
    }
    stickyRef.current = false
    const batch = getVisibleBatchCount()
    setVisibleWindow((prev) => ({
      sessionId: session.id,
      anchor: 'top',
      count: (prev.sessionId === session.id && prev.anchor === 'top' ? prev.count : batch) + batch,
    }))
  }, [session.id])

  const loadOlderMessagesRef = useRef(loadOlderMessages)
  loadOlderMessagesRef.current = loadOlderMessages
  const loadNewerMessagesRef = useRef(loadNewerMessages)
  loadNewerMessagesRef.current = loadNewerMessages

  const jumpToLatest = useCallback(() => {
    prependAnchorRef.current = null
    jumpTopPendingRef.current = false
    jumpBottomPendingRef.current = true
    stickyRef.current = true
    setVisibleWindow({
      sessionId: session.id,
      anchor: 'bottom',
      count: getVisibleBatchCount(),
    })
    const el = scrollRef.current
    if (el && hiddenBelowCountRef.current === 0) {
      jumpBottomPendingRef.current = false
      el.scrollTop = el.scrollHeight
      scrollTopRef.current = el.scrollTop
    }
  }, [session.id])

  // 顶部增量加载更早消息后精确补偿 scrollTop；双击跳顶 / 一键回底在窗口切换完成后落位。
  useLayoutEffect(() => {
    const el = scrollRef.current
    if (!el) {
      return
    }
    if (jumpTopPendingRef.current) {
      jumpTopPendingRef.current = false
      prependAnchorRef.current = null
      el.scrollTop = 0
      scrollTopRef.current = 0
      return
    }
    if (jumpBottomPendingRef.current) {
      jumpBottomPendingRef.current = false
      prependAnchorRef.current = null
      el.scrollTop = el.scrollHeight
      scrollTopRef.current = el.scrollTop
      return
    }
    const anchor = prependAnchorRef.current
    if (!anchor) {
      return
    }
    prependAnchorRef.current = null
    const delta = el.scrollHeight - anchor.prevHeight
    el.scrollTop = anchor.prevTop + Math.max(0, delta)
    scrollTopRef.current = el.scrollTop
  }, [visibleMessages.length, activeWindow.anchor, startIndex, endIndex])

  const scrollToBottom = useCallback(() => {
    const el = scrollRef.current
    if (el && stickyRef.current && hiddenBelowCountRef.current === 0) {
      el.scrollTop = el.scrollHeight
      scrollTopRef.current = el.scrollTop
    }
  }, [])

  const scrollToTop = useCallback(() => {
    const el = scrollRef.current
    if (!el) {
      return
    }
    stickyRef.current = false
    prependAnchorRef.current = null
    if (hiddenAboveCountRef.current > 0) {
      // 超长会话直接切换窗口到第 1 条消息，毫秒级直达真正顶部且不一次性挂载全部 DOM。
      jumpTopPendingRef.current = true
      setVisibleWindow({
        sessionId: session.id,
        anchor: 'top',
        count: getVisibleBatchCount(),
      })
      return
    }
    scrollTopRef.current = 0
    if (typeof el.scrollTo === 'function') {
      el.scrollTo({ top: 0, behavior: 'smooth' })
    } else {
      el.scrollTop = 0
    }
  }, [session.id])

  useEffect(() => {
    if (!scrollToTopRef) {
      return
    }
    scrollToTopRef.current = scrollToTop
    return () => {
      scrollToTopRef.current = null
    }
  }, [scrollToTopRef, scrollToTop])

  // 内容、键盘和输入框高度变化时，继续遵循当前跟随状态。
  useLayoutEffect(() => {
    const content = contentRef.current
    const scroll = scrollRef.current
    if (!content || !scroll) {
      return
    }
    const observer = new ResizeObserver(scrollToBottom)
    observer.observe(content)
    observer.observe(scroll)
    return () => observer.disconnect()
  }, [isMobile, scrollToBottom])

  // 切换版本后将选择器留在原位置，避免回答长短变化导致操作区跳出视口。
  useLayoutEffect(() => {
    const anchor = restoreScrollRef.current
    const scroll = scrollRef.current
    if (anchor && scroll) {
      const switcher = scroll.querySelector<HTMLElement>(
        `[data-message-version="${CSS.escape(anchor.messageId)}"]`
      )
      if (switcher) {
        scroll.scrollTop += switcher.getBoundingClientRect().top - anchor.top
      }
      restoreScrollRef.current = null
      return
    }
    stickyRef.current = true
    setVisibleWindow((prev) =>
      prev.sessionId === session.id && prev.anchor === 'bottom'
        ? prev
        : { sessionId: session.id, anchor: 'bottom', count: getVisibleBatchCount() }
    )
    scrollToBottom()
  }, [session.id, lastMessageId, scrollToBottom])

  useEffect(closeSearchPanel, [session.id, lastMessageId])

  const selectVersion = useCallback(
    (messageId: string, anchorTop: number) => {
      if (streaming) {
        return
      }
      restoreScrollRef.current = { messageId, top: anchorTop }
      stickyRef.current = false
      closeSearchPanel()
      selectMessageVersion(session.id, messageId)
    },
    [session.id, streaming]
  )

  const handleDeleteBranch = useCallback(
    (messageId: string) => {
      if (streaming) {
        return
      }
      closeSearchPanel()
      deleteMessageBranch(session.id, messageId)
    },
    [session.id, streaming]
  )

  const handlePruneOtherBranches = useCallback(
    (messageId: string) => {
      if (streaming) {
        return
      }
      closeSearchPanel()
      pruneOtherMessageBranches(session.id, messageId)
    },
    [session.id, streaming]
  )

  // 跨移动端断点时切换滚动层，并保持输入框及当前阅读位置；用 ref 读取窗口计数，避免分页加载时反复拆绑 scroll 监听。
  useLayoutEffect(() => {
    const el = scrollRef.current
    if (!el) {
      return
    }
    if (stickyRef.current) {
      scrollToBottom()
    } else {
      el.scrollTop = scrollTopRef.current
    }
    const onScroll = () => {
      const distanceToBottom = el.scrollHeight - el.scrollTop - el.clientHeight
      const nearBottom = distanceToBottom < STICKY_THRESHOLD
      // 仅在用户向上滚动时停止跟随底部，布局或内容增高时保持跟随状态。
      if (nearBottom && hiddenBelowCountRef.current === 0) {
        stickyRef.current = true
      } else if (el.scrollTop < scrollTopRef.current) {
        stickyRef.current = false
      }
      if (
        !stickyRef.current &&
        hiddenAboveCountRef.current > 0 &&
        el.scrollTop < LOAD_MORE_THRESHOLD &&
        el.scrollTop < scrollTopRef.current
      ) {
        loadOlderMessagesRef.current()
      } else if (
        hiddenBelowCountRef.current > 0 &&
        distanceToBottom < LOAD_MORE_THRESHOLD &&
        el.scrollTop > scrollTopRef.current
      ) {
        loadNewerMessagesRef.current()
      }
      scrollTopRef.current = el.scrollTop
    }
    el.addEventListener('scroll', onScroll, { passive: true })
    return () => el.removeEventListener('scroll', onScroll)
  }, [isMobile, scrollToBottom])

  const lastIndex = messages.length - 1
  const uploadRetryId = getUploadRetryId(messages, streaming)
  const compactionByEndId = useMemo(() => {
    if (!session.compactions?.length) {
      return null
    }
    const active = resolveActiveCompactions(getContextRounds(messages), session.compactions)
    if (active.length === 0) {
      return null
    }
    const map = new Map<string, CompactionSpan>()
    for (const item of active) {
      map.set(item.span.endMessageId, item.span)
    }
    return map
  }, [messages, session.compactions])
  return (
    <ScrollToBottomContext.Provider value={scrollToBottom}>
      <div ref={isMobile ? undefined : scrollRef} className={styles.container}>
        <div ref={isMobile ? scrollRef : undefined} className={styles.scroll}>
          <div ref={contentRef} className={styles.column}>
            {hiddenAboveCount > 0 ? (
              <div className={styles.loadMoreWrap}>
                <button
                  type="button"
                  className={styles.loadMoreButton}
                  onClick={loadOlderMessages}
                >
                  {t('messageLoadOlder', { count: hiddenAboveCount })}
                </button>
              </div>
            ) : null}
            {visibleMessages.map((message, offset) => {
              const index = startIndex + offset
              if (message.role === 'user') {
                return (
                  <UserMessage
                    key={message.id}
                    sessionId={session.id}
                    message={message}
                    retryUploadId={uploadRetryId}
                    isFirst={index === 0}
                    isLast={index === lastIndex || index === lastIndex - 1}
                    busy={streaming}
                    versions={versions.get(message.id) ?? EMPTY_VERSIONS}
                    onSelectVersion={selectVersion}
                    onDeleteBranch={handleDeleteBranch}
                    onPruneOtherBranches={handlePruneOtherBranches}
                  />
                )
              }
              const compaction = compactionByEndId?.get(message.id)
              return (
                <Fragment key={message.id}>
                  <AssistantMessage
                    sessionId={session.id}
                    message={message}
                    isLast={index === lastIndex}
                    streaming={streaming && index === lastIndex}
                    busy={streaming}
                    versions={versions.get(message.id) ?? EMPTY_VERSIONS}
                    onSelectVersion={selectVersion}
                    onDeleteBranch={handleDeleteBranch}
                    onPruneOtherBranches={handlePruneOtherBranches}
                  />
                  {compaction ? <CompactionCard sessionId={session.id} span={compaction} /> : null}
                </Fragment>
              )
            })}
            {hiddenBelowCount > 0 ? (
              <div className={styles.loadMoreWrap}>
                <button
                  type="button"
                  className={styles.loadMoreButton}
                  onClick={loadNewerMessages}
                >
                  {t('messageLoadNewer', { count: hiddenBelowCount })}
                </button>
                <button
                  type="button"
                  className={clsx(styles.loadMoreButton, styles.loadMorePrimary)}
                  onClick={jumpToLatest}
                >
                  {t('messageJumpToLatest')}
                </button>
              </div>
            ) : null}
          </div>
        </div>
        {footer}
      </div>
    </ScrollToBottomContext.Provider>
  )
}
