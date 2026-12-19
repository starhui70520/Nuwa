/**
 * 模块职责：Portal 审计 RG-24/25/26/39/40/41 的定向回归测试，覆盖上传票据清理 TOCTOU 栅栏、本地锁租约栅栏、本地上传原子发布、脏态墓碑回收幂等、瞬态清理异常的有界自动重试及本地真实路径大小写一致比较。
 * 调用链与依赖：依赖 fixtures.mjs 的隔离存储/MinIO 替身、conditionalObjects.ts 的 ETag CAS 原语及 storageLocks.ts 的 localGuard；不访问外部网络。
 * 核心约束：所有测试均在临时目录/内存 MinIO 中运行；时间敏感用例使用短测试租约/重试间隔并设置明确超时，不修改生产默认值。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import { fixture, fault, manifestKey, replace } from './fixtures.mjs';

const dist = process.env.PORTAL_TEST_DIST === '1';
const { localGuard } = await import(dist ? '../dist/server/storageLocks.js' : '../server/storageLocks.ts');
const { readObject, conditionalPut, StaleObject } = await import(
  dist ? '../dist/server/conditionalObjects.js' : '../server/conditionalObjects.ts'
);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** 轮询等待条件成立，超时以可读标签失败 */
async function waitFor(check, label, timeoutMs = 3000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await check()) return;
    await sleep(10);
  }
  assert.fail('等待超时：' + label);
}

/** 判断路径是否存在（仅吞掉 ENOENT，其他 I/O 错误继续抛出） */
async function exists(target) {
  try {
    await fs.stat(target);
    return true;
  } catch (error) {
    if (error.code === 'ENOENT') return false;
    throw error;
  }
}

/** 把一张尚未提交的 upload 票据与已可见对象直接持久化，模拟上传者写完对象后崩溃的恢复现场 */
async function stageUploadTicket(storage, item, { withObject = true, put } = {}) {
  if (withObject) await put(item.release.objectKey, item.bytes);
  await storage.mutateManifest((manifest) => {
    (manifest.pendingPackages ??= []).push({
      id: item.release.id, objectKey: item.release.objectKey, sha256: item.release.sha256, action: 'upload'
    });
    return { result: true };
  });
}

/**
 * RG-24：cleanupTicket 在物理删除 upload 对象前必须先经清单 CAS 将票据切换为 withdraw 并推进 ETag。
 * 测试在 deletePackage 入口暂停清理，并用清理前抓取的旧 ETag 发送“迟到上传者”的 If-Match 提交负载；
 * 修复后该提交必须因 ETag 已推进而抛 StaleObject，最终清单不得出现引用已删除对象的正式版本。
 */
test('RG-24 upload cleanup fences stale If-Match publisher before deleting the package', async (t) => {
  const { storage, minio, sample, get, put } = await fixture(t, 'minio');
  await storage.init();
  const item = await sample('fenced');
  await stageUploadTicket(storage, item, { put });
  const bucket = process.env.MINIO_BUCKET;

  // 旧上传者在清理推进版本前读取到的清单与 ETag。
  const stale = await readObject(minio, bucket, manifestKey);
  assert.ok(stale.text && stale.etag);
  const lateCommit = JSON.parse(stale.text);
  lateCommit.releases.unshift(item.release);
  delete lateCommit.pendingPackages;

  const deleteEntered = Promise.withResolvers();
  const resumeDelete = Promise.withResolvers();
  replace(t, storage, 'deletePackage', (remove) => async (key) => {
    if (key === item.release.objectKey) {
      deleteEntered.resolve();
      await resumeDelete.promise;
    }
    return remove(key);
  });

  const cleaning = storage.retryPackageCleanup();
  try {
    await Promise.race([
      deleteEntered.promise,
      cleaning.then(() => { throw new Error('cleanup 未到达 deletePackage'); }, (error) => { throw error; })
    ]);
    const fenced = await storage.readManifest();
    assert.equal(fenced.pendingPackages?.length, 1, '删除前票据必须仍在清单中');
    assert.equal(fenced.pendingPackages[0].id, item.release.id);
    assert.equal(fenced.pendingPackages[0].action, 'withdraw', 'upload 票据在删除前必须已切换为 withdraw 栅栏');
    assert.equal(fenced.pendingPackages[0].absentSince, undefined);
    assert.equal(fenced.releases.length, 0);

    let staleError;
    try {
      await conditionalPut(minio, bucket, manifestKey, JSON.stringify(lateCommit), stale.etag);
    } catch (error) {
      staleError = error;
    }
    assert.ok(staleError instanceof StaleObject, '旧 If-Match 的迟到发布提交必须被推进后的 ETag 拒绝');
  } finally {
    resumeDelete.resolve();
  }
  assert.equal(await cleaning, 0);
  const final = await storage.readManifest();
  assert.equal(final.releases.length, 0, '不能留下引用已删除安装包的正式版本');
  assert.equal(final.pendingPackages, undefined);
  assert.equal(await get(item.release.objectKey), undefined);
});

