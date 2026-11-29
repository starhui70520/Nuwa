import type { MouseEvent } from 'react'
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
  const openDrawer = (event: MouseEvent<HTMLElement>) => {
    event.preventDefault()
    event.stopPropagation()
    const list = groupSources && groupSources.length > 0 ? groupSources : [source]
    const entryKey = `cite-${list.map((item) => item.index).join(',')}-${source.url}`
    toggleSearchPanel(entryKey, list)
  }
  const renderTrigger: HoverCardTrigger = ({ domRef, domProps }) => (
    <span
      ref={domRef}
      className="ds-markdown-cite"
      {...domProps}
      role="button"
      tabIndex={0}
      onClick={openDrawer}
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
