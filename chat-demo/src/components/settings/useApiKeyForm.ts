/**
 * @file useApiKeyForm.ts
 * @description API 服务提供商草稿隔离与密钥在线探活验证表单钩子（模块职责：在本地草稿态编辑 API 协议、Base URL 与模型名而不污染当前线上生效配置，提交时发起可中止的在线密钥验证，通过后才原子写回全局设置）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`OnboardingScreen.tsx`（首次接入引导页的 DeepSeek Key / 第三方接口表单）与 `ApiKeyField.tsx`（`useApiKeyEditor` 设置页账号管理编辑器）。
 * - 下游依赖：`verifyApiKey` / `ApiError`（`services/api/client.js`）、`classifyApiError`、`watchActiveProvider`（监听全局活跃服务商切换以中止过期验证）、`saveVerifiedApiKey` / `useSettings` 与 `useTranslate`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 草稿与线上密钥强隔离：用户修改未保存的 `apiBaseUrl` / `apiProtocol` 仅存于组件 `draft` 中，绝不会导致后台定时余额轮询或语音请求将旧线上 API Key 泄露给尚未确认的新第三方地址；且一旦协议或地址改动立即清空输入框中的待填密钥。
 * - 竞态与卸载清理：通过 `AbortController` + `watchActiveProvider` 双重守卫，若验证途中组件卸载、用户继续修改配置或后台切换了其他账号模式，验证结果将被静默丢弃而不覆盖新状态。
 */
import { useEffect, useRef, useState } from 'react'
import { ApiError, verifyApiKey } from '../../services/api/client.js'
import { classifyApiError } from '../../services/api/errors.js'
import {
  saveVerifiedApiKey,
  useSettings,
  type ApiProvider,
  type ApiProtocol,
} from '../../services/settings.js'
import { watchActiveProvider } from '../../services/api/providerSession.js'
import { useTranslate } from '../../i18n/index.js'

/** Keep the edited address away from the live key, including background balance and audio requests. */
export const useApiKeyForm = (onSaved?: () => void) => {
  const t = useTranslate()
  const savedProtocol = useSettings((state) => state.apiProtocol)
  const savedBase = useSettings((state) => state.apiBaseUrl)
  const savedModel = useSettings((state) => state.apiModel)
  const [draft, setDraft] = useState<ApiProvider | null>(null)
  const provider = draft ?? { apiProtocol: savedProtocol, apiBaseUrl: savedBase, apiModel: savedModel }
  const bindingChanged = provider.apiProtocol !== savedProtocol || provider.apiBaseUrl.trim() !== savedBase
  const pending = useRef<AbortController | null>(null)
  useEffect(() => () => pending.current?.abort(), [])
  const [value, setValue] = useState('')
  const [verifying, setVerifying] = useState(false)
  const [failure, setFailure] = useState<{ cause: unknown } | null>(null)
  const cause = failure?.cause
  const error =
    failure === null
      ? null
      : classifyApiError(cause) === 'unauthorized'
        ? t('apiKeyInvalid')
        : classifyApiError(cause) === 'network'
          ? t('commonNetworkErrorToast')
          : t('apiKeyVerificationFailed', {
              message:
                cause instanceof ApiError && cause.localMessage
                  ? t(cause.localMessage.key, cause.localMessage.params)
                  : cause instanceof Error
                    ? cause.message
                    : String(cause),
            })

  const edit = (patch: Partial<ApiProvider>) => {
    pending.current?.abort()
    setFailure(null)
    if ('apiProtocol' in patch || 'apiBaseUrl' in patch) {setValue('')}
    setDraft((previous) => ({ ...(previous ?? provider), ...patch }))
  }
  const setApiProtocol = (apiProtocol: ApiProtocol) => edit({ apiProtocol })
  const setApiBaseUrl = (apiBaseUrl: string) => edit({ apiBaseUrl })
  const setApiModel = (apiModel: string) => edit({ apiModel })
  const reset = () => {
    pending.current?.abort()
    setDraft(null)
    setValue('')
    setFailure(null)
  }
  const submit = async () => {
    const apiKey = value.trim()
    if (!apiKey || pending.current) {
      return
    }
    const destination = { ...provider, apiBaseUrl: provider.apiBaseUrl.trim() }
    const controller = new AbortController()
    pending.current = controller
    const release = watchActiveProvider(controller)
    setVerifying(true)
    setFailure(null)
    try {
      await verifyApiKey(apiKey, controller.signal, destination)
      if (!release() || controller.signal.aborted) {return}
      saveVerifiedApiKey(apiKey, destination)
      reset()
      onSaved?.()
    } catch (e) {
      if (!controller.signal.aborted) {setFailure({ cause: e })}
    } finally {
      release()
      pending.current = null
      setVerifying(false)
    }
  }

  return {
    value, setValue, verifying, error, submit, reset, bindingChanged,
    ...provider, setApiProtocol, setApiBaseUrl, setApiModel,
  }
}
