/**
 * 模块职责：负责文章封面与正文配图的安全上传（`POST /api/admin/media`）及基于文件头魔数校验的流式读取分发（`GET /api/media/:objectKey` 与多段 `GET /api/media/*`）。
 * 调用链与依赖：依赖 `multer` 临时文件接收、`http.ts`（`asyncRoute` / `sanitizeFileName`）与 `StorageService`（`uploadPackage` / `getMediaStream`）；由 `index.ts` 挂载，供前端 `AdminArticles.tsx` 上传图片并供公开文章渲染引用。
 * 核心约束：
 *   1. 双端魔数强校验防存储型 XSS：上传阶段（`contentTypeOf`）与读取阶段（预读前 64 字节调用 `imageType`）均严格校验二进制魔数（含 ISOBMFF `ftyp` `mif1`/`msf1` 兼容品牌 AVIF 识别），仅放行 PNG、JPEG、GIF、WebP、AVIF 五种光栅图（拒绝 SVG/HTML/HEIC 伪装），并在响应头强制附加 `Content-Security-Policy: default-src 'none'; sandbox` 与全局 `X-Content-Type-Options: nosniff`。
 *   2. 临时文件与流资源零泄漏：上传完成后无论成功或校验失败均在 `finally` 中 `unlink` 临时文件；读取流监听 `res.once('close')` 并在 `finally` 中主动 `source.destroy()`，确保客户端中途断连时立即回收底层文件句柄或 MinIO HTTP 连接。
 *   3. 不可变长缓存与反向代理兼容：每个上传对象键均带 `crypto.randomUUID()` 前缀，返回无 `%2F` 的多段路径同时向下兼容单段编码路径，读取成功时下发 `Cache-Control: public, max-age=31536000, immutable`。
 */
import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import { Readable } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import type { Express, RequestHandler } from 'express';
import multer from 'multer';
import { asyncRoute, sanitizeFileName } from './http.js';
import { encodeObjectKeyPath, validObjectKey } from './storageBackend.js';
import type { StorageService } from './storage.js';

/** 图片文件头嗅探最大预读字节数（覆盖标准 ISOBMFF `ftyp` 主品牌与 `compatible_brands` 列表） */
const HEADER_INSPECT_BYTES = 64;

/** 基于前 64 字节二进制文件头魔数识别安全的静态图片 MIME 类型（支持 `mif1`/`msf1` 兼容品牌 AVIF，不信任扩展名或客户端声明的 Content-Type） */
export function imageType(bytes: Buffer): string | null {
  if (bytes.length >= 8 && bytes.subarray(0, 8).equals(Buffer.from('89504e470d0a1a0a', 'hex'))) {
    return 'image/png';
  }
  if (bytes.length >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return 'image/jpeg';
  }
  if (bytes.length < 12) return null;
  const tag = bytes.toString('latin1', 0, 12);
  if (/^GIF8[79]a/.test(tag)) return 'image/gif';
  if (tag.startsWith('RIFF') && tag.slice(8) === 'WEBP') return 'image/webp';
  if (tag.slice(4, 8) === 'ftyp') {
    const major = tag.slice(8, 12);
    if (major === 'avif' || major === 'avis') return 'image/avif';
    if (major === 'mif1' || major === 'msf1' || major === 'miaf') {
      const boxSize = bytes.readUInt32BE(0);
      if (boxSize >= 20 && boxSize % 4 === 0) {
        const limit = Math.min(boxSize, bytes.length, HEADER_INSPECT_BYTES);
        for (let offset = 16; offset + 4 <= limit; offset += 4) {
          const brand = bytes.toString('latin1', offset, offset + 4);
          if (brand === 'avif' || brand === 'avis') return 'image/avif';
        }
      }
    }
  }
  return null;
}

/** 打开本地临时上传文件读取首部 64 字节并探测其真实图片 MIME 类型 */
async function contentTypeOf(file: string) {
  const handle = await fs.open(file, 'r');
  try {
    const bytes = Buffer.alloc(HEADER_INSPECT_BYTES);
    const { bytesRead } = await handle.read(bytes, 0, bytes.length, 0);
    return imageType(bytes.subarray(0, bytesRead));
  } finally {
    await handle.close();
  }
}

/** 挂载公开媒体流式读取路由与管理员单张图片（上限 20 MB）上传路由 */
export function mountMedia(app: Express, storage: StorageService, auth: RequestHandler, uploadDir: string) {
  /** 公开接口：按 `media/` 前缀 `objectKey`（兼容单段 `%2F` 与反向代理多段路径）预读文件头验证真实图片格式后流式输出二进制内容 */
  app.get(['/api/media/:objectKey', '/api/media/*'], asyncRoute(async (req, res) => {
    const params = req.params as Record<string, string | undefined>;
    const key = String(params.objectKey ?? params[0] ?? '');
    if (!key.startsWith('media/') || !validObjectKey(key)) {
      res.status(403).end();
      return;
    }
    const object = await storage.getMediaStream(key);
    if (!object) {
      res.status(404).end();
      return;
    }
    const source = object.stream as Readable;
    if (res.destroyed) {
      source.destroy();
      return;
    }
    const iterator = source[Symbol.asyncIterator]();
    const close = () => source.destroy();
    res.once('close', close);
    try {
      const initial: Buffer[] = [];
      let count = 0;
      while (count < HEADER_INSPECT_BYTES) {
        const result = await iterator.next();
        if (result.done) break;
        const chunk: Buffer = Buffer.isBuffer(result.value) ? result.value : Buffer.from(result.value);
        initial.push(chunk);
        count += chunk.length;
      }
      const type = imageType(Buffer.concat(initial, Math.min(HEADER_INSPECT_BYTES, count)));
      if (!type) {
        res.status(415).end();
        return;
      }
      res.setHeader('Content-Type', type);
      res.setHeader('Content-Security-Policy', "default-src 'none'; sandbox");
      res.setHeader('Cache-Control', 'public, max-age=31536000, immutable');
      if (req.method === 'HEAD') {
        res.end();
        return;
      }
      await pipeline(Readable.from((async function* () {
        yield* initial;
        for (;;) {
          const result = await iterator.next();
          if (result.done) break;
          yield result.value;
        }
      })()), res);
    } finally {
      res.off('close', close);
      source.destroy();
    }
  }));

  const upload = multer({ dest: uploadDir, limits: { fileSize: 20 * 1024 * 1024, files: 1 } });
  /** 管理端接口：校验上传图片魔数与声明 MIME 一致后存入底层存储，返回对象键及反向代理安全的多段访问 URL */
  app.post('/api/admin/media', auth, upload.single('file'), asyncRoute(async (req, res) => {
    const file = req.file;
    if (!file) {
      res.status(400).json({ error: '请选择图片文件' });
      return;
    }
    try {
      const type = await contentTypeOf(file.path);
      if (!type || (file.mimetype && file.mimetype !== type && file.mimetype !== 'application/octet-stream')) {
        res.status(415).json({ error: '仅支持有效的 PNG、JPEG、GIF、WebP 或 AVIF 图片。' });
        return;
      }
      const name = sanitizeFileName(Buffer.from(file.originalname, 'latin1').toString('utf8'));
      const objectKey = `media/${crypto.randomUUID()}-${name}`;
      await storage.uploadPackage(objectKey, file.path, type);
      res.status(201).json({ objectKey, url: `/api/media/${encodeObjectKeyPath(objectKey)}` });
    } finally {
      await fs.unlink(file.path).catch(() => {});
    }
  }));
}
