import assert from 'node:assert/strict'
import { appendFile, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { createRequire } from 'node:module'
import { join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { randomUUID } from 'node:crypto'

const harmonyDir = fileURLToPath(new URL('../', import.meta.url))
const repoRoot = fileURLToPath(new URL('../../', import.meta.url))
const chatDemoDir = join(repoRoot, 'chat-demo')
const nativeDir = join(harmonyDir, 'entry', 'src', 'main', 'ets', 'native')
const pagesDir = join(harmonyDir, 'entry', 'src', 'main', 'ets', 'pages')
const cacheRoot = join(harmonyDir, '.cache', 'perf-stress-test')

const require = createRequire(join(chatDemoDir, 'package.json'))
const { rspack } = require('@rspack/core')

function percentileMs(sortedMs, p) {
  if (!sortedMs.length) return 0
  const idx = Math.min(sortedMs.length - 1, Math.max(0, Math.floor((sortedMs.length - 1) * p)))
  return sortedMs[idx]
}

async function bundleHarmonyModules(tempDir) {
  const shimDir = join(tempDir, 'shims')
  await mkdir(shimDir, { recursive: true })

  await writeFile(join(shimDir, 'kit-arkts.js'), `
    export const url = {
      URL: {
        parseURL(raw) {
          return new globalThis.URL(raw);
        },
      },
    };
    export const util = {
      TextEncoder: globalThis.TextEncoder,
      TextDecoder: {
        create(encoding = 'utf-8') {
          const dec = new globalThis.TextDecoder(encoding);
          return { decodeToString: (buf) => dec.decode(buf) };
        },
      },
      generateRandomUUID: () => '${randomUUID()}',
      Base64Helper: class Base64Helper {
        encodeToStringSync(bytes) { return Buffer.from(bytes).toString('base64'); }
        decodeSync(str) { return new Uint8Array(Buffer.from(str, 'base64')); }
      },
    };
  `)

  const noopKit = `
    const handler = { get: (_, prop) => (typeof prop === 'symbol' ? undefined : new Proxy(() => ({}), handler)) };
    const proxy = new Proxy({}, handler);
    export const http = proxy;
    export const common = proxy;
    export const fileIo = proxy;
    export const fileUri = proxy;
    export const picker = proxy;
    export const cryptoFramework = proxy;
    export const preferences = proxy;
    export const uniformTypeDescriptor = proxy;
    export const image = proxy;
    export const zlib = proxy;
    export const statfs = proxy;
    export const deviceInfo = { sdkApiVersion: 26, deviceType: 'phone' };
    export const BusinessError = Error;
    export const hilog = { info() {}, warn() {}, error() {}, debug() {} };
    export const hidebug = { getSystemMemInfo: () => ({ totalMem: BigInt(12 * 1024 * 1024) }) };
    export const AbilityConstant = { MemoryLevel: { MEMORY_LEVEL_MODERATE: 0, MEMORY_LEVEL_LOW: 1, MEMORY_LEVEL_CRITICAL: 2 } };
    export const display = { getDefaultDisplaySync: () => ({ width: 1080, height: 2400, densityPixels: 3 }) };
    export const i18n = { System: { getSystemLocale: () => 'zh-Hans-CN' }, getTimeZone: () => ({ getID: () => 'Asia/Shanghai' }) };
    export const vibrator = proxy;
    export const hdsEffect = proxy;
    export const curves = proxy;
    export const uiMaterial = proxy;
    export default proxy;
  `
  const noopPath = join(shimDir, 'kit-noop.js')
  await writeFile(noopPath, noopKit)

  const entryPath = join(tempDir, 'harness-entry.ts')
  await writeFile(entryPath, `
    export {
      nativeMarkdownBlocks,
      findStreamingMarkdownSplitOffset,
      splitStreamingMarkdownPrefix,
      clearNativeMarkdownBlockCache,
    } from ${JSON.stringify(join(nativeDir, 'NativeMarkdownStructure.ets'))};
    export { NativeToolTimeline } from ${JSON.stringify(join(nativeDir, 'NativeToolTimeline.ets'))};
    export { NativeChatSources, nativeSearchResults } from ${JSON.stringify(join(nativeDir, 'NativeChatSources.ets'))};
    export {
      estimateNativeTextTokens,
      inspectNativeContextStats,
      clearNativeTokenEstimateCache,
    } from ${JSON.stringify(join(nativeDir, 'NativeContextCompaction.ets'))};
    export { describeNativeReplyFailure } from ${JSON.stringify(join(nativeDir, 'NativeReplyNotice.ets'))};
    export { isHarmonyClassicUi, setHarmonyClassicUi } from ${JSON.stringify(join(nativeDir, 'NativeImmersiveUI.ets'))};
  `)

  const outFile = 'harmony-perf-bundle.mjs'
  await new Promise((resolve, reject) => {
    rspack({
      context: repoRoot,
      entry: entryPath,
      mode: 'development',
      target: 'node24',
      devtool: false,
      experiments: { outputModule: true },
      output: {
        path: tempDir,
        filename: outFile,
        library: { type: 'module' },
        module: true,
        chunkLoading: false,
      },
      resolve: {
        extensions: ['.ets', '.ts', '.js'],
        alias: {
          '@kit.ArkTS': join(shimDir, 'kit-arkts.js'),
          '@kit.NetworkKit': noopPath,
          '@kit.BasicServicesKit': noopPath,
          '@kit.AbilityKit': noopPath,
          '@kit.CoreFileKit': noopPath,
          '@kit.CryptoArchitectureKit': noopPath,
          '@kit.ArkData': noopPath,
          '@kit.ImageKit': noopPath,
          '@kit.ArkUI': noopPath,
          '@kit.PerformanceAnalysisKit': noopPath,
          '@kit.SensorServiceKit': noopPath,
          '@kit.UIDesignKit': noopPath,
          '@kit.LocalizationKit': noopPath,
          'libnuwa_avif.so': noopPath,
        },
      },
      module: {
        rules: [{
          test: /\.(ets|ts)$/,
          loader: 'builtin:swc-loader',
          options: {
            jsc: {
              target: 'es2022',
              parser: { syntax: 'typescript', decorators: true },
            },
          },
        }],
      },
      optimization: { minimize: false, splitChunks: false, runtimeChunk: false },
      performance: { hints: false },
    }, (error, stats) => {
      if (error) return reject(error)
      if (stats.hasErrors()) {
        return reject(new Error(stats.toString({ all: false, errors: true, errorDetails: true })))
      }
      resolve(stats)
    })
  })

  globalThis.ClickEffectLevel ??= { LIGHT: 0, MIDDLE: 1, HEAVY: 2 }
  globalThis.Color ??= { Transparent: 0, White: 0xFFFFFFFF }
  globalThis.GradientDirection ??= { Bottom: 0, Top: 1 }
  globalThis.$r ??= (id) => ({ id })
  return import(pathToFileURL(join(tempDir, outFile)).href)
}

const results = []
function record(name, detail, passed = true, metrics = {}) {
  results.push({ name, detail, passed, metrics })
  console.log(`[PERF][HarmonyOS][${name}] ${detail}`)
}

async function runSuite() {
  await mkdir(cacheRoot, { recursive: true })
  const tempDir = await mkdtemp(join(cacheRoot, 'run-'))
  try {
    const tBundle0 = performance.now()
    const mod = await bundleHarmonyModules(tempDir)
    const bundleMs = performance.now() - tBundle0
    console.log(`[HarmonyOS Perf Suite] Bundled real .ets production modules in ${bundleMs.toFixed(1)}ms`)

    // -----------------------------------------------------------------------
    // 1. Fix #1: 32K Long-Chat Token Check & Context Stats (1,000-round novel)
    // -----------------------------------------------------------------------
    {
      mod.clearNativeTokenEstimateCache()
      const messages = []
      let parentId = null
      const userBody = '请续写下一章悬疑小说，保持雨夜港口线索与怀表伏笔一致，并联网核实民国港口档案。'
      const replyBody = '雨点敲打在锈迹斑斑的铁皮屋檐上，沈砚翻开泛黄的航运记录，目光落在未曾盖章的离港日期上。\n\n'.repeat(6)
      for (let r = 0; r < 1000; r++) {
        const uid = `u-${r}`
        const aid = `a-${r}`
        const nextUid = r + 1 < 1000 ? `u-${r + 1}` : null
        messages.push({ id: uid, parentId, selectedChildId: aid, role: 'user', content: userBody, createdAt: 1700000000 + r * 2 })
        messages.push({ id: aid, parentId: uid, selectedChildId: nextUid, role: 'assistant', content: replyBody, status: 'done', createdAt: 1700000001 + r * 2 })
        parentId = aid
      }
      const conversation = { id: 'stress-1000r', title: '1000轮重度小说', rootMessageId: 'u-0', messages }
      // Warmup
      const firstStats = mod.inspectNativeContextStats(conversation)
      assert.ok(firstStats.effectiveTokens > 32000, `Expected >32K effective tokens, got ${firstStats.effectiveTokens}`)

      const samples = []
      let effectiveTokens = 0
      for (let i = 0; i < 200; i++) {
        const t0 = performance.now()
        const stats = mod.inspectNativeContextStats(conversation)
        samples.push(performance.now() - t0)
        effectiveTokens = stats.effectiveTokens
      }
      samples.sort((a, b) => a - b)
      const p50 = percentileMs(samples, 0.50)
      const p95 = percentileMs(samples, 0.95)
      const p99 = percentileMs(samples, 0.99)
      assert.ok(p99 < 25, `1,000-round inspectNativeContextStats p99 must be <25ms (was ${p99.toFixed(2)}ms)`)
      record(
        'Fix#1 32K Long-Chat Stats',
        `rounds=1000 effectiveTokens=${effectiveTokens} iters=200 p50=${p50.toFixed(2)}ms p95=${p95.toFixed(2)}ms p99=${p99.toFixed(2)}ms`,
        true,
        { rounds: 1000, effectiveTokens, p50Ms: Number(p50.toFixed(3)), p99Ms: Number(p99.toFixed(3)) },
      )
    }

    // -----------------------------------------------------------------------
    // 2. Fix #2: Multi-Tool Search & Deep-Thinking Timeline SSE Throughput
    // -----------------------------------------------------------------------
    {
      const frames = []
      frames.push(JSON.stringify({ type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: '' } }))
      for (let k = 0; k < 25; k++) {
        frames.push(JSON.stringify({
          type: 'content_block_delta',
          index: 0,
          delta: { type: 'thinking_delta', thinking: `构思节点 ${k}：核对港口档案时间线与伏笔。\n\n` },
        }))
      }
      frames.push(JSON.stringify({ type: 'content_block_stop', index: 0 }))
      frames.push(JSON.stringify({
        type: 'content_block_start',
        index: 1,
        content_block: {
          type: 'server_tool_use',
          id: 'srv_1',
          name: 'deepseek_web_search',
          kind: 'deep_search',
          input: { action: 'search', queries: ['民国港口档案', '雨夜夜航'] },
        },
      }))
      frames.push(JSON.stringify({ type: 'content_block_stop', index: 1 }))
      const searchItems = Array.from({ length: 10 }, (_, idx) => ({
        type: 'web_search_result',
        url: `https://archive.example.com/doc/${idx + 1}`,
        title: `港口档案文献 #${idx + 1}`,
        snippet: `摘要 ${idx + 1}`,
        site_name: '档案馆',
        site_icon: null,
        page_age: '2026-12',
      }))
      frames.push(JSON.stringify({
        type: 'content_block_start',
        index: 2,
        content_block: { type: 'web_search_tool_result', tool_use_id: 'srv_1', kind: 'deep_search', content: searchItems },
      }))
      frames.push(JSON.stringify({ type: 'content_block_stop', index: 2 }))
      frames.push(JSON.stringify({ type: 'content_block_start', index: 3, content_block: { type: 'text', text: '' } }))
      for (let c = 0; c < 40; c++) {
        frames.push(JSON.stringify({
          type: 'content_block_delta',
          index: 3,
          delta: { type: 'text_delta', text: `第 ${c + 1} 句正文内容与线索展开。` },
        }))
      }
      frames.push(JSON.stringify({ type: 'content_block_stop', index: 3 }))

      const streamDurations = []
      let totalFrames = 0
      let verifiedSearchCount = 0
      const tAll0 = performance.now()
      for (let s = 0; s < 250; s++) {
        const t0 = performance.now()
        const timeline = new mod.NativeToolTimeline()
        const sources = new mod.NativeChatSources()
        for (let f = 0; f < frames.length; f++) {
          timeline.apply(frames[f], 1000 + f * 5)
          sources.apply(frames[f])
          totalFrames++
        }
        const snap = timeline.snapshot(false, 2500)
        const searchStep = snap.steps.find((st) => st.type === 'search')
        assert.ok(searchStep && searchStep.resultUrls && searchStep.resultUrls.length === 10, 'Must retain all 10 search URLs')
        assert.ok(snap.steps.some((st) => st.type === 'thinking'), 'Must retain thinking step')
        assert.equal(mod.nativeSearchResults(sources.snapshot()).length, 10)
        verifiedSearchCount += searchStep.resultUrls.length
        streamDurations.push(performance.now() - t0)
      }
      const totalMs = performance.now() - tAll0
      streamDurations.sort((a, b) => a - b)
      const p50 = percentileMs(streamDurations, 0.50)
      const p99 = percentileMs(streamDurations, 0.99)
      const fps = Math.round((totalFrames / totalMs) * 1000)
      assert.ok(p99 < 15, `Multi-tool timeline stream parse p99 must stay <15ms (was ${p99.toFixed(2)}ms)`)
      record(
        'Fix#2 ToolTimeline SSE',
        `streams=250 frames=${totalFrames} urls=${verifiedSearchCount} p50=${p50.toFixed(2)}ms p99=${p99.toFixed(2)}ms throughput=${fps} frames/s`,
        true,
        { streams: 250, totalFrames, p50Ms: Number(p50.toFixed(3)), p99Ms: Number(p99.toFixed(3)), framesPerSec: fps },
      )
    }

    // -----------------------------------------------------------------------
    // 3. Fix #5: Friendly Localized Error Notice Mapping (20,000 iterations)
    // -----------------------------------------------------------------------
    {
      const cases = [
        [{ kind: 'network', detail: 'ECONNRESET' }, 'zh-CN', '网络异常'],
        [{ kind: 'network', detail: 'timeout' }, 'en-US', 'Network Error'],
        [{ kind: 'response', detail: 'unauth', status: 401 }, 'zh-CN', 'API Key'],
        [{ kind: 'response', detail: 'quota', status: 402 }, 'zh-CN', '余额不足'],
        [{ kind: 'response', detail: 'rate', status: 429 }, 'zh-CN', '过于频繁'],
        [{ kind: 'response', detail: '503', status: 503 }, 'zh-CN', '服务器繁忙'],
      ]
      for (const [failure, loc, expected] of cases) {
        const notice = mod.describeNativeReplyFailure(failure, loc)
        assert.ok(notice.text.includes(expected), `Expected '${expected}' in '${notice.text}'`)
      }
      const t0 = performance.now()
      let sumLen = 0
      for (let i = 0; i < 20000; i++) {
        const c = cases[i % cases.length]
        sumLen += mod.describeNativeReplyFailure(c[0], c[1]).text.length
      }
      const elapsedMs = performance.now() - t0
      assert.ok(elapsedMs < 150, `20k error notice mappings must stay <150ms (was ${elapsedMs.toFixed(2)}ms)`)
      record(
        'Fix#5 Error Mapping',
        `20,000 localized error notices in ${elapsedMs.toFixed(2)}ms (sumLen=${sumLen})`,
        true,
        { iterations: 20000, elapsedMs: Number(elapsedMs.toFixed(2)) },
      )
    }

    // -----------------------------------------------------------------------
    // 4. Fix #7: Paragraph Spacing + <br> HTML Line Breaks + O(tail) Split
    // -----------------------------------------------------------------------
    {
      const chapter = [
        '## 第二十章：雨夜回声',
        '',
        '第一段正文内容，描述雨夜街道与灯光细节。',
        '',
        '第二段正文内容，与第一段之间必须有明显空行间距。<br>同一段内的换行标签<br/>需正确转为换行，但行内代码 `<br/>` 必须保持原样。',
        '',
        '#### 关键线索',
        '- 第一条线索',
        '- 第二条线索',
        '',
        '```html',
        '<div><br/></div>',
        '```',
      ].join('\n')

      mod.clearNativeMarkdownBlockCache()
      const blocks = mod.nativeMarkdownBlocks(chapter, undefined, false)
      const paras = blocks.filter((b) => b.kind === 'paragraph')
      assert.equal(paras.length, 2, `Expected 2 paragraph blocks, got ${paras.length}`)
      const p2Parts = paras[1].parts ?? []
      assert.ok(p2Parts.some((pt) => pt.text === '\n'), 'Inline <br>/<br/> must convert to newline part')
      assert.ok(p2Parts.some((pt) => pt.code && pt.text === '<br/>'), 'Inline code `<br/>` must stay verbatim')
      const codeBlock = blocks.find((b) => b.kind === 'code')
      assert.equal(codeBlock?.text?.trim(), '<div><br/></div>', 'Fenced HTML code block must stay verbatim')

      // Stress 2,000 chapters (uncached unique chapters + O(tail) streaming split)
      const parseTimes = []
      for (let i = 0; i < 400; i++) {
        const dynamicDoc = `## 第 ${i + 1} 章：雨夜回声\n\n` + chapter
        const t0 = performance.now()
        const parsed = mod.nativeMarkdownBlocks(dynamicDoc, undefined, false)
        const splitOffset = mod.findStreamingMarkdownSplitOffset(dynamicDoc, 0)
        parseTimes.push(performance.now() - t0)
        assert.ok(parsed.length >= 5)
        assert.ok(splitOffset > 0 && splitOffset < dynamicDoc.length)
      }
      parseTimes.sort((a, b) => a - b)
      const coldP50 = percentileMs(parseTimes, 0.50)
      const coldP99 = percentileMs(parseTimes, 0.99)

      // Stress O(tail) incremental split on a 12,000-char growing chapter across 2,000 token ticks
      const bigChapter = Array.from({ length: 60 }, (_, idx) => `第 ${idx + 1} 段：雨点敲打铁皮屋檐，沈砚核对港口航运日志与怀表编号。\n\n`).join('')
      let stableOffset = 0
      const splitTicks = []
      for (let len = 40; len <= bigChapter.length; len += 6) {
        const slice = bigChapter.slice(0, len)
        const t0 = performance.now()
        const nextSplit = mod.findStreamingMarkdownSplitOffset(slice, stableOffset)
        if (nextSplit > stableOffset) stableOffset = nextSplit
        splitTicks.push(performance.now() - t0)
      }
      splitTicks.sort((a, b) => a - b)
      const splitP99 = percentileMs(splitTicks, 0.99)
      assert.ok(coldP99 < 15, `Cold Markdown chapter parse p99 must stay <15ms (was ${coldP99.toFixed(2)}ms)`)
      assert.ok(splitP99 < 1.0, `Incremental O(tail) split p99 must stay <1ms (was ${splitP99.toFixed(3)}ms)`)
      record(
        'Fix#7 Markdown+<br>+O(tail)',
        `400 cold chapters p50=${coldP50.toFixed(2)}ms p99=${coldP99.toFixed(2)}ms | ${splitTicks.length} incremental O(tail) ticks p99=${splitP99.toFixed(4)}ms`,
        true,
        { coldP50Ms: Number(coldP50.toFixed(3)), coldP99Ms: Number(coldP99.toFixed(3)), tailSplitP99Ms: Number(splitP99.toFixed(4)) },
      )
    }

    // -----------------------------------------------------------------------
    // 5. Fix #6 + Classic UI Mode (v0.1.39): Real State Toggle + Wiring + 100k Eval
    // -----------------------------------------------------------------------
    {
      // Verify real NativeImmersiveUI Classic UI toggle state
      assert.equal(mod.isHarmonyClassicUi(), false)
      mod.setHarmonyClassicUi(true)
      assert.equal(mod.isHarmonyClassicUi(), true)
      mod.setHarmonyClassicUi(false)
      assert.equal(mod.isHarmonyClassicUi(), false)

      // Verify full HarmonyOS Classic UI & alwaysExpandThinking wiring across all 5 files
      const checks = [
        [join(nativeDir, 'NativeSettings.ets'), ["export type NativeUiStyle = 'modern' | 'classic'", "store.put('uiStyle', settings.uiStyle)", "store.put('alwaysExpandThinking', settings.alwaysExpandThinking)"]],
        [join(nativeDir, 'NativeImmersiveUI.ets'), ['export function setHarmonyClassicUi', 'harmonyClassicUiEnabled || getEffectiveHarmonyVisualTier()']],
        [join(nativeDir, 'NativeMarkdown.ets'), ['@Prop classicUi: boolean = false', 'if (!this.loading || this.classicUi', 'this.classicUi ? 16 : 15']],
        [join(nativeDir, 'NativeToolTimelinePanel.ets'), ['@Prop classicUi: boolean = false', 'this.alwaysExpandThinking || this.classicUi', "Image($r('app.media.native_think'))"]],
        [join(pagesDir, 'NativeChat.ets'), ['private isClassicUi(): boolean', "this.label('界面风格', 'Interface style')", 'setHarmonyClassicUi(this.isClassicUi())', 'classicUi: this.isClassicUi()']],
      ]
      for (const [filePath, patterns] of checks) {
        const src = await readFile(filePath, 'utf8')
        for (const p of patterns) {
          assert.ok(src.includes(p), `Missing expected Classic UI pattern '${p}' in ${filePath}`)
        }
      }

      // 100,000 Classic vs Modern style toggle + thinking mode + spacing evaluations
      const t0 = performance.now()
      let acc = 0
      for (let i = 0; i < 100000; i++) {
        const classic = (i & 1) === 1
        mod.setHarmonyClassicUi(classic)
        const alwaysExpand = (i & 2) !== 0
        const processing = (i & 4) !== 0
        const mode = (alwaysExpand || mod.isHarmonyClassicUi()) ? 'expanded' : (processing ? 'preview' : 'collapsed')
        const gap = mod.isHarmonyClassicUi() ? 16 : 15
        acc += gap + (mode === 'expanded' ? 1 : 0)
      }
      mod.setHarmonyClassicUi(false)
      const evalMs = performance.now() - t0
      assert.ok(evalMs < 150, `100k Classic UI evaluations must stay <150ms (was ${evalMs.toFixed(2)}ms)`)
      record(
        'Fix#6 + ClassicUI Mode',
        `5-file wiring verified + 100,000 toggle/mode/gap evaluations in ${evalMs.toFixed(2)}ms (acc=${acc})`,
        true,
        { evaluations: 100000, elapsedMs: Number(evalMs.toFixed(2)) },
      )
    }

    const report = {
      timestamp: new Date().toISOString(),
      nodeVersion: process.version,
      bundleMs: Number(bundleMs.toFixed(1)),
      passed: results.every((r) => r.passed),
      results,
    }
    const reportPath = join(harmonyDir, 'harmony-perf-report.json')
    await writeFile(reportPath, JSON.stringify(report, null, 2) + '\n', 'utf8')

    if (process.env.GITHUB_STEP_SUMMARY) {
      const md = [
        '## HarmonyOS Single-Feature Performance Stress Report (v0.3.1)',
        '',
        '| Benchmark | Status | Measured Result |',
        '| --- | :---: | --- |',
        ...results.map((r) => `| ${r.name} | ${r.passed ? '✅' : '❌'} | \`${r.detail}\` |`),
        '',
      ].join('\n')
      await appendFile(process.env.GITHUB_STEP_SUMMARY, md, 'utf8')
    }

    console.log(`\n✅ ALL ${results.length}/${results.length} HarmonyOS single-feature performance benchmarks PASSED!`)
  } finally {
    await rm(tempDir, { recursive: true, force: true })
  }
}

runSuite().catch((err) => {
  console.error('❌ HarmonyOS performance stress test failed:', err)
  process.exit(1)
})
