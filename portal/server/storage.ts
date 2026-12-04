import crypto from 'node:crypto';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import * as Minio from 'minio';
import type {
  ArticleItem,
  IssueReportDetail,
  IssueReportSummary,
  PortalManifest,
  StorageInfo
} from './types.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const DATA_DIR = process.env.PORTAL_DATA_DIR
  ? path.resolve(process.env.PORTAL_DATA_DIR)
  : path.resolve(__dirname, '../data');
const LOCAL_FILES_DIR = path.join(DATA_DIR, 'files');
const LOCAL_MANIFEST_PATH = path.join(DATA_DIR, 'releases.json');
const LOCAL_REPORTS_INDEX_PATH = path.join(DATA_DIR, 'reports-index.json');
const LOCAL_REPORTS_DIR = path.join(DATA_DIR, 'reports');
const MINIO_MANIFEST_KEY = 'metadata/releases.json';
const MINIO_REPORTS_INDEX_KEY = 'metadata/reports-index.json';
const MAX_REPORT_INDEX_SIZE = 1000;

class AsyncMutex {
  private tail: Promise<void> = Promise.resolve();

  async run<T>(task: () => Promise<T>): Promise<T> {
    const previous = this.tail;
    let release!: () => void;
    this.tail = new Promise<void>((resolve) => {
      release = resolve;
    });
    await previous;
    try {
      return await task();
    } finally {
      release();
    }
  }
}

function loadSeedArticles(): ArticleItem[] {
  try {
    const seedPath = path.join(__dirname, 'seedArticles.json');
    const raw = fs.readFileSync(seedPath, 'utf-8');
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? (parsed as ArticleItem[]) : [];
  } catch {
    return [];
  }
}

const DEFAULT_ARTICLES: ArticleItem[] = loadSeedArticles();

const DEFAULT_MANIFEST: PortalManifest = {
  releases: [],
  ios: {
    status: 'coming_soon',
    url: '',
    note: 'iOS 版正在适配中，即将上架 App Store。',
    updatedAt: new Date().toISOString()
  },
  harmony: {
    status: 'coming_soon',
    url: '',
    note: '鸿蒙版正在上架审核中，即将登陆华为应用市场。',
    updatedAt: new Date().toISOString()
  },
  articles: DEFAULT_ARTICLES
};

export class StorageService {
  private client: Minio.Client | null = null;
  private driver: 'minio' | 'local' = 'local';
  private minioConfigured = false;
  private minioConnected = false;
  private initError: string | undefined;
  private bucket = process.env.MINIO_BUCKET || 'nuwa-releases';
  private endpoint = process.env.MINIO_ENDPOINT || '';
  private port = Number(process.env.MINIO_PORT || 9000);
  private useSSL = process.env.MINIO_USE_SSL === 'true';
  private publicUrl = (process.env.MINIO_PUBLIC_URL || '').replace(/\/+$/, '');
  private presignExpiry = Number(process.env.MINIO_PRESIGN_EXPIRY || 3600);
  private readonly manifestMutex = new AsyncMutex();
  private readonly reportsMutex = new AsyncMutex();

  private async writeLocalFileAtomic(targetPath: string, payload: string): Promise<void> {
    await fsp.mkdir(path.dirname(targetPath), { recursive: true });
    const tmpPath = `${targetPath}.${process.pid}.${crypto.randomBytes(6).toString('hex')}.tmp`;
    await fsp.writeFile(tmpPath, payload, 'utf-8');
    let lastError: unknown;
    for (let attempt = 0; attempt < 4; attempt += 1) {
      try {
        await fsp.rename(tmpPath, targetPath);
        return;
      } catch (err) {
        lastError = err;
        const code = (err as NodeJS.ErrnoException)?.code;
        if (code !== 'EPERM' && code !== 'EBUSY' && code !== 'EACCES') {
          break;
        }
        await new Promise((resolve) => setTimeout(resolve, 15 * (attempt + 1)));
      }
    }
    await fsp.unlink(tmpPath).catch(() => {});
    throw lastError;
  }

  withManifestLock<T>(task: () => Promise<T>): Promise<T> {
    return this.manifestMutex.run(task);
  }

  withReportsLock<T>(task: () => Promise<T>): Promise<T> {
    return this.reportsMutex.run(task);
  }

  async mutateManifest<T>(
    updater: (manifest: PortalManifest) => Promise<{ result: T; changed?: boolean }> | { result: T; changed?: boolean }
  ): Promise<T> {
    return this.manifestMutex.run(async () => {
      const manifest = await this.readManifest();
      const { result, changed } = await updater(manifest);
      if (changed !== false) {
        await this.writeManifest(manifest);
      }
      return result;
    });
  }

