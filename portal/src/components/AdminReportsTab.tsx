/**
 * 模块职责：管理后台“问题日志”标签页，提供用户上报问题的关键词/记录码搜索、状态筛选（待处理/已修复）、完整设备环境与运行日志明细抽屉查看、排查备注保存、一键复制原始 JSON 及记录删除/延迟清理重试。
 * 调用链与依赖：依赖 `useReportList.ts`、`useAdminActions.ts`、`src/adminApi.ts` 与 `src/utils.ts`；由 `AdminConsole.tsx` 在切换到 `reports` 标签页时按需挂载。
 * 核心约束：
 *   1. 超出 1,000 条列表窗口的直达检索：在搜索框输入形如 `NW-XXXXXX` 的完整记录码并按回车时，直接调用 `openDetail(trimmed)` 请求 `/api/admin/reports/:code`，支持精准调阅早于最新 1,000 条索引窗口的历史归档详情。
 *   2. 详情读取与更新竞态隔离：`detailRead` 引用独立跟踪当前正在打开的详情请求；`handlePatch` 与 `handleDelete` 通过比对 `active === detailRead.current` 确保旧详情的异步回调不会篡改管理员已切换查看的另一条记录。
 */
import { useEffect, useRef, useState } from 'react';
import { adminRequest, reportAdminFailure } from '../adminApi';
import { useAdminActions } from './useAdminActions';
import { useReportList } from './useReportList';
import type { IssueReportDetail, ReportStatus } from '../types';
import { formatDate } from '../utils';

/** 问题日志管理标签页组件属性 */
interface AdminReportsTabProps {
  token: string;
  onUnauthorized: () => void;
  onNotify: (msg: string) => void;
  onCountChange?: (count: number) => void;
}

/** 计算 PATCH 成功后应保留的排查备注框文本：若仅切换状态且管理员存在未保存草稿（`currentDraft !== savedBeforePatch`），绝不覆盖本地草稿 */
export function resolvePatchedAdminNote(
  currentDraft: string,
  savedBeforePatch: string,
  patchedNote: string | undefined,
  serverNote: string | undefined
): string {
  if (patchedNote !== undefined || currentDraft === savedBeforePatch) {
    return serverNote || '';
  }
  return currentDraft;
}

