/**
 * @file SourceCard.tsx
 * @description 联网搜索引用网页详情卡片组件（模块职责：整合展示引用网页的站点图标、站点名称、发布日期、可选引用序号徽标、网页标题及正文摘要，并提供跨端安全外跳能力）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`CitationLink.tsx`（桌面端 `HoverCard` 内单卡片预览）与 `SearchPanel.tsx`（右侧栏/移动端底部抽屉列表项，开启 `showIndex`）。
 * - 下游依赖：`SiteLogo`、`safeExternalUrl` / `handleExternalAnchorClick`（`services/externalLink.js`）与 `formatDate`（`utils/format.js`）。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 整卡以原生 `<a target="_blank" rel="noreferrer">` 包裹，既保留桌面浏览器右键复制链接/中键后台打开的原生无障碍能力，又在左键点击时交由 `handleExternalAnchorClick` 适配移动端系统浏览器打开。
 */
import clsx from 'clsx'
import type { Source } from '../../services/chat/view.js'
import { handleExternalAnchorClick, safeExternalUrl } from '../../services/externalLink.js'
import { formatDate } from '../../utils/format.js'
import { SiteLogo } from './SiteLogo.js'
import styles from './SourceCard.module.css'

/** 显示为 YYYY/MM/DD；无法解析的日期原样显示 */
const formatPublishedAt = (value: string | null) => (value ? (formatDate(value, '/') ?? value) : '')

/**
 * 搜索结果卡片：站点图标与名称、日期、标题、摘要。
 * 元数据缺失时省略摘要，图标使用链接图标兜底。
 */
export const SourceCard = ({
  source,
  className,
  showIndex = false,
}: {
  source: Source
  className?: string
  showIndex?: boolean
}) => {
  const date = formatPublishedAt(source.publishedAt)
  return (
    <a
      className={styles.anchor}
      href={safeExternalUrl(source.url)}
      target="_blank"
      rel="noreferrer"
      onClick={(event) => handleExternalAnchorClick(event, source.url)}
    >
      <div className={clsx(styles.card, className)}>
        <div className={styles.meta}>
          <SiteLogo url={source.siteIcon} className={styles.siteIcon} />
          {source.siteName ? <span className={styles.siteName}>{source.siteName}</span> : null}
          {source.siteName && date ? <span className={styles.divider} /> : null}
          {date ? <span className={styles.date}>{date}</span> : null}
          {showIndex ? <span className={styles.indexBadge}>{source.index}</span> : null}
        </div>
        <div className={styles.title}>{source.title}</div>
        {source.snippet ? <div className={styles.snippet}>{source.snippet}</div> : null}
      </div>
    </a>
  )
}
