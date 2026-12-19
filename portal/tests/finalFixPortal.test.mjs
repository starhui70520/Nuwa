/**
 * 模块职责：最终封板专项回归（FIX-25 / FIX-26），覆盖本地存储分支跨进程提交锁与 `.stage` 暂存目录栅栏（防失锁旧写者在 `rename` 恢复后复活已撤回版本，及活跃写者间版本 CAS 串行化），以及补偿首读清单失败时实例后台恢复队列重新登记并回收迟到上传对象（含重启验证与边界保护）。
 * 调用链与依赖：依赖 fixtures.mjs 的隔离存储/内存 MinIO 替身与 replace 故障注入、storageLocks.ts 的 packageScope 及 conditionalObjects.ts 的 StaleObject；不访问外部网络。
 * 核心约束：
 *   1. FIX-25 失锁场景：旧写者在 `rename` 处暂停并真实过期 `manifest` 租约，对端接管并撤回版本必须立刻完成（不死锁等待旧写者）；旧写者随后恢复 `rename` 时因专属 `.stage` 暂存目录已被接管销毁而原子失败（`StorageFailure('unavailable')`），已撤回版本绝不复活。
 *   2. FIX-25 活跃并发场景：未过期写者在 `rename` 处短暂暂停期间，基于旧版本令牌的并发 `writeManifest` 必须在提交锁外排队，取得提交锁后在锁内版本比对命中 `StaleObject` 拒绝覆写。
 *   3. FIX-26 用例：覆盖慢上传跨租约过期被接管方遗忘后补偿首读抛错的后台回收与冷重启核对、已提交版本防误删安全边界，以及按无关 `id` 调用 `retryPackageCleanup` 不取消后台定时器与快照后票据被遗忘/栅栏切换的竞态回收。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import { fixture, fault, manifestKey, replace } from './fixtures.mjs';

const dist = process.env.PORTAL_TEST_DIST === '1';
const { packageScope } = await import(dist ? '../dist/server/storageLocks.js' : '../server/storageLocks.ts');
const { StaleObject } = await import(dist ? '../dist/server/conditionalObjects.js' : '../server/conditionalObjects.ts');
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** 轮询等待条件成立，超时以可读标签失败 */
async function waitFor(check, label, timeoutMs = 4000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await check()) return;
    await sleep(10);
  }
  assert.fail('等待超时：' + label);
}

/** 读取目录项（目录缺失时返回空数组） */
async function lockOwners(directory) {
  try {
    return await fs.readdir(directory);
  } catch (error) {
    if (error.code === 'ENOENT') return [];
    throw error;
  }
}

/**
 * FIX-25（失锁接管）：本地存储分支旧写者在 `rename` 提交点暂停、心跳失败导致租约过期，对端接管并撤回已发布版本。
 * 修复后 `localCommitGuard` 的截止时间不超出外层租约、且临时文件位于锁目录内持有者专属的 `<owner>.stage` 子目录：
 * - 对端在旧租约过期后立即回收陈旧提交锁并先销毁旧持有者的 `.stage` 暂存目录，顺利完成撤回而不被旧写者卡死；
 * - 旧写者随后恢复 `rename` 时源文件已不存在（`ENOENT`），在写路径内转换为 `StorageFailure('unavailable')` 原子失败，
 *   绝不会覆写对端已提交的新清单、也绝不会复活已撤回版本。
 */
