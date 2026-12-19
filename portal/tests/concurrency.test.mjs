/**
 * 模块职责：跨进程并发写冲突重试、上传进程猝死孤儿包回收、大包校验期间清单非阻塞读写、传输超时防重复重放以及 MinIO 租约过期防迟到覆盖写的并发安全测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`、`minioLoopback.mjs` 并通过 `fork` 驱动 `writer-child.mjs` 独立子进程；由 `node --import tsx --test` 执行。
 * 核心约束：验证 `local`（目录锁）与 `minio`（ETag CAS + 分布式租约锁）在真实多进程竞争与网络延迟/崩溃条件下均满足严格可串行化与无数据丢失不变量。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import { fork } from 'node:child_process';
import { once } from 'node:events';
import { StorageService, detail, fixture, manifestKey, replace, fault } from './fixtures.mjs';
import { minioLoopback } from './minioLoopback.mjs';

const dist = process.env.PORTAL_TEST_DIST === '1';
const { minioGuard, localGuard } = await import(dist ? '../dist/server/storageLocks.js' : '../server/storageLocks.ts');

const publish = (store, item) => store.publishRelease(item.release, item.file, 'application/octet-stream');

/** 启动受控 `writer-child.mjs` 子进程并返回带 IPC 阶段同步等待与自动回收钩子的句柄 */
function writer(t, dir, code, mode = 'write') {
  const child = fork(new URL('./writer-child.mjs', import.meta.url), [dir, code, mode], {
    execArgv: ['--import', 'tsx'], windowsHide: true, timeout: 15_000,
    stdio: ['ignore', 'ignore', 'ignore', 'ipc'],
    env: { ...process.env, PORTAL_WRITER_FIXTURE: dir }
  });
  const exit = once(child, 'exit').then(([status]) => status);
  t.after(async () => {
    if (child.exitCode === null && !child.signalCode) child.kill();
    await exit;
  });
  return {
    exit,
    send: (message) => child.send(message),
    async wait(phase) {
      const result = await Promise.race([
        once(child, 'message').then(([value]) => value),
        exit.then((status) => 'exit ' + status)
      ]);
      assert.equal(result, phase);
    }
  };
}

for (const driver of ['local', 'minio']) {
  test(driver + ' independent writers retain both increments, articles and report details', async (t) => {
    const { dir, sample } = await fixture(t, driver);
    const minio = driver === 'minio' ? await minioLoopback(t) : null;
    const storage = new StorageService();
    await storage.init();
    const item = await sample();
    await publish(storage, item);
    const codes = ['NW-WORKER1', 'NW-WORKER2'];
    const workers = codes.map((id) => writer(t, dir, id));
    await Promise.all(workers.map((worker) => worker.wait('ready')));
    const reading = minio ? Promise.all(workers.map((worker) => worker.wait('read'))) : null;
    for (const worker of workers) worker.send('write');
    if (reading) {
      await reading;
      for (const worker of workers) worker.send('commit');
    }
    assert.deepEqual(await Promise.all(workers.map((worker) => worker.exit)), [0, 0]);
    const manifest = await storage.readManifest();
    assert.equal(manifest.releases[0].downloads, 2);
    assert.deepEqual(manifest.articles.map((item) => item.id).filter((id) => codes.includes(id)).sort(), codes);
    await storage.withReportsLock(async () => {
      assert.equal(storage.storedReportCount, 2);
      assert.deepEqual((await storage.readReportsIndex()).map((item) => item.code).sort(), codes);
    });
    if (minio) {
      assert.equal(minio.seen.conflicts, 1);
      assert.ok(minio.seen.created && minio.seen.replaced);
    }
  });

  test(driver + ' process death after upload leaves no release and recovery reclaims only the abandoned object', async (t) => {
    const { dir, sample, get } = await fixture(t, driver);
    const minio = driver === 'minio' ? await minioLoopback(t) : null;
    const storage = new StorageService();
    await storage.init();
    const item = await sample();
    const actor = writer(t, dir, 'NW-CRASH', 'crash');
    await actor.wait('ready');
    actor.send({ file: item.file, release: item.release });
    assert.equal(await actor.exit, 74);
    const key = item.release.objectKey;
    const read = () => minio ? minio.objects.get(key) : get(key);
    assert.deepEqual(await read(), item.bytes);
    const restarted = new StorageService();
    await restarted.init();
    if (minio) {
      // A crashed remote owner is indistinguishable from a live uploader until its lease expires.
      assert.deepEqual(await read(), item.bytes);
      const locks = [...minio.objects.keys()].filter((name) => name.startsWith('metadata/locks/package-'));
      assert.equal(locks.length, 1);
      const lease = JSON.parse(String(minio.objects.get(locks[0])));
      minio.objects.set(locks[0], Buffer.from(JSON.stringify({ ...lease, until: Date.now() - 1 })));
      await restarted.retryPackageCleanup();
    }
    const recovered = await restarted.readManifest();
    assert.equal(recovered.releases.length, 0);
    assert.equal(recovered.pendingPackages, undefined);
    assert.equal(await read(), undefined);
  });

  test(driver + ' stalled upload and verification allow downloads, other metadata changes and cold startup', async (t) => {
    const { storage, http, sample, service, get } = await fixture(t, driver);
    replace(t, storage, 'shouldProxyDownload', () => () => driver === 'minio');
    const api = await http();
    const old = await sample('old');
    const next = await sample('new');
    await publish(storage, old);
    const started = Promise.withResolvers();
    const resume = Promise.withResolvers();
    replace(t, storage, 'packageDigest', (digest) => async (key) => {
      if (key === next.release.objectKey && await get(key)) {
        started.resolve();
        await resume.promise;
      }
      return digest(key);
    });
    const pending = publish(storage, next);
    try {
      await Promise.race([started.promise, pending.then(() => assert.fail('verification not reached'))]);
      const cold = service();
      await cold.init();
      assert.equal((await cold.readManifest()).pendingPackages.length, 1);
      assert.deepEqual(await get(next.release.objectKey), next.bytes);
      const response = await api('/releases/' + old.release.id + '/download');
      assert.equal(response.status, driver === 'local' ? 302 : 200);
      if (driver === 'minio') assert.deepEqual(response.body, old.bytes);
      const article = await api('/admin/articles', 'POST', { title: 'concurrent edit' });
      assert.equal(article.status, 201);
      assert.equal((await api('/releases')).body.latest.android.id, old.release.id);
    } finally {
      resume.resolve();
      await pending;
    }
    const fresh = await storage.readManifest();
    assert.equal(fresh.pendingPackages, undefined);
    assert.equal(fresh.releases[0].id, next.release.id);
    assert.equal(fresh.releases[1].downloads, 1);
    assert.equal(fresh.articles[0].title, 'concurrent edit');
  });
}

