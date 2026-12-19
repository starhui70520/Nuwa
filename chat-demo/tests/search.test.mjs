/**
 * 模块职责：IndexedDB 分页冷启动目录校验自愈与大规模会话正文全文检索（首屏按侧边栏顺序快速预览、双区间并发流式扫描、慢页自适应缩窗、取消/事务中止恢复与 Unicode 大小写折叠）测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs` 与 `idb`，深度覆盖 `services/chat/db.ts`（`loadSessionSummaries`、`searchSessionIdsByContent`）与 `types.ts`。
 * 核心约束：
 * 1. 冷启动分页加载摘要表（常规上限 8192，低配档 `data-perf-tier="low"` 上限 512）并与主表全键序比对，发现跨页缺失或幽灵摘要自动修复；
 * 2. 正文搜索自动跳过标题已命中项、模板占位消息（`isTemplate: true`）与隐藏思考块（`thinking`），并支持土耳其语 `İ` / 希腊语 `Σ`/`ς` 等 Unicode 规范化不区分大小写匹配；
 * 3. 超大规模会话库先按侧边栏可视顺序点查验证前缀以提供无闪烁即时预览，再按中点切分左右双有界键区间（峰值并发 <= 2、慢页自动缩小批量），遇 `AbortSignal` 或读错/事务中止立即双路停机且不污染后续重试。
 */
import test, { before } from 'node:test'
import assert from 'node:assert/strict'
import { openDB } from 'idb'
import { conversation } from './fixtures.mjs'

const db = await import('../src/services/chat/db.ts')
const { toSessionSummary } = await import('../src/services/chat/types.ts')
const id = (n) => 'search-' + String(n).padStart(5, '0')

/** 临时模拟低性能设备 DOM 标记（`body[data-perf-tier="low"]`），用于验证低内存分页批量收缩策略。 */
function useLowTier(t) {
  const doc = globalThis.document
  globalThis.document = { body: { getAttribute: () => 'low' } }
  t.after(() => {
    if (doc === undefined) delete globalThis.document
    else globalThis.document = doc
  })
}

/** 向 `chat-demo` IndexedDB 批量填充从 `start` 到 `count` 的测试会话与对应摘要行（第 41 号标记为模板回复）。 */
async function populate(count, start = 1) {
  await db.loadSessionSummaries()
  const conn = await openDB('chat-demo')
  const tx = conn.transaction(['sessions', 'sessionSummaries'], 'readwrite')
  for (let n = start; n <= count; n++) {
    const item = conversation(id(n), 1)
    item.messages[0].content = 'question ' + n
    item.messages[1].blocks = [{ type: 'text', text: 'answer ' + n }]
    if (n === 41) item.messages[1].blocks[0].isTemplate = true
    tx.objectStore('sessions').add(item)
    tx.objectStore('sessionSummaries').add({ ...toSessionSummary(item), fileIds: [] })
  }
  await tx.done
  conn.close()
}

before(() => populate(2081))

/** 验证跨页冷启动按主键顺序完整校验摘要索引、在低配模式下缩小单页上限，并自动修复首页之后的删失与陈旧摘要。 */
test('paged cold start compares all summary keys in order and repairs a mismatch beyond the first page', async (t) => {
  const limits = []
  const read = IDBObjectStore.prototype.getAll
  t.mock.method(IDBObjectStore.prototype, 'getAll', function (...args) {
    if (this.name === 'sessionSummaries') limits.push(args[1])
    return read.apply(this, args)
  })
  const first = await db.loadSessionSummaries()
  assert.equal(first.length, 2081)
  assert.equal(new Set(first.map((item) => item.id)).size, 2081)
  assert.ok(limits.length && limits.every((limit) => limit > 0 && limit <= 8192))
  limits.length = 0
  useLowTier(t)
  assert.deepEqual(await db.loadSessionSummaries(), first)
  assert.ok(limits.length > 1)
  assert.ok(limits.every((limit) => limit > 0 && limit <= 512))
  const conn = await openDB('chat-demo')
  await conn.delete('sessionSummaries', id(2060))
  await conn.put('sessionSummaries', { ...first.at(-1), id: 'zzz-stale', fileIds: [] })
  assert.deepEqual(await db.loadSessionSummaries(), first)
  conn.close()
})

