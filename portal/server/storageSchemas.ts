/**
 * 模块职责：负责持久化 JSON 文档（`releases.json`、`reports-index.json`、`reports/<CODE>.json`）的运行时结构校验、旧版本默认值补齐、墓碑记录识别及列表摘要投影。
 * 调用链与依赖：依赖 `storageBackend.ts` 导出的 `assertMetadata` 与同目录 `seedArticles.json` 种子文章；被 `releaseStorage.ts` 与 `storage.ts` 在读写前后调用。
 * 核心约束：
 *   1. 拒绝静默修复损坏字段：`parseManifest` 仅当历史归档中 `ios`、`harmony` 或 `articles` 整段为 `undefined` 时补齐默认配置/种子文章；若字段已存在但类型非法则直接抛 `invalid-data` 失败封闭，且通过 `...value` 保留未知扩展字段以支持向前兼容。
 *   2. 严格墓碑契约：`parseReport` 仅当对象恰好只含 `{ _deleted: true, code }` 两个键时才承认为合法删除墓碑，杜绝半截或异常对象触发物理文件误删。
 *   3. 摘要脱敏与容量裁剪：`summarizeReport` 显式白名单拷贝公开摘要字段（过滤 `logs`、`deviceInfo`、`clientIp`），`projectReports` 按创建时间倒序仅保留最新 1,000 条进入索引视图。
 */
import fs from 'node:fs';
import { assertMetadata } from './storageBackend.js';
import type { ArticleItem, IssueReportDetail, IssueReportSummary, PortalManifest } from './types.js';

/** 安装包上传预登记或版本撤回后的待清理对象票据（持久化于 `manifest.pendingPackages`） */
export interface PackageCleanup {
  id: string;
  objectKey: string;
  sha256: string;
  action: 'upload' | 'withdraw';
  /**
   * 仅 `upload` 票据使用：接管过期租约的清理者首次确认对象仍不可见（多分片上传尚未完成或上传进程已崩溃）时的毫秒时间戳。
   * 该字段用于把“在途上传/崩溃残留”与“对象已完成可安全核对删除”区分开，并让无人完成的孤儿票据在宽限期后被最终遗忘。
   */
  absentSince?: number;
}

/** 磁盘/MinIO 实际存储的 Manifest 类型（包含内部恢复用的 `pendingPackages` 队列） */
export type StoredManifest = PortalManifest & { pendingPackages?: PackageCleanup[] };
/** 问题单两阶段删除的持久化墓碑记录 */
export type ReportRemoval = { _deleted: true; code: string };
/** 单条问题单文件解码后的联合类型：正常详情或删除墓碑 */
export type ReportRecord = IssueReportDetail | ReportRemoval;

/** 判断未知值是否为非数组普通对象 */
function object(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

/** 判断未知值是否为每项均具备非空字符串 `id` 的实体记录数组 */
function records(values: unknown): values is Record<string, unknown>[] {
  return Array.isArray(values) && values.every((item) => object(item) && typeof item.id === 'string' && item.id);
}

/** 读取并校验随服务端构建分发的初始种子研究文章列表（`seedArticles.json`） */
function seedArticles(): ArticleItem[] {
  const value = JSON.parse(fs.readFileSync(new URL('./seedArticles.json', import.meta.url), 'utf-8'));
  assertMetadata(records(value));
  return value as unknown as ArticleItem[];
}

/**
 * 校验并归一化 `metadata/releases.json` 清单数据。
 * 历史归档可能早于某个平台配置或文章模块上线：仅缺省字段补默认值，已存在但格式非法的字段一律抛异常阻断写入。
 */
export function parseManifest(value: unknown): StoredManifest {
  assertMetadata(object(value) && records(value.releases));
  assertMetadata(value.articles === undefined || records(value.articles));
  for (const platform of [value.ios, value.harmony]) {
    assertMetadata(platform === undefined || (object(platform) && typeof platform.status === 'string'));
  }
  for (const release of value.releases) {
    assertMetadata(release.objectKey === undefined || typeof release.objectKey === 'string');
  }
  if (value.pendingPackages !== undefined) {
    assertMetadata(records(value.pendingPackages) && value.pendingPackages.every((item) =>
      typeof item.objectKey === 'string' && typeof item.sha256 === 'string' &&
      (item.action === 'upload' || item.action === 'withdraw') &&
      (item.absentSince === undefined ||
        (typeof item.absentSince === 'number' && Number.isSafeInteger(item.absentSince) && item.absentSince >= 0))
    ));
  }
  const now = new Date().toISOString();
  return {
    ...value,
    releases: value.releases,
    ios: value.ios ?? {
      status: 'coming_soon', url: '', note: 'iOS 版正在适配中，即将上架 App Store。', updatedAt: now
    },
    harmony: value.harmony ?? {
      status: 'coming_soon', url: '', note: '鸿蒙版正在上架审核中，即将登陆华为应用市场。', updatedAt: now
    },
    articles: value.articles ?? seedArticles()
  } as unknown as StoredManifest;
}

/** 校验对象是否满足问题单摘要/详情的基础必填字段与记录码正则格式（`^[A-Z0-9-]{1,128}$`） */
function isReport(value: unknown): boolean {
  return object(value) && typeof value.code === 'string' && /^[A-Z0-9-]{1,128}$/.test(value.code) &&
    typeof value.description === 'string' && typeof value.createdAt === 'string' &&
    (value.status === 'open' || value.status === 'resolved' || value.status === undefined) &&
    (value.logs === undefined || Array.isArray(value.logs));
}

/** 校验并返回 `metadata/reports-index.json` 中的问题单摘要列表 */
export function parseReportIndex(value: unknown): IssueReportSummary[] {
  assertMetadata(Array.isArray(value) && value.every(isReport));
  return value;
}

/**
 * 校验单条 `reports/<CODE>.json` 内容，确保内部 `code` 与对象键名一致，并区分正常详情与严格两键墓碑记录。
 */
export function parseReport(value: unknown, code: string): ReportRecord {
  assertMetadata(object(value) && value.code === code);
  if (value._deleted === true) {
    // A partial or malformed object must never authorize a physical delete.
    assertMetadata(Object.keys(value).length === 2);
    return { _deleted: true, code };
  }
  assertMetadata(!('_deleted' in value) && isReport(value));
  return value as unknown as IssueReportDetail;
}

/** 从完整问题详情中提取管理列表所需的脱敏摘要字段，严禁将原始日志、设备明细或客户端 IP 混入索引文件 */
export function summarizeReport(detail: IssueReportDetail): IssueReportSummary {
  return {
    code: detail.code,
    issueType: detail.issueType || '',
    description: detail.description,
    contact: detail.contact,
    status: detail.status === 'resolved' ? 'resolved' : 'open',
    adminNote: detail.adminNote,
    appVersion: detail.appVersion ?? detail.deviceInfo?.appVersion,
    platform: detail.platform ?? detail.deviceInfo?.platform,
    logCount: typeof detail.logCount === 'number' ? detail.logCount : detail.logs?.length || 0,
    createdAt: detail.createdAt,
    updatedAt: detail.updatedAt || detail.createdAt
  };
}

/** 按创建时间倒序排列问题单摘要并截取最新 1,000 条生成有界索引投影（超出 1,000 条的旧详情文件仍保留在底层存储） */
export function projectReports(items: IssueReportSummary[]): IssueReportSummary[] {
  return items.sort((a, b) => Date.parse(b.createdAt) - Date.parse(a.createdAt)).slice(0, 1000);
}
