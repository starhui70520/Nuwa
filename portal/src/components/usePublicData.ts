/**
 * 模块职责：管理官网公开构建版本（`/api/releases`）与研究文章（`/api/articles`）的并行异步加载、竞态取消与手动刷新状态。
 * 调用链与依赖：依赖 `src/publicData.ts`（`loadPublic` / `parseReleases` / `parseArticles`）；由根组件 `App.tsx` 调用，并在管理后台发生数据变更时通过 `onDataChanged -> refresh` 联动刷新公开视图。
 * 核心约束：
 *   1. 故障隔离：`builds` 与 `research` 各自维护独立的 `AbortController`、`loading` 与 `error` 状态，任一接口慢响应或报错绝不阻塞另一栏目的正常渲染。
 *   2. 竞态防护：连续调用 `refresh()` 或组件卸载时主动 `abort()` 前序在途请求，且仅在 `!request.signal.aborted` 时提交状态更新。
 */
import { useCallback, useEffect, useRef, useState } from 'react';
import { loadPublic, parseArticles, parseReleases, PublicDataError } from '../publicData';

/** 封装单个公开 API 资源的可取消加载、错误捕获与手动重试状态机 */
function useResource<T>(path: string, parse: (value: unknown) => T) {
  const active = useRef<AbortController | null>(null);
  const [data, setData] = useState<T | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const refresh = useCallback(async () => {
    active.current?.abort();
    const request = new AbortController();
    active.current = request;
    setLoading(true);
    setError(null);
    try {
      const next = await loadPublic(path, parse, request.signal);
      if (!request.signal.aborted) setData(next);
    } catch (reason) {
      if (!request.signal.aborted) {
        setError(reason instanceof PublicDataError ? reason.message : '连接失败，请检查网络后重试。');
      }
    } finally {
      if (!request.signal.aborted) setLoading(false);
    }
  }, [path, parse]);

  useEffect(() => {
    void refresh();
    return () => active.current?.abort();
  }, [refresh]);

  return { data, loading, error, refresh };
}

/** 并行订阅客户端发布列表与研究文章列表，并提供一键同步刷新的组合 Hook */
export function usePublicData() {
  // A slow or failed request must not suppress the other section of the site.
  const builds = useResource('/api/releases', parseReleases);
  const research = useResource('/api/articles', parseArticles);
  const refresh = useCallback(() => {
    void builds.refresh();
    void research.refresh();
  }, [builds.refresh, research.refresh]);
  return { builds, research, refresh };
}
