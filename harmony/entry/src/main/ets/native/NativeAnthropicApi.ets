/**
 * 模块职责：Anthropic 官方 Claude API 协议端点识别、请求头注入与 Messages 请求体构造工具。
 * 调用链与依赖：
 * - 上游：由 `NativeApiCredential.ets`（连通性校验）、`NativeChatClient.ets`（对话流式请求）及文件上传模块调用；
 * - 下游：使用 `@kit.ArkTS` 的 `url.URL` 解析端点，通过 `NativeOutputTokens.ets` 规范输出上限。
 * 核心约束：
 * 1. 三态分流：`official` 仅限 trim 后 host 为 `api.anthropic.com`（HTTPS、端口空或 443、无 userinfo/hash），路径重写为 `/v1/{models|messages|files}`；`deepseek_ext` 覆盖账号令牌、`deepseek-account`、`rankai-free`、`*.deepseek.com`、`*.rankchord.com` 以及路径以 `/anthropic` 或 `/anthropic/v1` 结尾的网关，注入 `/anthropic/v1/{resource}` 并保留 DeepSeek 私有字段；其余为 `standard_proxy`，禁止注入 `/anthropic`，保留 `/v1/{resource}`。
 * 2. `official` 与 `standard_proxy` 固定携带 `x-api-key` 与 `anthropic-version: 2023-06-01`，默认 `max_tokens: 8192`，开启思考时分配 `budget_tokens: 1024`，开启联网搜索时挂载 `web_search_20250305`；二者都剥离 `safety_check`、`deepseek_web_search`、`deepseek_read_url` 与 DeepSeek 默认系统提示。图片走标准 Base64。
 */
import { normalizedNativeOutputTokens } from './NativeOutputTokens';
import { url } from '@kit.ArkTS';

/**
 * 判定给定 `base` 是否为 Anthropic 官方源站，若是则重写路径为 `/v1/{resource}` 并返回完整 URL，否则返回空字符串 `''`。
 */
export function officialAnthropicEndpoint(base: string, resource: 'models' | 'messages' | 'files'): string {
  try {
    const endpoint = url.URL.parseURL(base.trim());
    if (endpoint.protocol !== 'https:' || endpoint.hostname.toLowerCase() !== 'api.anthropic.com' ||
      (endpoint.port && endpoint.port !== '443') || endpoint.username || endpoint.password || endpoint.hash) return '';
    endpoint.pathname = '/v1/' + resource;
    return endpoint.href;
  } catch {
    return '';
  }
}

/** 向请求头字典注入 Anthropic 官方 API 必需的 `x-api-key` 与 `anthropic-version` 字段。 */
export function setOfficialAnthropicHeaders(headers: Record<string, string>, key: string): void {
  headers['x-api-key'] = key;
  headers['anthropic-version'] = '2023-06-01';
}

/** Anthropic 协议三态：官方直连、DeepSeek 扩展网关、标准第三方代理。 */
export type NativeAnthropicMode = 'official' | 'deepseek_ext' | 'standard_proxy';

const DEEPSEEK_ANTHROPIC_ORIGIN: string = 'https://api.deepseek.com';
const ANTHROPIC_EXT_PATH: RegExp = /\/anthropic(?:\/v1(?:\/(?:messages|files|models))?)?$/i;

function hostIs(hostname: string, root: string): boolean {
  const host = hostname.toLowerCase();
  return host === root || host.endsWith('.' + root);
}

/**
 * 判定 Anthropic 地址属于官方直连、DeepSeek 扩展还是标准代理。
 * 账号令牌与 `deepseek-account` / `rankai-free` 优先于 host；官方 host 优先于路径里的 `/anthropic`。
 */
export function resolveNativeAnthropicMode(baseUrl: string, accountToken?: string, authMode?: string): NativeAnthropicMode {
  const token = accountToken?.trim() ?? '';
  const mode = (authMode ?? '').trim();
  if (token || mode === 'deepseek-account' || mode === 'rankai-free') return 'deepseek_ext';
  const trimmed = baseUrl.trim();
  if (!trimmed) return 'deepseek_ext';
  if (officialAnthropicEndpoint(trimmed, 'messages')) return 'official';
  try {
    const endpoint = url.URL.parseURL(trimmed);
    const path = endpoint.pathname.replace(/\/+$/, '');
    if (hostIs(endpoint.hostname, 'deepseek.com') || hostIs(endpoint.hostname, 'rankchord.com') ||
      ANTHROPIC_EXT_PATH.test(path)) {
      return 'deepseek_ext';
    }
  } catch {
    return 'standard_proxy';
  }
  return 'standard_proxy';
}

