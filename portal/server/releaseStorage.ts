/**
 * 模块职责：在 `StorageBackend` 之上封装 `metadata/releases.json` 清单的乐观并发事务引擎（`mutateManifest`）、安装包两阶段预登记发布（`publishRelease`）、安全撤回（`withdrawRelease`）及基于票据与 SHA-256 摘要核验的孤儿包延迟垃圾回收（`retryPackageCleanup`）。
 * 调用链与依赖：继承 `StorageBackend`，依赖 `storageLocks.ts` 与 `storageSchemas.ts`；作为 `StorageService` 的直接父类，被 `releases.ts`、`downloads.ts` 与 `articles.ts` 调用。
 * 核心约束：
 *   1. 防空库覆盖保护（`metadata/initialized.json`）：一旦写入初始化哨兵或 `releases/` 目录已存在历史安装包，若 `metadata/releases.json` 缺失则立即判定为数据丢失（抛 `invalid-data`），严禁重新初始化为空清单抹除引用。
 *   2. 锁粒度与两阶段发布：上传大文件与回读校验 SHA-256 期间仅持有 `package-xx` 分片锁，绝不长占 `manifestQueue`（保证上传期间其他版本下载计数与文章编辑不阻塞）；且必须先在 `pendingPackages` 持久化 `upload` 票据后再写对象，提交成功后移除票据并切换 `isLatest`。
 *   3. 提交后超时防误删与票据精确清理：若提交 `writeManifest` 在服务端落盘后因网络超时报错，catch 分支会先重读远端清单确认是否已提交；`cleanupTicket` 仅在对象未被任何已发布/未发布版本引用、路径合法且磁盘实际文件 SHA-256 与票据完全一致时才执行单对象物理删除。
 *   4. 上传/撤回票据区分与迟到上传回收：`withdraw` 票据在对象不存在时可直接遗忘；`upload` 票据在多分片尚未可见（摘要为 `null`）时不可立即遗忘，接管租约的清理者只记录首次缺失时间 `absentSince` 并在一个租约宽限期内延迟重试，宽限期满仍不可见才遗忘崩溃残留票据。上传失败后原上传者会在原守卫释放后重新取得 `packageScope` 守卫执行 `reclaimEndedUpload`：票据仍在则核对删除/进入宽限流程，票据已被遗忘则重新登记并回收刚写入的对象，确保旧上传迟到完成也不会留下无引用对象。
 *   5. 失败补偿的未决票据不丢失：原上传者进入 `recoverFailedPublish` 时先在进程内 `endedUploadTickets` 队列登记票据身份；即使补偿首读清单因瞬态故障抛错、且接管方已在宽限期后遗忘清单中的旧票据，实例后台退避重扫仍会按原票据走 `ensureUploadTicket`（除非对象已被合法版本引用或被其他票据占用，否则经清单 CAS 重新登记）+ `cleanupTicket`（删除前二次确认无引用且摘要一致），最终回收迟到对象并清空票据。终态 `done`/`blocked` 或二次确认已提交后才把该身份移出队列。
 */
import crypto from 'node:crypto';
import { assertMetadata, StorageBackend, StorageFailure, validObjectKey } from './storageBackend.js';
import { AsyncMutex, LEASE_MS, packageScope, retryConflicts } from './storageLocks.js';
import { parseManifest, type PackageCleanup, type StoredManifest } from './storageSchemas.js';
import type { ReleaseItem, StorageInfo } from './types.js';

/** `mutateManifest` 回调返回值契约：`changed === false` 时跳过回写清单 */
type Update<T> = { result: T; changed?: boolean };

/**
 * 单张票据的清理结果：
 * - `done` 已消费或无需处理；
 * - `deferred` 上传对象暂不可见，需保留票据并在租约宽限后重试；
 * - `retry` 存储/网络瞬态异常，保留票据并按有界退避自动重试；
 * - `blocked` 摘要/路径/元数据永久校验失败，保留票据等待人工核查（不再自动热重试）。
 */
type CleanupOutcome = 'done' | 'deferred' | 'retry' | 'blocked';

