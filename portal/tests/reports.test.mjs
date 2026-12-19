/**
 * 模块职责：用户问题反馈与诊断日志子系统（`StorageService` + `reports.ts`）的崩溃前滚恢复、中断 PATCH 自动修复、两阶段墓碑删除防复活、读写互斥可见性及 1,000 条列表上限防旧记录丢失集成测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`；在 `local` 与 `minio` 双驱动模式下覆盖 HTTP 路由与底层存储对账全链路。
 * 核心约束：
 *   1. 隐私脱敏断言：验证 `metadata/reports-index.json` 与列表接口响应中绝对不包含 `deviceInfo`、`clientIp` 与原始 `logs` 正文。
 *   2. 1,000 条索引截断不丢详情：当累计详情超过 1,000 条时，列表仅投影最新 1,000 条，但更早的详情文件依然可读且其记录码仍受 `hasReport` 保护不被重分配。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import { fixture, fault, replace, reportsKey, detail } from './fixtures.mjs';

const payload = { issueType: 'feedback', description: 'synthetic', logs: [{ message: 'not-in-index' }] };
/** 通过公开 `POST /api/reports` 提交一条合成问题单并校验返回 6 位标准记录码 */
const create = async (api) => {
  const submitted = await api('/reports', 'POST', payload);
  assert.equal(submitted.status, 201);
  assert.match(submitted.body.code, /^NW-[A-Z0-9]{6}$/);
  return submitted.body.code;
};
const route = (code) => '/admin/reports/' + code;

for (const driver of ['local', 'minio']) {
  test(driver + ' P2 startup repairs missing and stale summaries from committed details', async (t) => {
    const { storage, service, get } = await fixture(t, driver);
    await storage.init();
    await storage.writeReportDetail(detail('QA-1'));
    await storage.writeReportsIndex([detail('QA-1')]);
    await storage.writeReportDetail({ ...detail('QA-1', 'resolved'), adminNote: 'handled' });
    await storage.writeReportDetail(detail('QA-2'));
    const cold = service();
    await cold.init();
    const index = await cold.readReportsIndex();
    assert.equal(index.length, 2);
    assert.equal(index.find((item) => item.code === 'QA-1').status, 'resolved');
    assert.equal(index.find((item) => item.code === 'QA-1').adminNote, 'handled');
    assert.equal((await cold.readReportDetail('QA-1')).status, 'resolved');
    assert.doesNotMatch(String(await get(reportsKey)), /deviceInfo|clientIp|192\.0\.2\.1|"logs"/);
  });

  test(driver + ' P2 HTTP interrupted PATCH is repaired before the next list or detail read', async (t) => {
    const { http, storage } = await fixture(t, driver);
    const api = await http();
    const code = await create(api);
    const restore = replace(t, storage, 'writeReportsIndex', () => async () => { throw fault(); });
    const failed = await api(route(code), 'PATCH', { status: 'resolved', adminNote: 'done' });
    assert.equal(failed.status, 503);
    assert.doesNotMatch(JSON.stringify(failed.body), /sample-secret/);
    assert.equal((await api('/admin/reports')).status, 503);
    assert.equal((await api(route(code))).status, 503);
    restore();
    const summary = (await api('/admin/reports?status=resolved')).body.reports[0];
    const { report } = (await api(route(code))).body;
    assert.equal(summary.code, code);
    assert.equal(summary.status, 'resolved');
    assert.equal(report.status, summary.status);
    assert.equal(report.adminNote, summary.adminNote);
    assert.equal(report.updatedAt, summary.updatedAt);
    assert.equal(report.logs[0].message, 'not-in-index');
    assert.equal(summary.logs, undefined);
  });

  test(driver + ' P2 an interrupted DELETE cannot reappear after restart, even when cleanup still fails', async (t) => {
    const { http, service, get, local, minio } = await fixture(t, driver);
    const api = await http();
    const code = await create(api);
    const other = await create(api);
    const key = 'reports/' + code + '.json';
    const keep = await get('reports/' + other + '.json');
    let fail = true;
    if (driver === 'local') {
      replace(t, fs, 'unlink', (unlink) => async (name) => {
        if (fail && name === local(key)) throw fault('EACCES');
        return unlink(name);
      });
    } else {
      minio.before = (op, name) => { if (fail && op === 'remove' && name === key) throw fault('AccessDenied'); };
    }
    const failed = await api(route(code), 'DELETE');
    assert.equal(failed.status, 503);
    assert.equal(failed.body.cleanupPending, true);
    assert.deepEqual(JSON.parse(String(await get(key))), { _deleted: true, code });
    const cold = service();
    await cold.init();
    assert.equal(cold.getInfo().pendingReportCleanup, 1);
    assert.equal(await cold.readReportDetail(code), null);
    assert.deepEqual((await cold.readReportsIndex()).map((item) => item.code), [other]);
    assert.equal((await api(route(code))).status, 404);
    assert.deepEqual((await api('/admin/reports')).body.reports.map((item) => item.code), [other]);
    assert.deepEqual(await get('reports/' + other + '.json'), keep);
    fail = false;
    assert.equal((await api(route(code), 'DELETE')).status, 200);
    assert.equal(await get(key), undefined);
    assert.equal((await api('/health')).body.storage.pendingReportCleanup, 0);
    assert.equal((await api(route(other), 'DELETE')).status, 200);
    assert.deepEqual((await api('/admin/reports')).body.reports, []);
  });

  test(driver + ' death between deletion marker and index commit rolls forward from durable intent', async (t) => {
    const { http, storage, service, get } = await fixture(t, driver);
    const api = await http();
    const code = await create(api);
    const restore = replace(t, storage, 'writeReportsIndex', () => async () => { throw fault(); });
    assert.equal((await api(route(code), 'DELETE')).status, 503);
    assert.ok(String(await get(reportsKey)).includes(code));
    restore();
    const cold = service();
    await cold.init();
    assert.deepEqual(await cold.readReportsIndex(), []);
    assert.equal(await cold.readReportDetail(code), null);
    assert.equal(await get('reports/' + code + '.json'), undefined);
  });

  test(driver + ' storage errors before detail or tombstone commit leave both prior views intact', async (t) => {
    const { http, storage, get } = await fixture(t, driver);
    const api = await http();
    const code = await create(api);
    const key = 'reports/' + code + '.json';
    const before = [await get(reportsKey), await get(key)];
    const restore = replace(t, storage, 'writeJson', (write) => async (name, value) => {
      if (name === key) throw fault();
      return write(name, value);
    });
    assert.equal((await api(route(code), 'PATCH', { status: 'resolved' })).status, 503);
    assert.equal((await api(route(code), 'DELETE')).status, 503);
    restore();
    assert.deepEqual([await get(reportsKey), await get(key)], before);
    assert.equal((await api(route(code))).body.report.status, 'open');
    assert.equal((await api(route(code + '%21'), 'DELETE')).status, 404);
    assert.equal((await api(route(code + '%20'), 'DELETE')).status, 404);
    assert.deepEqual(await get(key), before[1]);
  });
}