test('FIX-25 expired local writer paused at rename cannot deadlock takeover or resurrect a withdrawn release', async (t) => {
  const { storage, service, dir, sample, get } = await fixture(t, 'local');
  await storage.init();
  const survivor = await sample('survivor');
  const victim = await sample('victim');
  await storage.publishRelease(survivor.release, survivor.file, 'application/octet-stream');
  await storage.publishRelease(victim.release, victim.file, 'application/octet-stream');

  storage.leaseMs = 150;
  const peer = service();
  peer.leaseMs = 150;
  await peer.init();
  peer.cleanupRetryDelayMs = 30;

  const manifestPath = path.resolve(path.join(dir, 'releases.json'));
  let blockOldHeartbeat = true;
  replace(t, fs, 'utimes', (utimes) => async (target, atime, mtime) => {
    if (blockOldHeartbeat && String(target).includes('manifest')) throw fault('EACCES');
    return utimes(target, atime, mtime);
  });

  const renameEntered = Promise.withResolvers();
  const resumeRename = Promise.withResolvers();
  let pausedOldRename = false;
  replace(t, fs, 'rename', (rename) => async (from, to) => {
    if (!pausedOldRename && path.resolve(String(to)) === manifestPath && String(from).endsWith('.tmp')) {
      pausedOldRename = true;
      renameEntered.resolve();
      await resumeRename.promise;
    }
    return rename(from, to);
  });

  const mutation = storage.mutateManifest((manifest) => {
    const kept = manifest.releases.find((item) => item.id === survivor.release.id);
    assert.ok(kept);
    kept.downloads += 1;
    return { result: true };
  });

  try {
    await Promise.race([
      renameEntered.promise,
      mutation.then(() => assert.fail('旧写者未到达 rename 提交点'), (error) => { throw error; })
    ]);
    // 等待旧写者 manifest 与提交锁租约真实过期，随后恢复对端心跳并直接撤回 victim。
    await sleep(340);
    blockOldHeartbeat = false;

    const withdrawalResult = await peer.withdrawRelease(victim.release.id);
    assert.deepEqual(withdrawalResult, { cleanupPending: false }, '对端接管过期租约后必须直接完成撤回而不被旧写者阻塞');
    const afterWithdraw = await peer.readManifest();
    assert.deepEqual(afterWithdraw.releases.map((item) => item.id), [survivor.release.id]);
    assert.equal(await get(victim.release.objectKey), undefined, '撤回后安装包对象必须已被删除');
  } finally {
    resumeRename.resolve();
  }

  let mutationError;
  try {
    await mutation;
  } catch (error) {
    mutationError = error;
  }
  assert.ok(mutationError, '失锁且暂存目录已被接管销毁的旧写者恢复 rename 后必须失败');
  assert.equal(mutationError.name, 'StorageFailure');
  assert.match(String(mutationError.message), /unavailable/);

  const final = await peer.readManifest();
  assert.deepEqual(final.releases.map((item) => item.id), [survivor.release.id], '已撤回版本绝不能被失锁旧写者复活');
  assert.equal(final.releases.some((item) => item.id === victim.release.id), false);
  assert.equal(final.pendingPackages, undefined, '撤回清理票据必须消费完毕');
  assert.equal(await get(victim.release.objectKey), undefined, '已撤回版本对象保持已删除状态');
  assert.deepEqual(await get(survivor.release.objectKey), survivor.bytes, '未撤回版本对象保持完整');

  await waitFor(async () => (await lockOwners(path.join(dir, '.portal-locks'))).length === 0,
    '本地作用域锁与提交锁均已释放并清理');
});

/**
 * FIX-25（活跃互斥 + 锁内 CAS）：未过期写者在 `rename` 提交点短暂暂停时，并发基于旧版本的 `writeManifest` 必须等待提交锁释放，
 * 随后在提交锁内检测到磁盘版本已推进并抛出 `StaleObject`，拒绝覆盖新版本。
 */