/** 客户端问题反馈列表检索、诊断日志阅读器与状态分诊面板组件 */
export function AdminReportsTab({
  token,
  onUnauthorized,
  onNotify,
  onCountChange
}: AdminReportsTabProps) {
  const [query, setQuery] = useState('');
  const [statusFilter, setStatusFilter] = useState<'all' | ReportStatus>('all');

  const [selected, setSelected] = useState<IssueReportDetail | null>(null);
  const [loadingDetail, setLoadingDetail] = useState(false);
  const [adminNote, setAdminNote] = useState('');
  const [localPendingCleanup, setLocalPendingCleanup] = useState<string[]>([]);

  const { reports, pendingCleanup: serverPendingCleanup, loading, refresh } = useReportList(
    token, query, statusFilter, onUnauthorized, onNotify, onCountChange
  );
  useEffect(() => {
    setLocalPendingCleanup(serverPendingCleanup);
  }, [serverPendingCleanup]);
  const pendingCleanup = Array.from(new Set([...serverPendingCleanup, ...localPendingCleanup]));

  const { run, busy } = useAdminActions({ token, onUnauthorized, onNotify, onRefresh: refresh });
  const saving = Boolean(selected && busy.has(selected.code));
  const detailRead = useRef<AbortController | null>(null);
  useEffect(() => () => detailRead.current?.abort(), [token]);
  const closeDetail = () => {
    detailRead.current?.abort();
    detailRead.current = null;
    setSelected(null);
    setLoadingDetail(false);
  };

  /** 按问题记录码异步拉取完整设备环境、客户端 IP 与脱敏运行日志明细，自动中止前序未完成的详情读取 */
  const openDetail = async (code: string) => {
    detailRead.current?.abort();
    const controller = new AbortController();
    detailRead.current = controller;
    const { signal } = controller;
    setLoadingDetail(true);
    try {
      const json = await adminRequest<{ report: IssueReportDetail }>('reports/' + encodeURIComponent(code), token, {
        signal, field: 'report'
      });
      if (signal.aborted) return;
      setSelected(json.report);
      setAdminNote(json.report.adminNote || '');
    } catch (error) {
      if (!signal.aborted) reportAdminFailure(error, onUnauthorized, onNotify);
    } finally {
      if (!signal.aborted) setLoadingDetail(false);
    }
  };

  /** 更新单条问题记录的处理状态或排查备注，并在详情面板仍指向同一会话时原地同步最新详情（保留未保存备注草稿） */
  const handlePatch = (code: string, patch: { status?: ReportStatus; adminNote?: string }) => {
    const active = detailRead.current;
    const savedBeforePatch = selected?.code === code ? (selected.adminNote || '') : '';
    return run(code, {
      request: (signal) => adminRequest<{ report: IssueReportDetail }>('reports/' + encodeURIComponent(code), token, {
        method: 'PATCH', body: patch, signal, field: 'report'
      }),
      success: ({ report }) => {
        if (active === detailRead.current) {
          setSelected(report);
          setAdminNote((current) =>
            resolvePatchedAdminNote(current, savedBeforePatch, patch.adminNote, report.adminNote)
          );
        }
        return '已更新记录 ' + code + '。';
      }
    });
  };

  /** 执行问题记录删除或针对残留墓碑幂等重试物理清理 */
  const executeDelete = (code: string, isRetry = false) => {
    const active = detailRead.current;
    const closeRemoved = () => {
      if (active === detailRead.current && selected?.code === code) closeDetail();
    };
    void run(code, {
      request: (signal) => adminRequest('reports/' + encodeURIComponent(code), token, {
        method: 'DELETE', signal, field: 'ok'
      }),
      success: () => {
        closeRemoved();
        setLocalPendingCleanup((items) => items.filter((item) => item !== code));
        return isRetry ? '已完成记录 ' + code + ' 的存储清理。' : '已删除记录 ' + code + '。';
      },
      pendingCleanup: () => {
        closeRemoved();
        setLocalPendingCleanup((items) => Array.from(new Set([...items, code])));
        return '记录 ' + code + ' 已移出列表，存储清理尚未完成。';
      }
    });
  };

  /** 二次确认后删除指定问题记录；若后端返回 `cleanupPending` 则关闭详情并登记至待重试清理队列 */
  const handleDelete = (code: string) => {
    if (!window.confirm('确认删除日志记录 ' + code + '？此操作不可恢复。')) return;
    executeDelete(code, false);
  };

  const handleCopyJson = async () => {
    if (!selected) return;
    try {
      await navigator.clipboard.writeText(JSON.stringify(selected, null, 2));
      onNotify(`已复制 ${selected.code} 完整日志 JSON`);
    } catch {
      onNotify('复制失败，请手动复制');
    }
  };

  return (
    <div className="space-y-6">
      {pendingCleanup.map((code) => (
        <button key={code} type="button" disabled={busy.has(code)}
          className="rc-text-link" onClick={() => executeDelete(code, true)}>
          重试清理 {code}
        </button>
      ))}
      {/* Search & Filter Bar */}
      <div className="rounded-[18px] border border-[#e8e8e8] bg-white p-[24px]">
        <div className="flex flex-wrap items-center justify-between gap-4">
          <div>
            <p className="eyebrow">ISSUE REPORTS</p>
            <h2 className="mt-1.5 text-[23px] font-medium text-[#18181b]">应用问题与日志收集</h2>
          </div>

          <div className="flex flex-wrap items-center gap-2.5">
            <input
              type="text"
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === 'Enter') {
                  const trimmed = query.trim().toUpperCase();
                  if (/^NW-[A-Z0-9]{4,}$/.test(trimmed)) {
                    void openDetail(trimmed);
                  } else {
                    refresh();
                  }
                }
              }}
              placeholder="输入记录码 (如 NW-XXXXXX) 或关键词"
              className="w-[260px] max-w-full h-[38px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 text-[13px] text-[#18181b] outline-none"
            />
            <select
              value={statusFilter}
              onChange={(e) => setStatusFilter(e.target.value as 'all' | ReportStatus)}
              className="h-[38px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 text-[13px] text-[#18181b] outline-none"
            >
              <option value="all">全部状态</option>
              <option value="open">待处理</option>
              <option value="resolved">已修复</option>
            </select>
            <button
              type="button"
              onClick={() => refresh()}
              className="rc-pill-soft !min-h-[38px] !px-4 !text-[13px]"
            >
              {loading ? '查询中…' : '查询'}
            </button>
          </div>
        </div>

        {/* Table */}
        <div className="mt-5 overflow-x-auto">
          {reports.length === 0 ? (
            <p className="py-10 text-center text-[14px] text-[#686d74]">
              {loading ? '正在加载问题日志…' : '暂无用户上报的问题记录'}
            </p>
          ) : (
            <table className="w-full text-left text-[13px] border-collapse">
              <thead>
                <tr className="border-b border-[#e8e8e8] text-[#686d74]">
                  <th className="py-3 pr-4 font-medium">记录码</th>
                  <th className="py-3 pr-4 font-medium">问题类型</th>
                  <th className="py-3 pr-4 font-medium">问题描述</th>
                  <th className="py-3 pr-4 font-medium">版本 / 平台</th>
                  <th className="py-3 pr-4 font-medium">日志数</th>
                  <th className="py-3 pr-4 font-medium">状态</th>
                  <th className="py-3 pr-4 font-medium">提交时间</th>
                  <th className="py-3 text-right font-medium">操作</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-[#e8e8e8]">
                {reports.map((item) => (
                  <tr
                    key={item.code}
                    className={selected?.code === item.code ? 'bg-[#f6f6f6]' : undefined}
                  >
                    <td className="py-3.5 pr-4 font-mono font-medium text-[#18181b]">
                      {item.code}
                    </td>
                    <td className="py-3.5 pr-4 text-[#18181b] whitespace-nowrap">
                      {item.issueType}
                    </td>
                    <td className="py-3.5 pr-4 text-[#5d6168] max-w-[300px] truncate">
                      {item.description}
                    </td>
                    <td className="py-3.5 pr-4 font-mono text-[#5d6168] whitespace-nowrap">
                      {item.appVersion ? `v${item.appVersion}` : '—'} · {item.platform || '—'}
                    </td>
                    <td className="py-3.5 pr-4 font-mono text-[#18181b]">{item.logCount}</td>
                    <td className="py-3.5 pr-4 whitespace-nowrap">
                      <span className={item.status === 'resolved' ? 'rc-tag' : 'rc-tag-dark'}>
                        {item.status === 'resolved' ? '已修复' : '待处理'}
                      </span>
                    </td>
                    <td className="py-3.5 pr-4 font-mono text-[#686d74] whitespace-nowrap">
                      {formatDate(item.createdAt)}
                    </td>
                    <td className="py-3.5 text-right whitespace-nowrap">
                      <div className="inline-flex items-center gap-3">
                        <button
                          type="button"
                          onClick={() => void openDetail(item.code)}
                          className="text-[#18181b] font-medium hover:opacity-55 cursor-pointer"
                        >
                          查看详情
                        </button>
                        <button
                          type="button"
                          disabled={busy.has(item.code)}
                          onClick={() => handleDelete(item.code)}
                          className="text-[#d83a36] hover:opacity-65 cursor-pointer"
                        >
                          删除
                        </button>
                      </div>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
        </div>
      </div>

      {/* Selected Report Detail */}
      {loadingDetail && (
        <div className="rounded-[18px] border border-[#e8e8e8] bg-white p-[28px] text-[14px] text-[#686d74]">
          正在加载日志详情…
        </div>
      )}

      {selected && !loadingDetail && (
        <div className="rounded-[18px] border border-[#18181b] bg-white p-[28px] space-y-6">
          <div className="flex flex-wrap items-start justify-between gap-4 border-b border-[#e8e8e8] pb-5">
            <div>
              <div className="flex items-center gap-2.5">
                <h3 className="text-[22px] font-mono font-medium text-[#18181b] m-0">
                  {selected.code}
                </h3>
                <span className={selected.status === 'resolved' ? 'rc-tag' : 'rc-tag-dark'}>
                  {selected.status === 'resolved' ? '已修复' : '待处理'}
                </span>
                <span className="rc-tag">{selected.issueType}</span>
              </div>
              <p className="mt-2 text-[13px] text-[#686d74]">
                提交时间：{formatDate(selected.createdAt)}
                {selected.clientIp ? ` · IP: ${selected.clientIp}` : ''}
                {selected.contact ? ` · 联系方式: ${selected.contact}` : ''}
              </p>
            </div>

            <div className="flex flex-wrap items-center gap-2.5">
              <button
                type="button"
                onClick={() => void handleCopyJson()}
                className="rc-pill-soft !min-h-[36px] !px-4 !text-[13px]"
              >
                复制完整 JSON
              </button>
              <button
                type="button"
                disabled={saving}
                onClick={() =>
                  void handlePatch(selected.code, {
                    status: selected.status === 'resolved' ? 'open' : 'resolved'
                  })
                }
                className="rc-pill-dark !min-h-[36px] !px-4 !text-[13px]"
              >
                {selected.status === 'resolved' ? '重新标记待处理' : '标记已修复'}
              </button>
              <button
                type="button"
                onClick={closeDetail}
                className="rc-pill-soft !min-h-[36px] !px-4 !text-[13px]"
              >
                关闭
              </button>
            </div>
          </div>

          {/* Description */}
          <div>
            <p className="text-[12px] font-medium text-[#686d74] mb-2">用户问题描述</p>
            <div className="rounded-[12px] bg-[#f6f6f6] p-4 text-[14px] leading-[1.7] text-[#18181b] whitespace-pre-wrap">
              {selected.description}
            </div>
          </div>

          {/* Device Info */}
          <div>
            <p className="text-[12px] font-medium text-[#686d74] mb-2">设备与运行环境信息</p>
            <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-3 rounded-[12px] border border-[#e8e8e8] p-4 text-[13px]">
              <div>
                <span className="text-[#686d74]">App 版本：</span>
                <span className="font-mono text-[#18181b]">
                  {selected.deviceInfo.appVersion || '—'}
                </span>
              </div>
              <div>
                <span className="text-[#686d74]">平台：</span>
                <span className="font-mono text-[#18181b]">
                  {selected.deviceInfo.platform || '—'}
                </span>
              </div>
              <div>
                <span className="text-[#686d74]">屏幕 / 视口：</span>
                <span className="font-mono text-[#18181b]">
                  {selected.deviceInfo.screen || '—'} / {selected.deviceInfo.viewport || '—'}
                </span>
              </div>
              <div>
                <span className="text-[#686d74]">语言 / 时区：</span>
                <span className="font-mono text-[#18181b]">
                  {selected.deviceInfo.language || '—'} · {selected.deviceInfo.timezone || '—'}
                </span>
              </div>
              <div>
                <span className="text-[#686d74]">接口模式：</span>
                <span className="font-mono text-[#18181b]">
                  {selected.deviceInfo.authMode || '—'} / {selected.deviceInfo.apiProtocol || '—'}
                </span>
              </div>
              <div>
                <span className="text-[#686d74]">网络在线：</span>
                <span className="font-mono text-[#18181b]">
                  {selected.deviceInfo.online === undefined
                    ? '—'
                    : selected.deviceInfo.online
                      ? '是'
                      : '否'}
                </span>
              </div>
              <div className="sm:col-span-2 lg:col-span-3 break-all">
                <span className="text-[#686d74]">User-Agent：</span>
                <span className="font-mono text-[12px] text-[#5d6168]">
                  {selected.deviceInfo.userAgent || '—'}
                </span>
              </div>
            </div>
          </div>

          {/* Admin Note */}
          <div>
            <p className="text-[12px] font-medium text-[#686d74] mb-2">排查备注</p>
            <div className="flex flex-col sm:flex-row gap-2.5">
              <input
                type="text"
                value={adminNote}
                onChange={(e) => setAdminNote(e.target.value)}
                placeholder="记录排查结论或修复版本号，如：已在 v0.1.19 修复"
                className="flex-1 h-[40px] rounded-[10px] border border-[#e8e8e8] bg-[#f6f6f6] focus:bg-white focus:border-[#18181b] px-3 text-[13px] text-[#18181b] outline-none"
              />
              <button
                type="button"
                disabled={saving}
                onClick={() => void handlePatch(selected.code, { adminNote })}
                className="rc-pill-soft !min-h-[40px] !px-5 !text-[13px]"
              >
                保存备注
              </button>
            </div>
          </div>

          {/* Logs */}
          <div>
            <p className="text-[12px] font-medium text-[#686d74] mb-2">
              运行与报错日志（共 {selected.logs.length} 条）
            </p>
            {selected.logs.length === 0 ? (
              <p className="text-[13px] text-[#686d74]">本次提交未附带运行日志。</p>
            ) : (
              <div className="max-h-[420px] overflow-y-auto rounded-[12px] bg-[#18181b] text-[#e4e4e7] p-4 font-mono text-[12px] space-y-2.5">
                {selected.logs.map((entry, idx) => (
                  <div key={`${entry.ts}-${idx}`} className="border-b border-white/10 pb-2 last:border-b-0">
                    <div className="flex flex-wrap items-center gap-2">
                      <span className="text-[#a1a1aa]">{entry.ts}</span>
                      <span
                        className={
                          entry.level === 'error'
                            ? 'text-[#f87171] font-semibold'
                            : entry.level === 'warn'
                              ? 'text-[#fbbf24] font-semibold'
                              : 'text-[#60a5fa]'
                        }
                      >
                        [{entry.level.toUpperCase()}]
                      </span>
                      <span className="text-[#d4d4d8]">[{entry.source}]</span>
                      <span className="text-white break-all">{entry.message}</span>
                    </div>
                    {entry.detail && (
                      <pre className="mt-1.5 pl-3 text-[11px] text-[#a1a1aa] whitespace-pre-wrap break-all m-0">
                        {entry.detail}
                      </pre>
                    )}
                  </div>
                ))}
              </div>
            )}
          </div>
        </div>
      )}
    </div>
  );
}
