/**
 * 模块职责：已登录状态下的统一管理控制台工作区组件，负责并行拉取版本清单、文章列表与问题日志计数，管理三大业务标签页（应用分发管理 / 文章内容管理 / 问题日志）切换，并统一展示存储驱动状态徽章与操作反馈横幅。
 * 调用链与依赖：依赖 `src/adminApi.ts`、`src/publicData.ts`（`parseArticles`）及子面板 `AdminBuilds`、`AdminArticles`、`AdminReportsTab`；由 `AdminPanel.tsx` 在持有有效 `token` 时渲染。
 * 核心约束：
 *   1. 部分故障降级与统一 401 短路：`reload()` 并行请求三个管理接口，任一子接口发生非 401 错误仅追加至 `failed` 告警而不抹除其他成功面板数据；一旦遇到 401 则立即中止同批请求并回调 `onUnauthorized()` 退登。
 *   2. 表单草稿跨 Tab 保活：`AdminBuilds` 与 `AdminArticles` 使用 HTML `hidden` 属性而非条件卸载切换显示，保留管理员未提交的上传文件与文章草稿；退出登录时随整个 `AdminConsole` 一并卸载销毁。
 */
import { useCallback, useEffect, useRef, useState } from 'react';
import { AdminError, adminRequest } from '../adminApi';
import { parseArticles } from '../publicData';
import type { AdminReleasesResponse, ArticleItem } from '../types';
import { AdminArticles } from './AdminArticles';
import { AdminBuilds } from './AdminBuilds';
import { AdminReportsTab } from './AdminReportsTab';

/** 管理控制台顶层业务标签页标识 */
type AdminTab = 'apps' | 'articles' | 'reports';

/** 统一管理控制台组件属性 */
interface ConsoleProps {
  token: string;
  onDataChanged: () => void;
  onUnauthorized: () => void;
  onLogout: () => void;
}

/** 统一管理控制台主视图组件 */
export function AdminConsole({ token, onDataChanged, onUnauthorized, onLogout }: ConsoleProps) {
  const [tab, setTab] = useState<AdminTab>('apps');
  const [data, setData] = useState<AdminReleasesResponse | null>(null);
  const [articles, setArticles] = useState<ArticleItem[]>([]);
  const [reportsCount, setReportsCount] = useState(0);
  const [loading, setLoading] = useState(false);
  const [loadError, setLoadError] = useState('');
  const [actionMsg, setActionMsg] = useState('');
  const current = useRef<AbortController | null>(null);

  /** 并行刷新后台版本、文章与问题总数，支持重复触发时自动取消前序在途请求 */
  const reload = useCallback(async () => {
    current.current?.abort();
    const controller = new AbortController();
    current.current = controller;
    const { signal } = controller;
    setLoading(true);
    setLoadError('');
    const failed: string[] = [];
    const read = async (name: string, load: () => Promise<void>) => {
      try {
        await load();
      } catch (error) {
        if (signal.aborted) return;
        if (error instanceof AdminError && error.status === 401) {
          controller.abort();
          onUnauthorized();
          return;
        }
        failed.push(name);
      }
    };
    await Promise.all([
      read('版本', async () => {
        const next = await adminRequest<AdminReleasesResponse>('releases', token, { signal });
        if (!Array.isArray(next.releases) || !next.ios) throw new Error();
        if (!signal.aborted) setData(next);
      }),
      read('文章', async () => {
        const next = parseArticles(await adminRequest('articles', token, { signal }));
        if (!signal.aborted) setArticles(next);
      }),
      read('反馈', async () => {
        const next = await adminRequest<{ reports: unknown[] }>('reports', token, { signal });
        if (!Array.isArray(next.reports)) throw new Error();
        if (!signal.aborted) setReportsCount(next.reports.length);
      })
    ]);
    if (!signal.aborted) {
      if (failed.length) setLoadError('读取' + failed.join('、') + '失败，当前列表可能未更新。');
      setLoading(false);
    }
  }, [token, onUnauthorized]);

  useEffect(() => {
    void reload();
    return () => current.current?.abort();
  }, [reload]);

  const actions = {
    token, onUnauthorized, onNotify: setActionMsg,
    onRefresh: () => {
      onDataChanged();
      return reload();
    }
  };

  return (
    <div className="site-container py-[56px] max-[680px]:py-[36px] space-y-10">
      {/* Page Heading & Tabs */}
      <div className="flex flex-wrap items-end justify-between gap-4 border-b border-[#e8e8e8] pb-7">
        <div>
          <p className="eyebrow">UNIFIED CONSOLE</p>
          <h1 className="mt-3 text-[clamp(32px,3.4vw,46px)] font-medium tracking-[-1.2px] leading-[1.08] text-[#18181b]">
            应用与内容发布台
          </h1>
          <div className="mt-5 flex flex-wrap gap-2">
            <button
              type="button"
              onClick={() => setTab('apps')}
              className={`h-[38px] px-5 rounded-full text-[13px] font-medium transition-colors cursor-pointer ${
                tab === 'apps'
                  ? 'bg-[#18181b] text-white'
                  : 'bg-[#f6f6f6] text-[#18181b] hover:bg-[#e8e8e8]'
              }`}
            >
              应用分发管理 ({data?.releases.length ?? 0})
            </button>
            <button
              type="button"
              onClick={() => setTab('articles')}
              className={`h-[38px] px-5 rounded-full text-[13px] font-medium transition-colors cursor-pointer ${
                tab === 'articles'
                  ? 'bg-[#18181b] text-white'
                  : 'bg-[#f6f6f6] text-[#18181b] hover:bg-[#e8e8e8]'
              }`}
            >
              文章内容管理 ({articles.length})
            </button>
            <button
              type="button"
              onClick={() => setTab('reports')}
              className={`h-[38px] px-5 rounded-full text-[13px] font-medium transition-colors cursor-pointer ${
                tab === 'reports'
                  ? 'bg-[#18181b] text-white'
                  : 'bg-[#f6f6f6] text-[#18181b] hover:bg-[#e8e8e8]'
              }`}
            >
              问题日志 ({reportsCount})
            </button>
          </div>
        </div>

        <div className="flex items-center gap-3">
          {data?.storage && (
            <span className="rc-tag font-mono">
              {data.storage.minioConnected
                ? `MinIO · ${data.storage.bucket}`
                : '本地磁盘'}
            </span>
          )}
          <button
            type="button"
            onClick={onLogout}
            className="rc-pill-soft !min-h-[38px] !px-4 !text-[13px]"
          >
            退出登录
          </button>
        </div>
      </div>

      {loadError && (
        <div role="alert" className="rounded-[14px] border border-[#d83a36] bg-white px-5 py-3.5 text-[14px]">
          {loadError}
          <button type="button" className="ml-3 rc-text-link" onClick={reload}>重新读取</button>
        </div>
      )}
      {actionMsg && (
        <div role="status" className="rounded-[14px] border border-[#18181b] bg-white px-5 py-3.5 text-[14px] text-[#18181b]">
          {actionMsg}
        </div>
      )}

      {/* Keep forms mounted across tabs. Logging out unmounts the whole console, including drafts and requests. */}
      <section hidden={tab !== 'apps'}>
        <AdminBuilds {...actions} data={data} loading={loading} />
      </section>
      <section hidden={tab !== 'articles'}>
        <AdminArticles {...actions} articles={articles} />
      </section>
      {tab === 'reports' && (
        <AdminReportsTab token={token} onUnauthorized={onUnauthorized} onNotify={setActionMsg} onCountChange={setReportsCount} />
      )}
    </div>
  );
}