/** 精确比对待清理票据的四元组身份（`id`、`objectKey`、`sha256`、`action`） */
function matches(ticket: PackageCleanup, item: PackageCleanup) {
  return item.id === ticket.id && item.objectKey === ticket.objectKey &&
    item.sha256 === ticket.sha256 && item.action === ticket.action;
}

/** 从清单的 `pendingPackages` 队列中剔除已完成或已失效的指定票据（队列为空时删去属性保持 JSON 整洁） */
function forget(manifest: StoredManifest, ticket: PackageCleanup) {
  const remaining = (manifest.pendingPackages || []).filter((item) => !matches(ticket, item));
  if (remaining.length) manifest.pendingPackages = remaining;
  else delete manifest.pendingPackages;
}

/** 将票据归一为 `withdraw` 形态：作为上传栅栏或撤回回收时均不再携带仅属于 upload 的 `absentSince` */
function withdrawTicketFor(ticket: PackageCleanup): PackageCleanup {
  return { id: ticket.id, objectKey: ticket.objectKey, sha256: ticket.sha256, action: 'withdraw' };
}

/**
 * 未决补偿票据的稳定身份（`id + objectKey + sha256`，不区分 `action`）：
 * 被接管方栅栏切换为 `withdraw` 后仍视为同一张上传票据，避免后台恢复重复登记。
 */
function uploadIdentity(ticket: PackageCleanup) {
  return ticket.id + '\u0000' + ticket.objectKey + '\u0000' + ticket.sha256;
}

function pendingUploadHash(ticket: PackageCleanup): string {
  return crypto.createHash('sha256').update(uploadIdentity(ticket)).digest('hex').slice(0, 32);
}

function parsePendingUploadTicket(raw: unknown): PackageCleanup | null {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return null;
  const obj = raw as Record<string, unknown>;
  if (typeof obj.id !== 'string' || !obj.id.trim()) return null;
  if (typeof obj.objectKey !== 'string' || !validObjectKey(obj.objectKey)) return null;
  if (typeof obj.sha256 !== 'string' || !/^[a-f0-9]{64}$/i.test(obj.sha256)) return null;
  return { id: obj.id, objectKey: obj.objectKey, sha256: obj.sha256.toLowerCase(), action: 'upload' };
}

/** 版本清单、文章列表与安装包两阶段生命周期管理抽象层 */
export abstract class ReleaseStorage extends StorageBackend {
  private readonly manifestQueue = new AsyncMutex();
  private readonly versions = new WeakMap<StoredManifest, string | null>();
  private pendingPackages = 0;
  private cleanupRetry?: NodeJS.Timeout;
  /** 连续瞬态清理失败次数，用于后台重调的有界指数退避（正常或被永久 blocked 后归零） */
  private cleanupRetryFailures = 0;
  /**
   * 已结束上传但补偿尚未确认终结的票据身份队列（`uploadIdentity` -> 规范化 `upload` 票据）：
   * 当 `recoverFailedPublish` 首读清单失败时，持久化票据可能随后被接管方在宽限后遗忘；后台重扫据此重新登记并回收迟到对象。
   */
  private readonly endedUploadTickets = new Map<string, PackageCleanup>();
  /** 上传票据在对象持续不可见时保留的宽限期（默认一个租约周期；测试可缩短以真实时钟验证最终遗忘） */
  protected uploadOrphanGraceMs = LEASE_MS;
  /** 延迟清理后台重试间隔（默认 `LEASE_MS + 100`；测试可缩短以验证自动重试链路） */
  protected cleanupRetryDelayMs = LEASE_MS + 100;

  /** 启动期校验或首次引导初始化 `metadata/releases.json` 与 `metadata/initialized.json`，并异步尝试回收遗留安装包票据 */
  protected async initManifest() {
    await this.withManifestLock(async () => {
      const marker = await this.readJson('metadata/initialized.json');
      if (marker !== undefined) assertMetadata((marker as { version?: number } | null)?.version === 1);
      const stored = await this.readJson('metadata/releases.json');
      if (stored === undefined) {
        // A missing manifest in an initialized store is data loss, never an invitation to bootstrap.
        assertMetadata(marker === undefined && !(await this.hasReleaseFiles()));
        await this.writeManifest(parseManifest({ releases: [] }));
      } else {
        parseManifest(stored);
      }
      if (marker === undefined) await this.writeJson('metadata/initialized.json', { version: 1 }, null);
    });
    await this.retryPackageCleanup();
  }