  async init(): Promise<void> {
    await fsp.mkdir(LOCAL_FILES_DIR, { recursive: true });

    const requestedDriver = (process.env.STORAGE_DRIVER || 'minio').toLowerCase();
    const accessKey = process.env.MINIO_ACCESS_KEY || '';
    const secretKey = process.env.MINIO_SECRET_KEY || '';

    if (requestedDriver === 'minio' && this.endpoint && accessKey && secretKey) {
      this.minioConfigured = true;
      try {
        const client = new Minio.Client({
          endPoint: this.endpoint,
          port: this.port,
          useSSL: this.useSSL,
          accessKey,
          secretKey
        });

        const exists = await client.bucketExists(this.bucket);
        if (!exists) {
          await client.makeBucket(this.bucket, 'us-east-1');
        }

        this.client = client;
        this.driver = 'minio';
        this.minioConnected = true;
        this.initError = undefined;
        console.log(`[storage] MinIO connected (${this.endpoint}:${this.port}, bucket=${this.bucket})`);
        await this.reconcileReportsIndex().catch((err) => {
          console.warn('[storage] reports index reconciliation skipped:', err);
        });
        return;
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        this.initError = message;
        this.minioConnected = false;
        this.driver = 'local';
        console.warn(`[storage] MinIO unavailable (${message}), falling back to local storage at ${DATA_DIR}`);
        await this.reconcileReportsIndex().catch(() => {});
        return;
      }
    }

    this.driver = 'local';
    console.log(`[storage] Using local storage at ${DATA_DIR}`);
    await this.reconcileReportsIndex().catch(() => {});
  }

  getInfo(): StorageInfo {
    return {
      driver: this.driver,
      minioConfigured: this.minioConfigured,
      minioConnected: this.minioConnected,
      endpoint: this.endpoint ? `${this.useSSL ? 'https' : 'http'}://${this.endpoint}:${this.port}` : undefined,
      bucket: this.minioConfigured ? this.bucket : undefined,
      error: this.initError
    };
  }

  async readManifest(): Promise<PortalManifest> {
    if (this.driver === 'minio' && this.client) {
      try {
        const stream = await this.client.getObject(this.bucket, MINIO_MANIFEST_KEY);
        const chunks: Buffer[] = [];
        for await (const chunk of stream) {
          chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
        }
        const parsed = JSON.parse(Buffer.concat(chunks).toString('utf-8')) as Partial<PortalManifest>;
        return {
          releases: Array.isArray(parsed.releases) ? parsed.releases : [],
          ios: parsed.ios ?? DEFAULT_MANIFEST.ios,
          harmony: parsed.harmony ?? DEFAULT_MANIFEST.harmony,
          articles: Array.isArray(parsed.articles) ? parsed.articles : structuredClone(DEFAULT_ARTICLES)
        };
      } catch {
        return structuredClone(DEFAULT_MANIFEST);
      }
    }

    try {
      const raw = await fsp.readFile(LOCAL_MANIFEST_PATH, 'utf-8');
      const parsed = JSON.parse(raw) as Partial<PortalManifest>;
      return {
        releases: Array.isArray(parsed.releases) ? parsed.releases : [],
        ios: parsed.ios ?? DEFAULT_MANIFEST.ios,
        harmony: parsed.harmony ?? DEFAULT_MANIFEST.harmony,
        articles: Array.isArray(parsed.articles) ? parsed.articles : structuredClone(DEFAULT_ARTICLES)
      };
    } catch {
      return structuredClone(DEFAULT_MANIFEST);
    }
  }

  async writeManifest(manifest: PortalManifest): Promise<void> {
    const payload = JSON.stringify(manifest, null, 2);
    if (this.driver === 'minio' && this.client) {
      const buf = Buffer.from(payload, 'utf-8');
      await this.client.putObject(this.bucket, MINIO_MANIFEST_KEY, buf, buf.length, {
        'Content-Type': 'application/json; charset=utf-8'
      });
      return;
    }

    await this.writeLocalFileAtomic(LOCAL_MANIFEST_PATH, payload);
  }

  async uploadPackage(objectKey: string, localTempPath: string, contentType: string): Promise<void> {
    if (this.driver === 'minio' && this.client) {
      await this.client.fPutObject(this.bucket, objectKey, localTempPath, {
        'Content-Type': contentType
      });
      return;
    }

    const destPath = this.resolveLocalFilePath(objectKey);
    await fsp.mkdir(path.dirname(destPath), { recursive: true });
    await fsp.copyFile(localTempPath, destPath);
  }

