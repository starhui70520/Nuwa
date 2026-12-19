/**
 * 模块职责：提供 HarmonyOS 设备性能与内存档位检测、视觉特效等级仲裁、系统低内存告警广播及主线程协作式时间片让出（`yieldNativeTurn`）。
 * 调用链与依赖：
 * - 上游由 `EntryAbility.ets`（`onMemoryLevel`）、`NativeSettings.ets`（视觉模式切换）、`NativeChatStorage.ets`、`NativeCodeHighlightQueue.ets`、`NativeConversationCache.ets`、`NativeImmersiveUI.ets` 等调用；
 * - 下游依赖 `@kit.AbilityKit`、`@kit.BasicServicesKit`（`deviceInfo`）与 `@kit.PerformanceAnalysisKit`（`hidebug.getSystemMemInfo`）。
 * 核心约束：
 * 1. 硬件与运行时双重降档：API <= 17、入门级机型命名或总物理内存 <= 8.5GB，以及运行期收到 `MEMORY_LEVEL_LOW` / `CRITICAL` 告警时统一判定为低性能档位（`smooth`），缩减缓存上限并关闭高开销模糊特效。
 * 2. 有效主线程让出：`yieldNativeTurn` 必须使用 4ms 定时器而非 0ms，防止 HarmonyOS libuv 在单轮事件派发内连续排空 0ms 回调导致 ArkUI 渲染与看门狗饥饿。
 */
import { AbilityConstant } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { hidebug } from '@kit.PerformanceAnalysisKit';

/** 用户在设置中可选择的视觉特效模式（自动跟随硬件档位 / 流畅优先 / 视觉优先）。 */
export type NativeVisualEffectMode = 'auto' | 'smooth' | 'visual';
/** 最终解析生效的渲染档位：`smooth`（轻量流畅）或 `visual`（完整毛玻璃动效）。 */
export type NativeVisualTier = 'smooth' | 'visual';

// 8GB 及以下物理内存（内核保留后 MemTotal 约 7.2-8.2GB）纳入轻量流畅档位，避免入门/中端机因毛玻璃与高缓存数触发 Swap 抖动。
const LOW_TOTAL_MEM_KB: bigint = BigInt(8_500_000);
// HarmonyOS 5.0 / 早期 5.x（API 12-17）多为老架构或早期 RenderService，纳入轻量化渲染与节流档位。
const LOW_PERF_MAX_API: number = 17;
// 入门级 SoC 机型（即使配备 8-12GB 内存，GPU 填充率与单核性能仍偏向轻量渲染档位）。
const ENTRY_TIER_MARKET_PATTERN = /畅享|enjoy|nova\s*y|matepad\s*se/i;

let cachedHardwareLowPerf: boolean | undefined = undefined;
let lowMemoryPressure: boolean = false;
let currentVisualEffectMode: NativeVisualEffectMode = 'auto';
const lowMemoryListeners = new Set<() => void>();

/** 将持久化存储的原始字符串归一化为合法的 `NativeVisualEffectMode`（非法值回退为 `'auto'`）。 */
export function normalizeHarmonyVisualEffectMode(raw: string): NativeVisualEffectMode {
  if (raw === 'smooth') return 'smooth';
  if (raw === 'visual') return 'visual';
  return 'auto';
}

/** 更新全局生效的用户视觉特效偏好模式。 */
export function setHarmonyVisualEffectMode(mode: NativeVisualEffectMode): void {
  currentVisualEffectMode = mode;
}

/** 读取当前全局配置的视觉特效偏好模式。 */
export function getHarmonyVisualEffectMode(): NativeVisualEffectMode {
  return currentVisualEffectMode;
}

/** 根据指定模式及设备低配/低内存状态解析最终生效的渲染档位。 */
export function resolveHarmonyVisualTier(mode: NativeVisualEffectMode = currentVisualEffectMode): NativeVisualTier {
  if (mode === 'smooth') return 'smooth';
  if (mode === 'visual') return 'visual';
  return isHarmonyLowPerfDevice() ? 'smooth' : 'visual';
}

/** 获取当前全局视觉偏好下最终生效的渲染档位。 */
export function getEffectiveHarmonyVisualTier(): NativeVisualTier {
  return resolveHarmonyVisualTier(currentVisualEffectMode);
}

function detectHardwareLowPerf(): boolean {
  if (cachedHardwareLowPerf !== undefined) {
    return cachedHardwareLowPerf;
  }
  try {
    if (deviceInfo.sdkApiVersion <= LOW_PERF_MAX_API) {
      cachedHardwareLowPerf = true;
      return true;
    }
    const marketName = deviceInfo.marketName ?? '';
    if (marketName && ENTRY_TIER_MARKET_PATTERN.test(marketName)) {
      cachedHardwareLowPerf = true;
      return true;
    }
  } catch {
    // 无法读取设备信息时继续尝试内存检测。
  }
  try {
    const info = hidebug.getSystemMemInfo();
    if (info && info.totalMem > BigInt(0) && info.totalMem <= LOW_TOTAL_MEM_KB) {
      cachedHardwareLowPerf = true;
      return true;
    }
  } catch {
    // 部分模拟器或受限环境可能不支持 getSystemMemInfo。
  }
  cachedHardwareLowPerf = false;
  return false;
}

/** 当前设备是否处于低性能 / 低内存档位（HarmonyOS 5-7 通用）。 */
export function isHarmonyLowPerfDevice(): boolean {
  return lowMemoryPressure || detectHardwareLowPerf();
}

/** 接收系统 UIAbility.onMemoryLevel 回调，触发全局缓存回收并在内存紧缺时降档。 */
export function notifyHarmonyMemoryLevel(level: AbilityConstant.MemoryLevel): void {
  if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW ||
    level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL) {
    lowMemoryPressure = true;
  }
  lowMemoryListeners.forEach((listener: () => void): void => {
    try {
      listener();
    } catch {
      // 单个缓存清理失败不影响其余清理器执行。
    }
  });
}

/** 订阅鸿蒙低内存告警事件，返回取消订阅函数。 */
export function onHarmonyLowMemory(listener: () => void): () => void {
  lowMemoryListeners.add(listener);
  return (): void => {
    lowMemoryListeners.delete(listener);
  };
}

/** 主动让出一个宏任务时间片，避免导入/归档/搜索长循环阻塞主线程帧调度。 */
export function yieldNativeTurn(): Promise<void> {
  // Zero-delay timers may drain within one libuv dispatch on HarmonyOS. The JS heartbeat
  // still advances while ArkUI and the native watchdog wait for that dispatch to end.
  return new Promise<void>((resolve: () => void): void => {
    setTimeout((): void => {
      resolve();
    }, 4);
  });
}
