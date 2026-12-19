/**
 * 模块职责：将助手消息（`AssistantMessage`）的结构化错误、连接中断、内容安全拒绝（`refusal`）及导入归档模板片段映射为气泡底部统一提示模型（`Notice`）。
 * 调用链与依赖：被消息气泡组件渲染助手回复状态时调用；依赖 `i18n/index.ts` 与 `api/errors.ts` 的 `classifyStatus`。
 * 核心约束：
 * - 优先翻译结构化 `localMessage.key`（经 `isTranslationKey` 校验通过后），对旧版或外部导入无法识别的 key 回退展示持久化时的 `error.message` 原文；
 * - 401 鉴权失败与 402 余额不足自动附带快捷恢复动作（`action: 'apiKey' | 'topUp'`）；
 * - `stopReason === 'refusal'` 或正常状态的 `TEMPLATE_RESPONSE` 设置 `presentation: 'response'` 按普通答复气泡样式渲染，其余错误态按红色警示条渲染。
 */
import { isTranslationKey, translate } from '../../i18n/index.js'
import { classifyStatus } from '../api/errors.js'
import type { AssistantMessage } from './types.js'

/** 助手回复异常、拒绝或服务端模板答复的界面展示描述对象。 */
export type Notice = {
  text: string
  /** 模板答复使用正文样式；其余统一为红色错误提示。 */
  presentation?: 'response'
  /** 需要用户处理的问题附带的操作 */
  action?: 'apiKey' | 'topUp'
}

const getTemplateText = (reply: AssistantMessage) =>
  reply.blocks
    .map((block) => (block.type === 'text' && block.isTemplate ? block.text : ''))
    .join('')

/** 回复出错或未正常结束时展示的提示 */
export const describeReply = (reply: AssistantMessage): Notice | null => {
  if (reply.status === 'error' && reply.error) {
    const { kind, status, localMessage } = reply.error
    // 导入的历史可能来自不同版本；不识别的文案沿用保存时的原文。
    const message =
      localMessage && isTranslationKey(localMessage.key)
        ? translate(localMessage.key, localMessage.params)
        : reply.error.message
    // 历史补传错误刷新后仍需说明原因，恢复沿用附件卡片或重新生成。
    if (kind === 'upload') {
      const condition = classifyStatus(status)
      if (condition === 'unauthorized') {
        return { text: message || translate('replyInvalidApiKey'), action: 'apiKey' }
      }
      if (condition === 'insufficientBalance') {
        return { text: message || translate('replyInsufficientBalance'), action: 'topUp' }
      }
      if (message) {
        return { text: message }
      }
      return {
        text:
          status !== undefined
            ? translate('uploadFailedWithStatusOnly', { status: String(status) })
            : translate('uploadFileStatusFailed'),
      }
    }
    if (kind === 'network') {
      return { text: translate('commonNetworkErrorToast') }
    }
    if (kind === 'interrupted') {
      return { text: message || translate('replyInterrupted') }
    }
    switch (classifyStatus(status)) {
      case 'unauthorized':
        return { text: translate('replyInvalidApiKey'), action: 'apiKey' }
      case 'insufficientBalance':
        return { text: translate('replyInsufficientBalance'), action: 'topUp' }
      case 'rateLimited':
        return { text: translate('replyRateLimited') }
      case 'serverBusy':
        return { text: translate('completionServerBusyToast') }
      default:
        if (message) {
          return { text: message }
        }
        if (status !== undefined) {
          return { text: translate('replyHttpFailed', { status: String(status) }) }
        }
        return kind === 'protocol' ? { text: translate('replyProtocolError') } : null
    }
  }
  const template = getTemplateText(reply)
  // 归档不带结构化错误，错误文案保存在模板中，仍按错误提示展示。
  if (reply.status === 'error' && template) {
    return { text: template }
  }
  if (reply.stopReason === 'refusal') {
    // 导入的拒绝回复优先展示归档中的模板，普通正文仍不可展示。
    return { text: template || translate('replyRefused'), presentation: 'response' }
  }
  if (template) {
    return { text: template, presentation: 'response' }
  }
  return null
}
