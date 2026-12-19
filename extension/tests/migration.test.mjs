/**
 * @file Nuwa 浏览器扩展迁移与分片导入链路单元测试套件 (`node:test`)。
 *
 * 模块职责：
 * - 使用 `node:vm` 沙箱隔离加载 `transfer.js`、`content.js` 与 `background.js`，在不依赖真实浏览器的前提下模拟 `window`、`chrome.*` API 与受控虚拟时钟。
 * - 覆盖同源消息确认与监听器释放、错误分类脱敏、页面关闭/超时防重放、官方导出源校验、`file:///` 路径编码、冷启动探针重试、多分片端到端传输、自定义域名权限钉扎及 Service Worker 重启恢复等核心安全不变量。
 *
 * 调用链与依赖：
 * - 上游：`node --test tests/migration.test.mjs` 或 CI 测试任务执行。
 * - 下游：被测模块 `../transfer.js`、`../content.js`、`../background.js`。
 *
 * 核心约束：
 * - 每次断言结束后均须验证事件回调 (`callbacks.size`)、标签页监听器 (`updates`/`removed`) 与挂起定时器 (`clock.pending.size`) 归零，杜绝资源泄漏。
 */
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'
import { runInNewContext } from 'node:vm'

/** 在独立 `node:vm` 上下文中注入 Web 基础类型并按序加载被测扩展脚本。 */
const load = (file, globals) => {
  Object.assign(globals, { File, Blob, URL, atob, btoa, Uint8Array, ArrayBuffer })
  const run = (name) => runInNewContext(
    readFileSync(new URL('../' + name, import.meta.url), 'utf8'), globals, { filename: name }
  )
  globals.importScripts = run
  if (file === 'content.js') run('transfer.js')
  run(file)
  return globals.NuwaTransfer
}
/** 构造确定性虚拟定时器桩，用于同步驱动超时分支与校验定时器清理。 */
const timers = () => {
  const pending = new Map()
  return {
    pending,
    setTimeout(fn, delay) { pending.set(fn, delay); return fn },
    clearTimeout(fn) { pending.delete(fn) },
  }
}
const origin = 'http://localhost:8090'
const requestId = '8a4b3ea0-665b-4b0d-b237-83aa16ab3266'
const payload = { type: 'DSAPP_IMPORT_ZIP', bytes: [80, 75, 255], name: 'example.zip' }

/** 构造 `content.js` 隔离内容脚本测试夹具，模拟页面 `window.postMessage` 与扩展运行时消息通道。 */
function content(fail = false, address = origin + '/') {
  let listener
  const callbacks = new Map()
  const clock = timers()
  const sent = []
  const replies = []
  const window = {
    location: { origin: new URL(address).origin, href: address },
    addEventListener: (key, fn) => callbacks.set(key, fn),
    removeEventListener: (key, fn) => { if (callbacks.get(key) === fn) callbacks.delete(key) },
    postMessage(data, target, transfer) {
      if (fail) throw new Error('transfer blocked')
      sent.push({ data, target, transfer })
    },
  }
  load('content.js', {
    ...clock, window, crypto: { randomUUID: () => requestId },
    chrome: { runtime: { id: "extension", onMessage: { addListener(fn) { listener = fn } } } },
  })
  return {
    callbacks, clock, sent, replies, window,
    begin: (message = payload) => listener(message, { id: 'extension' }, (r) => replies.push(r)),
    ack: (response, overrides) => callbacks.get('message')?.({
      source: window, origin, data: { type: 'dsapp:import-result', requestId, ...response }, ...overrides,
    }),
  }
}

test('acknowledge only matching, same-page, committed imports and free the listener', () => {
  const app = content()
  assert.equal(app.begin({ type: 'something-else' }), false)
  assert.equal(app.begin(), true)
  const [{ data, target, transfer }] = app.sent
  assert.equal(target, origin)
  assert.equal(data.requestId, requestId)
  assert.equal(data.type, 'dsapp:import-zip')
  assert.equal(transfer[0], data.payload)
  assert.deepEqual([...new Uint8Array(data.payload)], payload.bytes)
  const success = { ok: true, importedCount: 3 }
  app.ack(success, { origin: 'https://other.invalid' })
  app.ack(success, { source: {} })
  app.ack({ ...success, requestId: 'older-task' })
  for (const count of [undefined, null, -1, '2', 0.1]) app.ack({ ok: true, importedCount: count })
  assert.equal(app.replies.length, 0)
  app.ack(success)
  app.ack(success)
  assert.equal(app.replies.length, 1)
  assert.equal(app.replies[0].importedCount, 3)
  assert.equal(app.callbacks.size + app.clock.pending.size, 0)
})

