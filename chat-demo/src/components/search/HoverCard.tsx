/**
 * @file HoverCard.tsx
 * @description 可跨缝移入的悬停预览浮层组件（模块职责：在触发器悬停 300ms 后弹出锚定 Portal 卡片，并在离开触发器后保留 100ms 缓冲窗口允许鼠标平滑移入卡片内部点击链接）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`CitationLink.tsx`（包裹引用数字角标并在浮层内展示 `SourceCard`）。
 * - 下游依赖：`useAnchoredPosition` / `useDelayedOpen` / `useDismiss`（`base/anchored.ts`）、`useIsMobile` 与 `createPortal`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 进出防抖：移入触发器延迟 300ms 打开避免鼠标扫过正文误闪；移出触发器延迟 100ms 关闭，一旦指针在 100ms 内进入浮层则调用 `cancel()` 保持常亮，直至离开浮层。
 * - 触屏防粘滞：移动端视口、粗指针设备（`pointer: coarse`）或刚发生触摸交互时禁用悬停弹出，且已打开卡片在外部点击、页面滚动或按下 `Escape` 时立即收起。
 * - 首次打开未完成同步定位测量前以 `visibility: 'hidden'` 挂载，测量完毕后居中（视口空间不足时自动翻转上下侧）显现。
 */
import {
  useCallback,
  useEffect,
  useRef,
  type HTMLAttributes,
  type MutableRefObject,
  type ReactNode,
} from 'react'
import { createPortal } from 'react-dom'
import { useIsMobile } from '../../app/viewport.js'
import { useAnchoredPosition, useDelayedOpen, useDismiss } from '../base/anchored.js'
import styles from './HoverCard.module.css'

/** 鼠标移入触发元素到浮层弹出的防抖延迟（毫秒） */
const ENTER_DELAY = 300
/** 鼠标离开触发元素或浮层后的延迟关闭缓冲窗口（毫秒，用于跨越触发器与浮层间隙） */
const LEAVE_DELAY = 100
/** 浮层与触发元素之间的垂直间距（像素） */
const GAP = 6

/** 检测当前主输入设备是否为触屏等粗指针 */
const isCoarsePointer = () =>
  typeof window !== 'undefined' &&
  typeof window.matchMedia === 'function' &&
  window.matchMedia('(pointer: coarse)').matches

/** 悬停卡片触发器 Render Prop 函数类型（注入定位 Ref 与鼠标进出事件属性） */
export type HoverCardTrigger = (props: {
  domRef: MutableRefObject<HTMLSpanElement | null>
  domProps: Omit<HTMLAttributes<HTMLSpanElement>, 'children' | 'className' | 'style'> | undefined
}) => ReactNode

/** 悬停 300ms 后在触发元素下方显示卡片（放不下则上方），鼠标可移入卡片 */
export const HoverCard = ({
  renderTrigger,
  children,
}: {
  renderTrigger: HoverCardTrigger
  children: ReactNode
}) => {
  const isMobile = useIsMobile()
  const { open, setOpen, schedule, cancel } = useDelayedOpen()
  const lastTouchRef = useRef(0)
  const { anchorRef, floatingRef, position } = useAnchoredPosition<HTMLSpanElement, HTMLDivElement>(
    open,
    { align: 'center', offset: GAP }
  )

  const closeNow = useCallback(() => {
    cancel()
    setOpen(false)
  }, [cancel, setOpen])

  useDismiss(open, [anchorRef, floatingRef], closeNow)

  useEffect(() => () => cancel(), [cancel])

  useEffect(() => {
    if (!open) {
      return
    }
    const onScroll = (event: Event) => {
      if (!floatingRef.current?.contains(event.target as Node)) {
        closeNow()
      }
    }
    window.addEventListener('scroll', onScroll, { capture: true, passive: true })
    return () => window.removeEventListener('scroll', onScroll, { capture: true })
  }, [open, floatingRef, closeNow])

  return (
    <>
      {renderTrigger({
        domRef: anchorRef,
        domProps: {
          onTouchStart: () => {
            lastTouchRef.current = Date.now()
            closeNow()
          },
          onMouseEnter: () => {
            if (isMobile || isCoarsePointer() || Date.now() - lastTouchRef.current < 800) {
              return
            }
            schedule(true, ENTER_DELAY)
          },
          onMouseLeave: () => schedule(false, LEAVE_DELAY),
        },
      })}
      {open && !isMobile
        ? createPortal(
            <div
              ref={floatingRef}
              className={styles.card}
              style={position ?? { top: 0, left: 0, visibility: 'hidden' }}
              onMouseEnter={cancel}
              onMouseLeave={() => schedule(false, LEAVE_DELAY)}
            >
              {children}
            </div>,
            document.body
          )
        : null}
    </>
  )
}
