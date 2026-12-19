/**
 * 模块职责：默认 300,000 会话（600,000 条消息）规模下的离线 Chromium 侧边栏标题检索、正文全文流式扫描、高频输入取消防抖与低内存峰值压测脚本。
 * 调用链与依赖：人工通过 Node 直接运行（`node tests/manual/search-browser.cjs`），依赖 `playwright-core` 加载本地 `chat-demo/dist` 生产构建包。
 * 核心约束：
 * 1. 采用双进程隔离验证：第一个 Chromium 进程按 400 条/事务批量灌入合成数据后彻底关闭，第二个全新进程冷启动验证持久化读取与搜索；
 * 2. 全程断网沙盒（`MAP * ~NOTFOUND`）且可在 `CHAT_LOW=1`（96MB V8 堆上限）下运行；
 * 3. 通过 `requestAnimationFrame` 帧级巡检与 `IDBObjectStore.prototype.getAll` 钩子断言：高频词必须首屏即现无需等待全表扫完，且在连续 24 次快速改词抖动期间零错配结果（`wrong === 0`）、零假空态闪烁（`falseEmpty === 0`）。
 */
// Run manually against a local production build. The app and all data stay offline.
const assert = require('node:assert/strict')
const fs = require('node:fs')
const os = require('node:os')
const path = require('node:path')
const { chromium } = require(process.env.PLAYWRIGHT_CORE || 'playwright-core')

const dist = path.resolve(process.env.CHAT_DIST || path.join(__dirname, '../../dist'))
const count = Number(process.env.CHAT_SESSIONS || 300000)
const low = process.env.CHAT_LOW === '1'
assert.ok(Number.isInteger(count) && count >= 5000 && count <= 999999)
assert.ok(fs.existsSync(path.join(dist, 'index.html')))
const root = fs.mkdtempSync(path.join(process.env.CHAT_TEMP || os.tmpdir(), 'chat-search-'))
const origin = 'https://chat-search.invalid'
const selector = '[class^="sider-"] [class^="item-"] [class^="title-"]'
const code = (i) => String(i).padStart(6, '0')
const title = (i) => '合成会话 ' + code(i)
const log = (name, data) => console.log(JSON.stringify({ name, ...data }))

/** 启动离线隔离 Profile 的无头 Chromium 实例并注入静态资源路由与 V8 堆内存峰值采样器。 */
async function launch() {
  const context = await chromium.launchPersistentContext(root, {
    executablePath: process.env.CHAT_BROWSER,
    headless: true,
    serviceWorkers: 'block',
    locale: 'zh-CN',
    viewport: { width: 1316, height: 878 },
    args: [
      '--disable-background-networking',
      '--disable-component-update',
      '--disable-sync',
      '--no-first-run',
      '--host-resolver-rules=MAP * ~NOTFOUND',
      '--enable-precise-memory-info',
      ...(low ? ['--js-flags=--max-old-space-size=96 --max-semi-space-size=2'] : []),
    ],
  })
  try {
    await context.route('**/*', (route) => {
      const url = new URL(route.request().url())
      const file = path.resolve(dist, '.' + (url.pathname === '/' ? '/index.html' : url.pathname))
      if (
        url.origin === origin &&
        file.startsWith(dist + path.sep) &&
        fs.existsSync(file) &&
        fs.statSync(file).isFile()
      ) {
        return route.fulfill({ path: file })
      }
      return route.fulfill({ status: 404, body: '{}' })
    })
    await context.addInitScript(
      ({ origin, low }) => {
        if (location.origin !== origin) return
        if (low) {
          Object.defineProperty(navigator, 'deviceMemory', { get: () => 2 })
          Object.defineProperty(navigator, 'hardwareConcurrency', { get: () => 4 })
        }
        localStorage.setItem('chat-demo:api-key', 'synthetic-offline')
        localStorage.setItem('chat-demo:auth-mode', 'api-key')
        localStorage.setItem('chat-demo:api-base-url', origin + '/offline')
        localStorage.setItem('chat-demo:api-protocol', 'openai')
        window.peak = 0
        setInterval(() => {
          window.peak = Math.max(window.peak, performance.memory.usedJSHeapSize)
        }, 20)
      },
      { origin, low }
    )
    const page = context.pages()[0] || (await context.newPage())
    const errors = []
    page.on('pageerror', (e) => errors.push(e.message))
    page.on('crash', () => errors.push('crash'))
    page.setDefaultTimeout(90000)
    await page.goto(origin)
    await page.locator('input[type=search]').first().waitFor()
    return { context, page, errors }
  } catch (e) {
    await context.close()
    throw e
  }
}

