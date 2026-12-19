/**
 * 模块职责：300,000 会话超大规模历史 ZIP 归档的离线 Chromium 端到端压测脚本（验证低内存堆上限下的导入、取消回滚、冷启动、全文检索与 ZIP64 导出）。
 * 调用链与依赖：人工或离线基准测试通过 Node 直接运行（`node tests/manual/archive-browser.cjs <300k.zip>`），
 * 依赖 `playwright-core` 驱动无头 Chromium 加载本地生产构建产物 `chat-demo/dist`。
 * 核心约束：
 * 1. 全程离线封闭运行：通过 `--host-resolver-rules=MAP * ~NOTFOUND` 与路由拦截将全部请求限制在虚拟源 `https://chat-archive.invalid` 映射的 `dist/` 静态文件内；
 * 2. 支持 `CHAT_LOW=1`（默认 96MB V8 老生代堆上限 + 模拟 2GB RAM / 双核低配机）极限内存压测，15 秒心跳监控渲染进程防假死；
 * 3. 严格校验 300,000 条会话与摘要表逐页一致性、末尾稀有词全文命中打开以及导出产物的 98 字节 ZIP64 尾部魔数与可选 SHA-256 摘要。
 */
// Run manually against a local production build. The app and all data stay offline.
const assert = require('node:assert/strict')
const { createHash } = require('node:crypto')
const fs = require('node:fs')
const os = require('node:os')
const path = require('node:path')
const { chromium } = require(process.env.PLAYWRIGHT_CORE || 'playwright-core')

const dist = path.resolve(process.env.CHAT_DIST || path.join(__dirname, '../../dist'))
const inputPath = path.resolve(process.argv[2] || '')
const shape = process.env.CHAT_SHAPE || path.basename(inputPath).replace(/300k\.zip$/, '')
const count = 300000
const expectedDigest = process.env.CHAT_EXPECT_SHA256?.toLowerCase()
if (expectedDigest !== undefined) {
  assert.equal(process.env.CHAT_EXPORT, '1')
  assert.match(expectedDigest, /^[0-9a-f]{64}$/)
}
assert(['', 'read', 'merge'].includes(process.env.CHAT_CANCEL || ''))
const low = process.env.CHAT_LOW === '1'
const heap = Number(process.env.CHAT_HEAP_MB || 96)
assert(['android-pairs', 'android-archive', 'swift'].includes(shape))
assert(fs.statSync(inputPath).isFile())
assert([96, 128, 160, 192, 256].includes(heap))
assert.ok(fs.existsSync(path.join(dist, 'index.html')))
const root = fs.mkdtempSync(path.join(process.env.CHAT_TEMP || os.tmpdir(), 'chat-archive-'))
const origin = 'https://chat-archive.invalid'
const log = (step, data = {}) =>
  console.log(JSON.stringify({ step, at: new Date().toISOString(), shape, ...data }))
const timeout = 30 * 60 * 1000
/** 启动隔离持久化 Profile 的离线无头 Chromium，挂载 `dist` 本地静态路由、低配设备探针与 JS 堆峰值采样定时器。 */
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
      ...(low ? ['--js-flags=--max-old-space-size=' + heap + ' --max-semi-space-size=2'] : []),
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
          Object.defineProperty(navigator, 'hardwareConcurrency', { get: () => 2 })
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
    page.on('crash', () => {
      log('crash')
      errors.push('crash')
    })
    page.setDefaultTimeout(90000)
    await page.goto(origin)
    await page.locator('input[type=search]').first().waitFor()
    return { context, page, errors }
  } catch (e) {
    await context.close()
    throw e
  }
}

