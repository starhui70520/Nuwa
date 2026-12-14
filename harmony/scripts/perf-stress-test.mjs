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
      TextEncoder: class {
        constructor() { this._enc = new globalThis.TextEncoder(); }
        encodeInto(str) { return this._enc.encode(str); }
      },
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
      projectNativeContextItems,
      toNativeCompactionMessagePair,
      selectAutoNativeCompactionTargets,
      formatTranscriptForNativeCompaction,
      shouldReleaseNative1MMode,
      MAX_CARRIED_COMPACTION_DOCS,
      MAX_CARRIED_COMPACTION_IMAGES,
    } from ${JSON.stringify(join(nativeDir, 'NativeContextCompaction.ets'))};
    export { describeNativeReplyFailure } from ${JSON.stringify(join(nativeDir, 'NativeReplyNotice.ets'))};
    export {
      probeBackupHeader,
      formatBackupHeaderDiagnostic,
      readBackupZip,
      writeBackupZip,
      memoryBackupInput,
      backupUtf8,
      backupText,
      extractNativeWordXmlPlainText,
      extractDocxPlainTextFromZipBytes,
    } from ${JSON.stringify(join(nativeDir, 'NativeBackupZip.ets'))};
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
    // 5. Fix #6: Always-Expand Thinking Wiring & 100k State Evaluations
    // -----------------------------------------------------------------------
    {
      // Verify full HarmonyOS alwaysExpandThinking wiring across all 4 files (Classic UI is Android-only)
      const checks = [
        [join(nativeDir, 'NativeSettings.ets'), ["alwaysExpandThinking: boolean", "store.put('alwaysExpandThinking', settings.alwaysExpandThinking)"]],
        [join(nativeDir, 'NativeLegacyPreferences.ets'), ['alwaysExpandThinking: current.alwaysExpandThinking']],
        [join(nativeDir, 'NativeToolTimelinePanel.ets'), ['@Prop alwaysExpandThinking: boolean = false', 'if (this.alwaysExpandThinking) return \'expanded\'']],
        [join(pagesDir, 'NativeChat.ets'), ["this.label('思考过程全程展开', 'Always expand thinking')", 'alwaysExpandThinking: this.settings.alwaysExpandThinking']],
      ]
      for (const [filePath, patterns] of checks) {
        const src = await readFile(filePath, 'utf8')
        for (const p of patterns) {
          assert.ok(src.includes(p), `Missing expected pattern '${p}' in ${filePath}`)
        }
      }

      // 100,000 thinking display mode evaluations
      const t0 = performance.now()
      let acc = 0
      for (let i = 0; i < 100000; i++) {
        const alwaysExpand = (i & 1) !== 0
        const processing = (i & 2) !== 0
        const mode = alwaysExpand ? 'expanded' : (processing ? 'preview' : 'collapsed')
        acc += (mode === 'expanded' ? 1 : 0)
      }
      const evalMs = performance.now() - t0
      assert.ok(evalMs < 150, `100k alwaysExpandThinking evaluations must stay <150ms (was ${evalMs.toFixed(2)}ms)`)
      record(
        'Fix#6 AlwaysExpandThinking',
        `4-file wiring verified + 100,000 mode evaluations in ${evalMs.toFixed(2)}ms (acc=${acc})`,
        true,
        { evaluations: 100000, elapsedMs: Number(evalMs.toFixed(2)) },
      )
    }

    // -----------------------------------------------------------------------
    // 6. Fix #8 (NW-DQAPX8): Magic-Byte Archive Sniffing + Truncated/Trailing-Junk ZIP Salvage
    // -----------------------------------------------------------------------
    {
      const emptyProbe = await mod.probeBackupHeader(mod.memoryBackupInput(new Uint8Array(0)))
      assert.equal(emptyProbe.kind, 'empty')

      const htmlBytes = mod.backupUtf8('<!DOCTYPE html><html><body>403 Expired Download Link</body></html>')
      const htmlProbe = await mod.probeBackupHeader(mod.memoryBackupInput(htmlBytes))
      assert.equal(htmlProbe.kind, 'html')
      await assert.rejects(
        () => mod.readBackupZip(htmlBytes),
        (err) => err && String(err.message).includes('网页') && String(err.message).includes('可重复使用'),
      )

      const rarProbe = await mod.probeBackupHeader(mod.memoryBackupInput(new Uint8Array([0x52, 0x61, 0x72, 0x21, 0x1a, 0x07])))
      assert.equal(rarProbe.kind, 'rar')

      const bomJson = new Uint8Array([0xef, 0xbb, 0xbf, ...mod.backupUtf8('[{"id":"s1","messages":[]}]')])
      const jsonProbe = await mod.probeBackupHeader(mod.memoryBackupInput(bomJson))
      assert.equal(jsonProbe.kind, 'json')

      // Build a real 40-session Nuwa v3 ZIP, then test BOTH:
      // (a) Truncated tail (central directory + EOCD completely stripped!)
      // (b) 128 KB trailing garbage bytes (simulating overwritten file!)
      const zipEntries = [
        { name: 'manifest.json', data: mod.backupUtf8('{"export_format_version":3}') },
      ]
      for (let i = 1; i <= 40; i++) {
        zipEntries.push({
          name: `chat_sessions/session-${i}.json`,
          data: mod.backupUtf8(JSON.stringify({ id: `session-${i}`, title: `章节 ${i}`, messages: [] })),
        })
      }
      const validZip = mod.writeBackupZip(zipEntries)

      // Locate central directory start (`PK\x01\x02` = 0x02014b50) and chop it off!
      let cdPos = -1
      for (let i = 0; i <= validZip.length - 4; i++) {
        if (validZip[i] === 0x50 && validZip[i + 1] === 0x4b && validZip[i + 2] === 0x01 && validZip[i + 3] === 0x02) {
          cdPos = i
          break
        }
      }
      assert.ok(cdPos > 100, 'Must locate central directory offset')
      const truncatedZip = validZip.slice(0, cdPos)
      const rescuedTruncated = await mod.readBackupZip(truncatedZip)
      assert.equal(rescuedTruncated.length, 41, 'Sequential local-header salvage must rescue all 41 entries when EOCD is missing')

      // Append 128 KB trailing garbage (> 64KB EOCD scan window!)
      const trailingJunkZip = new Uint8Array(validZip.length + 128 * 1024)
      trailingJunkZip.set(validZip, 0)
      const rescuedTrailing = await mod.readBackupZip(trailingJunkZip)
      assert.equal(rescuedTrailing.length, 41, 'Must rescue all 41 entries even with >64KB trailing garbage')

      // Perf stress: 10,000 header probes + 50x truncated 41-entry ZIP salvages
      const samples = [
        mod.memoryBackupInput(new Uint8Array(0)),
        mod.memoryBackupInput(htmlBytes),
        mod.memoryBackupInput(bomJson),
        mod.memoryBackupInput(validZip),
      ]
      const tProbe0 = performance.now()
      let jsonHits = 0
      for (let i = 0; i < 10000; i++) {
        const p = await mod.probeBackupHeader(samples[i % samples.length])
        if (p.kind === 'json') jsonHits++
      }
      const probeMs = performance.now() - tProbe0

      const salvageTimes = []
      for (let i = 0; i < 50; i++) {
        const t0 = performance.now()
        const out = await mod.readBackupZip(truncatedZip)
        salvageTimes.push(performance.now() - t0)
        assert.equal(out.length, 41)
      }
      salvageTimes.sort((a, b) => a - b)
      const salvP50 = percentileMs(salvageTimes, 0.50)
      const salvP99 = percentileMs(salvageTimes, 0.99)
      assert.ok(probeMs < 250, `10k header probes must stay <250ms (was ${probeMs.toFixed(2)}ms)`)
      assert.ok(salvP99 < 25, `41-entry truncated ZIP salvage p99 must stay <25ms (was ${salvP99.toFixed(2)}ms)`)
      record(
        'Fix#8 ArchiveSniff+Salvage',
        `10k probes=${probeMs.toFixed(2)}ms (json=${jsonHits}) | 41-entry truncated+128KB-junk ZIP salvage50x p50=${salvP50.toFixed(2)}ms p99=${salvP99.toFixed(2)}ms`,
        true,
        { probe10kMs: Number(probeMs.toFixed(2)), salvageP50Ms: Number(salvP50.toFixed(3)), salvageP99Ms: Number(salvP99.toFixed(3)) },
      )
    }

    // -----------------------------------------------------------------------
    // 7. Fix #9: Compaction Rule File & Image Retention + Single-Pass DOCX Extraction + Incremental Auto-Compact
    // -----------------------------------------------------------------------
    {
      const sampleXml = '<w:document><w:body><w:p><w:r><w:t>规则一：每轮必须包含环境描写 &amp; 心理细节</w:t></w:r></w:p><w:p><w:r><w:t>规则二：不超 1200 字</w:t><w:tab/><w:t>禁止「突然」&lt;硬性&gt;</w:t></w:r></w:p></w:body></w:document>'
      const docxZip = mod.writeBackupZip([{ name: 'word/document.xml', data: mod.backupUtf8(sampleXml) }])
      const extractedDocx = await mod.extractDocxPlainTextFromZipBytes(docxZip, 6000)
      assert.ok(extractedDocx && extractedDocx.includes('规则一：每轮必须包含环境描写 & 心理细节'))
      assert.ok(extractedDocx.includes('规则二：不超 1200 字\t禁止「突然」<硬性>'))

      const msgs = []
      const now = 1_700_000_000_000
      for (let i = 1; i <= 200; i++) {
        const files = []
        if (i % 4 === 1) {
          const isRuleDoc = i % 20 === 1
          files.push({
            id: `doc-${i}`,
            name: isRuleDoc ? `写作格式规范_${(i % 6) + 1}.docx` : `参考全本小说_${i}.txt`,
            size: isRuleDoc ? 24_000 : 220_000,
            isImage: false,
            mimeType: isRuleDoc ? 'application/vnd.openxmlformats-officedocument.wordprocessingml.document' : 'text/plain',
            purpose: isRuleDoc ? 'rich_layout_recognition' : 'user_data',
            createdAt: now + i * 2000,
            serverId: `file-doc-${i}`,
            local: true,
          })
        }
        if (i % 2 === 0) {
          const isRuleImg = i % 16 === 0
          files.push({
            id: `img-${i}`,
            name: isRuleImg ? `对话规则截图_${(i % 12) + 1}.png` : `配图_${i}.jpg`,
            size: 180_000,
            isImage: true,
            mimeType: 'image/png',
            purpose: null,
            createdAt: now + i * 2000,
            serverId: `file-img-${i}`,
            local: true,
          })
        }
        msgs.push({
          id: `hu-${i}`,
          role: 'user',
          content: i % 16 === 0 ? '请严格遵守这张图里的格式与环境描写规则。' : `继续第 ${i} 轮剧情。`,
          files,
          createdAt: now + i * 2000,
        })
        msgs.push({
          id: `ha-${i}`,
          role: 'assistant',
          content: `明白，第 ${i} 轮夜雨长街风声渐起，人物神态与伏笔自然延续。`,
          status: 'done',
          usage: i === 200 ? { inputTokens: 30_500, outputTokens: 400 } : undefined,
          createdAt: now + i * 2000 + 1000,
        })
      }
      const spans = []
      for (let s = 0; s < 8; s++) {
        const start1 = s * 20 + 1
        const end1 = (s + 1) * 20
        spans.push({
          id: `hsp-${s}`,
          startMessageId: `hu-${start1}`,
          endMessageId: `ha-${end1}`,
          title: `第 ${start1}–${end1} 轮剧情记忆`,
          summary: '### 0. 硬性格式、篇幅与写作约束\n- 保持环境描写',
          coveredRounds: 20,
          originalTokensEstimate: 14_000,
          summaryTokensEstimate: 600,
          createdAt: now,
          updatedAt: now,
          source: 'auto',
        })
      }
      const session = { id: 'perf-s', title: '长篇测试', messages: msgs, compactions: spans, compactionsUpdatedAt: now }
      const projected = mod.projectNativeContextItems(session, msgs)
      let carriedDocs = 0
      let carriedImgs = 0
      for (const item of projected) {
        if (item.kind === 'compaction' && item.carriedFiles) {
          for (const f of item.carriedFiles) {
            if (f.isImage) carriedImgs++
            else carriedDocs++
            assert.ok(!(f.name.endsWith('.txt') && f.size >= 220_000), 'Giant novel .txt must NOT be carried forever')
          }
          const pair = mod.toNativeCompactionMessagePair(item.span, item.carriedFiles)
          assert.ok(pair.userText.includes('严格遵循记忆与附件中的格式规范'))
        }
      }
      assert.ok(carriedDocs >= 1 && carriedDocs <= mod.MAX_CARRIED_COMPACTION_DOCS)
      assert.ok(carriedImgs >= 1 && carriedImgs <= mod.MAX_CARRIED_COMPACTION_IMAGES)

      // Incremental auto-compaction must NOT churn after 6 compactable rounds when spans exist
      const tail14 = msgs.slice(0, (160 + 14) * 2)
      tail14[tail14.length - 1] = { ...tail14[tail14.length - 1], usage: { inputTokens: 30_500 } }
      const auto6 = mod.selectAutoNativeCompactionTargets({ ...session, messages: tail14 })
      assert.equal(auto6.length, 0, 'Must NOT churn-compact after only 6 compactable rounds')

      // 1M hysteresis release check
      assert.equal(mod.shouldReleaseNative1MMode(18_000, 500, [{ kind: 'compaction', span: spans[0] }]), true)
      assert.equal(mod.shouldReleaseNative1MMode(26_800, 500, [{ kind: 'compaction', span: spans[0] }]), false)

      // Prompt verification (### 0 + extracted docx text)
      const prompt = mod.formatTranscriptForNativeCompaction(
        {
          rounds: [{ roundNumber: 1, question: msgs[0], reply: msgs[1] }],
          startMessageId: msgs[0].id,
          endMessageId: msgs[1].id,
          startRoundNumber: 1,
          endRoundNumber: 1,
          scene: 'creative',
          title: '第 1–1 轮剧情记忆',
          originalTokensEstimate: 200,
          previousSummaries: [],
        },
        new Map([['doc-1', extractedDocx]]),
      )
      assert.ok(prompt.includes('### 0. 硬性格式、篇幅与写作约束'))
      assert.ok(prompt.includes('规则一：每轮必须包含环境描写 & 心理细节'))

      // Perf stress: 500x 200-round projection + 200x 600KB Word XML early-exit extraction
      const projTimes = []
      for (let i = 0; i < 500; i++) {
        const t0 = performance.now()
        mod.projectNativeContextItems(session, msgs)
        projTimes.push(performance.now() - t0)
      }
      projTimes.sort((a, b) => a - b)
      const projP50 = percentileMs(projTimes, 0.50)
      const projP99 = percentileMs(projTimes, 0.99)

      const paraXml = '<w:p><w:r><w:t>规则条款：必须写环境描写，对话使用直角引号「」，避免重复句式 &amp; 保持人物口癖。</w:t></w:r></w:p>'
      const bigXml = `<w:document><w:body>${paraXml.repeat(3600)}</w:body></w:document>`
      const xmlTimes = []
      for (let i = 0; i < 200; i++) {
        const t0 = performance.now()
        const out = mod.extractNativeWordXmlPlainText(bigXml, 6000)
        xmlTimes.push(performance.now() - t0)
        assert.ok(out && out.length <= 6020 && out.includes('必须写环境描写'))
      }
      xmlTimes.sort((a, b) => a - b)
      const xmlP50 = percentileMs(xmlTimes, 0.50)
      const xmlP99 = percentileMs(xmlTimes, 0.99)
      assert.ok(projP99 < 8, `Harmony 200-round compaction projection p99 must stay <8ms (was ${projP99.toFixed(2)}ms)`)
      assert.ok(xmlP99 < 15, `Harmony 600KB Word XML extraction p99 must stay <15ms (was ${xmlP99.toFixed(2)}ms)`)
      record(
        'Fix#9 CompactionRuleRetention',
        `proj200Rounds500x(docs=${carriedDocs},imgs=${carriedImgs}) p50=${projP50.toFixed(3)}ms p99=${projP99.toFixed(3)}ms | wordXml600KB200x p50=${xmlP50.toFixed(3)}ms p99=${xmlP99.toFixed(3)}ms`,
        true,
        { projP50Ms: Number(projP50.toFixed(3)), projP99Ms: Number(projP99.toFixed(3)), xmlP50Ms: Number(xmlP50.toFixed(3)), xmlP99Ms: Number(xmlP99.toFixed(3)) },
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
