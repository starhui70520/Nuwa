/**
 * 模块职责：针对前端纯逻辑模块（`src/utils.ts`、`src/publicData.ts`、`src/adminApi.ts`）的单元测试套件，验证路由短链容错解码、公开接口故障隔离、管理端响应契约解码与文件选择器即时重置行为。
 * 调用链与依赖：由 `node --import tsx --test` 在 Node 环境下直接导入前端 TypeScript 模块执行，通过 `t.mock.method` 拦截全局 `fetch`。
 * 核心约束：确保前端在面对网关非 JSON 401/502/503、残缺 JSON、延迟清理 `cleanupPending` 以及损坏百分号书签时均按安全契约处理，不发生未捕获崩溃或敏感代理诊断泄露。
 */
import assert from 'node:assert/strict';
import test from 'node:test';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { readResearchSlug } from '../src/utils.ts';
import { loadPublic, parseArticles, parseReleases } from '../src/publicData.ts';
import { AdminError, adminRequest, readAdminResponse, reportAdminFailure, takeFile } from '../src/adminApi.ts';
import { PublicPortal, dedupePublicReleases } from '../src/components/PublicPortal.tsx';
import { resolvePatchedAdminNote } from '../src/components/AdminReportsTab.tsx';
import { createActionRunner } from '../src/components/useAdminActions.ts';

/** 验证研究文章 URL Slug 提取兼容空路径、历史链接、中文百分号编码、畸形编码与多余尾斜杠 */
test('research links support empty, old, percent-encoded and trailing-slash bookmarks', () => {
  for (const path of ['/research', '/research/', '/research/%EF', '/research///', '/other']) {
    assert.equal(readResearchSlug(path), '');
  }
  assert.equal(readResearchSlug('/research/garden/'), 'garden');
  assert.equal(readResearchSlug('/research/' + encodeURIComponent('研究一') + '/'), '研究一');
});

/** 验证文章接口 503 或损坏响应能与空数组明确区分，且不会连带阻断版本发布数据的正常解析 */
test('article response errors differ from an empty result and do not suppress release data', async (t) => {
  const signal = new AbortController().signal;
  let articles = new Response('gateway', { status: 503 });
  t.mock.method(globalThis, 'fetch', async (path) =>
    path === '/api/articles' ? articles : Response.json({ releases: [], latest: {} }));
  const [research, releases] = await Promise.allSettled([
    loadPublic('/api/articles', parseArticles, signal),
    loadPublic('/api/releases', parseReleases, signal)
  ]);
  assert.equal(research.status, 'rejected');
  assert.match(research.reason.message, /HTTP 503/);
  assert.equal(releases.status, 'fulfilled');
  articles = new Response('not json');
  await assert.rejects(loadPublic('/api/articles', parseArticles, signal), /数据不完整/);
  assert.throws(() => parseArticles({}), /数据不完整/);
  assert.deepEqual(parseArticles({ articles: [] }), []);
  const [legacy] = parseArticles({ articles: [{ id: 'legacy', title: 'study' }] });
  assert.equal(legacy.slug, 'legacy');
  assert.deepEqual(legacy.tags, []);
});

/** 验证管理端响应解码器能精确区分会话过期（401）、格式损坏、业务冲突、延迟清理（202/503）与成功完成（200/204） */
test('admin responses distinguish expired, malformed, rejected, deferred and completed actions', () => {
  const decode = (status, raw) => () => readAdminResponse(status, raw, 'ok');
  assert.throws(decode(401, '<html>'), (error) => error instanceof AdminError && error.status === 401);
  assert.throws(decode(502, 'gateway diagnostic'), /^Error: 请求失败（HTTP 502）/);
  assert.throws(decode(200, 'not-json'), /数据不完整/);
  assert.throws(decode(200, '{}'), /数据不完整/);
  assert.throws(decode(409, '{"error":"conflict"}'), /conflict/);
  for (const status of [202, 503]) {
    assert.throws(decode(status, '{"ok":true,"cleanupPending":true}'),
      (error) => error instanceof AdminError && error.cleanupPending);
  }
  assert.deepEqual(decode(200, '{"ok":true}')(), { ok: true });
  assert.deepEqual(readAdminResponse(204, ''), {});
});

/** 验证非 JSON 网关 401 仅触发一次会话过期回调，且底层网络异常被收敛为友好中文提示 */
test('failed CRUD expires once on a non-JSON 401 and limits network diagnostics to a friendly hint', async (t) => {
  const errors = [];
  let expired = 0;
  const fail = (reason) => reportAdminFailure(reason, () => expired++, (message) => errors.push(message));
  const fetch = t.mock.method(globalThis, 'fetch', async () => new Response('proxy', { status: 401 }));
  await adminRequest('articles', '', { method: 'POST', body: { title: 'A' } }).catch(fail);
  assert.equal(expired, 1);
  assert.deepEqual(errors, []);
  fetch.mock.mockImplementation(async () => { throw new Error('diagnostic'); });
  await adminRequest('ios', '', { method: 'PUT' }).catch(fail);
  assert.equal(expired, 1);
  assert.deepEqual(errors, ['请求失败，请检查网络后重试。']);
});