/** 验证写操作尚未完成索引更新前并发读者在锁外排队不观察到半提交状态，且高并发提交分配的记录码互不冲突 */
test('readers do not see partial commits and concurrent report submissions retain all distinct codes', async (t) => {
  const { http, storage } = await fixture(t, 'minio');
  const api = await http();
  const codes = await Promise.all(Array.from({ length: 8 }, () => create(api)));
  assert.equal(new Set(codes).size, 8);
  const started = Promise.withResolvers();
  const resume = Promise.withResolvers();
  replace(t, storage, 'writeReportsIndex', (write) => async (index) => {
    started.resolve();
    await resume.promise;
    return write(index);
  });
  const patch = api(route(codes[0]), 'PATCH', { status: 'resolved' });
  await started.promise;
  let seen = false;
  const read = api('/admin/reports').then((view) => { seen = true; return view; });
  await new Promise((resolve) => setTimeout(resolve, 25));
  assert.equal(seen, false);
  resume.resolve();
  assert.equal((await patch).status, 200);
  const reports = (await read).body.reports;
  assert.deepEqual(new Set(reports.map((item) => item.code)), new Set(codes));
  assert.equal(reports.find((item) => item.code === codes[0]).status, 'resolved');
});

/** 验证 1,000 条摘要列表截断上限不会销毁更早的底层详情文件，亦不会释放旧记录码供新报告复用 */
test('the 1,000 summary limit never destroys details or releases older codes for reuse', async (t) => {
  const { put, storage } = await fixture(t, 'minio');
  for (let i = 0; i < 1005; i++) {
    const record = { ...detail('QA-' + i), createdAt: new Date(i * 1000).toISOString() };
    await put('reports/' + record.code + '.json', JSON.stringify(record));
  }
  await storage.init();
  const listed = await storage.readReportsIndex();
  assert.equal(listed.length, 1000);
  assert.equal(listed[0].code, 'QA-1004');
  assert.equal(listed.at(-1).code, 'QA-5');
  assert.equal(await storage.hasReport('QA-0'), true);
  assert.equal((await storage.readReportDetail('QA-0')).code, 'QA-0');
});

