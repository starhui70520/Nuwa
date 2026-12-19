/**
 * 模块职责：管理后台“问题日志”标签页的列表查询 Hook，封装关键词输入 250ms 防抖、状态过滤、主动强制刷新（跳过防抖）与管理台顶部计数联动同步。
 * 调用链与依赖：依赖 `src/adminApi.ts`（`adminRequest` / `reportAdminFailure`）；被 `AdminReportsTab.tsx` 调用。
 * 核心约束：
 *   1. 输入防抖与主动刷新区分：用户连续键入 `query` 时延迟 250ms 再发请求以减轻后端锁竞争；但点击“查询”按钮或增删改完成后调用 `refresh()`（递增 `revision`）时立即发起零延迟请求。
 *   2. 顶部总数徽章准确性：仅当无搜索词且状态筛选为 `all` 时才回调 `onCountChange(list.length)` 更新 `AdminConsole` 标签栏上的总问题数，避免局部筛选结果覆盖全局计数。
 */
import { useCallback, useEffect, useRef, useState } from 'react';
import { adminRequest, reportAdminFailure } from '../adminApi';
import type { IssueReportSummary, ReportStatus } from '../types';

/** 问题列表状态筛选联合类型 */
type Filter = 'all' | ReportStatus;

/** 按搜索词与状态拉取 `/api/admin/reports` 摘要列表及待重试物理清理墓碑列表，并在变更或卸载时自动清理定时器与在途请求 */
export function useReportList(
  token: string,
  query: string,
  status: Filter,
  onUnauthorized: () => void,
  onNotify: (message: string) => void,
  onCountChange?: (count: number) => void
) {
  const [reports, setReports] = useState<IssueReportSummary[]>([]);
  const [pendingCleanup, setPendingCleanup] = useState<string[]>([]);
  const [loading, setLoading] = useState(false);
  const [revision, setRevision] = useState(0);
  const refresh = useCallback(() => setRevision(value => value + 1), []);
  const previousRevision = useRef(0);

  useEffect(() => {
    if (!token) return;
    const filter = query.trim();
    const controller = new AbortController();
    const { signal } = controller;
    const force = previousRevision.current !== revision;
    previousRevision.current = revision;
    setLoading(true);

    const load = async () => {
      const params = new URLSearchParams();
      if (filter) params.set('q', filter);
      if (status !== 'all') params.set('status', status);
      const search = params.toString();
      try {
        const { reports: list, pendingCleanup: pending } = await adminRequest<{
          reports: IssueReportSummary[];
          pendingCleanup?: string[];
        }>(
          'reports' + (search ? '?' + search : ''), token, { signal, field: 'reports' }
        );
        if (signal.aborted) return;
        if (!Array.isArray(list)) throw new Error();
        setReports(list);
        setPendingCleanup(
          Array.isArray(pending) ? pending.filter((code): code is string => typeof code === 'string') : []
        );
        if (!filter && status === 'all') onCountChange?.(list.length);
      } catch (error) {
        if (!signal.aborted) reportAdminFailure(error, onUnauthorized, onNotify);
      } finally {
        if (!signal.aborted) setLoading(false);
      }
    };
    const timer = window.setTimeout(() => void load(), filter && !force ? 250 : 0);
    return () => {
      window.clearTimeout(timer);
      controller.abort();
    };
  }, [token, query, status, onUnauthorized, onNotify, onCountChange, revision]);

  return { reports, pendingCleanup, loading, refresh };
}