  override getInfo(): StorageInfo {
    return { ...super.getInfo(), pendingPackageCleanup: this.pendingPackages };
  }

  /** 串行化本实例内的清单变更队列，并在远端 ETag CAS 冲突（`StaleObject`）时自动重试整个读-改-写闭包 */
  private withManifestLock<T>(task: () => Promise<T>): Promise<T> {
    return this.manifestQueue.run(() => retryConflicts(() => this.guarded('manifest', task)));
  }

  /** 读取并校验当前清单，通过 `WeakMap` 记录该对象实例关联的底层版本令牌供后续 CAS 写回使用 */
  async readManifest(): Promise<StoredManifest> {
    const { value, version } = await this.readVersioned('metadata/releases.json');
    const manifest = parseManifest(value);
    this.versions.set(manifest, version);
    this.pendingPackages = manifest.pendingPackages?.length ?? 0;
    return manifest;
  }

  /** 校验并按 `WeakMap` 中绑定的期望版本令牌原子写回清单 */
  protected async writeManifest(manifest: StoredManifest): Promise<void> {
    const next = await this.writeJson('metadata/releases.json', parseManifest(manifest), this.versions.get(manifest) ?? null);
    this.versions.set(manifest, next);
    this.pendingPackages = manifest.pendingPackages?.length ?? 0;
  }

  /**
   * 原子读取-计算-条件写回清单事务。
   * 注意：`updater` 内部应只做纯状态变换而不产生不可重放的外部副作用，因为在 MinIO ETag 冲突时 `updater` 会基于最新远端清单重新执行。
   */
  async mutateManifest<T>(updater: (manifest: StoredManifest) => Promise<Update<T>> | Update<T>): Promise<T> {
    return this.withManifestLock(async () => {
      const manifest = await this.readManifest();
      const { result, changed } = await updater(manifest);
      if (changed !== false) await this.writeManifest(manifest);
      return result;
    });
  }

  /** 检查目标 `objectKey` 是否仍被清单中任一版本（含已发布、已下架或历史保留记录）引用 */
  private referenced(manifest: StoredManifest, key: string) {
    // Published, unpublished, old and retained versions all count.
    return manifest.releases.some((item) =>
      typeof item.objectKey === 'string' && this.sameObject(item.objectKey, key));
  }

  /**
   * 两阶段安全发布新构建版本：
   * 1. 获取 `packageScope(objectKey)` 分片锁并确认目标对象尚未存在；
   * 2. 在 `manifest.pendingPackages` 写入 `upload` 预登记票据；
   * 3. 传输安装包字节并回读验证 SHA-256 一致；
   * 4. 提交版本记录至 `manifest.releases`、清理票据并原子切换同平台 `isLatest`；失败时回查提交状态再决定回收孤儿文件。
   */
  async publishRelease(release: ReleaseItem, file: string, contentType: string): Promise<ReleaseItem> {
    const { id, objectKey, sha256 } = release;
    assertMetadata(validObjectKey(objectKey) && objectKey.startsWith('releases/' + release.platform + '/'));
    assertMetadata(/^[a-f0-9]{64}$/i.test(sha256));
    const ticket: PackageCleanup = { id, objectKey, sha256, action: 'upload' };
    let registered = false;
    try {
      return await this.guarded(packageScope(objectKey), async () => {
        assertMetadata(await this.packageDigest(objectKey) === null);
        await this.mutateManifest((manifest) => {
          assertMetadata(!this.referenced(manifest, objectKey) && !manifest.releases.some((item) => item.id === id));
          assertMetadata(!manifest.pendingPackages?.some((item) => item.id === id || this.sameObject(item.objectKey, objectKey)));
          (manifest.pendingPackages ??= []).push(ticket);
          return { result: true };
        });
        registered = true;
        await this.uploadPackage(objectKey, file, contentType);
        assertMetadata(await this.packageDigest(objectKey) === sha256.toLowerCase());
        return await this.mutateManifest((manifest) => {
          assertMetadata(manifest.pendingPackages?.some((item) => matches(ticket, item)));
          assertMetadata(!this.referenced(manifest, objectKey) && !manifest.releases.some((item) => item.id === id));
          forget(manifest, ticket);
          if (release.isLatest) {
            for (const item of manifest.releases) {
              if (item.platform === release.platform) item.isLatest = false;
            }
          }
          manifest.releases.unshift(release);
          return { result: release };
        });
      });
    } catch (error) {
      if (!registered) throw error;
      return await this.recoverFailedPublish(ticket, error);
    }
  }