  async deletePackage(objectKey: string): Promise<void> {
    if (this.driver === 'minio' && this.client) {
      await this.client.removeObject(this.bucket, objectKey);
      return;
    }

    const destPath = this.resolveLocalFilePath(objectKey);
    if (fs.existsSync(destPath)) {
      await fsp.unlink(destPath);
    }
  }

  shouldProxyDownload(): boolean {
    if (this.driver !== 'minio' || !this.client) return false;
    if (this.publicUrl) return false;
    if (process.env.MINIO_PROXY_DOWNLOAD === 'true') return true;
    return this.endpoint === '127.0.0.1' || this.endpoint === 'localhost' || this.endpoint === 'minio';
  }

  async getPackageStream(objectKey: string): Promise<NodeJS.ReadableStream> {
    if (!this.client) {
      throw new Error('MinIO client not initialized');
    }
    return await this.client.getObject(this.bucket, objectKey);
  }

  async getDownloadUrl(objectKey: string, fileName: string): Promise<string> {
    if (this.driver === 'minio' && this.client) {
      if (this.publicUrl) {
        return `${this.publicUrl}/${this.bucket}/${objectKey}`;
      }
      return await this.client.presignedGetObject(this.bucket, objectKey, this.presignExpiry, {
        'response-content-disposition': `attachment; filename="${encodeURIComponent(fileName)}"`
      });
    }

    return `/api/local-files/${encodeURIComponent(objectKey)}?filename=${encodeURIComponent(fileName)}`;
  }

  async getMediaStream(objectKey: string): Promise<{ stream: NodeJS.ReadableStream; contentType?: string } | null> {
    if (this.driver === 'minio' && this.client) {
      try {
        const stat = await this.client.statObject(this.bucket, objectKey);
        const stream = await this.client.getObject(this.bucket, objectKey);
        return {
          stream,
          contentType: stat.metaData?.['content-type'] || 'application/octet-stream'
        };
      } catch {
        return null;
      }
    }

    const destPath = this.resolveLocalFilePath(objectKey);
    if (!fs.existsSync(destPath)) return null;
    return { stream: fs.createReadStream(destPath) };
  }

  resolveLocalFilePath(objectKey: string): string {
    const normalized = path.normalize(objectKey).replace(/^(\.\.(\/|\\|$))+/, '');
    const full = path.resolve(LOCAL_FILES_DIR, normalized);
    if (!full.startsWith(LOCAL_FILES_DIR)) {
      throw new Error('Invalid object key');
    }
    return full;
  }

  private getReportObjectKey(code: string): string {
    const safe = code.replace(/[^A-Z0-9-]/gi, '').toUpperCase();
    return `reports/${safe}.json`;
  }

  private resolveLocalReportPath(code: string): string {
    const safe = code.replace(/[^A-Z0-9-]/gi, '').toUpperCase();
    const full = path.resolve(LOCAL_REPORTS_DIR, `${safe}.json`);
    if (!full.startsWith(LOCAL_REPORTS_DIR)) {
      throw new Error('Invalid report code');
    }
    return full;
  }

  async readReportsIndex(): Promise<IssueReportSummary[]> {
    if (this.driver === 'minio' && this.client) {
      try {
        const stream = await this.client.getObject(this.bucket, MINIO_REPORTS_INDEX_KEY);
        const chunks: Buffer[] = [];
        for await (const chunk of stream) {
          chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
        }
        const parsed = JSON.parse(Buffer.concat(chunks).toString('utf-8'));
        return Array.isArray(parsed) ? (parsed as IssueReportSummary[]) : [];
      } catch {
        return [];
      }
    }

    try {
      const raw = await fsp.readFile(LOCAL_REPORTS_INDEX_PATH, 'utf-8');
      const parsed = JSON.parse(raw);
      return Array.isArray(parsed) ? (parsed as IssueReportSummary[]) : [];
    } catch {
      return [];
    }
  }

  async writeReportsIndex(items: IssueReportSummary[]): Promise<void> {
    const payload = JSON.stringify(items, null, 2);
    if (this.driver === 'minio' && this.client) {
      const buf = Buffer.from(payload, 'utf-8');
      await this.client.putObject(this.bucket, MINIO_REPORTS_INDEX_KEY, buf, buf.length, {
        'Content-Type': 'application/json; charset=utf-8'
      });
      return;
    }

    await this.writeLocalFileAtomic(LOCAL_REPORTS_INDEX_PATH, payload);
  }