test('failure reports a fixed category, without archive details', () => {
  for (const reason of ['invalid-archive', 'storage-full', 'busy', 'raw-data']) {
    const app = content()
    app.begin()
    app.ack({ ok: false, reason, extra: 'private' })
    assert.equal(app.replies[0].reason, reason === 'raw-data' ? 'import-failed' : reason)
    assert.equal(app.replies[0].extra, undefined)
    assert.equal(app.callbacks.size + app.clock.pending.size, 0)
  }
})

test('page closed or old receiver silent leads to one unconfirmed result and no resend', () => {
  for (const close of [false, true]) {
    const app = content()
    app.begin()
    const [[timeout, delay]] = app.clock.pending
    assert.equal(delay, 120000)
    if (close) app.callbacks.get('pagehide')()
    timeout()
    app.ack({ ok: true, importedCount: 2 })
    assert.equal(app.sent.length, 1)
    assert.equal(app.replies.length, 1)
    assert.equal(app.replies[0].reason, 'unconfirmed')
    assert.equal(app.callbacks.size + app.clock.pending.size, 0)
  }
  const blocked = content(true)
  blocked.begin()
  assert.equal(blocked.replies[0].reason, 'transfer-failed')
  assert.equal(blocked.callbacks.size + blocked.clock.pending.size, 0)
})

const policy = load('transfer.js', {})
const filename = 'C:/archive/deepseek_data-1.zip'
const official = 'https://chat.deepseek.com/export'
const success = { ok: true, importedCount: 1 }
const popup = 'chrome-extension://example/popup.html'
const address = origin + '/'
const tick = () => new Promise((resolve) => setImmediate(resolve))

/** 构造 `background.js` Service Worker 测试夹具，模拟 `chrome.storage`/`tabs`/`downloads`/`scripting` 及本地 `fetch`。 */
function background(result, options = {}) {
  let receive, download, permissionAdded
  const clock = timers()
  const stored = options.stored ?? {}
  const sends = []
  const reads = []
  const injections = []
  const createdTabs = []
  const updatedTabs = []
  const removedPermissions = []
  const tab = { id: 73, status: options.status ?? 'complete', url: options.url ?? address }
  const updates = new Set()
  const removed = new Set()
  const extensionId = 'extension'
  const sender = { id: extensionId, url: popup, documentId: 'popup-tab' }
  let probes = 0
  let targetAccess = options.granted ?? true
  const chrome = {
    storage: { local: {
      async get() { return { ...stored } },
      async set(value) { Object.assign(stored, value) },
      async remove(key) { delete stored[key] },
    } },
    runtime: { id: extensionId, getURL: () => popup, onMessage: { addListener(fn) { receive = fn } } },
    permissions: {
      async contains(perm) {
        return typeof targetAccess === 'function' ? targetAccess(perm) : targetAccess
      },
      async remove(perm) { removedPermissions.push(perm) },
      onAdded: { addListener(fn) { permissionAdded = fn } },
    },
    scripting: {
      async executeScript(args) {
        injections.push(args)
        return [{ documentId: 'document' }]
      },
    },
    downloads: {
      onChanged: { addListener(fn) { download = fn } },
      async search() { return [{ id: 1, filename, url: official, ...options.download }] },
    },
    tabs: {
      async query() { return options.newTab ? [] : [tab] },
      async create({ url }) {
        createdTabs.push(url)
        assert.equal(url, options.expected ?? address)
        return tab
      },
      async update(id, info) { updatedTabs.push({ id, info }); return tab },
      async get() { return { ...tab, status: options.after ?? tab.status } },
      onUpdated: { addListener: (fn) => updates.add(fn), removeListener: (fn) => updates.delete(fn) },
      onRemoved: { addListener: (fn) => removed.add(fn), removeListener: (fn) => removed.delete(fn) },
      async sendMessage(id, message, target) {
        assert.equal(target.documentId, 'document')
        sends.push({ id, message })
        if (message.type === 'DSAPP_PROBE') {
          if (probes++ < (options.delay ?? 0)) throw new Error('not ready')
          return { id: message.id, ready: true }
        }
        if (message.type === 'DSAPP_BEGIN') return { id: message.id, next: 0 }
        if (message.type === 'DSAPP_CHUNK') {
          if (options.failChunk) throw new Error('channel closed')
          if (options.revoke) targetAccess = false
          if (options.move) tab.url = options.move
          return { id: message.id, next: message.offset + atob(message.data).length }
        }
        if (message.type === 'DSAPP_CANCEL') return {}
        assert.equal(message.type, 'DSAPP_COMMIT')
        if (result instanceof Error) throw result
        return result
      },
    },
  }
  const fetch = options.fetch ?? (async (url) => {
    reads.push(url)
    return { ok: true, blob: async () => new Blob([new Uint8Array(payload.bytes)]) }
  })
  load('background.js', { ...clock, chrome, fetch, ReadableStream, crypto: { randomUUID: () => requestId } })
  const send = (message) => new Promise((resolve) => {
    assert.equal(receive(message, sender, resolve), true)
  })
  const push = async (bytes = new Uint8Array(payload.bytes)) => {
    const file = new File([bytes], 'sample.zip')
    const begin = await send({
      type: 'PUSH_ZIP_BEGIN', id: requestId, size: file.size, name: file.name,
      expectedUrl: options.expected ?? address,
    })
    if (begin.id !== requestId) return begin
    await policy.sendChunks(file, requestId, (chunk) => send({ ...chunk, type: 'PUSH_ZIP_CHUNK' }))
    return send({ type: 'PUSH_ZIP_FINISH', id: requestId })
  }
  return {
    clock, stored, sends, reads, updates, removed, injections, createdTabs, updatedTabs,
    removedPermissions, push, send, receive,
    grantPermission: (origins) => {
      targetAccess = true
      permissionAdded?.({ origins })
    },
    commits: () => sends.filter(({ message }) => message.type === 'DSAPP_COMMIT'),
    auto: () => download({ id: 1, state: { current: 'complete' } }),
  }
}

