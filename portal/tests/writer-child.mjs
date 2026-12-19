/**
 * 模块职责：`concurrency.test.mjs` 专用的多进程并发写者与上传中途崩溃子进程脚本，通过 IPC 消息栅栏精确编排跨进程 ETag CAS 读写冲突与孤儿安装包遗留场景。
 * 调用链与依赖：由 `concurrency.test.mjs` 通过 `child_process.fork` 启动，连接父进程提供的本地目录或 `minioLoopback` 回环端点。
 * 核心约束：
 *   1. 双模式栅栏控制：`crash` 模式在 `uploadPackage` 落盘后、清单提交前立即 `process.exit(74)` 模拟上传进程猝死；默认并发写模式通过 `pause('ready')` 与 `pause('read')` IPC 握手，迫使两个独立 OS 进程基于同一旧 ETag 并发提交清单与报告。
 *   2. 回环安全断言：MinIO 模式下强断言 `MINIO_ENDPOINT === '127.0.0.1'` 且禁用 SSL，杜绝子进程向外部网络发包。
 */
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { setTimeout as sleep } from 'node:timers/promises';
import { StorageService, detail } from './fixtures.mjs';

const [directory, id, mode] = process.argv.slice(2);
assert.equal(directory, process.env.PORTAL_DATA_DIR);
assert.equal(directory, process.env.PORTAL_WRITER_FIXTURE);
assert.equal(typeof process.send, 'function');
const remote = process.env.STORAGE_DRIVER === 'minio';
if (remote) {
  assert.equal(process.env.MINIO_ENDPOINT, '127.0.0.1');
  assert.equal(process.env.MINIO_USE_SSL, 'false');
}

const storage = new StorageService();
await storage.init();
/** 向父进程上报当前阶段信号并挂起等待父进程发送下一阶段放行指令 */
async function pause(phase) {
  const released = once(process, 'message');
  process.send(phase);
  await released;
}

if (mode === 'crash') {
  const upload = storage.uploadPackage.bind(storage);
  storage.uploadPackage = async (...args) => {
    await upload(...args);
    process.exit(74);
  };
  const input = once(process, 'message');
  process.send('ready');
  const [{ release, file }] = await input;
  await storage.publishRelease(release, file, 'application/octet-stream');
  assert.fail('upload should have terminated');
} else {
  await pause('ready');
  let first = true;
  await storage.mutateManifest(async (manifest) => {
    if (first) {
      first = false;
      if (remote) await pause('read');
      else await sleep(75);
    }
    manifest.releases[0].downloads += 1;
    manifest.articles.push({ id, title: 'fixture' });
    return { result: true };
  });
  await storage.withReportsLock(async () => {
    const reports = await storage.readReportsIndex();
    await storage.saveReport(detail(id), reports);
  });
}
process.disconnect();
