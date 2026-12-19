/**
 * 模块职责：挂载客户端构建版本公开查询（`/api/releases`）以及管理后台安装包上传发布、元数据更新、安全撤回与 iOS / HarmonyOS 应用商店跳转配置接口。
 * 调用链与依赖：依赖 `downloads.ts`（`mountDownloads` / `publicDownloadBase`）、`http.ts` 与 `StorageService`（`publishRelease` / `withdrawRelease` / `mutateManifest`）；由 `index.ts` 挂载，对接前端 `PublicPortal.tsx` 与 `AdminBuilds.tsx`。
 * 核心约束：
 *   1. 公开视图安全净化：`GET /api/releases` 仅暴露 `published === true` 的构建记录，并对历史数据中的 `ios.url` 与 `harmony.url` 再次执行 `isStoreUrl` 清洗，确保不安全旧链接不会被推送给前端。
 *   2. 端到端完整性校验：上传安装包（上限 500 MB）先在临时目录流式计算 SHA-256，再交由 `storage.publishRelease` 执行预登记、对象写入与回读哈希二次核验，并在 `finally` 中必删 Multer 临时文件。
 *   3. 异步延迟清理契约：`DELETE /api/admin/releases/:id` 若已完成清单下线但底层对象因锁占用或存储异常暂未物理删除，返回 HTTP 202 `{ ok: true, cleanupPending: true }` 提示管理台展示可重试清理入口。
 */
import crypto from 'node:crypto';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import { mountDownloads, publicDownloadBase } from './downloads.js';
import { asyncRoute, sanitizeFileName, isStoreUrl, type Routes } from './http.js';
import type { HarmonyStatus, IosStatus, Platform, ReleaseItem } from './types.js';

/** 流式读取本地临时安装包文件并计算其小写十六进制 SHA-256 校验和 */
async function computeSha256(filePath: string): Promise<string> {
  return new Promise((resolve, reject) => {
    const hash = crypto.createHash('sha256');
    const stream = fs.createReadStream(filePath);
    stream.on('data', (chunk) => hash.update(chunk));
    stream.on('end', () => resolve(hash.digest('hex')));
    stream.on('error', reject);
  });
}

/** 解析并校验构建号为正安全整数（`>= 1`）；仅在缺省/空串且提供 `fallback` 时回退默认值，非法输入返回 `null` */
function parsePositiveVersionCode(raw: unknown, fallback?: number): number | null {
  if (raw === undefined || (typeof raw === 'string' && raw.trim() === '')) {
    return fallback ?? null;
  }
  if (typeof raw !== 'number' && typeof raw !== 'string') return null;
  const parsed = Number(raw);
  return Number.isSafeInteger(parsed) && parsed >= 1 ? parsed : null;
}

/** 从已发布构建列表中按平台提取推荐最新版本（优先匹配显式 `isLatest === true`，无显式标记时回退最新 `createdAt`） */
function getLatestByPlatform(releases: ReleaseItem[]): Record<Platform, ReleaseItem | null> {
  const published = releases.filter((r) => r.published);
  const pick = (platform: Platform): ReleaseItem | null => {
    const list = published.filter((r) => r.platform === platform);
    if (list.length === 0) return null;
    const explicit = list.find((r) => r.isLatest);
    if (explicit) return explicit;
    return [...list].sort((a, b) => new Date(b.createdAt).getTime() - new Date(a.createdAt).getTime())[0] ?? null;
  };
  return {
    android: pick('android'),
    harmony: pick('harmony')
  };
}

