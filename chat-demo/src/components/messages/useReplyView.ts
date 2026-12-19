/**
 * @file useReplyView.ts
 * @description 助手消息视图派生与引用来源引用稳定性缓存钩子（模块职责：将底层 `AssistantMessage` 数据块转换为时间线步骤与正文视图，并对未实质变更的 `sources` 数组保持引用恒等）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`AssistantMessage.tsx`（在流式与静止态下派生 `ReplyView`）。
 * - 下游依赖：`buildReplyView`（`services/chat/view.js`）。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 流式节流防击穿：流式输出正文 token 时，`buildReplyView` 每次都会产出新的 `view.sources` 数组实例；若直接透传给 `<Markdown>`，会导致 `useMemo([throttledMarkdown, sources, ...])` 因 `sources` 引用变化在每个 token 到来时都被迫重解析 AST，使 `useThrottleMarkdownRender` 节流失效。本钩子通过 `sameSource` 逐项深比较复用旧数组引用，守住节流边界。
 */
import { useMemo, useState } from 'react'
import type { AssistantMessage } from '../../services/chat/types.js'
import { buildReplyView, type Source } from '../../services/chat/view.js'

/** 比较两条搜索引用来源的元数据字段是否完全一致 */
const sameSource = (a: Source, b: Source) =>
  a.url === b.url &&
  a.title === b.title &&
  a.siteName === b.siteName &&
  a.publishedAt === b.publishedAt &&
  a.snippet === b.snippet &&
  a.siteIcon === b.siteIcon &&
  a.index === b.index

/**
 * 将助手消息转换为界面渲染所需的回复视图数据：步骤时间线、正文、引用来源和搜索结果。
 * 来源内容未变时复用 sources 数组，避免流式文本更新绕过 Markdown 的解析节流。
 */
export const useReplyView = (message: AssistantMessage, streaming: boolean) => {
  const view = useMemo(() => buildReplyView(message, streaming), [message, streaming])
  const [sources, setSources] = useState(view.sources)

  // 仅来源编号、顺序或元数据变化时更新状态，普通文本增量沿用已有数组。
  if (
    sources !== view.sources &&
    (sources.length !== view.sources.length ||
      !sources.every((source, index) => sameSource(source, view.sources[index])))
  ) {
    setSources(view.sources)
  }

  return useMemo(() => ({ ...view, sources }), [view, sources])
}