function requireHttpsAnthropic(raw: string): url.URL {
  let endpoint: url.URL;
  try {
    endpoint = url.URL.parseURL(raw.trim());
  } catch {
    throw new Error('请输入有效的服务器地址');
  }
  if ((endpoint.protocol !== 'https:' && endpoint.protocol !== 'http:') ||
    !endpoint.hostname || endpoint.username || endpoint.password || endpoint.hash) {
    throw new Error('请输入不含账号、密码或片段的 HTTP 或 HTTPS 地址');
  }
  if (endpoint.protocol !== 'https:') {
    throw new Error('Anthropic 兼容服务地址必须使用 HTTPS');
  }
  return endpoint;
}

/**
 * 按三态生成 `/v1` 或 `/anthropic/v1` 资源地址。标准代理只保留 `/v1/{resource}`，不注入 `/anthropic`。
 */
export function resolveNativeAnthropicEndpoint(baseUrl: string, resource: 'models' | 'messages' | 'files',
  accountToken?: string, authMode?: string): string {
  const mode = resolveNativeAnthropicMode(baseUrl, accountToken, authMode);
  if (mode === 'official') {
    const official = officialAnthropicEndpoint(baseUrl, resource);
    if (official) return official;
  }
  const forcedAccount = (accountToken?.trim() ?? '') !== '' || (authMode ?? '').trim() === 'deepseek-account' || !baseUrl.trim();
  if (mode === 'deepseek_ext' && forcedAccount) {
    return DEEPSEEK_ANTHROPIC_ORIGIN + '/anthropic/v1/' + resource;
  }
  const endpoint = requireHttpsAnthropic(baseUrl);
  const trimmedPath = endpoint.pathname.replace(/\/+$/, '');
  if (mode === 'deepseek_ext') {
    const basePath = trimmedPath.replace(/\/(?:anthropic(?:\/v1(?:\/(?:messages|files|models))?)?|v1(?:\/(?:messages|files|models))?)$/i, '');
    endpoint.pathname = basePath + '/anthropic/v1/' + resource;
    return endpoint.href;
  }
  const withoutResource = trimmedPath.replace(/\/(?:messages|models|files)$/i, '');
  if (/\/v\d+(?:alpha|beta)?$/i.test(withoutResource)) {
    endpoint.pathname = withoutResource + '/' + resource;
  } else {
    endpoint.pathname = withoutResource.replace(/\/(?:anthropic(?:\/v1)?|v1)$/i, '') + '/v1/' + resource;
  }
  return endpoint.href;
}

/** Claude Extended Thinking（扩展思考）配置结构。 */
interface ClaudeThinking {
  type: 'enabled';
  budget_tokens: number;
}

/** Claude 官方内置联网搜索工具声明结构。 */
interface ClaudeSearch {
  type: 'web_search_20250305';
  name: 'web_search';
}

/** Anthropic 官方 `/v1/messages` 流式请求体结构。 */
export interface NativeClaudeRequest<T> {
  model: string;
  messages: T[];
  stream: boolean;
  system?: string;
  max_tokens: number;
  thinking?: ClaudeThinking;
  tools?: ClaudeSearch[];
}

/**
 * 组装 Anthropic 官方 `/v1/messages` 流式请求载荷，按需挂载 `system`、思考预算与联网搜索工具。
 */
export function buildNativeClaudeRequest<T>(
  model: string, messages: T[], system: string | undefined, thinking: boolean, search: boolean,
  maxOutputTokens?: number
): NativeClaudeRequest<T> {
  const configuredMax = normalizedNativeOutputTokens(maxOutputTokens) ?? 8192;
  const budgetTokens: number = 1024;
  const resolvedMaxTokens: number = thinking ? Math.max(configuredMax, budgetTokens + 1024) : configuredMax;
  const body: NativeClaudeRequest<T> = {
    model: model, messages: messages, stream: true, max_tokens: resolvedMaxTokens,
  };
  if (system?.trim()) body.system = system;
  if (thinking) body.thinking = { type: 'enabled', budget_tokens: budgetTokens };
  if (search) body.tools = [{ type: 'web_search_20250305', name: 'web_search' }];
  return body;
}
