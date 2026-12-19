/**
 * 模块职责：实现进程内异步互斥队列（`AsyncMutex`）、跨进程本地文件系统原子目录锁（`localGuard` / `localCommitGuard`）、基于 MinIO 条件写与定时续期的分布式租约锁（`minioGuard`）以及指数退避锁获取与 CAS 冲突重试器。
 * 调用链与依赖：依赖 `conditionalObjects.ts`（`readObject`/`conditionalPut`/`StaleObject`）与 `storageErrors.ts`；被 `storageBackend.ts`、`releaseStorage.ts` 与 `storage.ts` 调用以串行化并发写入与故障恢复。
 * 核心约束：
 *   1. 本地跨进程锁安全性与防容器低 PID 复用死锁：`localGuard` 通过创建含 `<pid>-<uuid>` 标记文件的非空临时目录并原子 `rename` 到 `.portal-locks/<scope>` 获取锁，持有期间定时刷新标记 `mtime` 心跳；对 Windows 瞬态 `EPERM`/`EACCES`/`EBUSY` 执行短退避重试容错，且当持有者进程已退出（`ESRCH`）或心跳超过租约阈值（容器重启低 PID 复用兜底）时安全回收陈旧锁。
 *   2. 本地原子提交锁与暂存目录栅栏：`localCommitGuard` 专为本地 JSON 条件写（版本比对 + 临时文件写 + `fsync` + `rename`）设计，在锁目录内为每个持有者分配专属 `<owner>.stage` 暂存目录并将截止时间写入标记文件（不独立续期、永不超出外层作用域租约）；当过期锁被对端接管回收时，必先清空旧持有者的 `<owner>.stage` 再释放锁目录，即使旧写者正好暂停在 `rename` 调用点恢复，也必因源文件已移除而原子失败（`ENOENT`），绝无可能覆写新清单。
 *   3. MinIO 分布式租约续期宽限与防脑裂：`minioGuard` 基于 `metadata/locks/<scope>.json` 的 ETag CAS 抢占 60 秒租约（`LEASE_MS = 60_000`），后台以 `LEASE_MS / 3`（20 秒）周期 CAS 续期；若单次续期遭遇瞬态网络故障且距租约失效仍有安全裕量（非 `412` 版本冲突），保留当前有效 `until` 并按 5 秒快速重试，仅在遭遇 `412` 租约易主或逼近租约失效边界时才将 `until` 置零熔断。
 *   4. 锁分片有界性：`packageScope` 对 `objectKey` 小写做 SHA-256 取前 2 位十六进制（最多 256 个 `package-xx` 锁对象），避免历史版本无限累积锁元数据文件。
 */
import { createHash, randomUUID } from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';
import type { Client } from 'minio';
import { conditionalPut, readObject, StaleObject } from './conditionalObjects.js';
import { assertMetadata, errorCode, StorageFailure } from './storageErrors.js';

/** 进程内 FIFO 异步互斥锁，用于在发起跨进程/远端锁请求前先合并同实例内的并发排队 */
export class AsyncMutex {
  private tail: Promise<void> = Promise.resolve();

  async run<T>(task: () => Promise<T>): Promise<T> {
    const previous = this.tail;
    let release!: () => void;
    this.tail = new Promise<void>((resolve) => { release = resolve; });
    await previous;
    try { return await task(); } finally { release(); }
  }
}

/** 锁守卫句柄接口：`check()` 用于每次 I/O 前校验租约是否仍在有效期内，`release()` 用于退出临界区时幂等释放锁 */
export interface Guard {
  check(): void;
  release(): Promise<void>;
  /** 距离当前租约失效的剩余毫秒数（已释放或已过期返回 0）；供嵌套本地提交锁对齐外层租约截止时间 */
  remainingMs?(): number;
}

/** 本地原子提交锁守卫：额外暴露持有者独占的 `.stage` 暂存目录，供 `atomicJson` 写入临时文件并受陈旧锁回收栅栏保护 */
export interface CommitGuard extends Guard {
  readonly stageDir: string;
}

/** 将安装包 `objectKey` 映射为 256 分桶之一的锁作用域名称（`package-00` ~ `package-ff`），限制远端锁对象总量有界 */
export function packageScope(key: string) {
  return 'package-' + createHash('sha256').update(key.toLowerCase()).digest('hex').slice(0, 2);
}