test('manual and automatic replies distinguish commit, no change, failure and uncertainty', async () => {
  for (const [result, expected, pattern] of [
    [{ ok: true, importedCount: 0 }, true, /没有新增/],
    [{ ok: true, importedCount: 4 }, true, /4 条/],
    [{ ok: true }, false, /尚未收到/],
    [new Error('port closed'), false, /尚未收到/],
    [new Error('Receiving end does not exist'), false, /传输失败/],
    [{ ok: false, reason: 'storage-full' }, false, /空间不足/],
    [{ ok: false, reason: 'busy' }, false, /其他导入/],
    [{ ok: false, reason: 'invalid-archive' }, false, /ZIP/],
  ]) {
    const manual = background(result)
    const reply = await manual.push()
    assert.equal(reply.ok, expected)
    assert.match(reply.status, pattern)
    assert.equal(reply.status, manual.stored.lastStatus)
    const automatic = background(result)
    await automatic.auto()
    assert.match(automatic.stored.lastStatus, pattern)
    for (const app of [automatic, manual]) {
      assert.equal(app.commits().length, 1)
      assert.equal(app.commits()[0].id, 73)
      const chunk = app.sends.find((s) => s.message.type === 'DSAPP_CHUNK')
      assert.deepEqual([...Buffer.from(chunk.message.data, 'base64')], payload.bytes)
      assert.deepEqual(Object.keys(app.stored).sort(), ['lastStatus', 'transferPhase'])
      assert.equal(app.stored.transferPhase, null)
    }
  }
})

test('loading tab completes during listener setup or times out before sending', async () => {
  for (const newTab of [true, false]) {
    const app = background(success, { newTab, status: 'loading', after: 'complete' })
    assert.equal((await app.push()).ok, true)
    assert.equal(app.updates.size + app.removed.size + app.clock.pending.size, 0)
    const pending = background(null, { newTab, status: 'loading' })
    const waiting = pending.push()
    await tick()
    const [[timeout, delay]] = pending.clock.pending
    assert.equal(delay, 30000)
    timeout()
    assert.match((await waiting).status, /传输失败/)
    assert.equal(pending.updates.size + pending.removed.size + pending.clock.pending.size + pending.sends.length, 0)
  }
})

test('official filenames alone never trigger reads; validate both ends and reject local re-exports', async () => {
  for (const download of [
    { url: undefined }, { url: 'https://example.invalid/export' },
    { url: 'blob:' + address + 'local' }, { url: 'http://chat.deepseek.com/export' },
    { url: 'https://chat.deepseek.com:1234/export' },
    { finalUrl: 'https://cdn.invalid/export' }, { referrer: 'https://example.invalid/' },
    { filename: 'C:/archive/other.zip' },
  ]) {
    const app = background(success, { download })
    await app.auto()
    assert.equal(app.reads.length + app.sends.length + app.injections.length, 0)
  }
  const app = background(success, { download: { url: 'blob:https://chat.deepseek.com/official' } })
  await app.auto()
  assert.equal(app.reads.length, 1)
})

test('path conversion preserves drive, UTF-8 and literal filename punctuation without resolving remote paths', () => {
  assert.equal(policy.localFileUrl('C:\\my docs\\a#b?c%.zip'), 'file:///C:/my%20docs/a%23b%3Fc%25.zip')
  assert.equal(policy.localFileUrl('/Users/导出/a#b.zip'), 'file:///Users/%E5%AF%BC%E5%87%BA/a%23b.zip')
  for (const invalid of ['relative.zip', '//share/common.zip', 'file:///tmp/demo.zip', '/tmp/../file.zip']) {
    assert.throws(() => policy.localFileUrl(invalid))
  }
})

