/**
 * @file toastState.ts
 * @description 全局轻提示 Zustand 状态存储与命令式触发入口（模块职责：管理单通道互斥的 Toast 队列、自增动画序号与自动消失定时器）。
 *
 * 调用链与组件层级：
 * - 上游调用方：文件上传校验、API 错误拦截、剪贴板复制、备份导入导出、语音识别异常等业务逻辑模块调用 `showToast`；`Toast.tsx` 订阅 `useToast`。
 * - 下游依赖：`zustand` 状态管理库与 `LinkedMessage` 国际化消息类型。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 同一时刻仅展示最新一条提示：新提示触发时立即 `clearTimeout` 取消上一条倒计时并递增 `id`。
 * - 普通提示停留 3000ms，附带可点击外链（`message.link`）的提示延长至 5000ms 以留出用户阅读与点击窗口。
 */
import { create } from 'zustand'
import type { LinkedMessage } from '../../i18n/index.js'

/** 轻提示：同一时间只显示一条，新的替换旧的，到时自动消失；文案在渲染时按当前语言翻译 */
type ToastState = { id: number; message: LinkedMessage | string | null }

/** 全局轻提示 Zustand Store 钩子 */
export const useToast = create<ToastState>(() => ({ id: 0, message: null }))

/** 普通文本提示默认展示时长（毫秒） */
const DURATION = 3000
/** 带链接时多留一些时间，方便点击 */
const LINK_DURATION = 5000
/** 模块级当前活跃自动隐藏定时器句柄 */
let timer = 0

/**
 * 命令式触发一条全局轻提示。
 * @param message 国际化结构化消息 `LinkedMessage` 或已格式化的纯字符串。
 */
export const showToast = (message: LinkedMessage | string) => {
  window.clearTimeout(timer)
  useToast.setState((state) => ({ id: state.id + 1, message }))
  const duration = typeof message !== 'string' && message.link ? LINK_DURATION : DURATION
  timer = window.setTimeout(() => useToast.setState({ message: null }), duration)
}
