import crypto from 'node:crypto';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import cors from 'cors';
import dotenv from 'dotenv';
import express, { type NextFunction, type Request, type Response } from 'express';
import multer from 'multer';
import { StorageService } from './storage.js';
import type {
  ArticleItem,
  HarmonyStatus,
  IosStatus,
  IssueReportDetail,
  IssueReportSummary,
  Platform,
  ReleaseItem,
  ReportDeviceInfo,
  ReportLogEntry,
  ReportStatus
} from './types.js';

dotenv.config();

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PORT = Number(process.env.PORT || 3100);
const ADMIN_PASSWORD = process.env.ADMIN_PASSWORD || 'rankchord-admin';
const CI_DEPLOY_TOKEN = (process.env.CI_DEPLOY_TOKEN || '').trim();
const DOWNLOAD_BASE_URL = (process.env.DOWNLOAD_BASE_URL || '').replace(/\/+$/, '');
const TOKEN_SECRET = crypto.createHash('sha256').update(`nuwa-portal:${ADMIN_PASSWORD}`).digest('hex');

const storage = new StorageService();
const uploadDir = path.join(os.tmpdir(), 'nuwa-portal-uploads');
fs.mkdirSync(uploadDir, { recursive: true });

const upload = multer({
  dest: uploadDir,
  limits: {
    fileSize: 500 * 1024 * 1024 // 500 MB
  }
});

function createAdminToken(): string {
  const issuedAt = Date.now().toString();
  const sig = crypto.createHmac('sha256', TOKEN_SECRET).update(issuedAt).digest('hex');
  return `${issuedAt}.${sig}`;
}

function verifyAdminToken(token: string): boolean {
  const parts = token.split('.');
  if (parts.length !== 2) return false;
  const [issuedAt, sig] = parts;
  if (!issuedAt || !sig) return false;
  const expected = crypto.createHmac('sha256', TOKEN_SECRET).update(issuedAt).digest('hex');
  if (sig.length !== expected.length) return false;
  if (!crypto.timingSafeEqual(Buffer.from(sig), Buffer.from(expected))) return false;
  const ageMs = Date.now() - Number(issuedAt);
  return Number.isFinite(ageMs) && ageMs >= 0 && ageMs < 7 * 24 * 60 * 60 * 1000;
}

function requireAdmin(req: Request, res: Response, next: NextFunction): void {
  const authHeader = req.headers.authorization || '';
  const token = authHeader.startsWith('Bearer ') ? authHeader.slice(7).trim() : '';
  const isCiToken = Boolean(CI_DEPLOY_TOKEN && token && token === CI_DEPLOY_TOKEN);
  if (!token || (!isCiToken && !verifyAdminToken(token))) {
    res.status(401).json({ error: '未授权或登录已过期，请重新登录管理后台。' });
    return;
  }
  next();
}

async function computeSha256(filePath: string): Promise<string> {
  return new Promise((resolve, reject) => {
    const hash = crypto.createHash('sha256');
    const stream = fs.createReadStream(filePath);
    stream.on('data', (chunk) => hash.update(chunk));
    stream.on('end', () => resolve(hash.digest('hex')));
    stream.on('error', reject);
  });
}

function sanitizeFileName(name: string): string {
  return name.replace(/[^a-zA-Z0-9._-]/g, '_');
}

function sanitizeSlug(input: string): string {
  const cleaned = input
    .toLowerCase()
    .trim()
    .replace(/[^a-z0-9\u4e00-\u9fa5-_]+/g, '-')
    .replace(/^-+|-+$/g, '');
  return cleaned || `post-${Date.now()}`;
}

function resolveUniqueArticleSlug(articles: ArticleItem[], baseSlug: string, excludeId?: string): string {
  const taken = new Set<string>();
  for (const article of articles) {
    if (excludeId && article.id === excludeId) continue;
    taken.add(article.slug);
    taken.add(article.id);
  }
  if (!taken.has(baseSlug)) {
    return baseSlug;
  }
  let suffix = 2;
  while (taken.has(`${baseSlug}-${suffix}`)) {
    suffix += 1;
  }
  return `${baseSlug}-${suffix}`;
}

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

