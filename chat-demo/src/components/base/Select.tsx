/**
 * @file Select.tsx
 * @description 泛型下拉单选框组件（模块职责：支持胶囊形 `pill` 与无边框内联 `inline` 两种触发器形态，并在 `document.body` Portal 中渲染带滚动上限的选项列表）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`SettingsDialog`（语言、主题外观、字体大小、朗读音色、API 模型等配置项）、`OnboardingScreen` 等表单控件。
 * - 下游依赖：`useAnchoredPosition` / `useDismiss`（`anchored.ts`）与 `icons`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - `useDismiss` 开启 `captureEscape: true`，在捕获阶段拦截 `Escape` 并停止传播，防止嵌套在 `Modal` 内打开下拉框时按 Esc 误把父级弹窗一并关闭。
 * - 触发按钮声明 `aria-haspopup="listbox"` 与 `aria-expanded`，弹出层声明 `role="listbox"` / `role="option"` 与 `aria-selected`，并透传多语种 `lang` 属性保障字形渲染准确。
 */
import clsx from 'clsx'
import { useState } from 'react'
import { createPortal } from 'react-dom'
import { useAnchoredPosition, useDismiss } from './anchored.js'
import { IconCheckOutline16, IconChevronDownOutline14, IconSelectorUpDown14 } from './icons.js'
import styles from './Select.module.css'

/** 下拉选择器选项数据结构（支持泛型字符串枚举值与独立 `lang` 语言标记） */
export type SelectOption<T extends string> = { value: T; label: string; lang?: string }

/**
 * 胶囊形/内联选择器：默认高 36px 胶囊，variant="inline" 为右对齐无边框内联样式，
 * 下拉菜单选中项右侧打勾；点外部或 Esc 关闭。
 */
export const Select = <T extends string>({
  value,
  options,
  onChange,
  placeholder,
  ariaLabel,
  className,
  variant = 'pill',
  disabled = false,
}: {
  value: T
  options: SelectOption<T>[]
  onChange: (value: T) => void
  placeholder?: string
  ariaLabel?: string
  className?: string
  variant?: 'pill' | 'inline'
  disabled?: boolean
}) => {
  const [open, setOpen] = useState(false)
  const current = options.find((option) => option.value === value)
  // 菜单贴右侧展开，最多 320px 高，超出在菜单内滚动
  const { anchorRef, floatingRef, position } = useAnchoredPosition<
    HTMLButtonElement,
    HTMLDivElement
  >(open, { align: 'end', maxHeight: 320, minSpace: 160 })
  // Esc 只关菜单，不让外层弹窗一起关闭
  useDismiss(open, [anchorRef, floatingRef], () => setOpen(false), { captureEscape: true })

  return (
    <>
      <button
        ref={anchorRef}
        type="button"
        className={clsx(
          styles.trigger,
          variant === 'inline' && styles.inline,
          open && styles.open,
          className
        )}
        aria-label={ariaLabel}
        aria-haspopup="listbox"
        aria-expanded={open}
        disabled={disabled}
        onClick={() => setOpen((value) => !value)}
      >
        {current ? (
          <span lang={current.lang}>{current.label}</span>
        ) : (
          <span className={styles.placeholder}>{placeholder}</span>
        )}
        <span className={styles.arrow}>
          {variant === 'inline' ? <IconSelectorUpDown14 /> : <IconChevronDownOutline14 />}
        </span>
      </button>
      {open && !disabled
        ? createPortal(
            <div
              ref={floatingRef}
              className={styles.menu}
              style={position ?? undefined}
              role="listbox"
              aria-label={ariaLabel}
            >
              {options.map((option) => (
                <div
                  key={option.value}
                  role="option"
                  lang={option.lang}
                  aria-selected={option.value === value}
                  className={styles.option}
                  onClick={() => {
                    setOpen(false)
                    onChange(option.value)
                  }}
                >
                  <span>{option.label}</span>
                  {option.value === value ? <IconCheckOutline16 /> : null}
                </div>
              ))}
            </div>,
            document.body
          )
        : null}
    </>
  )
}
