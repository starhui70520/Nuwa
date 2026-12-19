/**
 * 模块职责：为管理后台各业务标签页提供按键防重入（`busy` 集合）、令牌变更/卸载自动取消、操作成功自动刷新以及 `cleanupPending` 延迟清理优雅降级的异步事务执行器 Hook。
 * 调用链与依赖：依赖 `src/adminApi.ts`（`AdminError` / `reportAdminFailure`）；被 `AdminBuilds.tsx`、`AdminArticles.tsx` 与 `AdminReportsTab.tsx` 共同调用。
 * 核心约束：
 *   1. 按操作键防并发连点：同一逻辑操作键 `key`（如 `'upload'`、`'editor'`、`'build-' + id`、报告 `code`）在途期间忽略重复触发，并通过 `busy.has(key)` 禁用对应交互控件。
 *   2. 会话隔离：当管理员令牌变更或组件卸载时，立即遍历 `active.current` 主动 `abort()` 全部在途变更请求，防止已登出会话的迟到响应篡改界面提示。
 */
import { useEffect, useRef, useState } from 'react';
import { AdminError, reportAdminFailure } from '../adminApi';

/** 管理端操作上下文契约：包含会话令牌、401 退登回调、全局提示横幅更新器与列表刷新函数 */
export interface AdminActions {
  token: string;
  onUnauthorized: () => void;
  onNotify: (message: string) => void;
  onRefresh: () => void | Promise<void>;
}

/** 单次管理端异步变更任务的声明式配置 */
export interface Action<T> {
  request: (signal: AbortSignal) => Promise<T>;
  success: (result: T) => string;
  pendingCleanup?: () => string;
  error?: (message: string) => void;
  refresh?: boolean;
}

/** 创建可测试的按键互斥异步动作调度内核，确保取消、原地刷新令牌或异常早退时始终在 `finally` 释放 `busy` 键 */
export function createActionRunner(onBusyChange: (keys: Set<string>) => void) {
  const active = new Map<string, AbortController>();
  const sync = () => onBusyChange(new Set(active.keys()));

  return {
    abortAll() {
      for (const task of active.values()) task.abort();
      active.clear();
      sync();
    },
    async run<T>(
      key: string,
      action: Action<T>,
      ctx: Pick<AdminActions, 'onUnauthorized' | 'onNotify' | 'onRefresh'>
    ) {
      if (active.has(key)) return;
      const controller = new AbortController();
      const { signal } = controller;
      active.set(key, controller);
      sync();
      ctx.onNotify('');
      try {
        const result = await action.request(signal);
        if (signal.aborted) return;
        ctx.onNotify(action.success(result));
        if (action.refresh !== false) await ctx.onRefresh();
      } catch (error) {
        if (signal.aborted) return;
        if (error instanceof AdminError && error.cleanupPending && action.pendingCleanup) {
          ctx.onNotify(action.pendingCleanup());
          await ctx.onRefresh();
        } else {
          reportAdminFailure(error, ctx.onUnauthorized, action.error || ctx.onNotify);
        }
      } finally {
        if (active.get(key) === controller) {
          active.delete(key);
        }
        sync();
      }
    }
  };
}

/** 管理端通用异步动作调度器 Hook，返回任务启动函数 `run(key, action)` 与当前忙碌键集合 `busy` */
export function useAdminActions({ token, onUnauthorized, onNotify, onRefresh }: AdminActions) {
  const mounted = useRef(true);
  const [busy, setBusy] = useState(new Set<string>());
  const runnerRef = useRef<ReturnType<typeof createActionRunner> | null>(null);
  if (!runnerRef.current) {
    runnerRef.current = createActionRunner((keys) => {
      if (mounted.current) setBusy(keys);
    });
  }

  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);

  useEffect(() => {
    const runner = runnerRef.current!;
    return () => {
      runner.abortAll();
    };
  }, [token]);

  function run<T>(key: string, action: Action<T>) {
    return runnerRef.current!.run(key, action, { onUnauthorized, onNotify, onRefresh });
  }

  return { run, busy };
}