/** RG-25：localGuard 仅在 utimes 成功后续期；续期失败导致租约到期后旧守卫 check 抛 unavailable，且陈旧锁可被新持有者接管 */
test('RG-25 localGuard requires successful utimes renewal and trips after takeover', async (t) => {
  const { dir } = await fixture(t, 'local');
  const scope = 'rg25-takeover';
  let failRenewal = true;
  replace(t, fs, 'utimes', (utimes) => async (target, atime, mtime) => {
    if (failRenewal && String(target).includes(scope)) throw fault('EACCES');
    return utimes(target, atime, mtime);
  });
  const oldGuard = await localGuard(dir, scope, 120);
  assert.ok(oldGuard);
  assert.doesNotThrow(() => oldGuard.check());
  await sleep(280);
  assert.throws(() => oldGuard.check(), /unavailable/, 'utimes 失败不得续期，过期旧守卫必须熔断');
  failRenewal = false;
  const newGuard = await localGuard(dir, scope, 120);
  assert.ok(newGuard, '续期失败过期后的陈旧锁必须可被接管');
  assert.throws(() => oldGuard.check(), /unavailable/);
  assert.doesNotThrow(() => newGuard.check());
  await newGuard.release();
  await oldGuard.release();
});

/** RG-25：持有者标记被接管/移除时 utimes 遇 ENOENT 必须立即把 until 置零，即使名义租约尚未到期 */
test('RG-25 localGuard invalidates lease immediately when renewal marker is gone', async (t) => {
  const { dir } = await fixture(t, 'local');
  const scope = 'rg25-gone';
  const guard = await localGuard(dir, scope, 300);
  assert.ok(guard);
  assert.doesNotThrow(() => guard.check());
  const lockDir = path.join(dir, '.portal-locks', scope);
  const owners = await fs.readdir(lockDir);
  assert.equal(owners.length, 1);
  await fs.unlink(path.join(lockDir, owners[0]));
  // 心跳周期为 100ms；160ms 后 ENOENT 已观察到，但距最初 300ms 名义截止仍有余量。
  await sleep(170);
  assert.throws(() => guard.check(), /unavailable/, 'ENOENT 后旧守卫应立即失效而不能等名义租约到期');
  await guard.release();
  assert.equal(await exists(lockDir), false);
});

/** RG-25 + 存储层：旧服务持有过期本地 reports 锁被对端接管并完成写入后，旧守卫的迟到写必须抛 StorageFailure('unavailable') 而不能覆盖新数据 */
test('RG-25 expired local writer fails after peer takeover and cannot overwrite reports', async (t) => {
  const { storage, service, dir } = await fixture(t, 'local');
  await storage.init();
  storage.leaseMs = 120;
  const peer = service();
  peer.leaseMs = 120;
  // 对端是独立的冷启动服务实例，必须先完成 init() 才能接管租约并处理 reports 元数据。
  await peer.init();
  const lockDir = path.join(dir, '.portal-locks', 'reports');
  let oldOwner = '';
  replace(t, fs, 'utimes', (utimes) => async (target, atime, mtime) => {
    if (oldOwner && path.basename(String(target)) === oldOwner) throw fault('EACCES');
    return utimes(target, atime, mtime);
  });
  const entered = Promise.withResolvers();
  const oldTask = storage.withReportsLock(async () => {
    const owners = await fs.readdir(lockDir);
    oldOwner = owners[0];
    entered.resolve();
    await sleep(320);
    return storage.saveReport({
      code: 'NW-OLD1', createdAt: new Date(0).toISOString(), updatedAt: new Date(0).toISOString(),
      status: 'open', issueType: 'test', description: 'stale writer', deviceInfo: {}, logs: []
    }, []);
  });
  const oldSettled = oldTask.then((value) => ({ ok: true, value }), (error) => ({ ok: false, error }));
  await entered.promise;
  assert.ok(oldOwner);
  await sleep(200);
  const stored = await peer.withReportsLock(async () => {
    await peer.saveReport({
      code: 'NW-NEW1', createdAt: new Date(0).toISOString(), updatedAt: new Date(0).toISOString(),
      status: 'open', issueType: 'test', description: 'peer writer', deviceInfo: {}, logs: []
    }, []);
    return { count: peer.storedReportCount, old: await peer.readReportDetail('NW-OLD1'), fresh: await peer.readReportDetail('NW-NEW1') };
  });
  assert.equal(stored.count, 1);
  assert.equal(stored.old, null);
  assert.equal(stored.fresh.code, 'NW-NEW1');
  const oldResult = await oldSettled;
  assert.equal(oldResult.ok, false, '被接管的旧写者不得成功提交');
  assert.equal(oldResult.error.name, 'StorageFailure');
  assert.match(String(oldResult.error.message), /unavailable/);
  const final = await peer.withReportsLock(async () => ({
    index: (await peer.readReportsIndex()).map((item) => item.code),
    old: await peer.readReportDetail('NW-OLD1'),
    fresh: await peer.readReportDetail('NW-NEW1')
  }));
  assert.deepEqual(final.index, ['NW-NEW1']);
  assert.equal(final.old, null);
  assert.equal(final.fresh.description, 'peer writer');
});