async function main() {
  await storage.init();

  const app = express();
  app.use(cors());
  app.use(express.json({ limit: '4mb' }));

  app.get('/api/health', (_req, res) => {
    res.json({
      ok: true,
      storage: storage.getInfo(),
      timestamp: new Date().toISOString()
    });
  });

  // --- Public Releases API ---
  app.get('/api/releases', async (_req, res) => {
    const manifest = await storage.readManifest();
    const published = manifest.releases
      .filter((r) => r.published)
      .sort((a, b) => new Date(b.createdAt).getTime() - new Date(a.createdAt).getTime());

    res.json({
      latest: getLatestByPlatform(published),
      releases: published,
      ios: manifest.ios,
      harmony: manifest.harmony,
      downloadBaseUrl: DOWNLOAD_BASE_URL,
      storageDriver: storage.getInfo().driver
    });
  });

  app.get('/api/releases/:id/download', async (req, res) => {
    const item = await storage.mutateManifest((manifest) => {
      const found = manifest.releases.find((r) => r.id === req.params.id && r.published);
      if (!found) {
        return { result: null, changed: false };
      }
      found.downloads += 1;
      return { result: { ...found }, changed: true };
    });
    if (!item) {
      res.status(404).json({ error: '版本不存在或已下线' });
      return;
    }

    if (storage.shouldProxyDownload() && req.query.mode !== 'json') {
      const stream = await storage.getPackageStream(item.objectKey);
      res.setHeader('Content-Type', 'application/octet-stream');
      res.setHeader('Content-Length', String(item.fileSize));
      res.setHeader(
        'Content-Disposition',
        `attachment; filename*=UTF-8''${encodeURIComponent(item.fileName)}`
      );
      stream.pipe(res);
      return;
    }

    const url = await storage.getDownloadUrl(item.objectKey, item.fileName);
    if (req.query.mode === 'json') {
      res.json({ url, fileName: item.fileName });
      return;
    }
    res.redirect(302, url);
  });

  // --- Public Articles API ---
  app.get('/api/articles', async (_req, res) => {
    const manifest = await storage.readManifest();
    const published = manifest.articles
      .filter((a) => a.published)
      .sort((a, b) => new Date(b.publishedAt).getTime() - new Date(a.publishedAt).getTime());
    res.json({ articles: published });
  });

  app.get('/api/articles/:slug', async (req, res) => {
    const manifest = await storage.readManifest();
    const article = manifest.articles.find(
      (a) => a.published && (a.slug === req.params.slug || a.id === req.params.slug)
    );
    if (!article) {
      res.status(404).json({ error: '文章不存在或未发布' });
      return;
    }
    res.json({ article });
  });

  // --- Media Proxy (MinIO or Local) ---
  app.get('/api/media/:objectKey', async (req, res) => {
    try {
      const objectKey = decodeURIComponent(String(req.params.objectKey));
      if (!objectKey.startsWith('media/')) {
        res.status(403).end();
        return;
      }
      const media = await storage.getMediaStream(objectKey);
      if (!media) {
        res.status(404).end();
        return;
      }
      if (media.contentType) {
        res.setHeader('Content-Type', media.contentType);
      }
      res.setHeader('Cache-Control', 'public, max-age=31536000, immutable');
      media.stream.pipe(res);
    } catch {
      res.status(400).end();
    }
  });

  app.get('/api/local-files/:objectKey', (req, res) => {
    if (storage.getInfo().driver !== 'local') {
      res.status(404).end();
      return;
    }
    try {
      const objectKey = decodeURIComponent(String(req.params.objectKey));
      const filePath = storage.resolveLocalFilePath(objectKey);
      if (!fs.existsSync(filePath)) {
        res.status(404).json({ error: '文件不存在' });
        return;
      }
      const downloadName = typeof req.query.filename === 'string' ? req.query.filename : path.basename(filePath);
      res.download(filePath, downloadName);
    } catch {
      res.status(400).json({ error: '非法文件路径' });
    }
  });

  // --- Admin Auth ---
  app.post('/api/admin/login', (req, res) => {
    const password = typeof req.body?.password === 'string' ? req.body.password : '';
    if (password !== ADMIN_PASSWORD) {
      res.status(401).json({ error: '管理密码错误' });
      return;
    }
    res.json({ token: createAdminToken() });
  });

  // --- Admin Releases ---
  app.get('/api/admin/releases', requireAdmin, async (_req, res) => {
    const manifest = await storage.readManifest();
    const sorted = [...manifest.releases].sort(
      (a, b) => new Date(b.createdAt).getTime() - new Date(a.createdAt).getTime()
    );
    res.json({
      releases: sorted,
      ios: manifest.ios,
      harmony: manifest.harmony,
      storage: storage.getInfo()
    });
  });

  app.post('/api/admin/releases', requireAdmin, upload.single('file'), async (req, res) => {
    const tempFile = req.file;
    if (!tempFile) {
      res.status(400).json({ error: '请上传安装包文件' });
      return;
    }

    try {
      const platform = req.body?.platform as Platform;
      const version = String(req.body?.version || '').trim();
      const versionCode = Number(req.body?.versionCode || 1);
      const changelog = String(req.body?.changelog || '').trim();
      const isLatest = req.body?.isLatest === 'true' || req.body?.isLatest === true;
      const published = req.body?.published !== 'false';

      if (platform !== 'android' && platform !== 'harmony') {
        res.status(400).json({ error: '不支持的平台类型' });
        return;
      }
      if (!version) {
        res.status(400).json({ error: '请填写版本号，例如 0.1.2' });
        return;
      }

      const originalName = Buffer.from(tempFile.originalname, 'latin1').toString('utf8');
      const safeName = sanitizeFileName(originalName || `nuwa-${platform}-${version}`);
      const objectKey = `releases/${platform}/${version}/${Date.now()}-${safeName}`;
      const sha256 = await computeSha256(tempFile.path);
      const contentType = tempFile.mimetype || 'application/octet-stream';

      await storage.uploadPackage(objectKey, tempFile.path, contentType);

      const newRelease = await storage.mutateManifest((manifest) => {
        if (isLatest) {
          for (const rel of manifest.releases) {
            if (rel.platform === platform) {
              rel.isLatest = false;
            }
          }
        }

        const created: ReleaseItem = {
          id: crypto.randomUUID(),
          platform,
          version,
          versionCode: Number.isFinite(versionCode) ? versionCode : 1,
          fileName: safeName,
          objectKey,
          fileSize: tempFile.size,
          sha256,
          changelog: changelog || `Nuwa ${version} 正式发布。`,
          isLatest,
          published,
          downloads: 0,
          createdAt: new Date().toISOString()
        };

        manifest.releases.unshift(created);
        return { result: created, changed: true };
      });

      res.status(201).json({ release: newRelease });
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      res.status(500).json({ error: `发布失败: ${message}` });
    } finally {
      await fsp.unlink(tempFile.path).catch(() => {});
    }
  });

  app.patch('/api/admin/releases/:id', requireAdmin, async (req, res) => {
    const updated = await storage.mutateManifest((manifest) => {
      const target = manifest.releases.find((r) => r.id === req.params.id);
      if (!target) {
        return { result: null, changed: false };
      }

      if (typeof req.body?.published === 'boolean') {
        target.published = req.body.published;
      }
      if (typeof req.body?.changelog === 'string') {
        target.changelog = req.body.changelog;
      }
      if (typeof req.body?.version === 'string' && req.body.version.trim()) {
        target.version = req.body.version.trim();
      }
      if (typeof req.body?.versionCode === 'number') {
        target.versionCode = req.body.versionCode;
      }
      if (req.body?.isLatest === true) {
        for (const rel of manifest.releases) {
          if (rel.platform === target.platform) {
            rel.isLatest = rel.id === target.id;
          }
        }
      }

      return { result: { ...target }, changed: true };
    });

    if (!updated) {
      res.status(404).json({ error: '版本不存在' });
      return;
    }

    res.json({ release: updated });
  });

  app.delete('/api/admin/releases/:id', requireAdmin, async (req, res) => {
    const removed = await storage.mutateManifest((manifest) => {
      const index = manifest.releases.findIndex((r) => r.id === req.params.id);
      if (index === -1) {
        return { result: null, changed: false };
      }
      const [item] = manifest.releases.splice(index, 1);
      return { result: item, changed: true };
    });

    if (!removed) {
      res.status(404).json({ error: '版本不存在' });
      return;
    }

    await storage.deletePackage(removed.objectKey).catch((err) => {
      console.warn('[storage] failed to remove object:', err);
    });
    res.json({ ok: true });
  });

  app.put('/api/admin/ios', requireAdmin, async (req, res) => {
    const status = req.body?.status as IosStatus;
    const url = typeof req.body?.url === 'string' ? req.body.url.trim() : '';
    const note = typeof req.body?.note === 'string' ? req.body.note.trim() : '';

    if (status !== 'coming_soon' && status !== 'testflight' && status !== 'appstore') {
      res.status(400).json({ error: '无效的 iOS 状态' });
      return;
    }

    const ios = await storage.mutateManifest((manifest) => {
      manifest.ios = {
        status,
        url,
        note: note || manifest.ios.note,
        updatedAt: new Date().toISOString()
      };
      return { result: manifest.ios, changed: true };
    });
    res.json({ ios });
  });

  app.put('/api/admin/harmony', requireAdmin, async (req, res) => {
    const status = req.body?.status as HarmonyStatus;
    const url = typeof req.body?.url === 'string' ? req.body.url.trim() : '';
    const note = typeof req.body?.note === 'string' ? req.body.note.trim() : '';

    if (status !== 'coming_soon' && status !== 'appgallery') {
      res.status(400).json({ error: '无效的 HarmonyOS 状态' });
      return;
    }

    const harmony = await storage.mutateManifest((manifest) => {
      manifest.harmony = {
        status,
        url,
        note: note || manifest.harmony.note,
        updatedAt: new Date().toISOString()
      };
      return { result: manifest.harmony, changed: true };
    });
    res.json({ harmony });
  });

  // --- Admin Articles & Media ---
  app.get('/api/admin/articles', requireAdmin, async (_req, res) => {
    const manifest = await storage.readManifest();
    const sorted = [...manifest.articles].sort(
      (a, b) => new Date(b.publishedAt).getTime() - new Date(a.publishedAt).getTime()
    );
    res.json({ articles: sorted });
  });

  app.post('/api/admin/articles', requireAdmin, async (req, res) => {
    const title = String(req.body?.title || '').trim();
    if (!title) {
      res.status(400).json({ error: '请填写文章标题' });
      return;
    }

    const baseSlug = sanitizeSlug(String(req.body?.slug || title));
    const tagsRaw = Array.isArray(req.body?.tags)
      ? req.body.tags
      : String(req.body?.tags || '')
          .split(/[,，]/)
          .map((t) => t.trim())
          .filter(Boolean);

    const article = await storage.mutateManifest((manifest) => {
      const now = new Date().toISOString();
      const slug = resolveUniqueArticleSlug(manifest.articles, baseSlug);
      const created: ArticleItem = {
        id: crypto.randomUUID(),
        slug,
        title,
        summary: String(req.body?.summary || '').trim(),
        content: String(req.body?.content || '').trim(),
        tags: tagsRaw,
        coverUrl: String(req.body?.coverUrl || '').trim(),
        author: String(req.body?.author || 'RankChord Team').trim(),
        published: req.body?.published !== false,
        featured: Boolean(req.body?.featured),
        publishedAt: String(req.body?.publishedAt || now),
        updatedAt: now
      };

      manifest.articles.unshift(created);
      return { result: created, changed: true };
    });
    res.status(201).json({ article });
  });

  app.put('/api/admin/articles/:id', requireAdmin, async (req, res) => {
    type ArticleUpdateOutcome =
      | { status: 404 }
      | { status: 409 }
      | { status: 200; article: ArticleItem };
    const outcome = await storage.mutateManifest<ArticleUpdateOutcome>((manifest) => {
      const target = manifest.articles.find((a) => a.id === req.params.id);
      if (!target) {
        return { result: { status: 404 as const }, changed: false };
      }

      if (typeof req.body?.slug === 'string' && req.body.slug.trim()) {
        const nextSlug = sanitizeSlug(req.body.slug);
        const duplicated = manifest.articles.some(
          (a) => a.id !== target.id && (a.slug === nextSlug || a.id === nextSlug)
        );
        if (duplicated) {
          return { result: { status: 409 as const }, changed: false };
        }
        target.slug = nextSlug;
      }

      if (typeof req.body?.title === 'string' && req.body.title.trim()) {
        target.title = req.body.title.trim();
      }
      if (typeof req.body?.summary === 'string') {
        target.summary = req.body.summary.trim();
      }
      if (typeof req.body?.content === 'string') {
        target.content = req.body.content;
      }
      if (req.body?.tags !== undefined) {
        target.tags = Array.isArray(req.body.tags)
          ? req.body.tags
          : String(req.body.tags)
              .split(/[,，]/)
              .map((t: string) => t.trim())
              .filter(Boolean);
      }
      if (typeof req.body?.coverUrl === 'string') {
        target.coverUrl = req.body.coverUrl.trim();
      }
      if (typeof req.body?.author === 'string' && req.body.author.trim()) {
        target.author = req.body.author.trim();
      }
      if (typeof req.body?.published === 'boolean') {
        target.published = req.body.published;
      }
      if (typeof req.body?.featured === 'boolean') {
        target.featured = req.body.featured;
      }
      target.updatedAt = new Date().toISOString();

      return { result: { status: 200 as const, article: { ...target } }, changed: true };
    });

    if (outcome.status === 404) {
      res.status(404).json({ error: '文章不存在' });
      return;
    }
    if (outcome.status === 409) {
      res.status(409).json({ error: '文章短链接已被其他文章占用，请更换其他短链接' });
      return;
    }
    res.json({ article: outcome.article });
  });

  app.delete('/api/admin/articles/:id', requireAdmin, async (req, res) => {
    const deleted = await storage.mutateManifest((manifest) => {
      const idx = manifest.articles.findIndex((a) => a.id === req.params.id);
      if (idx === -1) {
        return { result: false, changed: false };
      }
      manifest.articles.splice(idx, 1);
      return { result: true, changed: true };
    });
    if (!deleted) {
      res.status(404).json({ error: '文章不存在' });
      return;
    }
    res.json({ ok: true });
  });

  app.post('/api/admin/media', requireAdmin, upload.single('file'), async (req, res) => {
    const tempFile = req.file;
    if (!tempFile) {
      res.status(400).json({ error: '请选择图片文件' });
      return;
    }
    try {
      const originalName = Buffer.from(tempFile.originalname, 'latin1').toString('utf8');
      const safeName = sanitizeFileName(originalName || 'image.png');
      const objectKey = `media/${Date.now()}-${safeName}`;
      await storage.uploadPackage(objectKey, tempFile.path, tempFile.mimetype || 'image/png');
      res.status(201).json({
        objectKey,
        url: `/api/media/${encodeURIComponent(objectKey)}`
      });
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      res.status(500).json({ error: `图片上传失败: ${message}` });
    } finally {
      await fsp.unlink(tempFile.path).catch(() => {});
    }
  });

  // ---- Issue & Log Reports (Public submit + Admin review) ----
  const REPORT_CODE_ALPHABET = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
  const reportRateMap = new Map<string, number[]>();

  function generateReportCode(existing: Set<string>): string {
    for (let attempt = 0; attempt < 20; attempt++) {
      let suffix = '';
      const bytes = crypto.randomBytes(6);
      for (let i = 0; i < 6; i++) {
        suffix += REPORT_CODE_ALPHABET[bytes[i] % REPORT_CODE_ALPHABET.length];
      }
      const code = `NW-${suffix}`;
      if (!existing.has(code)) return code;
    }
    return `NW-${Date.now().toString(36).toUpperCase().slice(-6)}`;
  }

  function sanitizeLogEntries(raw: unknown): ReportLogEntry[] {
    if (!Array.isArray(raw)) return [];
    const out: ReportLogEntry[] = [];
    for (const entry of raw.slice(-200)) {
      if (!entry || typeof entry !== 'object') continue;
      const obj = entry as Record<string, unknown>;
      const rawLevel = String(obj.level || 'info').toLowerCase();
      const level: ReportLogEntry['level'] =
        rawLevel === 'error' || rawLevel === 'warn' ? rawLevel : 'info';
      out.push({
        ts: String(obj.ts || new Date().toISOString()).slice(0, 40),
        level,
        source: String(obj.source || 'app').slice(0, 80),
        message: String(obj.message || '').slice(0, 1000),
        detail: obj.detail ? String(obj.detail).slice(0, 3000) : undefined
      });
    }
    return out;
  }

  function sanitizeDeviceInfo(raw: unknown): ReportDeviceInfo {
    if (!raw || typeof raw !== 'object') return {};
    const obj = raw as Record<string, unknown>;
    const pick = (k: string, max = 300) =>
      typeof obj[k] === 'string' ? (obj[k] as string).trim().slice(0, max) : undefined;
    return {
      appVersion: pick('appVersion', 64),
      platform: pick('platform', 64),
      userAgent: pick('userAgent', 500),
      language: pick('language', 40),
      screen: pick('screen', 64),
      viewport: pick('viewport', 64),
      online: typeof obj.online === 'boolean' ? obj.online : undefined,
      timezone: pick('timezone', 64),
      apiProtocol: pick('apiProtocol', 32),
      authMode: pick('authMode', 32)
    };
  }

  app.post('/api/reports', async (req, res) => {
    try {
      const forwarded = String(req.headers['x-forwarded-for'] || '').split(',')[0].trim();
      const clientIp = forwarded || req.ip || 'unknown';
      const now = Date.now();
      const windowMs = 10 * 60 * 1000;
      const hits = (reportRateMap.get(clientIp) || []).filter((t) => now - t < windowMs);
      if (hits.length >= 15) {
        res.status(429).json({ error: '提交过于频繁，请稍后再试' });
        return;
      }
      hits.push(now);
      reportRateMap.set(clientIp, hits);

      const issueType = String(req.body?.issueType || '').trim().slice(0, 80);
      const description = String(req.body?.description || '').trim().slice(0, 4000);
      const contact = String(req.body?.contact || '').trim().slice(0, 120) || undefined;

      if (!issueType) {
        res.status(400).json({ error: '请选择遇到的问题类型' });
        return;
      }
      if (!description) {
        res.status(400).json({ error: '请填写问题描述' });
        return;
      }

      const deviceInfo = sanitizeDeviceInfo(req.body?.deviceInfo);
      const logs = sanitizeLogEntries(req.body?.logs);

      const { code, nowIso } = await storage.withReportsLock(async () => {
        const index = await storage.readReportsIndex();
        const existingCodes = new Set(index.map((item) => item.code));
        const generatedCode = generateReportCode(existingCodes);
        const createdIso = new Date().toISOString();

        const summary: IssueReportSummary = {
          code: generatedCode,
          issueType,
          description,
          contact,
          status: 'open',
          appVersion: deviceInfo.appVersion,
          platform: deviceInfo.platform,
          logCount: logs.length,
          createdAt: createdIso,
          updatedAt: createdIso
        };

        const detail: IssueReportDetail = {
          ...summary,
          deviceInfo,
          logs,
          clientIp
        };

        await storage.writeReportDetail(detail);
        index.unshift(summary);
        if (index.length > 1000) {
          index.length = 1000;
        }
        await storage.writeReportsIndex(index);
        return { code: generatedCode, nowIso: createdIso };
      });

      res.status(201).json({ code, createdAt: nowIso });
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      res.status(500).json({ error: `日志上报失败: ${message}` });
    }
  });

  app.get('/api/admin/reports', requireAdmin, async (req, res) => {
    const q = String(req.query.q || '').trim().toLowerCase();
    const statusFilter = String(req.query.status || '').trim().toLowerCase();
    let list = await storage.readReportsIndex();
    if (statusFilter === 'open' || statusFilter === 'resolved') {
      list = list.filter((item) => item.status === statusFilter);
    }
    if (q) {
      list = list.filter(
        (item) =>
          item.code.toLowerCase().includes(q) ||
          item.issueType.toLowerCase().includes(q) ||
          item.description.toLowerCase().includes(q) ||
          (item.appVersion || '').toLowerCase().includes(q) ||
          (item.platform || '').toLowerCase().includes(q) ||
          (item.contact || '').toLowerCase().includes(q)
      );
    }
    res.json({ reports: list });
  });

  app.get('/api/admin/reports/:code', requireAdmin, async (req, res) => {
    const code = String(req.params.code || '').trim().toUpperCase();
    const detail = await storage.readReportDetail(code);
    if (!detail) {
      res.status(404).json({ error: '未找到该记录码对应的日志' });
      return;
    }
    res.json({ report: detail });
  });

  app.patch('/api/admin/reports/:code', requireAdmin, async (req, res) => {
    const code = String(req.params.code || '').trim().toUpperCase();
    const detail = await storage.withReportsLock(async () => {
      const current = await storage.readReportDetail(code);
      if (!current) {
        return null;
      }

      const nextStatus = req.body?.status as ReportStatus | undefined;
      if (nextStatus === 'open' || nextStatus === 'resolved') {
        current.status = nextStatus;
      }
      if (typeof req.body?.adminNote === 'string') {
        current.adminNote = req.body.adminNote.trim().slice(0, 1000) || undefined;
      }
      current.updatedAt = new Date().toISOString();

      await storage.writeReportDetail(current);

      const index = await storage.readReportsIndex();
      const target = index.find((item) => item.code === code);
      if (target) {
        target.status = current.status;
        target.adminNote = current.adminNote;
        target.updatedAt = current.updatedAt;
        await storage.writeReportsIndex(index);
      }
      return current;
    });

    if (!detail) {
      res.status(404).json({ error: '未找到该记录码对应的日志' });
      return;
    }

    res.json({ report: detail });
  });

  app.delete('/api/admin/reports/:code', requireAdmin, async (req, res) => {
    const code = String(req.params.code || '').trim().toUpperCase();
    const deleted = await storage.withReportsLock(async () => {
      const index = await storage.readReportsIndex();
      const next = index.filter((item) => item.code !== code);
      if (next.length === index.length) {
        return false;
      }
      await storage.writeReportsIndex(next);
      await storage.deleteReportDetail(code);
      return true;
    });
    if (!deleted) {
      res.status(404).json({ error: '未找到该记录码对应的日志' });
      return;
    }
    res.json({ ok: true });
  });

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

  app.listen(PORT, () => {
    console.log(`[nuwa-portal] Server running on http://localhost:${PORT}`);
  });
}

main().catch((err) => {
  console.error('[nuwa-portal] Fatal startup error:', err);
  process.exit(1);
});
