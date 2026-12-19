/**
 * 模块职责：封装面向 MinIO / S3 兼容对象存储的原子版本读取与基于 ETag 的乐观并发 CAS（Compare-And-Swap）条件写入原语，并在启动时探活验证底层对象存储是否真正实施条件写语义。
 * 调用链与依赖：依赖 `minio` SDK 客户端与 `storageErrors.ts`；被 `storageLocks.ts`（分布式租约锁创建与续期）和 `storageBackend.ts`（版本化 JSON 元数据读写及连接自检）调用。
 * 核心约束：
 *   1. 同次请求绑定 ETag：`readObject` 必须从单次 `GET` 响应流头部直接提取带双引号的 ETag，严禁先 `GET` 后 `HEAD`（避免两次请求间对象已被其他并发写者替换导致 ABA 错配）。
 *   2. 绕过分片上传确保单次条件 PUT：`conditionalPut` 直接调用 `client.makeRequestAsyncOmit` 发送单次签名 `PUT`（携带 `If-None-Match: *` 或 `If-Match: <etag>`），防止 JSON 体积增长超过 SDK 分片阈值后退化为无条件 Multipart Upload。
 *   3. 存储兼容性强探活：部分非标准 S3 网关会静默忽略 `If-Match` / `If-None-Match`；`verifyWriteConditions` 在启动期通过专用哨兵对象 `metadata/write-conditions.json` 实测双重冲突拒绝，未生效则立即抛 `StorageFailure('configuration')` 拒绝启动。
 */
import { randomUUID } from 'node:crypto';
import type { IncomingMessage } from 'node:http';
import type { Client } from 'minio';
import { assertMetadata, errorCode, StorageFailure } from './storageErrors.js';

/** 条件写入遭遇远端版本冲突（HTTP 412 PreconditionFailed / ConditionalRequestConflict）时抛出的瞬态异常 */
export class StaleObject extends Error {}

/**
 * 读取指定对象完整 UTF-8 文本及其强绑定 ETag。
 * - 对象不存在（`NoSuchKey`）时返回 `{ text: undefined, etag: null }`；
 * - 其他网络、鉴权、Bucket 缺失或半流中断错误一律向上抛出，绝不伪装为空对象。
 */
export async function readObject(client: Client, bucket: string, key: string) {
  let response;
  try {
    response = await client.getObject(bucket, key) as IncomingMessage;
  } catch (error) {
    if (errorCode(error) === 'NoSuchKey') return { text: undefined, etag: null };
    throw error;
  }
  // Read the ETag from the same GET as the bytes. A later HEAD could refer to another writer's object.
  const chunks: Buffer[] = [];
  for await (const chunk of response) chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
  const etag = response.headers?.etag;
  assertMetadata(typeof etag === 'string' && /^"[^"\r\n]+"$/.test(etag));
  return { text: Buffer.concat(chunks).toString('utf8'), etag };
}

/**
 * 基于期望 ETag 执行原子条件覆写或新建（CAS）：
 * - `etag === null` 时附加 `if-none-match: *` 仅允许对象不存在时新建；
 * - `etag !== null` 时附加 `if-match: <etag>` 仅允许远端版本未变时替换；
 * - 条件不满足时统一转换为 `StaleObject` 供上层重试或放弃锁竞争，成功则返回新 ETag。
 */
export async function conditionalPut(
  client: Client, bucketName: string, objectName: string, body: string, etag: string | null
): Promise<string> {
  const condition = etag === null ? { 'if-none-match': '*' } : { 'if-match': etag };
  try {
    // Always sign one PUT, even when JSON grows past the SDK's multipart threshold.
    const response = await client.makeRequestAsyncOmit({
      method: 'PUT', bucketName, objectName,
      headers: { 'content-type': 'application/json; charset=utf-8', ...condition }
    }, Buffer.from(body));
    const next = response.headers.etag;
    assertMetadata(typeof next === 'string' && /^"[^"\r\n]+"$/.test(next));
    return next;
  } catch (error) {
    if (['PreconditionFailed', 'ConditionalRequestConflict'].includes(errorCode(error) || '')) {
      throw new StaleObject();
    }
    throw error;
  }
}

/**
 * 启动期主动验证对象存储后端是否严格强制执行 `If-None-Match` 与 `If-Match` 条件写前置断言。
 * 仅操作专用非业务哨兵键 `metadata/write-conditions.json`；若伪造 ETag 或重复新建未被拒绝，判定存储配置不安全并阻断服务初始化。
 */
export async function verifyWriteConditions(client: Client, bucket: string) {
  const put = (etag: string | null) =>
    conditionalPut(client, bucket, 'metadata/write-conditions.json', '{"version":1}', etag);
  try {
    await put(null);
  } catch (error) {
    if (!(error instanceof StaleObject)) throw error;
  }
  for (const condition of [null, '"' + randomUUID() + '"']) {
    try {
      await put(condition);
    } catch (error) {
      if (error instanceof StaleObject) continue;
      throw error;
    }
    throw new StorageFailure('configuration');
  }
}