/** 通过信号 `0` 探测本地锁持有者进程是否仍然存活（`EPERM` 等权限错误视为仍存活，仅 `ESRCH` 判定进程已退出） */
function alive(pid: number) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return errorCode(error) !== 'ESRCH';
  }
}

const OWNER_RE = /^(\d{1,10})-[0-9a-f-]{36}$/;
const STAGE_RE = /^(\d{1,10})-[0-9a-f-]{36}\.stage$/;

/** 针对 Windows 瞬态句柄占用做短退避重试的幂等文件删除（`ENOENT` 视为已移除） */
async function unlinkWithRetry(target: string) {
  for (let attempt = 0; ; attempt++) {
    try {
      await fs.unlink(target);
      return;
    } catch (error) {
      const code = errorCode(error) || '';
      if (code === 'ENOENT') return;
      if (attempt < 3 && ['EPERM', 'EACCES', 'EBUSY'].includes(code)) {
        await wait(15 * (attempt + 1));
        continue;
      }
      throw error;
    }
  }
}

/** 针对 Windows 瞬态句柄占用做短退避重试的目录移除；`allowNonEmpty` 为真时静默跳过非空目标以保护新持有者 */
async function rmdirWithRetry(dir: string, allowNonEmpty: boolean, ignoreFinalBusy: boolean) {
  for (let attempt = 0; ; attempt++) {
    try {
      await fs.rmdir(dir);
      return;
    } catch (error) {
      const code = errorCode(error) || '';
      if (code === 'ENOENT') return;
      if (allowNonEmpty && ['ENOTEMPTY', 'EEXIST'].includes(code)) return;
      if (['EPERM', 'EACCES', 'EBUSY'].includes(code)) {
        if (attempt < 3) {
          await wait(15 * (attempt + 1));
          continue;
        }
        if (ignoreFinalBusy) return;
      }
      throw error;
    }
  }
}

/** 彻底清空并移除单个提交锁持有者的专属 `.stage` 暂存目录（返回正常即保证其内所有 `.tmp` 源文件均已从文件系统消失） */
async function removeStageDir(stageDir: string) {
  for (let pass = 0; pass < 3; pass++) {
    let entries: string[];
    try {
      entries = await fs.readdir(stageDir);
    } catch (error) {
      if (errorCode(error) === 'ENOENT') return;
      throw error;
    }
    for (const name of entries) {
      await unlinkWithRetry(path.join(stageDir, name));
    }
    try {
      await rmdirWithRetry(stageDir, false, false);
      return;
    } catch (error) {
      if (errorCode(error) === 'ENOTEMPTY' && pass < 2) continue;
      throw error;
    }
  }
}

/** 安全移除指定持有者标记文件并尝试清理空锁目录（针对 Windows 瞬态句柄占用做短退避重试；若已被新持有者接管存在新标记则静默保留） */
async function unlinkOwner(dir: string, name: string) {
  await unlinkWithRetry(path.join(dir, name));
  // A new owner has a different marker. Never remove a nonempty directory or a replacement marker.
  await rmdirWithRetry(dir, true, true);
}

/** 先销毁指定提交锁持有者的 `.stage` 暂存目录，再移除其标记文件与空锁目录，确保对端接管前旧 `.tmp` 源文件已不可重命名 */
async function removeCommitOwner(dir: string, name: string) {
  await removeStageDir(path.join(dir, name + '.stage'));
  await unlinkOwner(dir, name);
}

/** MinIO 与本地死锁心跳判定的默认单次租约有效期（60 秒），续期/心跳定时器按 1/3 周期（20 秒）刷新 */
export const LEASE_MS = 60_000;

/**
 * 获取基于本地文件系统的跨进程互斥锁（`.portal-locks/<scope>`）。
 * 利用“原子重命名非空目录无法覆盖已存在非空目标目录”的跨平台特性实现互斥，持有期间定时刷新标记文件 `mtime` 心跳，
 * 并在竞争失败时结合 `ESRCH` 进程探活与陈旧时间戳兜底自动清理已崩溃进程或容器低 PID 复用遗留的死锁目录。
 */