test('cold startup retries only probes and never sends data until the app confirms readiness', async () => {
  const app = background(success, { delay: 2 })
  const result = app.push()
  for (let i = 0; i < 2; i++) {
    await tick()
    assert.ok(app.sends.every(({ message }) => message.type === 'DSAPP_PROBE'))
    const [[timeout, delay]] = app.clock.pending
    assert.equal(delay, 150)
    app.clock.clearTimeout(timeout)
    timeout()
  }
  assert.equal((await result).ok, true)
  assert.equal(app.commits().length, 1)
  const receiver = content()
  assert.equal(receiver.begin({ type: 'DSAPP_PROBE', id: requestId, expectedUrl: address }), true)
  assert.equal(receiver.sent[0].data.type, 'dsapp:import-probe')
  receiver.ack({ type: 'dsapp:import-ready' }, { source: {} })
  assert.equal(receiver.replies.length, 0)
  receiver.ack({ type: 'dsapp:import-ready' })
  assert.equal(receiver.replies[0].ready, true)
})

test('multi-chunk manual file survives worker and content round trips; no whole-file byte array', async () => {
  const bytes = new Uint8Array(policy.CHUNK * 2 + 5).map((_, i) => i % 251)
  const app = background(success)
  assert.equal((await app.push(bytes)).ok, true)
  const receiver = content()
  let chunks = 0
  for (const { message } of app.sends) {
    assert.equal('bytes' in message, false)
    assert.ok(JSON.stringify(message).length < 300_000)
    receiver.begin(message)
    if (message.type === 'DSAPP_PROBE') receiver.ack({ type: 'dsapp:import-ready' })
    if (message.type === 'DSAPP_CHUNK') chunks++
  }
  assert.equal(chunks, 3)
  assert.equal(receiver.sent.length, 2)
  const zip = receiver.sent[1].data.payload
  assert.ok(zip instanceof File)
  assert.deepEqual(new Uint8Array(await zip.arrayBuffer()), bytes)
  receiver.ack(success)
  assert.equal(receiver.replies.at(-1).importedCount, 1)
  assert.equal(receiver.callbacks.size + receiver.clock.pending.size, 0)
})

test('failed, reordered, missing or duplicate chunks cannot reach the commit boundary', async () => {
  const app = background(success, { failChunk: true })
  assert.match((await app.push()).status, /传输失败/)
  assert.equal(app.commits().length, 0)
  const target = policy.receiver({ id: requestId, name: 'sample.zip', size: 3 })
  const message = { id: requestId, offset: 0, data: 'AQID' }
  assert.throws(() => target.append({ ...message, offset: 1 }))
  assert.throws(() => target.finish(requestId))
  assert.equal(target.append(message), 3)
  assert.throws(() => target.append(message))
  assert.equal(target.finish(requestId).size, 3)
  assert.throws(() => target.finish(requestId))
})

test('custom destinations require explicit permission and remain pinned to a top-level document', async () => {
  const url = 'https://app.invalid/nuwa/'
  for (const invalid of ['file:///local/', 'http://app.invalid/', 'https://user@app.invalid/', 'https://app.invalid/?q=1']) {
    assert.equal(policy.appAddress(invalid), null)
  }
  assert.equal(policy.appAddress('http://127.0.0.1:3123'), 'http://127.0.0.1:3123/')
  const options = { expected: url, url, stored: { appUrl: url, approvedAppUrl: url } }
  const app = background(success, options)
  assert.equal((await app.push()).ok, true)
  assert.equal(app.injections.length, 1)
  assert.equal(app.injections[0].target.frameIds[0], 0)
  assert.ok(app.sends.every(({ message }) => message.expectedUrl === url))
  for (const override of [
    { stored: { appUrl: url } }, { granted: false }, { revoke: true },
    { url: 'https://app.invalid/other/' }, { move: 'https://app.invalid/other/' },
  ]) {
    const blocked = background(success, { ...options, ...override })
    assert.equal((await blocked.push()).ok, false)
    assert.equal(blocked.commits().length, 0)
  }
  const wrong = content(false, url)
  assert.equal(wrong.begin({ type: 'DSAPP_PROBE', id: requestId, expectedUrl: address }), false)
  assert.equal(wrong.sent.length, 0)
  assert.equal(app.receive({ type: 'PUSH_ZIP_BEGIN' }, { id: 'extension', url }, () => {}), false)
  const legacy = background(success, options)
  assert.equal((await legacy.send({ ...payload, type: 'PUSH_ZIP_BYTES' })).ok, false)
  assert.equal(legacy.commits().length, 0)
  assert.equal((await background(success).send({ ...payload, type: 'PUSH_ZIP_BYTES' })).ok, true)
})