  /**
   * 上传/提交失败后的补偿入口（此时原 `packageScope` 守卫已在 `guarded` 的 finally 中释放，不能沿用可能已过期/被接管的旧租约）：
   * 1. 先重读远端清单确认提交是否已成功（PUT 后超时不得误删新版本引用对象）；
   * 2. 未提交时重新获取有效 `packageScope` 守卫，由已结束传输的原上传者回收对象/核对票据；恢复期间暂不可用则保留（或重新登记）票据并安排后台重试。
   */
  private async persistEndedUpload(ticket: PackageCleanup): Promise<void> {
    const normalized: PackageCleanup = { id: ticket.id, objectKey: ticket.objectKey, sha256: ticket.sha256.toLowerCase(), action: 'upload' };
    this.endedUploadTickets.set(uploadIdentity(normalized), normalized);
    try {
      await this.writePendingUploadRecord(pendingUploadHash(normalized), normalized);
    } catch {
      // Storage may be momentarily unreachable; keep in-memory tracking + backoff retry so recovery still proceeds.
    }
  }

  private async clearEndedUpload(ticket: PackageCleanup): Promise<void> {
    const normalized: PackageCleanup = { id: ticket.id, objectKey: ticket.objectKey, sha256: ticket.sha256.toLowerCase(), action: 'upload' };
    this.endedUploadTickets.delete(uploadIdentity(normalized));
    try {
      await this.removePendingUploadRecord(pendingUploadHash(normalized));
    } catch {
      // Deleting the journal is best-effort; a later scan will see the object is gone/referenced and remove it cleanly.
    }
  }

  private async recoverFailedPublish(ticket: PackageCleanup, original: unknown): Promise<ReleaseItem> {
    // Persist the ended uploader's ticket identity to an independent recovery journal before touching the manifest:
    // even if the compensation read fails, a peer forgets the manifest ticket, and THIS process restarts before its
    // retry timer fires, the restarted instance reloads the journal and reclaims any late-materialized object.
    await this.persistEndedUpload(ticket);
    let actual: StoredManifest;
    try {
      actual = await this.readManifest();
    } catch {
      // Durable state is unknown: never delete; keep the durable journal for retry/restart and preserve the original failure.
      this.scheduleCleanupBackoff();
      throw original;
    }
    const committed = actual.releases.find((item) =>
      item.id === ticket.id && item.objectKey === ticket.objectKey && item.sha256 === ticket.sha256);
    if (committed) {
      await this.clearEndedUpload(ticket);
      return committed;
    }
    try {
      const outcome = await this.guarded(packageScope(ticket.objectKey), async () => this.reclaimEndedUpload(ticket));
      if (outcome === 'deferred') this.scheduleCleanupRetry();
      else if (outcome === 'retry') this.scheduleCleanupBackoff();
      // Terminal outcomes clear both in-process and durable journal tracking: done = consumed/referenced, blocked = retained in manifest.
      else await this.clearEndedUpload(ticket);
    } catch {
      // Cleanup storage or the fresh scope guard is temporarily unavailable. Even without the guard, re-register a forgotten
      // upload ticket through the manifest CAS so a later retry can still discover and remove any late-materialized object.
      try { await this.ensureUploadTicket(ticket); } catch { /* Storage unavailable: the original failure still propagates. */ }
      this.scheduleCleanupBackoff();
    }
    // 提交超时后服务端可能延迟落盘：清理时票据已消失既可能是并发提交消费，也可能是其它清理者。
    // 返回失败前再次确认最终清单，若本版本实际已正式提交则按成功返回，避免调用方重试产生重复版本。
    try {
      const refreshed = await this.readManifest();
      const committed = refreshed.releases.find((item) =>
        item.id === ticket.id && item.objectKey === ticket.objectKey && item.sha256 === ticket.sha256);
      if (committed) {
        await this.clearEndedUpload(ticket);
        return committed;
      }
    } catch {
      this.scheduleCleanupBackoff();
    }
    throw new StorageFailure('unavailable');
  }