/** RG-26：本地 uploadPackage 先拷贝到同目录唯一 .tmp 再 fs.link 原子发布；拷贝中断或 link 失败都不落目标且清理临时文件，已有目标永不被覆盖 */
test('RG-26 local uploadPackage publishes atomically and never leaves a partial destination', async (t) => {
  const { storage, sample } = await fixture(t, 'local');
  await storage.init();
  const item = await sample('atomic');
  const key = item.release.objectKey;
  const dest = storage.resolveLocalFilePath(key);
  const destDir = path.dirname(dest);

  let copyCalls = 0;
  replace(t, fs, 'copyFile', (copy) => async (source, target, mode) => {
    copyCalls++;
    if (copyCalls === 1) {
      // 模拟磁盘在拷贝写下部分临时字节后抛 ENOSPC：目标路径绝不应出现半成品。
      await copy(source, target, mode);
      throw fault('ENOSPC');
      }
    return copy(source, target, mode);
  });
  await assert.rejects(
    storage.uploadPackage(key, item.file, 'application/octet-stream'),
    (error) => error.code === 'ENOSPC'
  );
  assert.equal(await exists(dest), false, '拷贝失败不得发布目标路径');
  assert.deepEqual(await fs.readdir(destDir), [], '中断拷贝遗留的同目录临时文件必须被清理');

  let linked = null;
  let linkCalls = 0;
  replace(t, fs, 'link', (link) => async (from, to) => {
    linkCalls++;
    linked = { from: String(from), to: String(to) };
    assert.equal(path.dirname(linked.from), path.dirname(linked.to), '临时文件必须与目标同目录');
    assert.equal(linked.to, dest);
    if (linkCalls === 1) {
      assert.equal(await exists(linked.to), false, 'hard link 发布前目标必须不存在');
    }
    const result = await link(from, to);
    if (linkCalls === 1) assert.equal(await exists(linked.to), true);
    return result;
  });
  // copyCalls 第二次走原始实现，随后 link 发布并清理 tmp。
  await storage.uploadPackage(key, item.file, 'application/octet-stream');
  assert.ok(linked && linked.from.endsWith('.tmp'));
  assert.deepEqual(await fs.readFile(dest), item.bytes);
  assert.deepEqual(await fs.readdir(destDir), [path.basename(dest)], '成功发布后不得残留 tmp');

  // 已有目标：link 必须失败（EEXIST/平台等价错误），旧字节保持不变且新 tmp 被清理。
  const other = await sample('other', 'replacement bytes');
  await assert.rejects(
    storage.uploadPackage(key, other.file, 'application/octet-stream'),
    (error) => ['EEXIST', 'EPERM'].includes(error.code)
  );
  assert.deepEqual(await fs.readFile(dest), item.bytes, '既有安装包绝不能被覆盖');
  assert.deepEqual(await fs.readdir(destDir), [path.basename(dest)], 'link 失败后必须清理 tmp');
  assert.equal(copyCalls >= 3, true);
});

