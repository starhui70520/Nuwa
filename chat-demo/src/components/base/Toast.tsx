/**
 * @file Toast.tsx
 * @description 全局顶部轻提示渲染组件（模块职责：订阅 `useToast` 全局状态，按当前激活语言动态翻译提示文案、错误图标及可选外链操作）。
 *
 * 调用链与组件层级：
 * - 上游调用方：应用根布局组件（常驻挂载单实例，响应全局任意模块触发的 `showToast`）。
 * - 下游依赖：`useToast`（`toastState.ts`）、`useTranslate` 国际化钩子、`IconToastError16` 与 `Toast.module.css`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 以自增 `id` 作为 DOM `key`，确保连续触发相同或不同提示时重新播放入场 CSS 动画。
 * - 容器标注 `role="status"`（隐式 `aria-live="polite"`），不抢占当前输入焦点即可向屏幕阅读器播报状态变更；兼容纯字符串直出与结构化 `LinkedMessage` 双模式。
 */
import clsx from 'clsx'
import { useTranslate } from '../../i18n/index.js'
import { IconToastError16 } from './icons.js'
import { useToast } from './toastState.js'
import styles from './Toast.module.css'

/** 全局轻提示视图组件（无活动消息时返回 `null`） */
export const Toast = () => {
  const t = useTranslate()
  const { id, message } = useToast()
  if (!message) {
    return null
  }
  if (typeof message === 'string') {
    return (
      <div key={id} className={styles.toast} role="status">
        {message}
      </div>
    )
  }
  const error = message.type === 'error'
  return (
    <div key={id} className={clsx(styles.toast, error && styles.error)} role="status">
      {error ? (
        <span className={styles.icon}>
          <IconToastError16 />
        </span>
      ) : null}
      <span className={styles.content}>
        {t(message.key, message.params)}
        {message.link ? (
          <a className={styles.link} href={message.link.href} target="_blank" rel="noreferrer">
            {t(message.link.key)}
          </a>
        ) : null}
      </span>
    </div>
  )
}
