/**
 * 模块职责：响应式视口断点订阅（移动端 `<768px`、极小方屏手表 `<=340px`）、移动端整页橡皮筋滚动拦截与软键盘弹出时的 `visualViewport` 动态跟随。
 * 调用链与依赖：被 `App.tsx`、`Sider`、`SessionView`、弹窗等布局组件调用；依赖 `services/nativeBridge.ts` 区分 Android 原生 WebView 与 iOS Safari 键盘视口行为。
 * 核心约束：
 * - `MediaQueryList` 监听同时兼容标准 `addEventListener` 与旧版 WebView 的 `addListener`；
 * - `usePreventPageScroll` 仅拦截单指且祖先链无实际可滚动溢出区域的 `touchmove`，保留内部滚动容器与双指缩放；
 * - `useMobileViewport` 在 `visualViewport.scale !== 1`（双指放大态）时不改写尺寸，输入框失焦时立即清除内联 `--app-viewport-height/top` 恢复全高布局，且在 Android 原生壳内固定取 `window.innerHeight` 与 `top = 0` 避免与原生 `adjustResize` 双重偏移。
 */
import { useEffect, useLayoutEffect, useRef, useSyncExternalStore } from 'react'
import { isNativeAndroid } from '../services/nativeBridge.js'

/** 窄于 768px 按移动端布局 */
const query = window.matchMedia('not all and (min-width: 768px)')

const subscribe = (onChange: () => void) => {
  if (typeof query.addEventListener === 'function') {
    query.addEventListener('change', onChange)
    return () => query.removeEventListener('change', onChange)
  }
  query.addListener(onChange)
  return () => query.removeListener(onChange)
}

/** 订阅当前视口是否窄于 768px（移动端抽屉与顶栏布局断点）。 */
export const useIsMobile = () => useSyncExternalStore(subscribe, () => query.matches)

/** 小方屏手表 / 极紧凑视口（宽 <= 340px，不依赖高度避免软键盘弹出误触发） */
const compactQuery = window.matchMedia('(max-width: 340px)')

const subscribeCompact = (onChange: () => void) => {
  if (typeof compactQuery.addEventListener === 'function') {
    compactQuery.addEventListener('change', onChange)
    return () => compactQuery.removeEventListener('change', onChange)
  }
  compactQuery.addListener(onChange)
  return () => compactQuery.removeListener(onChange)
}

/** 订阅当前视口是否为宽度 `<= 340px` 的小方屏手表或极紧凑窗口。 */
export const useIsCompactWatch = () =>
  useSyncExternalStore(subscribeCompact, () => compactQuery.matches)

const preventPageScroll = (event: TouchEvent) => {
  if (event.touches.length !== 1) {
    return
  }
  for (
    let element = event.target instanceof Element ? event.target : null;
    element && element !== document.body;
    element = element.parentElement
  ) {
    const style = getComputedStyle(element)
    const scrollsY =
      /auto|scroll/.test(style.overflowY) && element.scrollHeight > element.clientHeight
    const scrollsX =
      /auto|scroll/.test(style.overflowX) && element.scrollWidth > element.clientWidth
    if (scrollsY || scrollsX) {
      return
    }
  }
  event.preventDefault()
}

/** 阻止移动端整页滚动，保留内部可滚动区域的滚动和双指缩放。 */
export const usePreventPageScroll = (enabled: boolean) => {
  useEffect(() => {
    if (!enabled) {
      return
    }
    document.addEventListener('touchmove', preventPageScroll, { passive: false })
    return () => document.removeEventListener('touchmove', preventPageScroll)
  }, [enabled])
}

/** 移动端页面跟随视觉视口，键盘弹出后顶栏和输入框仍留在可见区域。 */
export const useMobileViewport = (enabled: boolean) => {
  const frameRef = useRef<HTMLDivElement>(null)

  useLayoutEffect(() => {
    const frame = frameRef.current
    if (!enabled || !frame) {
      return
    }
    const viewport = window.visualViewport
    const nativeAndroid = isNativeAndroid()
    const inputSelector = 'textarea, input:not([type="file"])'
    let animationFrame = 0
    const reset = () => {
      frame.style.removeProperty('--app-viewport-height')
      frame.style.removeProperty('--app-viewport-top')
    }
    const update = () => {
      // 双指缩放由浏览器处理，保持当前布局尺寸。
      if (viewport && viewport.scale !== 1) {
        return
      }
      // 失焦后直接恢复 CSS 的全高布局，不等 Safari 收键盘后的 resize。
      if (!document.activeElement?.matches(inputSelector)) {
        reset()
        return
      }
      const height = nativeAndroid ? window.innerHeight : (viewport?.height ?? window.innerHeight)
      const top = nativeAndroid ? 0 : (viewport?.offsetTop ?? 0)
      frame.style.setProperty('--app-viewport-height', `${height}px`)
      frame.style.setProperty('--app-viewport-top', `${top}px`)
    }
    const scheduleFrame = () => {
      cancelAnimationFrame(animationFrame)
      animationFrame = requestAnimationFrame(update)
    }
    const schedule = () => {
      // 先同步跟上键盘动画，下一帧再校准 Safari 延迟更新的视口读数。
      update()
      scheduleFrame()
    }
    const onFocusIn = () => {
      if (document.activeElement?.matches(inputSelector)) {
        schedule()
      }
    }

    update()
    viewport?.addEventListener('resize', schedule)
    viewport?.addEventListener('scroll', schedule)
    window.addEventListener('resize', schedule)
    document.addEventListener('focusin', onFocusIn)
    // 等点击和焦点切换完成，避免按钮移动、或切换输入框时短暂恢复全高。
    document.addEventListener('focusout', scheduleFrame)
    return () => {
      cancelAnimationFrame(animationFrame)
      viewport?.removeEventListener('resize', schedule)
      viewport?.removeEventListener('scroll', schedule)
      window.removeEventListener('resize', schedule)
      document.removeEventListener('focusin', onFocusIn)
      document.removeEventListener('focusout', scheduleFrame)
      reset()
    }
  }, [enabled])

  return frameRef
}
