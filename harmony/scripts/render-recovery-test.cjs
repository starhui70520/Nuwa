'use strict'

/**
 * 模块职责：数学公式离屏渲染会话（`NativeMathRenderQueue` / `NativeMathRenderSession`）超时重建、挂载重试上限、异常隔离及 AVIF 动图帧时长回退测试套件。
 * 调用链与依赖：通过 `node:test` 运行，依赖 `./native-test-runtime.cjs` 在内存沙箱中验证 `NativeMathRenderQueue`、`NativeMathRenderSession` 与 `NativeAvifImage.nativeAvifFrameDuration`。
 * 核心约束：
 * 1. 超长控制字符公式或单次 4000ms 渲染超时必须重建新世代渲染宿主（递增 `epoch`），旧宿主的迟到 `loaded`/`failed`/Promise 拒绝回调严禁污染新世代，且瞬态超时不得被永久负缓存。
 * 2. AVIF 非正数或非有限帧间隔（`0`/`-1`/`NaN`/`Infinity`）统一回退为 `100ms`，极小正数钳制到不低于 `10ms`。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { sandbox, gate } = require('./native-test-runtime.cjs')

const tick = () => new Promise(resolve => setImmediate(resolve))
const picture = { png: 'data:image/png;base64,AA==', width: 20, height: 10, depth: 3 }

/** 构造绑定模拟脚本执行器与世代挂载记录的数学公式渲染队列宿主。 */
function renderer(evaluate) {
  const { load } = sandbox()
  const queue = load('./NativeMathRenderQueue')
  const { NativeMathRenderSession } = load('./NativeMathRenderSession')
  const mounts = []
  const calls = []
  const session = new NativeMathRenderSession(epoch => mounts.push(epoch), async script => {
    calls.push(script)
    return evaluate?.(calls.length) ?? (script.includes('.begin') ? '1' : JSON.stringify(picture))
  })
  session.start()
  return {
    session, calls, mounts,
    request: source => queue.requestNativeMathPicture({
      source, fontSize: 14, density: 2, color: '#000', display: true, bold: false
    })
  }
}

test('oversized encoded formula falls back without discarding following work', async t => {
  const host = renderer()
  t.after(() => host.session.stop())
  const invalid = host.request('\u0001'.repeat(1600))
  const valid = host.request('x')
  host.session.loaded(host.mounts.at(-1))
  assert.equal(await invalid, null)
  assert.deepEqual(await valid, picture)
  assert.equal(host.mounts.length, 1)
  assert.equal(host.calls.length, 2)
})

test('formula timeout creates a new renderer while stale work and callbacks cannot clear it', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  const pending = gate()
  const host = renderer(count => count === 1 ? pending.promise : undefined)
  t.after(() => host.session.stop())
  const slow = host.request('slow')
  const valid = host.request('later')
  const original = host.mounts.at(-1)
  host.session.loaded(original)
  t.mock.timers.tick(4000)
  assert.equal(await slow, null)
  const fresh = host.mounts.at(-1)
  assert.ok(fresh > original)
  host.session.loaded(original)
  host.session.failed(original)
  pending.reject(new Error('late callback'))
  await tick()
  assert.ok(host.session.canLoad(fresh))
  host.session.loaded(fresh)
  assert.deepEqual(await valid, picture)
  assert.deepEqual(await host.request('slow'), picture, 'transient errors are not cached')
})

test('mount retries are bounded and a later request recovers after host exit or unmount', async t => {
  const host = renderer()
  t.after(() => host.session.stop())
  const first = host.request('A')
  host.session.failed(host.mounts.at(-1))
  host.session.failed(host.mounts.at(-1))
  assert.equal(await first, null)
  const next = host.request('A')
  host.session.loaded(host.mounts.at(-1))
  assert.deepEqual(await next, picture)
  host.session.failed(host.mounts.at(-1))
  const cancelled = host.request('B')
  host.session.stop()
  assert.equal(await cancelled, null)
  host.session.start()
  const retry = host.request('B')
  host.session.loaded(host.mounts.at(-1))
  assert.deepEqual(await retry, picture)
})

test('AVIF zero and invalid frame timestamps fall back and normal frame intervals are preserved', () => {
  const { load } = sandbox({ 'libnuwa_avif.so': {} })
  const { nativeAvifFrameDuration: duration } = load('./NativeAvifImage')
  for (const invalid of [0, -1, NaN, Infinity]) assert.equal(duration(invalid), 100)
  assert.equal(duration(0.01), 10)
  assert.equal(duration(16.67), 16.67)
  assert.equal(duration(1500), 1500)
})
