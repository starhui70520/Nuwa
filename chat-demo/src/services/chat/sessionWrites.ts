/**
 * @fileoverview 会话与新增附件原件的按会话合并异步写盘队列与阶梯退避重试器。
 *
 * 模块职责：
 * - 按 `session.id` 合并高频连续的状态更新快照与待落盘附件 `Blob[]`，同一会话同一时刻最多运行一个 IndexedDB 写事务；
 * - 写入失败时自动按 `1000ms -> 2500ms -> 5000ms` 阶梯退避重试最多 3 次，超限后保留内存待写快照并回调 UI 标记 `sessionSaveErrors`；
 * - 在全量历史替换、删除或增量合并前提供 `waitForWrites`、`flushForMerge`、`transformPending` 与 `discard` 事务栅栏原语。
 *
 * 调用链与依赖：
 * - 上游：`./sessionStore.ts`（实例化全局 `sessionWrites`）；
 * - 下游：构造注入的 `db.saveSession` 持久化函数与错误上报器。
 *
 * 核心约束与生命周期：
 * - 即使 `sessionCache` 试图淘汰详情，只要 `sessionWrites.has(id)` 为真，待写会话与附件 `Blob` 绝不可丢弃，确保离线/配额满恢复后仍可重试落盘或供导出/预览直接读取；
 * - 每次写盘事务成功后若期间又有新版本入队，仅切片保留上次快照之后新增的 `files` 继续提交，避免大附件重复写入 IndexedDB。
 */
import type { StoredFile } from './db.js'
import type { Session } from './types.js'

type Snapshot = { session: Session; files: StoredFile[] }
type Write = (session: Session, files: StoredFile[]) => Promise<void>

/** 详情缓存可淘汰，已接收的会话及尚未落盘的原件只能由写入确认或用户删除释放。 */
export class SessionWrites {
  private readonly pending = new Map<string, Snapshot>()
  private readonly writing = new Map<string, Promise<void>>()
  private readonly timers = new Map<string, ReturnType<typeof setTimeout>>()
  private readonly attempts = new Map<string, number>()

  constructor(
    private readonly save: Write,
    private readonly paused: (id: string) => boolean,
    private readonly onSettled: (id: string, failed: boolean) => void,
    private readonly onFailure: (error: unknown) => void
  ) {}

  /** 判断指定会话是否仍有尚未确认落盘的快照或附件。 */
  has(id: string) {
    return this.pending.has(id)
  }

  /** 按会话 ID 与附件 ID 查找待写队列中的原件 `Blob`。 */
  file(id: string, fileId: string) {
    return this.pending.get(id)?.files.find((file) => file.id === fileId)?.blob
  }

  /** 保留请求当时的引用。重试完成或源会话删除后，已开始的分支和导出仍能使用这批原件。 */
  snapshot(id: string): Readonly<Snapshot> | undefined {
    const snapshot = this.pending.get(id)
    return snapshot && { session: snapshot.session, files: snapshot.files }
  }

  /** 跨所有待写会话按全局附件 ID 查找尚未落盘的原件 `Blob`（供附件预览与下载兜底）。 */
  findFile(fileId: string) {
    for (const snapshot of this.pending.values()) {
      const file = snapshot.files.find((item) => item.id === fileId)
      if (file) {
        return file.blob
      }
    }
    return undefined
  }

  /** 将会话最新快照与本轮新接管的附件原件入队，并立即调度该会话的后台写盘循环。 */
  enqueue(session: Session, files: StoredFile[] = []) {
    const previous = this.pending.get(session.id)
    const originals = previous?.files ?? []
    this.pending.set(session.id, {
      session,
      files: files.length ? [...originals, ...files] : originals,
    })
    void this.run(session.id)
  }

  private clearTimer(id: string) {
    const timer = this.timers.get(id)
    if (timer !== undefined) {
      clearTimeout(timer)
      this.timers.delete(id)
    }
  }

  private run(id: string): Promise<void> {
    const current = this.writing.get(id)
    if (current) {
      return current
    }
    if (!this.pending.has(id) || this.paused(id)) {
      return Promise.resolve()
    }
    this.clearTimer(id)
    const task = this.drain(id).finally(() => {
      this.writing.delete(id)
      // 成功回调也可能同步提交新版本。
      if (this.pending.has(id) && !this.attempts.has(id) && !this.paused(id)) {
        void this.run(id)
      }
    })
    this.writing.set(id, task)
    return task
  }

  private async drain(id: string) {
    while (!this.paused(id)) {
      const snapshot = this.pending.get(id)
      if (!snapshot) {
        return
      }
      try {
        await this.save(snapshot.session, snapshot.files)
      } catch (error) {
        this.onFailure(error)
        const attempt = (this.attempts.get(id) ?? 0) + 1
        this.attempts.set(id, attempt)
        const delay = [1000, 2500, 5000][attempt - 1]
        if (delay === undefined) {
          this.onSettled(id, true)
        } else {
          this.timers.set(
            id,
            setTimeout(() => {
              this.timers.delete(id)
              void this.run(id)
            }, delay)
          )
        }
        return
      }
      this.attempts.delete(id)
      const latest = this.pending.get(id)
      if (latest === snapshot) {
        this.pending.delete(id)
        this.onSettled(id, false)
        return
      }
      if (latest) {
        // 新版本只需继续提交上次事务未覆盖的原件。
        latest.files = latest.files.slice(snapshot.files.length)
      }
    }
  }

  /** 同步应用全库变更，避免延迟重试用旧快照重新开启已停用的记忆。 */
  transformPending(update: (session: Session) => Session | null) {
    for (const [id, snapshot] of this.pending) {
      const next = update(snapshot.session)
      if (next) {
        this.pending.set(id, { session: next, files: snapshot.files })
      }
    }
  }

  /** 清零所有待写会话的失败退避计数并立即重新触发写盘（页面切回前台或用户点击重试时调用）。 */
  retryAll() {
    for (const id of this.pending.keys()) {
      this.attempts.delete(id)
      void this.run(id)
    }
  }

  /** 等待指定会话或全部会话当前正在执行中的 IndexedDB 写事务结束。 */
  async waitForWrites(id?: string) {
    if (id !== undefined) {
      await this.writing.get(id)
    } else {
      await Promise.all(this.writing.values())
    }
  }

  /** 导入前交齐最后一版，若再次写入失败则保留快照并拒绝用旧库参与合并。 */
  async flushForMerge() {
    await this.waitForWrites()
    await Promise.all([...this.pending.keys()].map((id) => this.run(id)))
    if (this.pending.size) {
      for (const id of this.pending.keys()) {
        this.onSettled(id, true)
      }
      throw new Error('Unsaved local sessions prevent history merge')
    }
  }

  /** 放弃并清理指定会话（或全部会话）的退避定时器与内存待写快照（仅在会话已删除或全量历史替换成功后调用）。 */
  discard(id?: string) {
    for (const key of id === undefined ? this.pending.keys() : [id]) {
      this.clearTimer(key)
      this.attempts.delete(key)
      this.pending.delete(key)
    }
  }
}
