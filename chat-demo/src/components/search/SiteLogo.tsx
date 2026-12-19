/**
 * @file SiteLogo.tsx
 * @description 搜索来源站点 Favicon 图标与多站点重叠缩略图组（模块职责：清洗站点图标外链并通过 `FallbackImage` 渲染单站 Logo 或前 4 个来源站点的叠放头像条）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`SourceCard.tsx`（单张卡片头部 `SiteLogo`）、`ReplyArea.tsx` 与 `AssistantMessage.tsx`（搜索步骤与回复底部的 `SiteThumbnails`）。
 * - 下游依赖：`FallbackImage`、`safeExternalUrl`（`services/externalLink.js`）与 `IconLinkOutline14`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 安全与回退：图标地址先经 `safeExternalUrl` 校验协议安全性；URL 为空或加载失败时回退为 `IconLinkOutline14` 通用链接图标，并以 `key={url ?? ''}` 保证地址变更时重置加载态。
 */
import type { CSSProperties } from 'react'
import clsx from 'clsx'
import { FallbackImage } from './FallbackImage.js'
import { IconLinkOutline14 } from '../base/icons.js'
import type { Source } from '../../services/chat/view.js'
import { safeExternalUrl } from '../../services/externalLink.js'
import styles from './SiteLogo.module.css'

/** 站点图标：加载中显示骨架，没有图标或加载失败时显示链接图标 */
export const SiteLogo = ({
  url,
  className,
  style,
}: {
  url: string | null
  className?: string
  style?: CSSProperties
}) => (
  <FallbackImage
    key={url ?? ''}
    src={safeExternalUrl(url) ?? ''}
    fallback={<IconLinkOutline14 />}
    className={clsx(styles.logo, className)}
    imgClassName={styles.img}
    skeletonClassName={styles.placeholder}
    fallbackClassName={clsx(styles.placeholder, styles.fallback)}
    style={style}
  />
)

/** 搜索结果前 4 个站点的重叠缩略图 */
export const SiteThumbnails = ({ sources }: { sources: Source[] }) => (
  <span className={styles.group}>
    {sources.slice(0, 4).map((source) => (
      <SiteLogo key={source.url} url={source.siteIcon} className={styles.thumbnail} />
    ))}
  </span>
)
