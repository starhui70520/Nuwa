/**
 * 模块职责：挂载研究文章公开查询 API（`/api/articles`、`/api/articles/:slug`）与管理后台文章 CRUD API（`/api/admin/articles`），支撑 RankChord 官网“最新研究”与“研究与技术发布”栏目。
 * 调用链与依赖：依赖 `http.ts`（`asyncRoute`）与 `StorageService`（`readManifest` / `mutateManifest`）；由 `index.ts` 在应用启动时统一挂载。
 * 核心约束：
 *   1. 草稿隔离：公开接口强制过滤 `a.published === true`，未发布草稿仅在携带 `requireAdmin` 鉴权的 `/api/admin/articles` 中可见。
 *   2. Slug 与 ID 双向防碰撞：`resolveUniqueArticleSlug` 与 `PUT` 更新冲突校验同时将现有文章的 `slug` 与 `id` 纳入占用集合，保证按 `:slug` 或 `:id` 路由查询时不会产生歧义遮蔽。
 *   3. 乐观并发安全：所有写操作均通过 `storage.mutateManifest` 闭包内完成读取、冲突校验与修改，由底层 ETag CAS 保证多实例并发编辑不丢数据。
 */
import crypto from 'node:crypto';
import { asyncRoute, isStoreUrl, type Routes } from './http.js';
import { validObjectKey } from './storageBackend.js';
import type { ArticleItem } from './types.js';

/** 解析并校验文章标签输入：仅允许逗号分隔字符串或纯字符串数组，包含非字符串元素或非法类型时返回 `null` */
function parseArticleTags(raw: unknown): string[] | null {
  if (raw === undefined || raw === null) return [];
  if (typeof raw === 'string') {
    return raw.split(/[,，]/).map((t) => t.trim()).filter(Boolean);
  }
  if (Array.isArray(raw)) {
    if (!raw.every((item) => typeof item === 'string')) return null;
    return raw.map((t) => t.trim()).filter(Boolean);
  }
  return null;
}