/** 按 `seed` 参数在浏览器 IndexedDB 中分批写入 `count` 条合成会话，或在二次冷启动后逐批做全字段一致性核验。 */
// Seed and verify in separate browser processes. No global profile or real API key is used.
async function database(page, seed) {
  return page.evaluate(
    async ({ count, seed }) => {
      const request = (r) =>
        new Promise((ok, fail) => {
          r.onsuccess = () => ok(r.result)
          r.onerror = () => fail(r.error)
        })
      const db = await request(indexedDB.open('chat-demo'))
      const size = 400
      try {
        const stores = ['sessions', 'sessionSummaries']
        for (const key of stores) {
          const rows = await request(db.transaction(key).objectStore(key).count())
          if (rows !== (seed ? 0 : count)) throw Error('Unexpected row count in ' + key)
        }
        for (let start = 0; start < count; start += size) {
          const tx = db.transaction(stores, seed ? 'readwrite' : 'readonly')
          const done = new Promise((ok, fail) => {
            tx.oncomplete = ok
            tx.onabort = () => fail(tx.error)
          })
          const detail = tx.objectStore('sessions')
          const list = tx.objectStore('sessionSummaries')
          const range = IDBKeyRange.lowerBound('dense-' + String(start).padStart(6, '0'), true)
          const [rows, meta] = seed
            ? [[], []]
            : await Promise.all([
                request(detail.getAll(range, size)),
                request(list.getAll(range, size)),
              ])
          for (let n = start + 1; n <= Math.min(count, start + size); n++) {
            const id = String(n).padStart(6, '0')
            const at = Date.UTC(2025, 0, 1) + n * 1000
            const summary = {
              id: 'dense-' + id,
              title: '合成会话 ' + id,
              createdAt: at,
              updatedAt: at + 1,
            }
            const ask = {
              id: 'q-' + id,
              role: 'user',
              parentId: null,
              selectedChildId: 'a-' + id,
              content: '潮汐档案，今天沿江散步，查询编号 T3-Q-' + id,
              createdAt: at,
              files: [],
            }
            const reply = {
              id: 'a-' + id,
              role: 'assistant',
              parentId: ask.id,
              status: 'done',
              createdAt: at + 1,
              model: null,
              prefix: false,
              blocks: [{ type: 'text', text: '河面平静，灯光倒映在水中。编号 T3-A-' + id }],
            }
            const item = { ...summary, rootMessageId: ask.id, messages: [ask, reply] }
            const head = { ...summary, fileIds: [] }
            if (seed) {
              detail.add(item)
              list.add(head)
            } else {
              const i = n - start - 1
              if (
                JSON.stringify(rows[i]) !== JSON.stringify(item) ||
                JSON.stringify(meta[i]) !== JSON.stringify(head)
              )
                throw Error('Mismatch at ' + id)
            }
          }
          await done
        }
        return { version: db.version, sessions: count, messages: 2 * count }
      } finally {
        db.close()
      }
    },
    { count, seed }
  )
}

