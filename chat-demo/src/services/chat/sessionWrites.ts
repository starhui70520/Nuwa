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

  has(id: string) {
    return this.pending.has(id)
  }

  file(id: string, fileId: string) {
    return this.pending.get(id)?.files.find((file) => file.id === fileId)?.blob
  }

  /** 保留请求当时的引用。重试完成或源会话删除后，已开始的分支和导出仍能使用这批原件。 */
  snapshot(id: string): Readonly<Snapshot> | undefined {
    const snapshot = this.pending.get(id)
    return snapshot && { session: snapshot.session, files: snapshot.files }
  }

  findFile(fileId: string) {
    for (const snapshot of this.pending.values()) {
      const file = snapshot.files.find((item) => item.id === fileId)
      if (file) {
        return file.blob
      }
    }
    return undefined
  }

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

  retryAll() {
    for (const id of this.pending.keys()) {
      this.attempts.delete(id)
      void this.run(id)
    }
  }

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

  discard(id?: string) {
    for (const key of id === undefined ? this.pending.keys() : [id]) {
      this.clearTimer(key)
      this.attempts.delete(key)
      this.pending.delete(key)
    }
  }
}