/** 验证有界批量（<=40）全文检索覆盖跨页首尾边界、排除标题已命中会话与模板块，并在收到取消信号后立即停止下一页读取。 */
test('bounded body search reaches page boundaries, skips title hits and templates, and cancels before the next read', async (t) => {
  const original = IDBObjectStore.prototype.getAll
  const pages = []
  let abort
  t.mock.method(IDBObjectStore.prototype, 'getAll', function (...args) {
    const request = original.apply(this, args)
    if (this.name === 'sessions') {
      pages.push(args[1])
      if (abort) request.addEventListener('success', () => abort.abort(), { once: true })
    }
    return request
  })
  const all = await db.searchSessionIdsByContent('  QuEsTiOn  ', undefined, new Set([id(40)]))
  assert.equal(all.size, 2080)
  assert.ok(all.has(id(1)) && all.has(id(41)) && all.has(id(2081)) && !all.has(id(40)))
  assert.ok(pages.length > 1 && pages.every((size) => size > 0 && size <= 40))
  assert.equal((await db.searchSessionIdsByContent('answer')).has(id(41)), false)
  assert.deepEqual([...await db.searchSessionIdsByContent('ANSWER 2081')], [id(2081)])
  assert.equal((await db.searchSessionIdsByContent('missing')).size, 0)
  pages.length = 0
  abort = new AbortController()
  assert.equal((await db.searchSessionIdsByContent('question', abort.signal)).size, 0)
  assert.equal(pages.length, 1)
  assert.equal((await db.searchSessionIdsByContent('question', abort.signal)).size, 0)
  assert.equal(pages.length, 1)
})

/** 验证中等规模候选集直接复用已加载目录执行点查（`get`），跳过标题命中键且在取消时有界停机（<=8 次在途请求）。 */
test('small candidate lists reuse the loaded directory and do not read title hits', async (t) => {
  const summaries = await db.loadSessionSummaries()
  const skipped = new Set([id(40), id(41)])
  const calls = []
  let controller
  for (const method of ['get', 'getAllKeys', 'getAll']) {
    const original = IDBObjectStore.prototype[method]
    t.mock.method(IDBObjectStore.prototype, method, function (...args) {
      const request = original.apply(this, args)
      if (this.name === 'sessions') {
        calls.push([method, args[0]])
        if (controller) request.addEventListener('success', () => controller.abort(), { once: true })
      }
      return request
    })
  }
  const matches = await db.searchSessionIdsByContent('questION', undefined, skipped, summaries)
  assert.equal(matches.size, summaries.length - skipped.size)
  assert.ok(matches.has(id(2081)) && !matches.has(id(40)))
  assert.equal(calls.length, summaries.length - skipped.size)
  assert.ok(calls.every(([method, key]) => method === 'get' && !skipped.has(key)))
  calls.length = 0
  controller = new AbortController()
  const cancelled = await db.searchSessionIdsByContent('question', controller.signal, skipped, summaries)
  assert.equal(cancelled.size, 0)
  assert.ok(calls.length > 0 && calls.length <= 8)
  calls.length = 0
  controller = new AbortController()
  useLowTier(t)
  const low = await db.searchSessionIdsByContent('question', controller.signal, skipped, summaries)
  assert.equal(low.size, 0)
  assert.ok(calls.length > 0 && calls.length <= 8)
})

