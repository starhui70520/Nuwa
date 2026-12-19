/**
 * @file IconButton.tsx
 * @description 纯图标按钮组件（模块职责：封装多尺寸、双色调的无边框/轻量图标触发器，并自动桥接桌面端悬停 `Tooltip` 与无障碍 `aria-label`）。
 *
 * 调用链与组件层级：
 * - 上游调用方：顶栏/侧边栏折叠按钮、消息操作栏（复制/朗读/重试）、弹窗关闭按钮及代码块工具栏等。
 * - 下游依赖：`Tooltip` 悬停提示组件与 `IconButton.module.css`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 剔除原生 `title` 属性以避免与自定义 `Tooltip` 双重叠加；传入 `tooltip` 时自动同步设为 `aria-label`，若调用方在 `props` 中显式传入 `aria-label` 则可覆盖默认值。
 * - 默认 `type="button"`，支持 `xs`（28px）、`m`（34px）、`xl`（44px 移动端触控友好）三档尺寸。
 */
import clsx from 'clsx'
import type { ButtonHTMLAttributes, ReactNode } from 'react'
import { Tooltip, type TooltipPlacement } from './Tooltip.js'
import styles from './IconButton.module.css'

/**
 * xs 为 28px（图标 16px）、m 为 34px、xl 为 44px（图标 20px）。
 * tooltip 同时作为无障碍名称；没有 tooltip 的按钮通过 aria-label 提供名称
 */
export const IconButton = ({
  icon,
  size = 'xs',
  tone = 'tertiary',
  tooltip,
  tooltipPlacement,
  className,
  ...props
}: {
  icon: ReactNode
  size?: 'xs' | 'm' | 'xl'
  tone?: 'tertiary' | 'primary'
  tooltip?: string
  tooltipPlacement?: TooltipPlacement
} & Omit<ButtonHTMLAttributes<HTMLButtonElement>, 'title'>) => {
  const button = (
    <button
      type="button"
      className={clsx(styles.button, styles[size], styles[tone], className)}
      aria-label={tooltip}
      {...props}
    >
      {icon}
    </button>
  )
  return tooltip ? (
    <Tooltip content={tooltip} placement={tooltipPlacement}>
      {button}
    </Tooltip>
  ) : (
    button
  )
}