  /**
   * 由已结束传输（成功或失败）的原上传者在重新取得的有效 `packageScope` 守卫内调用：
   * - 票据仍在队列：走常规核对清理；对象尚不可见时由 `cleanupTicket` 记录 `absentSince` 并保留票据等待宽限；
   * - 票据已被接管者在宽限期满后遗忘：该上传者刚结束的传输是可能让对象迟到可见的唯一来源，因此在确认无引用、无其他同键/同 ID 票据后重新登记原票据，再删除并遗忘对象，避免成为无票据孤儿。
   */
  private async reclaimEndedUpload(ticket: PackageCleanup): Promise<CleanupOutcome> {
    const tracked = await this.ensureUploadTicket(ticket);
    if (tracked === 'referenced') return 'done';
    if (tracked === 'conflict') return 'retry';
    return this.cleanupTicket(tracked === 'tracked-withdraw' ? withdrawTicketFor(ticket) : ticket);
  }

  /**
   * 确保已结束上传尝试的票据存在且可被后续清理发现：已在队列（原 `upload` 或已栅栏切换的 `withdraw`）则保持；无引用且同键无其他票据时经清单 CAS 重新登记原票据；
   * 已由版本引用或已有其他同键/同 ID 票据则不改写清单，避免覆盖合法新上传的归属。
   */
  private async ensureUploadTicket(ticket: PackageCleanup): Promise<'tracked' | 'tracked-withdraw' | 'referenced' | 'conflict'> {
    const withdraw = withdrawTicketFor(ticket);
    return await this.mutateManifest<'tracked' | 'tracked-withdraw' | 'referenced' | 'conflict'>((manifest) => {
      // A still-present ticket (even if a concurrent commit already referenced the object) must stay visible to cleanupTicket so it can be forgotten.
      if (manifest.pendingPackages?.some((item) => matches(ticket, item))) return { result: 'tracked', changed: false };
      if (manifest.pendingPackages?.some((item) => matches(withdraw, item))) return { result: 'tracked-withdraw', changed: false };
      if (this.referenced(manifest, ticket.objectKey)) return { result: 'referenced', changed: false };
      if (manifest.pendingPackages?.some((item) => item.id === ticket.id || this.sameObject(item.objectKey, ticket.objectKey))) {
        return { result: 'conflict', changed: false };
      }
      (manifest.pendingPackages ??= []).push({ ...ticket });
      return { result: 'tracked' };
    });
  }

  /**
   * 撤回指定版本记录并在无其他引用时登记 `withdraw` 清理票据，随后立即尝试一次物理文件回收。
   * - 若该版本及对应待清理票据均不存在，返回 `null`（对应 HTTP 404）；
   * - 若清单已移除但底层对象尚在锁占用或清理失败中，返回 `{ cleanupPending: true }`（对应 HTTP 202）。
   */
  async withdrawRelease(id: string): Promise<{ cleanupPending: boolean } | null> {
    const known = await this.mutateManifest((manifest) => {
      const index = manifest.releases.findIndex((item) => item.id === id);
      if (index < 0) {
        const pending = manifest.pendingPackages?.some((item) => item.id === id && item.action === 'withdraw');
        return { result: Boolean(pending), changed: false };
      }
      const [removed] = manifest.releases.splice(index, 1);
      assertMetadata(Boolean(removed.objectKey));
      if (!this.referenced(manifest, removed.objectKey)) {
        (manifest.pendingPackages ??= []).push({
          id, objectKey: removed.objectKey, sha256: removed.sha256 || '', action: 'withdraw'
        });
      }
      return { result: true };
    });
    if (!known) return null;
    await this.retryPackageCleanup(id);
    const fresh = await this.readManifest();
    return { cleanupPending: Boolean(fresh.pendingPackages?.some((item) => item.id === id)) };
  }

