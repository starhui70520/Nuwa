/**
 * 模块职责：Portal Express 服务端主入口与应用工厂（`createPortalApp`），负责初始化 `StorageService`、装配安全响应头/CORS/JSON 解析/Multer 上传中间件、挂载全部业务路由、提供 `/api/health` 探针、在生产模式下托管前端构建产物并统一拦截脱敏全局异常。
 * 调用链与依赖：汇总调用 `storage.ts`、`access.ts`、`releases.ts`、`articles.ts`、`media.ts` 与 `reports.ts`；既作为 CLI 主进程直接监听 `PORT`（默认 3100）启动，也被 `tests/fixtures.mjs` 导入用于集成测试。
 * 核心约束：
 *   1. 启动失败即刻熔断：`createPortalApp` 在挂载路由前同步等待 `await storage.init()`，存储配置错误或元数据损坏时直接拒绝启动并以 `exitCode = 1` 退出，绝不带病提供脏服务。
 *   2. 匿名探针无锁只读与错误响应零泄密：`/api/health` 以无锁只读方式实测清单与报告索引可达性（绝不抢占或写入分布式租约锁），且显式剥离 `endpoint`、`bucket` 与底层异常原文；全局错误中间件仅区分 413（超大负载）、400（格式/Multer 错误）及 503（`cleanup-pending` 或通用存储不可用），绝不回显堆栈、路径或密钥。
 *   3. 生产静态缓存分级：带哈希指纹的静态资源启用 `30d, immutable` 长缓存，而 HTML 入口文件与 SPA 回退路由强制覆盖为短缓存（`max-age=60, s-maxage=300`）以保证发版及时生效。
 */
import fsp from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import cors from 'cors';
import dotenv from 'dotenv';
import express, { type NextFunction, type Request, type Response } from 'express';
import multer from 'multer';
import { StorageService } from './storage.js';
import { StorageFailure } from './storageBackend.js';
import { configureAccess } from './access.js';
import { asyncRoute } from './http.js';
import { mountArticles } from './articles.js';
import { mountMedia } from './media.js';
import { mountReleases } from './releases.js';
import { mountReports } from './reports.js';

dotenv.config();

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PORT = Number(process.env.PORT || 3100);

/**
 * 创建并初始化完整的 Portal Express 应用实例（支持测试注入自定义 `StorageService` 与临时上传目录）。
 */
export async function createPortalApp(
  storage = new StorageService(),
  uploadDir = path.join(os.tmpdir(), 'nuwa-portal-uploads')
) {
  await storage.init();
  await fsp.mkdir(uploadDir, { recursive: true });
  const upload = multer({ dest: uploadDir, limits: { fileSize: 500 * 1024 * 1024 } });

  const app = express();
  app.use(cors());
  app.use(express.json({ limit: '4mb' }));
  app.disable('x-powered-by');
  app.use((_req, res, next) => {
    res.setHeader('X-Content-Type-Options', 'nosniff');
    next();
  });
  const requireAdmin = configureAccess(app);
  const routes = { app, storage, upload, requireAdmin };
  mountReleases(routes);
  mountArticles(routes);
  mountMedia(app, storage, requireAdmin, uploadDir);
  mountReports(routes);

  /** 公开健康检查探针：无锁只读探测清单与问题日志索引可读性，返回脱敏后的存储健康与待清理队列计数 */
  app.get('/api/health', asyncRoute(async (_req, res) => {
    let ok = true;
    try {
      await storage.readManifest();
      await storage.readReportsIndex();
    } catch {
      ok = false;
    }
    const { driver, minioConfigured, minioConnected, pendingPackageCleanup, pendingReportCleanup } = storage.getInfo();
    res.status(ok ? 200 : 503).json({
      ok,
      storage: { driver, minioConfigured, minioConnected, pendingPackageCleanup, pendingReportCleanup },
      timestamp: new Date().toISOString()
    });
  }));

  if (process.env.NODE_ENV === 'production') {
    const clientDir = path.resolve(__dirname, '../client');
    app.use(
      express.static(clientDir, {
        maxAge: '30d',
        immutable: true,
        setHeaders: (res, filePath) => {
          if (filePath.endsWith('.html')) {
            res.setHeader('Cache-Control', 'public, max-age=60, s-maxage=300');
          }
        }
      })
    );
    app.get('*', (_req, res) => {
      res.setHeader('Cache-Control', 'public, max-age=60, s-maxage=300');
      res.sendFile(path.join(clientDir, 'index.html'));
    });
  }

  /** 全局兜底错误中间件：拦截超限上传、非法 JSON/URI 及 `StorageFailure`，统一输出安全脱敏的中文错误响应 */
  app.use((error: unknown, _req: Request, res: Response, _next: NextFunction) => {
    if (res.headersSent) {
      res.destroy();
      return;
    }
    const tooLarge = (error instanceof multer.MulterError && error.code === 'LIMIT_FILE_SIZE') ||
      (error instanceof Error && 'type' in error && error.type === 'entity.too.large');
    if (tooLarge || error instanceof multer.MulterError || error instanceof SyntaxError || error instanceof URIError) {
      res.status(tooLarge ? 413 : 400)
        .json({ error: '请求格式或文件大小不符合要求' });
      return;
    }
    const pending = error instanceof StorageFailure && error.reason === 'cleanup-pending';
    console.warn('[storage]', pending ? 'cleanup-pending' : 'request-failed');
    res.status(503).json({
      error: pending ? '已记录删除请求，存储清理尚未完成，请稍后重试。' : '存储暂时不可用，请稍后重试。',
      ...(pending ? { cleanupPending: true } : {})
    });
  });
  return app;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  createPortalApp().then((app) => {
    app.listen(PORT, () => console.info('[nuwa-portal] server started', PORT));
  }).catch((error: unknown) => {
    console.error('[nuwa-portal] startup failed', error instanceof StorageFailure ? error.reason : 'unavailable');
    process.exitCode = 1;
  });
}