test('FIX-25 active local commit guard serializes concurrent writers and rejects stale version inside the lock', async (t) => {
  const { storage, service, dir, sample } = await fixture(t, 'local');
  await storage.init();
  const peer = service();
  await peer.init();
  const item = await sample('serialized');
  await storage.publishRelease(item.release, item.file, 'application/octet-stream');

  storage.leaseMs = 800;
  peer.leaseMs = 800;
  const manifestPath = path.resolve(path.join(dir, 'releases.json'));
  // 对端先读取旧快照（持有旧 SHA-256 版本令牌）。
  const staleSnapshot = await peer.readManifest();

  const renameEntered = Promise.withResolvers();
  const resumeRename = Promise.withResolvers();
  let paused = false;
  replace(t, fs, 'rename', (rename) => async (from, to) => {
    if (!paused && path.resolve(String(to)) === manifestPath && String(from).endsWith('.tmp')) {
      paused = true;
      renameEntered.resolve();
      await resumeRename.promise;
    }
    return rename(from, to);
  });

  const activeWrite = storage.mutateManifest((manifest) => {
    manifest.releases[0].downloads = 42;
    return { result: true };
  });
  await Promise.race([
    renameEntered.promise,
    activeWrite.then(() => assert.fail('活跃写者未到达 rename'), (error) => { throw error; })
  ]);

  let peerSettled = false;
  staleSnapshot.releases[0].downloads = 999;
  const staleWrite = peer.writeManifest(staleSnapshot);
  staleWrite.then(() => { peerSettled = true; }, () => { peerSettled = true; });

  try {
    await sleep(90);
    assert.equal(peerSettled, false, '活跃写者未过期时，并发写者必须在提交锁外等待而不得抢写');
  } finally {
    resumeRename.resolve();
  }

  assert.equal(await activeWrite, true);
  await assert.rejects(staleWrite, (error) => error instanceof StaleObject, '并发陈旧写者在取得提交锁后必须命中版本冲突 StaleObject');

  const final = await peer.readManifest();
  assert.equal(final.releases[0].downloads, 42, '活跃写者的提交必须完整保留，不被旧版本覆写');
  await waitFor(async () => (await lockOwners(path.join(dir, '.portal-locks'))).length === 0,
    '提交锁释放后无残留目录');
});

/**
 * FIX-26：慢上传跨租约过期 -> 接管方按宽限期遗忘旧 upload 票据 -> 旧上传者迟到落盘且补偿首读清单瞬态失败。
 * 修复后首读失败前已把票据身份登记到实例后台恢复队列：退避重扫时按原票据 ensureUploadTicket 重新登记（经清单 CAS），
 * 再由 cleanupTicket 在 packageScope 守卫内二次确认无合法引用、摘要一致并栅栏切换为 withdraw 后删除迟到对象，重启新实例后亦无残留。
 */
