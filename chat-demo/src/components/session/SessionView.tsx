/**
 * @file SessionView.tsx
 * @description 活动对话会话主工作区视图（模块职责：组合桌面端标题栏或移动端 `MobileHeader`、上下文水位环 `ContextStatus`、消息流容器 `MessageList` 及吸底输入框 `ChatInput`）。
 *
 * 调用链与组件层级：
 * - 上游调用方：应用主工作区（当 `activeId !== null` 且命中有效 `Session` 时挂载）。
 * - 下游依赖：`MobileHeader`、`ContextStatus`、`MessageList`、`ChatInput`、`useIsMobile` 与 `useTranslate`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 跨端双击回顶：桌面端顶栏标题通过 400ms 点击时间差模拟双击（兼容触控笔记本与 WebView `touch-action`），通过 `scrollToTopRef` 命令式调用 `MessageList` 的首屏窗口跳转。
 * - 侧边栏折叠避让：当桌面端左侧边栏收起（`siderCollapsed === true`）时，为顶栏标题附加左内边距修饰类 `withCollapsedSider`，避开左上角悬浮的 `CollapsedSider` 按钮组。
 */
import clsx from 'clsx'
import { useCallback, useRef } from 'react'
import { useIsMobile } from '../../app/viewport.js'
import { useTranslate } from '../../i18n/index.js'
import type { Session } from '../../services/chat/types.js'
import { ChatInput } from '../chatInput/ChatInput.js'
import { MessageList } from '../messages/MessageList.js'
import { ContextStatus } from './ContextStatus.js'
import { MobileHeader } from './MobileHeader.js'
import styles from './SessionView.module.css'

/** 桌面端标题栏连续两次点击判定为「双击回到顶部」的最大时间间隔（毫秒） */
const DOUBLE_TAP_MS = 400

/** 会话页：标题栏（移动端为顶栏）+ 消息列表，输入框吸底 */
export const SessionView = ({
  session,
  streaming,
  siderCollapsed,
}: {
  session: Session
  streaming: boolean
  siderCollapsed: boolean
}) => {
  const t = useTranslate()
  const isMobile = useIsMobile()
  const title = session.title || t('untitledChat')
  const scrollToTopRef = useRef<(() => void) | null>(null)
  const lastTitleTapRef = useRef(0)

  // 使用点击时间差统一兼容桌面端双击与移动端 WebView 双击（避免 touch-action 吞掉 dblclick）。
  const onTitleTap = useCallback(() => {
    const now = Date.now()
    if (now - lastTitleTapRef.current <= DOUBLE_TAP_MS) {
      lastTitleTapRef.current = 0
      scrollToTopRef.current?.()
      return
    }
    lastTitleTapRef.current = now
  }, [])

  const onMobileTitleDoubleTap = useCallback(() => {
    scrollToTopRef.current?.()
  }, [])

  const contextStatusNode = <ContextStatus session={session} streaming={streaming} />

  return (
    <div className={styles.view}>
      {isMobile ? (
        <MobileHeader
          session={session}
          streaming={streaming}
          title={title}
          onTitleDoubleTap={onMobileTitleDoubleTap}
        />
      ) : (
        <div className={styles.header}>
          <div
            className={clsx(styles.title, siderCollapsed && styles.withCollapsedSider)}
            onClick={onTitleTap}
          >
            {title}
          </div>
          <div style={{ marginLeft: 'auto' }}>{contextStatusNode}</div>
        </div>
      )}
      <MessageList
        key={session.id}
        session={session}
        streaming={streaming}
        scrollToTopRef={scrollToTopRef}
        footer={
          <div className={styles.inputContainer}>
            <ChatInput sessionId={session.id} />
          </div>
        }
      />
    </div>
  )
}