for (const driver of ['local', 'minio']) {
  test(driver + ' pending tombstones are exposed in list API, auto-reconcile on next lock, and treat 404 as idempotent', async (t) => {
    const oldCap = process.env.REPORT_CAPACITY;
    t.after(() => {
      if (oldCap === undefined) delete process.env.REPORT_CAPACITY;
      else process.env.REPORT_CAPACITY = oldCap;
    });
    process.env.REPORT_CAPACITY = '2';

    const { http, get, remove, local, minio } = await fixture(t, driver);
    const api = await http();
    const first = await create(api);
    const second = await create(api);
    assert.equal((await api('/reports', 'POST', payload)).status, 503);

    const firstKey = 'reports/' + first + '.json';
    let failRemove = true;
    if (driver === 'local') {
      replace(t, fs, 'unlink', (unlink) => async (name) => {
        if (failRemove && name === local(firstKey)) throw fault('EACCES');
        return unlink(name);
      });
    } else {
      minio.before = (op, name) => {
        if (failRemove && op === 'remove' && name === firstKey) throw fault('ECONNRESET');
      };
    }

    const delFailed = await api(route(first), 'DELETE');
    assert.equal(delFailed.status, 503);
    assert.equal(delFailed.body.cleanupPending, true);

    const whilePending = await api('/admin/reports');
    assert.equal(whilePending.status, 200);
    assert.deepEqual(whilePending.body.pendingCleanup, [first]);
    assert.deepEqual(whilePending.body.reports.map((item) => item.code), [second]);
    // Tombstone still occupies capacity while unremoved.
    assert.equal((await api('/reports', 'POST', payload)).status, 503);

    // Once storage recovers, the next lock acquisition automatically removes the tombstone and frees capacity.
    failRemove = false;
    const admitted = await create(api);
    assert.ok(admitted);
    assert.equal(await get(firstKey), undefined);
    const afterAutoClean = await api('/admin/reports');
    assert.deepEqual(afterAutoClean.body.pendingCleanup, []);

    // Also verify 404 / already-removed object is treated as idempotent success on next lock acquisition.
    failRemove = true;
    const secondKey = 'reports/' + second + '.json';
    if (driver === 'local') {
      replace(t, fs, 'unlink', (unlink) => async (name) => {
        if (failRemove && name === local(secondKey)) throw fault('EACCES');
        return unlink(name);
      });
    } else {
      minio.before = (op, name) => {
        if (failRemove && op === 'remove' && name === secondKey) throw fault('ECONNRESET');
      };
    }
    assert.equal((await api(route(second), 'DELETE')).status, 503);
    failRemove = false;
    await remove(secondKey);
    const afterMissingClean = await api('/admin/reports');
    assert.equal(afterMissingClean.status, 200);
    assert.deepEqual(afterMissingClean.body.pendingCleanup, []);
    assert.equal((await api('/health')).body.storage.pendingReportCleanup, 0);
  });
}

/** 验证超出 1,000 条索引窗口时管理端按 `NW-XXXXXX` 搜索可直达回退查询，且删除窗口内记录时自动回填旧记录 */
test('NW-XXXXXX search falls back beyond the 1,000-row index and deleting indexed rows backfills older reports', async (t) => {
  const { put, http } = await fixture(t, 'minio');
  const oldestCode = 'NW-234567';
  await put('reports/' + oldestCode + '.json', JSON.stringify({
    ...detail(oldestCode, 'resolved'),
    createdAt: new Date(0).toISOString(),
    adminNote: 'archived-fix'
  }));
  for (let i = 1; i <= 1001; i++) {
    const code = 'QA-' + i;
    await put('reports/' + code + '.json', JSON.stringify({
      ...detail(code),
      createdAt: new Date(i * 1000).toISOString()
    }));
  }
  const api = await http();
  const initialList = (await api('/admin/reports')).body.reports;
  assert.equal(initialList.length, 1000);
  assert.equal(initialList.some((item) => item.code === oldestCode), false);
  assert.equal(initialList.some((item) => item.code === 'QA-1'), false);

  // Case-insensitive NW-XXXXXX search finds the archived 1,002nd report without exposing logs/deviceInfo/clientIp.
  const searched = await api('/admin/reports?q=nw-234567');
  assert.equal(searched.status, 200);
  assert.equal(searched.body.reports.length, 1);
  assert.equal(searched.body.reports[0].code, oldestCode);
  assert.equal(searched.body.reports[0].adminNote, 'archived-fix');
  assert.equal(searched.body.reports[0].logs, undefined);
  assert.equal(searched.body.reports[0].deviceInfo, undefined);
  assert.equal(searched.body.reports[0].clientIp, undefined);
  assert.equal((await api('/admin/reports?q=nw-234567&status=open')).body.reports.length, 0);

  // Deleting from the top-1,000 window backfills QA-1 into slot 1,000.
  assert.equal((await api('/admin/reports/QA-1001', 'DELETE')).status, 200);
  const backfilled = (await api('/admin/reports')).body.reports;
  assert.equal(backfilled.length, 1000);
  assert.equal(backfilled.at(-1).code, 'QA-1');
});
