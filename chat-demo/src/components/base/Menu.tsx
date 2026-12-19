/**
 * @file Menu.tsx
 * @description 锚定弹出式上下文操作菜单组件（模块职责：支持受控与非受控两种开关模式，基于 Render Props 绑定触发器并在 `document.body` Portal 中渲染菜单项列表）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`SessionItem`（会话项置顶/重命名/导出/删除更多菜单）等上下文菜单入口。
 * - 下游依赖：`useAnchoredPosition` / `useDismiss`（`anchored.ts`）定位与外部点击/Esc 关闭钩子。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 水平方向采用 `align: 'start'` 并附加 `-5px` 偏移，使菜单项图标/文字视觉中心与紧凑型触发按钮对齐。
 * - 浮层容器标注 `role="menu"`，选项标注 `role="menuitem"`，点击任一选项后先收起菜单再执行 `option.onSelect()`。
 */
import clsx from 'clsx'
import { useState, type ReactNode } from 'react'
import { createPortal } from 'react-dom'
import { useAnchoredPosition, useDismiss } from './anchored.js'
import styles from './Menu.module.css'

/** 下拉操作菜单单项数据结构 */
export type MenuOption = {
  key: string
  label: string
  icon: ReactNode
  danger?: boolean
  onSelect: () => void
}

/** 点击或受控触发，向下展开；点外部或 Esc 关闭 */
export const Menu = ({
  options,
  open: controlledOpen,
  onOpenChange,
  children,
}: {
  options: MenuOption[]
  open?: boolean
  onOpenChange?: (open: boolean) => void
  children: (props: { open: boolean; toggle: () => void }) => ReactNode
}) => {
  const [uncontrolledOpen, setUncontrolledOpen] = useState(false)
  const isControlled = controlledOpen !== undefined
  const open = isControlled ? controlledOpen : uncontrolledOpen
  const setOpen = (next: boolean) => {
    if (!isControlled) {
      setUncontrolledOpen(next)
    }
    onOpenChange?.(next)
  }
  const close = () => setOpen(false)
  // 左侧对齐并再左移 5px，让菜单文字与触发元素图标对齐；Esc 仅关闭当前菜单，不穿透关闭外层弹窗
  const { anchorRef, floatingRef, position } = useAnchoredPosition<HTMLSpanElement, HTMLDivElement>(
    open,
    { align: 'start', alignOffset: -5, offset: 4 }
  )
  useDismiss(open, [anchorRef, floatingRef], close, { captureEscape: true })

  return (
    <>
      <span ref={anchorRef} className={styles.anchor}>
        {children({ open, toggle: () => setOpen(!open) })}
      </span>
      {open
        ? createPortal(
            <div
              ref={floatingRef}
              className={styles.menu}
              style={position ?? undefined}
              role="menu"
            >
              {options.map((option) => (
                <div
                  key={option.key}
                  role="menuitem"
                  className={clsx(styles.option, option.danger && styles.danger)}
                  onClick={() => {
                    setOpen(false)
                    option.onSelect()
                  }}
                >
                  <span className={styles.icon}>{option.icon}</span>
                  {option.label}
                </div>
              ))}
            </div>,
            document.body
          )
        : null}
    </>
  )
}
