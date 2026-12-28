/**
 * @file 跨平台发布版本号解析、iOS 分发门禁与 TestFlight API 客户端单元测试套件 (`node:test`)。
 *
 * 模块职责：
 * - 验证 `resolve-release-version.mjs` 的十进制 `versionCode` 编码边界、换行注入防御与 `GITHUB_OUTPUT` 原子写入。
 * - 验证 `ios-release-policy.mjs` 在 `push` 与 `workflow_dispatch` 下的分支信任边界。
 * - 使用本地内存桩 (`simulated`) 验证 `distribute-testflight-external.mjs` 的只读重试、超时截止、跨域分页拦截、敏感错误剥离及 `409`/断网后的回读确认机制。
 *
 * 调用链与依赖：
 * - 上游：CI 发布校验步骤及本地 `node --test .github/scripts/release-workflows.test.mjs` 执行。
 * - 下游：被测模块 `./distribute-testflight-external.mjs`、`./ios-release-policy.mjs`、`./resolve-release-version.mjs`。
 *
 * 核心约束：全程使用内存模拟响应，绝不加载真实签名私钥或发起真实外网请求。
 */
import assert from 'node:assert/strict'
import { EventEmitter } from 'node:events'
import { generateKeyPairSync } from 'node:crypto'
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import {
  AscClient, attachBuildToGroups, ensureExportCompliance, resolveApp, resolveExternalGroups,
  submitBetaAppReview, updateWhatToTest, waitForValidBuild,
} from './distribute-testflight-external.mjs'
import { resolveIOSPolicy } from './ios-release-policy.mjs'
import { parseJson5, parseVersion, resolveReleaseVersion, writeVersion } from './resolve-release-version.mjs'
import {
  resolveHuaweiTestGroups, transferStorageFile, uploadTestPackage,
} from './upload-huawei-test-package.mjs'

const main = 'refs/heads/main'
const tag = 'refs/tags/v0.4.2'
const options = { ref: main, packageVersion: '0.1.3', build: '103' }

test('numeric tag takes precedence and keeps the established code layout', () => {
  assert.deepEqual(resolveReleaseVersion({ ...options, ref: tag }), {
    name: '0.4.2', tag: 'v0.4.2', code: 40002, build: '103',
  })
  assert.deepEqual(parseVersion('1.99.9999'), { name: '1.99.9999', code: 1999999 })
  assert.equal(parseVersion('2100.0.0').code, 2100000000)
  assert.equal(resolveReleaseVersion(options).code, 10003)
})

test('rejects ambiguous, multiline, overflowing or mismatched release identifiers', () => {
  for (const value of ['', null, 42, '1.2', '1.2.03', '1.2.3-beta', '1.2.3\n', '1.100.0',
    '1.2.10000', '2100.0.1', '0.0.0', ' 1.2.3', '1.2.3\nnext=4']) {
    assert.throws(() => parseVersion(value))
  }
  for (const input of [{ ref: 'refs/tags/0.4.2' }, { ref: 'refs/tags/vlatest' }, { build: '0' },
    { build: '101\n102' }, { releaseTag: 'v0.4.2' }]) {
    assert.throws(() => resolveReleaseVersion({ ...options, ...input }))
  }
  assert.equal(resolveReleaseVersion({ ...options, ref: tag, releaseTag: 'v0.4.2' }).name, '0.4.2')
})

test('Actions output is written only after complete validation', (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'nuwa-version-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const env = { GITHUB_OUTPUT: join(dir, 'out'), GITHUB_REF: tag, GITHUB_RUN_NUMBER: '4' }
  writeVersion(env)
  assert.throws(() => writeVersion({ ...env, GITHUB_REF: 'refs/tags/v0.4.2-rc' }))
  assert.equal(readFileSync(env.GITHUB_OUTPUT, 'utf8'), 'name=0.4.2\ncode=40002\nbuild=4\ntag=v0.4.2\n')
})

test('iOS push defaults stay on main and release tags only', () => {
  const policy = (ref) => resolveIOSPolicy({ event: 'push', ref })
  assert.deepEqual(policy(main), { upload: true, external: false })
  assert.deepEqual(policy(tag), { upload: true, external: true })
  assert.deepEqual(policy('refs/heads/preview'), { upload: false, external: false })
  assert.throws(() => policy('refs/tags/vlatest'))
})