/** 验证仅 ETag 条件冲突（412）触发自动重试，而提交结果未知的传输超时（ETIMEDOUT）绝不自动重放副作用 */
test('a conditional rejection is retried, transport failures and unknown commit states are not replayed', async (t) => {
  const { storage, minio } = await fixture(t, 'minio');
  await storage.init();
  let calls = 0;
  minio.after = (op, key) => { if (op === 'write' && key === manifestKey) throw fault('ETIMEDOUT'); };
  await assert.rejects(storage.mutateManifest((manifest) => {
    calls++;
    manifest.articles.push({ id: 'once' });
    return { result: true };
  }));
  assert.equal(calls, 1);
  assert.equal((await storage.readManifest()).articles.filter((item) => item.id === 'once').length, 1);
});

/** 验证即使报告详情 PUT 在网络途中延迟至分布式锁租约过期之后，底层 ETag 条件写仍能阻止其覆盖新持有者的编辑 */
test('a delayed report PUT cannot replace a newer edit after its guard has expired', async (t) => {
  const { storage, service, minio } = await fixture(t, 'minio');
  await storage.init();
  const peer = service();
  await peer.init();
  const initial = detail('NW-DELAY');
  await storage.withReportsLock(() => storage.saveReport(initial, []));
  const entered = Promise.withResolvers();
  const resume = Promise.withResolvers();
  let delay = true;
  replace(t, minio, 'makeRequestAsyncOmit', (put) => async (request, bytes) => {
    if (delay && request.objectName === 'reports/NW-DELAY.json') {
      delay = false;
      entered.resolve();
      await resume.promise;
    }
    return put(request, bytes);
  });
  const write = (store, note) => store.withReportsLock(async () => {
    const index = await store.readReportsIndex();
    await store.saveReport({ ...initial, adminNote: note }, index);
  });
  const late = write(storage, 'late');
  await Promise.race([entered.promise, late.then(() => assert.fail('detail PUT not reached'))]);
  const lock = 'metadata/locks/reports.json';
  const old = JSON.parse(String(minio.objects.get(lock)));
  minio.objects.set(lock, Buffer.from(JSON.stringify({ ...old, until: Date.now() - 1 })));
  try {
    await write(peer, 'new');
  } finally {
    resume.resolve();
    await assert.rejects(late);
  }
  await peer.withReportsLock(async () => {
    assert.equal((await peer.readReportDetail(initial.code)).adminNote, 'new');
    assert.equal((await peer.readReportsIndex())[0].adminNote, 'new');
    assert.equal(peer.storedReportCount, 1);
  });
});

/** 验证新实例冷启动时会等待前序中断写者的远端租约到期，随后接管锁并自动修复缺失的报告索引项 */
test('startup waits for an interrupted remote report writer, then repairs its missing index entry', async (t) => {
  const { storage, service, put } = await fixture(t, 'minio');
  await storage.init();
  await put('reports/NW-STAGED.json', JSON.stringify(detail('NW-STAGED')));
  await put('metadata/reports-state.json', JSON.stringify({ dirty: true }));
  const until = Date.now() + 120;
  await put('metadata/locks/reports.json', JSON.stringify({ owner: 'stopped', until }));
  const cold = service();
  await cold.init();
  assert.ok(Date.now() >= until);
  assert.equal((await cold.readReportsIndex())[0].code, 'NW-STAGED');
  assert.equal(cold.storedReportCount, 1);
});