/** 注册安装包下载路由、公开版本查询路由以及管理端版本与商店配置 CRUD 路由 */
export function mountReleases(routes: Routes) {
  const { app, storage, requireAdmin, upload } = routes;
  const downloadBaseUrl = publicDownloadBase();
  mountDownloads(routes, downloadBaseUrl);
  /** 公开接口：返回各平台最新推荐包、已发布历史版本列表及经 URL 安全校验的 iOS/鸿蒙商店跳转状态 */
  app.get('/api/releases', asyncRoute(async (_req, res) => {
    const manifest = await storage.readManifest();
    const published = manifest.releases
      .filter((r) => r.published)
      .sort((a, b) => new Date(b.createdAt).getTime() - new Date(a.createdAt).getTime());

    res.json({
      latest: getLatestByPlatform(published),
      releases: published,
      ios: { ...manifest.ios, url: isStoreUrl(manifest.ios.url) ? manifest.ios.url : '' },
      harmony: { ...manifest.harmony, url: isStoreUrl(manifest.harmony.url) ? manifest.harmony.url : '' },
      downloadBaseUrl,
      storageDriver: storage.getInfo().driver
    });
  }));

  /** 管理端接口：返回全量构建记录（含已下架版本）、待重试清理撤回 ID 列表、商店配置及存储连接摘要 */
  app.get('/api/admin/releases', requireAdmin, asyncRoute(async (_req, res) => {
    const manifest = await storage.readManifest();
    const sorted = [...manifest.releases].sort(
      (a, b) => new Date(b.createdAt).getTime() - new Date(a.createdAt).getTime()
    );
    res.json({
      releases: sorted,
      pendingWithdrawals: (manifest.pendingPackages || [])
        .filter((ticket) => ticket.action === 'withdraw').map((ticket) => ticket.id),
      ios: manifest.ios,
      harmony: manifest.harmony,
      storage: storage.getInfo()
    });
  }));

  /** 管理端接口：接收 Multipart 安装包文件上传，计算 SHA-256 并通过两阶段发布流程原子上线新版本 */
  app.post('/api/admin/releases', requireAdmin, upload.single('file'), asyncRoute(async (req, res) => {
    const tempFile = req.file;
    if (!tempFile) {
      res.status(400).json({ error: '请上传安装包文件' });
      return;
    }

    try {
      const platform = req.body?.platform as Platform;
      const version = String(req.body?.version || '').trim();
      const versionCode = parsePositiveVersionCode(req.body?.versionCode, 1);
      const changelog = String(req.body?.changelog || '').trim();
      const isLatest = req.body?.isLatest === 'true' || req.body?.isLatest === true;
      const published = req.body?.published !== 'false' && req.body?.published !== false;

      if (platform !== 'android' && platform !== 'harmony') {
        res.status(400).json({ error: '不支持的平台类型' });
        return;
      }
      if (!version) {
        res.status(400).json({ error: '请填写版本号，例如 0.1.2' });
        return;
      }
      if (versionCode === null) {
        res.status(400).json({ error: '构建号必须是大于 0 的整数' });
        return;
      }
      if (!published && isLatest) {
        res.status(400).json({ error: '未上架的版本不能设为最新推荐版本' });
        return;
      }

      const originalName = Buffer.from(tempFile.originalname, 'latin1').toString('utf8');
      const safeName = sanitizeFileName(originalName || `nuwa-${platform}-${version}`);
      const id = crypto.randomUUID();
      const segment = sanitizeFileName(version);
      const objectKey = ['releases', platform, segment, id + '-' + safeName].join('/');
      const sha256 = await computeSha256(tempFile.path);
      const created: ReleaseItem = {
        id, platform, version,
        versionCode,
        fileName: safeName,
        objectKey,
        fileSize: tempFile.size,
        sha256,
        changelog: changelog || 'Nuwa ' + version + ' 正式发布。',
        isLatest,
        published,
        downloads: 0,
        createdAt: new Date().toISOString()
      };
      const release = await storage.publishRelease(created, tempFile.path, tempFile.mimetype || 'application/octet-stream');
      res.status(201).json({ release });
    } finally {
      await fsp.unlink(tempFile.path).catch(() => {});
    }
  }));

  /** 管理端接口：部分更新指定版本的上下架状态、版本号、构建号、更新日志或同平台 `isLatest` 推荐标记（下架时自动清除 `isLatest`，禁止对未上架构建设置 `isLatest: true`） */
  app.patch('/api/admin/releases/:id', requireAdmin, asyncRoute(async (req, res) => {
    let nextVersionCode: number | undefined;
    if (req.body?.versionCode !== undefined) {
      const parsed = parsePositiveVersionCode(req.body.versionCode);
      if (parsed === null) {
        res.status(400).json({ error: '构建号必须是大于 0 的整数' });
        return;
      }
      nextVersionCode = parsed;
    }

    type PatchOutcome =
      | { status: 404 }
      | { status: 400; error: string }
      | { status: 200; release: ReleaseItem };
    const outcome = await storage.mutateManifest<PatchOutcome>((manifest) => {
      const target = manifest.releases.find((r) => r.id === req.params.id);
      if (!target) {
        return { result: { status: 404 as const }, changed: false };
      }

      const nextPublished = typeof req.body?.published === 'boolean' ? req.body.published : target.published;
      if (req.body?.isLatest === true && !nextPublished) {
        return {
          result: { status: 400 as const, error: '未上架的版本不能设为最新推荐版本' },
          changed: false
        };
      }

      if (typeof req.body?.published === 'boolean') {
        target.published = req.body.published;
        if (!target.published) {
          target.isLatest = false;
        }
      }
      if (typeof req.body?.changelog === 'string') {
        target.changelog = req.body.changelog;
      }
      if (typeof req.body?.version === 'string' && req.body.version.trim()) {
        target.version = req.body.version.trim();
      }
      if (nextVersionCode !== undefined) {
        target.versionCode = nextVersionCode;
      }
      if (req.body?.isLatest === true) {
        for (const rel of manifest.releases) {
          if (rel.platform === target.platform) {
            rel.isLatest = rel.id === target.id;
          }
        }
      } else if (req.body?.isLatest === false) {
        target.isLatest = false;
      }

      return { result: { status: 200 as const, release: { ...target } }, changed: true };
    });

    if (outcome.status === 404) {
      res.status(404).json({ error: '版本不存在' });
      return;
    }
    if (outcome.status === 400) {
      res.status(400).json({ error: outcome.error });
      return;
    }

    res.json({ release: outcome.release });
  }));

  /** 管理端接口：撤回指定版本并触发无引用安装包回收（亦可幂等重试尚未完成的 `withdraw` 票据清理） */
  app.delete('/api/admin/releases/:id', requireAdmin, asyncRoute(async (req, res) => {
    const removed = await storage.withdrawRelease(String(req.params.id));
    if (!removed) {
      res.status(404).json({ error: '版本不存在' });
      return;
    }
    if (removed.cleanupPending) {
      res.status(202).json({ ok: true, cleanupPending: true });
      return;
    }
    res.json({ ok: true });
  }));

  /** 管理端接口：更新 iOS 渠道分发状态（`coming_soon` / `testflight` / `appstore`）、商店链接与说明文案（支持传空字符串清空说明） */
  app.put('/api/admin/ios', requireAdmin, asyncRoute(async (req, res) => {
    const status = req.body?.status as IosStatus;
    const url = typeof req.body?.url === 'string' ? req.body.url.trim() : '';
    if (req.body?.note !== undefined && typeof req.body.note !== 'string') {
      res.status(400).json({ error: '说明文案格式无效' });
      return;
    }
    const note = typeof req.body?.note === 'string' ? req.body.note.trim() : undefined;

    if (status !== 'coming_soon' && status !== 'testflight' && status !== 'appstore') {
      res.status(400).json({ error: '无效的 iOS 状态' });
      return;
    }

    if (url && !isStoreUrl(url)) {
      res.status(400).json({ error: '商店地址必须是完整的 HTTP 或 HTTPS 链接。' });
      return;
    }
    const ios = await storage.mutateManifest((manifest) => {
      manifest.ios = {
        status,
        url,
        note: note !== undefined ? note : manifest.ios.note,
        updatedAt: new Date().toISOString()
      };
      return { result: manifest.ios, changed: true };
    });
    res.json({ ios });
  }));

  /** 管理端接口：更新 HarmonyOS 渠道分发状态（`coming_soon` / `appgallery`）、华为应用市场链接与说明文案（支持传空字符串清空说明） */
  app.put('/api/admin/harmony', requireAdmin, asyncRoute(async (req, res) => {
    const status = req.body?.status as HarmonyStatus;
    const url = typeof req.body?.url === 'string' ? req.body.url.trim() : '';
    if (req.body?.note !== undefined && typeof req.body.note !== 'string') {
      res.status(400).json({ error: '说明文案格式无效' });
      return;
    }
    const note = typeof req.body?.note === 'string' ? req.body.note.trim() : undefined;

    if (status !== 'coming_soon' && status !== 'appgallery') {
      res.status(400).json({ error: '无效的 HarmonyOS 状态' });
      return;
    }

    if (url && !isStoreUrl(url)) {
      res.status(400).json({ error: '商店地址必须是完整的 HTTP 或 HTTPS 链接。' });
      return;
    }
    const harmony = await storage.mutateManifest((manifest) => {
      manifest.harmony = {
        status,
        url,
        note: note !== undefined ? note : manifest.harmony.note,
        updatedAt: new Date().toISOString()
      };
      return { result: manifest.harmony, changed: true };
    });
    res.json({ harmony });
  }));

}
