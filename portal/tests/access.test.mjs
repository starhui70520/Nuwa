/**
 * 模块职责：管理端鉴权、可信代理链解析、有界滑动窗口限流、问题反馈容量配额、商店链接安全过滤及媒体魔数校验的端到端集成测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`、`server/access.ts` 与 `server/http.ts`；由 `node --import tsx --test` 在 `local` 与 `minio` 双驱动模式下运行。
 * 核心约束：覆盖未配置密码禁发会话（同时保留 `CI_DEPLOY_TOKEN` 可用）、伪造 `X-Forwarded-For` 防绕过限流、拒绝 `0.0.0.0/0` 无界代理、问题单容量满额 503 保护、危险 `file://` 商店链接拦截及伪造 PNG 扩展名魔数拒绝（415）与临时上传清理。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { fixture, detail, reportsKey, fault, replace } from './fixtures.mjs';

const dist = process.env.PORTAL_TEST_DIST === '1';
const { RequestWindow, AdminSessions } = await import(dist ? '../dist/server/access.js' : '../server/access.ts');
const { sanitizeFileName, isStoreUrl } = await import(dist ? '../dist/server/http.js' : '../server/http.ts');
const { imageType } = await import(dist ? '../dist/server/media.js' : '../server/media.ts');
const login = '/admin/login';
const report = { issueType: 'test', description: 'example' };

/** 在单个测试用例生命周期内临时覆写指定环境变量，测试结束后自动还原 */
function configure(t, key, value) {
  const prior = process.env[key];
  t.after(() => { if (prior === undefined) delete process.env[key]; else process.env[key] = prior; });
  process.env[key] = value;
}

/** 验证未配置管理密码时登录返回 503，但独立的 `CI_DEPLOY_TOKEN` 部署鉴权依然正常工作 */
test('disabled password does not mint credentials, independent deployment configuration still works', async t => {
  configure(t, 'ADMIN_PASSWORD', '');
  const api = await (await fixture(t)).http();
  assert.equal((await api(login, 'POST', {password: ''})).status, 503);
  assert.equal((await api('/admin/releases')).status, 200);
  assert.equal((await api('/admin/releases', 'GET', undefined, {authorization: ''})).status, 401);
});

/** 验证内存管理员会话严格遵循 8 小时过期、跨实例不共享、拒绝非十六进制多字节畸形令牌并支持独立撤销 */
test('admin sessions expire, survive no restart, reject malformed legacy input and are independently revocable', () => {
  const session = new AdminSessions();
  const a = session.issue(0);
  const b = session.issue(0);
  assert.notEqual(a, b);
  assert.equal(session.valid(a, 1), true);
  assert.equal(session.valid(a, -1), false);
  assert.equal(new AdminSessions().valid(b, 1), false);
  assert.equal(session.valid(b, 8 * 3600 * 1000), false);
  assert.equal(session.valid('42.' + 'ñ'.repeat(64)), false);
  assert.equal(session.valid('ñ'.repeat(64)), false);
});

/** 验证 HTTP 登出立即吊销当前会话，且非法宽字符 Bearer 令牌稳定返回 401 而非 503 存储异常 */
test('http logout invalidates the issuing session and bad tokens are never reported as a storage failure', async t => {
  const api = await (await fixture(t)).http();
  const response = await api(login, 'POST', { password: process.env.ADMIN_PASSWORD });
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('cache-control'), 'no-store');
  const auth = { authorization: 'Bearer ' + response.body.token };
  assert.equal((await api('/admin/releases', 'GET', undefined, auth)).status, 200);
  assert.equal((await api('/admin/logout', 'POST', undefined, auth)).status, 204);
  assert.equal((await api('/admin/releases', 'GET', undefined, auth)).status, 401);
  assert.equal((await api('/admin/releases', 'GET', undefined, {authorization: 'Bearer 42.' + 'ñ'.repeat(64)})).status, 401);
});

/** 验证未配置 TRUSTED_PROXIES 时攻击者无法通过伪造 X-Forwarded-For 拆分限流窗口或污染记录 IP */
test('untrusted proxy headers cannot split local login and report windows', async t => {
  configure(t, 'TRUSTED_PROXIES', '');
  const api = await (await fixture(t)).http();
  const signed = await api(login, 'POST', { password: process.env.ADMIN_PASSWORD });
  assert.equal(signed.status, 200);
  const adminAuth = { authorization: 'Bearer ' + signed.body.token };
  for (let i = 0; i < 16; i++) {
    const origin = { 'x-forwarded-for': '192.0.2.' + i };
    if (i < 7) {
      assert.equal((await api(login, 'POST', {}, origin)).status, i < 6 ? 401 : 429);
    }
    const submitted = await api('/reports', 'POST', report, origin);
    assert.equal(submitted.status, i < 15 ? 201 : 429);
    if (i === 0) {
      const item = await api('/admin/reports/' + submitted.body.code, 'GET', undefined, adminAuth);
      assert.equal(item.body.report.clientIp, '127.0.0.1');
    }
  }
});

