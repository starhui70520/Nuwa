/**
 * @fileoverview 原生壳待导入归档队列（Pending Export Queue）的幂等消费、失败暂缓与原子清理状态机。
 *
 * 模块职责：
 * - 合并应用启动、`focus`、`visibilitychange`、原生 `resume` 与 iOS 浏览器回调触发的并发消费请求，确保单实例串行排空原生待办队列；
 * - 通过内存 + `localStorage` 提交回执（`nuwa:migration-receipt:{id}`）与旧壳 SHA-256 内容摘要复核，保证「至少导入一次且绝不误删未落盘新文件」；
 * - 对确定性归档格式损坏（`BackupError`）自动置入暂缓集合（`nuwa:migration-deferred`），避免每次切回前台无限弹窗报错，同时对配额/锁竞争等瞬态故障保留自动重试。
 *
 * 调用链与依赖：
 * - 上游：`./migrationBridge.ts`（实例化 `nativeMigration` 并绑定状态订阅）；
 * - 下游：`../nativeBridge.ts`（`consumePendingExport` / `clearPendingExport`）、`./history/errors.js`（`BackupError`）。
 *
 * 核心约束：
 * - 必须在 `importZip`（底层 IndexedDB 合并事务）完全 resolve 后才写入 `receipt` 并调用 `clearPendingExport` 删除原生临时 ZIP；
 * - 针对无 `exportId` 的旧版原生壳，清理前必须二次读取文件核对 SHA-256 摘要，防止清理期间用户恰好导出了新文件导致误删。
 */
import type { DeepSeekMigrationPlugin } from '../nativeBridge.js'
import { BackupError } from './history/errors.js'

type Bridge = Pick<DeepSeekMigrationPlugin, 'consumePendingExport' | 'clearPendingExport'>
type ReadExport = (path: string) => Promise<ArrayBuffer>
type ImportExport = (data: ArrayBuffer, name: string) => Promise<number>

const DEFERRED_KEY = 'nuwa:migration-deferred'
const readDeferred = (): Set<string> => {
  try {
    const ids: unknown = JSON.parse(localStorage.getItem(DEFERRED_KEY) ?? '[]')
    if (Array.isArray(ids)) {
      return new Set(ids.filter((id): id is string => typeof id === 'string'))
    }
  } catch {
    // 本地存储不可用时，仍能在本次页面生命周期内暂停自动重试。
  }
  return new Set()
}

// Older shells always used the same file path. Recheck the actual bytes before asking one to clear it.
const legacyDigest = async (buffer: ArrayBuffer) => {
  const digest = await crypto.subtle.digest('SHA-256', buffer)
  return (
    'legacy-' + Array.from(new Uint8Array(digest), (n) => n.toString(16).padStart(2, '0')).join('')
  )
}

/**
 * 原生待导入归档队列消费协调器：合并多路唤醒信号，管理导入幂等回执与损坏归档暂缓重试。
 */
export class PendingMigration {
  private running?: Promise<void>
  private requested = false
  private readonly committed = new Set<string>()
  private readonly deferred = readDeferred()
  private readonly listeners = new Set<() => void>()
  private retryRequested = false

  constructor(
    private readonly bridge: Bridge,
    private readonly read: ReadExport,
    private readonly importZip: ImportExport,
    private readonly notify: (issue: 'read' | 'cleanup') => void
  ) {}

  /** 请求排空原生待导入队列；若已有排空任务在运行，则复用当前 Promise 并在本轮结束后自动续跑一轮。 */
  check(): Promise<void> {
    this.requested = true
    return (this.running ??= Promise.resolve().then(() => this.drain()))
  }

  readonly hasDeferred = () => this.deferred.size > 0

  readonly subscribe = (listener: () => void) => {
    this.listeners.add(listener)
    return () => this.listeners.delete(listener)
  }

  /** 用户主动点击重试暂缓的损坏/挂起归档：临时解除 `deferred` 过滤并触发队列消费。 */
  retryDeferred(): Promise<void> {
    this.retryRequested = true
    return this.check()
  }

