/**
 * 模块职责：定义 Portal 服务端领域数据模型与持久化 JSON 契约，涵盖客户端发布包、应用商店跳转配置、研究文章、存储健康状态与用户问题日志结构。
 * 调用链与依赖：被 `server/` 下全部路由模块（`releases.ts`、`downloads.ts`、`articles.ts`、`reports.ts`、`index.ts`）与存储引擎模块（`storage*.ts`、`releaseStorage.ts`）引用，并与前端 `src/types.ts` 保持序列化字段对齐。
 * 核心约束：
 *   1. 隐私边界：`IssueReportSummary` 为列表索引投影结构，严禁包含 `IssueReportDetail` 中的 `deviceInfo`、`logs` 与 `clientIp` 等敏感诊断字段。
 *   2. 向后兼容：`PortalManifest` 序列化在 `metadata/releases.json` 中，新增字段必须考虑旧归档缺失时的 schema 渐进解析（参见 `storageSchemas.ts`）。
 */
/** 支持直装包上传与分发的客户端目标平台枚举 */
export type Platform = 'android' | 'harmony';

/** iOS 渠道分发状态枚举：即将上架、TestFlight 公测或 App Store 正式上架 */
export type IosStatus = 'coming_soon' | 'testflight' | 'appstore';
/** HarmonyOS 应用市场渠道状态枚举 */
export type HarmonyStatus = 'coming_soon' | 'appgallery';

/** 单个客户端构建版本发布记录（对应安装包元数据及下载计数） */
export interface ReleaseItem {
  id: string;
  platform: Platform;
  version: string;
  versionCode: number;
  fileName: string;
  objectKey: string;
  fileSize: number;
  sha256: string;
  changelog: string;
  isLatest: boolean;
  published: boolean;
  downloads: number;
  createdAt: string;
}

/** iOS 应用商店或 TestFlight 外部跳转配置 */
export interface IosConfig {
  status: IosStatus;
  url: string;
  note: string;
  updatedAt: string;
}

/** HarmonyOS 华为应用市场（AppGallery）外部跳转配置 */
export interface HarmonyConfig {
  status: HarmonyStatus;
  url: string;
  note: string;
  updatedAt: string;
}

/** 官网研究与技术发布文章实体（支持 Markdown 正文、标签与草稿/精选标记） */
export interface ArticleItem {
  id: string;
  slug: string;
  title: string;
  summary: string;
  content: string;
  tags: string[];
  coverUrl: string;
  author: string;
  published: boolean;
  featured: boolean;
  publishedAt: string;
  updatedAt: string;
}

/** Portal 核心清单根文档结构（持久化于 `metadata/releases.json`） */
export interface PortalManifest {
  releases: ReleaseItem[];
  ios: IosConfig;
  harmony: HarmonyConfig;
  articles: ArticleItem[];
}

/** 存储后端运行态摘要信息（用于 `/api/health` 与管理后台状态展示，脱敏不含密钥） */
export interface StorageInfo {
  driver: 'minio' | 'local';
  minioConfigured: boolean;
  minioConnected: boolean;
  pendingPackageCleanup?: number;
  pendingReportCleanup?: number;
  endpoint?: string;
  bucket?: string;
  error?: string;
}

/** 用户上报问题单的处理状态枚举 */
export type ReportStatus = 'open' | 'resolved';

/** 问题单附带的单条客户端脱敏运行日志记录 */
export interface ReportLogEntry {
  ts: string;
  level: 'error' | 'warn' | 'info';
  source: string;
  message: string;
  detail?: string;
}

/** 问题单采集的客户端设备与接口环境快照 */
export interface ReportDeviceInfo {
  appVersion?: string;
  platform?: string;
  userAgent?: string;
  language?: string;
  screen?: string;
  viewport?: string;
  online?: boolean;
  timezone?: string;
  apiProtocol?: string;
  authMode?: string;
}

/** 问题单列表索引摘要（持久化于 `metadata/reports-index.json`，剔除原始日志与客户端 IP） */
export interface IssueReportSummary {
  code: string;
  issueType: string;
  description: string;
  contact?: string;
  status: ReportStatus;
  adminNote?: string;
  appVersion?: string;
  platform?: string;
  logCount: number;
  createdAt: string;
  updatedAt: string;
}

/** 问题单完整诊断详情（独立持久化于 `reports/<CODE>.json`） */
export interface IssueReportDetail extends IssueReportSummary {
  deviceInfo: ReportDeviceInfo;
  logs: ReportLogEntry[];
  clientIp?: string;
}