/** 验证受信任代理仅提取最近一级非受信任 IP，并拒绝 0.0.0.0/0 全网掩码配置 */
test('configured proxy uses nearest untrusted address and refuses an unrestricted CIDR', async t => {
  configure(t, 'TRUSTED_PROXIES', '127.0.0.1/32');
  const { http } = await fixture(t);
  const api = await http();
  const created = await api('/reports', 'POST', report, { 'x-forwarded-for': '192.0.2.17, 192.0.2.18' });
  assert.equal((await api('/admin/reports/' + created.body.code)).body.report.clientIp, '192.0.2.18');
  process.env.TRUSTED_PROXIES = '0.0.0.0/0';
  await assert.rejects(http(), /TRUSTED_PROXIES/);
});

/** 验证有界限流器在活跃客户端数达上限时拒绝新未知源站，而不驱逐仍在窗口内的活跃计数桶 */
test('bounded admission does not evict live counters to admit unknown addresses', () => {
  const window = new RequestWindow(1, 100, 2);
  assert.ok(window.allow('a', 0));
  assert.ok(window.allow('b', 10));
  assert.equal(window.allow('c', 20), false);
  assert.equal(window.allow('a', 99), false);
  assert.ok(window.allow('c', 100));
  assert.equal(window.allow('b', 101), false);
});

for (const driver of ['local', 'minio']) {
  test(driver + ' report admission is serialized, restart-safe, and never drops a previous detail', async t => {
    configure(t, 'REPORT_CAPACITY', '2');
    const { http, put, storage, service } = await fixture(t, driver);
    await put('reports/QA-OLD.json', JSON.stringify(detail('QA-OLD')));
    const api = await http();
    const results = await Promise.all([1, 2].map(() => api('/reports', 'POST', report)));
    assert.deepEqual(results.map(r => r.status).sort(), [201, 503]);
    const reopened = service();
    await reopened.init();
    assert.equal(reopened.storedReportCount, 2);
    assert.ok(await reopened.readReportDetail('QA-OLD'));
    assert.equal((await api('/admin/reports/QA-OLD', 'DELETE')).status, 200);
    assert.equal((await api('/reports', 'POST', report)).status, 201);
    assert.equal(storage.storedReportCount, 2);
  });

  test(driver + ' interrupted report index write consumes capacity exactly once after recovery', async t => {
    configure(t, 'REPORT_CAPACITY', '1');
    const { http, storage, get, service } = await fixture(t, driver);
    const api = await http();
    const reset = replace(t, storage, 'writeReportsIndex', () => async () => { throw fault(); });
    assert.equal((await api('/reports', 'POST', report)).status, 503);
    reset();
    const reopened = service();
    await reopened.init();
    assert.equal(reopened.storedReportCount, 1);
    assert.equal(JSON.parse(await get(reportsKey)).length, 1);
    assert.equal((await api('/reports', 'POST', report)).status, 503);
  });
}

/** 验证商店 URL 写入策略、文件名可移植清洗与尾点防御规则 */
test('store URL policy applies to writes, unsafe older links are not promoted, object names stay portable', async t => {
  const { http } = await fixture(t);
  const api = await http();
  for (const [platform, status] of [['ios', 'appstore'], ['harmony', 'appgallery']]) {
    const path = '/admin/' + platform;
    assert.equal((await api(path, 'PUT', {status, url: 'file:///example'})).status, 400);
    assert.equal((await api(path, 'PUT', {status, url: 'https://example.org/app'})).status, 200);
  }
  assert.equal(isStoreUrl('https://name@example.org/'), false);
  assert.equal(isStoreUrl('//example.org/'), false);
  assert.equal(sanitizeFileName('archive.apk...'), 'archive.apk');
  assert.equal(sanitizeFileName('..'), 'file');
});

/** 验证媒体上传与读取双向校验二进制魔数（拒绝伪装成 PNG 的纯文本），且上传临时目录零残留 */
test('media served using inspected bytes, rejected legacy metadata and temporary uploads cleaned', async t => {
  const { http, put, dir } = await fixture(t);
  const api = await http();
  const upload = (body, type, file) => {
    const form = new FormData();
    form.append('file', new Blob([body], {type}), file);
    return api('/admin/media', 'POST', form);
  };
  assert.equal((await upload('plain', 'text/plain', 'a.txt')).status, 415);
  assert.equal((await upload('plain', 'image/png', 'a.png')).status, 415);
  const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=', 'base64');
  const image = await upload(png, 'image/png', 'a.png.');
  assert.equal(image.status, 201);
  const read = await api(image.body.url.slice(4));
  assert.equal(read.headers.get('content-type'), 'image/png');
  assert.equal(read.headers.get('x-content-type-options'), 'nosniff');
  assert.deepEqual(read.body, png);
  await put('media/legacy.png', 'legacy document');
  assert.equal((await api('/media/media%2Flegacy.png')).status, 415);
  const fs = await import('node:fs/promises');
  const path = await import('node:path');
  assert.deepEqual(await fs.readdir(path.join(dir, 'uploads')), []);
});

