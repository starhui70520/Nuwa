/**
 * @file MobileHeader.tsx
 * @description 移动端极简对称顶部导航栏组件（模块职责：左置侧边栏抽屉呼出按钮，中置带上下文四色压力状态点的会话标题/设置胶囊，右置一键新建对话按钮）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`Welcome.tsx`（无活动会话首页）与 `SessionView.tsx`（活动会话页，传入标题与双击回顶回调）。
 * - 下游依赖：`openMobileSider`（`mobileSiderState.ts`）、`newChat` / `useChatStore`、`getSessionPressureLevel` / `SessionSettingsModal`（`ContextStatus.tsx`）与 `icons`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 单双击手势消歧：当存在 `onTitleDoubleTap`（活动会话页）时，中心胶囊采用 260ms 时间窗区分单击（打开 `SessionSettingsModal`）与双击（触发 `MessageList` 快速回到首条消息）；组件卸载时清理挂起定时器防内存泄漏。
 * - 压缩脉动反馈：后台正在执行上下文压缩（`compacting === true`）时，标题左侧压力圆点附加呼吸闪烁类名 `statusDotPulsing`。
 */
import clsx from 'clsx'
import { useEffect, useMemo, useRef, useState } from 'react'
import { useTranslate } from '../../i18n/index.js'
import { newChat, useChatStore } from '../../services/chat/store.js'
import type { Session } from '../../services/chat/types.js'
import { IconNativeMenu20, IconNewChatBubble20 } from '../base/icons.js'
import { openMobileSider } from '../sider/mobileSiderState.js'
import { getSessionPressureLevel, SessionSettingsModal } from './ContextStatus.js'
import styles from './MobileHeader.module.css'

/** 区分中心标题胶囊单击（打开设置）与双击（滚回顶部）的判定时间窗口（毫秒） */
const DOUBLE_TAP_WINDOW_MS = 260

/**
 * 移动端极简对称顶栏：
 * 左：侧边栏圆形按钮 | 中：纯净状态点标题/会话设置胶囊（单击进会话设置，双击回顶部） | 右：新建对话圆形按钮
 */
export const MobileHeader = ({
  session,
  streaming = false,
  title,
  onTitleDoubleTap,
}: {
  session?: Session
  streaming?: boolean
  title?: string
  onTitleDoubleTap?: () => void
}) => {
  const t = useTranslate()
  const [settingsOpen, setSettingsOpen] = useState(false)
  const singleTapTimerRef = useRef<number | null>(null)
  const compacting = useChatStore((state) => (session ? Boolean(state.compacting[session.id]) : false))

  useEffect(
    () => () => {
      if (singleTapTimerRef.current !== null) {
        window.clearTimeout(singleTapTimerRef.current)
      }
    },
    []
  )

  const pressureLevel = useMemo(
    () => (session ? getSessionPressureLevel(session) : null),
    [session]
  )

  const dotColorClass =
    pressureLevel === 'red'
      ? styles.dotRed
      : pressureLevel === 'orange'
        ? styles.dotOrange
        : pressureLevel === 'yellow'
          ? styles.dotYellow
          : pressureLevel === 'green'
            ? styles.dotGreen
            : undefined

  const pillLabel = title !== undefined ? title : '会话设置'

  const handlePillClick = () => {
    if (!onTitleDoubleTap) {
      setSettingsOpen(true)
      return
    }
    if (singleTapTimerRef.current !== null) {
      window.clearTimeout(singleTapTimerRef.current)
      singleTapTimerRef.current = null
      onTitleDoubleTap()
      return
    }
    singleTapTimerRef.current = window.setTimeout(() => {
      singleTapTimerRef.current = null
      setSettingsOpen(true)
    }, DOUBLE_TAP_WINDOW_MS)
  }

  return (
    <>
      <div className={styles.header}>
        <button
          type="button"
          className={styles.circleButton}
          aria-label={t('expandSiderbarButton')}
          onClick={openMobileSider}
        >
          <IconNativeMenu20 />
        </button>

        <div className={styles.centerSlot}>
          <button
            type="button"
            className={styles.titlePill}
            aria-label={pillLabel}
            onClick={handlePillClick}
          >
            {dotColorClass ? (
              <span
                className={clsx(
                  styles.statusDot,
                  dotColorClass,
                  compacting && styles.statusDotPulsing
                )}
                aria-hidden="true"
              />
            ) : null}
            <span className={styles.titleText}>{pillLabel}</span>
          </button>
        </div>

        <button
          type="button"
          className={styles.circleButton}
          aria-label={t('newChat')}
          onClick={() => {
            newChat()
          }}
        >
          <IconNewChatBubble20 />
        </button>
      </div>

      {settingsOpen ? (
        <SessionSettingsModal
          session={session}
          streaming={streaming}
          onClose={() => setSettingsOpen(false)}
        />
      ) : null}
    </>
  )
}