test('malformed PUSH_ZIP_BEGIN metadata is reported as a failed transfer and never leaves the worker lock or timers behind', async () => {
  for (const malformed of [
    { id: requestId, name: 'notes.txt', size: 3 },
    { id: 'not-a-uuid', name: 'sample.zip', size: 3 },
  ]) {
    const app = background(success)
    const reply = await app.send({ type: 'PUSH_ZIP_BEGIN', expectedUrl: address, ...malformed })
    assert.equal(reply.ok, false)
    assert.match(reply.status, /^传输失败，未提交导入/)
    assert.doesNotMatch(reply.status, /尚未收到|核对结果/)
    assert.equal(app.stored.lastStatus, reply.status)
    assert.equal(app.stored.transferPhase, null)
    assert.deepEqual(Object.keys(app.stored).sort(), ['lastStatus', 'transferPhase'])
    assert.equal(app.clock.pending.size, 0)
    assert.equal(app.sends.length, 0)
    // The rejected metadata must not hold the global transfer lock against the next valid archive.
    assert.equal((await app.push()).ok, true)
    assert.equal(app.commits().length, 1)
    assert.equal(app.stored.transferPhase, null)
  }
})

test('service worker restart distinguishes interrupted transfer from uncertain commit without replay', async () => {
  for (const phase of ['staging', 'sending', 'committing']) {
    const stored = { transferPhase: phase }
    const app = background(success, { stored })
    const after = await app.send({ type: 'PUSH_ZIP_STATUS' })
    assert.match(after.status, phase === 'committing' ? /尚未收到/ : /传输失败/)
    assert.equal(stored.transferPhase, null)
    assert.equal(app.sends.length, 0)
  }
})

test('Huawei Cloud OBS HTTPS 443 redirects from chat.deepseek.com are allowed while non-HTTPS, custom ports and untrusted origins are rejected', async () => {
  const obsValid = 'https://deepseek-user-export.obs.cn-north-4.myhuaweicloud.com/deepseek_data-2026.zip?AccessKeyId=AK&Signature=sig'
  const allowed = background(success, {
    download: {
      url: 'https://chat.deepseek.com/api/v0/users/export_data',
      finalUrl: obsValid,
      referrer: 'https://chat.deepseek.com/a/chat/s/1',
    },
  })
  await allowed.auto()
  assert.equal(allowed.reads.length, 1)
  assert.equal(allowed.commits().length, 1)

  for (const rejected of [
    { finalUrl: 'http://deepseek-user-export.obs.cn-north-4.myhuaweicloud.com/deepseek_data.zip' },
    { finalUrl: 'https://deepseek-user-export.obs.cn-north-4.myhuaweicloud.com:8443/deepseek_data.zip' },
    { finalUrl: 'https://user:secret@deepseek-user-export.obs.cn-north-4.myhuaweicloud.com/deepseek_data.zip' },
    { finalUrl: 'https://myhuaweicloud.com/deepseek_data.zip' },
    { finalUrl: 'https://evilmyhuaweicloud.com/deepseek_data.zip' },
    { url: obsValid, finalUrl: obsValid },
    { url: 'blob:https://chat.deepseek.com/123', finalUrl: obsValid },
  ]) {
    const blocked = background(success, { download: rejected })
    await blocked.auto()
    assert.equal(blocked.reads.length + blocked.commits().length, 0)
  }
})

test('SPA hash routes and client sub-routes reuse open Nuwa tabs and survive client redirects without loosening path prefix boundaries', async () => {
  const customBase = 'https://app.invalid/nuwa/'
  const stored = { appUrl: customBase, approvedAppUrl: customBase }
  const reused = background(success, {
    expected: customBase,
    url: 'https://app.invalid/nuwa/#/chat/session-1',
    move: 'https://app.invalid/nuwa/chat/session-1',
    stored: { ...stored },
  })
  assert.equal((await reused.push()).ok, true)
  assert.equal(reused.createdTabs.length, 0)
  assert.equal(reused.updatedTabs.length, 1)
  assert.equal(reused.commits().length, 1)

  const page = content(false, 'https://app.invalid/nuwa/#/chat')
  assert.equal(page.begin({ type: 'DSAPP_PROBE', id: requestId, expectedUrl: customBase }), true)
  page.ack({ type: 'dsapp:import-ready' }, { origin: 'https://app.invalid' })
  assert.equal(page.replies[0].ready, true)
  assert.equal(page.begin({ type: 'DSAPP_CANCEL', id: requestId, expectedUrl: customBase }), false)
  assert.equal(page.callbacks.size + page.clock.pending.size, 0)

  for (const sibling of [
    'https://app.invalid/nuwa-other/',
    'https://app.invalid/other/#/nuwa/',
    'https://app.invalid:8443/nuwa/#/chat',
  ]) {
    assert.equal(policy.matchesAppUrl(sibling, customBase), false)
    const wrongPage = content(false, sibling)
    assert.equal(wrongPage.begin({ type: 'DSAPP_PROBE', id: requestId, expectedUrl: customBase }), false)
  }
  assert.equal(policy.matchesAppUrl('http://localhost:8090/#/chat', address), true)
})

const flush = async (rounds = 6) => { for (let i = 0; i < rounds; i++) await tick() }