test('manual upload and distribution switches are honored independently on every ref', () => {
  for (const ref of [main, tag, 'refs/heads/preview']) {
    for (const uploadTestflight of ['false', 'true', '']) {
      for (const distributeExternal of ['true', 'false', '']) {
        const upload = ref !== 'refs/heads/preview' && uploadTestflight === 'true'
        const actual = resolveIOSPolicy({ ref, event: 'workflow_dispatch', uploadTestflight, distributeExternal })
        assert.deepEqual(actual, { upload, external: upload && distributeExternal === 'true' })
      }
    }
  }
})

/** 构造离线 `AscClient` 模拟夹具，按队列重放 HTTP 状态、网络掉线或挂起超时场景并记录调用序列与退避等待。 */
// Every request uses a local fixture. Never load signing material or call the network.
function simulated(replies, timeoutMs = 100) {
  const calls = []
  const waits = []
  const fetchFn = async (url, { method, redirect, signal }) => {
    calls.push([method, url.pathname, redirect])
    if (!replies.length) return new Response(null, { status: 400 })
    const reply = replies.shift()
    if (reply === 'offline') throw new Error('synthetic network interruption')
    if (reply === 'pending') {
      return {
        ok: true,
        status: 200,
        text: () => new Promise((_, reject) => signal.addEventListener('abort', () => reject(new Error('timeout')))),
      }
    }
    const [status, json = null, headers] = reply
    return new Response(json === null ? null : JSON.stringify(json), { status, headers })
  }
  const client = new AscClient({}, { fetchFn, timeoutMs, delay: async (ms) => waits.push(ms) })
  client.getToken = () => ''
  return { client, calls, waits }
}

const resource = (id, attributes) => ({ id, attributes })
const one = (attributes, id = 'build') => [200, { data: resource(id, attributes) }]
const list = (...data) => [200, { data }]
const conflict = () => [409, { errors: [{ detail: 'private response detail' }] }]
const build = { id: 'build', attributes: {} }
const groups = [{ id: 'group' }]

test('three bounded attempts retry only safe GET requests with backoff', async () => {
  const { client, calls, waits } = simulated(['offline', [429, null, { 'Retry-After': '2' }], list()])
  assert.equal((await client.request('GET', '/v1/apps')).status, 200)
  assert.deepEqual(waits, [500, 2000])
  assert.deepEqual(calls, Array(3).fill(['GET', '/v1/apps', 'error']))
  const failures = simulated([[503], [502], [500], list()])
  await assert.rejects(failures.client.request('GET', '/v1/apps'), /HTTP 500/)
  assert.equal(failures.calls.length, 3)
})

test('body timeout, overall deadline and oversized retry delay cannot hang a request', async () => {
  const timeout = simulated(['pending', 'pending', 'pending'], 5)
  await assert.rejects(timeout.client.request('GET', '/v1/apps'), /timeout/)
  assert.equal(timeout.calls.length, 3)
  const limited = simulated([[429, null, { 'Retry-After': '60' }]])
  await assert.rejects(limited.client.request('GET', '/v1/apps'), /retry exceeds/)
  await assert.rejects(limited.client.request('GET', '/v1/apps', undefined, { deadline: Date.now() }), /deadline/)
  assert.equal(limited.calls.length, 1)
  assert.deepEqual(limited.waits, [])
})

test('rejects cross-origin pagination and excludes server details from errors', async () => {
  const { client, calls } = simulated([conflict()])
  await assert.rejects(client.request('GET', 'https://example.invalid/v1/apps'), /endpoint/)
  await assert.rejects(client.request('GET', '/v1/apps'), (error) =>
    error.status === 409 && !error.message.includes('private response detail'))
  assert.equal(calls.length, 1)
})

test('app, build number and expiry must match, even when the server returns an unrelated first item', async () => {
  const opts = { appId: 'a', version: '0.4.2', buildNumber: '5', timeoutSec: 1, intervalSec: 0.001 }
  const attrs = { version: '5', processingState: 'VALID' }
  const { client } = simulated([
    list(resource('other', { bundleId: 'other' })),
    list(resource('other', { ...attrs, version: '4' })), list(resource('right', attrs)),
    list(resource('expired', { ...attrs, expired: true })),
    list(resource('invalid', { ...attrs, processingState: 'INVALID' })),
  ])
  await assert.rejects(resolveApp(client, 'requested'), /matching/)
  assert.equal((await waitForValidBuild(client, opts)).id, 'right')
  await assert.rejects(waitForValidBuild(client, opts), /expired/)
  await assert.rejects(waitForValidBuild(client, opts), /INVALID/)
})

