/**
 * 模块职责：Portal 存储层顶层门面服务 `StorageService`，在 `ReleaseStorage` 基础上补齐用户问题与诊断日志（`reports/`）的崩溃安全持久化、脏标记对账恢复、两阶段墓碑删除与总量容量统计。
 * 调用链与依赖：继承 `ReleaseStorage`，依赖 `storageBackend.ts`、`storageSchemas.ts` 与 `storageLocks.ts`；由 `index.ts` 实例化并注入 `releases.ts`、`articles.ts`、`media.ts`、`downloads.ts` 与 `reports.ts`。
 * 核心约束：
 *   1. 权威详情先行与脏状态跨实例传播：单条详情文件 `reports/<CODE>.json`（含 `{ _deleted: true, code }` 墓碑）是唯一提交真相源（Commit Point），`metadata/reports-index.json` 仅为最多 1,000 条的派生摘要视图；写入详情前必先在共享存储落盘 `metadata/reports-state.json`（`dirty: true`），确保任意后续读者或重启实例在 `withReportsLock` 中先完成对账修复再暴露视图。
 *   2. 容量精确约束：`storedReportCount` 统计全部未物理清理的详情与墓碑总数（不受 1,000 条列表投影截断影响），满额时拒绝新写入（HTTP 503）而绝不静默淘汰用户的历史诊断记录。
 *   3. 两阶段删除不复活与自动对账回收：`deleteReportDetail` 先将详情原子覆写为两键墓碑并移出索引（若超出 1,000 条窗口存在更早记录则自动回填索引），再尝试物理移除对象；即使物理删除因只读文件系统或瞬态故障抛出 `cleanup-pending`，后续每次获取 `withReportsLock` 时均自动幂等重试待清理墓碑直至 `removing` 清空，释放配额且永不复活。
 */
import { randomUUID } from 'node:crypto';
import type { IssueReportDetail, IssueReportSummary, StorageInfo } from './types.js';
import { assertMetadata, reportKey, StorageFailure } from './storageBackend.js';
import { parseReport, parseReportIndex, projectReports, summarizeReport, type ReportRecord } from './storageSchemas.js';
import { ReleaseStorage } from './releaseStorage.js';
import { AsyncMutex, LEASE_MS } from './storageLocks.js';

/** Portal 综合存储服务：统一承载连接生命周期、版本/文章清单事务及问题日志存储引擎 */
export class StorageService extends ReleaseStorage {
  private readonly state = {
    reports: new AsyncMutex(),
    reportRemovals: new Set<string>(),
    reclaimed: new Set<string>(),
    reportsDirty: false,
    storedReports: 0
  };

  /** 初始化底层存储连接、校验或引导版本清单，并对问题日志索引执行一次完整的崩溃恢复对账 */
  async init(): Promise<void> {
    try {
      await this.connect();
      await this.initManifest();
      await this.reconcileReportsIndex();
      console.info('[storage] initialized', this.getInfo().driver);
    } catch (error) {
      this.initError = error instanceof StorageFailure ? error.reason : 'unavailable';
      throw new StorageFailure(this.initError);
    }
  }

  /** 汇总存储后端运行信息，并附带当前待物理清理的问题单墓碑计数 */
  override getInfo(): StorageInfo {
    return {
      ...super.getInfo(),
      pendingReportCleanup: this.state.reportRemovals.size
    };
  }

  /** 在修改详情与派生索引前先向共享存储写入 `dirty: true` 崩溃恢复标记，确保跨进程接管者能识别未完成事务 */
  private async markReportsDirty() {
    this.state.reportsDirty = true;
    await this.writeJson('metadata/reports-state.json', { dirty: true, revision: randomUUID() });
  }

  /** 在详情与索引均一致落盘后写入 `dirty: false` 检查点，同步持久化当前精确报告总数与待清理墓碑集合 */
  private async checkpointReports() {
    if (this.state.reportsDirty) return;
    await this.writeJson('metadata/reports-state.json', {
      dirty: false,
      revision: randomUUID(),
      stored: this.state.storedReports,
      removing: [...this.state.reportRemovals]
    });
  }

