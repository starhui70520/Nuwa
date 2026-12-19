/**
 * 模块职责：设备性能档位识别、原生低内存告警响应与主线程时间片让出工具（覆盖 Android 7 / 旧版 WebView 到最新旗舰机型）。
 * 调用链与依赖：模块加载时自动探测硬件与 UA 并同步 `document.body` 的 `data-perf-tier` / `data-low-webview` 属性；供 `chat/db.ts`、`exportArchive.ts`、Markdown 渲染及样式层按档位降级并发批次、重绘频率与视觉特效。
 * 核心约束：
 * - 满足 RAM <= 4GB、逻辑核心 <= 4、Android 5~10、Chrome/WebView <= 114、原生注入低配属性或收到前台 `dsapp:low-memory` 事件任一条件即锁定为 `low` 档位；
 * - 低内存标记一旦在前台触发（`detail?.foreground !== false`），当前页面生命周期内保持 `low` 档位不回跳，防止临界内存反复抖动导致 OOM。
 */

/** 设备性能档位枚举：`low` 为低配/低内存降级模式，`normal` 为标准模式。 */
type PerfTier = 'low' | 'normal'

const LOW_WEBVIEW_MAX_MAJOR = 114
const LOW_RAM_GB_THRESHOLD = 4
const LOW_CORES_THRESHOLD = 4

let cachedUaLowPerf: boolean | null = null
let lowMemoryFlag = false

/** 基于 Navigator 硬件信息与 User-Agent 静态探测是否为低性能设备（结果在进程内缓存）。 */
const detectUaAndHardwareLowPerf = (): boolean => {
  if (cachedUaLowPerf !== null) {
    return cachedUaLowPerf
  }
  if (typeof navigator === 'undefined') {
    cachedUaLowPerf = false
    return false
  }
  const nav = navigator as Navigator & { deviceMemory?: number }
  if (typeof nav.deviceMemory === 'number' && nav.deviceMemory > 0 && nav.deviceMemory <= LOW_RAM_GB_THRESHOLD) {
    cachedUaLowPerf = true
    return true
  }
  if (typeof nav.hardwareConcurrency === 'number' && nav.hardwareConcurrency > 0 && nav.hardwareConcurrency <= LOW_CORES_THRESHOLD) {
    cachedUaLowPerf = true
    return true
  }
  const ua = nav.userAgent || ''
  if (/Android\s+([5-9]|10)\b/i.test(ua)) {
    cachedUaLowPerf = true
    return true
  }
  const chromeMatch = /Chrome\/(\d+)\./.exec(ua)
  if (chromeMatch) {
    const major = Number.parseInt(chromeMatch[1], 10)
    if (Number.isFinite(major) && major > 0 && major <= LOW_WEBVIEW_MAX_MAJOR) {
      cachedUaLowPerf = true
      return true
    }
  }
  cachedUaLowPerf = false
  return false
}

/** 将低性能档位标记同步到 `document.body` 的 data 属性，供 CSS 选择器关闭毛玻璃与重型动画。 */
const syncBodyPerfAttr = () => {
  if (typeof document === 'undefined' || !document.body) {
    return
  }
  if (detectUaAndHardwareLowPerf() || lowMemoryFlag) {
    if (!document.body.hasAttribute('data-perf-tier')) {
      document.body.setAttribute('data-perf-tier', 'low')
    }
    if (!document.body.hasAttribute('data-low-webview')) {
      document.body.setAttribute('data-low-webview', 'true')
    }
  }
}

if (typeof window !== 'undefined') {
  if (typeof document !== 'undefined') {
    if (document.body) {
      syncBodyPerfAttr()
    } else {
      document.addEventListener('DOMContentLoaded', syncBodyPerfAttr, { once: true })
    }
  }
  window.addEventListener('dsapp:low-memory', (event) => {
    const detail = (event as CustomEvent<{ foreground?: boolean }>).detail
    if (detail?.foreground !== false) {
      lowMemoryFlag = true
      if (typeof document !== 'undefined' && document.body) {
        document.body.setAttribute('data-perf-tier', 'low')
        document.body.setAttribute('data-low-webview', 'true')
      }
    }
  })
}

/** 当前是否处于低性能 / 低内存档位（动态读取原生注入的 body 属性与运行时内存信号）。 */
export const isLowPerfDevice = (): boolean => {
  if (lowMemoryFlag) {
    return true
  }
  if (typeof document !== 'undefined' && document.body) {
    if (
      document.body.getAttribute('data-perf-tier') === 'low' ||
      document.body.getAttribute('data-low-webview') === 'true'
    ) {
      return true
    }
  }
  return detectUaAndHardwareLowPerf()
}

/** 获取当前设备性能档位（`'low'` | `'normal'`）。 */
export const getPerfTier = (): PerfTier => (isLowPerfDevice() ? 'low' : 'normal')

/** 监听原生层低内存告警（Android onTrimMemory 等），用于及时释放内存缓存。 */
export const onLowMemory = (listener: () => void): (() => void) => {
  if (typeof window === 'undefined') {
    return () => {}
  }
  window.addEventListener('dsapp:low-memory', listener)
  return () => window.removeEventListener('dsapp:low-memory', listener)
}

/** 主动让出主线程一个宏任务片，避免导入/搜索等长循环阻塞点击与滚动。 */
export const yieldToMain = (): Promise<void> =>
  new Promise((resolve) => {
    setTimeout(resolve, 0)
  })
