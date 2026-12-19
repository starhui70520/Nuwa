/**
 * 模块职责：定义 Portal 前端单页应用使用的 TypeScript 接口与领域类型，描述公开版本/文章 API 响应及管理后台安装包、商店配置与问题日志的数据契约。
 * 调用链与依赖：零运行时依赖纯类型模块；被 `src/publicData.ts`、`src/adminApi.ts` 及 `src/components/` 下各页面与管理台组件导入，与服务端 `server/types.ts` JSON 载荷严格对齐。
 * 核心约束：
 *   1. 前后端契约一致性：修改任一响应字段（如 `PublicReleasesResponse`、`AdminReleasesResponse`、`IssueReportDetail`）必须同步检查服务端路由输出与 `publicData.ts` 运行时守卫。
 *   2. 敏感字段边界：列表查询仅返回 `IssueReportSummary[]`，设备环境、运行日志与客户端 IP 仅在单条详情 `IssueReportDetail` 中按需加载。
 */
/** 支持官网直装包管理的客户端平台枚举 */
export type Platform = 'android' | 'harmony';

/** iOS 应用商店/TestFlight 分发状态枚举 */
export type IosStatus = 'coming_soon' | 'testflight' | 'appstore';
/** HarmonyOS 华为应用市场分发状态枚举 */
export type HarmonyStatus = 'coming_soon' | 'appgallery';

/** 单个客户端版本发布项元数据 */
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

/** iOS 渠道外部跳转配置 */
export interface IosConfig {
  status: IosStatus;
  url: string;
  note: string;
  updatedAt: string;
}

/** HarmonyOS 渠道外部跳转配置 */
export interface HarmonyConfig {
  status: HarmonyStatus;
  url: string;
  note: string;
  updatedAt: string;
}

/** 研究与技术发布文章数据结构 */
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

/** 管理台顶部展示的底层存储连接状态摘要 */
export interface StorageInfo {
  driver: 'minio' | 'local';
  minioConfigured: boolean;
  minioConnected: boolean;
  endpoint?: string;
  bucket?: string;
  error?: string;
}

/** `GET /api/releases` 公开下载页响应结构 */
export interface PublicReleasesResponse {
  latest: Record<Platform, ReleaseItem | null>;
  releases: ReleaseItem[];
  ios: IosConfig;
  harmony: HarmonyConfig;
  downloadBaseUrl?: string;
  storageDriver: 'minio' | 'local';
}

/** `GET /api/admin/releases` 管理后台构建管理页响应结构 */
export interface AdminReleasesResponse {
  releases: ReleaseItem[];
  pendingWithdrawals?: string[];
  ios: IosConfig;
  harmony: HarmonyConfig;
  storage: StorageInfo;
}

/** 用户问题反馈单处理状态 */
export type ReportStatus = 'open' | 'resolved';

/** 问题反馈附带的单条客户端日志记录 */
export interface ReportLogEntry {
  ts: string;
  level: 'error' | 'warn' | 'info';
  source: string;
  message: string;
  detail?: string;
}

/** 问题反馈附带的客户端设备与接口环境快照 */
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

/** 问题反馈列表行摘要结构 */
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

/** 问题反馈完整详情结构（含设备快照、日志明细与客户端 IP） */
export interface IssueReportDetail extends IssueReportSummary {
  deviceInfo: ReportDeviceInfo;
  logs: ReportLogEntry[];
  clientIp?: string;
}