/** 构造标准 ISOBMFF `ftyp` 文件头盒子（含 4 字节对齐的 `major_brand` 与 `compatible_brands` 列表） */
function makeFtypBox(major, compatibleBrands) {
  const size = 16 + compatibleBrands.length * 4;
  const buf = Buffer.alloc(size + 8);
  buf.writeUInt32BE(size, 0);
  buf.write('ftyp', 4, 4, 'latin1');
  buf.write(major, 8, 4, 'latin1');
  buf.writeUInt32BE(0, 12);
  compatibleBrands.forEach((brand, idx) => {
    buf.write(brand, 16 + idx * 4, 4, 'latin1');
  });
  return buf;
}

/** 验证 `mif1` / `msf1` 兼容品牌 AVIF 识别、反向代理多段 `/api/media/*` 路由兼容及文章 `tags` / `coverUrl` 强校验 */
test('mif1/msf1 AVIF magic bytes, multi-segment media routes, and article tags/coverUrl validation', async t => {
  const { http } = await fixture(t);
  const api = await http();

  const mif1Avif = makeFtypBox('mif1', ['mif1', 'miaf', 'avif']);
  const msf1Avis = makeFtypBox('msf1', ['msf1', 'avis']);
  const mif1Heic = makeFtypBox('mif1', ['mif1', 'heic']);
  assert.equal(imageType(mif1Avif), 'image/avif');
  assert.equal(imageType(msf1Avis), 'image/avif');
  assert.equal(imageType(mif1Heic), null);

  const uploadMedia = (bytes, type, name) => {
    const form = new FormData();
    form.append('file', new Blob([bytes], { type }), name);
    return api('/admin/media', 'POST', form);
  };
  assert.equal((await uploadMedia(mif1Heic, 'image/avif', 'photo.heic')).status, 415);
  const uploadedAvif = await uploadMedia(mif1Avif, 'image/avif', 'hero.avif');
  assert.equal(uploadedAvif.status, 201);
  assert.doesNotMatch(uploadedAvif.body.url, /%2F/i);

  const multiSegRead = await api(uploadedAvif.body.url.slice(4));
  assert.equal(multiSegRead.status, 200);
  assert.equal(multiSegRead.headers.get('content-type'), 'image/avif');
  assert.deepEqual(multiSegRead.body, mif1Avif);

  const encodedRead = await api('/media/' + encodeURIComponent(uploadedAvif.body.objectKey));
  assert.equal(encodedRead.status, 200);
  assert.equal(encodedRead.headers.get('content-type'), 'image/avif');

  for (const badTags of [[123], [{ evil: true }], [null], { bad: true }]) {
    assert.equal((await api('/admin/articles', 'POST', { title: 'Bad Tags', tags: badTags })).status, 400);
  }
  for (const badCover of [
    'javascript:alert(1)',
    'data:text/html,<script>',
    '//evil.example/a.png',
    '/api/local-files/releases/android/0.1/a.apk',
    '/api/media/../admin',
    'https://user:pass@example.org/cover.png'
  ]) {
    assert.equal((await api('/admin/articles', 'POST', { title: 'Bad Cover', coverUrl: badCover })).status, 400);
  }

  const created = await api('/admin/articles', 'POST', {
    title: 'Valid Article',
    tags: ['OpenPivot', ' 架构 '],
    coverUrl: uploadedAvif.body.url
  });
  assert.equal(created.status, 201);
  assert.deepEqual(created.body.article.tags, ['OpenPivot', '架构']);
  assert.equal(created.body.article.coverUrl, uploadedAvif.body.url);

  const id = created.body.article.id;
  assert.equal((await api('/admin/articles/' + id, 'PUT', { tags: [42] })).status, 400);
  assert.equal((await api('/admin/articles/' + id, 'PUT', { coverUrl: 'javascript:void(0)' })).status, 400);
  assert.equal((await api('/admin/articles/' + id, 'PUT', { coverUrl: 'https://cdn.example.org/ok.avif' })).status, 200);

  const seeded = (await api('/admin/articles')).body.articles.find((item) => item.id === 'rc-1');
  assert.ok(seeded);
  assert.equal(
    (await api('/admin/articles/rc-1', 'PUT', { summary: 'updated summary', coverUrl: seeded.coverUrl })).status,
    200
  );
});
