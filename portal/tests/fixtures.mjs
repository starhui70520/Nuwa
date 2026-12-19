/**
 * 模块职责：提供 Portal 服务端集成测试共享的隔离测试夹具（`fixture`）、内存级 MinIO S3 条件写模拟器（`MemoryMinio`）、故障注入替换工具（`replace`）及合成构建/问题单数据生成器。
 * 调用链与依赖：根据 `PORTAL_TEST_DIST=1` 动态导入编译产物 `dist/server/*` 或源码 `server/*.ts`；被 `access.test.mjs`、`concurrency.test.mjs`、`downloads.test.mjs`、`metadata.test.mjs`、`releases.test.mjs`、`reports.test.mjs`、`restart.test.mjs` 及子进程脚本复用。
 * 核心约束：
 *   1. 环境彻底隔离与自动清理：每个测试用例在独立 `mkdtemp` 临时目录与随机 Bucket 名下运行，测试结束后逆序关闭所有临时 HTTP Server 并递归删除临时目录；预设 `offline.invalid` 端点确保绝不意外连向真实外部 MinIO。
 *   2. 真实 S3 条件写语义仿真：`MemoryMinio.makeRequestAsyncOmit` 严格模拟 `If-None-Match: *` 与 `If-Match: "<sha256>"` ETag 断言，失配时抛出 `PreconditionFailed`；`fault()` 刻意内嵌 `private diagnostic / sample-secret` 诱饵文本，用于断言任何 503/日志绝不泄露底层错误消息。
 */
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { Readable } from 'node:stream';
import { once } from 'node:events';

const built = process.env.PORTAL_TEST_DIST === '1';
process.env.NODE_ENV = built ? 'production' : 'test';
process.env.ADMIN_PASSWORD = 'temporary-test-only';
process.env.CI_DEPLOY_TOKEN = crypto.randomUUID();
process.env.MINIO_PUBLIC_URL = '';
process.env.MINIO_PROXY_DOWNLOAD = 'false';
const { createPortalApp } = await import(built ? '../dist/server/index.js' : '../server/index.ts');
const { StorageService } = await import(built ? '../dist/server/storage.js' : '../server/storage.ts');
export { StorageService };

/** 构造携带指定 `code` 且内嵌敏感诊断诱饵文本的模拟底层 I/O 异常，用于验证全局错误脱敏边界 */
export const fault = (code = 'EIO') => Object.assign(new Error('private diagnostic / sample-secret'), { code });
export const manifestKey = 'metadata/releases.json';
export const reportsKey = 'metadata/reports-index.json';
/** 生成包含客户端 IP、设备信息与单条日志的标准化测试问题单详情对象 */
export function detail(code, status = 'open') {
  const createdAt = new Date(0).toISOString();
  return {
    code, createdAt, updatedAt: createdAt, status, issueType: 'test', description: 'synthetic',
    deviceInfo: { appVersion: '1' }, clientIp: '192.0.2.1', logs: [{ message: 'synthetic' }], logCount: 1
  };
}

const objectTag = (data) => '"' + crypto.createHash('sha256').update(data).digest('hex') + '"';

/** 内存级 MinIO 客户端替身：完整仿真 ETag 条件 PUT、流式 GET、文件上传、删除、前缀列举以及 `before`/`after` 故障钩子 */
export class MemoryMinio {
  objects = new Map();
  before = () => {};
  after = () => {};
  async bucketExists() { this.before('bucket'); return true; }
  async getBucketPolicy() { throw fault('NoSuchBucketPolicy'); }
  async getBucketRegionAsync() { return 'us-east-1'; }
  async makeRequestAsyncOmit({ method, objectName, headers }, data) {
    assert.equal(method, 'PUT');
    const old = this.objects.get(objectName);
    if ('if-none-match' in headers ? old !== undefined : !old || objectTag(old) !== headers['if-match']) {
      throw fault('PreconditionFailed');
    }
    await this.putObject('', objectName, data);
    return { headers: { etag: objectTag(data) } };
  }
  async getObject(_, key) {
    this.before('read', key);
    if (!this.objects.has(key)) throw fault('NoSuchKey');
    const bytes = this.objects.get(key);
    return Object.assign(Readable.from([bytes]), { headers: { etag: objectTag(bytes) } });
  }
  async putObject(_, key, data) {
    this.before('write', key);
    this.objects.set(key, Buffer.from(data));
    this.after('write', key);
    return { etag: objectTag(data) };
  }
  async fPutObject(_, key, file) {
    this.before('upload', key);
    this.objects.set(key, await fs.readFile(file));
    this.after('upload', key);
  }
  async removeObject(_, key) {
    this.before('remove', key);
    this.objects.delete(key);
    this.after('remove', key);
  }
  async *listObjectsV2(_, prefix) {
    this.before('list', prefix);
    for (const name of this.objects.keys()) {
      if (name.startsWith(prefix)) yield { name };
    }
  }
}