/** 执行首中尾标题搜索、高频词即时预览与稀有正文词点击跳转、24 轮快速输入抖动取消及未命中词空状态全链路断言。 */
async function exercise(page) {
  const field = page.locator('input[type=search]').first()
  const rows = page.locator(selector)
  const visible = await rows.count()
  await page.evaluate((selector) => {
    const field = document.querySelector('input[type=search]')
    const probe = (window.probe = {
      done: 0,
      pages: 0,
      rows: 0,
      wrong: 0,
      falseEmpty: 0,
      firstCommon: null,
    })
    new MutationObserver(() => {
      if (field.value === '潮汐档案' && document.querySelector(selector))
        probe.firstCommon ??= probe.done
    }).observe(document.body, { childList: true, subtree: true, characterData: true })
    const original = IDBObjectStore.prototype.getAll
    IDBObjectStore.prototype.getAll = function (...args) {
      const req = original.apply(this, args)
      if (this.name === 'sessions') {
        req.addEventListener(
          'success',
          () => {
            probe.rows += req.result.length
            probe.pages++
            if (req.result.length < args[1]) probe.done++
          },
          { once: true }
        )
      }
      return req
    }
    const check = () => {
      const q = field.value.toLowerCase()
      if (q && q !== 'absent-search-key') {
        const status = document.querySelector('[class^="emptySearch-"]')?.textContent || ''
        if (status.includes('未找到') || status.includes('未完成')) probe.falseEmpty++
        for (const row of document.querySelectorAll(selector)) {
          const tail = row.textContent.slice(-6)
          if (![row.textContent, '潮汐档案', 't3-q-' + tail, 't3-a-' + tail].includes(q))
            probe.wrong++
        }
      }
      requestAnimationFrame(check)
    }
    requestAnimationFrame(check)
  }, selector)
  const snapshot = () =>
    page.evaluate(() => ({ ...window.probe, peakMiB: +(window.peak / 1048576).toFixed(1) }))
  const first = (n) =>
    page.waitForFunction(
      ({ selector, title }) => document.querySelector(selector)?.textContent === title,
      { selector, title: title(n) }
    )
  const positions = [1, Math.floor(count / 2), count]
  for (const n of positions) {
    const start = Date.now()
    await field.fill(title(n))
    await first(n)
    log('title', { n, ms: Date.now() - start })
  }
  for (const n of [1, 0, positions[1], count]) {
    const old = await snapshot()
    const query = n ? 't3-' + (n === 1 ? 'q-' : 'a-') + code(n) : '潮汐档案'
    const start = Date.now()
    await field.fill(query)
    await first(n || count)
    const shown = Date.now() - start
    const clicked = await rows.first().elementHandle()
    await rows.first().click()
    await page
      .getByText('T3-A-' + code(n || count), { exact: false })
      .first()
      .waitFor()
    const opened = Date.now() - start
    if (!n)
      assert.equal((await snapshot()).firstCommon, old.done, 'Common hit waited for full scan')
    // A short page only ends its own key range. Wait for the entire fixture.
    await page.waitForFunction(
      ({ done, rows }) => window.probe.done > done && window.probe.rows >= rows,
      { done: old.done, rows: old.rows + count }
    )
    const state = await snapshot()
    assert.equal(state.rows - old.rows, count)
    assert.ok(await clicked.evaluate((node, sel) => node === document.querySelector(sel), selector))
    assert.deepEqual(
      await rows.allTextContents(),
      n ? [title(n)] : Array.from({ length: visible }, (_, i) => title(count - i))
    )
    log('body', {
      query,
      shown,
      opened,
      full: Date.now() - start,
      pages: state.pages - old.pages,
      peakMiB: state.peakMiB,
    })
  }
  for (let i = 0; i < 24; i++) {
    await field.fill(i % 8 === 0 ? '潮汐档案' : 't3-q-' + code(i * 101 + 1))
    await page.waitForTimeout(i % 8 === 0 ? 400 : 28)
  }
  const end = await snapshot()
  await field.fill('t3-a-001337')
  await first(1337)
  await page.waitForFunction((done) => window.probe.done > done, end.done)
  await page.waitForTimeout(300)
  assert.deepEqual(await rows.allTextContents(), [title(1337)])
  await field.fill('absent-search-key')
  await page.getByText('未找到匹配的对话', { exact: true }).first().waitFor()
  const result = await snapshot()
  assert.equal(result.wrong + result.falseEmpty, 0)
  log('complete', result)
}

/** 主执行流程：独立进程灌库 -> 重启浏览器进程核验冷启动与大规模搜索正确性及堆内存指标。 */
async function run() {
  log('isolated-profile', { root, low })
  try {
    const seed = await launch()
    try {
      await seed.page.getByText('暂无对话', { exact: true }).first().waitFor()
      log('seed', await database(seed.page, true))
      assert.deepEqual(seed.errors, [])
    } finally {
      await seed.context.close()
    }
    const test = await launch()
    try {
      await test.page
        .locator(selector)
        .filter({ hasText: title(count) })
        .first()
        .waitFor()
      log('reopen', await database(test.page, false))
      await exercise(test.page)
      assert.deepEqual(test.errors, [])
    } finally {
      await test.context.close()
    }
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
}
run().catch((error) => {
  console.error(error)
  process.exitCode = 1
})
