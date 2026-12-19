/**
 * 模块职责：`restart.test.mjs` 专用的独立子进程崩溃演练脚本，用于在权威详情文件或删除墓碑已提交、但派生索引 `writeReportsIndex` 尚未执行前通过 `process.exit(71)` 模拟进程非正常硬终止，以及在重启阶段验证恢复对账结果。
 * 调用链与依赖：由 `restart.test.mjs` 通过 `child_process.spawnSync` 拉起，导入 `fixtures.mjs` 中的 `StorageService` 与 `detail`。
 * 核心约束：
 *   1. 安全防误杀守卫：启动即强校验运行在主线程、`target` 为绝对路径且与 `PORTAL_CRASH_FIXTURE` 环境变量完全一致，确保 `process.exit(71)` 仅终止该受控测试子进程。
 *   2. 绕过一切进程内清理：直接将 `writeReportsIndex` 桩化为 `process.exit(71)`，使 `finally` 块与内存状态完全丢失，真实检验新进程 `store.init()` 从磁盘状态文件前滚恢复的能力。
 */
// Deliberately terminate only this isolated test process, after the authoritative file has been committed.
import assert from 'node:assert/strict';
import path from 'node:path';
import { StorageService, detail } from './fixtures.mjs';
import { isMainThread } from 'node:worker_threads';

const [target, step] = process.argv.slice(2);
assert.ok(isMainThread && target && path.isAbsolute(target));
assert.equal(process.env.PORTAL_CRASH_FIXTURE, target);
process.env.PORTAL_DATA_DIR = target;
process.env.STORAGE_DRIVER = 'local';
const store = new StorageService();
await store.init();
if (step === 'restore') {
  const rows = await store.readReportsIndex();
  assert.equal(rows.length, 1);
  assert.equal(rows[0].code, 'NW-REPLAY');
  assert.ok(await store.readReportDetail('NW-REPLAY'));
  assert.equal(store.storedReportCount, 1);
} else if (step === 'removed') {
  assert.deepEqual(await store.readReportsIndex(), []);
  assert.equal(await store.readReportDetail('NW-REPLAY'), null);
  assert.equal(store.storedReportCount, 0);
} else {
  assert.ok(step === 'insert' || step === 'delete');
  // No finally, shutdown handler, or state shared with the next reader can fix the index.
  store.writeReportsIndex = async () => process.exit(71);
  await store.withReportsLock(async () => {
    if (step === 'insert') await store.saveReport(detail('NW-REPLAY'), []);
    else await store.deleteReportDetail('NW-REPLAY');
  });
  assert.fail('commit point was not reached');
}