  /** 在持有 `reports` 锁后同步远端状态检查点；若发现 `dirty` 状态则全量对账，若存在遗留 `removing` 墓碑则自动幂等重试物理清理并落盘检查点 */
  private async refreshReportState() {
    const status = await this.readJson('metadata/reports-state.json') as {
      stored?: number; removing?: string[]; dirty?: boolean;
    } | undefined;
    if (this.state.reportsDirty || status?.dirty !== false) {
      await this.reconcileLocked();
      await this.checkpointReports();
      return;
    }
    assertMetadata(Number.isSafeInteger(status.stored) && status.stored! >= 0 && Array.isArray(status.removing));
    this.state.storedReports = status.stored!;
    this.state.reportRemovals.clear();
    for (const code of status.removing) {
      assertMetadata(typeof code === 'string' && /^[A-Z0-9-]{1,128}$/.test(code));
      this.state.reportRemovals.add(code);
    }
    if (this.state.reportRemovals.size > 0) {
      for (const code of [...this.state.reportRemovals]) {
        await this.cleanupReport(code).then(() => {
          this.state.reclaimed.add(code);
        }).catch(() => {});
      }
      if (this.state.reclaimed.size > 0) {
        await this.checkpointReports();
      }
    }
  }

  /** 在进程内互斥锁与跨进程/MinIO `reports` 租约锁保护下执行回调，所有读者与写者均先通过 `refreshReportState` 修复中断投影与重试墓碑回收后再访问数据 */
  withReportsLock<T>(task: () => Promise<T>): Promise<T> {
    return this.state.reports.run(() => this.guarded('reports', async () => {
      await this.refreshReportState();
      return await task();
    }));
  }

  /** 返回当前尚未完成物理清理的问题单墓碑记录码列表（须在 `withReportsLock` 内读取） */
  get pendingReportRemovals(): string[] {
    return [...this.state.reportRemovals];
  }

  /** 返回当前占用存储配额的问题单对象总数（含有效详情与尚未完成物理删除的墓碑，须在 `withReportsLock` 内读取） */
  get storedReportCount(): number {
    return this.state.storedReports + this.state.reportRemovals.size;
  }

  /** 读取并校验 `metadata/reports-index.json` 摘要索引列表 */
  async readReportsIndex(): Promise<IssueReportSummary[]> {
    return parseReportIndex(await this.readJson('metadata/reports-index.json'));
  }

  /** 校验并写回问题单摘要索引文件，写成功后清除内存 `reportsDirty` 标记 */
  async writeReportsIndex(items: IssueReportSummary[]): Promise<void> {
    this.state.reportsDirty = true;
    await this.writeJson('metadata/reports-index.json', parseReportIndex(items));
    this.state.reportsDirty = false;
  }

  /** 读取并解析单条 `reports/<CODE>.json` 原始记录（正常详情、删除墓碑或 `null`） */
  private async readRecord(code: string): Promise<ReportRecord | null> {
    const raw = await this.readJson(reportKey(code));
    return raw === undefined ? null : parseReport(raw, code);
  }

  /** 判断指定记录码在底层存储中是否已被占用（含旧于 1,000 条索引窗口的历史详情及待物理清理的墓碑） */
  async hasReport(code: string): Promise<boolean> {
    return (await this.readRecord(code)) !== null;
  }

  /** 读取指定记录码的完整诊断详情（若不存在或已标记为删除墓碑则返回 `null`） */
  async readReportDetail(code: string): Promise<IssueReportDetail | null> {
    const item = await this.readRecord(code);
    return item && !('_deleted' in item) ? item : null;
  }

  /** 标记脏状态后原子落盘单条问题详情（不允许覆盖已处于 `_deleted` 墓碑状态的记录码），新建时递增 `storedReports` */
  async writeReportDetail(report: IssueReportDetail): Promise<void> {
    const detail = parseReport(report, report.code);
    assertMetadata(!('_deleted' in detail));
    const prior = await this.readRecord(report.code);
    assertMetadata(!prior || !('_deleted' in prior));
    await this.markReportsDirty();
    await this.writeJson(reportKey(report.code), detail);
    if (!prior) this.state.storedReports++;
  }

  /**
   * 在 `withReportsLock` 保护下提交新建或更新的问题单：
   * 原子详情写入（`writeReportDetail`）为事务提交点，随后更新派生摘要索引并落盘干净检查点。
   */
  async saveReport(report: IssueReportDetail, index: IssueReportSummary[]): Promise<void> {
    const next = projectReports([summarizeReport(report), ...index.filter((item) => item.code !== report.code)]);
    await this.writeReportDetail(report);
    await this.writeReportsIndex(next);
    await this.checkpointReports();
  }

