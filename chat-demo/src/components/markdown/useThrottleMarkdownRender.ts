/**
 * @file useThrottleMarkdownRender.ts
 * @description 基于真实渲染耗时的自适应 Markdown 流式节流钩子（模块职责：动态测量每次 React 提交耗时，按设备性能档位成倍推迟下一次 AST 重解析窗口，防止超长回复流式渲染占满主线程）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`Markdown.tsx`（传入流式增长的 `content` 与 `loading` 开关）。
 * - 下游依赖：`isLowPerfDevice`（`app/devicePerf.js` 低性能设备探测）与 `performance.now()` 高精度时钟。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 动态退避算法：每次 `output` 提交进 `useEffect` 后计算 `elapsed = now - startRef.current`，下次更新最早允许在 `elapsed * rate`（常规设备 2 倍，低端设备 3 倍且至少 64ms，封顶 `MAX_WAIT = 2000ms`）之后执行。
 * - 终态零延迟：一旦流式结束（`enable === false`），绕过内部定时状态直接同步返回完整 `content`，确保最后一帧正文立即落盘呈现。
 */
import { useEffect, useRef, useState } from 'react'
import { isLowPerfDevice } from '../../app/devicePerf.js'

/** 两次更新的最长间隔 */
const MAX_WAIT = 2000
/** 上次渲染耗时的倍数，过了这段时间才允许下次更新 */
const NORMAL_TIME_CONSUMING_RATE = 2
const LOW_PERF_TIME_CONSUMING_RATE = 3
const LOW_PERF_MIN_WAIT = 64

/**
 * 流式过程中按渲染耗时节流 Markdown 内容的更新：
 * 更新输出时记录开始时间，提交后按耗时 × 倍率（低性能设备增加最小下限，不超过 MAX_WAIT）
 * 算出下次允许更新的时间点；新内容在到期时更新，连续输入合并为最新内容。
 * 关闭节流时直接返回最新内容。
 */
export const useThrottleMarkdownRender = (content: string, enable: boolean) => {
  // 首次渲染从挂载时开始计时
  const startRef = useRef(performance.now())
  const updatableAtRef = useRef(0)
  const [output, setOutput] = useState(content)

  useEffect(() => {
    const now = performance.now()
    const lowPerf = isLowPerfDevice()
    const rate = lowPerf ? LOW_PERF_TIME_CONSUMING_RATE : NORMAL_TIME_CONSUMING_RATE
    const minWait = lowPerf ? LOW_PERF_MIN_WAIT : 0
    const nextDelay = Math.max(minWait, Math.min(MAX_WAIT, (now - startRef.current) * rate))
    updatableAtRef.current = now + nextDelay
  }, [output])

  useEffect(() => {
    if (!enable) {
      return
    }
    const update = () => {
      startRef.current = performance.now()
      setOutput(content)
    }
    const delay = updatableAtRef.current - performance.now()
    if (delay <= 0) {
      update()
      return
    }
    const timer = setTimeout(update, delay)
    return () => clearTimeout(timer)
  }, [content, enable])

  return enable ? output : content
}