export async function localGuard(
  root: string, scope: string, staleMs = LEASE_MS, depth = 0
): Promise<Guard | null> {
  const directory = path.join(root, '.portal-locks');
  await fs.mkdir(directory, { recursive: true, mode: 0o700 });
  const target = path.join(directory, scope);
  const owner = process.pid + '-' + randomUUID();
  const candidate = path.join(directory, owner);
  await fs.mkdir(candidate, { mode: 0o700 });
  const acquiredAt = Date.now();
  try {
    await fs.writeFile(path.join(candidate, owner), String(acquiredAt), { flag: 'wx', mode: 0o600 });
    await fs.rename(candidate, target);
    const marker = path.join(target, owner);
    let released = false;
    // The lease expires at the timestamp last successfully written to the marker, mirroring the stale-reclaim mtime rule.
    let until = acquiredAt + staleMs;
    let heartbeat = Promise.resolve();
    const intervalMs = Math.max(20, Math.floor(staleMs / 3));
    const timer = setInterval(() => {
      heartbeat = heartbeat.then(async () => {
        if (released || until <= 0) return;
        const now = Date.now();
        if (now >= until) {
          until = 0;
          return;
        }
        const stamp = new Date(now);
        try {
          await fs.utimes(marker, stamp, stamp);
        } catch (error) {
          // Only a successful heartbeat renews the lease. A replaced/removed marker permanently invalidates this guard;
          // transient utimes failures retain the existing deadline so the lease still expires unless a later heartbeat succeeds.
          if (released) return;
          if (errorCode(error) === 'ENOENT' || Date.now() >= until) until = 0;
          return;
        }
        if (released || until <= 0) return;
        until = now + staleMs;
      }).catch(() => {});
    }, intervalMs);
    timer.unref();
    return {
      check: () => {
        if (released || Date.now() >= until) throw new StorageFailure('unavailable');
      },
      remainingMs: () => (released ? 0 : Math.max(0, until - Date.now())),
      async release() {
        released = true;
        clearInterval(timer);
        until = 0;
        await heartbeat;
        await unlinkOwner(target, owner);
      }
    };
  } catch (error) {
    await unlinkOwner(candidate, owner);
    if (!['EEXIST', 'ENOTEMPTY', 'EPERM', 'EACCES', 'EBUSY'].includes(errorCode(error) || '')) throw error;
    try {
      const owners = await fs.readdir(target);
      if (!owners.length) {
        await fs.rmdir(target);
      } else if (owners.length === 1) {
        const currentOwner = owners[0];
        const match = /^(\d{1,10})-[0-9a-f-]{36}$/.exec(currentOwner);
        let stale = Boolean(match && !alive(Number(match[1])));
        if (!stale) {
          const stat = await fs.stat(path.join(target, currentOwner));
          stale = Date.now() - stat.mtimeMs >= staleMs;
        }
        if (!stale) return null;
        await unlinkOwner(target, currentOwner);
      } else {
        const stat = await fs.stat(target);
        if (Date.now() - stat.mtimeMs < staleMs) return null;
        for (const item of owners) await unlinkOwner(target, item);
      }
      if (depth < 2) return localGuard(root, scope, staleMs, depth + 1);
    } catch (readError) {
      if (!['ENOENT', 'ENOTEMPTY', 'EEXIST', 'EPERM', 'EACCES', 'EBUSY'].includes(errorCode(readError) || '')) {
        throw readError;
      }
    }
    return null;
  }
}

/**
 * 读取本地提交锁标记中的显式截止时间并结合 `stat.mtimeMs + maxLeaseMs` 判定当前持有者是否已过期。
 * 只要进程已退出（`ESRCH`）、已到标记写入的截止时间，或超过 `maxLeaseMs` 上界，即判定为可安全回收的陈旧锁。
 */
async function isCommitOwnerStale(target: string, currentOwner: string, maxLeaseMs: number): Promise<boolean> {
  const match = OWNER_RE.exec(currentOwner);
  if (match && !alive(Number(match[1]))) return true;
  const marker = path.join(target, currentOwner);
  const stat = await fs.stat(marker);
  const now = Date.now();
  if (now - stat.mtimeMs >= maxLeaseMs) return true;
  try {
    const parsed = Number((await fs.readFile(marker, 'utf-8')).trim());
    if (Number.isSafeInteger(parsed) && parsed > 0 && now >= parsed) return true;
  } catch (error) {
    if (errorCode(error) === 'ENOENT') return true;
  }
  return false;
}

