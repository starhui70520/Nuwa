/**
 * 模块职责：定义模型回复与附件上传失败的持久化错误模型（`NativeReplyFailure`），并将其转换为双语可读提示文案与快捷修复动作（更换 API Key / 充值）。
 * 调用链与依赖：上游由请求异常捕获层构造 `NativeReplyFailure`，由 `NativeChatStorage.ets` 校验持久化，并由消息气泡错误横幅调用 `describeNativeReplyFailure` 与 `nativeRefusalText` 渲染；下游仅依赖 `NativeLocation.ets`。
 * 核心约束：错误详情在存储层限长 512 字符且脱敏；HTTP 401 自动关联 `'api-key'` 引导动作，HTTP 402 自动关联 `'top-up'` 充值引导动作。
 */
import { NativeLocale } from './NativeLocation';

/** 持久化校验和上传、回复错误构造使用同一详情上限。 */
export const NATIVE_FAILURE_DETAIL_MAX_CHARS = 512;

/** 助手消息失败大类：网络中断、附件上传失败、模型响应错误、不支持或损坏的图片格式。 */
export type NativeReplyFailureKind = 'network' | 'upload' | 'response' | 'unsupported-image';

/** 单个上传失败附件的错误详情与可重试标记。 */
export interface NativeFailedUpload {
  id: string;
  detail: string;
  retryable: boolean;
  status?: number;
}

/** 绑定在助手消息上的结构化回复失败记录。 */
export interface NativeReplyFailure {
  kind: NativeReplyFailureKind;
  detail: string;
  status?: number;
  uploadFiles?: NativeFailedUpload[];
}

/** 面向 UI 错误提示条展示的本地化文案及可选快捷操作标识。 */
export interface NativeReplyNotice {
  text: string;
  action?: 'api-key' | 'top-up';
}

/** 返回模型因内容安全策略拒答（`stopReason === 'refusal'`）且无正文时的标准兜底回复文案。 */
export function nativeRefusalText(locale: NativeLocale): string {
  return locale === 'en-US' ? "Sorry, that's beyond my current scope. Let's talk about something else." :
    '你好，这个问题我暂时无法回答，让我们换个话题再聊聊吧。';
}

/** 将结构化的 `NativeReplyFailure` 映射为符合当前语言的提示文本及关联修复操作。 */
export function describeNativeReplyFailure(failure: NativeReplyFailure, locale: NativeLocale): NativeReplyNotice {
  const english = locale === 'en-US';
  switch (failure.kind) {
    case 'network':
      return { text: english ? 'Network Error. Please check your network status.' : '网络异常，请检查你的网络状况' };
    case 'upload': {
      const text = failure.detail || (english ? 'Upload failed' : '上传失败');
      if (failure.status === 401) {
        return { text, action: 'api-key' };
      }
      if (failure.status === 402) {
        return { text, action: 'top-up' };
      }
      return { text };
    }
    case 'unsupported-image':
      return {
        text: english ? 'Unsupported or corrupted image format. Use JPG, PNG, or WebP and try again.' :
          '图片格式不受支持或已损坏，请换用 JPG、PNG 或 WebP 图片后重试',
      };
  }
  switch (failure.status) {
    case 401:
      return {
        text: english ? 'The API Key is invalid or has been deleted. Please replace it and try again.' :
          'API Key 无效或已被删除，请更换后重试', action: 'api-key',
      };
    case 402:
      return {
        text: english ? 'Insufficient account balance. Please top up and try again.' : '账户余额不足，请充值后重试',
        action: 'top-up',
      };
    case 429:
      return { text: english ? 'Too many requests. Please try again later.' : '请求过于频繁，请稍后再试' };
  }
  if ((failure.status ?? 0) >= 500) {
    return { text: english ? 'Server busy, please try again later.' : '服务器繁忙，请稍后再试' };
  }
  return { text: failure.detail };
}