/**
 * 构造 `popup.js` 隔离 DOM/chrome 测试夹具。
 * `gesture.active` 仅在同步点击回调栈内为 true，若权限请求前跨过任何 await 会被记录为 false；native window.confirm 也应保持零调用。
 */
function popupHarness(worker, { stored = worker.stored, granted = new Set() } = {}) {
  const elements = new Map()
  const makeEl = (initial = '') => {
    const listeners = new Map()
    return {
      value: initial,
      textContent: '',
      disabled: false,
      hidden: false,
      addEventListener(type, fn) { listeners.set(type, fn) },
      trigger(type, ev = {}) { return listeners.get(type)?.(ev) },
      click() {},
    }
  }
  for (const id of [
    'status', 'fileInput', 'appUrl', 'currentApp', 'pickZip', 'saveApp', 'resetApp', 'openApp', 'openDs',
    'confirmPanel', 'confirmAddress', 'confirmGrant', 'cancelConfirm',
  ]) {
    elements.set(id, makeEl())
  }
  // Mirrors the initial hidden attribute on popup.html's DOM confirmation panel.
  elements.get('confirmPanel').hidden = true
  const gesture = { active: false }
  const messages = []
  const storageEvents = []
  const permissionCalls = []
  const nativeConfirms = []
  let requestImpl = () => { throw new Error('Unexpected permissions.request') }
  const popupChrome = {
    storage: { local: {
      async get() { return { ...stored } },
      async set(v) { storageEvents.push(['set', { ...v }]); Object.assign(stored, v) },
      async remove(k) { storageEvents.push(['remove', k]); delete stored[k] },
    } },
    permissions: {
      async contains(perm) { return granted.has(perm.origins[0]) },
      async remove(perm) { storageEvents.push(['permissions.remove', perm.origins[0]]); granted.delete(perm.origins[0]) },
      request(perm) {
        permissionCalls.push({ origins: [...perm.origins], gesture: gesture.active })
        return requestImpl(perm)
      },
    },
    runtime: {
      sendMessage: (msg) => {
        messages.push(msg)
        return worker.send(msg)
      },
    },
    tabs: { async create() {} },
  }
  const globals = {
    document: { getElementById: (id) => elements.get(id) },
    window: { confirm: (...args) => { nativeConfirms.push(args); return true } },
    crypto: { randomUUID: () => requestId },
    chrome: popupChrome,
  }
  load('transfer.js', globals)
  load('popup.js', globals)
  return {
    elements, granted, gesture, messages, storageEvents, permissionCalls, nativeConfirms, stored,
    status: () => elements.get('status').textContent,
    trigger(id, type = 'click', ev = {}) {
      const element = elements.get(id)
      if (type !== 'click') return element.trigger(type, ev)
      gesture.active = true
      try { return element.trigger(type, ev) } finally { gesture.active = false }
    },
    setRequest(fn) { requestImpl = fn },
  }
}

test('DOM confirm stages pendingAppUrl first; clicking confirm calls permissions.request synchronously before any await', async () => {
  const oldCustom = 'https://old.invalid/nuwa/'
  const newCustom = 'https://next.invalid/workspace/'
  const stored = { appUrl: oldCustom, approvedAppUrl: oldCustom }
  const grantedOrigins = new Set(['https://old.invalid/*'])
  const worker = background(success, {
    expected: newCustom,
    url: newCustom + '#/chat',
    stored,
    granted: (perm) => grantedOrigins.has(perm.origins[0]),
  })
  const app = popupHarness(worker, { stored, granted: grantedOrigins })
  await flush()
  assert.equal(app.elements.get('appUrl').value, oldCustom)
  assert.equal(app.elements.get('confirmPanel').hidden, true)

  // First step: saving a custom address only persists pendingAppUrl and reveals the DOM confirmation panel.
  app.elements.get('appUrl').value = newCustom
  app.trigger('saveApp')
  await flush()
  assert.equal(app.nativeConfirms.length, 0)
  assert.equal(app.permissionCalls.length, 0)
  assert.deepEqual(app.storageEvents, [['set', { pendingAppUrl: newCustom }]])
  assert.equal(stored.pendingAppUrl, newCustom)
  assert.equal(stored.approvedAppUrl, oldCustom)
  assert.equal(app.elements.get('confirmPanel').hidden, false)
  assert.equal(app.elements.get('confirmAddress').textContent, newCustom)
  assert.match(app.status(), /确认/)
  assert.equal(app.elements.get('confirmGrant').disabled, false)

  // Second step: Chrome may destroy the popup while the native permission prompt is open, so keep the request promise pending.
  app.setRequest(() => new Promise(() => {}))
  const eventsBeforeConfirm = app.storageEvents.length
  app.trigger('confirmGrant')
  assert.equal(app.permissionCalls.length, 1)
  assert.deepEqual(app.permissionCalls[0], { origins: ['https://next.invalid/*'], gesture: true })
  assert.equal(app.storageEvents.length, eventsBeforeConfirm)
  assert.equal(app.elements.get('confirmGrant').disabled, true)
  assert.equal(app.elements.get('cancelConfirm').disabled, true)
  await flush()
  assert.equal(app.permissionCalls.length, 1)
  assert.equal(app.nativeConfirms.length, 0)
  // Before user clicks Allow, pendingAppUrl is recorded but the old address remains approved.
  assert.equal(stored.pendingAppUrl, newCustom)
  assert.equal(stored.approvedAppUrl, oldCustom)

  // Unrelated origin grant must NOT finalize pendingAppUrl.
  worker.grantPermission(['https://unrelated.invalid/*'])
  await flush()
  assert.equal(stored.pendingAppUrl, newCustom)
  assert.equal(stored.approvedAppUrl, oldCustom)

  // Now user clicks Allow for next.invalid -> background permissions.onAdded finalizes appUrl and revokes old.invalid.
  grantedOrigins.add('https://next.invalid/*')
  worker.grantPermission(['https://next.invalid/*'])
  await flush(10)
  assert.equal(stored.pendingAppUrl, undefined)
  assert.equal(stored.appUrl, newCustom)
  assert.equal(stored.approvedAppUrl, newCustom)
  assert.equal(stored.lastStatus, '已更新接收地址')
  assert.equal(worker.removedPermissions.length, 1)
  assert.deepEqual([...worker.removedPermissions[0].origins], ['https://old.invalid/*'])
  assert.equal((await worker.push()).ok, true)
})

