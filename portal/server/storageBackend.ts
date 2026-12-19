/**
 * 模块职责：实现统一抽象存储后端基类 `StorageBackend`，屏蔽 MinIO S3 对象存储与本地文件系统（Local FS）在连接探活、作用域租约守卫绑定、版本化 JSON 原子读写、安装包与媒体文件传输、SHA-256 摘要回读及预签名/代理下载判定上的底层差异。
 * 调用链与依赖：依赖 `minio`、`storageErrors.ts`、`storageLocks.ts`、`conditionalObjects.ts` 与 `privateStorage.ts`；作为 `ReleaseStorage`（进而 `StorageService`）的基类，并导出 `reportKey`、`validObjectKey` 等路径安全原语供路由层调用。
 * 核心约束：
 *   1. 数据源永久绑定不降级：单实例在构造期一旦选定 `minio` 驱动（生产环境默认），即使 MinIO 连接失败也绝不静默回退写入本地磁盘目录，防止双源脑裂。
 *   2. 异步上下文锁透传与双重租约校验：通过 `AsyncLocalStorage` 追踪当前调用链持有的 `Guard[]` 与 `reportVersions` 版本缓存；每次 `writeJson`、`removeReportObject`、`uploadPackage`、`deletePackage` 前后均执行 `checkGuards()`，并在 MinIO 模式下配合 `conditionalPut` 防止租约超时后的迟到覆盖写。本地模式没有服务端 If-Match，`writeJson` 通过 `localCommitGuard` 获取 `.portal-locks/json-<hash>` 跨进程提交锁（截止时间不超出外层租约、且为每次写入分配持有者专属 `.stage` 暂存子目录）覆盖「版本比对 + 临时文件写入 + fsync + rename」全流程；对端接管过期锁前会先销毁旧暂存目录，即使失锁旧写者正好暂停在 `rename` 处恢复也会因源文件已不存在（`ENOENT`）而原子失败，绝不覆写新清单。
 *   3. 路径穿越与符号链接防护：`validObjectKey` 强制限定 `media/` 或 `releases/` 前缀并拦截控制字符、Windows 非法字符及尾随点/空格；`resolveLocalFilePath` 与 `packageDigest` 额外校验 `startsWith(localFiles + sep)`、`lstat` 非符号链接以及 `realpath` 相对路径恒等。
 */
import { AsyncLocalStorage } from 'node:async_hooks';
import crypto from 'node:crypto';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import * as Minio from 'minio';
import { assertMetadata, errorCode, StorageFailure } from './storageErrors.js';
import { acquireGuard, LEASE_MS, localCommitGuard, localGuard, minioGuard, type Guard } from './storageLocks.js';
import { conditionalPut, readObject, StaleObject, verifyWriteConditions } from './conditionalObjects.js';
import { downloadSigner, requirePrivateBucket } from './privateStorage.js';
export { assertMetadata, StorageFailure } from './storageErrors.js';
import type { StorageInfo } from './types.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
type Driver = StorageInfo['driver'];
type ClientFactory = (options: Minio.ClientOptions) => Minio.Client;
type MetadataKey = 'metadata/reports-state.json' | 'metadata/releases.json' | 'metadata/initialized.json' | 'metadata/reports-index.json' | `reports/${string}.json`;

/** 校验问题记录码格式并生成标准对象存储键 `reports/<CODE>.json` */
export function reportKey(code: string): `reports/${string}.json` {
  assertMetadata(/^[A-Z0-9-]{1,128}$/.test(code));
  return `reports/${code}.json`;
}

