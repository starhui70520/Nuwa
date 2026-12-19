/**
 * 模块职责：第二轮深挖缺陷的 Portal 隔离运行时回归测试，覆盖客户端 IPv6 地址归一化、/64 限流聚合与 CI 部署令牌最小权限。
 * 调用链与依赖：直接导入 `server/access.ts` 与 `fixtures.mjs` 的本机回环 HTTP 服务；不连接任何外部网络。
 * 核心约束：同一 IPv6 /64 内不同接口标识必须映射到同一限流键；CI 令牌只能用于发版接口，不能读取用户反馈或文章管理数据。
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { fixture } from './fixtures.mjs';

const dist = process.env.PORTAL_TEST_DIST === '1';
const { RequestWindow, clientAddress } = await import(dist ? '../dist/server/access.js' : '../server/access.ts');

const request = (ip) => ({ ip, socket: { remoteAddress: ip } });

/** 验证同一 /64 内轮换低 64 位会归并到同一键，登录/反馈共享窗口无法借地址轮换重置配额。 */
test('IPv6 addresses in one /64 share a single rate-limit bucket', () => {
  const first = clientAddress(request('2001:db8:abcd:12::1'));
  const second = clientAddress(request('2001:db8:abcd:12:ffff:1:2:3'));
  assert.equal(first, second);
  assert.equal(first, 'ipv6:2001:0db8:abcd:0012::/64');
  assert.notEqual(first, clientAddress(request('2001:db8:abcd:13::1')));
  const window = new RequestWindow(2);
  assert.equal(window.allow(first), true);
  assert.equal(window.allow(second), true);
  assert.equal(window.allow(clientAddress(request('2001:db8:abcd:12:dead:beef::9'))), false);
});

/** 验证 IPv4 与 IPv4-mapped IPv6 规范为同一可读地址，避免映射形式制造额外桶或破坏现有登录限流语义。 */
test('IPv4 and IPv4-mapped IPv6 normalize to the same IPv4 key', () => {
  assert.equal(clientAddress(request('203.0.113.9')), '203.0.113.9');
  assert.equal(clientAddress(request('::ffff:203.0.113.9')), '203.0.113.9');
});

/** 验证 CI 部署令牌仅可访问发版接口；读取用户问题反馈、管理文章必须使用有效期受控的管理员会话。 */
test('CI deploy token is confined to release routes and cannot read private reports', async t => {
  const api = await (await fixture(t)).http();
  const ci = { authorization: 'Bearer ' + process.env.CI_DEPLOY_TOKEN };
  assert.equal((await api('/admin/releases', 'GET', undefined, ci)).status, 200);
  const submitted = await api('/reports', 'POST', { issueType: 'test', description: 'synthetic' }, { authorization: '' });
  assert.equal(submitted.status, 201);
  assert.equal((await api('/admin/reports/' + submitted.body.code, 'GET', undefined, ci)).status, 401);
  assert.equal((await api('/admin/reports', 'GET', undefined, ci)).status, 401);
  assert.equal((await api('/admin/articles', 'GET', undefined, ci)).status, 401);
  assert.equal((await api('/admin/reports/' + submitted.body.code)).status, 200);
  assert.equal((await api('/admin/articles')).status, 200);
});
