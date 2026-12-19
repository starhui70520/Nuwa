/**
 * 模块职责：应用深浅色主题（Light / Dark / 跟随系统）与聊天字号缩放（`--ds-chat-font-scale`）同步管理。
 * 调用链与依赖：首屏挂载前由 `src/main.tsx` 调用 `setupTheme()` 初始化，组件层通过 `useTheme()` 订阅生效主题；依赖 `services/settings.ts` 与 Android 原生桥接 `DeepSeekMigration.setSystemBarsStyle`。
 * 核心约束：
 * - 主题切换当帧在 `document.body` 临时挂载 `change-theme` 类并在下一宏任务移除，屏蔽 CSS 颜色过渡闪烁；
 * - 同步更新 `body.dark/light`、`data-ds-dark-theme`、`colorScheme`、`meta[name="theme-color"]` 与 Android 系统状态栏/导航栏图标反色；
 * - 样式表未完全就绪（`document.readyState !== 'complete'`）时延后至 `window.load` 再提取 `body` 背景色回填根画布，适配 defer 脚本加载时序；
 * - `MediaQueryList` 监听同时兼容标准 `addEventListener` 与 Chrome 58–69 / iOS < 14 的 `addListener`，并对非浏览器环境做 `window` 安全守卫。
 */
import { useSyncExternalStore } from 'react'
import { DeepSeekMigration, isNativeAndroid } from '../services/nativeBridge.js'
import {
  DEFAULT_CHAT_FONT_SIZE,
  useSettings,
  type ChatFontSize,
  type ThemePreference,
} from '../services/settings.js'

/** 实际渲染生效的主题枚举（解析 `system` 后的最终深浅色）。 */
export type Theme = 'light' | 'dark'

const query =
  typeof window !== 'undefined' && typeof window.matchMedia === 'function'
    ? window.matchMedia('(prefers-color-scheme: dark)')
    : null

const subscribeOsTheme = (listener: () => void) => {
  if (!query) {
    return () => {}
  }
  if (typeof query.addEventListener === 'function') {
    query.addEventListener('change', listener)
    return () => query.removeEventListener('change', listener)
  }
  if (typeof query.addListener === 'function') {
    query.addListener(listener)
    return () => query.removeListener(listener)
  }
  return () => {}
}

const getOsTheme = (): Theme => (query?.matches ? 'dark' : 'light')

const resolveTheme = (preference: ThemePreference, osTheme: Theme): Theme =>
  preference === 'system' ? osTheme : preference

/** 当前实际生效的深浅色：手动选择优先，「跟随系统」时取系统设置 */
export const useTheme = (): Theme => {
  const preference = useSettings((state) => state.themePreference)
  const osTheme = useSyncExternalStore(subscribeOsTheme, getOsTheme)
  return resolveTheme(preference, osTheme)
}

/** 读取 `document.body` 计算后背景色并同步至 `<html>` 与浏览器 `theme-color` 元标签。 */
const syncPageBackground = () => {
  const backgroundColor = getComputedStyle(document.body).backgroundColor
  document.documentElement.style.backgroundColor = backgroundColor
  document.querySelector('meta[name="theme-color"]')?.setAttribute('content', backgroundColor)
}

/** 同步页面主题、根画布背景和支持 theme-color 的浏览器栏。 */
const applyTheme = (theme: Theme) => {
  const body = document.body
  // 主题切换帧禁用过渡，使页面颜色同步更新
  body.classList.add('change-theme')
  body.classList.toggle('dark', theme === 'dark')
  body.classList.toggle('light', theme === 'light')
  if (theme === 'dark') {
    body.setAttribute('data-ds-dark-theme', 'dark')
  } else {
    body.removeAttribute('data-ds-dark-theme')
  }
  document.documentElement.style.colorScheme = theme
  if (isNativeAndroid()) {
    void DeepSeekMigration.setSystemBarsStyle({ dark: theme === 'dark' }).catch(() => {})
  }
  // 首次背景色同步在样式表加载完成后执行，适配 WebKit 的 defer 脚本执行顺序。
  if (document.readyState === 'complete') {
    syncPageBackground()
  }
  setTimeout(() => {
    body.classList.remove('change-theme')
  }, 0)
}

let appliedTheme: Theme | null = null
let appliedFontSize: ChatFontSize | null = null

/** 按设置偏好与系统配色对比缓存，变化时触发 DOM 与原生状态栏主题更新。 */
const syncTheme = () => {
  const theme = resolveTheme(useSettings.getState().themePreference, getOsTheme())
  if (theme !== appliedTheme) {
    appliedTheme = theme
    applyTheme(theme)
  }
}

/** 按设置中的聊天字号计算相对基准字号比例并写入根元素 `--ds-chat-font-scale` 变量。 */
const syncFontSize = () => {
  const fontSize = useSettings.getState().chatFontSize
  if (fontSize !== appliedFontSize) {
    appliedFontSize = fontSize
    document.documentElement.style.setProperty(
      '--ds-chat-font-scale',
      String(fontSize / DEFAULT_CHAT_FONT_SIZE)
    )
  }
}

/** 首屏渲染前同步应用一次，之后随主题设置、字号与系统深浅色变化更新 */
export const setupTheme = () => {
  if (typeof document === 'undefined' || typeof window === 'undefined') {
    return
  }
  syncTheme()
  syncFontSize()
  if (document.readyState !== 'complete') {
    window.addEventListener('load', syncPageBackground, { once: true })
  }
  subscribeOsTheme(syncTheme)
  useSettings.subscribe(() => {
    syncTheme()
    syncFontSize()
  })
}