for (const driver of ['local', 'minio']) {
  test(driver + ' /api/health is lock-free, performs zero storage writes, and does not block on active reports lock', async (t) => {
    const { storage, http, minio, dir } = await fixture(t, driver);
    const api = await http();

    let writes = 0;
    if (driver === 'minio') {
      replace(t, minio, 'makeRequestAsyncOmit', (orig) => async (...args) => { writes++; return orig(...args); });
      replace(t, minio, 'putObject', (orig) => async (...args) => { writes++; return orig(...args); });
      replace(t, minio, 'removeObject', (orig) => async (...args) => { writes++; return orig(...args); });
    }

    const lockHeld = Promise.withResolvers();
    const releaseLock = Promise.withResolvers();
    const lockedTask = storage.withReportsLock(async () => {
      lockHeld.resolve();
      await releaseLock.promise;
    });
    await lockHeld.promise;

    const writesBeforeHealth = writes;
    const health = await api('/health');
    assert.equal(health.status, 200);
    assert.equal(health.body.ok, true);
    if (driver === 'minio') {
      assert.equal(writes, writesBeforeHealth);
    }

    releaseLock.resolve();
    await lockedTask;

    if (driver === 'local') {
      let lockEntries = [];
      try { lockEntries = await fs.readdir(path.join(dir, '.portal-locks')); } catch {}
      assert.deepEqual(lockEntries, []);
      replace(t, fs, 'mkdir', (orig) => async (target, ...rest) => {
        if (String(target).includes('.portal-locks')) writes++;
        return orig(target, ...rest);
      });
      assert.equal((await api('/health')).status, 200);
      assert.equal(writes, 0);
    }
  });
}

/** 验证 `minioGuard` 在单次瞬态网络续期失败时保持剩余有效租约并快速重试，而遭遇 412 冲突或超期时立即置零熔断 */
test('minioGuard survives transient renewal failure via fast retry and trips on 412 or lease expiry', async (t) => {
  const { minio } = await fixture(t, 'minio');
  const bucket = process.env.MINIO_BUCKET;
  let transientFailures = 1;
  let renewAttempts = 0;
  const origPut = minio.makeRequestAsyncOmit.bind(minio);
  minio.makeRequestAsyncOmit = async (req, data) => {
    if (req.objectName === 'metadata/locks/pkg.json' && req.headers['if-match']) {
      renewAttempts++;
      if (transientFailures > 0) {
        transientFailures--;
        throw fault('ECONNRESET');
      }
    }
    return origPut(req, data);
  };

  const guard = await minioGuard(minio, bucket, 'pkg', 360);
  assert.ok(guard);
  await new Promise((resolve) => setTimeout(resolve, 220));
  assert.ok(renewAttempts >= 2);
  // Lease remained valid across transient renewal error and succeeded on fast retry.
  assert.doesNotThrow(() => guard.check());
  await guard.release();

  // Now verify 412 PreconditionFailed (lease stolen) immediately zeroes `until` and trips `guard.check()`.
  const stolenGuard = await minioGuard(minio, bucket, 'stolen', 360);
  assert.ok(stolenGuard);
  minio.objects.set('metadata/locks/stolen.json', Buffer.from(JSON.stringify({
    owner: 'other-writer', until: Date.now() + 60_000
  })));
  await new Promise((resolve) => setTimeout(resolve, 180));
  assert.throws(() => stolenGuard.check(), /unavailable/);
  await stolenGuard.release();
});

/** 验证 `localGuard` 在容器重启低 PID 复用导致 `alive(pid)` 为真时仍可通过陈旧时间戳回退机制安全回收死锁 */
test('localGuard reclaims stale lock via timestamp fallback even when PID is reused and alive', async (t) => {
  const { dir } = await fixture(t, 'local');
  const lockDir = path.join(dir, '.portal-locks', 'reused-pid');
  const staleOwner = process.pid + '-00000000-0000-4000-8000-000000000000';
  await fs.mkdir(lockDir, { recursive: true });
  const marker = path.join(lockDir, staleOwner);
  await fs.writeFile(marker, '0');
  const past = new Date(Date.now() - 500);
  await fs.utimes(marker, past, past);

  // While staleMs (2000ms) has not elapsed, alive(process.pid) protects the lock.
  assert.equal(await localGuard(dir, 'reused-pid', 2000), null);

  // Once age >= staleMs (100ms), timestamp fallback reclaims the orphaned PID-reused lock.
  const acquired = await localGuard(dir, 'reused-pid', 100);
  assert.ok(acquired);
  await acquired.release();
});