test('export compliance conflicts require an exact build and matching encryption state', async () => {
  for (const after of [one({ usesNonExemptEncryption: true }), one({ usesNonExemptEncryption: false }, 'other')]) {
    const { client } = simulated([conflict(), after])
    await assert.rejects(ensureExportCompliance(client, build), /HTTP 409/)
  }
  const { client, calls } = simulated([conflict(), one({ usesNonExemptEncryption: false })])
  await ensureExportCompliance(client, build)
  assert.deepEqual(calls.map(([method]) => method), ['PATCH', 'GET'])
})

test('notes require the right localization and exact text after a conflict', async () => {
  const localized = resource('loc', { locale: 'zh-Hans', whatsNew: 'notes' })
  await updateWhatToTest(simulated([list(), conflict(), list(localized)]).client, 'build', 'notes')
  await assert.rejects(updateWhatToTest(simulated([list(), conflict(), list()]).client, 'build', 'notes'), /409/)
  const before = list(resource('loc', { locale: 'zh-Hans', whatsNew: 'old' }))
  const { client, calls } = simulated([before, 'offline', list(localized)])
  await updateWhatToTest(client, 'build', 'notes')
  assert.deepEqual(calls.map(([method]) => method), ['GET', 'PATCH', 'GET'])
})

test('group selection respects exact requested external groups and does not widen silently', async () => {
  const data = list(resource('a', { name: 'A', isInternalGroup: false }), resource('b', { name: 'B', isInternalGroup: true }))
  const { client } = simulated([data, data])
  assert.deepEqual((await resolveExternalGroups(client, 'app', 'A')).map((x) => x.id), ['a'])
  await assert.rejects(resolveExternalGroups(client, 'app', 'A,B'), /exact set/)
})

test('group membership is read back after a conflict or uncertain write, without repeating the POST', async () => {
  for (const initial of [conflict(), 'offline', [503]]) {
    const { client, calls } = simulated([initial, list({ type: 'builds', id: 'build' })])
    await attachBuildToGroups(client, 'build', groups)
    assert.deepEqual(calls.map(([method]) => method), ['POST', 'GET'])
  }
  const { client } = simulated([conflict(), list({ type: 'builds', id: 'other' })])
  await assert.rejects(attachBuildToGroups(client, 'build', groups), /HTTP 409/)
})

test('Beta Review distinguishes a submission receipt from an explicit review decision', async () => {
  for (const state of ['APPROVED', 'WAITING_FOR_REVIEW', 'IN_REVIEW', undefined]) {
    const { client, calls } = simulated([[404], one({ betaReviewState: state })])
    assert.equal(await submitBetaAppReview(client, 'build'), state ?? 'SUBMITTED')
    assert.deepEqual(calls.map(([method]) => method), ['GET', 'POST'])
  }
  await assert.rejects(submitBetaAppReview(simulated([[404], one({ betaReviewState: 'REJECTED' })]).client, 'build'), /did not accept/)
})

test('Beta Review conflicts require an accepted state and unrelated failures stay failures', async () => {
  for (const state of ['APPROVED', 'WAITING_FOR_REVIEW', 'IN_REVIEW']) {
    const { client } = simulated([[404], conflict(), one({ betaReviewState: state })])
    assert.equal(await submitBetaAppReview(client, 'build'), state)
  }
  for (const after of [[404], one({ betaReviewState: 'REJECTED' })]) {
    await assert.rejects(submitBetaAppReview(simulated([[404], conflict(), after]).client, 'build'), /HTTP 409/)
  }
  const { client, calls } = simulated([[404], [403]])
  await assert.rejects(submitBetaAppReview(client, 'build'), /HTTP 403/)
  assert.equal(calls.length, 2)
})