/** 初始化单测隔离环境：绑定指定存储驱动（`local` 或 `minio`），暴露底层字节直读写、回环 Express HTTP 客户端与合成 APK 样本工厂 */
export async function fixture(t, driver = 'local') {
  const parent = path.resolve(process.env.PORTAL_TEST_TEMP || os.tmpdir());
  await fs.mkdir(parent, { recursive: true });
  const dir = await fs.mkdtemp(path.join(parent, 'nuwa-portal-test-'));
  const cleanup = [];
  t.after(async () => {
    for (const fn of cleanup.reverse()) await fn();
    assert.equal(path.dirname(dir), parent);
    assert.ok(path.basename(dir).startsWith('nuwa-portal-test-'));
    await fs.rm(dir, { recursive: true, force: true });
  });
  Object.assign(process.env, {
    STORAGE_DRIVER: driver, PORTAL_DATA_DIR: dir, MINIO_ENDPOINT: 'offline.invalid',
    MINIO_PUBLIC_URL: '', MINIO_PROXY_DOWNLOAD: 'false', MINIO_USE_SSL: 'false', MINIO_PRESIGN_EXPIRY: '3600',
    MINIO_ACCESS_KEY: 'fake-access', MINIO_SECRET_KEY: 'fake-secret',
    MINIO_BUCKET: 'test-' + crypto.randomUUID(), MINIO_PORT: '9000'
  });
  const minio = new MemoryMinio();
  const service = () => new StorageService(() => minio);
  const storage = service();
  const local = (key) => path.join(dir, key.startsWith('releases/') || key.startsWith('media/') ? 'files' : '',
    key.replace(/^metadata\//, ''));
  const get = async (key) => {
    if (driver === 'minio') return minio.objects.get(key);
    try { return await fs.readFile(local(key)); }
    catch (error) { if (error.code === 'ENOENT') return undefined; throw error; }
  };
  const put = async (key, bytes) => {
    if (driver === 'minio') minio.objects.set(key, Buffer.from(bytes));
    else {
      await fs.mkdir(path.dirname(local(key)), { recursive: true });
      await fs.writeFile(local(key), bytes);
    }
  };
  const remove = async (key) => {
    if (driver === 'minio') minio.objects.delete(key);
    else await fs.unlink(local(key));
  };
  const http = async (active = storage) => {
    const app = await createPortalApp(active, path.join(dir, 'uploads'));
    const server = app.listen(0, '127.0.0.1');
    await once(server, 'listening');
    cleanup.push(async () => {
      server.closeAllConnections();
      await new Promise((resolve) => server.close(resolve));
    });
    const base = 'http://127.0.0.1:' + server.address().port;
    let adminAuthorization = '';
    const signedAdminAuthorization = async () => {
      if (adminAuthorization) return adminAuthorization;
      const password = process.env.ADMIN_PASSWORD ?? '';
      if (!password) return '';
      const response = await fetch(base + '/api/admin/login', {
        method: 'POST', headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ password }), signal: AbortSignal.timeout(5000)
      });
      if (!response.ok) return '';
      adminAuthorization = 'Bearer ' + (await response.json()).token;
      return adminAuthorization;
    };
    const api = async (pathname, method = 'GET', payload, overrides = {}) => {
      const form = payload instanceof FormData;
      const releaseApi = pathname === '/admin/releases' || pathname.startsWith('/admin/releases/');
      const explicitAuth = overrides.authorization;
      const otherOverrides = { ...overrides };
      delete otherOverrides.authorization;
      const authorization = explicitAuth !== undefined ? explicitAuth
        : pathname.startsWith('/admin/') && !releaseApi && pathname !== '/admin/login'
          ? await signedAdminAuthorization()
          : 'Bearer ' + process.env.CI_DEPLOY_TOKEN;
      const headers = { authorization, ...otherOverrides };
      if (!form && payload) headers['content-type'] = 'application/json';
      const response = await fetch(base + '/api' + pathname, {
        method, headers, body: form ? payload : JSON.stringify(payload), redirect: 'manual',
        signal: AbortSignal.timeout(5000)
      });
      const bytes = Buffer.from(await response.arrayBuffer());
      const body = bytes.length && response.headers.get('content-type')?.includes('application/json') ? JSON.parse(bytes) : bytes;
      return { status: response.status, body, headers: response.headers };
    };
    api.base = base;
    return api;
  };
  const sample = async (name = 'example', bytes = 'synthetic package') => {
    const id = crypto.randomUUID();
    const file = path.join(dir, id + '.apk');
    await fs.writeFile(file, bytes);
    const sha256 = crypto.createHash('sha256').update(bytes).digest('hex');
    return {
      file, bytes: Buffer.from(bytes),
      release: {
        id, sha256, fileSize: Buffer.byteLength(bytes), platform: 'android', version: name,
        versionCode: 1, fileName: 'test.apk', objectKey: 'releases/android/' + name + '/' + id + '-test.apk',
        published: true, isLatest: true, downloads: 0, changelog: '', createdAt: new Date().toISOString()
      }
    };
  };
  return { dir, local, get, put, remove, service, storage, minio, http, sample };
}

/** 临时桩替换对象方法并在测试结束（`t.after`）时自动恢复原始实现，同时返回可提前手动调用的恢复闭包 */
export function replace(t, object, name, handler) {
  const original = object[name];
  const restore = () => { object[name] = original; };
  object[name] = handler(original.bind(object));
  t.after(restore);
  return restore;
}
