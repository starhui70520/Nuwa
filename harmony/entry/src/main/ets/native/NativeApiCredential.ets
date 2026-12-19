/**
 * 模块职责：自定义 API 渠道凭据（OpenAI / Anthropic / Gemini 协议）的本地局域网无密钥白名单判定与远程只读 `/models` 端点连通性校验。
 * 调用链与依赖：
 * - 上游：由设置页渠道配置、`NativeChat.ets` 及请求发送前的凭据边界校验调用；
 * - 下游：依赖 `./NativeCredentialBoundary`（HTTPS 密钥传输边界）、`./NativeAnthropicApi`、`./NativeSettings`、`@kit.ArkTS`（URL 解析）与 `@kit.NetworkKit`（HTTP 客户端）。
 * 核心约束：
 * 1. 安全传输约束：凡携带非空 `apiKey` 的地址必须通过 `secureNativeKeyEndpoint`（强制 HTTPS），严禁明文 HTTP 泄露密钥且请求设置 `maxRedirects: 0` 防止重定向剥离协议降级；
 * 2. 无密钥（Keyless）白名单：仅限 `protocol === 'openai'`、明文 `http:` 且主机属于回环/RFC1918 私网 IPv4、`localhost`、`::1`、IPv6 ULA（`fc00::/7`）或 IPv4 映射私网地址，且强制 `usingProxy: false` 直连局域网推理服务（如 Ollama / LM Studio）；
 * 3. API Key 字符集约束：必须为纯可见 ASCII（`0x21..0x7E`），禁止包含换行、空格或全角字符，防止 HTTP Header 注入与粘贴污染；
 * 4. 网关兼容策略：OpenAI、Gemini 与 Anthropic `standard_proxy` 若服务端未实现 `/models` 返回 `404`/`405` 视为通过；官方与 DeepSeek 扩展的 `404` 仍失败。仅 `401`/`403`（及 Gemini `400 API_KEY_INVALID`）判定为密钥无效。Anthropic 三态统一使用 `x-api-key`，标准代理同时带 `anthropic-version`。
 */
import { secureNativeKeyEndpoint } from './NativeCredentialBoundary';
import { resolveNativeAnthropicEndpoint, resolveNativeAnthropicMode, setOfficialAnthropicHeaders } from './NativeAnthropicApi';
import { url } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';
import { NativeApiProtocol } from './NativeSettings';

/** 待校验或使用的自定义 API 渠道四元组凭据。 */
export interface NativeApiCredential {
  baseUrl: string;
  model: string;
  protocol: NativeApiProtocol;
  apiKey: string;
}

/** 判断点分十进制主机字符串是否为回环（127/8）或 RFC1918 私网 IPv4（10/8、172.16/12、192.168/16）。 */
function isPrivateIpv4(host: string): boolean {
  const parts = host.split('.');
  if (parts.length !== 4) {
    return false;
  }
  const octets: number[] = [];
  for (const part of parts) {
    if (!/^\d{1,3}$/.test(part)) {
      return false;
    }
    const octet = Number(part);
    if (octet < 0 || octet > 255) {
      return false;
    }
    octets.push(octet);
  }
  return octets[0] === 10 || octets[0] === 127 ||
    (octets[0] === 172 && octets[1] >= 16 && octets[1] <= 31) ||
    (octets[0] === 192 && octets[1] === 168);
}

/** 判断主机名是否为本机或局域网私网地址（覆盖 `localhost`、私网 IPv4、`::1`、IPv6 ULA 及 `::ffff:` 映射私网地址）。 */
function isLocalNativeHost(rawHost: string): boolean {
  let host = rawHost.toLowerCase();
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.slice(1, -1);
  }
  if (host.endsWith('.')) {
    host = host.slice(0, -1);
  }
  if (host === 'localhost' || isPrivateIpv4(host)) {
    return true;
  }
  if (host === '::1' || /^f[cd][0-9a-f]{2}:/.test(host)) {
    return true;
  }
  if (host.startsWith('::ffff:')) {
    const mapped = host.slice('::ffff:'.length);
    if (isPrivateIpv4(mapped)) {
      return true;
    }
    const groups = mapped.split(':');
    if (groups.length === 2 && groups.every((group: string): boolean => /^[0-9a-f]{1,4}$/.test(group))) {
      const high = Number.parseInt(groups[0], 16);
      const low = Number.parseInt(groups[1], 16);
      return isPrivateIpv4(`${high >> 8}.${high & 255}.${low >> 8}.${low & 255}`);
    }
  }
  return false;
}

/**
 * 判断指定 Base URL 与协议是否允许免填 API Key（仅限本地/局域网私网主机的无凭据 `http:` OpenAI 兼容端点）。
 */