/**
 * 获取本地 JSON 条件写专用的跨进程原子提交锁（`.portal-locks/<scope>`）：
 * - 在候选锁目录内同步创建 `<owner>` 截止标记与 `<owner>.stage` 暂存子目录，通过原子目录 `rename` 抢占互斥权；
 * - 提交锁不独立续期，`until = acquiredAt + ownerLeaseMs` 严格不超出外层作用域租约（避免失锁旧写者卡死新持有者）；
 * - 当竞争方发现既有持有者已退出或租约过期时，先彻底移除旧持有者的 `<owner>.stage`（使旧 `.tmp` 源文件在任何重命名尝试前失效为 `ENOENT`），
 *   再移除标记与空目录并接管锁。
 */
export async function localCommitGuard(
  root: string, scope: string, maxLeaseMs = LEASE_MS, ownerLeaseMs = maxLeaseMs, depth = 0
): Promise<CommitGuard | null> {
  const directory = path.join(root, '.portal-locks');
  await fs.mkdir(directory, { recursive: true, mode: 0o700 });
  const target = path.join(directory, scope);
  const owner = process.pid + '-' + randomUUID();
  const candidate = path.join(directory, owner);
  await fs.mkdir(candidate, { mode: 0o700 });
  const acquiredAt = Date.now();
  const boundedLeaseMs = Math.max(1, Math.min(maxLeaseMs, ownerLeaseMs));
  let until = acquiredAt + boundedLeaseMs;
  try {
    await fs.writeFile(path.join(candidate, owner), String(until), { flag: 'wx', mode: 0o600 });
    await fs.mkdir(path.join(candidate, owner + '.stage'), { mode: 0o700 });
    await fs.rename(candidate, target);
    const stageDir = path.join(target, owner + '.stage');
    let released = false;
    return {
      stageDir,
      check: () => {
        if (released || Date.now() >= until) throw new StorageFailure('unavailable');
      },
      remainingMs: () => (released ? 0 : Math.max(0, until - Date.now())),
      async release() {
        released = true;
        until = 0;
        await removeCommitOwner(target, owner);
      }
    };
  } catch (error) {
    await removeCommitOwner(candidate, owner).catch(() => {});
    if (!['EEXIST', 'ENOTEMPTY', 'EPERM', 'EACCES', 'EBUSY'].includes(errorCode(error) || '')) throw error;
    try {
      const entries = await fs.readdir(target);
      if (!entries.length) {
        await rmdirWithRetry(target, true, true);
      } else {
        const markers = entries.filter((name) => OWNER_RE.test(name));
        if (markers.length === 1 && entries.every((name) => name === markers[0] || name === markers[0] + '.stage')) {
          const currentOwner = markers[0];
          if (!(await isCommitOwnerStale(target, currentOwner, maxLeaseMs))) return null;
          await removeCommitOwner(target, currentOwner);
        } else {
          const stat = await fs.stat(target);
          const allDeadStages = markers.length === 0 && entries.every((name) => {
            const match = STAGE_RE.exec(name);
            return Boolean(match && !alive(Number(match[1])));
          });
          if (!allDeadStages && Date.now() - stat.mtimeMs < maxLeaseMs) return null;
          for (const item of entries) {
            if (STAGE_RE.test(item)) await removeStageDir(path.join(target, item));
            else await unlinkWithRetry(path.join(target, item));
          }
          await rmdirWithRetry(target, true, true);
        }
      }
      if (depth < 2) return localCommitGuard(root, scope, maxLeaseMs, ownerLeaseMs, depth + 1);
    } catch (readError) {
      if (!['ENOENT', 'ENOTEMPTY', 'EEXIST', 'EPERM', 'EACCES', 'EBUSY'].includes(errorCode(readError) || '')) {
        throw readError;
      }
    }
    return null;
  }
}

/**
 * 基于 MinIO `metadata/locks/<scope>.json` ETag CAS 获取带自动续期与瞬态网络容错的分布式租约锁。
 * - 若远端租约未过期（`previous.until > Date.now()`）或 CAS 抢锁冲突（`StaleObject`），立即返回 `null`；
 * - 抢锁成功后按 `leaseMs / 3` 周期续期：瞬态非 412 错误在剩余租约安全裕量内保留有效 `until` 并按 5 秒快速重试，412 冲突或逼近过期边界时立即将 `until` 置零；
 * - `release()` 时等待在途续期完成后，仅在租约仍处于有效期内时以当前 `version` CAS 写 `until: 0` 主动归还租约。
 */
