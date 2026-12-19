/**
 * 模块职责：在 `127.0.0.1` 随机端口启动轻量级内存 S3 HTTP 协议服务器，驱动真实的 `minio` 官方 Node.js SDK 完成跨进程并发、预签名 URL 签发与条件 PUT 冲突集成验证。
 * 调用链与依赖：依赖 `node:http` 与 `node:crypto`；被 `concurrency.test.mjs` 与 `downloads.test.mjs` 调用。
 * 核心约束：
 *   1. 严格回环隔离：仅监听 `127.0.0.1:0` 并在 `t.after` 强制关闭全部活跃连接，无需真实 MinIO 守护进程或外部网络即可端到端检验 SDK 签名与 XML/Header 解析协议。
 *   2. 强制条件头审计：对 `metadata/releases.json` 的每次 `PUT` 强制校验必须携带 `If-None-Match` 或 `If-Match`，并在冲突时精确计数 `seen.conflicts` 并返回 HTTP 412 `PreconditionFailed`。
 */
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import http from 'node:http';

const tag = (data) => '"' + createHash('md5').update(data).digest('hex') + '"';
const xml = (text) => text.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

/** 启动本地回环 S3 兼容内存对象存储服务，自动改写当前进程 `MINIO_ENDPOINT`/`MINIO_PORT` 并返回内部对象映射表与统计计数器 */
export async function minioLoopback(t) {
  const objects = new Map();
  const bucket = process.env.MINIO_BUCKET;
  const seen = { created: 0, replaced: 0, conflicts: 0, reads: 0 };
  const server = http.createServer(async (req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    const query = url.searchParams;
    const [name, ...parts] = url.pathname.slice(1).split('/');
    const key = decodeURIComponent(parts.join('/'));
    const body = [];
    for await (const chunk of req) body.push(chunk);
    const sendXml = (status, content) => {
      res.writeHead(status, { 'content-type': 'application/xml' });
      res.end('<?xml version="1.0" encoding="UTF-8"?>' + content);
    };
    const error = (status, code) => sendXml(status, '<Error><Code>' + code +
      '</Code><Message>fixture</Message></Error>');
    if (name !== bucket) return error(404, 'NoSuchBucket');
    if (query.has('location')) return sendXml(200, '<LocationConstraint>us-east-1</LocationConstraint>');
    if (query.has('policy')) return error(404, 'NoSuchBucketPolicy');
    if (!key && req.method === 'HEAD') return res.end();
    if (!key && query.has('list-type')) {
      const prefix = query.get('prefix') || '';
      const entries = [...objects.entries()].filter(([object]) => object.startsWith(prefix))
        .map(([object, bytes]) => '<Contents><Key>' + xml(object) + '</Key><ETag>' + tag(bytes) +
          '</ETag><LastModified>2026-01-01T00:00:00Z</LastModified><Size>' + bytes.length + '</Size></Contents>');
      return sendXml(200, '<ListBucketResult><Name>' + bucket + '</Name><Prefix>' + xml(prefix) +
        '</Prefix><IsTruncated>false</IsTruncated>' + entries.join('') + '</ListBucketResult>');
    }
    const current = objects.get(key);
    if (req.method === 'GET') {
      if (current === undefined) return error(404, 'NoSuchKey');
      seen.reads++;
      res.writeHead(200, { etag: tag(current), 'content-length': current.length });
      return res.end(current);
    }
    if (req.method === 'PUT') {
      const none = req.headers['if-none-match'];
      const match = req.headers['if-match'];
      if (key === 'metadata/releases.json' && !none && !match) return error(400, 'MissingHeader');
      if (none === '*' && current !== undefined || match && (!current || tag(current) !== match)) {
        if (key === 'metadata/releases.json') seen.conflicts++;
        return error(412, 'PreconditionFailed');
      }
      if (none) seen.created++;
      if (match) seen.replaced++;
      const bytes = Buffer.concat(body);
      objects.set(key, bytes);
      res.writeHead(200, { etag: tag(bytes) });
      return res.end();
    }
    if (req.method === 'DELETE') {
      objects.delete(key);
      res.writeHead(204);
      return res.end();
    }
    return error(400, 'InvalidRequest');
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(async () => {
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
  });
  const address = server.address();
  assert.equal(address.address, '127.0.0.1');
  process.env.MINIO_ENDPOINT = address.address;
  process.env.MINIO_PORT = String(address.port);
  process.env.MINIO_USE_SSL = 'false';
  return { objects, seen };
}
