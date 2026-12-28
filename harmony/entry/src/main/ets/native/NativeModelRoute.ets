/**
 * 模块职责：集中仲裁当前激活的 AI 模型通道配置（RankAI 托管免费通道 / DeepSeek 官方账号 / 自配第三方 API Key）及后台辅助特性（自动压缩、自动提炼角色记忆、日期位置提醒）的跨渠道授权绑定边界。
 * 调用链与依赖：上游由聊天流编排器（`NativeReplyStream.ets`）、设置页、记忆压缩与角色工作室调用；下游依赖 `NativeCredentialBoundary.ets`、`NativeApiCredential.ets`、`NativeChatClient.ets` 与 `NativeSettings.ets`。
 * 核心约束：
 * 1. 凭据通道绝对隔离：任何时候严禁将 `accountToken` 与另一渠道的 `apiKey` 混用组装进同一份 `NativeChatConfig`。
 * 2. 渠道变更重置授权：每当切换账号、密钥或网关地址时 `attachmentBinding` 均会轮换；自动压缩、角色自动记忆（付费自配 API）与第三方渠道的地理位置提醒必须与当前 `attachmentBinding` 精确匹配才允许生效，杜绝静默向新第三方端点发送用户上下文或位置。
 */
import { normalizedNativeOutputTokens } from './NativeOutputTokens';
import { secureNativeKeyEndpoint } from './NativeCredentialBoundary';
import { allowsKeylessNativeApi } from './NativeApiCredential';
import { isRankAINativeHost, NativeChatClient, NativeChatConfig, NativeModelError } from './NativeChatClient';
import type { NativeAuthMode, NativeSettings } from './NativeSettings';

export const NATIVE_RANKAI_TITLE_MODEL: string = 'MiniCPM-V-4.7-35B-A3B';
const NATIVE_RANKAI_FALLBACK_MODEL: string = 'deepseek-v4.1-flash';

/** 判断当前设置中保存的自配 API 渠道是否凭据完整、绑定一致且满足 HTTPS（或局域网免密）传输要求。 */
export function savedNativeApiAvailable(settings: NativeSettings): boolean {
  return !settings.signedOut && !settings.apiBindingMismatch && !!settings.model.trim() && (settings.apiKey.trim() ?
    secureNativeKeyEndpoint(settings.baseUrl) : allowsKeylessNativeApi(settings.baseUrl, settings.protocol));
}

/** 校验组装后的模型请求配置是否具备发起调用所需的有效认证令牌或端点密钥。 */
export function canRequestNativeModel(config: NativeChatConfig): boolean {
  return !!config.accountToken || (!!config.baseUrl && !!config.model &&
    (!!config.apiKey || allowsKeylessNativeApi(config.baseUrl, config.protocol ?? 'openai')));
}

/**
 * 根据当前登录模式解析主对话与角色记忆使用的激活模型路由配置（未登录或凭据不可用时返回空配置）。
 */
// Chat and character memory always use the active channel. Compaction has its own explicit policy.
// Never combine an account token with an API key from a different channel.
export function activeNativeModelRoute(settings: NativeSettings, accountToken: string,
  managedKey: string, managedBase: string, managedModel: string,
  mode: NativeAuthMode = settings.authMode): NativeChatConfig {
  if (settings.signedOut || mode === 'unselected') return { baseUrl: '', model: '', apiKey: '' };
  const maxOutputTokens = normalizedNativeOutputTokens(settings.maxOutputTokens);
  if (mode === 'rankai-free') {
    return {
      baseUrl: managedBase, model: managedModel, apiKey: managedKey,
      protocol: 'openai', thinking: settings.thinking, search: settings.search, accountToken: '',
      maxOutputTokens: maxOutputTokens,
    };
  }
  if (mode === 'deepseek-account') {
    return {
      baseUrl: '', model: 'deepseek-flash', apiKey: '', accountToken: accountToken,
      protocol: 'anthropic', thinking: settings.thinking, search: settings.search,
      maxOutputTokens: maxOutputTokens,
    };
  }
  if (!savedNativeApiAvailable(settings)) return { baseUrl: '', model: '', apiKey: '' };
  return {
    baseUrl: settings.baseUrl.trim(), model: settings.model.trim(), apiKey: settings.apiKey.trim(),
    protocol: settings.protocol, thinking: settings.thinking, search: settings.search, accountToken: '',
    maxOutputTokens: maxOutputTokens,
  };
}

/** 基于主通道派生关闭深度思考、联网搜索与标题生成的轻量后台辅助任务路由配置。 */
export function nativeAuxiliaryRoute(active: NativeChatConfig, system?: string): NativeChatConfig {
  return {
    baseUrl: active.baseUrl, apiKey: active.apiKey, model: active.model, protocol: active.protocol,
    accountToken: active.accountToken, system: system, thinking: false, search: false,
    openAIIncludeThinking: false, omitExtended: true, requestTitle: false,
  };
}