export async function minioGuard(
  client: Client, bucket: string, scope: string, leaseMs = LEASE_MS
): Promise<Guard | null> {
  const key = 'metadata/locks/' + scope + '.json';
  const record = await readObject(client, bucket, key);
  if (record.text !== undefined) {
    const previous = JSON.parse(record.text);
    assertMetadata(previous && typeof previous.owner === 'string' && Number.isSafeInteger(previous.until));
    if (previous.until > Date.now()) return null;
  }
  const owner = randomUUID();
  const save = (etag: string | null, nextUntil: number) =>
    conditionalPut(client, bucket, key, JSON.stringify({ owner, until: nextUntil }), etag);
  let until = Date.now() + leaseMs;
  let version: string;
  try {
    version = await save(record.etag, until);
  } catch (error) {
    if (error instanceof StaleObject) return null;
    throw error;
  }
  const renewMs = Math.max(20, Math.floor(leaseMs / 3));
  const retryMs = Math.max(10, Math.min(5_000, Math.floor(leaseMs / 12)));
  const safetyMarginMs = Math.max(10, Math.min(5_000, Math.floor(leaseMs / 12)));
  const check = () => {
    if (Date.now() >= until) throw new StorageFailure('unavailable');
  };
  let released = false;
  let timer: NodeJS.Timeout | undefined;
  let renewal = Promise.resolve();
  const schedule = (delayMs: number) => {
    if (released || until <= 0) return;
    const remaining = until - safetyMarginMs - Date.now();
    if (remaining <= 0) {
      until = 0;
      return;
    }
    timer = setTimeout(onTick, Math.min(delayMs, remaining));
    timer.unref();
  };
  const onTick = () => {
    renewal = renewal.then(async () => {
      if (released || until <= 0) return;
      if (Date.now() >= until - safetyMarginMs) {
        until = 0;
        return;
      }
      const next = Date.now() + leaseMs;
      try {
        version = await save(version, next);
        until = next;
        schedule(renewMs);
      } catch (error) {
        if (error instanceof StaleObject || Date.now() >= until - safetyMarginMs) {
          until = 0;
          return;
        }
        schedule(retryMs);
      }
    });
  };
  schedule(renewMs);
  return {
    check,
    remainingMs: () => (released ? 0 : Math.max(0, until - Date.now())),
    async release() {
      released = true;
      if (timer) clearTimeout(timer);
      await renewal;
      // A timed-out owner must never delete or overwrite a newer owner's lease.
      if (until > Date.now()) await save(version, 0).catch(() => {});
    }
  };
}

/**
 * 带随机抖动与指数退避（15ms 起步，上限 600ms，默认总超时 5 秒）循环尝试获取锁守卫：
 * - 当 `skipBusy = true` 时（如后台可选清理任务），首次抢锁忙碌即返回 `null` 不阻塞等待；
 * - 超时仍未拿到锁时统一抛出 `StorageFailure('unavailable')`。
 */
export async function acquireGuard<G extends Guard = Guard>(
  attempt: () => Promise<G | null>, skipBusy = false, waitMs = 5_000
): Promise<G | null> {
  const timeout = Date.now() + waitMs;
  let delay = 15;
  do {
    const guard = await attempt();
    if (guard || skipBusy) return guard;
    await wait(delay + Math.random() * 30);
    delay = Math.min(600, delay * 1.5);
  } while (Date.now() < timeout);
  throw new StorageFailure('unavailable');
}

/**
 * 针对乐观并发控制（ETag CAS）抛出的 `StaleObject` 冲突执行最多 12 次带随机退避的读-改-写重试；
 * 非冲突类异常（如网络超时或提交结果未知的传输错误）绝不自动重放，避免重复产生副作用。
 */
export async function retryConflicts<T>(task: () => Promise<T>): Promise<T> {
  for (let attempt = 0; ; attempt++) {
    try {
      return await task();
    } catch (error) {
      if (!(error instanceof StaleObject) || attempt >= 12) throw error;
      await wait((attempt + 1) * (2 + Math.random() * 4));
    }
  }
}
