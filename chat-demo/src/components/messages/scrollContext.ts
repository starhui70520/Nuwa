/**
 * @file scrollContext.ts
 * @description 消息列表自动吸底滚动回调的 React Context 管道（模块职责：将 `MessageList` 的条件吸底能力跨层级下发给深层 `Markdown` 渲染节点，避免逐层 Props 透传）。
 *
 * 调用链与组件层级：
 * - 上游提供方：`MessageList.tsx` 通过 `<ScrollToBottomContext.Provider>` 注入受 `stickyRef` 约束的 `scrollToBottom` 函数。
 * - 下游消费方：`Markdown.tsx` 调用 `useScrollToBottom()` 并在 AST 每次 `useLayoutEffect` 排版完成后触发。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 默认值为空函数 `() => {}`，确保 `Markdown` 在脱离 `MessageList`（如独立弹窗预览）单独使用时安全无副作用。
 */
import { createContext, useContext } from 'react'

/** 渲染更新后请求滚到底部；用户上滑离开底部时由列表忽略 */
export const ScrollToBottomContext = createContext<() => void>(() => {})

/** 获取外层消息滚动容器的条件吸底触发函数 */
export const useScrollToBottom = () => useContext(ScrollToBottomContext)