  async writeReportDetail(report: IssueReportDetail): Promise<void> {
    const payload = JSON.stringify(report, null, 2);
    if (this.driver === 'minio' && this.client) {
      const buf = Buffer.from(payload, 'utf-8');
      await this.client.putObject(this.bucket, this.getReportObjectKey(report.code), buf, buf.length, {
        'Content-Type': 'application/json; charset=utf-8'
      });
      return;
    }

    await this.writeLocalFileAtomic(this.resolveLocalReportPath(report.code), payload);
  }

  async readReportDetail(code: string): Promise<IssueReportDetail | null> {
    if (this.driver === 'minio' && this.client) {
      try {
        const stream = await this.client.getObject(this.bucket, this.getReportObjectKey(code));
        const chunks: Buffer[] = [];
        for await (const chunk of stream) {
          chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
        }
        return JSON.parse(Buffer.concat(chunks).toString('utf-8')) as IssueReportDetail;
      } catch {
        return null;
      }
    }

    try {
      const raw = await fsp.readFile(this.resolveLocalReportPath(code), 'utf-8');
      return JSON.parse(raw) as IssueReportDetail;
    } catch {
      return null;
    }
  }

  async deleteReportDetail(code: string): Promise<void> {
    if (this.driver === 'minio' && this.client) {
      await this.client.removeObject(this.bucket, this.getReportObjectKey(code)).catch(() => {});
      return;
    }

    const filePath = this.resolveLocalReportPath(code);
    if (fs.existsSync(filePath)) {
      await fsp.unlink(filePath).catch(() => {});
    }
  }

  private async listReportCodes(): Promise<string[]> {
    const codes: string[] = [];
    if (this.driver === 'minio' && this.client) {
      const stream = this.client.listObjectsV2(this.bucket, 'reports/', true);
      for await (const obj of stream) {
        const name = typeof obj?.name === 'string' ? obj.name : '';
        const match = /^reports\/([A-Z0-9-]+)\.json$/i.exec(name);
        if (match) {
          codes.push(match[1].toUpperCase());
        }
      }
      return codes;
    }

    if (!fs.existsSync(LOCAL_REPORTS_DIR)) {
      return [];
    }
    const entries = await fsp.readdir(LOCAL_REPORTS_DIR);
    for (const name of entries) {
      const match = /^([A-Z0-9-]+)\.json$/i.exec(name);
      if (match) {
        codes.push(match[1].toUpperCase());
      }
    }
    return codes;
  }

  /** 启动时自动校验并修复 reports-index.json，补回历史上因并发覆盖漏列的详情记录 */
  async reconcileReportsIndex(): Promise<number> {
    return this.reportsMutex.run(async () => {
      const index = await this.readReportsIndex();
      const existing = new Set(index.map((item) => item.code.toUpperCase()));
      const allCodes = await this.listReportCodes();
      const missingCodes = allCodes.filter((code) => !existing.has(code));
      if (missingCodes.length === 0) {
        return 0;
      }

      const recovered: IssueReportSummary[] = [];
      for (const code of missingCodes) {
        const detail = await this.readReportDetail(code);
        if (!detail || !detail.code) continue;
        recovered.push({
          code: detail.code,
          issueType: detail.issueType,
          description: detail.description,
          contact: detail.contact,
          status: detail.status === 'resolved' ? 'resolved' : 'open',
          adminNote: detail.adminNote,
          appVersion: detail.appVersion ?? detail.deviceInfo?.appVersion,
          platform: detail.platform ?? detail.deviceInfo?.platform,
          logCount: typeof detail.logCount === 'number' ? detail.logCount : Array.isArray(detail.logs) ? detail.logs.length : 0,
          createdAt: detail.createdAt,
          updatedAt: detail.updatedAt || detail.createdAt
        });
      }
      if (recovered.length === 0) {
        return 0;
      }

      const merged = [...index, ...recovered].sort(
        (a, b) => new Date(b.createdAt).getTime() - new Date(a.createdAt).getTime()
      );
      if (merged.length > MAX_REPORT_INDEX_SIZE) {
        merged.length = MAX_REPORT_INDEX_SIZE;
      }
      await this.writeReportsIndex(merged);
      console.log(`[storage] reconciled ${recovered.length} missing report(s) into reports index`);
      return recovered.length;
    });
  }
}