for (const driver of ['local', 'minio']) {
  /** RG-39：dirty 恢复期间 reconcileLocked 物理清理墓碑成功时必须登记 reclaimed；同一把锁内紧接着重试 DELETE 应返回成功而非 404 */
  test(driver + ' RG-39 reconciled tombstone records reclaimed so the first retried DELETE succeeds', async (t) => {
    const { storage, http, put, get } = await fixture(t, driver);
    await storage.init();
    const code = 'NW-GONE1';
    await put('reports/' + code + '.json', JSON.stringify({ _deleted: true, code }));
    await put('metadata/reports-state.json', JSON.stringify({ dirty: true, revision: 'rg39-crash' }));
    const api = await http(storage);
    const response = await api('/admin/reports/' + code, 'DELETE');
    assert.equal(response.status, 200, '脏态恢复清理墓碑后的首次 DELETE 重试必须幂等成功');
    assert.deepEqual(response.body, { ok: true });
    assert.equal(await get('reports/' + code + '.json'), undefined);
    const health = await api('/health');
    assert.equal(health.body.storage.pendingReportCleanup, 0);
    assert.deepEqual((await api('/admin/reports')).body.pendingCleanup, []);
  });
}

/** RG-40：cleanupTicket 遇 deletePackage 的瞬态存储/网络错误不得永久判 blocked；保留已切为 withdraw 的票据并由后台定时器自动重试直至清理完成 */
test('RG-40 transient cleanup failure is retried automatically with backoff until the ticket is consumed', async (t) => {
  const { storage, sample, get, put } = await fixture(t, 'local');
  await storage.init();
  const item = await sample('transient');
  const key = item.release.objectKey;
  await stageUploadTicket(storage, item, { put });
  storage.cleanupRetryDelayMs = 20;
  let attempts = 0;
  replace(t, storage, 'deletePackage', (remove) => async (target) => {
    attempts++;
    if (attempts <= 2) throw fault('ECONNRESET');
    return remove(target);
  });
  assert.equal(await storage.retryPackageCleanup(), 1, '瞬态删除失败必须保留票据等待重试');
  const fenced = await storage.readManifest();
  assert.equal(fenced.pendingPackages.length, 1);
  assert.equal(fenced.pendingPackages[0].action, 'withdraw', '瞬态失败发生在栅栏切换之后时新状态仍必须是可重试的 withdraw');
  await waitFor(async () => attempts >= 3 && (await storage.readManifest()).pendingPackages === undefined,
    '后台退避自动重试清理瞬态失败票据');
  const final = await storage.readManifest();
  assert.equal(final.releases.length, 0);
  assert.equal(await get(key), undefined);
  assert.equal(attempts, 3);
  await sleep(140);
  assert.equal(attempts, 3, '票据消费后必须取消调度，不得继续重试');
});

/** RG-40：摘要失配属于永久 blocked，保留票据与疑似被篡改对象且不安排后台自动重试 */
test('RG-40 permanent digest mismatch stays blocked and is not auto-retried', async (t) => {
  const { storage, sample, get, put } = await fixture(t, 'local');
  await storage.init();
  const item = await sample('tampered');
  const key = item.release.objectKey;
  await put(key, Buffer.from('unrelated tampered object'));
  await storage.mutateManifest((manifest) => {
    (manifest.pendingPackages ??= []).push({
      id: item.release.id, objectKey: key, sha256: item.release.sha256, action: 'upload'
    });
    return { result: true };
  });
  storage.cleanupRetryDelayMs = 15;
  let digestCalls = 0;
  let deletes = 0;
  replace(t, storage, 'packageDigest', (digest) => async (target) => {
    digestCalls++;
    return digest(target);
  });
  replace(t, storage, 'deletePackage', (remove) => async (target) => {
    deletes++;
    return remove(target);
  });
  assert.equal(await storage.retryPackageCleanup(), 1);
  assert.equal(deletes, 0, '摘要失配绝不能删除对象');
  assert.equal(String(await get(key)), 'unrelated tampered object');
  const after = await storage.readManifest();
  assert.equal(after.pendingPackages.length, 1);
  assert.equal(after.pendingPackages[0].action, 'upload', '永久 blocked 不得被误切换为 withdraw 或遗忘');
  const firstCalls = digestCalls;
  await sleep(130);
  assert.equal(digestCalls, firstCalls, '永久 blocked 票据不得进入后台自动重试');
  assert.equal((await storage.readManifest()).pendingPackages.length, 1);
});