/** 验证 4,130 条大规模搜索先按侧边栏顺序点查生成精确首屏预览而不触发分页扫描，且在预览回调中取消可实现零分页开销。 */
test('large searches only preview a verified prefix in sidebar order and cancel before scanning', async (t) => {
  await populate(4130, 2082)
  const summaries = await db.loadSessionSummaries()
  const leading = [id(2), id(4130), id(41), id(7)]
  const visible = leading.map((key) => summaries.find((s) => s.id === key))
  const ordered = [...visible, ...summaries.filter((s) => !leading.includes(s.id))]
  const gets = []
  let pages = 0
  const point = IDBObjectStore.prototype.get
  const bulk = IDBObjectStore.prototype.getAll
  t.mock.method(IDBObjectStore.prototype, 'get', function (key) {
    if (this.name === 'sessions') gets.push(key)
    return point.call(this, key)
  })
  t.mock.method(IDBObjectStore.prototype, 'getAll', function (...args) {
    if (this.name === 'sessions') pages++
    return bulk.apply(this, args)
  })
  const previews = []
  const results = await db.searchSessionIdsByContent('answer', undefined, new Set(), ordered, {
    limit: leading.length,
    show: (rows) => {
      assert.equal(pages, 0)
      previews.push(rows)
    },
  })
  assert.deepEqual(gets, leading)
  assert.equal(results.size, 4129)
  assert.ok(pages > 1)
  assert.deepEqual(previews, [[visible[0], visible[1], visible[3]]])
  assert.deepEqual(ordered.filter((s) => results.has(s.id)).slice(0, 3), previews[0])

  // Key order differs from sidebar order. A later match must never displace an early row.
  const hidden = { limit: leading.length, show: () => assert.fail('unexpected preview') }
  const outside = await db.searchSessionIdsByContent('answer 315', undefined, undefined, ordered, hidden)
  assert.ok(outside.has(id(315)) && outside.has(id(3150)))
  gets.length = 0
  const skipped = await db.searchSessionIdsByContent('answer', undefined, new Set([id(2)]), ordered, hidden)
  assert.ok(!skipped.has(id(2)) && skipped.has(id(7)))
  assert.deepEqual(gets, [])

  pages = 0
  const controller = new AbortController()
  const cancelled = await db.searchSessionIdsByContent('answer', controller.signal, undefined, ordered, {
    limit: leading.length,
    show: () => controller.abort(),
  })
  assert.ok(controller.signal.aborted)
  assert.equal(cancelled.size, 0)
  assert.equal(pages, 0)
})

/** 验证双区间切分并发扫描不重不漏覆盖全部存储主键（即使内存目录顺序失步），并在首页耗时偏高时动态缩小分页尺寸。 */
test('large scans cover each stored key once across the split and shrink slow pages', async (t) => {
  useLowTier(t)
  const rows = await db.loadSessionSummaries()
  // The in-memory order and membership may differ from the current database.
  const directory = Array.from({ length: 5000 }, (_, n) => ({ id: id((n * 7919) % 5000) }))
  const original = IDBObjectStore.prototype.getAll
  const pages = []
  const seen = []
  const perTransaction = new Map()
  let now = 0
  let outstanding = 0
  let peak = 0
  t.mock.method(performance, 'now', () => now)
  t.mock.method(IDBObjectStore.prototype, 'getAll', function (range, size) {
    const req = original.call(this, range, size)
    if (this.name === 'sessions') {
      pages.push({ range, size })
      perTransaction.set(this.transaction, (perTransaction.get(this.transaction) ?? 0) + 1)
      peak = Math.max(peak, ++outstanding)
      req.addEventListener('success', () => {
        outstanding--
        if (!seen.length) now += 50
        for (const row of req.result) seen.push(row.id)
      })
    }
    return req
  })
  const skip = new Set([id(40)])
  const hits = await db.searchSessionIdsByContent(' AnSwEr ', undefined, skip, directory)
  const expected = rows.map((s) => s.id).sort()
  assert.deepEqual(seen.sort(), expected)
  assert.deepEqual(
    [...hits],
    expected.filter((key) => key !== id(41) && !skip.has(key))
  )
  assert.equal(peak, 2)
  assert.ok([...perTransaction.values()].every((count) => count <= 4))
  assert.equal(pages[0].range.upper, pages[1].range.lower)
  assert.equal(pages[0].range.upperOpen, true)
  assert.equal(pages[1].range.lowerOpen, false)
  assert.ok(pages.every(({ size }) => size > 0 && size <= 24))
  assert.ok(pages.some(({ size }) => size < pages[0].size))
  assert.ok(pages.slice(-5).some(({ size }) => size === pages[0].size))
})