/** 校验文章封面图 URL：仅允许留空、安全的 `http(s)://` 外链或受控同源 `/api/media/...` 相对路径 */
function isSafeCoverUrl(value: string): boolean {
  if (!value) return true;
  if (isStoreUrl(value)) return true;
  if (!value.startsWith('/api/media/') || /[\x00-\x20\\"'<>?#]/.test(value)) return false;
  const suffix = value.slice('/api/media/'.length);
  if (!suffix) return false;
  try {
    const decoded = suffix.split('/').map(decodeURIComponent).join('/');
    const normalized = decoded.startsWith('media/') ? decoded : 'media/' + decoded;
    return validObjectKey(normalized);
  } catch {
    return false;
  }
}

/** 将用户输入的标题或短链接规范化为仅含小写字母、数字、中文及连字符/下划线的 URL Slug（全空时回退时间戳短链） */
function sanitizeSlug(input: string): string {
  const cleaned = input
    .toLowerCase()
    .trim()
    .replace(/[^a-z0-9\u4e00-\u9fa5-_]+/g, '-')
    .replace(/^-+|-+$/g, '');
  return cleaned || `post-${Date.now()}`;
}

/** 在当前文章集合中为新建或待校验文章解析不与任何既有 `slug` 或 `id` 冲突的唯一短链接（冲突时递增 `-2`、`-3` 后缀） */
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

/** 注册公开与管理端研究文章 REST 路由 */
export function mountArticles({ app, storage, requireAdmin }: Routes) {
  /** 公开接口：按发布时间倒序返回全部已发布研究文章 */
  app.get('/api/articles', asyncRoute(async (_req, res) => {
    const manifest = await storage.readManifest();
    const published = manifest.articles
      .filter((a) => a.published)
      .sort((a, b) => new Date(b.publishedAt).getTime() - new Date(a.publishedAt).getTime());
    res.json({ articles: published });
  }));

  /** 公开接口：按 `slug` 或 `id` 精确查询单篇已发布研究文章 */
  app.get('/api/articles/:slug', asyncRoute(async (req, res) => {
    const manifest = await storage.readManifest();
    const article = manifest.articles.find(
      (a) => a.published && (a.slug === req.params.slug || a.id === req.params.slug)
    );
    if (!article) {
      res.status(404).json({ error: '文章不存在或未发布' });
      return;
    }
    res.json({ article });
  }));
  /** 管理端接口：返回含未发布草稿在内的全部文章列表（按发布时间倒序） */
  app.get('/api/admin/articles', requireAdmin, asyncRoute(async (_req, res) => {
    const manifest = await storage.readManifest();
    const sorted = [...manifest.articles].sort(
      (a, b) => new Date(b.publishedAt).getTime() - new Date(a.publishedAt).getTime()
    );
    res.json({ articles: sorted });
  }));

  /** 管理端接口：创建新研究文章（自动生成唯一 Slug，严格校验字符串标签与安全封面图地址） */
  app.post('/api/admin/articles', requireAdmin, asyncRoute(async (req, res) => {
    const title = String(req.body?.title || '').trim();
    if (!title) {
      res.status(400).json({ error: '请填写文章标题' });
      return;
    }

    const tagsRaw = parseArticleTags(req.body?.tags);
    if (tagsRaw === null) {
      res.status(400).json({ error: '文章标签必须是字符串数组或逗号分隔字符串' });
      return;
    }
    if (req.body?.coverUrl !== undefined && typeof req.body.coverUrl !== 'string') {
      res.status(400).json({ error: '文章封面地址格式无效' });
      return;
    }
    const coverUrl = typeof req.body?.coverUrl === 'string' ? req.body.coverUrl.trim() : '';
    if (!isSafeCoverUrl(coverUrl)) {
      res.status(400).json({ error: '封面图地址仅支持安全的 HTTP(S) 链接或 /api/media/ 相对路径' });
      return;
    }

    const baseSlug = sanitizeSlug(String(req.body?.slug || title));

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
        coverUrl,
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
  }));

  /** 管理端接口：增量更新指定 `id` 文章的内容、短链接、标签、封面或发布状态（短链接冲突返回 HTTP 409，非法标签/封面返回 HTTP 400） */
  app.put('/api/admin/articles/:id', requireAdmin, asyncRoute(async (req, res) => {
    let nextTags: string[] | undefined;
    if (req.body?.tags !== undefined) {
      const parsed = parseArticleTags(req.body.tags);
      if (parsed === null) {
        res.status(400).json({ error: '文章标签必须是字符串数组或逗号分隔字符串' });
        return;
      }
      nextTags = parsed;
    }
    if (req.body?.coverUrl !== undefined && typeof req.body.coverUrl !== 'string') {
      res.status(400).json({ error: '文章封面地址格式无效' });
      return;
    }
    const nextCoverUrl = typeof req.body?.coverUrl === 'string' ? req.body.coverUrl.trim() : undefined;

    type ArticleUpdateOutcome =
      | { status: 400 }
      | { status: 404 }
      | { status: 409 }
      | { status: 200; article: ArticleItem };
    const outcome = await storage.mutateManifest<ArticleUpdateOutcome>((manifest) => {
      const target = manifest.articles.find((a) => a.id === req.params.id);
      if (!target) {
        return { result: { status: 404 as const }, changed: false };
      }

      if (nextCoverUrl !== undefined && nextCoverUrl !== target.coverUrl && !isSafeCoverUrl(nextCoverUrl)) {
        return { result: { status: 400 as const }, changed: false };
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
      if (nextTags !== undefined) {
        target.tags = nextTags;
      }
      if (nextCoverUrl !== undefined) {
        target.coverUrl = nextCoverUrl;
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

    if (outcome.status === 400) {
      res.status(400).json({ error: '封面图地址仅支持安全的 HTTP(S) 链接或 /api/media/ 相对路径' });
      return;
    }
    if (outcome.status === 404) {
      res.status(404).json({ error: '文章不存在' });
      return;
    }
    if (outcome.status === 409) {
      res.status(409).json({ error: '文章短链接已被其他文章占用，请更换其他短链接' });
      return;
    }
    res.json({ article: outcome.article });
  }));

  /** 管理端接口：从清单中永久移除指定 `id` 的文章记录 */
  app.delete('/api/admin/articles/:id', requireAdmin, asyncRoute(async (req, res) => {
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
  }));
}
