/**
 * 模块职责：R2-PRT-04 MinIO 安装包上传租约过期接管回归测试，复现慢 `fPutObject` 跨租约过期、对端清理先运行、旧上传后完成后不得留下无引用对象，并验证崩溃残留的上传票据在宽限期后由后台重试最终清理且不会无限重试。
 * 调用链与依赖：依赖 `fixtures.mjs` 的内存 MinIO 替身与 `storageLocks.ts` 的 `packageScope`；通过覆写受保护的租约/宽限/重试间隔测试字段缩短真实时钟等待，不修改任何生产默认值。
 * 核心约束：租约过期接管时无法确认不可见对象不存在，upload 票据不得立即遗忘；withdraw 票据对象缺失可直接遗忘；旧上传者完成传输后必须负责回收自己迟到的对象；无人上传的孤儿 upload 票据必须在一个宽限期后清理且只清理一次。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { fixture, fault, replace } from './fixtures.mjs';

const dist = process.env.PORTAL_TEST_DIST === '1';
const { packageScope } = await import(dist ? '../dist/server/storageLocks.js' : '../server/storageLocks.ts');
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** 轮询等待条件成立（测试超时上限内使用真实时钟，避免为宽限/重试链路引入假定时器依赖） */
async function waitFor(check, label, timeoutMs = 3000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await check()) return;
    await sleep(10);
  }
  assert.fail('等待超时：' + label);
}

/** 验证旧上传跨租约过期：对端接管先跑只保留 upload 票据，旧上传迟到完成后在重新取得的守卫内删除对象并清理票据，桶中无无引用残留 */
test('minio slow upload across lease takeover: peer keeps upload ticket, late uploader reclaims its object', async (t) => {
  const { storage, service, minio, sample, get } = await fixture(t, 'minio');
  await storage.init();
  const peer = service();
  await peer.init();
  const item = await sample('slow');
  const key = item.release.objectKey;
  const lockKey = 'metadata/locks/' + packageScope(key) + '.json';

  // Only the original uploader gets a short real lease; the peer keeps the production lease length.
  storage.leaseMs = 200;
  const uploadStarted = Promise.withResolvers();
  const resumeUpload = Promise.withResolvers();
  let pausedKey = null;
  replace(t, minio, 'fPutObject', (write) => async (bucket, objectKey, file, meta) => {
    if (objectKey === key && pausedKey === null) {
      pausedKey = key;
      uploadStarted.resolve();
      await resumeUpload.promise;
    }
    return write(bucket, objectKey, file, meta);
  });

  let oldOwner = '';
  let failOldRenewal = false;
  const originalPut = minio.makeRequestAsyncOmit.bind(minio);
  replace(t, minio, 'makeRequestAsyncOmit', () => async (request, data) => {
    if (failOldRenewal && request.objectName === lockKey && request.headers['if-match']) {
      let owner = '';
      try { owner = JSON.parse(String(data)).owner; } catch {}
      if (owner === oldOwner) throw fault('ECONNRESET');
    }
    return originalPut(request, data);
  });

  const publishing = storage.publishRelease(item.release, item.file, 'application/octet-stream');
  let settled = false;
  publishing.then(() => { settled = true; }, () => { settled = true; });
  await Promise.race([uploadStarted.promise, publishing.then(() => assert.fail('upload never started'))]);
  const lease = JSON.parse(String(minio.objects.get(lockKey)));
  oldOwner = lease.owner;
  assert.ok(oldOwner);
  failOldRenewal = true;
  // Simulate the lease expiry: renewals fail and the lock record is already past its validity window.
  minio.objects.set(lockKey, Buffer.from(JSON.stringify({ ...lease, until: Date.now() - 1 })));
  // Wait past the original lease boundary so the old guard's renewal failures trip its local checkGuards().
  await sleep(420);
  assert.equal(settled, false, '慢上传应仍停留在 fPutObject 中');
  assert.equal(await get(key), undefined, 'MinIO 多分片上传完成前对象不可见');

  // Peer takes over the expired scope lease and runs cleanup while the old transfer is still in flight.
  const remaining = await peer.retryPackageCleanup();
  assert.equal(remaining, 1, '无法确认对象不存在的 upload 票据不得在对端清理时被遗忘');
  const afterPeer = await peer.readManifest();
  assert.equal(afterPeer.releases.length, 0);
  assert.equal(afterPeer.pendingPackages.length, 1);
  assert.equal(afterPeer.pendingPackages[0].action, 'upload');
  assert.equal(typeof afterPeer.pendingPackages[0].absentSince, 'number');
  assert.equal(await get(key), undefined);

  // Let the stale uploader finish writing the object after its lease was taken over.
  resumeUpload.resolve();
  await assert.rejects(publishing);

  assert.equal(await get(key), undefined, '迟到写入的对象必须被回收，不能成为无引用孤儿');
  const final = await storage.readManifest();
  assert.equal(final.releases.length, 0);
  assert.equal(final.pendingPackages, undefined, '回收对象后票据必须被清理');
  assert.equal([...minio.objects.keys()].some((name) => name === key), false);
});

