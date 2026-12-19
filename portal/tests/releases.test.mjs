/**
 * 模块职责：客户端安装包两阶段原子发布、提交后超时防误删、撤回引用计数保护、哈希篡改拦截、非 `releases/` 路径防越权清理及双服务实例并发发布一致性测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`；在 `local` 与 `minio` 双驱动模式下验证 `ReleaseStorage` 与 `releases.ts` / `downloads.ts` / `index.ts` 的端到端协作。
 * 核心约束：
 *   1. 严格两阶段顺序：预登记票据未落盘前绝不上传字节；最终清单未提交前绝不切换 `isLatest`。
 *   2. 物理删除安全护栏：文件 SHA-256 与票据不符、仍被未发布版本共享引用或路径越出 `releases/(android|harmony)/`（如指向 `media/`）时一律拒绝自动物理删除。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import { fixture, fault, manifestKey, replace } from './fixtures.mjs';

const publish = (storage, item) => storage.publishRelease(item.release, item.file, 'application/octet-stream');
/** 构造标准的 Android 安装包 Multipart 上传表单数据 */
const blobForm = (value) => {
  const form = new FormData();
  form.append('platform', 'android');
  form.append('version', '0.1.2');
  form.append('isLatest', 'true');
  form.append('file', new Blob([value]), 'nuwa.apk');
  return form;
};

for (const driver of ['local', 'minio']) {
  test(driver + ' P3 no upload before durable staging, no latest switch until commit', async (t) => {
    const { storage, sample, get } = await fixture(t, driver);
    await storage.init();
    const old = await sample('old');
    await publish(storage, old);
    const candidate = await sample('new');
    const { objectKey } = candidate.release;
    let uploads = 0;
    replace(t, storage, 'uploadPackage', (write) => async (...args) => {
      uploads++;
      const visible = await storage.readManifest();
      assert.equal(visible.releases.length, 1);
      assert.equal(visible.releases[0].id, old.release.id);
      assert.equal(visible.releases[0].isLatest, true);
      assert.equal(visible.pendingPackages[0].objectKey, objectKey);
      return write(...args);
    });
    const before = await get(manifestKey);
    const restore = replace(t, storage, 'writeManifest', () => async () => { throw fault(); });
    await assert.rejects(publish(storage, candidate));
    assert.equal(uploads, 0);
    assert.deepEqual(await get(manifestKey), before);
    restore();
    const failCommit = replace(t, storage, 'writeManifest', (write) => async (manifest) => {
      if (manifest.releases.some((item) => item.id === candidate.release.id)) throw fault();
      return write(manifest);
    });
    await assert.rejects(publish(storage, candidate));
    assert.equal(uploads, 1);
    assert.equal(await get(objectKey), undefined);
    assert.deepEqual(await get(old.release.objectKey), old.bytes);
    assert.deepEqual((await storage.readManifest()).releases, [old.release]);
    failCommit();
    await publish(storage, candidate);
    const current = await storage.readManifest();
    assert.equal(current.pendingPackages, undefined);
    assert.deepEqual(current.releases.map((item) => item.isLatest), [true, false]);
  });

  test(driver + ' P3 after-commit timeout never deletes the newly referenced installer', async (t) => {
    const { storage, sample, get, service } = await fixture(t, driver);
    await storage.init();
    const item = await sample();
    replace(t, storage, 'writeManifest', (write) => async (manifest) => {
      await write(manifest);
      if (manifest.releases.length) throw fault('ETIMEDOUT');
    });
    const confirmed = await publish(storage, item);
    assert.equal(confirmed.id, item.release.id);
    const cold = service();
    await cold.init();
    assert.deepEqual(await get(item.release.objectKey), item.bytes);
    assert.deepEqual((await cold.readManifest()).releases, [item.release]);
  });

  test(driver + ' P3 interrupted upload with unavailable readback leaves a retriable cleanup ticket', async (t) => {
    const { storage, get, service, sample } = await fixture(t, driver);
    await storage.init();
    const item = await sample();
    let offline = false;
    replace(t, storage, 'readManifest', (read) => async () => {
      if (offline) throw fault('ETIMEDOUT');
      return read();
    });
    replace(t, storage, 'uploadPackage', (write) => async (...args) => {
      await write(...args);
      offline = true;
      throw fault('EIO');
    });
    await assert.rejects(publish(storage, item));
    const saved = JSON.parse(String(await get(manifestKey)));
    assert.equal(saved.pendingPackages[0].objectKey, item.release.objectKey);
    assert.equal(saved.releases.length, 0);
    assert.deepEqual(await get(item.release.objectKey), item.bytes);
    const cold = service();
    await cold.init();
    assert.equal(await get(item.release.objectKey), undefined);
    assert.equal((await cold.readManifest()).pendingPackages, undefined);
  });

  test(driver + ' P3 a failed withdrawal commit cannot remove an object or any shared unpublished reference', async (t) => {
    const { storage, get, sample } = await fixture(t, driver);
    await storage.init();
    const item = await sample();
    await publish(storage, item);
    const restore = replace(t, storage, 'writeManifest', () => async () => { throw fault(); });
    await assert.rejects(storage.withdrawRelease(item.release.id));
    assert.deepEqual((await storage.readManifest()).releases, [item.release]);
    assert.deepEqual(await get(item.release.objectKey), item.bytes);
    restore();
    const kept = { ...item.release, id: 'kept', published: false, isLatest: false };
    await storage.mutateManifest((manifest) => {
      manifest.releases.push(kept);
      return { result: true };
    });
    assert.deepEqual(await storage.withdrawRelease(item.release.id), { cleanupPending: false });
    assert.deepEqual((await storage.readManifest()).releases, [kept]);
    assert.deepEqual(await get(item.release.objectKey), item.bytes);
    assert.deepEqual(await storage.withdrawRelease(kept.id), { cleanupPending: false });
    assert.equal(await get(item.release.objectKey), undefined);
  });

  test(driver + ' P3 a changed object or a new reference cancels automatic deletion', async (t) => {
    const { storage, sample, put, service, get } = await fixture(t, driver);
    await storage.init();
    const item = await sample();
    await publish(storage, item);
    await put(item.release.objectKey, 'unrelated contents');
    assert.deepEqual(await storage.withdrawRelease(item.release.id), { cleanupPending: true });
    const cold = service();
    await cold.init();
    assert.equal(cold.getInfo().pendingPackageCleanup, 1);
    assert.equal(String(await get(item.release.objectKey)), 'unrelated contents');
    await put(item.release.objectKey, item.bytes);
    await cold.mutateManifest((manifest) => {
      manifest.releases.push({ ...item.release, id: 'retained', published: false });
      return { result: true };
    });
    assert.equal(await cold.retryPackageCleanup(), 0);
    assert.deepEqual(await get(item.release.objectKey), item.bytes);
  });

  test(driver + ' P3 HTTP multipart, deferred removal, cleanup retry and anonymous health status', async (t) => {
    const { storage, http, get, dir } = await fixture(t, driver);
    const api = await http();
    const value = 'offline bytes';
    const uploaded = await api('/admin/releases', 'POST', blobForm(value));
    assert.equal(uploaded.status, 201);
    const { id, sha256, objectKey } = uploaded.body.release;
    assert.equal(sha256, crypto.createHash('sha256').update(value).digest('hex'));
    assert.equal(String(await get(objectKey)), value);
    assert.equal((await api('/releases')).body.latest.android.id, id);
    assert.deepEqual(await fs.readdir(path.join(dir, 'uploads')), []);
    const url = '/local-files/' + encodeURIComponent(objectKey);
    if (driver === 'local') assert.equal(String((await api(url)).body), value);
    const restore = replace(t, storage, 'deletePackage', () => async () => { throw fault('EPERM'); });
    const pending = await api('/admin/releases/' + id, 'DELETE');
    assert.equal(pending.status, 202);
    assert.deepEqual(pending.body, { ok: true, cleanupPending: true });
    assert.equal((await api('/releases')).body.releases.length, 0);
    assert.equal((await api('/releases/' + id + '/download')).status, 404);
    assert.equal((await api(url)).status, 404);
    const health = (await api('/health')).body.storage;
    assert.equal(health.driver, driver);
    assert.equal(health.pendingPackageCleanup, 1);
    assert.equal(health.endpoint, undefined);
    assert.equal(health.bucket, undefined);
    restore();
    const complete = await api('/admin/releases/' + id, 'DELETE');
    assert.equal(complete.status, 200);
    assert.deepEqual(complete.body, { ok: true });
    assert.equal(await get(objectKey), undefined);
    assert.equal((await api('/admin/releases/' + id, 'DELETE')).status, 404);
  });
}

