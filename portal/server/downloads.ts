/**
 * 模块职责：负责已发布客户端安装包的下载分发路由（`/api/releases/:id/download`）与本地存储驱动文件直传路由（`/api/local-files/:objectKey` 及多段 `/api/local-files/*`），统一协调下载计数原子累加、公网预签名 302 跳转、内网 MinIO 流式反向代理及 `HEAD` 探测。
 * 调用链与依赖：依赖 `http.ts`、`privateStorage.ts`（`internalEndpoint`）、`storageBackend.ts` 与 `StorageService`；由 `releases.ts` 在挂载阶段调用。
 * 核心约束：
 *   1. 下载计数精确性：`HEAD` 探测绝不递增下载计数且不拉起底层数据流；MinIO 代理模式下 `?mode=json` 仅返回 Portal 自身下载路径而不计数，唯有真实交付字节流（或成功签发外部重定向/预签名 URL）的 `GET` 请求才通过 `countDownload` 原子递增计数。
 *   2. 严禁泄露内网地址：`publicDownloadBase` 会拒绝任何指向内网/容器主机或带查询串/锚点的 `DOWNLOAD_BASE_URL`；当 MinIO 处于内网且未配置公网 `MINIO_PUBLIC_URL` 时自动切换 `proxyPackage` 服务端流式代理。
 *   3. 严格安装包边界与防文件名伪造：`/api/local-files` 严格限制在清单中存在 `published === true` 关联记录的 `releases/` 对象键（拦截 `media/*` 与任意非发布文件），且 `Content-Disposition` 下载文件名严格源自清洗后的清单 `fileName`，绝不反射外部 `req.query.filename`。
 */
import path from 'node:path';
import type { Response } from 'express';
import { pipeline } from 'node:stream/promises';
import { asyncRoute, isStoreUrl, sanitizeFileName, type Routes } from './http.js';
import { internalEndpoint } from './privateStorage.js';
import { assertMetadata, validObjectKey } from './storageBackend.js';
import type { ReleaseItem } from './types.js';
import type { StorageService } from './storage.js';

/** 解析并校验公开下载基地址 `DOWNLOAD_BASE_URL`（若缺失、格式非法或指向内网主机则回退为空字符串使用同源相对路径） */
export function publicDownloadBase() {
  const base = (process.env.DOWNLOAD_BASE_URL || '').replace(/\/+$/, '');
  if (!isStoreUrl(base)) return '';
  const url = new URL(base);
  return internalEndpoint(url.hostname) || url.search || url.hash ? '' : base;
}

/** 为安装包二进制响应写入标准 `application/octet-stream`、`Content-Length` 与 RFC 5987 UTF-8 文件名 `Content-Disposition` 响应头 */
function headers(res: Response, item: ReleaseItem) {
  res.type('application/octet-stream');
  if (Number.isSafeInteger(item.fileSize) && item.fileSize >= 0) res.setHeader('Content-Length', item.fileSize);
  res.setHeader('Content-Disposition', "attachment; filename*=UTF-8''" + encodeURIComponent(item.fileName));
}

/** 在乐观并发事务中再次核验目标版本仍处于已发布状态且 `objectKey` 未变，确认无误后原子递增其 `downloads` 计数 */
function countDownload(storage: StorageService, item: ReleaseItem) {
  return storage.mutateManifest((manifest) => {
    const current = manifest.releases.find((r) => r.id === item.id && r.objectKey === item.objectKey && r.published);
    if (!current) return { result: false, changed: false };
    current.downloads = (current.downloads || 0) + 1;
    return { result: true };
  });
}

/**
 * MinIO 反向代理下载管道：
 * 先成功打开上游对象流并确认客户端连接未断开，再原子记录下载计数并通过 `pipeline` 流式转发；任意一端中断或报错均确保销毁上游流防止套接字泄漏。
 */