test('parseJson5 strips comments and trailing commas without altering string literals', () => {
  const raw = '\uFEFF{\n' +
    '  // HarmonyOS DevEco Studio comment\n' +
    '  /* Multi-line\n' +
    '     block comment */\n' +
    '  "app": {\n' +
    '    "bundleName": "com.rankchord.nuwa",\n' +
    '    "url": "https://dl.rankchord.com//path/*keep*,}",\n' +
    "    'vendor': 'rankchord',\n" +
    '    "tags": ["a", "b",],\n' +
    '    "versionCode": 40002,\n' +
    '  },\n' +
    '}\n'
  const parsed = parseJson5(raw)
  assert.deepEqual(parsed, {
    app: {
      bundleName: 'com.rankchord.nuwa',
      url: 'https://dl.rankchord.com//path/*keep*,}',
      vendor: 'rankchord',
      tags: ['a', 'b'],
      versionCode: 40002,
    },
  })
})

test('resolveHuaweiTestGroups requires every requested group to exist and names missing groups', async () => {
  const fetchGroups = async (target) => {
    const type = target.searchParams.get('groupType')
    const groups = type === '0'
      ? [{ groupId: 'g1', groupName: 'External Alpha' }]
      : [{ groupId: 'g2', groupName: 'Internal QA' }]
    return new Response(JSON.stringify({ ret: { code: 0 }, groups }), { status: 200 })
  }
  const exact = await resolveHuaweiTestGroups(fetchGroups, 'tok', '1001', 'External Alpha, internal qa')
  assert.deepEqual(exact.map((g) => g.groupId), ['g1', 'g2'])

  await assert.rejects(
    resolveHuaweiTestGroups(fetchGroups, 'tok', '1001', 'External Alpha, TypoGroup'),
    /Missing requested Huawei test group\(s\): TypoGroup/,
  )
})

