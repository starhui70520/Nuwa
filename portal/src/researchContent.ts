/**
 * 模块职责：将研究文章的 Markdown 正文同步解析为 HTML，并通过 DOMPurify 白名单策略做严格富文本消毒。
 * 调用链与依赖：依赖 `marked` 与 `dompurify`；被 `ResearchPage.tsx` 的 `ResearchDetailPage` 在渲染 `dangerouslySetInnerHTML` 前调用。
 * 核心约束：
 *   1. 严格 XSS 防护边界：仅放行常规排版、表格、代码块、图片与折叠块标签，以及 8 个无脚本语义属性；显式禁用 `<form>`、`<iframe>`、`<script>`、`<style>`、内联 `style`、`data-*` 与 `aria-*` 属性，彻底阻断存储型 XSS 与样式遮挡攻击。
 */
import DOMPurify from 'dompurify';
import { marked } from 'marked';

/** 将文章 Markdown 源码渲染为经 DOMPurify 白名单净化的安全 HTML 字符串 */
export function renderArticle(markdown: string): string {
  const html = marked.parse(markdown, { async: false });
  return DOMPurify.sanitize(html, {
    ALLOWED_TAGS: [
      'p', 'br', 'hr', 'a', 'img', 'strong', 'em', 'b', 'i', 's', 'del', 'sup', 'sub', 'mark',
      'ul', 'ol', 'li', 'blockquote', 'pre', 'code', 'kbd', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
      'table', 'thead', 'tbody', 'tr', 'th', 'td', 'details', 'summary', 'figure', 'figcaption'
    ],
    ALLOWED_ATTR: ['href', 'src', 'alt', 'title', 'start', 'colspan', 'rowspan', 'align'],
    ALLOW_ARIA_ATTR: false,
    ALLOW_DATA_ATTR: false
  });
}