async function proxyPackage(storage: StorageService, item: ReleaseItem, res: Response) {
  const source = await storage.getPackageStream(item.objectKey);
  if (res.destroyed) {
    source.destroy();
    return;
  }
  const stop = () => source.destroy();
  let failed = false;
  const recordFailure = () => { failed = true; };
  res.once('close', stop);
  source.once('error', recordFailure);
  try {
    if (!(await countDownload(storage, item))) {
      if (!res.destroyed) res.status(404).json({ error: '版本不存在或已下线' });
      return;
    }
    if (res.destroyed) return;
    assertMetadata(!failed);
    headers(res, item);
    await pipeline(source, res);
  } catch (error) {
    if (!res.destroyed) throw error;
  } finally {
    res.off('close', stop);
    source.off('error', recordFailure);
    source.destroy();
  }
}

/** 挂载安装包公开下载协商/代理接口与本地驱动静态文件受控分发接口 */
export function mountDownloads({ app, storage }: Routes, baseUrl: string) {
  /** 公开接口：按发布记录 `:id` 提供安装包下载（支持 `HEAD` 元数据探测、`?mode=json` 链接获取、302 预签名跳转与流式代理） */
  app.get('/api/releases/:id/download', asyncRoute(async (req, res) => {
    const manifest = await storage.readManifest();
    const item = manifest.releases.find((r) => r.id === req.params.id && r.published);
    if (!item) {
      res.status(404).json({ error: '版本不存在或已下线' });
      return;
    }
    assertMetadata(validObjectKey(item.objectKey) && item.objectKey.startsWith('releases/'));
    const json = req.query.mode === 'json';
    res.setHeader('Cache-Control', 'private, no-store');
    if (req.method === 'HEAD') {
      if (json) res.type('application/json');
      else headers(res, item);
      res.end();
      return;
    }
    if (res.destroyed) return;
    if (storage.shouldProxyDownload()) {
      if (json) {
        // The actual GET below is the only counted delivery. Never sign an internal host for a browser.
        const url = baseUrl + '/api/releases/' + encodeURIComponent(item.id) + '/download';
        res.json({ url, fileName: item.fileName });
        return;
      }
      await proxyPackage(storage, item, res);
      return;
    }
    const url = await storage.getDownloadUrl(item.objectKey, item.fileName);
    if (!(await countDownload(storage, item))) {
      res.status(404).json({ error: '版本不存在或已下线' });
      return;
    }
    if (json) res.json({ url, fileName: item.fileName });
    else res.redirect(302, url);
  }));

  /** 本地存储驱动专用安装包直传接口（兼容单段 `%2F` 与反向代理多段路径；严格限制已发布 `releases/` 清单包且文件名仅取自清单） */
  app.get(['/api/local-files/:objectKey', '/api/local-files/*'], asyncRoute(async (req, res) => {
    if (storage.getInfo().driver !== 'local') {
      res.status(404).end();
      return;
    }
    const params = req.params as Record<string, string | undefined>;
    const objectKey = String(params.objectKey ?? params[0] ?? '');
    if (!validObjectKey(objectKey) || !objectKey.startsWith('releases/')) {
      res.status(objectKey.startsWith('media/') ? 403 : 400).json({ error: '非法文件路径' });
      return;
    }
    const filePath = storage.resolveLocalFilePath(objectKey);
    const manifest = await storage.readManifest();
    const release = manifest.releases.find((item) => item.published && item.objectKey === objectKey);
    if (!release) {
      res.status(404).json({ error: '版本不存在或已下线' });
      return;
    }
    const downloadName = sanitizeFileName(release.fileName || path.basename(filePath));
    res.download(filePath, downloadName, (error) => {
      if (!error) return;
      if (res.headersSent) return res.destroy();
      const missing = (error as NodeJS.ErrnoException).code === 'ENOENT';
      res.status(missing ? 404 : 503).json({ error: missing ? '文件不存在' : '文件暂时不可用' });
    });
  }));
}
