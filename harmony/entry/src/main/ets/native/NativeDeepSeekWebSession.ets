/**
 * 模块职责：管理一键迁移 DeepSeek 网页端历史时的来源域名安全白名单校验与 ArkWeb Cookie / WebStorage 会话彻底清理。
 * 调用链与依赖：上游由历史迁移 WebView 容器、下载拦截器与“切换其他账号”迁移流程调用；下游依赖 `@kit.ArkTS` `url` 与 `@kit.ArkWeb` `webview`。
 * 核心约束：
 * 1. 导出下载三方校验：触发页必须是 `https://chat.deepseek.com`，原始地址必须属于 `*.deepseek.com`（或同源 `blob:`）且为 HTTPS 443、无 userinfo。最终地址可以仍在 `*.deepseek.com`，也可以落到 `*.myhuaweicloud.com`（HTTPS 443、无 userinfo、无自定义端口）。禁止把 `chat.deepseek.com` 的 Cookie / Referer 转给 OBS。
 * 2. 双模会话清理：清理应用私有 ArkWeb 会话时同时覆盖常规持久化与无痕（incognito）Cookie Jar 及 `WebStorage`，绝不影响用户系统浏览器登录态。
 */
import { url } from '@kit.ArkTS';
import { webview } from '@kit.ArkWeb';

/** 官方 DeepSeek 网页对话迁移页的唯一受信任 Origin。 */
export const MIGRATION_CHAT_ORIGIN = 'https://chat.deepseek.com';
/** 导出下载来源校验不通过时的用户提示文案。 */
export const MIGRATION_SOURCE_ERROR = '无法确认导出来源。请在官方网页下载 ZIP 后，从数据设置手动导入。';

function secureEndpoint(address: string): url.URL | undefined {
  try {
    const endpoint = url.URL.parseURL(address);
    if (endpoint.protocol !== 'https:' || endpoint.username || endpoint.password ||
      (endpoint.port && endpoint.port !== '443')) return undefined;
    return endpoint;
  } catch {
    return undefined;
  }
}

/** 校验给定地址是否为官方 DeepSeek 对话网页（`https://chat.deepseek.com`）。 */
export function nativeMigrationPage(address: string): boolean {
  return secureEndpoint(address)?.origin === MIGRATION_CHAT_ORIGIN;
}

/** 校验给定下载地址是否属于受信任的 `deepseek.com` 及其子域名（或源自官方对话页的 `blob:` URL）。 */
export function nativeMigrationEndpoint(address: string): boolean {
  if (address.startsWith('blob:')) return nativeMigrationPage(address.slice(5));
  const host = secureEndpoint(address)?.hostname.toLowerCase() ?? '';
  return host === 'deepseek.com' || host.endsWith('.deepseek.com');
}

/** 华为云 OBS 落点：仅 `*.myhuaweicloud.com` 子域、HTTPS 443、无 userinfo。裸域与仿冒后缀拒绝。 */
export function nativeHuaweiObsEndpoint(address: string): boolean {
  const host = secureEndpoint(address)?.hostname.toLowerCase() ?? '';
  const suffix = '.myhuaweicloud.com';
  return host.length > suffix.length && host.endsWith(suffix);
}

/**
 * 官方对话页发起的导出允许最终地址落到华为云 OBS。原始请求仍必须停在 DeepSeek。
 * OBS 请求不得携带 chat.deepseek.com 的 Cookie 或 Referer。
 */
export function nativeMigrationDownloadAllowed(source: string, original: string, current: string): boolean {
  if (!nativeMigrationPage(source) || !nativeMigrationEndpoint(original)) return false;
  if (nativeMigrationEndpoint(current)) return true;
  const originalOnChat = nativeMigrationPage(original) ||
    (original.startsWith('blob:') && nativeMigrationPage(original.slice(5)));
  return originalOnChat && nativeHuaweiObsEndpoint(current);
}

/** 复制出站头时，OBS 目标丢弃 Cookie 与 Referer，避免跨站转发登录态。 */
export function nativeMigrationOutboundHeaders(target: string, inbound: Record<string, string>): Record<string, string> {
  const headers: Record<string, string> = {};
  const obs = nativeHuaweiObsEndpoint(target);
  const keys = Object.keys(inbound);
  for (let i = 0; i < keys.length; i++) {
    const key = keys[i];
    const lower = key.toLowerCase();
    if (obs && (lower === 'cookie' || lower === 'referer')) continue;
    headers[key] = inbound[key];
  }
  return headers;
}

/**
 * 清空应用内 ArkWeb 维护的 DeepSeek 登录 Cookie 与 WebStorage（同时清理持久化与隐私模式存储），返回是否全部成功无异常。
 */
// ArkWeb owns the application's cookie jars, not the user's system browser.
// Clear the legacy persistent login as well as private sign-in state.
export async function clearDeepSeekWebSession(): Promise<boolean> {
  let cleared = true;
  try {
    await webview.WebCookieManager.clearAllCookies();
    await webview.WebCookieManager.saveCookieAsync();
  } catch {
    cleared = false;
  }
  for (const origin of ['https://platform.deepseek.com', MIGRATION_CHAT_ORIGIN]) {
    try {
      webview.WebStorage.deleteOrigin(origin);
    } catch {
      cleared = false;
    }
  }
  try {
    webview.WebCookieManager.clearAllCookiesSync(true);
    webview.WebStorage.deleteAllData(true);
  } catch {
    cleared = false;
  }
  return cleared;
}
