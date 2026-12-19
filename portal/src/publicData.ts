/**
 * 模块职责：封装公开接口（`/api/articles`、`/api/releases`）的 HTTP 拉取、结构完整性校验与历史字段兜底归一化逻辑。
 * 调用链与依赖：依赖 `src/types.ts`；被 `usePublicData.ts`、`AdminConsole.tsx`（复用 `parseArticles` 校验管理端文章列表）及 `tests/client.test.mjs` 调用。
 * 核心约束：
 *   1. 区分空列表与损坏响应：HTTP 非 2xx 或顶层缺失 `articles` / `releases` 数组时必须抛出 `PublicDataError` 以触发重试提示，绝不能把网关 HTML 错误页静默当成“暂无文章/暂无版本”渲染。
 *   2. 历史字段防御性兜底：`parseArticles` 对缺失 `slug` 的旧记录自动回退 `article.id`，并过滤 `tags` 中的非字符串脏元素，防止列表与标签筛选渲染崩溃。
 */
import type { ArticleItem, PublicReleasesResponse } from './types';

/** 公开数据拉取或响应结构校验失败时抛出的可展示业务异常 */
export class PublicDataError extends Error {}

/** 抛出统一的服务响应结构不完整异常 */
function invalid(): never {
  throw new PublicDataError('服务返回的数据不完整，请稍后重试。');
}

/** 校验并归一化文章列表接口响应载荷，补齐缺省 `slug`、`tags`、`publishedAt` 与 `content` */
export function parseArticles(value: unknown): ArticleItem[] {
  const articles = (value as { articles?: ArticleItem[] } | null)?.articles;
  if (!Array.isArray(articles)) return invalid();
  return articles.map((article) => {
    if (!article || typeof article.id !== 'string' || typeof article.title !== 'string') return invalid();
    return {
      ...article,
      slug: typeof article.slug === 'string' && article.slug || article.id,
      tags: Array.isArray(article.tags) ? article.tags.filter((tag) => typeof tag === 'string') : [],
      publishedAt: typeof article.publishedAt === 'string' ? article.publishedAt : '',
      content: typeof article.content === 'string' ? article.content : ''
    };
  });
}

/** 校验公开构建版本接口响应载荷是否包含有效的 `latest` 映射与 `releases` 数组 */
export function parseReleases(value: unknown): PublicReleasesResponse {
  const data = value as PublicReleasesResponse | undefined;
  if (!data?.latest || !Array.isArray(data.releases)) return invalid();
  return data;
}

/** 支持 `AbortSignal` 取消的通用公开 API 请求加载器，统一转换 HTTP 状态码错误与 JSON 解析失败 */
export async function loadPublic<T>(path: string, parse: (value: unknown) => T, signal: AbortSignal) {
  const response = await fetch(path, { signal });
  if (!response.ok) throw new PublicDataError('服务暂时不可用（HTTP ' + response.status + '）。');
  const json = await response.json().catch(invalid);
  return parse(json);
}
