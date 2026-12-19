/**
 * 模块职责：校验 API Key 凭据绑定的端点同源边界与 HTTPS 传输安全性，防止跨协议或跨网关路径误转发敏感密钥。
 * 调用链与依赖：上游由 `NativeSettings.ets`、凭据存储及旧版迁移模块（`NativeMigrationStrategy.ets` 等）调用；下游仅依赖 `@kit.ArkTS` `url` 标准库。
 * 核心约束：
 * 1. 严格端点绑定：API 密钥不得在不同协议（如 OpenAI 与 Anthropic）或同一域名下的不同网关路径之间自动复用。
 * 2. 强制安全传输：持密钥访问的远程端点必须为无空白/反斜杠/Hash 片段、无内嵌用户名密码的合法 `https:` URL。
 */
import { url } from '@kit.ArkTS';

/**
 * 判定两个配置端点在协议类型与首尾去空白后的完整 URL 上是否完全一致（同一网关下不同路径亦视为不同凭据边界）。
 */
// A secret is never transferable between protocols or endpoints, including paths on a shared gateway.
export function sameNativeEndpoint(left: string, leftProtocol: string, right: string, rightProtocol: string): boolean {
  return leftProtocol === rightProtocol && left.trim() === right.trim();
}

/**
 * 校验目标端点 URL 是否满足发送 API Key 所需的严格 HTTPS 安全格式要求。
 */
export function secureNativeKeyEndpoint(value: string): boolean {
  const target = value.trim();
  if (!/^https:\/\/[^/?#]+/i.test(target) || /[\s\\#]/.test(target) || /^https:\/\/[^/?#]*@/i.test(target)) return false;
  try {
    const parsed = url.URL.parseURL(target);
    return parsed.protocol === 'https:' && !!parsed.hostname && !parsed.username && !parsed.password && !parsed.hash;
  } catch {
    return false;
  }
}
