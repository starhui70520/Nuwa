/**
 * @file ReadingBars.tsx
 * @description 语音朗读按钮 `loading` / `playing` 双态四柱声波动画组件（模块职责：在 16x16 SVG 视口中渲染加载扫光蒙层或 SMIL 错峰律动音频条，并严格响应系统减弱动态效果偏好）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`ReadAloudButton.tsx`（当该条消息处于 `loading` 或 `playing` 状态时替代静态扬声器图标）。
 * - 下游依赖：浏览器 SVG SMIL `<animate>` 引擎、`matchMedia('(prefers-reduced-motion: reduce)')` 与 `ReadingBars.module.css`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 跨浏览器时间轴兼容：`<svg>` 在 `loading` 与 `playing` 切换时保持同一 DOM 实例不断开时间轴，挂载后显式调用 `unpauseAnimations()` 兼容 WebKit 初始暂停特性。
 * - 无障碍动效降级：开启系统 `prefers-reduced-motion: reduce` 时停用无限循环 SMIL 动画，改用错落有致的静态高度帧（`STATIC_PLAYING_HEIGHTS`），并标记 `aria-hidden="true"`。
 */

import { Fragment, useEffect, useRef, useState } from 'react'
import clsx from 'clsx'

import styles from './ReadingBars.module.css'

/** 条宽 2、间距 2，总宽 14 在 16 视口内居中 */
const BAR_XS = [1, 5, 9, 13]

/** 相邻条相位滞后 0.25 周期（0.4s），波从左往右传；begin 相对常驻时间容器解析，差值定错峰 */
const WAVE_BEGINS = ['0s', '-1.2s', '-0.8s', '-0.4s']

/** reduced-motion 的静态帧（换算到 4–14 档） */
const STATIC_PLAYING_HEIGHTS = [7, 14, 4, 10]

/** ease-in-out 的 cubic-bezier */
const EASE_IN_OUT = '0.42 0 0.58 1'

/** loading 扫光蒙层逐条一份高斯 keyframes（峰对齐条的几何位置），见 module.css */
const SWEEP_CLASSES = [styles.sweep1, styles.sweep2, styles.sweep3, styles.sweep4]

/** 朗读状态四柱动态声波 SVG 组件 */
export function ReadingBars({ mode }: { mode: 'loading' | 'playing' }) {
  const reducedMotion = usePrefersReducedMotion()
  const playing = mode === 'playing'

  const svgRef = useRef<SVGSVGElement>(null)
  useEffect(() => {
    // 显式启动 SMIL 时间轴，支持容器初始处于暂停状态的 WebKit。
    svgRef.current?.unpauseAnimations()
  }, [])

  return (
    <svg
      ref={svgRef}
      className={clsx(styles.bars, playing ? styles.playing : styles.loading)}
      width="16"
      height="16"
      viewBox="0 0 16 16"
      aria-hidden="true"
    >
      {BAR_XS.map((x, index) => {
        const height = playing ? (reducedMotion ? STATIC_PLAYING_HEIGHTS[index] : 14) : 4
        const y = (16 - height) / 2
        return (
          <Fragment key={index}>
            <rect className={styles.bar} x={x} y={y} width={2} height={height} rx={1}>
              {playing && !reducedMotion && (
                // height 与 y 同 spline 同 begin：都是条高的仿射函数，逐帧严格同步，竖向恒居中
                <>
                  <animate
                    attributeName="height"
                    values="14;4;14"
                    keyTimes="0;0.5;1"
                    calcMode="spline"
                    keySplines={`${EASE_IN_OUT};${EASE_IN_OUT}`}
                    dur="1.6s"
                    begin={WAVE_BEGINS[index]}
                    repeatCount="indefinite"
                  />
                  <animate
                    attributeName="y"
                    values="1;6;1"
                    keyTimes="0;0.5;1"
                    calcMode="spline"
                    keySplines={`${EASE_IN_OUT};${EASE_IN_OUT}`}
                    dur="1.6s"
                    begin={WAVE_BEGINS[index]}
                    repeatCount="indefinite"
                  />
                </>
              )}
            </rect>
            {!playing && (
              // 扫光蒙层：黑 rect 盖在条上，fill-opacity 走逐条高斯 keyframes
              <rect
                className={clsx(styles.sweep, SWEEP_CLASSES[index])}
                x={x}
                y={y}
                width={2}
                height={height}
                rx={1}
              />
            )}
          </Fragment>
        )
      })}
    </svg>
  )
}

/** 系统减弱动画偏好媒体查询表达式 */
const REDUCED_MOTION_QUERY = '(prefers-reduced-motion: reduce)'

/** 订阅用户系统级 `prefers-reduced-motion` 无障碍减弱动画偏好的内部钩子 */
function usePrefersReducedMotion() {
  const [reduced, setReduced] = useState(() => window.matchMedia(REDUCED_MOTION_QUERY).matches)
  useEffect(() => {
    const queryList = window.matchMedia(REDUCED_MOTION_QUERY)
    const listener = ({ matches }: { matches: boolean }) => setReduced(matches)
    // addListener 支持 iOS 12 的 MediaQueryList。
    queryList.addListener(listener)
    return () => queryList.removeListener(listener)
  }, [])
  return reduced
}
