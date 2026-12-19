/**
 * @file CitationLink.tsx
 * @description 回复正文联网搜索引用数字角标组件（模块职责：将正文中的 `[citation:N]` 引用节点渲染为交互式圆角数字徽标，桥接桌面端悬停 `HoverCard` 单卡片预览与点击打开 `SearchPanel` 聚合来源面板）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`MarkdownAstRenderer.tsx`（行内短语渲染器将连续相邻引用打包为 `groupSources` 后传入）。
 * - 下游依赖：`HoverCard`、`SourceCard` 与 `toggleSearchPanel`（`searchPanelState.ts`）。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 二段式防误跳：点击角标先拦截默认事件并展开应用内来源面板（桌面右侧栏/移动底部抽屉），若存在相邻分组 `groupSources` 则同屏展示整组引用，用户确认后再从卡片外跳原网页。
 * - 触发器标注 `role="button"` 与 `tabIndex={0}`，并以角标序号组合 URL 生成唯一 `entryKey` 支持再次点击同一角标收起面板。
 */
import type { KeyboardEvent, MouseEvent } from 'react'
import type { Source } from '../../services/chat/view.js'
import { HoverCard, type HoverCardTrigger } from './HoverCard.js'
import { toggleSearchPanel } from './searchPanelState.js'
import { SourceCard } from './SourceCard.js'

/**
 * 正文里 [citation:N] 的数字角标：
 * - 桌面端悬停预览来源卡片；
 * - 点击后先弹出来源抽屉展示基础信息（站点、标题、摘要），再点击抽屉内卡片跳转外部网页。
 */
export const CitationLink = ({
  source,
  groupSources,
}: {
  source: Source
  groupSources?: Source[]
}) => {
  const triggerDrawer = () => {
    const list = groupSources && groupSources.length > 0 ? groupSources : [source]
    const entryKey = `cite-${list.map((item) => item.index).join(',')}-${source.url}`
    toggleSearchPanel(entryKey, list)
  }
  const openDrawer = (event: MouseEvent<HTMLElement>) => {
    event.preventDefault()
    event.stopPropagation()
    triggerDrawer()
  }
  const onKeyDown = (event: KeyboardEvent<HTMLElement>) => {
    if (event.key === 'Enter' || event.key === ' ') {
      event.preventDefault()
      event.stopPropagation()
      triggerDrawer()
    }
  }
  const renderTrigger: HoverCardTrigger = ({ domRef, domProps }) => (
    <span
      ref={domRef}
      className="ds-markdown-cite"
      {...domProps}
      role="button"
      tabIndex={0}
      onClick={openDrawer}
      onKeyDown={onKeyDown}
    >
      {source.index}
    </span>
  )
  return (
    <HoverCard renderTrigger={renderTrigger}>
      <SourceCard source={source} />
    </HoverCard>
  )
}
