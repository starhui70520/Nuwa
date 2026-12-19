/**
 * @file Button.tsx
 * @description 基础通用按钮组件（模块职责：封装统一的语义变体、尺寸规格与通栏布局样式的原生 `<button>`）。
 *
 * 调用链与组件层级：
 * - 上游调用方：弹窗页脚（`Modal`、`ExportActionModal`、`AppUpdateModal`）、引导页（`OnboardingScreen`）、设置页（`SettingsDialog`）等各处交互入口。
 * - 下游依赖：`clsx` 类名拼接与 `Button.module.css` 样式表。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 默认显式设置 `type="button"`，防止嵌入 `<form>` 时误触发表单原生提交；调用方可通过透传 `props` 覆盖为 `type="submit"`。
 * - 完整透传原生 `ButtonHTMLAttributes`（如 `disabled`、`aria-*`、`onClick`），保障键盘焦点与屏幕阅读器语义。
 */
import clsx from 'clsx'
import type { ButtonHTMLAttributes } from 'react'
import styles from './Button.module.css'

/**
 * 通用按钮组件。
 * @param props.variant 视觉语义变体：主按钮 `primary`、描边 `outlined`、危险实心 `danger`、危险描边 `dangerOutlined`。
 * @param props.size 按钮高度规格：`l` / `m` / `s`。
 * @param props.block 是否撑满父容器宽度。
 */
export const Button = ({
  variant = 'primary',
  size = 'l',
  block = false,
  className,
  ...props
}: {
  variant?: 'primary' | 'outlined' | 'danger' | 'dangerOutlined'
  size?: 'l' | 'm' | 's'
  block?: boolean
} & ButtonHTMLAttributes<HTMLButtonElement>) => (
  <button
    type="button"
    className={clsx(styles.button, styles[variant], styles[size], block && styles.block, className)}
    {...props}
  />
)