  /** 二次核验目标文件确为删除墓碑后执行物理删除并验证已消失；失败时保留 `reportRemovals` 登记并抛 `cleanup-pending` */
  private async cleanupReport(code: string) {
    this.state.reportRemovals.add(code);
    try {
      const item = await this.readRecord(code);
      if (item) {
        assertMetadata('_deleted' in item);
        await this.removeReportObject(code);
        assertMetadata(await this.readRecord(code) === null);
      }
      this.state.reportRemovals.delete(code);
    } catch {
      throw new StorageFailure('cleanup-pending');
    }
  }

  /**
   * 两阶段安全删除指定问题单：
   * 先将详情文件覆写为持久化 `{ _deleted: true, code }` 墓碑并更新索引（当存在早于 1,000 条窗口的历史记录时自动回填补齐），
   * 最后尝试物理清理文件并写入检查点，确保崩溃重启后已删记录永不复活。
   */
  async deleteReportDetail(code: string): Promise<boolean> {
    const current = await this.readRecord(code);
    if (!current) {
      // 对账已物理回收的墓碑按具体记录码消费一次幂等成功；无关 reports 请求与其它墓碑不得清空该登记。
      return this.state.reclaimed.delete(code);
    }
    const index = await this.readReportsIndex();
    await this.markReportsDirty();
    if (!('_deleted' in current)) {
      await this.writeJson(reportKey(code), { _deleted: true, code });
      this.state.storedReports--;
    }
    this.state.reportRemovals.add(code);
    const remaining = index.filter((item) => item.code !== code);
    let nextIndex = remaining;
    if (remaining.length < index.length && this.state.storedReports > remaining.length) {
      const indexed = new Set(remaining.map((item) => item.code));
      const candidates = [...remaining];
      for (const other of await this.listReportCodes()) {
        if (other === code || indexed.has(other) || this.state.reportRemovals.has(other)) continue;
        const record = await this.readRecord(other);
        if (record && !('_deleted' in record)) {
          candidates.push(summarizeReport(record));
        }
      }
      nextIndex = projectReports(candidates);
    }
    await this.writeReportsIndex(nextIndex);
    try { await this.cleanupReport(code); } finally { await this.checkpointReports(); }
    return true;
  }

  /**
   * 在持有 `reports` 锁的前提下合并现有索引与 `reports/` 目录下全部详情对象，重算权威摘要索引与容量计数，并尽力回收残留墓碑文件。
   */
  private async reconcileLocked(): Promise<number> {
    this.state.reportsDirty = true;
    const raw = await this.readJson('metadata/reports-index.json');
    const previous = raw === undefined ? [] : parseReportIndex(raw);
    const codes = new Set([...previous.map((item) => item.code), ...await this.listReportCodes()]);
    const removed: string[] = [];
    const summaries: IssueReportSummary[] = [];
    for (const code of codes) {
      const record = await this.readRecord(code);
      // Never erase a still-indexed report merely because a list or detail read was incomplete.
      assertMetadata(record);
      if ('_deleted' in record) removed.push(code);
      else summaries.push(summarizeReport(record));
    }
    const next = projectReports(summaries);
    if (raw === undefined || JSON.stringify(previous) !== JSON.stringify(next)) {
      await this.writeReportsIndex(next);
    }
    this.state.reportsDirty = false;
    this.state.storedReports = summaries.length;
    this.state.reportRemovals.clear();
    for (const code of removed) {
      // A retained marker is safe and retriable, including when the filesystem is still read-only.
      await this.cleanupReport(code).then(() => {
        this.state.reclaimed.add(code);
      }).catch(() => {});
    }
    const existing = new Set(previous.map((item) => item.code));
    return next.filter((item) => !existing.has(item.code)).length;
  }

  /** 启动期或手动触发的全量问题日志索引对账入口（最长等待 `LEASE_MS + 5_000` 毫秒以接管崩溃前序写者即将过期的远端租约） */
  async reconcileReportsIndex(): Promise<number> {
    return this.state.reports.run(() => this.guarded('reports', async () => {
      const recovered = await this.reconcileLocked();
      await this.checkpointReports();
      return recovered;
    }, false, LEASE_MS + 5_000));
  }
}