test('live popup finalizes a granted custom address and cleans pending state after denial, rejection or cancel', async () => {
  const oldCustom = 'https://old.invalid/nuwa/'
  const newCustom = 'https://next.invalid/workspace/'
  /** 每个场景使用独立 Service Worker 与授权集合，避免跨场景共享 pendingAppUrl。 */
  const setup = () => {
    const stored = { appUrl: oldCustom, approvedAppUrl: oldCustom }
    const grantedOrigins = new Set(['https://old.invalid/*'])
    const worker = background(success, {
      expected: newCustom,
      url: newCustom + '#/chat',
      stored,
      granted: (perm) => grantedOrigins.has(perm.origins[0]),
    })
    return { stored, grantedOrigins, worker, app: popupHarness(worker, { stored, granted: grantedOrigins }) }
  }

  // User clicks Allow while the popup is still alive: popup asks the worker to finalize the pinned address.
  const allowed = setup()
  await flush()
  let resolveRequest
  allowed.app.setRequest(() => new Promise((resolve) => { resolveRequest = resolve }))
  allowed.app.elements.get('appUrl').value = newCustom
  allowed.app.trigger('saveApp')
  await flush()
  allowed.app.trigger('confirmGrant')
  assert.deepEqual(allowed.app.permissionCalls, [{ origins: ['https://next.invalid/*'], gesture: true }])
  assert.equal(typeof resolveRequest, 'function')
  allowed.grantedOrigins.add('https://next.invalid/*')
  resolveRequest(true)
  await flush(12)
  assert.equal(allowed.stored.pendingAppUrl, undefined)
  assert.equal(allowed.stored.appUrl, newCustom)
  assert.equal(allowed.stored.approvedAppUrl, newCustom)
  assert.equal(allowed.app.status(), '已更新接收地址')
  assert.equal(allowed.app.elements.get('confirmPanel').hidden, true)
  assert.equal(allowed.app.elements.get('confirmAddress').textContent, '')
  assert.equal(allowed.app.elements.get('confirmGrant').disabled, false)
  assert.equal(allowed.app.elements.get('cancelConfirm').disabled, false)
  assert.equal(allowed.worker.removedPermissions.length, 1)
  assert.deepEqual([...allowed.worker.removedPermissions[0].origins], ['https://old.invalid/*'])
  assert.equal((await allowed.worker.push()).ok, true)

  // User dismisses the native permission prompt: pendingAppUrl is removed and the old address stays pinned.
  const denied = setup()
  await flush()
  denied.app.setRequest(async () => false)
  denied.app.elements.get('appUrl').value = newCustom
  denied.app.trigger('saveApp')
  await flush()
  denied.app.trigger('confirmGrant')
  await flush(10)
  assert.deepEqual(denied.app.permissionCalls, [{ origins: ['https://next.invalid/*'], gesture: true }])
  assert.equal(denied.stored.pendingAppUrl, undefined)
  assert.equal(denied.stored.appUrl, oldCustom)
  assert.equal(denied.stored.approvedAppUrl, oldCustom)
  assert.equal(denied.app.status(), '未授予权限，接收地址未更改')
  assert.equal(denied.app.elements.get('confirmPanel').hidden, true)
  assert.equal(denied.app.elements.get('confirmGrant').disabled, false)

  // permissions.request rejects: pending state is cleared and the popup reports the error without approving the address.
  const rejected = setup()
  await flush()
  rejected.app.setRequest(async () => { throw new Error('prompt failed') })
  rejected.app.elements.get('appUrl').value = newCustom
  rejected.app.trigger('saveApp')
  await flush()
  rejected.app.trigger('confirmGrant')
  await flush(10)
  assert.deepEqual(rejected.app.permissionCalls, [{ origins: ['https://next.invalid/*'], gesture: true }])
  assert.equal(rejected.stored.pendingAppUrl, undefined)
  assert.equal(rejected.stored.appUrl, oldCustom)
  assert.equal(rejected.stored.approvedAppUrl, oldCustom)
  assert.equal(rejected.app.status(), '无法读取设置，请检查扩展权限')
  assert.equal(rejected.app.elements.get('confirmPanel').hidden, true)
  assert.equal(rejected.app.elements.get('confirmGrant').disabled, false)

  // User cancels the DOM confirmation: no permission request is made and the staged pendingAppUrl is removed.
  const cancelled = setup()
  await flush()
  cancelled.app.setRequest(async () => { throw new Error('cancel must not request permission') })
  cancelled.app.elements.get('appUrl').value = newCustom
  cancelled.app.trigger('saveApp')
  await flush()
  assert.equal(cancelled.stored.pendingAppUrl, newCustom)
  cancelled.app.trigger('cancelConfirm')
  await flush()
  assert.equal(cancelled.app.permissionCalls.length, 0)
  assert.equal(cancelled.stored.pendingAppUrl, undefined)
  assert.equal(cancelled.stored.appUrl, oldCustom)
  assert.equal(cancelled.stored.approvedAppUrl, oldCustom)
  assert.equal(cancelled.app.status(), '已取消更改接收地址')
  assert.equal(cancelled.app.elements.get('confirmPanel').hidden, true)
  assert.equal(cancelled.app.elements.get('confirmAddress').textContent, '')
  assert.equal(cancelled.app.elements.get('confirmGrant').disabled, false)
  assert.equal(cancelled.app.elements.get('cancelConfirm').disabled, false)
})