/** 验证上传后落盘字节被篡改（SHA-256 不匹配）时既拒绝发布上线，也绝不误删该哈希不一致的对象 */
test('corrupt upload cannot publish or trigger deletion of a differently hashed object', async (t) => {
  const { storage, sample, minio, get } = await fixture(t, 'minio');
  await storage.init();
  const item = await sample();
  minio.after = (op, key) => { if (op === 'upload') minio.objects.set(key, Buffer.from('other')); };
  await assert.rejects(publish(storage, item));
  const after = await storage.readManifest();
  assert.equal(after.releases.length, 0);
  assert.equal(after.pendingPackages.length, 1);
  assert.equal(String(await get(item.release.objectKey)), 'other');
});

/** 验证已存在的安装包路径绝不被覆盖，且伪造指向 media/ 或路径穿越的清理票据绝不会删除非安装包对象 */
test('an existing installer or a non-release object can never be overwritten or reclaimed', async (t) => {
  const { storage, sample, get, put } = await fixture(t);
  await storage.init();
  const item = await sample();
  await put(item.release.objectKey, 'old');
  await assert.rejects(publish(storage, item));
  assert.equal(String(await get(item.release.objectKey)), 'old');
  await put('media/retained.png', item.bytes);
  const data = await storage.readManifest();
  data.pendingPackages = ['media/retained.png', 'releases/android/../../media/retained.png'].map((objectKey, i) => ({
    id: 'ticket-' + i, action: 'withdraw', sha256: item.release.sha256, objectKey
  }));
  await storage.writeManifest(data);
  assert.equal(await storage.retryPackageCleanup(), 2);
  assert.deepEqual(await get('media/retained.png'), item.bytes);
});