export function allowsKeylessNativeApi(baseUrl: string, protocol: NativeApiProtocol): boolean {
  if (protocol !== 'openai') {
    return false;
  }
  let endpoint: url.URL;
  try {
    endpoint = url.URL.parseURL(baseUrl.trim());
  } catch {
    return false;
  }
  return endpoint.protocol === 'http:' && !!endpoint.hostname && !endpoint.username && !endpoint.password &&
    !endpoint.hash && baseUrl.indexOf('#') < 0 && isLocalNativeHost(endpoint.hostname);
}

/**
 * 校验自定义 API 凭据格式合法性并发起只读 `GET .../models` 探活请求（对齐 Android 端网关豁免规则）。
 * @param credential 待验证的渠道地址、协议、模型名与密钥。
 * @param acceptsKey 可选的附加密钥格式谓词校验器。
 */
export async function verifyNativeApiCredential(credential: NativeApiCredential,
  acceptsKey?: (key: string) => boolean): Promise<void> {
  let endpoint: url.URL;
  try {
    endpoint = url.URL.parseURL(credential.baseUrl.trim());
  } catch {
    throw new Error('请输入有效的 API 地址');
  }
  if (!endpoint.hostname || endpoint.username || endpoint.password || endpoint.hash ||
    credential.baseUrl.indexOf('#') >= 0 ||
    (endpoint.protocol !== 'https:' && endpoint.protocol !== 'http:')) {
    throw new Error('请输入不含账号、密码或片段的 HTTP 或 HTTPS 地址');
  }
  const key = credential.apiKey.trim();
  if (!key && !allowsKeylessNativeApi(credential.baseUrl, credential.protocol)) {
    throw new Error('请输入 API Key；仅局域网 OpenAI 兼容地址可留空');
  }
  if (key && !secureNativeKeyEndpoint(credential.baseUrl)) {
    throw new Error('使用 API Key 时，地址必须为 HTTPS');
  }
  if (/[\r\n]/.test(key)) {
    throw new Error('API Key 中不能包含换行');
  }
  if (key && !/^[\x21-\x7e]+$/.test(key)) {
    throw new Error('API Key 包含无效字符（如中文、空格或全角符号），请仅粘贴纯英文与数字密钥');
  }
  if (key && acceptsKey && !acceptsKey(key)) throw new Error('API Key 无效，请检查后重试');
  if (!credential.model.trim()) {
    throw new Error('请输入模型名称');
  }

  const path = endpoint.pathname.replace(/\/+$/, '');
  const anthropicMode = credential.protocol === 'anthropic' ? resolveNativeAnthropicMode(credential.baseUrl) : undefined;
  if (credential.protocol === 'anthropic') {
    endpoint = url.URL.parseURL(resolveNativeAnthropicEndpoint(credential.baseUrl, 'models'));
  } else if (credential.protocol === 'gemini') {
    let geminiBase = path
      .replace(/\/models\/[^/]+:(?:streamGenerateContent|generateContent)$/i, '')
      .replace(/\/models$/i, '')
      .replace(/\/+$/, '');
    if (!/\/v1(?:beta|alpha)?$/i.test(geminiBase)) {
      geminiBase = `${geminiBase}/v1beta`;
    }
    endpoint.pathname = `${geminiBase}/models`;
  } else {
    endpoint.pathname = `${path.replace(/\/chat\/completions$/, '') || '/v1'}/models`;
  }
  const requestUrl = credential.protocol === 'gemini'
    ? `${endpoint.href}${endpoint.href.includes('?') ? '&' : '?'}pageSize=1`
    : endpoint.href;
  const headers: Record<string, string> = {};
  if (key) {
    if (anthropicMode === 'official' || anthropicMode === 'standard_proxy') {
      setOfficialAnthropicHeaders(headers, key);
    } else if (anthropicMode === 'deepseek_ext') {
      headers['x-api-key'] = key;
    } else if (credential.protocol === 'gemini') {
      headers['x-goog-api-key'] = key;
    } else {
      headers['authorization'] = `Bearer ${key}`;
    }
  }
  const request = http.createHttp();
  let status: number;
  let bodyText: string = '';
  try {
    const response = await request.request(requestUrl, {
      method: http.RequestMethod.GET,
      header: headers,
      usingCache: false,
      usingProxy: key ? undefined : false,
      maxRedirects: 0,
      connectTimeout: 10000,
      readTimeout: 15000,
    });
    status = response.responseCode;
    if (typeof response.result === 'string') {
      bodyText = response.result;
    }
  } catch {
    throw new Error('网络异常，请检查你的网络状况');
  } finally {
    request.destroy();
  }
  if (status === 401 || status === 403 ||
    (credential.protocol === 'gemini' && status === 400 && /API_KEY_INVALID|API key not valid/i.test(bodyText))) {
    throw new Error('API Key 无效，请检查后重试');
  }
  if ((credential.protocol === 'openai' || credential.protocol === 'gemini' || anthropicMode === 'standard_proxy') &&
    (status === 404 || status === 405)) {
    return;
  }
  if (status < 200 || status >= 300) {
    throw new Error(`校验失败：HTTP ${status}`);
  }
}