/** RG-40：后台定时器回调的 retryPackageCleanup 抛出瞬态错误时 catch 必须重新调度；采用有界退避、单定时器且清理完成后停止，不热循环 */
test('RG-40 thrown background cleanup passes reschedule with bounded backoff instead of hot-looping', async (t) => {
  const { storage, sample, get } = await fixture(t, 'local');
  await storage.init();
  const item = await sample('timer-throw');
  const key = item.release.objectKey;
  await storage.mutateManifest((manifest) => {
    (manifest.pendingPackages ??= []).push({
      id: item.release.id, objectKey: key, sha256: item.release.sha256, action: 'upload'
    });
    return { result: true };
  });
  storage.uploadOrphanGraceMs = 45;
  storage.cleanupRetryDelayMs = 15;
  const original = storage.retryPackageCleanup.bind(storage);
  let calls = 0;
  let thrown = 0;
  replace(t, storage, 'retryPackageCleanup', () => async (...args) => {
    calls++;
    if (calls <= 2) {
      thrown++;
      throw fault('ECONNRESET');
    }
    return original(...args);
  });
  // 首次直接运行原始扫描：记录缺失起点并注册唯一后台定时器。
  assert.equal(await original(), 1);
  assert.equal(typeof (await storage.readManifest()).pendingPackages[0].absentSince, 'number');
  const started = Date.now();
  await waitFor(async () => calls >= 3 && (await storage.readManifest()).pendingPackages === undefined,
    '后台抛错后重调并最终清理孤儿票据');
  const elapsed = Date.now() - started;
  assert.equal(calls, 3);
  assert.equal(thrown, 2);
  assert.ok(elapsed >= 45, '连续瞬态失败必须按退避延迟重调，而不是立即同步热循环（实测 ' + elapsed + 'ms）');
  await sleep(150);
  assert.equal(calls, 3, '清理完成后不得继续调度后台失败回调');
  const final = await storage.readManifest();
  assert.equal(final.pendingPackages, undefined);
  assert.equal(final.releases.length, 0);
  assert.equal(await get(key), undefined);
});

/** RG-41：local packageDigest 的 realpath 归属校验必须复用 sameObject 的大小写不敏感语义（模拟 Windows/macOS 真实路径规范化为不同大小写） */
test('RG-41 local packageDigest compares canonical realpath case-insensitively', async (t) => {
  const { storage, put } = await fixture(t, 'local');
  await storage.init();
  const key = 'releases/android/Beta/App.apk';
  const bytes = Buffer.from('case-insensitive-realpath-package');
  await put(key, bytes);
  replace(t, fs, 'realpath', (realpath) => async (target, ...args) => {
    const resolved = await realpath(target, ...args);
    // 模拟 Windows/macOS 返回的磁盘规范大小写与请求 key 的大小写不同。
    return String(resolved).toUpperCase();
  });
  const digest = await storage.packageDigest(key);
  assert.equal(digest, crypto.createHash('sha256').update(bytes).digest('hex'));
});

/** RG-41 端到端：Windows/macOS 大小写不敏感文件系统上，仅版本目录大小写不同的第二个安装包可成功发布并核验摘要，且首个包不受影响 */
test('RG-41 case-only version directories publish and verify on case-insensitive filesystems', async (t) => {
  if (process.platform !== 'win32' && process.platform !== 'darwin') {
    t.skip('仅 Windows/macOS 大小写不敏感本地文件系统可复现真实路径规范大小写差异');
    return;
  }
  const { storage, sample, get } = await fixture(t, 'local');
  await storage.init();
  const first = await sample('Beta');
  const second = await sample('beta');
  await storage.publishRelease(first.release, first.file, 'application/octet-stream');
  await storage.publishRelease(second.release, second.file, 'application/octet-stream');
  const manifest = await storage.readManifest();
  assert.deepEqual(new Set(manifest.releases.map((item) => item.id)), new Set([first.release.id, second.release.id]));
  assert.equal(manifest.pendingPackages, undefined, '大小写差异版本发布后不得残留清理票据');
  assert.equal(await storage.packageDigest(first.release.objectKey), first.release.sha256);
  assert.equal(await storage.packageDigest(second.release.objectKey), second.release.sha256);
  assert.deepEqual(await get(first.release.objectKey), first.bytes);
  assert.deepEqual(await get(second.release.objectKey), second.bytes);
  // 撤回第二个版本仍能通过真实路径归属校验物理删除对象，且不影响首个版本。
  assert.deepEqual(await storage.withdrawRelease(second.release.id), { cleanupPending: false });
  assert.equal(await get(second.release.objectKey), undefined);
  assert.deepEqual(await get(first.release.objectKey), first.bytes);
});
