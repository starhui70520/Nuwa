/**
 * 模块职责：真实操作系统子进程硬崩溃（`process.exit(71)`）后的跨进程重启恢复集成测试，验证问题单新增提交与删除墓碑提交在未及写入派生索引即猝死时，新进程启动均能幂等前滚至一致状态。
 * 调用链与依赖：依赖 `fixtures.mjs` 创建隔离本地存储目录，通过 `spawnSync` 顺序拉起 `restart-child.mjs` 执行 `insert -> restore -> delete -> removed` 六阶段状态机校验。
 * 核心约束：证明持久化恢复完全依赖磁盘上的 `metadata/reports-state.json` 脏标记与 `reports/<CODE>.json` 权威文件/墓碑，不依赖任何进程内 `finally` 清理钩子或共享内存。
 */
import assert from 'node:assert/strict';
import test from 'node:test';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { fixture } from './fixtures.mjs';

/** 验证写进程在权威文件落盘后、索引落盘前硬退出（退出码 71），全新进程重启后能幂等前滚新增详情与墓碑删除 */
test('a fresh process replays committed details and deletions even if the writer exits before indexing', async t => {
  const { dir } = await fixture(t);
  const child = fileURLToPath(new URL('restart-child.mjs', import.meta.url));
  for (const [phase, expected] of [
    ['insert', 71], ['restore', 0], ['restore', 0], ['delete', 71], ['removed', 0], ['removed', 0]
  ]) {
    const result = spawnSync(process.execPath, ['--import', 'tsx', child, dir, phase], {
      windowsHide: true, timeout: 20_000, encoding: 'utf8',
      env: { ...process.env, PORTAL_CRASH_FIXTURE: dir }
    });
    assert.equal(result.status, expected, phase + ': ' + (result.error?.message || result.stderr));
  }
});