  /**
   * 依据单张 `PackageCleanup` 票据安全清理对应安装包文件（调用方必须已持有该对象的 `packageScope` 锁）：
   * 二次核验清单无引用、路径属于 `releases/(android|harmony)/` 且实际文件 SHA-256 与票据一致后才执行删除，绝不做目录或桶级盲扫。
   * 对 `upload` 票据在物理删除或遗弃前先经清单 CAS 原子切换为 `withdraw` 并推进版本令牌，阻断旧上传者迟到的 `If-Match` 提交。
   * 瞬态存储/网络异常返回 `retry` 交由有界退避重调度；只有不可恢复的路径/摘要/元数据失败才返回 `blocked`。
   */
  private async cleanupTicket(ticket: PackageCleanup): Promise<CleanupOutcome> {
    try {
      return await this.cleanupTicketVerified(ticket);
    } catch (error) {
      // Invalid persisted structure, disallowed path/digest or symlink/realpath violations are permanent: retain for manual review.
      if (error instanceof StorageFailure && error.reason === 'invalid-data') return 'blocked';
      // Any other storage/network/backend failure is transient: keep the ticket and let the scheduler retry with backoff.
      return 'retry';
    }
  }

  /** 在 `cleanupTicket` 的瞬态异常边界内执行实际校验、上传栅栏切换、对象删除与票据遗忘 */
  private async cleanupTicketVerified(ticket: PackageCleanup): Promise<CleanupOutcome> {
    const current = await this.readManifest();
    const pending = current.pendingPackages?.find((item) => matches(ticket, item));
    if (!pending) return 'done';
    const key = ticket.objectKey;
    if (this.referenced(current, key)) {
      await this.forgetTicket(ticket);
      return 'done';
    }
    assertMetadata(current.releases.every((release) => Boolean(release.objectKey)));
    assertMetadata(validObjectKey(key) && /^releases\/(android|harmony)\//.test(key));
    assertMetadata(/^[a-f0-9]{64}$/i.test(ticket.sha256));
    const digest = await this.packageDigest(key);
    if (digest === null) {
      if (ticket.action === 'upload') {
        // MinIO multipart uploads are invisible until completion, so null does not prove an expired uploader has stopped.
        // Keep the upload ticket and record when absence was first observed; only forget after a full lease grace.
        if (pending.absentSince === undefined) {
          await this.markUploadAbsent(ticket);
          return 'deferred';
        }
        if (Date.now() - pending.absentSince < this.uploadOrphanGraceMs) return 'deferred';
        // The grace elapsed without the object ever becoming visible: a crashed/aborted upload left an orphan ticket.
        // Re-read once more before fencing/forgetting; a late uploader that materializes afterwards reclaims its own object.
        if (await this.packageDigest(key) !== null) return 'deferred';
        const fenced = await this.fenceUploadTicket(ticket);
        if (fenced === 'referenced') {
          await this.forgetTicket(ticket);
          return 'done';
        }
        if (fenced === 'gone') return 'done';
        await this.forgetTicket(withdrawTicketFor(ticket));
        return 'done';
      }
      // A withdraw ticket whose object is already gone is done; fall through to forget it.
      await this.forgetTicket(ticket);
      return 'done';
    }
    if (digest !== ticket.sha256.toLowerCase()) return 'blocked';
    if (ticket.action === 'upload') {
      // Advance the manifest ETag/version before any physical delete: a stale uploader holding the old If-Match
      // can no longer commit a release referencing this object while/as cleanup removes it.
      const fenced = await this.fenceUploadTicket(ticket);
      if (fenced === 'referenced') {
        await this.forgetTicket(ticket);
        return 'done';
      }
      if (fenced === 'gone') return 'done';
    }
    const withdraw = withdrawTicketFor(ticket);
    const fresh = await this.readManifest();
    assertMetadata(fresh.releases.every((release) => Boolean(release.objectKey)));
    if (!fresh.pendingPackages?.some((item) => matches(withdraw, item))) return 'done';
    if (!this.referenced(fresh, key)) {
      await this.deletePackage(key);
      assertMetadata(await this.packageDigest(key) === null);
    }
    await this.forgetTicket(withdraw);
    return 'done';
  }

  /**
   * 上传票据栅栏：经 `mutateManifest` 原子将 `action: 'upload'` 切换为 `action: 'withdraw'` 并携带最新 ETag/版本令牌提交。
   * 返回 `withdrawn` 表示栅栏已生效；`gone` 表示并发提交已消费票据；`referenced` 表示对象已被正式版本引用，均不得删除对象。
   */
  private async fenceUploadTicket(ticket: PackageCleanup): Promise<'withdrawn' | 'gone' | 'referenced'> {
    assertMetadata(ticket.action === 'upload');
    return await this.mutateManifest<'withdrawn' | 'gone' | 'referenced'>((manifest) => {
      const pending = manifest.pendingPackages?.find((item) => matches(ticket, item));
      if (!pending) return { result: 'gone', changed: false };
      if (this.referenced(manifest, ticket.objectKey)) return { result: 'referenced', changed: false };
      manifest.pendingPackages![manifest.pendingPackages!.indexOf(pending)] = withdrawTicketFor(ticket);
      return { result: 'withdrawn' };
    });
  }

  /** 经清单 CAS 移除指定票据；仅修改仍处于队列表中的精确匹配票据 */
  private async forgetTicket(ticket: PackageCleanup) {
    await this.mutateManifest((manifest) => {
      forget(manifest, ticket);
      return { result: true };
    });
  }

  /** 仅对仍在队列、未被引用且尚未记录缺失起点的 upload 票据写入 `absentSince`，作为宽限期计时依据 */
  private async markUploadAbsent(ticket: PackageCleanup) {
    await this.mutateManifest((manifest) => {
      const pending = manifest.pendingPackages?.find((item) => matches(ticket, item));
      if (!pending || pending.action !== 'upload' || pending.absentSince !== undefined) {
        return { result: false, changed: false };
      }
      if (this.referenced(manifest, ticket.objectKey)) return { result: false, changed: false };
      pending.absentSince = Date.now();
      return { result: true };
    });
  }

  /** 计算有界指数退避延迟：以配置的基础间隔起步，连续失败每次翻倍，倍率上限 16 且单次等待有界 */
  private nextCleanupRetryDelay() {
    const configured = Number.isFinite(this.cleanupRetryDelayMs) ? Math.floor(this.cleanupRetryDelayMs) : LEASE_MS + 100;
    const base = Math.max(10, configured);
    const exponent = Math.min(Math.max(this.cleanupRetryFailures - 1, 0), 4);
    return Math.min(Math.max(base, 60_000), base * 2 ** exponent);
  }

  /** 记录一次瞬态失败并注册退避重试 */
  private scheduleCleanupBackoff() {
    this.cleanupRetryFailures++;
    this.scheduleCleanupRetry(this.nextCleanupRetryDelay());
  }

  /** 注册唯一的延迟清理定时器（unref 不阻止进程退出）；重复调用复用既有定时器，避免孤儿票据造成无限重试或定时器泄漏 */
  private scheduleCleanupRetry(delayMs = this.cleanupRetryDelayMs) {
    if (this.cleanupRetry) return;
    const requested = Number.isFinite(delayMs) ? Math.floor(delayMs) : this.cleanupRetryDelayMs;
    const delay = Math.max(10, requested);
    // A second process can start during an upload, or a stalled uploader can finish after its lease was taken over.
    this.cleanupRetry = setTimeout(() => {
      this.cleanupRetry = undefined;
      void this.retryPackageCleanup().catch(() => {
        console.warn('[storage] cleanup-pending');
        // A thrown background pass (manifest read/guard acquisition outage) must not orphan pending tickets forever.
        this.scheduleCleanupBackoff();
      });
    }, delay);
    this.cleanupRetry.unref();
  }

  /**
   * 扫描并尝试消费当前清单中挂起的 `pendingPackages` 清理票据（可按版本 `id` 过滤）：
   * 采用 `skipBusy = true` 非阻塞抢锁；若因并发上传中或崩溃进程远端租约尚未过期而跳过，或上传票据因对象暂不可见而进入宽限保留，
   * 则注册一次后台定时重试（默认 `LEASE_MS + 100` 毫秒后）；一旦票据被消费或需人工核查便不再为它注册重试。
   * 除清单快照外，还会扫描 `endedUploadTickets` 中尚未被本轮快照覆盖的补偿票据：按原票据 `ensureUploadTicket` 重新登记
   * （已被合法版本引用或被其他票据占用时不改写清单），再由 `cleanupTicket` 在 `packageScope` 守卫内二次核对无引用与摘要一致后删除迟到对象。
   */
  async retryPackageCleanup(id?: string): Promise<number> {
    const snapshot = await this.readManifest();
    let needsRetry = false;
    let needsDeferred = false;
    // Merge in-memory ended upload records with the durable recovery journal so restarts never orphan late uploads.
    const pendingEnded = new Map<string, PackageCleanup>(this.endedUploadTickets);
    try {
      const durable = await this.listPendingUploadRecords();
      for (const entry of durable) {
        const parsed = parsePendingUploadTicket(entry.value);
        if (!parsed) continue;
        const identity = uploadIdentity(parsed);
        if (!pendingEnded.has(identity)) pendingEnded.set(identity, parsed);
      }
    } catch {
      needsRetry = true;
    }
    /** 本轮清单快照已覆盖的补偿票据身份：这些票据直接走常规清理，不重复执行恢复登记 */
    const covered = new Set<string>();
    for (const ticket of snapshot.pendingPackages || []) {
      if (id && ticket.id !== id) continue;
      const identity = uploadIdentity(ticket);
      covered.add(identity);
      const ended = pendingEnded.get(identity);
      let outcome: CleanupOutcome | undefined;
      try {
        outcome = await this.guarded(packageScope(ticket.objectKey), async () => {
          // If this ticket also belongs to an ended upload (local or persisted pre-restart), go through reclaimEndedUpload
          // so a peer forgetting the ticket between the snapshot read and guard acquisition cannot skip reclamation.
          return ended ? await this.reclaimEndedUpload(ended) : await this.cleanupTicket(ticket);
        }, true);
      } catch {
        // Scope guard acquisition or release failed transiently; retry later without blocking other tickets.
        needsRetry = true;
        continue;
      }
      if (outcome === undefined || outcome === 'deferred') needsDeferred = true;
      else if (outcome === 'retry') needsRetry = true;
      // Terminal outcomes clear both in-process and durable journal tracking; retry/deferred keep it queued.
      if (ended && (outcome === 'done' || outcome === 'blocked')) {
        await this.clearEndedUpload(ended);
      }
    }
    // Recovery pass for ended uploads (in-memory or recovered from durable journal after restart) whose manifest ticket
    // was forgotten after grace elapsed. Re-register via CAS unless referenced/owned elsewhere, then verify & reclaim.
    for (const ticket of [...pendingEnded.values()]) {
      if (id && ticket.id !== id) continue;
      const identity = uploadIdentity(ticket);
      if (covered.has(identity)) continue;
      let outcome: CleanupOutcome | undefined;
      try {
        outcome = await this.guarded(packageScope(ticket.objectKey), async () => {
          return await this.reclaimEndedUpload(ticket);
        }, true);
      } catch {
        // Scope guard acquisition or release failed transiently; keep the journal queued and retry with backoff.
        needsRetry = true;
        continue;
      }
      if (outcome === undefined || outcome === 'deferred') needsDeferred = true;
      else if (outcome === 'retry') needsRetry = true;
      else await this.clearEndedUpload(ticket);
    }
    if (needsRetry) {
      this.scheduleCleanupBackoff();
    } else {
      this.cleanupRetryFailures = 0;
      if (needsDeferred) this.scheduleCleanupRetry();
      else if (this.pendingPackages === 0 && this.endedUploadTickets.size === 0 && this.cleanupRetry) {
        clearTimeout(this.cleanupRetry);
        this.cleanupRetry = undefined;
      }
    }
    return this.pendingPackages;
  }
}
