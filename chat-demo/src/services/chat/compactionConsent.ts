/**
 * 模块职责：第三方渠道对话外发至内置 RankAI 免费压缩服务的隐私授权范围绑定、单次临时许可与账号切换实时吊销看门狗。
 * 调用链与依赖：被 `api/client.ts`（`streamRankAICompaction` 出口闸门）、`chat/compactionCoordinator.ts` 及压缩授权确认弹窗调用；依赖 `api/credentialTag.ts` 与 `services/settings.ts`。
 * 核心约束：
 * - 用户直接使用 RankAI 免费账号（`isUsingRankAIFree`）时数据本就发往 RankAI，默认免额外确认；使用 DeepSeek 账号或自定义 API Key 渠道时，外发压缩前必须获得绑定当前精确渠道指纹（`compactionScope`）的持久授权或绑定当前 `AbortSignal` 的单次授权（`approvals` WeakMap）；
 * - 用户切换账号、协议、BaseURL 或关闭授权开关的瞬间，`watchCompactionConsent` 立即触发 `controller.abort()` 中断所有在途压缩分块请求。
 */
import { shortHash } from '../api/credentialTag.js'
import {
  getActiveSecret,
  hasActiveCredential,
  isCurrentProvider,
  isUsingRankAIFree,
  setPlatformCompactionScope,
  useSettings,
} from '../settings.js'

type State = ReturnType<typeof useSettings.getState>

/** 平台只承担压缩费用。用户切换渠道、账号或端点后不能沿用其他渠道的授权。 */
export const compactionScope = (state: State = useSettings.getState()): string | null => {
  if (!hasActiveCredential(state)) {
    return null
  }
  if (isUsingRankAIFree(state)) {
    return 'rankai:' + state.rcGeneration
  }
  const endpoint =
    state.authMode === 'api-key'
      ? [state.apiProtocol, state.apiBaseUrl.trim().replace(/\/+$/, '')]
      : []
  const owner = [state.authMode, ...endpoint, state.rcUser?.id, getActiveSecret(state)]
  return shortHash(JSON.stringify(owner)) + shortHash(JSON.stringify(owner.reverse()))
}

/** 判断当前生效渠道执行上下文压缩前是否需要向用户展示跨平台数据外发隐私授权提示。 */
export const needsCompactionConsent = (state: State = useSettings.getState()): boolean =>
  !isUsingRankAIFree(state)

/** 判断当前生效渠道是否已具备后台自动上下文压缩的外发许可。 */
export const mayAutoCompact = (state: State = useSettings.getState()): boolean =>
  isUsingRankAIFree(state) ||
  Boolean(state.platformCompactionScope && compactionScope(state) === state.platformCompactionScope)

/** 开启或撤销当前生效渠道对 RankAI 代付压缩服务的持久外发授权。 */
export const setPlatformCompactionEnabled = (enabled: boolean) =>
  setPlatformCompactionScope(enabled ? compactionScope() : null)

// 手动确认只授权这一次压缩（包括同一批次的分段、重试），不改变后台外发开关。
const approvals = new WeakMap<AbortSignal, string>()

/** 压缩请求出口闸门：校验请求未中止、当前渠道未发生并发切换，且已持有持久授权或本次 `AbortSignal` 单次授权。 */
export const canSendCompaction = (signal: AbortSignal): boolean =>
  !signal.aborted && isCurrentProvider() &&
  (mayAutoCompact() || approvals.get(signal) === compactionScope())

/** 绑定单次压缩授权并持续监听设置变化，一旦渠道或授权失效立即中止 `controller`。 */
export const watchCompactionConsent = (controller: AbortController, approvedScope?: string) => {
  const scope = compactionScope()
  if (approvedScope && approvedScope === scope) {
    approvals.set(controller.signal, approvedScope)
  }
  const check = () => {
    if (!scope || scope !== compactionScope() || !canSendCompaction(controller.signal)) {
      controller.abort()
    }
  }
  check()
  const unsubscribe = useSettings.subscribe(check)
  return () => {
    approvals.delete(controller.signal)
    unsubscribe()
  }
}
