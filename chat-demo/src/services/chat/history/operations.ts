/**
 * @fileoverview 历史目录与归档暂存区的跨标签页串行互斥队列。
 *
 * 模块职责：
 * - 统一串行化所有会读写暂存表或改变历史会话目录结构的操作（导入、导出、全量替换、单会话删除、分支克隆、批量维护）；
 * - 在支持 Web Locks API 的浏览器中通过 `nuwa-history-staging` 跨标签页互斥锁防止多标签并发污染 `sessionsStaging` / `filesStaging`。
 *
 * 调用链与依赖：
 * - 上游：`../sessionStore.ts`、`../backup.ts`；
 * - 下游：浏览器 `navigator.locks`（不可用时自动降级为单页内存 Promise 链串行）。
 *
 * 核心约束：
 * - 单个排队的任务抛出异常时仅向其自身调用方拒绝 Promise，内部队列尾指针自动吞掉异常继续推进，绝不阻塞后续任务；
 * - 锁回调内不得再次同步/异步递归请求同一 `historyOperations.run`，否则会造成 Web Lock 死锁。
 */

/** 所有会改变历史目录的归档操作共用同一个入口。队列失败不阻断后续任务。 */
export class HistoryOperations {
  private tail: Promise<unknown> = Promise.resolve()

  /** 将异步归档或目录变更操作排入本页队列并在可用时加跨标签页互斥锁执行。 */
  run<T>(operation: () => Promise<T>): Promise<T> {
    const task = this.tail.then(() =>
      typeof navigator !== 'undefined' && navigator.locks
        ? navigator.locks.request('nuwa-history-staging', operation)
        : operation()
    )
    this.tail = task.catch(() => {})
    return task
  }
}

/** 全局共享的历史目录与归档操作串行协调器单例。 */
export const historyOperations = new HistoryOperations()