/** 验证 `takeFile` 读取文件后立即清空原生 input.value，支持连续重复选取同一文件名 */
test('file selection releases the native value immediately and permits choosing the same name again', () => {
  for (const name of ['cover.png', 'build.apk']) {
    const file = { name };
    const input = { value: name, files: [file] };
    for (let index = 0; index < 2; index++) {
      input.value = name;
      assert.equal(takeFile(input), file);
      assert.equal(input.value, '');
    }
  }
});

/** 验证公开下载门户展示 HarmonyOS 直装包下载、二维码按钮与跨平台同版本号更新日志（兼容商店链接为空或并存） */
test('PublicPortal surfaces HarmonyOS direct packages and deduplicates changelogs per platform and version', () => {
  const androidBuild = {
    id: 'and-1', platform: 'android', version: '0.2.0', versionCode: 20, fileName: 'nuwa.apk',
    objectKey: 'releases/android/0.2.0/and-1-nuwa.apk', fileSize: 2048, sha256: 'a'.repeat(64),
    changelog: 'Android release notes', isLatest: true, published: true, downloads: 3,
    createdAt: '2026-08-01T00:00:00.000Z'
  };
  const harmonyOld = {
    ...androidBuild, id: 'har-old', platform: 'harmony', fileName: 'nuwa-old.hap',
    objectKey: 'releases/harmony/0.2.0/har-old.hap', changelog: 'Harmony older build', isLatest: false
  };
  const harmonyLatest = {
    ...androidBuild, id: 'har-1', platform: 'harmony', fileName: 'nuwa.hap',
    objectKey: 'releases/harmony/0.2.0/har-1-nuwa.hap', changelog: 'Harmony NEXT direct package', isLatest: true
  };
  const deduped = dedupePublicReleases([androidBuild, harmonyOld, harmonyLatest]);
  assert.deepEqual(deduped.map((item) => item.id), ['and-1', 'har-1']);

  const htmlDirectOnly = renderToStaticMarkup(React.createElement(PublicPortal, {
    data: {
      latest: { android: null, harmony: harmonyLatest },
      releases: [harmonyLatest],
      ios: { status: 'coming_soon', url: '', note: 'iOS coming soon', updatedAt: '2026-08-01T00:00:00.000Z' },
      harmony: { status: 'coming_soon', url: '', note: '审核中', updatedAt: '2026-08-01T00:00:00.000Z' },
      storageDriver: 'minio'
    },
    loading: false,
    error: null,
    onRefresh: () => {},
    onOpenAdmin: () => {}
  }));
  assert.match(htmlDirectOnly, /下载 HarmonyOS 版 v0\.2\.0/);
  assert.match(htmlDirectOnly, /\/api\/releases\/har-1\/download/);
  assert.match(htmlDirectOnly, /Harmony NEXT direct package/);
  assert.doesNotMatch(htmlDirectOnly, /即将上架华为应用市场/);

  const htmlWithStore = renderToStaticMarkup(React.createElement(PublicPortal, {
    data: {
      latest: { android: androidBuild, harmony: harmonyLatest },
      releases: [androidBuild, harmonyLatest],
      ios: { status: 'coming_soon', url: '', note: '', updatedAt: '2026-08-01T00:00:00.000Z' },
      harmony: {
        status: 'appgallery', url: 'https://appgallery.huawei.com/app/C123',
        note: '双渠道分发', updatedAt: '2026-08-01T00:00:00.000Z'
      },
      storageDriver: 'minio'
    },
    loading: false,
    error: null,
    onRefresh: () => {},
    onOpenAdmin: () => {}
  }));
  assert.match(htmlWithStore, /\/api\/releases\/har-1\/download/);
  assert.match(htmlWithStore, /前往华为应用市场/);
});

/** 验证切换问题状态不会覆盖未保存的排查备注草稿，且管理动作调度器在令牌原地刷新取消后必清空 busy 键 */
test('dirty adminNote drafts survive status toggle and action runner clears busy keys on token abort', async () => {
  assert.equal(resolvePatchedAdminNote('unsaved draft', '', undefined, undefined), 'unsaved draft');
  assert.equal(resolvePatchedAdminNote('old saved', 'old saved', undefined, 'remote note'), 'remote note');
  assert.equal(resolvePatchedAdminNote('unsaved draft', '', 'saved now', 'saved now'), 'saved now');

  let currentBusy = new Set();
  const runner = createActionRunner((keys) => { currentBusy = keys; });
  const started = Promise.withResolvers();
  const task = runner.run('upload', {
    request: (signal) => new Promise((_, reject) => {
      started.resolve();
      signal.addEventListener('abort', () => reject(new Error('aborted')), { once: true });
    }),
    success: () => 'done'
  }, {
    onUnauthorized: () => {},
    onNotify: () => {},
    onRefresh: () => {}
  });
  await started.promise;
  assert.equal(currentBusy.has('upload'), true);
  runner.abortAll();
  assert.equal(currentBusy.size, 0);
  await task;
  assert.equal(currentBusy.size, 0);

  let ranAgain = false;
  await runner.run('upload', {
    request: async () => { ranAgain = true; return 'ok'; },
    success: () => 'ok'
  }, {
    onUnauthorized: () => {},
    onNotify: () => {},
    onRefresh: () => {}
  });
  assert.equal(ranAgain, true);
  assert.equal(currentBusy.size, 0);
});
