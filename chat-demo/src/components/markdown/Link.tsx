/**
 * @file Link.tsx
 * @description Markdown 超链接与图片降级外链安全渲染组件（模块职责：对 AST 中的 `link` 与 `image` 节点做 URL 协议白名单清洗，并接入跨端外部浏览器跳转拦截）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`MarkdownAstRenderer.tsx`（处理 `PhrasingContent` 中的 `link` 与 `image` 节点）。
 * - 下游依赖：`handleExternalAnchorClick` / `safeExternalUrl`（`services/externalLink.js`，统一处理 Web 新标签页与 Capacitor / HarmonyOS 原生外部浏览器打开）。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 安全约束：`sanitizeUrl` 仅放行不含内嵌账号密码凭据的 `http:` / `https:` 协议（仅合法裸域名或 `localhost` 补全 `https://`），拒绝相对路径及 `mailto:`、`tel:`、`javascript:`、`data:`、`vbscript:` 等非网页协议避免错拼为 `https://tel:...`；外链统一附加 `target="_blank"` 与 `rel="noreferrer"`。
 * - 隐私与排版策略：页内锚点（`#...`）、邮件/电话及被拒地址退化为纯文本渲染；Markdown 图片（`ImageAsLink`）不自动发起第三方图片请求，合法地址降级为文本链接，非法或非 HTTP(S) 图片地址回退渲染 `alt` 替代文本而不留下空 `<a>` 标签。
 */
import type { Image, Link as LinkNode } from 'mdast'
import { memo, type ReactNode } from 'react'
import { handleExternalAnchorClick, safeExternalUrl } from '../../services/externalLink.js'

/** 校验并规范化外部 HTTP(S) URL，拒绝相对路径、非网页协议与内嵌凭据，非法地址返回 `undefined` */
export const sanitizeUrl = (rawUrl: string): string | undefined => {
  const trimmed = rawUrl.trim()
  if (!trimmed || /^[#/.?\\]/.test(trimmed)) {
    return undefined
  }
  let candidate = trimmed
  if (!/^https?:\/\//i.test(candidate)) {
    if (/^[a-zA-Z][a-zA-Z\d+.-]*:/.test(candidate)) {
      if (!/^(?:localhost|[^/?#:@\s]+\.[^/?#:@\s]+):\d{1,5}(?:[/?#]|$)/i.test(candidate)) {
        return undefined
      }
    } else if (!/^(?:localhost|[^/?#:@\s]+\.[^/?#:@\s]+)(?:[/?#]|$)/i.test(candidate)) {
      return undefined
    }
    candidate = `https://${candidate}`
  }
  return safeExternalUrl(candidate)
}

/** Markdown 行内超链接渲染组件 */
export const Link = memo(function Link({
  node,
  children,
}: {
  node: LinkNode
  children: ReactNode
}) {
  const rawUrl = node.url.trim()
  // 页内锚点、邮件及电话链接退化显示纯链接文字。
  if (rawUrl.startsWith('#') || /^(?:mailto|tel):/i.test(rawUrl)) {
    return children
  }

  const href = sanitizeUrl(rawUrl)
  if (!href) {
    return children
  }

  return (
    <a
      href={href}
      title={node.title || undefined}
      target="_blank"
      rel="noreferrer"
      onClick={(event) => handleExternalAnchorClick(event, href)}
    >
      {children}
    </a>
  )
})

/** Markdown 图片显示为指向图片地址的链接；地址被拒时回退展示 alt 文本 */
export function ImageAsLink({ node }: { node: Image }) {
  const url = sanitizeUrl(node.url)
  if (!url) {
    return node.alt || null
  }
  return (
    <a
      href={url}
      title={node.title || undefined}
      target="_blank"
      rel="noreferrer"
      onClick={(event) => handleExternalAnchorClick(event, url)}
    >
      {url}
    </a>
  )
}