  private setDeferred(id: string, paused: boolean) {
    if (this.deferred.has(id) === paused) {
      return
    }
    if (paused) {
      this.deferred.add(id)
    } else {
      this.deferred.delete(id)
    }
    try {
      if (this.deferred.size) {
        localStorage.setItem(DEFERRED_KEY, JSON.stringify([...this.deferred]))
      } else {
        localStorage.removeItem(DEFERRED_KEY)
      }
    } catch {
      // 文件仍保留在原生队列中，不以写入暂停标记作为清理凭据。
    }
    this.listeners.forEach((listener) => listener())
  }

  private receipt(id: string, value?: boolean): boolean {
    const key = 'nuwa:migration-receipt:' + id
    if (value === true) {
      this.committed.add(id)
    }
    if (value === false) {
      this.committed.delete(id)
    }
    try {
      if (value === true) {
        localStorage.setItem(key, '1')
      }
      if (value === false) {
        localStorage.removeItem(key)
      }
      return this.committed.has(id) || localStorage.getItem(key) === '1'
    } catch {
      // Storage can be full just after importing a large archive. Keep the in-memory receipt.
      return this.committed.has(id)
    }
  }

  private async drain(): Promise<void> {
    const processed = new Set<string>()
    let retry = false
    let invalid: BackupError | undefined
    try {
      while (this.requested) {
        this.requested = false
        retry ||= this.retryRequested
        this.retryRequested = false
        const excludeExportIds = [...this.deferred].filter((id) => !retry || processed.has(id))
        const pending = await this.bridge.consumePendingExport({ excludeExportIds }).catch((error: unknown) => {
          this.notify('read')
          throw error
        })
        if (!pending.hasPending) {
          // 手动重试也未找到的文件可能已被旧壳替换。只移除已失效的本地暂停提示。
          if (retry) {
            for (const id of this.deferred) {
              if (!processed.has(id)) {
                this.setDeferred(id, false)
              }
            }
          }
          continue
        }
        const { filePath, exportId, fileName } = pending
        if (!filePath) {
          this.notify('read')
          throw new Error('Missing pending export location')
        }
        let data: ArrayBuffer | undefined
        let id: string
        let alreadyCommitted: boolean
        try {
          if (exportId) {
            id = exportId
          } else {
            data = await this.read(filePath)
            id = await legacyDigest(data)
          }
          if (processed.has(id) || (!retry && this.deferred.has(id))) {
            // 旧壳只返回队首，可能忽略排除列表。保留文件并等待用户主动重试。
            continue
          }
          processed.add(id)
          alreadyCommitted = this.receipt(id)
          if (!alreadyCommitted) {
            data ??= await this.read(filePath)
          }
        } catch (error) {
          this.notify('read')
          throw error
        }
        if (!alreadyCommitted) {
          if (!data) {
            throw new Error('Missing pending export')
          }
          // Resolves only after the history transaction commits, even when every record was skipped.
          try {
            await this.importZip(data, fileName || 'deepseek_data.zip')
          } catch (error) {
            if (!(error instanceof BackupError)) {
              throw error
            }
            // 仅暂停确定的归档校验失败。配额、锁、读取或事务故障仍在下次恢复时重试。
            this.setDeferred(id, true)
            invalid = error
            this.requested = true
            continue
          }
          this.receipt(id, true)
        }
        this.setDeferred(id, false)
        try {
          if (!exportId) {
            const latest = await this.bridge.consumePendingExport()
            if (
              !latest.hasPending ||
              latest.exportId ||
              latest.filePath !== filePath ||
              latest.fileName !== fileName ||
              (await legacyDigest(await this.read(filePath))) !== id
            ) {
              this.receipt(id, false)
              this.requested ||= latest.hasPending
              continue
            }
          }
          const result = await this.bridge.clearPendingExport({ exportId, filePath })
          if (exportId && !result?.cleared) {
            throw new Error('Pending export cleanup not confirmed')
          }
          this.receipt(id, false)
          this.requested ||= Boolean(result?.hasPending)
        } catch (error) {
          this.notify('cleanup')
          throw error
        }
      }
      if (invalid) {
        throw invalid
      }
    } finally {
      this.running = undefined
    }
  }
}
