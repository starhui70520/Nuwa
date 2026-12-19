/**
 * 模块职责：元数据完整性与故障封闭（Fail-Closed）测试套件，验证清单/报告读取失败、JSON 损坏、已初始化清单丢失、孤儿安装包防空库覆盖、MinIO 断连不回写本地磁盘、半流截断防误判及 HTTP 503 全局错误脱敏恢复。
 * 调用链与依赖：依赖 `fixtures.mjs`；由 `node --import tsx --test`（及 `PORTAL_TEST_DIST=1` 构建产物验证模式）执行。
 * 核心约束：任何底层读取错误、半流中断或 Schema 校验失败均严禁触发 updater 执行或用默认空清单覆盖既有数据；所有对外 HTTP 503 与控制台告警均不得包含敏感异常消息或密钥文本。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import { Readable } from 'node:stream';
import { fixture, fault, replace, manifestKey, reportsKey, detail, StorageService } from './fixtures.mjs';

for (const driver of ['local', 'minio']) {
  test(driver + ' P1 read errors cannot run an updater or replace an existing release/article', async (t) => {
    const { storage, minio, local, get } = await fixture(t, driver);
    await storage.init();
    await storage.mutateManifest((manifest) => {
      manifest.releases.push({ id: 'old' });
      manifest.articles = [{ id: 'saved' }];
      manifest.futureField = 'keep';
      return { result: 1 };
    });
    const before = await get(manifestKey);
    let fail = true;
    if (driver === 'local') {
      replace(t, fs, 'readFile', (read) => async (file, ...args) => {
        if (fail && file === local(manifestKey)) throw fault('EIO');
        return read(file, ...args);
      });
    } else {
      minio.before = (op, key) => { if (fail && op === 'read' && key === manifestKey) throw fault('AccessDenied'); };
    }
    let calls = 0;
    const update = (data) => { calls++; data.releases.push({ id: 'new' }); return { result: 'written' }; };
    await assert.rejects(storage.mutateManifest(update));
    assert.equal(calls, 0);
    fail = false;
    assert.deepEqual(await get(manifestKey), before);
    assert.equal(await storage.mutateManifest(update), 'written');
    const after = await storage.readManifest();
    assert.deepEqual(after.releases.map((item) => item.id), ['old', 'new']);
    assert.deepEqual(after.articles, [{ id: 'saved' }]);
    assert.equal(after.futureField, 'keep');
  });

  test(driver + ' malformed data and disappearance of an initialized manifest fail closed', async (t) => {
    const { storage, service, put, remove, get } = await fixture(t, driver);
    await storage.init();
    for (const corrupt of ['{broken', 'null', '[]', '{}', '{"releases":{}}', '{"releases":[],"articles":null}',
      '{"releases":[],"ios":false}', '{"releases":[null]}', '{"releases":[],"pendingPackages":[{}]}']) {
      await put(manifestKey, corrupt);
      await assert.rejects(storage.mutateManifest(() => ({ result: true })), /invalid-data/);
      assert.equal(String(await get(manifestKey)), corrupt);
    }
    await remove(manifestKey);
    await assert.rejects(storage.readManifest());
    await assert.rejects(service().init(), /invalid-data/);
    assert.equal(await get(manifestKey), undefined);
  });

  test(driver + ' startup preserves legacy fields and refuses to initialize over orphaned packages', async (t) => {
    const { storage, get, put, service } = await fixture(t, driver);
    await put('releases/android/old/package.apk', 'old');
    await assert.rejects(storage.init(), /invalid-data/);
    assert.equal(await get(manifestKey), undefined);
    const legacy = '{"releases":[{"id":"legacy"}],"deployment":"saved"}';
    await put(manifestKey, legacy);
    const cold = service();
    await cold.init();
    assert.equal(String(await get(manifestKey)), legacy);
    const parsed = await cold.readManifest();
    assert.equal(parsed.deployment, 'saved');
    assert.ok(parsed.articles.length > 0);
    assert.equal(parsed.ios.status, 'coming_soon');
  });

  test(driver + ' P2 corrupt report list or mismatched detail never overwrites the remaining data', async (t) => {
    const { storage, service, get, put } = await fixture(t, driver);
    await storage.init();
    await storage.writeReportDetail(detail('QA-1'));
    await storage.reconcileReportsIndex();
    const index = await get(reportsKey);
    await put('reports/QA-1.json', JSON.stringify(detail('QA-2')));
    await assert.rejects(storage.reconcileReportsIndex(), /invalid-data/);
    assert.deepEqual(await get(reportsKey), index);
    await put(reportsKey, '{"reports":[]}');
    await assert.rejects(service().init(), /invalid-data/);
    assert.equal(String(await get(reportsKey)), '{"reports":[]}');
  });

  test(driver + ' readers observe the previous manifest while a failed write leaves it intact', async (t) => {
    const { storage, get, minio, local } = await fixture(t, driver);
    await storage.init();
    const initial = await get(manifestKey);
    if (driver === 'local') {
      replace(t, fs, 'rename', (rename) => async (from, to) => {
        if (to === local(manifestKey)) throw fault('ENOSPC');
        return rename(from, to);
      });
    } else {
      minio.before = (op, key) => { if (op === 'write' && key === manifestKey) throw fault('NoSuchBucket'); };
    }
    await assert.rejects(storage.mutateManifest((manifest) => {
      manifest.releases.unshift({ id: 'discarded' });
      return { result: 1 };
    }));
    assert.deepEqual(await get(manifestKey), initial);
  });
}

/** 验证 MinIO 配置错误或连接拒绝时严格报错，绝不穿透降级写入本地数据目录，且状态摘要不含密钥明文 */
test('MinIO configuration and connection errors never write through to the local folder', async (t) => {
  const { dir, minio, storage } = await fixture(t, 'minio');
  minio.before = () => { throw fault('ECONNREFUSED'); };
  await assert.rejects(storage.init(), /unavailable/);
  assert.equal(storage.getInfo().driver, 'minio');
  assert.equal(storage.getInfo().minioConnected, false);
  assert.doesNotMatch(JSON.stringify(storage.getInfo()), /sample-secret|fake-secret/);
  await assert.rejects(storage.writeManifest({ releases: [] }), /unavailable/);
  delete process.env.MINIO_SECRET_KEY;
  await assert.rejects(new StorageService(() => minio).init(), /configuration/);
  process.env.STORAGE_DRIVER = 'typo';
  await assert.rejects(new StorageService(() => minio).init(), /configuration/);
  process.env.STORAGE_DRIVER = '';
  process.env.NODE_ENV = 'production';
  delete process.env.MINIO_ENDPOINT;
  delete process.env.MINIO_ACCESS_KEY;
  await assert.rejects(new StorageService(() => minio).init(), /configuration/);
  assert.deepEqual(await fs.readdir(dir), []);
  process.env.NODE_ENV = process.env.PORTAL_TEST_DIST === '1' ? 'production' : 'test';
});