/** 校验业务文件 `objectKey` 是否为合法、跨平台可移植的 `media/` 或 `releases/` 子路径（禁止 `..`/空段/控制字符/Windows 保留符号） */
export function validObjectKey(key: string): boolean {
  return typeof key === 'string' && /^(?:media|releases)\//.test(key) &&
    key.split('/').every((part) => part.length > 0 && !/[\x00-\x1f\\:*?"<>|]|[. ]$/.test(part));
}

/** 按路径分段对 `objectKey` 逐段做百分号编码并保留 `/` 分隔符，生成兼容 Nginx/Apache 反向代理的多段路由路径 */
export function encodeObjectKeyPath(key: string): string {
  return key.split('/').map(encodeURIComponent).join('/');
}

/**
 * 本地磁盘模式下的原子 JSON 落盘：
 * 在提交锁持有者专属的 `stageDir` 中以 `wx` 独占标志创建唯一临时文件（绝不重建已被对端接管销毁的暂存目录）、写入并 `fsync` 刷盘后原子 `rename` 替换目标文件（针对 Windows 瞬态文件句柄锁做最多 3 次短退避重试）。
 * `beforeRename` 由调用方在持有跨进程提交锁期间传入，在每次 rename 前复验外层与提交锁租约守卫；校验失败或暂存文件已被接管销毁时不发布目标文件并清理残余临时文件。
 */
async function atomicJson(target: string, payload: string, stageDir: string, beforeRename?: () => void): Promise<void> {
  await fsp.mkdir(path.dirname(target), { recursive: true });
  const tmp = path.join(stageDir, crypto.randomUUID() + '.tmp');
  const file = await fsp.open(tmp, 'wx', 0o600);
  try {
    try {
      await file.writeFile(payload, 'utf-8');
      await file.sync();
    } finally {
      await file.close();
    }
    for (let attempt = 0; ; attempt++) {
      // Never publish a stale payload: re-check the caller's lease guard immediately before each rename attempt.
      beforeRename?.();
      try {
        await fsp.rename(tmp, target);
        return;
      } catch (error) {
        if (attempt === 3 || !['EPERM', 'EACCES', 'EBUSY'].includes(errorCode(error) || '')) throw error;
        await new Promise((resolve) => setTimeout(resolve, 15 * (attempt + 1)));
      }
    }
  } catch (error) {
    // Only a uniquely named temporary file created above is disposable.
    await fsp.unlink(tmp).catch(() => {});
    throw error;
  }
}

/**
 * 本地模式按元数据键派生写互斥作用域（`.portal-locks/json-<hash>`），
 * 让同一数据目录上的所有进程围绕同一个 JSON 对象的版本比对与原子替换串行执行，同时不泄露对象键原文。
 */
function jsonWriteScope(key: MetadataKey): string {
  return 'json-' + crypto.createHash('sha256').update(key).digest('hex').slice(0, 24);
}

/**
 * 抽象存储后端基类：单个服务实例终身固定绑定单一数据源（`minio` 或 `local`），连接失败后亦不发生跨源降级。
 */
export abstract class StorageBackend {
  private readonly dir = path.resolve(process.env.PORTAL_DATA_DIR || path.join(__dirname, '../data'));
  private readonly localFiles = path.join(this.dir, 'files');
  private readonly bucket = process.env.MINIO_BUCKET || 'nuwa-releases';
  private readonly endpoint = process.env.MINIO_ENDPOINT || '';
  private readonly port = Number(process.env.MINIO_PORT || 9000);
  private readonly useSSL = process.env.MINIO_USE_SSL === 'true';
  private readonly publicUrl = (process.env.MINIO_PUBLIC_URL || '').replace(/\/+$/, '');
  private readonly presignExpiry = Number(process.env.MINIO_PRESIGN_EXPIRY || 3600);
  private readonly requested = (process.env.STORAGE_DRIVER || '').trim().toLowerCase();
  private readonly minioConfigured = Boolean(this.endpoint && process.env.MINIO_ACCESS_KEY && process.env.MINIO_SECRET_KEY);
  private readonly driver: Driver = this.requested === 'local' ||
    (!this.requested && process.env.NODE_ENV !== 'production' && !this.endpoint &&
      !process.env.MINIO_ACCESS_KEY && !process.env.MINIO_SECRET_KEY) ? 'local' : 'minio';
  private client: Minio.Client | null = null;
  private signer: Minio.Client | null = null;
  private readonly guards = new AsyncLocalStorage<Guard[]>();
  private readonly reportVersions = new AsyncLocalStorage<Map<MetadataKey, string | null>>();
  private connected = false;
  /** 作用域守卫的租约有效期（生产固定为 `LEASE_MS`；测试可覆写为更短值以在真实时钟下复现过期接管） */
  protected leaseMs = LEASE_MS;
  protected initError?: StorageFailure['reason'];

  constructor(private readonly createClient: ClientFactory = (options) => new Minio.Client(options)) {}

  /** 初始化底层存储连接：创建本地目录或建桶、校验私有桶策略、探活 ETag 条件写能力并构建下载签名客户端 */
  protected async connect(): Promise<void> {
    this.connected = false;
    this.initError = undefined;
    if (this.requested && this.requested !== 'local' && this.requested !== 'minio') {
      throw new StorageFailure('configuration');
    }
    if (this.driver === 'local') {
      await fsp.mkdir(this.localFiles, { recursive: true });
    } else {
      if (!this.minioConfigured) throw new StorageFailure('configuration');
      if (!Number.isSafeInteger(this.presignExpiry) || this.presignExpiry < 1 || this.presignExpiry > 604800) {
        throw new StorageFailure('configuration');
      }
      const options = {
        endPoint: this.endpoint,
        port: this.port,
        useSSL: this.useSSL,
        accessKey: process.env.MINIO_ACCESS_KEY!,
        secretKey: process.env.MINIO_SECRET_KEY!
      };
      const client = this.createClient(options);
      if (!(await client.bucketExists(this.bucket))) {
        try {
          await client.makeBucket(this.bucket, 'us-east-1');
        } catch (error) {
          if (errorCode(error) !== 'BucketAlreadyOwnedByYou' || !(await client.bucketExists(this.bucket))) throw error;
        }
      }
      await requirePrivateBucket(client, this.bucket);
      await verifyWriteConditions(client, this.bucket);
      this.signer = await downloadSigner(client, this.bucket, this.publicUrl, options, this.createClient);
      this.client = client;
    }
    this.connected = true;
  }

  /** 获取已就绪的 MinIO 客户端（`local` 驱动返回 `null`；未初始化或初始化失败时抛 `StorageFailure('unavailable')`） */
  protected get backend(): Minio.Client | null {
    if (!this.connected || this.initError || (this.driver === 'minio' && !this.client)) {
      throw new StorageFailure('unavailable');
    }
    return this.client;
  }

  /** 返回脱敏后的存储驱动运行状态（供健康检查与管理台头部徽章展示） */
  getInfo(): StorageInfo {
    return {
      driver: this.driver,
      minioConfigured: this.minioConfigured,
      minioConnected: this.driver === 'minio' && this.connected && !this.initError,
      endpoint: this.driver === 'minio' && this.endpoint
        ? (this.useSSL ? 'https://' : 'http://') + this.endpoint + ':' + this.port : undefined,
      bucket: this.driver === 'minio' ? this.bucket : undefined,
      error: this.initError
    };
  }

  private metadataPath(key: MetadataKey) {
    return path.join(this.dir, key.replace(/^metadata\//, ''));
  }

  /** 检查当前异步上下文中所有外层锁守卫租约是否仍在有效期内 */
  protected checkGuards() {
    for (const guard of this.guards.getStore() || []) guard.check();
  }

  /**
   * 在指定锁作用域 `scope` 的保护下执行异步临界区 `task`：
   * - MinIO 模式下 `manifest` 作用域直接走 `releases.json` 自身 ETag CAS 乐观并发控制，无需额外锁对象；
   * - 其他作用域（`reports`、`package-xx` 及本地模式全部作用域）先获取租约守卫并注入 `AsyncLocalStorage`，退出时在 `finally` 归还租约。
   */
  protected guarded<T>(scope: string, task: () => Promise<T>, skipBusy?: false, waitMs?: number): Promise<T>;
  protected guarded<T>(scope: string, task: () => Promise<T>, skipBusy: true): Promise<T | undefined>;
  protected async guarded<T>(scope: string, task: () => Promise<T>, skipBusy = false, waitMs?: number): Promise<T | undefined> {
    const client = this.backend;
    // MinIO uses the manifest's own ETag. Independent package guards protect only their own staging/cleanup.
    if (client && scope === 'manifest') return task();
    const guard = await acquireGuard(() => client ?
      minioGuard(client, this.bucket, scope, this.leaseMs) : localGuard(this.dir, scope, this.leaseMs), skipBusy, waitMs);
    if (!guard) return undefined;
    try {
      const execute = scope === 'reports' ? () => this.reportVersions.run(new Map(), task) : task;
      return await this.guards.run([...(this.guards.getStore() || []), guard], execute);
    } finally {
      await guard.release();
    }
  }

  /**
   * 读取元数据 JSON 及其并发控制版本令牌（MinIO 为响应 ETag，本地为全文 SHA-256）。
   * 仅明确键不存在（`NoSuchKey` / `ENOENT`）时返回 `{ value: undefined, version: null }`；半流截断、JSON 语法错误、权限与桶异常均向上抛出。
   */
  protected async readVersioned(key: MetadataKey) {
    const client = this.backend;
    let raw: string | undefined;
    let version: string | null = null;
    if (client) {
      const response = await readObject(client, this.bucket, key);
      raw = response.text;
      version = response.etag;
    } else {
      try {
        raw = await fsp.readFile(this.metadataPath(key), 'utf-8');
        version = crypto.createHash('sha256').update(raw).digest('hex');
      } catch (error) {
        if (errorCode(error) !== 'ENOENT') throw error;
      }
    }
    this.reportVersions.getStore()?.set(key, version);
    try {
      return { value: raw === undefined ? undefined : JSON.parse(raw) as unknown, version };
    } catch {
      throw new StorageFailure('invalid-data');
    }
  }

  /** 读取指定元数据键反序列化后的 JSON 值（不存在时返回 `undefined`） */
  protected async readJson(key: MetadataKey): Promise<unknown> {
    return (await this.readVersioned(key)).value;
  }

  /** 计算当前本地提交锁允许的最长存活时间：校验所有外层守卫有效，并严格对齐最短外层剩余租约 */
  private localCommitLeaseMs(): number {
    let limit = this.leaseMs;
    for (const guard of this.guards.getStore() || []) {
      guard.check();
      if (guard.remainingMs) limit = Math.min(limit, guard.remainingMs());
    }
    return Math.max(1, limit);
  }

  /** 读取本地元数据文件当前全文 SHA-256（文件不存在返回 `null`），供提交锁内 CAS 版本比对而不覆写 `reportVersions` */
  private async readLocalVersion(target: string): Promise<string | null> {
    try {
      const raw = await fsp.readFile(target, 'utf-8');
      return crypto.createHash('sha256').update(raw).digest('hex');
    } catch (error) {
      if (errorCode(error) === 'ENOENT') return null;
      throw error;
    }
  }

  /**
   * 校验活跃锁守卫并按期望版本原子写入格式化 JSON 元数据，防止租约过期后的迟到请求覆盖新持有者写入的数据。
   */
  protected async writeJson(key: MetadataKey, data: unknown, version?: string | null): Promise<string> {
    this.checkGuards();
    const payload = JSON.stringify(data, null, 2);
    const client = this.backend;
    if (client) {
      // Guard even an in-flight write that reaches the server after a lease has expired.
      const versions = this.reportVersions.getStore();
      const expected = version !== undefined ? version :
        versions?.has(key) ? versions.get(key)! : (await this.readVersioned(key)).version;
      this.checkGuards();
      const next = await conditionalPut(client, this.bucket, key, payload, expected);
      versions?.set(key, next);
      return next;
    }
    // Local FS has no server-side If-Match. Acquire a cross-process commit guard whose deadline cannot outlive any outer
    // lease and whose owner-exclusive `.stage` directory holds the temp file: if this writer stalls past its lease,
    // a peer reclaims the commit lock and destroys `.stage` before committing, making any resumed rename fail with ENOENT.
    const commitGuard = await acquireGuard(() =>
      localCommitGuard(this.dir, jsonWriteScope(key), this.leaseMs, this.localCommitLeaseMs()));
    if (!commitGuard) throw new StorageFailure('unavailable');
    try {
      // The outer scope guard (manifest/reports/package) may have expired while waiting for the commit lock.
      this.checkGuards();
      commitGuard.check();
      const target = this.metadataPath(key);
      const versions = this.reportVersions.getStore();
      const expected = version !== undefined ? version : versions?.has(key) ? versions.get(key)! : undefined;
      if (expected !== undefined && (await this.readLocalVersion(target)) !== expected) throw new StaleObject();
      // Re-verify both outer scope leases and commit-lock ownership immediately before every rename attempt.
      await atomicJson(target, payload, commitGuard.stageDir, () => {
        this.checkGuards();
        commitGuard.check();
      });
      const next = crypto.createHash('sha256').update(payload).digest('hex');
      versions?.set(key, next);
      return next;
    } catch (error) {
      // If a peer reclaimed our expired commit guard and destroyed our `.stage` dir while paused in rename/open,
      // surface a deterministic StorageFailure('unavailable') instead of a raw ENOENT.
      if (errorCode(error) === 'ENOENT') {
        this.checkGuards();
        commitGuard.check();
      }
      throw error;
    } finally {
      await commitGuard.release();
    }
  }

  /** 物理删除单条问题单对象（调用方须已持有 `reports` 锁且已写入墓碑确认；对象已不存在时视为幂等成功） */
  protected async removeReportObject(code: string): Promise<void> {
    this.checkGuards();
    const key = reportKey(code);
    const client = this.backend;
    if (client) {
      try {
        await client.removeObject(this.bucket, key);
      } catch (error) {
        if (errorCode(error) !== 'NoSuchKey' &&
          !(errorCode(error) === 'NotFound' && await client.bucketExists(this.bucket))) {
          throw error;
        }
      }
    } else {
      try {
        await fsp.unlink(this.metadataPath(key));
      } catch (error) {
        if (errorCode(error) !== 'ENOENT') throw error;
      }
    }
  }

  /** 枚举底层存储 `reports/` 目录下所有现存问题单记录码（用于崩溃后索引对账重建） */
  protected async listReportCodes(): Promise<string[]> {
    const codes: string[] = [];
    const collect = (name: string) => {
      const match = /^([A-Z0-9-]+)\.json$/.exec(name);
      if (match) codes.push(match[1]);
    };
    const client = this.backend;
    if (client) {
      for await (const item of client.listObjectsV2(this.bucket, 'reports/', true)) {
        if (item.name?.startsWith('reports/')) collect(item.name.slice('reports/'.length));
      }
    } else {
      try {
        for (const name of await fsp.readdir(path.join(this.dir, 'reports'))) collect(name);
      } catch (error) {
        if (errorCode(error) !== 'ENOENT') throw error;
      }
    }
    return codes;
  }

  /** 将未决上传补偿操作持久化到独立操作日志 `metadata/pending-uploads/<hash>.json`（不依赖清单锁，跨进程重启可恢复） */
  protected async writePendingUploadRecord(idHash: string, data: unknown): Promise<void> {
    assertMetadata(/^[a-f0-9]{16,64}$/.test(idHash));
    const payload = JSON.stringify(data, null, 2);
    const client = this.backend;
    if (client) {
      await client.putObject(this.bucket, `metadata/pending-uploads/${idHash}.json`, Buffer.from(payload, 'utf-8'));
      return;
    }
    const dir = path.join(this.dir, 'pending-uploads');
    await fsp.mkdir(dir, { recursive: true });
    const target = path.join(dir, `${idHash}.json`);
    const tmp = path.join(dir, `${idHash}.${crypto.randomUUID()}.tmp`);
    const file = await fsp.open(tmp, 'wx', 0o600);
    try {
      try {
        await file.writeFile(payload, 'utf-8');
        await file.sync();
      } finally {
        await file.close();
      }
      await fsp.rename(tmp, target);
    } catch (error) {
      await fsp.unlink(tmp).catch(() => {});
      throw error;
    }
  }

  /** 删除已完成或已确认终结的未决上传补偿日志对象（幂等，缺失视为成功） */
  protected async removePendingUploadRecord(idHash: string): Promise<void> {
    assertMetadata(/^[a-f0-9]{16,64}$/.test(idHash));
    const client = this.backend;
    if (client) {
      try {
        await client.removeObject(this.bucket, `metadata/pending-uploads/${idHash}.json`);
      } catch (error) {
        if (errorCode(error) !== 'NoSuchKey' &&
          !(errorCode(error) === 'NotFound' && await client.bucketExists(this.bucket))) {
          throw error;
        }
      }
      return;
    }
    try {
      await fsp.unlink(path.join(this.dir, 'pending-uploads', `${idHash}.json`));
    } catch (error) {
      if (errorCode(error) !== 'ENOENT') throw error;
    }
  }

  /** 枚举并读取独立操作日志 `metadata/pending-uploads/` 中所有未决上传补偿记录（用于服务重启后自动续清迟到对象） */
  protected async listPendingUploadRecords(): Promise<Array<{ idHash: string; value: unknown }>> {
    const records: Array<{ idHash: string; value: unknown }> = [];
    const client = this.backend;
    if (client) {
      const prefix = 'metadata/pending-uploads/';
      for await (const item of client.listObjectsV2(this.bucket, prefix, true)) {
        if (!item.name?.startsWith(prefix)) continue;
        const match = /^([a-f0-9]{16,64})\.json$/.exec(item.name.slice(prefix.length));
        if (!match) continue;
        const res = await readObject(client, this.bucket, item.name);
        if (res.text === undefined) continue;
        try {
          records.push({ idHash: match[1], value: JSON.parse(res.text) as unknown });
        } catch {
          records.push({ idHash: match[1], value: null });
        }
      }
      return records;
    }
    const dir = path.join(this.dir, 'pending-uploads');
    let names: string[];
    try {
      names = await fsp.readdir(dir);
    } catch (error) {
      if (errorCode(error) === 'ENOENT') return records;
      throw error;
    }
    for (const name of names) {
      const match = /^([a-f0-9]{16,64})\.json$/.exec(name);
      if (!match) continue;
      let raw: string;
      try {
        raw = await fsp.readFile(path.join(dir, name), 'utf-8');
      } catch (error) {
        if (errorCode(error) === 'ENOENT') continue;
        throw error;
      }
      try {
        records.push({ idHash: match[1], value: JSON.parse(raw) as unknown });
      } catch {
        records.push({ idHash: match[1], value: null });
      }
    }
    return records;
  }

  /** 检查 `releases/` 前缀下是否已存在任何安装包文件（防止在 `releases.json` 意外丢失时误执行空库初始化） */
  protected async hasReleaseFiles(): Promise<boolean> {
    const client = this.backend;
    if (client) {
      for await (const item of client.listObjectsV2(this.bucket, 'releases/', true)) {
        if (item.name) return true;
      }
      return false;
    }
    try {
      return (await fsp.readdir(path.join(this.localFiles, 'releases'))).length > 0;
    } catch (error) {
      if (errorCode(error) === 'ENOENT') return false;
      throw error;
    }
  }

  /** 将合法 `objectKey` 解析为本地文件目录下的绝对路径，并二次断言未越出 `localFiles` 根目录 */
  resolveLocalFilePath(objectKey: string): string {
    assertMetadata(validObjectKey(objectKey));
    const full = path.resolve(this.localFiles, objectKey);
    assertMetadata(full.startsWith(this.localFiles + path.sep));
    return full;
  }

  /** 判断两个 `objectKey` 是否指向同一底层对象（本地模式按大小写不敏感匹配以兼容 Windows/macOS 文件系统） */
  protected sameObject(a: string, b: string) {
    return a === b || (this.driver === 'local' && a.toLowerCase() === b.toLowerCase());
  }

  /** 将本地上传临时文件写入目标 `objectKey`（本地模式启用 `COPYFILE_EXCL` 严禁静默覆盖既有文件） */
  async uploadPackage(objectKey: string, localTempPath: string, contentType: string): Promise<void> {
    this.checkGuards();
    assertMetadata(validObjectKey(objectKey));
    const client = this.backend;
    if (client) {
      await client.fPutObject(this.bucket, objectKey, localTempPath, { 'Content-Type': contentType });
      return;
    }
    const dest = this.resolveLocalFilePath(objectKey);
    const directory = path.dirname(dest);
    await fsp.mkdir(directory, { recursive: true });
    // Copy into a sibling temp file first, then publish atomically with a hard link so an interrupted/ENOSPC copy
    // can never leave a truncated target that would permanently block cleanupTicket digest verification.
    const tmp = path.join(directory, '.upload-' + crypto.randomUUID() + '.tmp');
    try {
      await fsp.copyFile(localTempPath, tmp, fs.constants.COPYFILE_EXCL);
      await fsp.link(tmp, dest);
    } finally {
      await fsp.unlink(tmp).catch(() => {});
    }
  }

  /** 回读已落盘安装包并流式计算 SHA-256 十六进制摘要（本地模式额外校验非符号链接及 `realpath` 归属），用于上传验收与删除前身份核验 */
  protected async packageDigest(key: string): Promise<string | null> {
    const client = this.backend;
    let stream: NodeJS.ReadableStream;
    if (client) {
      try {
        stream = await client.getObject(this.bucket, key);
      } catch (error) {
        if (errorCode(error) === 'NoSuchKey') return null;
        throw error;
      }
    } else {
      const location = this.resolveLocalFilePath(key);
      try {
        const stat = await fsp.lstat(location);
        assertMetadata(stat.isFile() && !stat.isSymbolicLink());
        const relative = path.relative(await fsp.realpath(this.localFiles), await fsp.realpath(location));
        assertMetadata(this.sameObject(relative, path.normalize(key)));
      } catch (error) {
        if (errorCode(error) === 'ENOENT') return null;
        throw error;
      }
      stream = fs.createReadStream(location);
    }
    const hash = crypto.createHash('sha256');
    for await (const chunk of stream) hash.update(chunk);
    return hash.digest('hex');
  }

  /** 物理移除 `releases/` 前缀下的孤儿或已撤回安装包对象 */
  protected async deletePackage(objectKey: string): Promise<void> {
    this.checkGuards();
    assertMetadata(validObjectKey(objectKey) && objectKey.startsWith('releases/'));
    const client = this.backend;
    if (client) {
      await client.removeObject(this.bucket, objectKey);
    } else {
      try {
        await fsp.unlink(this.resolveLocalFilePath(objectKey));
      } catch (error) {
        if (errorCode(error) !== 'ENOENT') throw error;
      }
    }
  }

  /** 判断当前 MinIO 模式是否因未配置公网签名源或显式启用 `MINIO_PROXY_DOWNLOAD` 而需由 Portal 反向代理流式下发安装包 */
  shouldProxyDownload(): boolean {
    return Boolean(this.backend && !this.signer);
  }

  /** 打开 MinIO 中指定 `releases/` 安装包的可读字节流（供服务端代理下载使用） */
  async getPackageStream(objectKey: string) {
    assertMetadata(validObjectKey(objectKey) && objectKey.startsWith('releases/'));
    const client = this.backend;
    if (!client) throw new StorageFailure('configuration');
    return client.getObject(this.bucket, objectKey);
  }

  /** 生成指定已发布安装包的外部下载 URL（MinIO 公网模式生成单对象限时预签名 GET，本地模式生成反向代理友好的多段 `/api/local-files/...` 路由地址） */
  async getDownloadUrl(objectKey: string, fileName: string): Promise<string> {
    assertMetadata(validObjectKey(objectKey) && objectKey.startsWith('releases/'));
    if (this.backend) {
      if (!this.signer) throw new StorageFailure('configuration');
      return this.signer.presignedGetObject(this.bucket, objectKey, this.presignExpiry, {
        'response-content-disposition': 'attachment; filename="' + encodeURIComponent(fileName) + '"'
      });
    }
    return '/api/local-files/' + encodeObjectKeyPath(objectKey);
  }

  /** 打开 `media/` 前缀下文章图片的可读字节流（不存在时返回 `null`，供 `media.ts` 执行文件头魔数嗅探后回传） */
  async getMediaStream(objectKey: string): Promise<{ stream: NodeJS.ReadableStream; contentType?: string } | null> {
    assertMetadata(validObjectKey(objectKey) && objectKey.startsWith('media/'));
    const client = this.backend;
    if (client) {
      try {
        const stat = await client.statObject(this.bucket, objectKey);
        const stream = await client.getObject(this.bucket, objectKey);
        return { stream, contentType: stat.metaData?.['content-type'] || 'application/octet-stream' };
      } catch (error) {
        if (errorCode(error) === 'NoSuchKey' ||
          (errorCode(error) === 'NotFound' && await client.bucketExists(this.bucket))) return null;
        throw error;
      }
    }
    const dest = this.resolveLocalFilePath(objectKey);
    try {
      return { stream: (await fsp.open(dest, 'r')).createReadStream() };
    } catch (error) {
      if (errorCode(error) === 'ENOENT') return null;
      throw error;
    }
  }
}