/**
 * 解析标题生成候选路由列表：
 * - RankAI 渠道（`rankai-free` 及指向官方 RankAI 网关的 OpenAI API Key）优先请求 `MiniCPM-V-4.7-35B-A3B`，若返回 404/模型未开通则立即回退当前主模型；
 * - DeepSeek 账号及其他第三方 BYOK 严格保持当前激活模型。
 */
export function nativeTitleRouteCandidates(active: NativeChatConfig, system?: string): NativeChatConfig[] {
  const aux = nativeAuxiliaryRoute(active, system);
  const protocol = active.protocol ?? 'openai';
  const isRankAI = !active.accountToken && protocol === 'openai' && isRankAINativeHost(active.baseUrl);
  if (isRankAI && aux.model !== NATIVE_RANKAI_TITLE_MODEL) {
    const primary: NativeChatConfig = {
      baseUrl: aux.baseUrl,
      apiKey: aux.apiKey,
      model: NATIVE_RANKAI_TITLE_MODEL,
      protocol: aux.protocol,
      accountToken: aux.accountToken,
      system: aux.system,
      thinking: false,
      search: false,
      openAIIncludeThinking: false,
      omitExtended: true,
      requestTitle: false,
    };
    const fallback: NativeChatConfig = {
      baseUrl: aux.baseUrl,
      apiKey: aux.apiKey,
      model: aux.model || NATIVE_RANKAI_FALLBACK_MODEL,
      protocol: aux.protocol,
      accountToken: aux.accountToken,
      system: aux.system,
      thinking: false,
      search: false,
      openAIIncludeThinking: false,
      omitExtended: true,
      requestTitle: false,
    };
    return [primary, fallback];
  }
  return [aux];
}

/** 判断标题请求错误是否属于模型未开通/不存在（用于从 `MiniCPM-V-4.7-35B-A3B` 立即回退主模型）。 */
export function isNativeTitleModelUnavailableError(error: Error): boolean {
  const pattern = /model_not_available|model_not_found|not included in an active package|model\s+(?:is\s+)?not\s+(?:available|found|supported|allowed|enabled)|unknown\s+model|invalid\s+model|does not exist.*model|model.*does not exist/i;
  if (error instanceof NativeModelError) {
    if (error.status === 404) return true;
    if (error.status === 400 || error.status === 403 || error.status === 422) {
      return pattern.test(error.message);
    }
    return false;
  }
  return /HTTP\s+404/i.test(error.message) || pattern.test(error.message);
}

/** 判断当前渠道在开启后台角色记忆提炼等可能产生费用的辅助请求前是否需要绑定级显式授权。 */
// Changes of account, key or endpoint rotate attachmentBinding. Consent never transfers to a new route.
export function requiresNativeAuxiliaryConsent(settings: NativeSettings): boolean {
  return settings.authMode === 'api-key' && !allowsKeylessNativeApi(settings.baseUrl, settings.protocol);
}

/** 判断当前认证模式下开启自动上下文压缩是否需要针对当前凭据绑定的显式授权。 */
export function nativeCompactionNeedsConsent(settings: NativeSettings): boolean {
  return settings.authMode === 'api-key' || settings.authMode === 'deepseek-account';
}

/** 判断自动上下文压缩在当前账号/渠道绑定下是否已获有效授权并处于开启状态。 */
export function nativeAutomaticCompactionEnabled(settings: NativeSettings): boolean {
  return !settings.signedOut && settings.authMode !== 'unselected' && settings.autoCompactEnabled && (!nativeCompactionNeedsConsent(settings) ||
    (!!settings.attachmentBinding && settings.automaticCompactionBinding === settings.attachmentBinding));
}

/** 判断角色单聊自动提炼记忆在当前渠道绑定下是否已获有效授权。 */
export function nativeAutomaticMemoryEnabled(settings: NativeSettings): boolean {
  return !settings.signedOut && settings.authMode !== 'unselected' && (!requiresNativeAuxiliaryConsent(settings) ||
    (!!settings.attachmentBinding && settings.automaticMemoryBinding === settings.attachmentBinding));
}

/** 判断当前渠道是否允许随消息附带 `latest_reminder`（当前日期、星期与地理位置提示）。 */
// DeepSeek's native protocol already used latest_reminder. Extending date and
// place sharing to a new provider requires an explicit choice for that binding.
export function nativeLocationReminderEnabled(settings: NativeSettings): boolean {
  if (settings.signedOut || !settings.attachmentBinding) return false;
  if (settings.includeTimeContext === false) return false;
  if (settings.locationReminderBinding) return settings.locationReminderBinding === settings.attachmentBinding;
  return settings.authMode === 'deepseek-account' || (settings.authMode === 'api-key' &&
    settings.protocol === 'anthropic' && /^https:\/\/api\.deepseek\.com(?::443)?(?:\/|$)/i.test(settings.baseUrl.trim()));
}

