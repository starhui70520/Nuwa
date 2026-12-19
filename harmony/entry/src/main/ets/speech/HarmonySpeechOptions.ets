/**
 * 模块职责：语音识别（ASR）与语音合成（TTS）的引擎配置类型、云端语音路由安全解析以及朗读前 Markdown 标记清洗工具。
 * 调用链与依赖：
 * - 上游：由 `NativeChat.ets`、`HarmonySpeechRecognition.ets`、`HarmonyTextToSpeech.ets` 与 `HarmonyCloudSpeech.ets` 导入调用；
 * - 下游：仅依赖 `@kit.ArkTS` 的 `url.URL`。
 * 核心约束：
 * 1. 云端语音路由严格准入：必须具备不含换行的非空 `apiKey` 且 `baseUrl` 为不含用户名/密码/查询参数/锚点的纯净 `https:` URL；DeepSeek 网页账号登录态（`accountActive`）或 `gemini` 协议一律禁用云端语音；
 * 2. 合成与协议限制：云端 TTS（`synthesis === true`）及 `anthropic` 协议下的 ASR 仅对官方 `https://api.deepseek.com` 开放；第三方 HTTPS OpenAI 兼容网关仅开放云端 ASR 并置 `allowWhisperFallback = true`。
 */
import { url } from '@kit.ArkTS';

/** 语音引擎选择模式：自动择优、强制系统原生或强制云端接口。 */
export type HarmonySpeechEngine = 'auto' | 'native' | 'cloud';
/** 云端与原生映射的朗读音色标识（`stella` 女声 / `tide` 男声）。 */
export type HarmonySpeechVoice = 'stella' | 'tide';
/** 跨模块统一的语音错误分类码。 */
export type HarmonySpeechError = 'permission-denied' | 'unavailable' | 'failed' | 'key-required' |
  'unauthorized' | 'quota' | 'rate-limited' | 'network';

/** 调用 ASR 或 TTS 时的运行时配置快照。 */
export interface HarmonySpeechOptions {
  engine: HarmonySpeechEngine;
  voice: HarmonySpeechVoice;
  apiKey: string;
  baseUrl: string;
  accountActive: boolean;
  protocol?: string;
  locale: string;
}

/** 校验通过后的云端语音服务端点根路径、鉴权密钥与 Whisper 回退许可。 */
export interface HarmonySpeechRoute {
  baseUrl: string;
  key: string;
  allowWhisperFallback: boolean;
}

/**
 * 根据当前渠道配置解析可用的云端 ASR（`synthesis = false`）或云端 TTS（`synthesis = true`）路由；不满足安全或协议条件时返回 `undefined`。
 */
export function resolveHarmonySpeechRoute(options: HarmonySpeechOptions | undefined, synthesis: boolean): HarmonySpeechRoute | undefined {
  const key = options?.apiKey.trim() ?? '';
  if (!options || !key || /[\r\n]/.test(key)) {
    return undefined;
  }
  let endpoint: url.URL;
  try {
    endpoint = url.URL.parseURL(options.baseUrl.trim());
  } catch {
    return undefined;
  }
  if (endpoint.protocol !== 'https:' || !endpoint.hostname || endpoint.username || endpoint.password ||
    endpoint.search || endpoint.hash || /[?#]/.test(options.baseUrl)) {
    return undefined;
  }

  const path = endpoint.pathname.replace(/\/+$/, '')
    .replace(/\/(?:anthropic\/v1\/messages|anthropic\/v1|v1\/chat\/completions|v1)$/i, '')
    .replace(/\/chat\/completions$/i, '');
  const official = endpoint.hostname.toLowerCase() === 'api.deepseek.com' &&
    (!endpoint.port || endpoint.port === '443') && !path;
  if (options.accountActive || options.protocol === 'gemini' ||
    ((synthesis || options.protocol === 'anthropic') && !official)) {
    return undefined;
  }
  return {
    baseUrl: endpoint.origin + path,
    key: key,
    allowWhisperFallback: !options.accountActive && !official,
  };
}

/** 判断当前配置是否具备可用的云端语音转写（ASR）路由。 */
export function isCloudAsrAvailable(options: HarmonySpeechOptions | undefined): boolean {
  return resolveHarmonySpeechRoute(options, false) !== undefined;
}

/** 判断当前配置是否具备可用的云端语音合成（TTS）路由。 */
export function isCloudTtsAvailable(options: HarmonySpeechOptions | undefined): boolean {
  return resolveHarmonySpeechRoute(options, true) !== undefined;
}

/** 剥离回复文本中的围栏代码块、图片/链接 URL、`[citation:N]` 角标、标题列表前缀与强调符号，生成适合自然朗读的纯文本。 */
export function stripHarmonySpeechMarkdown(text: string): string {
  return text.replace(/```[\s\S]*?```|~~~[\s\S]*?~~~/g, ' ')
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/\[citation:\d+\]/g, '')
    .replace(/`([^`]*)`/g, '$1')
    .replace(/^\s{0,3}#{1,6}\s+/gm, '')
    .replace(/^\s{0,3}>\s?/gm, '')
    .replace(/^\s*[-*+]\s+/gm, '')
    .replace(/^\s*\d+\.\s+/gm, '')
    .replace(/[*_~]+/g, '')
    .replace(/\s+/g, ' ')
    .trim();
}