/** 验证共享同一 MinIO 存储的两个独立服务实例并发发布同版本号构建、递增下载计数与写入文章时保持精确串行一致 */
test('two service instances serialize publication, counters and article changes in the same process', async (t) => {
  const { storage, sample, service } = await fixture(t, 'minio');
  await storage.init();
  const other = service();
  await other.init();
  const items = await Promise.all(Array.from({ length: 8 }, () => sample('same-version')));
  await Promise.all(items.map((item, i) => publish(i % 2 ? storage : other, item)));
  await Promise.all(Array.from({ length: 20 }, (_, i) => (i % 2 ? storage : other).mutateManifest((data) => {
    data.releases[0].downloads += 1;
    data.articles.push({ id: 'extra-' + i });
    return { result: true };
  })));
  const data = await storage.readManifest();
  assert.equal(data.releases.length, 8);
  assert.equal(data.releases.filter((item) => item.isLatest).length, 1);
  assert.equal(data.releases[0].downloads, 20);
  assert.equal(data.articles.filter((item) => item.id.startsWith('extra-')).length, 20);
});

/** 验证 `/api/local-files` 拦截 `media/*`、拒绝反射查询参数文件名、支持反向代理多段路径，并验证版本与商店元数据约束 */
test('local-files blocks media and spoofed filenames, supports multi-segment paths, and enforces release rules', async (t) => {
  const { http, put } = await fixture(t, 'local');
  const api = await http();
  await put('media/private-draft.png', 'secret media bytes');

  assert.equal((await api('/local-files/media%2Fprivate-draft.png')).status, 403);
  assert.equal((await api('/local-files/media/private-draft.png')).status, 403);

  const makeReleaseForm = (fields = {}) => {
    const form = new FormData();
    form.append('platform', fields.platform ?? 'harmony');
    form.append('version', fields.version ?? '1.0.0');
    if (fields.versionCode !== undefined) form.append('versionCode', String(fields.versionCode));
    form.append('isLatest', String(fields.isLatest ?? true));
    if (fields.published !== undefined) form.append('published', String(fields.published));
    form.append('file', new Blob(['harmony package']), fields.fileName ?? 'nuwa-harmony.hap');
    return form;
  };

  for (const invalidCode of ['0', '-5', '1.5', 'abc']) {
    assert.equal((await api('/admin/releases', 'POST', makeReleaseForm({ versionCode: invalidCode }))).status, 400);
  }
  assert.equal(
    (await api('/admin/releases', 'POST', makeReleaseForm({ published: false, isLatest: true }))).status,
    400
  );

  const created = await api('/admin/releases', 'POST', makeReleaseForm({ versionCode: 100 }));
  assert.equal(created.status, 201);
  const { id, objectKey } = created.body.release;

  const redirect = await api('/releases/' + id + '/download');
  assert.equal(redirect.status, 302);
  const location = redirect.headers.get('location');
  assert.ok(location.startsWith('/api/local-files/releases/harmony/'));
  assert.doesNotMatch(location, /%2F/i);

  const delivered = await api(location.slice(4) + '?filename=UrgentPatch.exe');
  assert.equal(delivered.status, 200);
  assert.equal(String(delivered.body), 'harmony package');
  const disposition = delivered.headers.get('content-disposition') || '';
  assert.match(disposition, /nuwa-harmony\.hap/);
  assert.doesNotMatch(disposition, /UrgentPatch\.exe/i);

  for (const badPatchCode of [0, -1, 2.5, 'bad', '']) {
    assert.equal((await api('/admin/releases/' + id, 'PATCH', { versionCode: badPatchCode })).status, 400);
  }
  const unpublished = await api('/admin/releases/' + id, 'PATCH', { published: false });
  assert.equal(unpublished.status, 200);
  assert.equal(unpublished.body.release.published, false);
  assert.equal(unpublished.body.release.isLatest, false);

  assert.equal((await api('/admin/releases/' + id, 'PATCH', { isLatest: true })).status, 400);
  assert.equal((await api('/admin/releases/' + id, 'PATCH', { published: false, isLatest: true })).status, 400);
  const republished = await api('/admin/releases/' + id, 'PATCH', { published: true, isLatest: true, versionCode: 101 });
  assert.equal(republished.status, 200);
  assert.equal(republished.body.release.isLatest, true);
  assert.equal(republished.body.release.versionCode, 101);
  assert.equal(String((await api('/local-files/' + encodeURIComponent(objectKey))).body), 'harmony package');

  const clearedIos = await api('/admin/ios', 'PUT', { status: 'coming_soon', url: '', note: '' });
  assert.equal(clearedIos.status, 200);
  assert.equal(clearedIos.body.ios.note, '');
  const clearedHarmony = await api('/admin/harmony', 'PUT', { status: 'coming_soon', url: '', note: '' });
  assert.equal(clearedHarmony.status, 200);
  assert.equal(clearedHarmony.body.harmony.note, '');
});