/**
 * 判断当前设置下是否开启首轮自动生成对话标题：
 * - `'off'` 严格关闭；
 * - 未显式关闭（`'auto'` / `'on'` / 缺省）时，全渠道默认开启（含 RankAI 官方渠道、DeepSeek 账号与自定义 API Key）。
 */
export function nativeAutoGenerateTitleEnabled(settings?: NativeSettings): boolean {
  if (!settings) return false;
  if (settings.autoGenerateTitleMode === 'off') return false;
  return true;
}

export const NATIVE_CHAT_TITLE_SYSTEM_PROMPT: string =
  'You summarize the user\'s request into a single concise, descriptive chat title in the same language as the user\'s message (4 to 14 Chinese characters or 2 to 6 English words). Focus strictly on the user\'s intent, topic, or requirement. Output ONLY the plain title text without quotes, book-title marks, markdown, prefixes, or trailing punctuation.';

/** 构造发送首条消息时并行生成对话标题的轻量用户提示词（仅依据用户输入需求前 800 字，不依赖助手回复正文）。 */
export function buildNativeChatTitleUserPrompt(question: string): string {
  const q = question.trim().slice(0, 800);
  return `User request:\n${q}\n\nConcise title:`;
}

const NATIVE_TITLE_PLACEHOLDERS: string[] = ['新对话', '未命名对话', 'new chat', 'untitled', 'untitled chat'];

/** 清理模型返回的对话标题文本：剥离闭合/未闭合思考标签、Markdown 标题符、包裹引号、常见前缀及尾部标点，拒收通用占位标题，并限制最长 32 字符。 */
export function sanitizeNativeGeneratedTitle(raw: string): string {
  let cleaned = raw
    .replace(/<(?:think|reasoning|thought)>[\s\S]*?<\/(?:think|reasoning|thought)>/gi, ' ')
    .replace(/<(?:think|reasoning|thought)>[\s\S]*$/gi, ' ')
    .trim();
  const lines = cleaned.split(/\r?\n/);
  cleaned = '';
  for (let i = 0; i < lines.length; i++) {
    const candidate = lines[i].trim();
    if (candidate.length > 0) {
      cleaned = candidate;
      break;
    }
  }
  cleaned = cleaned
    .replace(/^#+\s*/, '')
    .replace(/^[-*•·]\s+/, '')
    .replace(/^(?:标题|对话标题|会话标题|题目|小说标题|主题|title|chat title|summary)\s*[:：\-—]\s*/i, '')
    .replace(/^["'“”‘’「」『』《》【】`*\s]+/, '')
    .replace(/["'“”‘’「」『』《》【】`*。！？.!?：:；;，,\s]+$/, '')
    .replace(/\s+/g, ' ')
    .trim();
  if (!cleaned) return '';
  if (NATIVE_TITLE_PLACEHOLDERS.includes(cleaned.toLowerCase())) return '';
  const chars = Array.from(cleaned);
  return chars.length > 32 ? chars.slice(0, 32).join('').trim() : cleaned;
}

const TITLE_TIMEOUT_MS = 25_000;
const TITLE_RETRY_DELAY_MS = 1_200;
const TITLE_OUTPUT_MAX_CHARS = 2_048;

/** 自动和手动标题共用一次总时限。流取消会正常返回，过期时必须丢弃部分输出并阻止重试或模型回退。 */
export async function requestNativeSessionTitle(client: NativeChatClient, candidates: NativeChatConfig[],
  question: string, retryTransient: boolean, isCurrent: () => boolean): Promise<string> {
  const prompt = buildNativeChatTitleUserPrompt(question);
  const deadline = Date.now() + TITLE_TIMEOUT_MS;
  let expired = false;
  const timer = setTimeout((): void => {
    expired = true;
    client.cancel();
  }, TITLE_TIMEOUT_MS);
  const active = (): boolean => !expired && Date.now() < deadline && isCurrent();
  let model = 0;
  let retried = false;
  try {
    while (active() && model < candidates.length) {
      let raw = '';
      try {
        await client.send(candidates[model], [{ role: 'user', content: prompt }], (delta: string): void => {
          if (raw.length < TITLE_OUTPUT_MAX_CHARS) raw += delta.slice(0, TITLE_OUTPUT_MAX_CHARS - raw.length);
        });
        if (!active()) return '';
        const cleaned = sanitizeNativeGeneratedTitle(raw);
        if (cleaned) return cleaned;
      } catch (error) {
        if (!active()) return '';
        if (error instanceof Error && model + 1 < candidates.length && isNativeTitleModelUnavailableError(error)) {
          model++;
          continue;
        }
        if (error instanceof NativeModelError && (error.status === 401 || error.status === 402 || error.status === 403)) {
          return '';
        }
      }
      if (!retryTransient || retried || !active() || Date.now() + TITLE_RETRY_DELAY_MS >= deadline) return '';
      retried = true;
      await new Promise<void>((resolve: () => void): void => {
        setTimeout((): void => { resolve(); }, TITLE_RETRY_DELAY_MS);
      });
    }
    return '';
  } finally {
    clearTimeout(timer);
  }
}