test('popup rejects non-ZIP selections with a format hint instead of reporting an unconfirmed import', async () => {
  const worker = background(success)
  const app = popupHarness(worker, { stored: worker.stored })
  await flush()
  const before = app.messages.length
  await app.trigger('fileInput', 'change', { target: { files: [{ name: 'notes.txt', size: 128 }] } })
  await flush()
  assert.equal(app.status(), '仅支持 .zip 文件，请在 DeepSeek 中导出数据后选择官方导出包或在 Nuwa 中直接导入原件')
  assert.doesNotMatch(app.status(), /尚未收到|核对结果/)
  const transferMessages = app.messages.slice(before).filter(({ type }) => type !== 'PUSH_ZIP_STATUS')
  assert.deepEqual(transferMessages, [])
  assert.equal(worker.commits().length, 0)
  assert.equal(app.elements.get('fileInput').value, '')
  assert.equal(app.elements.get('saveApp').disabled, false)
  assert.equal(app.elements.get('resetApp').disabled, false)
})

test('unknown fileSize (-1) enforces the 512 MiB streaming cap without reading unbounded bytes into memory', async () => {
  // 1. Small unknown-size stream (-1) succeeds cleanly.
  const smallStream = () => new ReadableStream({
    start(controller) {
      controller.enqueue(new Uint8Array(payload.bytes))
      controller.close()
    },
  })
  const okWorker = background(success, {
    download: { fileSize: -1 },
    fetch: async () => ({ ok: true, headers: new Headers(), body: smallStream() }),
  })
  await okWorker.auto()
  assert.equal(okWorker.commits().length, 1)

  // 2. Huge unknown-size stream (-1) cancels immediately upon crossing 512 MiB without exhausting memory.
  const stepBytes = 16 * 1024 * 1024
  const chunkBlock = new Uint8Array(stepBytes)
  let pulledChunks = 0
  let streamCancelled = false
  const hugeStream = () => new ReadableStream({
    pull(controller) {
      pulledChunks++
      controller.enqueue(chunkBlock)
    },
    cancel() {
      streamCancelled = true
    },
  })
  const blockedWorker = background(success, {
    download: { fileSize: -1 },
    fetch: async () => ({ ok: true, headers: new Headers(), body: hugeStream() }),
  })
  await blockedWorker.auto()
  assert.equal(streamCancelled, true)
  // 512 MiB / 16 MiB = 32 chunks; crossing 512 MiB on chunk 33 cancels immediately (with at most 1 pre-pulled queue chunk).
  assert.ok(pulledChunks >= 33 && pulledChunks <= 34)
  assert.equal(blockedWorker.commits().length, 0)
  assert.match(blockedWorker.stored.lastStatus, /512 MiB/)
})