/** 验证旧上传者完成时票据已被宽限清理遗忘的更强场景：重新登记并删除迟到对象，随后票据仍被清理 */
test('minio late uploader still reclaims its object after the abandoned ticket was already forgotten', async (t) => {
  const { storage, service, minio, sample, get } = await fixture(t, 'minio');
  await storage.init();
  const peer = service();
  await peer.init();
  const item = await sample('very-slow');
  const key = item.release.objectKey;
  const lockKey = 'metadata/locks/' + packageScope(key) + '.json';

  storage.leaseMs = 200;
  peer.uploadOrphanGraceMs = 30;
  peer.cleanupRetryDelayMs = 40;
  const uploadStarted = Promise.withResolvers();
  const resumeUpload = Promise.withResolvers();
  let paused = false;
  replace(t, minio, 'fPutObject', (write) => async (bucket, objectKey, file, meta) => {
    if (objectKey === key && !paused) {
      paused = true;
      uploadStarted.resolve();
      await resumeUpload.promise;
    }
    return write(bucket, objectKey, file, meta);
  });
  let oldOwner = '';
  let failOldRenewal = false;
  const originalPut = minio.makeRequestAsyncOmit.bind(minio);
  replace(t, minio, 'makeRequestAsyncOmit', () => async (request, data) => {
    if (failOldRenewal && request.objectName === lockKey && request.headers['if-match']) {
      let owner = '';
      try { owner = JSON.parse(String(data)).owner; } catch {}
      if (owner === oldOwner) throw fault('ECONNRESET');
    }
    return originalPut(request, data);
  });
  const publishing = storage.publishRelease(item.release, item.file, 'application/octet-stream');
  await Promise.race([uploadStarted.promise, publishing.then(() => assert.fail('upload never started'))]);
  const lease = JSON.parse(String(minio.objects.get(lockKey)));
  oldOwner = lease.owner;
  failOldRenewal = true;
  minio.objects.set(lockKey, Buffer.from(JSON.stringify({ ...lease, until: Date.now() - 1 })));
  await sleep(420);

  // First peer pass records absentSince; the scheduled retry forgets the ticket after the short grace while the upload is still stalled.
  assert.equal(await peer.retryPackageCleanup(), 1);
  await waitFor(async () => (await peer.readManifest()).pendingPackages === undefined, '孤儿 upload 票据被遗忘');
  assert.equal(await get(key), undefined);

  // The zombie uploader now completes after its ticket no longer exists.
  resumeUpload.resolve();
  await assert.rejects(publishing);

  assert.equal(await get(key), undefined, '票据已被遗忘时迟到上传者仍须回收对象');
  const final = await peer.readManifest();
  assert.equal(final.releases.length, 0);
  assert.equal(final.pendingPackages, undefined);
});

/** 验证进程崩溃后无人完成的 upload 票据在宽限期后由后台重试自动遗忘，且只重试到成功为止，不会无限重试 */
test('crashed uploader orphan ticket is deferred once, then forgotten automatically without endless retries', async (t) => {
  const { storage, service, minio, sample, get } = await fixture(t, 'minio');
  await storage.init();
  const item = await sample('crashed');
  // Simulate a process that durably staged an upload ticket and never materialized any visible object.
  await storage.mutateManifest((manifest) => {
    (manifest.pendingPackages ??= []).push({
      id: item.release.id, objectKey: item.release.objectKey, sha256: item.release.sha256, action: 'upload'
    });
    return { result: true };
  });
  const cold = service();
  cold.uploadOrphanGraceMs = 70;
  cold.cleanupRetryDelayMs = 90;
  let cleanups = 0;
  replace(t, cold, 'cleanupTicket', (cleanup) => async (ticket) => {
    cleanups++;
    return cleanup(ticket);
  });
  await cold.init();
  const first = await cold.readManifest();
  assert.equal(first.pendingPackages.length, 1, '首次接管只能记录缺失起点并保留 upload 票据');
  assert.equal(typeof first.pendingPackages[0].absentSince, 'number');

  await waitFor(async () => (await cold.readManifest()).pendingPackages === undefined, '宽限期满后自动遗忘孤儿票据');
  assert.equal(cleanups, 2, '一次保留 + 一次宽限后遗忘，共两次清理尝试');
  // 再多等几个重试周期，确认没有残留定时器造成无限重试或重复写清单。
  await sleep(260);
  assert.equal(cleanups, 2, '票据被消费后不得继续调度重试');
  const final = await cold.readManifest();
  assert.equal(final.pendingPackages, undefined);
  assert.equal(await get(item.release.objectKey), undefined);
  assert.equal([...minio.objects.keys()].some((name) => name === item.release.objectKey), false);
});