/** 验证 MinIO Bucket 缺失或响应体流中途抛错时绝不被误判为对象不存在（NoSuchKey）而覆盖原清单 */
test('MinIO incomplete response bodies and missing buckets are never interpreted as an absent key', async (t) => {
  const { storage, service, minio, get } = await fixture(t, 'minio');
  minio.before = (op, key) => { if (op === 'read' && key === manifestKey) throw fault('NoSuchBucket'); };
  await assert.rejects(storage.init());
  assert.equal(await get(manifestKey), undefined);
  minio.before = () => {};
  const current = service();
  await current.init();
  const original = await get(manifestKey);
  replace(t, minio, 'getObject', (read) => async (bucket, key) => {
    if (key !== manifestKey) return read(bucket, key);
    return Readable.from((async function* () { yield '{"releases":'; throw fault('NoSuchKey'); })());
  });
  await assert.rejects(current.mutateManifest(() => ({ result: true })));
  assert.deepEqual(await get(manifestKey), original);
});

/** 验证存储读取故障时各公开与管理端 HTTP 路由统一返回脱敏 503，且在底层恢复后无需重启即可恢复正常服务 */
test('HTTP routes surface a safe 503 on failed storage reads and continue serving after recovery', async (t) => {
  const { storage, http, get } = await fixture(t);
  const api = await http();
  const before = await get(manifestKey);
  const logs = [];
  replace(t, console, 'warn', () => (...args) => logs.push(args.join(' ')));
  const restore = replace(t, storage, 'readManifest', () => async () => { throw fault('EIO'); });
  for (const [route, method, payload] of [
    ['/health'], ['/releases'], ['/articles'], ['/admin/releases'],
    ['/admin/articles', 'POST', { title: 'private draft' }], ['/admin/ios', 'PUT', { status: 'coming_soon' }]
  ]) {
    const response = await api(route, method, payload);
    assert.equal(response.status, 503);
    assert.doesNotMatch(JSON.stringify(response.body), /private|sample-secret|offline\.invalid/);
  }
  restore();
  assert.doesNotMatch(JSON.stringify(logs), /private|sample-secret/);
  assert.deepEqual(await get(manifestKey), before);
  assert.equal((await api('/health')).body.ok, true);
  assert.equal((await api('/releases')).status, 200);
});

if (process.env.PORTAL_TEST_DIST === '1') {
  test('built production app serves the bundled SPA, seeded articles and local health', async (t) => {
    const { http } = await fixture(t);
    const api = await http();
    const admin = await api('/../admin');
    assert.equal(admin.status, 200);
    assert.match(String(admin.body), /id="root"/);
    assert.ok((await api('/articles')).body.articles.length > 0);
    assert.equal((await api('/health')).body.storage.driver, 'local');
  });
}
