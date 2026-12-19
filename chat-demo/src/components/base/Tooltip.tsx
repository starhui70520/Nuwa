/**
 * @file Tooltip.tsx
 * @description 桌面端轻量悬停文字提示组件（模块职责：在鼠标悬停延迟后于目标上方或下方渲染 Portal 气泡提示，并在离开或页面滚动时即时收起）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`IconButton`、`ChatInput`、`ContextStatus`、`BranchSwitcher` 等需要补充说明的交互控件。
 * - 下游依赖：`useAnchoredPosition` / `useDelayedOpen`（`anchored.ts`）、`useIsMobile` 视口断点钩子与 `Tooltip.module.css`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 移动端（`isMobile === true`）或 `content` 为空时完全抑制气泡渲染，避免触屏点击残留悬停浮层。
 * - 触发器外层 `<span className={styles.trigger}>` 使用 `display: contents` 以免破坏 Flex/Grid 布局，因此向 `useAnchoredPosition` 传入 `measureFirstChild: true` 测量真实子元素矩形；首帧未测得位置前以 `visibility: 'hidden'` 挂载供同步测量。
 */
import { useEffect, type ReactNode } from 'react'
import { createPortal } from 'react-dom'
import { useIsMobile } from '../../app/viewport.js'
import { useAnchoredPosition, useDelayedOpen } from './anchored.js'
import styles from './Tooltip.module.css'

/** 气泡提示相对触发元素的优先弹出方位 */
export type TooltipPlacement = 'top' | 'bottom'

/** 鼠标移入后触发气泡显示的防抖延迟（毫秒） */
const ENTER_DELAY = 100

/**
 * 悬停 100ms 后出现，离开立即消失，移动端不显示。
 * 触发元素外包一层 display: contents，不影响布局。
 */
export const Tooltip = ({
  content,
  placement = 'top',
  children,
}: {
  content: ReactNode
  placement?: TooltipPlacement
  children: ReactNode
}) => {
  const isMobile = useIsMobile()
  const { open, setOpen, schedule, cancel } = useDelayedOpen()
  const { anchorRef, floatingRef, position } = useAnchoredPosition<HTMLSpanElement, HTMLDivElement>(
    open,
    { side: placement, align: 'center', measureFirstChild: true, measureKey: content }
  )

  useEffect(() => () => cancel(), [cancel])

  // 滚动时收起提示。
  useEffect(() => {
    if (!open) {
      return
    }
    const onScroll = () => setOpen(false)
    window.addEventListener('scroll', onScroll, true)
    return () => window.removeEventListener('scroll', onScroll, true)
  }, [open, setOpen])

  const visible = open && !isMobile && Boolean(content)

  return (
    <>
      <span
        ref={anchorRef}
        className={styles.trigger}
        onMouseEnter={() => schedule(true, ENTER_DELAY)}
        onMouseLeave={() => schedule(false, 0)}
      >
        {children}
      </span>
      {visible
        ? createPortal(
            <div
              ref={floatingRef}
              role="tooltip"
              className={styles.tooltip}
              style={position ?? { top: 0, left: 0, visibility: 'hidden' }}
            >
              {content}
            </div>,
            document.body
          )
        : null}
    </>
  )
}