/** 验证 withdraw 票据与 upload 票据语义区分：对象已不存在的 withdraw 票据应立即遗忘，不需要宽限期 */
test('withdraw ticket with an already absent object is forgotten immediately', async (t) => {
  const { storage, minio } = await fixture(t, 'minio');
  await storage.init();
  const objectKey = 'releases/android/gone/withdraw-test.apk';
  await storage.mutateManifest((manifest) => {
    (manifest.pendingPackages ??= []).push({
      id: 'withdraw-gone', objectKey, sha256: 'a'.repeat(64), action: 'withdraw'
    });
    return { result: true };
  });
  const started = Date.now();
  assert.equal(await storage.retryPackageCleanup(), 0);
  const after = await storage.readManifest();
  assert.equal(after.pendingPackages, undefined);
  assert.equal(minio.objects.has(objectKey), false);
  assert.ok(Date.now() - started < 5000, 'withdraw 票据不得进入 upload 宽限保留路径');
});

/** 验证原上传进程在首读清单瞬态失败后、重试定时器触发前提前退出重启，新实例仍能凭独立操作日志回收迟到对象 */
test('minio early restart after transient recovery read failure still reclaims late uploaded blob from durable journal', async (t) => {
  const { storage, service, minio, sample, get } = await fixture(t, 'minio');
  await storage.init();
  const peer = service();
  await peer.init();
  const item = await sample('early-restart');
  const key = item.release.objectKey;
  const lockKey = 'metadata/locks/' + packageScope(key) + '.json';

  storage.leaseMs = 200;
  peer.uploadOrphanGraceMs = 30;
  peer.cleanupRetryDelayMs = 40;
  const uploadStarted = Promise.withResolvers();
  const resumeUpload = Promise.withResolvers();
  let paused = false;
  replace(t, minio, 'fPutObject', (write) => async (bucket, objectKey, file, meta) => {
    if (objectKey === key && !paused) {
      paused = true;
      uploadStarted.resolve();
      await resumeUpload.promise;
    }
    return write(bucket, objectKey, file, meta);
  });
  let oldOwner = '';
  let failOldRenewal = false;
  replace(t, minio, 'makeRequestAsyncOmit', (orig) => async (request, data) => {
    if (failOldRenewal && request.objectName === lockKey && request.headers['if-match']) {
      let owner = '';
      try { owner = JSON.parse(String(data)).owner; } catch {}
      if (owner === oldOwner) throw fault('ECONNRESET');
    }
    return orig(request, data);
  });
  const publishing = storage.publishRelease(item.release, item.file, 'application/octet-stream');
  await Promise.race([uploadStarted.promise, publishing.then(() => assert.fail('upload never started'))]);
  const lease = JSON.parse(String(minio.objects.get(lockKey)));
  oldOwner = lease.owner;
  failOldRenewal = true;
  minio.objects.set(lockKey, Buffer.from(JSON.stringify({ ...lease, until: Date.now() - 1 })));
  await sleep(420);

  assert.equal(await peer.retryPackageCleanup(), 1);
  await waitFor(async () => (await peer.readManifest()).pendingPackages === undefined, '孤儿 upload 票据被遗忘');
  assert.equal(await get(key), undefined);

  let inRecovery = false;
  let reads = 0;
  replace(t, storage, 'recoverFailedPublish', (recover) => async (...args) => {
    inRecovery = true;
    return recover(...args);
  });
  replace(t, storage, 'readManifest', (read) => async (...args) => {
    if (inRecovery && reads++ === 0) throw fault('ECONNRESET');
    return read(...args);
  });
  storage.cleanupRetryDelayMs = 60_000;
  resumeUpload.resolve();
  await assert.rejects(publishing);
  // 模拟原进程在首次退避定时器触发前直接退出重启。
  clearTimeout(storage.cleanupRetry);

  const restarted = service();
  await restarted.init();
  await restarted.retryPackageCleanup();
  const manifest = await restarted.readManifest();
  assert.equal(reads, 1);
  assert.equal(manifest.releases.length, 0);
  assert.equal(manifest.pendingPackages, undefined);
  assert.equal(await get(key), undefined, '重启后的新实例必须凭持久化操作日志回收迟到对象');
});
