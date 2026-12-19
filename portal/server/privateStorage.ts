/**
 * 模块职责：保障 MinIO 存储桶的私有访问边界与安装包下载预签名客户端（Signer）的安全构造，防止匿名桶策略泄露内部诊断日志或向公网浏览器下发内网地址签名。
 * 调用链与依赖：依赖 `node:net`、`minio` 与 `storageErrors.ts`；被 `storageBackend.ts`（连接初始化校验与签名器创建）及 `downloads.ts`（校验 `DOWNLOAD_BASE_URL` 是否指向内网主机）调用。
 * 核心约束：
 *   1. 私有桶强校验：`requirePrivateBucket` 检查桶策略，仅允许无策略、纯 `Deny` 规则或显式无通配符 `*` Principal 且不含 `NotPrincipal` 的受限 `Allow` 规则；任何匿名公开或无法解析的策略均触发 `StorageFailure('configuration')`，确保同桶内的 `reports/`（含用户 IP 与日志）绝不暴露。
 *   2. 内网端点识别与防泄露：`internalEndpoint` 拦截 RFC1918、CGNAT（`100.64.0.0/10`）、回环、链路本地、IPv6 ULA/Link-Local、单标签容器主机名（如 `minio`）及 `.local`/`.internal`/`.cluster.local` 域名。
 *   3. 双客户端签名隔离：`downloadSigner` 在内网连接上预先解析 Bucket Region，再为公开 HTTPS 源站（`MINIO_PUBLIC_URL`）创建离线签名专用 `Client`，确保公网预签名 URL 只签发单对象 GET 且签名客户端永不发起额外元数据请求。
 */
import net from 'node:net';
import type { Client, ClientOptions } from 'minio';
import { errorCode, StorageFailure } from './storageErrors.js';

/** 递归校验 IAM Bucket Policy 的 `Principal` 字段是否为非空且不含 `*` 通配符的显式主体声明 */
function explicitPrincipal(value: unknown): boolean {
  if (typeof value === 'string') return Boolean(value.trim()) && !value.includes('*');
  if (Array.isArray(value)) return value.length > 0 && value.every(explicitPrincipal);
  return Boolean(value && typeof value === 'object' && Object.keys(value).length &&
    Object.values(value).every(explicitPrincipal));
}

/**
 * 验证目标存储桶未配置任何允许匿名或通配符访问的公开策略。
 * 公开安装包与图片统一经由 Portal 路由或单对象限时预签名 GET 分发，无需且禁止开启公开 Bucket Policy。
 */
export async function requirePrivateBucket(client: Client, bucket: string) {
  let raw: string;
  try {
    raw = await client.getBucketPolicy(bucket);
  } catch (error) {
    if (errorCode(error) === 'NoSuchBucketPolicy') return;
    throw error;
  }
  try {
    const policy = JSON.parse(raw);
    const rules = Array.isArray(policy.Statement) ? policy.Statement : [policy.Statement];
    if (rules.every((rule: Record<string, unknown>) => rule.Effect === 'Deny' ||
      (rule.Effect === 'Allow' && !rule.NotPrincipal && explicitPrincipal(rule.Principal)))) return;
  } catch { /* A policy we cannot verify must be reviewed before the private store is used. */ }
  throw new StorageFailure('configuration');
}

/**
 * 判断主机名或 IP 字面量是否属于内网、回环、容器服务名或本地保留域，避免将浏览器不可达的内网地址暴露至公网重定向或下载链接中。
 */
export function internalEndpoint(host: string): boolean {
  const name = host.toLowerCase().replace(/^\[|\]$|\.$/g, '');
  if (net.isIPv4(name)) {
    const [a, b] = name.split('.').map(Number);
    return a === 0 || a === 10 || a === 127 || a === 169 && b === 254 || a === 172 && b >= 16 && b < 32 ||
      a === 192 && b === 168 || a === 100 && b >= 64 && b < 128;
  }
  if (net.isIPv6(name)) return /^(::|f[cd]|fe[89ab])/.test(name);
  return !name.includes('.') || /\.(localhost|local|internal|lan|cluster\.local)$/.test(name);
}

/**
 * 构建用于签发安装包预签名下载链接的 MinIO 客户端（返回 `null` 表示必须走 Portal 服务端流式代理下载）：
 * - 当显式开启 `MINIO_PROXY_DOWNLOAD=true` 时强制返回 `null`；
 * - 未配置 `MINIO_PUBLIC_URL` 时，仅当主连接自身为公网 HTTPS 端点才复用主 `client`，否则回退代理模式；
 * - 配置 `MINIO_PUBLIC_URL` 时，强制要求其为无路径、无凭据、无查询串的公网 `https://` Origin，并绑定私有连接查询到的真实 `region` 构造离线签名客户端。
 */
export async function downloadSigner(
  client: Client, bucket: string, publicUrl: string, options: ClientOptions,
  makeClient: (options: ClientOptions) => Client
): Promise<Client | null> {
  if (process.env.MINIO_PROXY_DOWNLOAD === 'true') return null;
  if (!publicUrl) return !options.useSSL || internalEndpoint(options.endPoint) ? null : client;
  let url;
  try { url = new URL(publicUrl); } catch { throw new StorageFailure('configuration'); }
  if (url.protocol !== 'https:' || url.username || url.password || url.pathname !== '/' ||
    url.search || url.hash || internalEndpoint(url.hostname)) throw new StorageFailure('configuration');
  return makeClient({
    ...options, endPoint: url.hostname, port: Number(url.port || 443),
    useSSL: true, region: await client.getBucketRegionAsync(bucket)
  });
}