test('transferStorageFile surfaces early HTTP 403 on EPIPE/ECONNRESET without retrying large uploads', async (t) => {
  const makeFakeClientRequest = ({ earlyStatus = null, errorCode = 'EPIPE' }) => {
    let destroys = 0
    const factory = () => {
      const req = new EventEmitter()
      let writes = 0
      req.write = () => {
        writes++
        if (writes === 1) {
          queueMicrotask(() => {
            const err = Object.assign(new Error('socket closed early'), { code: errorCode })
            req.emit('error', err)
            if (earlyStatus !== null) {
              const res = new EventEmitter()
              res.statusCode = earlyStatus
              res.resume = () => queueMicrotask(() => res.emit('end'))
              req.emit('response', res)
            }
          })
        }
        return false
      }
      req.end = () => {}
      req.destroy = () => { destroys++ }
      return req
    }
    factory.destroys = () => destroys
    return factory
  }

  const bigBody = new Blob([new Uint8Array(64 * 1024), new Uint8Array(64 * 1024)], {
    type: 'application/octet-stream',
  })
  const early403 = makeFakeClientRequest({ earlyStatus: 403, errorCode: 'EPIPE' })
  const status403 = await transferStorageFile(
    new URL('https://obs.cn-north-4.myhuaweicloud.com/pkg.app'),
    { method: 'PUT', headers: new Headers(), body: bigBody },
    early403,
  )
  assert.equal(status403, 403)
  assert.equal(early403.destroys(), 1)

  const reset = makeFakeClientRequest({ earlyStatus: null, errorCode: 'ECONNRESET' })
  await assert.rejects(
    transferStorageFile(
      new URL('https://obs.cn-north-4.myhuaweicloud.com/pkg.app'),
      { method: 'PUT', headers: new Headers(), body: bigBody },
      reset,
    ),
    (err) => err?.code === 'ECONNRESET',
  )
  assert.equal(reset.destroys(), 1)

  // Verify uploadTestPackage fails immediately on HTTP 403 (1 upload attempt, no retry).
  const dir = mkdtempSync(join(tmpdir(), 'nuwa-hw-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const appFile = join(dir, 'signed.app')
  writeFileSync(appFile, Buffer.from('PK-signed-harmony-app'))
  const { privateKey } = generateKeyPairSync('rsa', { modulusLength: 2048 })
  const saJson = JSON.stringify({
    key_id: 'kid1',
    sub_account: 'acct1',
    private_key: privateKey.export({ type: 'pkcs8', format: 'pem' }),
  })
  let urlRequests = 0
  let uploadCalls = 0
  const fetchImpl = async () => {
    urlRequests++
    return new Response(JSON.stringify({
      ret: { code: 0 },
      urlInfo: {
        method: 'PUT',
        objectId: 'obj-1',
        url: 'https://obs.cn-north-4.myhuaweicloud.com/upload/obj-1',
        headers: {
          authorization: 'AWS4-HMAC-SHA256 Credential=ak',
          'x-amz-content-sha256': 'UNSIGNED-PAYLOAD',
          'x-amz-date': '20261217T000000Z',
          host: 'obs.cn-north-4.myhuaweicloud.com',
          'user-agent': 'agconnect',
          'content-type': 'application/octet-stream',
        },
      },
    }), { status: 200 })
  }
  await assert.rejects(
    uploadTestPackage(appFile, {
      env: { HUAWEI_APP_ID: '12345678', HUAWEI_SERVICE_ACCOUNT_JSON: saJson },
      fetchImpl,
      pause: async () => {},
      progress: () => {},
      storageUpload: async (target, options) => {
        uploadCalls++
        return transferStorageFile(target, options, makeFakeClientRequest({ earlyStatus: 403, errorCode: 'EPIPE' }))
      },
    }),
    /HTTP 403/,
  )
  assert.equal(urlRequests, 1)
  assert.equal(uploadCalls, 1)
})

test('an early non-200 response during a backpressured upload destroys the open request without waiting for response end', async () => {
  let destroys = 0
  let endCalls = 0
  let response
  const req = new EventEmitter()
  req.write = () => {
    queueMicrotask(() => {
      response = new EventEmitter()
      response.statusCode = 413
      response.resume = () => {}
      req.emit('response', response)
    })
    return false
  }
  req.end = () => { endCalls++ }
  req.destroy = () => { destroys++ }
  const body = new Blob([new Uint8Array(64 * 1024), new Uint8Array(64 * 1024)], {
    type: 'application/octet-stream',
  })
  const status = await transferStorageFile(
    new URL('https://obs.cn-north-4.myhuaweicloud.com/pkg.app'),
    { method: 'PUT', headers: new Headers(), body },
    () => req,
  )
  // The response intentionally never emits "end": only destroying the request releases the half-open upload.
  assert.equal(status, 413)
  assert.equal(destroys, 1)
  assert.equal(endCalls, 0)
  assert.ok(response)
})

test('an early HTTP 200 response is not returned before response end and surfaces later response errors', async () => {
  const url = new URL('https://obs.cn-north-4.myhuaweicloud.com/pkg.app')
  const headers = new Headers({ 'content-type': 'application/octet-stream' })
  const body = new Blob([new Uint8Array(32)], { type: 'application/octet-stream' })

  // 1. A 200 response that ends normally must settle only after "end" is observed.
  {
    let response
    let destroys = 0
    const req = new EventEmitter()
    req.write = () => {
      if (!response) {
        response = new EventEmitter()
        response.statusCode = 200
        response.resume = () => {}
        req.emit('response', response)
      }
      return true
    }
    req.end = () => {}
    req.destroy = () => { destroys++ }
    let settled = false
    const pending = transferStorageFile(url, { method: 'PUT', headers, body }, () => req)
      .finally(() => { settled = true })
    await new Promise((resolve) => setImmediate(resolve))
    assert.equal(settled, false)
    response.emit('end')
    assert.equal(await pending, 200)
    assert.equal(settled, true)
    assert.ok(destroys >= 1)
  }

  // 2. A 200 response followed by a response error must reject through the awaited promise without an unhandled rejection.
  {
    let response
    let destroys = 0
    const req = new EventEmitter()
    req.write = () => {
      if (!response) {
        response = new EventEmitter()
        response.statusCode = 200
        response.resume = () => {}
        req.emit('response', response)
        queueMicrotask(() => {
          response.emit('error', Object.assign(new Error('response reset'), { code: 'ECONNRESET' }))
        })
      }
      return true
    }
    req.end = () => {}
    req.destroy = () => { destroys++ }
    await assert.rejects(
      transferStorageFile(url, { method: 'PUT', headers, body }, () => req),
      (error) => error?.code === 'ECONNRESET' && /response reset/.test(error.message),
    )
    assert.ok(destroys >= 1)
  }
})