test('FIX-26 first compensation read failure keeps the ended upload queued and reclaims a late object after peer grace forgot its ticket', async (t) => {
  const { storage, service, minio, sample, get } = await fixture(t, 'minio');
  await storage.init();
  const peer = service();
  await peer.init();
  const item = await sample('late-recovered');
  const key = item.release.objectKey;
  const lockKey = 'metadata/locks/' + packageScope(key) + '.json';

  storage.leaseMs = 200;
  storage.cleanupRetryDelayMs = 40;
  peer.uploadOrphanGraceMs = 30;
  peer.cleanupRetryDelayMs = 40;

  const uploadStarted = Promise.withResolvers();
  const resumeUpload = Promise.withResolvers();
  let pausedUpload = false;
  replace(t, minio, 'fPutObject', (write) => async (bucket, objectKey, file, meta) => {
    if (objectKey === key && !pausedUpload) {
      pausedUpload = true;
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
  let publishingSettled = false;
  publishing.then(() => { publishingSettled = true; }, () => { publishingSettled = true; });
  await Promise.race([uploadStarted.promise, publishing.then(() => assert.fail('upload never started'))]);
  const lease = JSON.parse(String(minio.objects.get(lockKey)));
  oldOwner = lease.owner;
  assert.ok(oldOwner);
  failOldRenewal = true;
  minio.objects.set(lockKey, Buffer.from(JSON.stringify({ ...lease, until: Date.now() - 1 })));
  await sleep(420);
  assert.equal(publishingSettled, false, '慢上传应仍停留在 fPutObject 中');
  assert.equal(await get(key), undefined, 'MinIO 多分片上传完成前对象不可见');

  assert.equal(await peer.retryPackageCleanup(), 1);
  const afterPeer = await peer.readManifest();
  assert.equal(afterPeer.releases.length, 0);
  assert.equal(afterPeer.pendingPackages.length, 1);
  assert.equal(afterPeer.pendingPackages[0].action, 'upload');
  assert.equal(typeof afterPeer.pendingPackages[0].absentSince, 'number');
  await waitFor(async () => (await peer.readManifest()).pendingPackages === undefined,
    '接管方在宽限期满后遗忘旧 upload 票据');
  assert.equal(await get(key), undefined, '旧票据被遗忘时迟到对象尚未可见');

  let ticketAtDelete = null;
  let deleteCalls = 0;
  replace(t, storage, 'deletePackage', (remove) => async (target) => {
    if (target === key) {
      deleteCalls++;
      const current = await storage.readManifest();
      ticketAtDelete = current.pendingPackages?.find((entry) => entry.objectKey === key) ?? null;
      assert.equal(current.releases.some((release) => release.objectKey === key), false,
        '删除前二次确认：不得存在任何引用该对象的合法版本');
    }
    return remove(target);
  });

  let inRecovery = false;
  let recoveryReads = 0;
  replace(t, storage, 'recoverFailedPublish', (recover) => async (...args) => {
    inRecovery = true;
    return recover(...args);
  });
  replace(t, storage, 'readManifest', (read) => async (...args) => {
    if (inRecovery && recoveryReads++ === 0) throw fault('ECONNRESET');
    return read(...args);
  });

  resumeUpload.resolve();
  let rejection;
  try {
    await publishing;
  } catch (error) {
    rejection = error;
  }
  assert.ok(rejection, '旧上传者在票据被遗忘后必须提交失败');
  assert.equal(rejection.name, 'StorageFailure');
  assert.ok(recoveryReads >= 1, '补偿首读清单的瞬态失败必须已注入并被消费');

  assert.equal(await get(key) !== undefined, true, '迟到上传对象此刻已真实落盘');
  const orphaned = await peer.readManifest();
  assert.equal(orphaned.pendingPackages, undefined, '此刻清单中旧票据确实已被接管方遗忘');
  assert.equal(deleteCalls, 0, '补偿首读失败阶段绝不删除对象');

  // 即使期间有无关 id 的按需清理调用，也不得错误取消后台恢复队列的定时重试。
  assert.equal(await storage.retryPackageCleanup('unrelated-release-id'), 0);

  await waitFor(async () => {
    const manifest = await storage.readManifest();
    return (await get(key)) === undefined && manifest.pendingPackages === undefined;
  }, '后台恢复队列重新登记票据并回收迟到对象');
  assert.equal(deleteCalls, 1, '迟到对象应被精确删除一次');
  assert.ok(ticketAtDelete, '删除前清单必须存在按原票据重新登记的清理票据');
  assert.equal(ticketAtDelete.id, item.release.id, '重新登记的票据必须保持原 ticket 身份');
  assert.equal(ticketAtDelete.sha256, item.release.sha256);
  assert.equal(ticketAtDelete.action, 'withdraw', '删除前必须已通过 upload 栅栏切换为 withdraw，阻断迟到提交');

  // 模拟服务重启：冷启动新实例再次执行对账清理，确认无残留对象与票据。
  const restarted = service();
  await restarted.init();
  await restarted.retryPackageCleanup();
  const final = await restarted.readManifest();
  assert.equal(final.releases.length, 0, '不能留下引用已删除对象的正式版本');
  assert.equal(final.pendingPackages, undefined, '最终清单不得残留任何清理票据');
  assert.equal(minio.objects.has(key), false, '迟到上传对象必须从桶中删除');

  await sleep(160);
  assert.equal(deleteCalls, 1, '票据消费后不得继续重试或重复删除');
});

/**
 * FIX-26 安全边界：补偿首读失败时，若版本实际上已在提交阶段落盘并引用该对象，后台恢复队列必须经 ensureUploadTicket 识别「已被引用」
 * 而只结束追踪、绝不删除仍被正式版本引用的安装包，也不得写入幽灵票据。
 */
test('FIX-26 recovery queue never deletes an object referenced by a release that committed before the compensation read failed', async (t) => {
  const { storage, minio, sample, get } = await fixture(t, 'minio');
  await storage.init();
  storage.cleanupRetryDelayMs = 50;
  const item = await sample('committed-late');
  const key = item.release.objectKey;

  let failCompensationRead = false;
  let writeCalls = 0;
  replace(t, storage, 'writeManifest', (write) => async (manifest) => {
    writeCalls++;
    const commitsRelease = manifest.releases.some((release) => release.id === item.release.id);
    await write(manifest);
    if (commitsRelease) {
      failCompensationRead = true;
      throw fault('ETIMEDOUT');
    }
  });
  replace(t, storage, 'readManifest', (read) => async () => {
    if (failCompensationRead) {
      failCompensationRead = false;
      throw fault('ETIMEDOUT');
    }
    return read();
  });
  let deleteCalls = 0;
  replace(t, storage, 'deletePackage', (remove) => async (target) => {
    deleteCalls++;
    return remove(target);
  });

  await assert.rejects(storage.publishRelease(item.release, item.file, 'application/octet-stream'));
  assert.equal(failCompensationRead, false, '补偿首读清单的瞬态失败必须已被消费');
  const committed = await storage.readManifest();
  assert.deepEqual(committed.releases.map((release) => release.id), [item.release.id], '提交实际已成功落盘');
  assert.equal(committed.pendingPackages, undefined, '提交已消费 upload 票据');
  const writesAfterPublish = writeCalls;
  assert.equal(writesAfterPublish, 2, '票据预登记与正式提交各写入一次清单');

  await sleep(240);
  assert.equal(deleteCalls, 0, '已被正式版本引用的对象绝不能被恢复队列误删');
  assert.equal(writeCalls, writesAfterPublish, '识别「已被引用」后不得改写清单重新登记幽灵票据');
  const final = await storage.readManifest();
  assert.deepEqual(final.releases.map((release) => release.id), [item.release.id]);
  assert.equal(final.pendingPackages, undefined);
  assert.deepEqual(await get(key), item.bytes, '正式发布的安装包字节必须完整保留');
  assert.equal(minio.objects.has(key), true);
});

/**
 * FIX-26 竞态边界：当 `retryPackageCleanup` 快照仍含原票据（或已栅栏切换为 `withdraw`），但取得 `packageScope` 锁前对端刚好遗忘该票据时，
 * 处于恢复队列中的已结束上传仍必须经 `reclaimEndedUpload` 重新登记并回收迟到对象，不能误判 `'done'` 丢弃票据。
 */
test('FIX-26 retryPackageCleanup reclaims an ended upload even if a peer forgets the ticket between snapshot and guard', async (t) => {
  const { storage, service, minio, sample, get } = await fixture(t, 'minio');
  await storage.init();
  const peer = service();
  await peer.init();
  const item = await sample('snapshot-race');
  const key = item.release.objectKey;

  storage.cleanupRetryDelayMs = 60_000;
  let failRead = false;
  replace(t, storage, 'uploadPackage', (upload) => async (...args) => {
    await upload(...args);
    failRead = true;
    throw fault('ETIMEDOUT');
  });
  replace(t, storage, 'readManifest', (read) => async () => {
    if (failRead) {
      failRead = false;
      throw fault('ECONNRESET');
    }
    return read();
  });

  await assert.rejects(storage.publishRelease(item.release, item.file, 'application/octet-stream'));
  assert.ok(await get(key), '上传对象已落盘');
  assert.equal((await peer.readManifest()).pendingPackages?.length, 1, '此时清单中尚有 upload 票据');

  // 在 retryPackageCleanup 读取完快照后、进入 packageScope 清理前，模拟对端把票据从清单中遗忘。
  let droppedOnce = false;
  replace(t, storage, 'guarded', (guarded) => async (scope, task, ...rest) => {
    if (!droppedOnce && scope === packageScope(key)) {
      droppedOnce = true;
      await peer.mutateManifest((manifest) => {
        delete manifest.pendingPackages;
        return { result: true };
      });
    }
    return guarded(scope, task, ...rest);
  });

  assert.equal(await storage.retryPackageCleanup(), 0);
  assert.equal(droppedOnce, true);
  assert.equal(await get(key), undefined, '即使快照后票据被对端遗忘，reclaimEndedUpload 仍必须重新登记并回收对象');
  assert.equal((await peer.readManifest()).pendingPackages, undefined);
  assert.equal(minio.objects.has(key), false);
});
