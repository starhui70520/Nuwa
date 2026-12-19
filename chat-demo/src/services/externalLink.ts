/**
 * @fileoverview 外部链接安全清洗、Android Custom Tabs / MiCT 应用内打开与链接连接预热服务。
 *
 * 模块职责：
 * - 校验并规范化外部跳转 URL（仅放行无内嵌账号密码凭据的 `http:` / `https:` 链接）；
 * - 在 Android 原生壳上接管普通左键点击并通过 Custom Tabs / MiCT 秒开外部网页（自动同步深色主题），失败或 Web 端回退至 `noopener,noreferrer` 新标签页；
 * - 对流式回复中出现的搜索结果与引用链接执行最多每次 4 条、总量 LRU 80 条的预热去重调用。
 *
 * 调用链与依赖：
 * - 上游：Markdown 链接组件、搜索来源卡片、引用角标与外部跳转按钮；
 * - 下游：`./nativeBridge.js`（`DeepSeekMigration.openExternalUrl` / `prepareExternalUrls`）。
 *
 * 核心约束与安全边界：
 * - 严禁放行 `javascript:`、`data:`、`file:` 或携带 `user:pass@host` 钓鱼凭据的 URL；
 * - `handleExternalAnchorClick` 在保留修饰键（Ctrl/Cmd/Shift/Alt）或非主按键点击时让出浏览器原生打开行为。
 */
import type { MouseEvent } from 'react'
import { DeepSeekMigration, isNativeAndroid } from './nativeBridge.js'

const prewarmedSet = new Set<string>()

/** 同时用于渲染和点击。无效链接不应留下可通过键盘或上下文菜单访问的 href。 */
export const safeExternalUrl = (url: string | null | undefined): string | undefined => {
  if (typeof url !== 'string' || !/^https?:\/\//i.test(url.trim())) {
    return undefined
  }
  try {
    const parsed = new URL(url)
    return (parsed.protocol === 'http:' || parsed.protocol === 'https:') &&
      !parsed.username && !parsed.password ? parsed.href : undefined
  } catch {
    return undefined
  }
}

/** 在原生 Android 上优先使用 MiCT / Custom Tabs 应用内秒开外部链接 */
export const openExternalUrl = (url: string): void => {
  const safe = safeExternalUrl(url)
  if (!safe) {
    return
  }
  if (isNativeAndroid()) {
    const dark = document.body.hasAttribute('data-ds-dark-theme')
    void DeepSeekMigration.openExternalUrl({ url: safe, dark }).catch(() => {
      window.open(safe, '_blank', 'noopener,noreferrer')
    })
    return
  }
  window.open(safe, '_blank', 'noopener,noreferrer')
}

/** 接管 React `<a>` 标签点击事件：拦截非法链接，并在 Android 原生端将普通左键点击转发至应用内浏览器。 */
export const handleExternalAnchorClick = (
  event: MouseEvent<HTMLAnchorElement>,
  url: string | undefined
): void => {
  const safe = safeExternalUrl(url)
  if (!safe) {
    event.preventDefault()
    return
  }
  if (!isNativeAndroid()) {
    return
  }
  if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || event.button !== 0) {
    return
  }
  event.preventDefault()
  openExternalUrl(safe)
}

/** 预热搜索引用等外部链接（Android 上调用 MiCT prepare / CustomTabs mayLaunchUrl） */
export const prewarmExternalUrls = (urls: readonly string[]): void => {
  if (!isNativeAndroid() || urls.length === 0) {
    return
  }
  const fresh: string[] = []
  for (const candidate of urls) {
    const url = safeExternalUrl(candidate)
    if (!url || prewarmedSet.has(url)) {
      continue
    }
    if (prewarmedSet.size >= 80) {
      const oldest = prewarmedSet.values().next().value
      if (oldest) {
        prewarmedSet.delete(oldest)
      }
    }
    prewarmedSet.add(url)
    fresh.push(url)
    if (fresh.length >= 4) {
      break
    }
  }
  if (fresh.length > 0) {
    void DeepSeekMigration.prepareExternalUrls({ urls: fresh }).catch(() => {})
  }
}
