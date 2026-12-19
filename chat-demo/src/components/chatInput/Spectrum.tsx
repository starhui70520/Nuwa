/**
 * @file Spectrum.tsx
 * @description 语音录入实时音频频谱可视化组件（模块职责：将 Web Audio `AnalyserNode` 频域能量或原生桥接归一化音量映射为按人声对数频段分布的动态律动柱状图）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`ChatInput.tsx`（移动端或手表模式下处于 `recording` 录音状态时替代文本输入区展示）。
 * - 下游依赖：`ResizeObserver`（自适应容器宽度计算柱数）与 `requestAnimationFrame` 逐帧渲染循环。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 性能约束：仅在容器尺寸变化改变柱数 `count` 时触发 React 状态更新；60fps 律动循环直接写 DOM `style.transform = scaleY(...)`，零 React 虚拟 DOM 重绘开销。
 * - 声学平滑：覆盖 100Hz-4000Hz 人声核心频段，叠加 +4dB/Octave 高频倾斜补偿、相邻柱空间平滑及快起慢落（0.8 / 0.35）包络滤波；当原生识别无 `AnalyserNode` 时自动回退至 `getLevel()` 正弦波纹合成模式。
 * - 标记 `aria-hidden` 避免屏幕阅读器检索纯视觉装饰柱节点。
 */
import { useEffect, useRef, useState } from 'react'
import styles from './Spectrum.module.css'

/** 与设计稿一致：2px 宽、3px 间距，静止 5px，最高 36px */
const BAR_WIDTH = 2
const BAR_GAP = 3
const BAR_MIN = 5
const BAR_MAX = 36
const MAX_BARS = 60
/** 人声频段，按对数分布到各柱 */
const FREQ_LOW = 100
const FREQ_HIGH = 4000
/** 低于底噪不起跳，避免环境噪声让柱子常亮 */
const DB_FLOOR = -80
const DB_CEIL = -25

/** 人声高频能量自然衰减，按倍频程补偿，避免右侧常年贴底 */
const TILT_DB_PER_OCTAVE = 4

/**
 * 录音中的实时频谱：从左到右依次是低频到高频，按对数分段。
 * 每帧直接改 transform，不触发 React 渲染。
 */
export const Spectrum = ({
  getAnalyser,
  getLevel,
}: {
  getAnalyser: () => AnalyserNode | null
  getLevel?: () => number
}) => {
  const rootRef = useRef<HTMLDivElement>(null)
  const [count, setCount] = useState(0)

  // 按容器宽度决定柱数
  useEffect(() => {
    const root = rootRef.current
    if (!root) {
      return
    }
    const observer = new ResizeObserver(([entry]) => {
      const fit = Math.floor((entry.contentRect.width + BAR_GAP) / (BAR_WIDTH + BAR_GAP))
      setCount(Math.min(MAX_BARS, fit))
    })
    observer.observe(root)
    return () => observer.disconnect()
  }, [])

  useEffect(() => {
    const root = rootRef.current
    if (!root || count < 1) {
      return
    }
    const bars = Array.from(root.children) as HTMLElement[]
    const levels = new Float32Array(count)
    const targets = new Float32Array(count)
    const tilts = new Float32Array(count)
    for (let index = 0; index < count; index += 1) {
      tilts[index] = TILT_DB_PER_OCTAVE * Math.log2(FREQ_HIGH / FREQ_LOW) * (index / count)
    }
    let data = new Float32Array(0)
    let ranges: Range[] = []
    let rangeKey = ''
    let frame = 0

    const draw = () => {
      frame = requestAnimationFrame(draw)
      const analyser = getAnalyser()
      const liveLevel = !analyser && getLevel ? Math.min(1, Math.max(0, getLevel())) : 0
      const now = !analyser && getLevel ? performance.now() : 0
      if (analyser) {
        if (data.length !== analyser.frequencyBinCount) {
          data = new Float32Array(analyser.frequencyBinCount)
        }
        const key = `${analyser.context.sampleRate}:${analyser.fftSize}`
        if (key !== rangeKey) {
          rangeKey = key
          ranges = buildRanges(count, analyser.context.sampleRate / analyser.fftSize, data.length)
        }
        analyser.getFloatFrequencyData(data)
      }
      for (let index = 0; index < count; index += 1) {
        let target = 0
        if (analyser) {
          const { from, to, center } = ranges[index]
          let peak = -Infinity
          if (to - from <= 1) {
            // 频段窄于一个 bin：在相邻 bin 之间线性插值，避免低频几根柱子完全同步
            const base = Math.min(data.length - 2, Math.floor(center))
            const weight = center - base
            peak = data[base] * (1 - weight) + data[base + 1] * weight
          } else {
            for (let bin = from; bin < to; bin += 1) {
              peak = Math.max(peak, data[bin])
            }
          }
          const db = peak + tilts[index]
          target = Math.min(1, Math.max(0, (db - DB_FLOOR) / (DB_CEIL - DB_FLOOR)))
        } else if (getLevel) {
          const centerWeight = 0.45 + 0.55 * Math.sin((index / Math.max(1, count - 1)) * Math.PI)
          const ripple = 0.75 + 0.25 * Math.sin(now / 90 + index * 0.45)
          target = Math.min(1, Math.max(0, liveLevel * centerWeight * ripple))
        }
        targets[index] = target
      }
      for (let index = 0; index < count; index += 1) {
        // 和相邻频段做加权平均，填平谐波之间的空隙
        const prev = targets[Math.max(0, index - 1)]
        const next = targets[Math.min(count - 1, index + 1)]
        const target = (prev + targets[index] * 2 + next) / 4
        // 起几乎即时，落稍缓，避免闪烁又不拖尾
        levels[index] += (target - levels[index]) * (target > levels[index] ? 0.8 : 0.35)
        const height = BAR_MIN + (BAR_MAX - BAR_MIN) * levels[index]
        bars[index].style.transform = `scaleY(${height / BAR_MIN})`
      }
    }

    frame = requestAnimationFrame(draw)
    return () => cancelAnimationFrame(frame)
  }, [count, getAnalyser, getLevel])

  return (
    <div ref={rootRef} className={styles.spectrum} aria-hidden>
      {Array.from({ length: count }, (_, index) => (
        <span key={index} className={styles.bar} />
      ))}
    </div>
  )
}

/** 单个频谱柱对应的 FFT 频域索引区间与几何中心频点位置 */
type Range = { from: number; to: number; center: number }

/** 把 [FREQ_LOW, FREQ_HIGH] 按对数切成 n 段，返回每段的 bin 区间及中心位置（以 bin 为单位） */
const buildRanges = (n: number, binWidth: number, binCount: number) => {
  const ranges: Range[] = []
  const ratio = FREQ_HIGH / FREQ_LOW
  for (let index = 0; index < n; index += 1) {
    const low = FREQ_LOW * ratio ** (index / n)
    const high = FREQ_LOW * ratio ** ((index + 1) / n)
    const from = Math.min(binCount - 1, Math.floor(low / binWidth))
    const to = Math.min(binCount, Math.max(from + 1, Math.ceil(high / binWidth)))
    ranges.push({ from, to, center: Math.sqrt(low * high) / binWidth })
  }
  return ranges
}