/** 在浏览器端以 256 条/页游标扫描 IndexedDB，全量核对 300,000 条会话、摘要、置顶、消息树父子链及平台特定载荷内容。 */
async function verify(page) {
  const result = await page.evaluate(async (shape) => {
    const t = performance.now()
    const database = await new Promise((resolve, reject) => {
      let r = indexedDB.open('chat-demo')
      r.onsuccess = () => resolve(r.result)
      r.onerror = () => reject(r.error)
    })
    const req = (r) =>
      new Promise((ok, err) => {
        r.onsuccess = () => ok(r.result)
        r.onerror = () => err(r.error)
      })
    const tx = database.transaction([
      'sessions',
      'sessionSummaries',
      'sessionsStaging',
      'filesStaging',
    ])
    const table = tx.objectStore('sessions')
    const counts = await Promise.all(
      ['sessions', 'sessionSummaries', 'sessionsStaging', 'filesStaging'].map((k) =>
        req(tx.objectStore(k).count())
      )
    )
    const seen = new Uint8Array(300001)
    let messages = 0,
      pins = 0,
      rows = 0,
      full = 0,
      last
    for (;;) {
      const range = last ? IDBKeyRange.lowerBound(last, true) : undefined
      const [page, list] = await Promise.all([
        req(table.getAll(range, 256)),
        req(tx.objectStore('sessionSummaries').getAll(range, 256)),
      ])
      if (page.length !== list.length) throw new Error('summary page length')
      if (!page.length) break
      for (const [pos, s] of page.entries()) {
        const item = list[pos]
        for (const key of ['id', 'title', 'createdAt', 'updatedAt', 'pinnedAt']) {
          if (item[key] !== s[key]) throw new Error('summary mismatch ' + key)
        }
        if (s.rootMessageId !== (s.messages[0]?.id ?? null)) throw new Error('invalid root')
        const n =
          shape === 'swift' ? Number(s.title.split(' ')[1]) + 1 : Number(s.id.replace('scale-', ''))
        if (!(n > 0 && n <= 300000) || seen[n]++) throw new Error('duplicate record')
        if (shape === 'swift') {
          if (
            s.id !== '00000000-0000-0000-0000-' + n.toString(16).padStart(12, '0') ||
            s.title !== 'Swift ' + (n - 1) ||
            s.pinnedAt
          )
            throw Error('Swift metadata ' + n)
          if (
            s.messages.length !== 2 ||
            s.messages[0].content !== 'Q' + (n - 1) ||
            s.messages[1].blocks[0].text !== 'A' + (n - 1)
          )
            throw new Error('Swift payload mismatch')
        } else {
          if (
            s.id !== 'scale-' + n ||
            s.title !== (n === 41 ? '青鸟藏书' : '目录') + ' 第' + n + ' 卷' ||
            !!s.pinnedAt !== (n % 16777 === 0)
          )
            throw new Error('title/pin mismatch ' + n)
          const rounds =
            shape === 'android-pairs' ? 1 : n === 1 || (n % 100 === 0 && n !== 100) ? 50 : 0
          if (s.messages.length !== 2 * rounds) throw new Error('round count ' + n)
          for (let i = 1; i <= rounds; i++) {
            const marker =
              i < rounds
                ? ''
                : n === 1
                  ? '冷杉黎明'
                  : n === 150000
                    ? '铜铃白鹭'
                    : n === 300000
                      ? '瀚海紫藤'
                      : ''
            if (
              s.messages[i * 2 - 2].content !== '继续第' + i + ' 章' ||
              s.messages[i * 2 - 1].blocks[0].text !==
                '剧情沿青石街道向前推进。' + marker + ' 记录' + n
            )
              throw new Error('Android text missing ' + n)
          }
        }
        for (let i = 0; i < s.messages.length; i++) {
          const m = s.messages[i]
          if (
            m.selectedChildId !== s.messages[i + 1]?.id ||
            m.parentId !== (i ? s.messages[i - 1].id : null) ||
            m.role !== (i % 2 ? 'assistant' : 'user')
          )
            throw new Error('parent mismatch')
        }
        rows++
        messages += s.messages.length
        if (s.pinnedAt) pins++
        if (s.messages.length) full++
      }
      last = page.at(-1).id
    }
    database.close()
    return {
      rows,
      messages,
      pins,
      full,
      counts,
      elapsed: Math.round(performance.now() - t),
      peak: window.peak,
    }
  }, shape)
  log('verify', result)
  assert.deepEqual(result.counts, [300000, 300000, 0, 0])
  assert.equal(result.rows, 300000)
  assert.equal(result.messages, shape === 'android-archive' ? 300000 : 600000)
  assert.equal(result.full, shape === 'android-archive' ? 3000 : 300000)
}

