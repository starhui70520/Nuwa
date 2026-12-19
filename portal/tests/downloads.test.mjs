/**
 * 模块职责：存储桶私有策略准入校验、条件写能力探活、公网单对象预签名下载、HEAD 无副作用探测、内网代理流式分发及客户端中途断连上游流即时销毁的集成测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs` 与 `minioLoopback.mjs`；由 `node --import tsx --test` 执行。
 * 核心约束：确保任何匿名公开 Bucket Policy 或忽略条件头的不兼容 S3 网关在写入私有数据前即被拒绝；确保未发布草稿与内部 `reports/` / `metadata/` 对象永不可被签名或通过下载路由访问。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { once } from 'node:events';
import { PassThrough } from 'node:stream';
import { StorageService, detail, fault, fixture, replace } from './fixtures.mjs';
import { minioLoopback } from './minioLoopback.mjs';

const publish = (storage, item) => storage.publishRelease(item.release, item.file, 'application/octet-stream');
const route = (item) => '/releases/' + encodeURIComponent(item.release.id) + '/download';

/** 在当前测试用例内临时设置环境变量并在退出时自动还原 */
function setEnv(t, key, value) {
  const old = process.env[key];
  t.after(() => {
    if (old === undefined) delete process.env[key];
    else process.env[key] = old;
  });
  process.env[key] = value;
}

/** 验证存在匿名允许、通配符主体或不可读 Bucket Policy 时直接阻断存储初始化，不写入任何业务对象 */
test('private data is not initialized under an anonymous, ambiguous or unreadable bucket policy', async (t) => {
  const { service, minio } = await fixture(t, 'minio');
  for (const Principal of ['*', { AWS: ['*'] }, undefined]) {
    minio.getBucketPolicy = async () => JSON.stringify({ Statement: [{ Effect: 'Allow', Principal }] });
    await assert.rejects(service().init(), /configuration/);
    assert.equal(minio.objects.size, 0);
  }
  minio.getBucketPolicy = async () => { throw fault('AccessDenied'); };
  await assert.rejects(service().init(), /unavailable/);
  assert.equal(minio.objects.size, 0);
  minio.getBucketPolicy = async () => JSON.stringify({ Statement: [{ Effect: 'Deny', Principal: '*' }] });
  await service().init();
});

/** 验证静默忽略 If-None-Match 或 If-Match 条件头的对象存储后端在启动自检阶段即被拒绝 */
test('a backend silently ignoring create or replace conditions is rejected before any private data', async (t) => {
  const { minio, service } = await fixture(t, 'minio');
  for (const ignored of ['if-none-match', 'if-match']) {
    minio.objects.clear();
    const restore = replace(t, minio, 'makeRequestAsyncOmit', (put) => async (request, body) => {
      if (request.headers[ignored]) return { headers: { etag: '"fixture"' } };
      return put(request, body);
    });
    await assert.rejects(service().init(), /configuration/);
    assert.ok([...minio.objects.keys()].every((key) => key === 'metadata/write-conditions.json'));
    restore();
  }
});

/** 验证配置公网 MINIO_PUBLIC_URL 时仅对已发布安装包签发单对象限时预签名 GET，拒绝草稿与私有元数据签名 */
test('configured public host signs an individual published object only, with no public bucket or draft links', async (t) => {
  const { http: serve, sample } = await fixture(t, 'minio');
  const local = await minioLoopback(t);
  setEnv(t, 'MINIO_PUBLIC_URL', 'https://downloads.example.test');
  setEnv(t, 'MINIO_PRESIGN_EXPIRY', '240');
  const storage = new StorageService();
  const api = await serve(storage);
  const item = await sample();
  const draft = await sample('draft');
  draft.release.published = false;
  await publish(storage, item);
  await publish(storage, draft);
  await storage.withReportsLock(() => storage.saveReport(detail('NW-PRIVATE'), []));
  assert.ok(local.objects.has('reports/NW-PRIVATE.json'));
  assert.equal((await api(route(draft) + '?mode=json')).status, 404);
  assert.equal((await api(route(draft), 'HEAD')).status, 404);
  const response = await api(route(item) + '?mode=json');
  assert.equal(response.status, 200);
  const signed = new URL(response.body.url);
  assert.equal(signed.origin, 'https://downloads.example.test');
  assert.equal(signed.pathname, '/' + process.env.MINIO_BUCKET + '/' + item.release.objectKey);
  assert.ok(signed.searchParams.has('X-Amz-Signature'));
  assert.equal(signed.searchParams.get('X-Amz-Expires'), '240');
  assert.match(response.headers.get('cache-control'), /no-store/);
  for (const key of ['reports/NW-PRIVATE.json', 'metadata/reports-index.json', 'metadata/releases.json', 'media/cover.png']) {
    await assert.rejects(storage.getDownloadUrl(key, 'file'), /invalid-data/);
    await assert.rejects(storage.getPackageStream(key), /invalid-data/);
  }
  const visible = (await api('/releases')).body;
  assert.equal(visible.releases.length, 1);
  assert.equal(visible.releases[0].id, item.release.id);
  assert.ok(!JSON.stringify(visible).includes('NW-PRIVATE'));
});

