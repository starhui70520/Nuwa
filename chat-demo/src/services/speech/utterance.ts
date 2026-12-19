/**
 * @fileoverview 原生 TTS 异步朗读会话 ID 绑定与乱序状态事件门控器（Utterance Gate）。
 *
 * 模块职责：
 * - 解决 Capacitor 原生桥接中 `dsapp:tts-state` 全局窗口广播可能早于 `speakText()` Promise 返回 `utteranceId` 到达的竞态时序问题；
 * - 在 `bind(id)` 完成前有界缓存最多 16 条候选状态，绑定后精确回放归属当前会话的最新状态并过滤其他旧会话噪声，进入终态（`done` / `error`）后永久封门。
 *
 * 调用链与依赖：
 * - 上游：`./readAloud.ts`（Android / iOS 原生 TTS 朗读控制分支）；
 * - 下游：无外部依赖。
 *
 * 核心约束：
 * - 未绑定前缓冲池上限固定为 16 条（FIFO 淘汰最旧项），防止异常广播导致内存无限增长。
 */
type UtteranceState = 'playing' | 'done' | 'error'

/** 原生端可能先发状态事件再返回 utteranceId。只接受已确认属于本次朗读的事件。 */
export const createUtteranceGate = (apply: (state: UtteranceState) => void) => {
  let selected: string | undefined
  let finished = false
  const buffered = new Map<string, UtteranceState>()
  const receive = (detail?: { id?: string; state?: string }) => {
    const { id, state } = detail ?? {}
    if (!id || finished || (state !== 'playing' && state !== 'done' && state !== 'error')) {
      return
    }
    if (!selected) {
      if (buffered.size >= 16) {
        const oldest = buffered.keys().next().value
        if (oldest) {
          buffered.delete(oldest)
        }
      }
      buffered.set(id, state)
    } else if (id === selected) {
      finished = state === 'done' || state === 'error'
      apply(state)
    }
  }
  return {
    receive,
    bind(id: string) {
      selected = id
      const state = buffered.get(id)
      buffered.clear()
      receive({ id, state })
    },
  }
}
