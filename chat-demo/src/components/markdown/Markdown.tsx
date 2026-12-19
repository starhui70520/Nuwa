/**
 * @file Markdown.tsx
 * @description Markdown 富文本顶层门面组件（模块职责：串联流式自适应节流、Markdown/GFM/LaTeX/Citation AST 解析与 React 虚拟树渲染，并在排版更新后驱动消息流吸底滚动）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`ReplyArea.tsx`（助手思考过程与正式回复正文）、`CompactionCard.tsx`（上下文压缩摘要渲染）。
 * - 下游依赖：`useThrottleMarkdownRender`（耗时自适应节流）、`toMdAst`（`services/markdown/parse.js`）、`MarkdownAstRenderer` 与 `useScrollToBottom`（`scrollContext.ts`）。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 以 `cacheKey` 作为 `MarkdownAstRenderer` 的实例 `key`，切换回复块或会话时彻底重置子组件内部缓存（如数学公式与代码块状态）。
 * - 传入 `sources` 搜索引用列表时，解析阶段会将正文中的引用标记转换为结构化 `citation` AST 节点供下游渲染交互式角标。
 */
import { memo, useMemo } from 'react'
import type { Source } from '../../services/chat/view.js'
import { toMdAst } from '../../services/markdown/parse.js'
import { useScrollToBottom } from '../messages/scrollContext.js'
import { MarkdownAstRenderer } from './MarkdownAstRenderer.js'
import { useThrottleMarkdownRender } from './useThrottleMarkdownRender.js'
import './markdown.css'
import './highlight.css'

/**
 * 渲染链路：节流 → 解析 AST → 渲染。
 * 传入 sources 时把正文里的 [citation:N] 渲染为角标。
 */
export const Markdown = memo(function Markdown({
  content,
  loading,
  cacheKey,
  className,
  disableLink,
  sources,
}: {
  content: string
  loading: boolean
  cacheKey: string
  className?: string
  disableLink: boolean
  sources?: Source[]
}) {
  const scrollToBottom = useScrollToBottom()
  const throttledMarkdown = useThrottleMarkdownRender(content, loading)
  const ast = useMemo(
    () => (throttledMarkdown ? toMdAst(throttledMarkdown, { sources, disableLink }) : null),
    [throttledMarkdown, sources, disableLink]
  )
  return ast ? (
    <MarkdownAstRenderer
      key={cacheKey}
      className={className}
      ast={ast}
      loading={loading}
      onUpdate={scrollToBottom}
    />
  ) : null
})