/** 验证左右两个并发扫描区间在外部取消或任一侧抛出读取异常后立即同步停止后续分页请求。 */
test('both ranges stop after cancellation or a read error', async (t) => {
  const directory = Array.from({ length: 5000 }, (_, n) => ({ id: id(n) }))
  const original = IDBObjectStore.prototype.getAll
  let controller = new AbortController()
  let reads = 0
  const inFlight = []
  t.mock.method(IDBObjectStore.prototype, 'getAll', function (...args) {
    if (this.name !== 'sessions') return original.apply(this, args)
    if (++reads === 2 && !controller) throw new Error('injected read failure')
    const req = original.apply(this, args)
    inFlight.push(
      new Promise((resolve) =>
        req.addEventListener('success', () => {
          controller?.abort()
          resolve()
        })
      )
    )
    return req
  })
  const cancelled = await db.searchSessionIdsByContent(
    'question',
    controller.signal,
    undefined,
    directory
  )
  assert.equal(cancelled.size, 0)
  assert.equal(reads, 2)

  reads = 0
  controller = null
  await assert.rejects(
    db.searchSessionIdsByContent('question', undefined, undefined, directory),
    /injected read failure/
  )
  await Promise.all(inFlight)
  await new Promise((resolve) => setImmediate(resolve))
  assert.equal(reads, 2)
})

/** 验证 IndexedDB 事务在请求发起时或 `success` 回调后被系统 abort 均能可靠 reject，且不影响下一次查询恢复成功。 */
test('an aborted page, even after request success, rejects and allows a retry', async (t) => {
  const original = IDBObjectStore.prototype.getAll
  let fault
  t.mock.method(IDBObjectStore.prototype, 'getAll', function (...args) {
    const req = original.apply(this, args)
    if (this.name === 'sessions' && fault) {
      if (fault === 'early') this.transaction.abort()
      else req.addEventListener('success', () => this.transaction.abort(), { once: true })
      fault = null
    }
    return req
  })
  for (const timing of ['early', 'late']) {
    fault = timing
    await assert.rejects(
      db.searchSessionIdsByContent('question'),
      (error) => error.name === 'AbortError' || error.name === 'TransactionInactiveError'
    )
  }
  assert.deepEqual([...(await db.searchSessionIdsByContent('answer 2081'))], [id(2081)])
})

/** 验证即使传入陈旧目录，双侧开区间扫描仍能命中首尾新增的复杂 Unicode 会话并严格忽略模板块与思考块文本。 */
test('both sides of a stale directory find new Unicode text and ignore templates and thinking', async (t) => {
  const directory = Array.from({ length: 5000 }, (_, n) => ({ id: id(n) }))
  const low = conversation('A-early', 1)
  const high = conversation('🌱-late', 1)
  low.messages[0].content = '问 İΣ'
  high.messages[1].blocks = [
    { type: 'text', text: '答 İΣ' },
    { type: 'text', text: 'hidden text', isTemplate: true },
    { type: 'thinking', thinking: 'hidden text' },
  ]
  for (const row of [high, low]) {
    await db.saveSession(row)
    t.after(() => db.deleteSession(row.id))
  }
  const search = (query) => db.searchSessionIdsByContent(query, undefined, undefined, directory)
  assert.deepEqual([...(await search('  i\u0307ς  '))], [low.id, high.id])
  assert.equal((await search('hidden text')).size, 0)
})
