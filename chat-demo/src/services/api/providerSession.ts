/**
 * 模块职责：在途 API 请求的渠道与账号归属一致性比较及自动中止看门狗。
 * 调用链与依赖：依赖 `services/settings.ts`；被 `api/balance.ts`、`api/client.ts`、`services/attachments.ts` 及聊天发送调度器用于监听账号切换并阻断跨渠道污染。
 * 核心约束：
 * - `sameActiveProvider` 仅比对认证模式（`authMode`）、账号世代（`rcGeneration`）、用户 ID、服务端端点与生效密钥；切换主题、字号、模型名或无关非活跃凭据刷新不会误杀在途请求；
 * - `watchActiveProvider` 一旦检测到渠道发生过任何偏离（`changed = true`），立即 `controller.abort()`，即便请求结束前用户又切回原账号也返回 `false`，严防旧响应污染新状态。
 */
import { useSettings } from '../settings.js'

type Settings = ReturnType<typeof useSettings.getState>

/** 仅在内存中比较当前渠道和归属。主题、模型选择或无关账号刷新不会使在途请求失效。 */
export const sameActiveProvider = (a: Settings, b: Settings): boolean => {
  if (a.authMode !== b.authMode) {
    return false
  }
  if (a.authMode === 'rankai-free') {
    return (
      a.rcGeneration === b.rcGeneration &&
      a.rcUser?.id === b.rcUser?.id &&
      a.rcRankaiApiKey === b.rcRankaiApiKey
    )
  }
  if (a.authMode === 'deepseek-account') {
    return a.dshToken === b.dshToken
  }
  if (a.authMode === 'signed-out') {
    return true
  }
  return a.apiProtocol === b.apiProtocol && a.apiBaseUrl === b.apiBaseUrl && a.apiKey === b.apiKey
}

/** 切换账号或渠道时停止旧请求，即使随后切回也不能继续写新渠道的能力缓存或刷新新账户余额。 */
export const watchActiveProvider = (controller: AbortController) => {
  const owner = useSettings.getState()
  let changed = false
  const unsubscribe = useSettings.subscribe((current) => {
    if (!sameActiveProvider(owner, current)) {
      changed = true
      controller.abort()
    }
  })
  return () => {
    unsubscribe()
    return !changed
  }
}