/** 验证在 300,000 条已导入历史末尾执行稀有关键词全文搜索可准确展示并打开目标对话回复。 */
// A rare hit at the end of the imported history must open the correct reply.
async function search(page) {
  const field = page.locator('input[type=search]').first()
  const selector = '[class^="sider-"] [class^="item-"] [class^="title-"]'
  const title = shape === 'swift' ? 'Swift 299999' : '目录 第300000 卷'
  const marker = shape === 'swift' ? 'A299999' : '瀚海紫藤'
  const reply = shape === 'swift' ? marker : '剧情沿青石街道向前推进。瀚海紫藤 记录300000'
  const t = Date.now()
  await field.fill(marker)
  await page.waitForFunction(
    ({ selector, title }) => document.querySelector(selector)?.textContent === title,
    { selector, title },
    { timeout }
  )
  const shown = Date.now() - t
  await page.locator(selector).first().click()
  await field.fill('')
  await page.getByText(reply, { exact: true }).first().waitFor({ timeout: 90000 })
  log('open-match', { shown, opened: Date.now() - t, peak: await page.evaluate(() => window.peak) })
}

/** 读取浏览器 `chat-demo` IndexedDB 中主会话表、摘要表与两个暂存表的当前记录总数。 */
async function tableCounts(page) {
  return page.evaluate(async () => {
    const run = (r) =>
      new Promise((ok, fail) => {
        r.onsuccess = () => ok(r.result)
        r.onerror = () => fail(r.error)
      })
    const db = await run(indexedDB.open('chat-demo'))
    const names = ['sessions', 'sessionSummaries', 'sessionsStaging', 'filesStaging']
    const tx = db.transaction(names)
    try {
      return await Promise.all(names.map((k) => run(tx.objectStore(k).count())))
    } finally {
      db.close()
    }
  })
}
/** 打开应用设置弹窗并切换至「数据管理」面板等待上传按钮就绪。 */
async function settings(page) {
  await page.locator('button[class^=settings-]').first().click()
  await page.getByText('数据管理', { exact: true }).first().click()
  await page.getByRole('button', { name: '上传', exact: true }).waitFor()
}
/** 执行 300k ZIP 文件导入、中途关闭弹窗取消（验证零残留回滚）或重复导入幂等性断言。 */
async function restore(page, operation) {
  const t = Date.now()
  await page.locator('input[type=file][accept^=".zip"]').setInputFiles(inputPath)
  await page.getByRole('button', { name: '确认导入', exact: true }).click()
  if (operation === 'cancel') {
    const text = process.env.CHAT_CANCEL === 'merge' ? /正在写入本地数据库/ : /已读取 \d+ 个会话/
    await page.getByText(text).first().waitFor({ timeout })
    await page.getByRole('button', { name: '关闭', exact: true }).last().click()
    await page.locator('input[type=file][accept^=".zip"]').waitFor({ state: 'detached' })
    await page.locator('button[class^=settings-]').first().click()
    await page.getByText('数据管理', { exact: true }).first().click()
    await page.getByRole('button', { name: '取消', exact: true }).click()
    await page.getByRole('button', { name: '上传', exact: true }).waitFor({ timeout })
    assert.deepEqual(await tableCounts(page), [0, 0, 0, 0])
  } else {
    const status = page.getByText(/已导入 [0-9,]+ 个对话|文件导入失败/).first()
    await status.waitFor({ timeout })
    const content = (await status.innerText()).replaceAll(',', '')
    assert.equal(content, '已导入 ' + (operation === 'repeat' ? 0 : count) + ' 个对话')
    assert.deepEqual(await tableCounts(page), [count, count, 0, 0])
  }
  log(operation, { elapsed: Date.now() - t, peak: await page.evaluate(() => window.peak) })
}
/** 在带 120 秒无响应看门狗与周期性内存采样日志的受管浏览器会话中执行测试步骤，并断言零页面异常与零崩溃。 */
async function withApp(fn) {
  const start = Date.now()
  const { context, page, errors } = await launch()
  let lastResponse = Date.now()
  // During a large download a V8 fatal error can leave the browser process up
  // even after the renderer has stopped answering Playwright.
  const monitor = setInterval(() => {
    if (Date.now() - lastResponse > 120000) {
      clearInterval(monitor)
      errors.push('renderer unresponsive')
      log('unresponsive')
      void context.close().catch(() => {})
      return
    }
    page
      .evaluate(() => ({
        heap: performance.memory.usedJSHeapSize,
        peak: window.peak,
        progress: document.querySelector('[role=status]')?.innerText.slice(0, 64),
      }))
      .then((sample) => {
        lastResponse = Date.now()
        log('sample', sample)
      })
      .catch(() => {})
  }, 15000)
  try {
    log('open', {
      version: context.browser().version(),
      limit: await page.evaluate(() => performance.memory.jsHeapSizeLimit),
    })
    await fn(page, start)
    assert.deepEqual(errors, [])
  } finally {
    clearInterval(monitor)
    await context.close()
  }
}
/** 主压测编排入口：先在首进程完成可选取消回滚与 300k 导入，再重启新浏览器进程测量冷启动、全表校验、检索及可选 ZIP64 导出。 */
async function run() {
  log('start', { root, low, heap, input: fs.statSync(inputPath).size })
  try {
    await withApp(async (page) => {
      await settings(page)
      if (process.env.CHAT_CANCEL) await restore(page, 'cancel')
      await restore(page, 'import')
    })
    await withApp(async (page, start) => {
      await page
        .locator('[class^="sider-"] [class^="item-"] [class^="title-"]')
        .first()
        .waitFor({ timeout })
      log('cold', { firstVisible: Date.now() - start, peak: await page.evaluate(() => window.peak) })
      await verify(page)
      await search(page)
      if (process.env.CHAT_REPEAT || process.env.CHAT_EXPORT) await settings(page)
      if (process.env.CHAT_REPEAT) await restore(page, 'repeat')
      if (process.env.CHAT_EXPORT) {
        const t = Date.now()
        const dest = path.join(root, 'web-out.zip')
        await page.getByRole('button', { name: '下载', exact: true }).click()
        const downloading = page.waitForEvent('download', { timeout })
        const failed = page
          .getByText(/导出失败/)
          .first()
          .waitFor({ timeout })
          .then(() => {
            throw new Error('Archive download failed')
          })
        const [download] = await Promise.all([
          Promise.race([downloading, failed]),
          page.getByText('保存到本机', { exact: true }).click(),
        ])
        await download.saveAs(dest)
        const handle = fs.openSync(dest, 'r')
        try {
          const bytes = fs.statSync(dest).size
          const end = Buffer.alloc(98)
          assert.equal(fs.readSync(handle, end, 0, end.length, bytes - end.length), end.length)
          assert.equal(end.readUInt32LE(0), 0x06064b50)
          assert.equal(end.readBigUInt64LE(24), BigInt(count + 2))
          assert.equal(end.readBigUInt64LE(32), BigInt(count + 2))
          assert.equal(end.readUInt32LE(56), 0x07064b50)
          assert.equal(end.readBigUInt64LE(64), BigInt(bytes - end.length))
          assert.equal(end.readUInt32LE(76), 0x06054b50)
        } finally {
          fs.closeSync(handle)
        }
        const elapsed = Date.now() - t
        const hash = createHash('sha256')
        for await (const chunk of fs.createReadStream(dest)) hash.update(chunk)
        const sha256 = hash.digest('hex')
        if (expectedDigest !== undefined) assert.equal(sha256, expectedDigest)
        log('export', {
          dest,
          bytes: fs.statSync(dest).size,
          sha256,
          elapsed,
          peak: await page.evaluate(() => window.peak),
        })
      }
    })
    log('pass')
  } finally {
    fs.rmSync(root, { recursive: true, force: true })
  }
}
run().catch((error) => {
  console.error(error)
  process.exitCode = 1
})