/** 验证显式配置的 MINIO_PUBLIC_URL 必须为无子路径的公网 HTTPS 源站（拒绝 HTTP、带路径或内网主机名） */
test('an explicitly configured public host must be a public HTTPS origin', async (t) => {
  const { service } = await fixture(t, 'minio');
  setEnv(t, 'MINIO_PUBLIC_URL', '');
  for (const value of ['http://downloads.example.test', 'https://downloads.example.test/path', 'https://minio:9000']) {
    process.env.MINIO_PUBLIC_URL = value;
    await assert.rejects(service().init(), /configuration/);
  }
});

for (const driver of ['local', 'minio']) {
  test(driver + ' HEAD checks metadata only and unpublished versions never start a stream', async (t) => {
    const { http: serve, storage, sample } = await fixture(t, driver);
    const api = await serve();
    const item = await sample();
    await publish(storage, item);
    const draft = await sample('draft');
    draft.release.published = false;
    await publish(storage, draft);
    let attempts = 0;
    for (const name of ['getPackageStream', 'getDownloadUrl', 'writeManifest']) {
      replace(t, storage, name, () => async () => { attempts++; throw fault(); });
    }
    const head = await api(route(item), 'HEAD');
    assert.equal(head.status, 200);
    assert.equal(head.body.length, 0);
    assert.equal(Number(head.headers.get('content-length')), item.bytes.length);
    assert.equal((await api(route(item) + '?mode=json', 'HEAD')).status, 200);
    assert.equal((await api(route(draft), 'HEAD')).status, 404);
    assert.equal((await api(route(draft))).status, 404);
    assert.equal(attempts, 0);
    assert.equal((await storage.readManifest()).releases.every((r) => r.downloads === 0), true);
  });
}

/** 验证内网 MinIO 代理模式下 ?mode=json 返回可用同源下载路径且仅真实 GET 交付才累加下载计数 */
test('internal or proxy mode JSON returns a usable portal path and only the actual GET is counted', async (t) => {
  const { service, http: serve, sample } = await fixture(t, 'minio');
  setEnv(t, 'MINIO_ENDPOINT', 'minio');
  setEnv(t, 'DOWNLOAD_BASE_URL', 'http://minio:9000');
  const storage = service();
  const api = await serve(storage);
  const item = await sample();
  await publish(storage, item);
  const response = await api(route(item) + '?mode=json');
  assert.equal(response.status, 200);
  assert.equal(response.body.url, '/api' + route(item));
  assert.equal((await storage.readManifest()).releases[0].downloads, 0);
  const delivery = await api(route(item));
  assert.equal(delivery.status, 200);
  assert.deepEqual(delivery.body, item.bytes);
  assert.equal((await storage.readManifest()).releases[0].downloads, 1);
  replace(t, storage, 'getPackageStream', () => async () => { throw fault(); });
  assert.equal((await api(route(item))).status, 503);
  assert.equal((await storage.readManifest()).releases[0].downloads, 1);
});

for (const phase of ['opening', 'streaming']) {
  test('proxy tears down upstream when a loopback client closes while ' + phase, { timeout: 5000 }, async (t) => {
    const { http: serve, storage, sample } = await fixture(t, 'minio');
    const api = await serve();
    const item = await sample();
    await publish(storage, item);
    const source = new PassThrough();
    const closed = once(source, 'close').catch(() => null);
    const start = Promise.withResolvers();
    const resume = Promise.withResolvers();
    replace(t, storage, 'shouldProxyDownload', () => () => true);
    replace(t, storage, 'getPackageStream', () => async () => {
      start.resolve();
      if (phase === 'opening') await resume.promise;
      source.write('part');
      return source;
    });
    const request = http.get(api.base + '/api' + route(item));
    request.on('error', () => {});
    await start.promise;
    if (phase === 'streaming') {
      const [response] = await once(request, 'response');
      await once(response, 'data');
      response.destroy();
    } else {
      request.destroy();
      await once(request, 'close').catch(() => {});
    }
    resume.resolve();
    await closed;
    assert.ok(source.destroyed);
  });
}
