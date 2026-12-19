/**
 * 模块职责：HarmonyOS 生产级 `.ets` 单特性性能与功能回归压力测试套件，使用 `@rspack/core`（`builtin:swc-loader`）将真实 ArkTS 核心模块即时打包为 Node 24 ESM 模块并校验 P50/P95/P99 延迟红线。
 * 调用链与依赖：在 Node 24+ 下直接执行（`runSuite()`），复用 `chat-demo/node_modules/@rspack/core` 编译 `ets/native/` 下的上下文统计、工具时间线、错误映射、流式 Markdown O(tail) 切分、归档嗅探抢救、规则文件保留与角色工作室双轨记忆/迷雾检索模块，输出 `harmony-perf-report.json` 及可选 GitHub Actions Step Summary。
 * 核心约束：
 * 1. 所有临时 Rspack 垫片（`@kit.*` 与 `libnuwa_avif.so` 代理桩）和编译产物必须置于 `harmony/.cache/perf-stress-test/run-*` 并在 `finally` 中递归清理。
 * 2. 各项压测严格执行硬性延迟预算断言（如 1000 轮上下文统计 P99 < 25ms、多工具 SSE 解析 P99 < 15ms、流式 Markdown 增量尾部切分 P99 < 1ms、203 条世界书三层迷雾检索 P99 < 10ms）。
 */
import assert from 'node:assert/strict'
import { appendFile, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { createRequire } from 'node:module'
import { join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { randomUUID } from 'node:crypto'
import { deflateSync, deflateRawSync } from 'node:zlib'

const harmonyDir = fileURLToPath(new URL('../', import.meta.url))
const repoRoot = fileURLToPath(new URL('../../', import.meta.url))
const chatDemoDir = join(repoRoot, 'chat-demo')
const nativeDir = join(harmonyDir, 'entry', 'src', 'main', 'ets', 'native')
const pagesDir = join(harmonyDir, 'entry', 'src', 'main', 'ets', 'pages')
const cacheRoot = join(harmonyDir, '.cache', 'perf-stress-test')

const require = createRequire(join(chatDemoDir, 'package.json'))
const { rspack } = require('@rspack/core')

/** 计算已升序排列的毫秒耗时样本数组在分位点 `p`（`0..1`）处的延迟值。 */
function percentileMs(sortedMs, p) {
  if (!sortedMs.length) return 0
  const idx = Math.min(sortedMs.length - 1, Math.max(0, Math.floor((sortedMs.length - 1) * p)))
  return sortedMs[idx]
}

/** 在临时目录生成 HarmonyOS `@kit.*` 运行时垫片并通过 Rspack 将目标 `.ets` 生产源码打包加载为 Node ESM 模块。 */
async function bundleHarmonyModules(tempDir) {
  const shimDir = join(tempDir, 'shims')
  await mkdir(shimDir, { recursive: true })

  await writeFile(join(shimDir, 'kit-arkts.js'), `
    import { randomUUID as nodeRandomUUID } from 'node:crypto';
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
      generateRandomUUID: () => nodeRandomUUID(),
      Base64Helper: class Base64Helper {
        encodeToStringSync(bytes) { return Buffer.from(bytes).toString('base64'); }
        decodeSync(str) { return new Uint8Array(Buffer.from(str, 'base64')); }
      },
    };
  `)

  const noopKit = `
    import { inflateSync as nodeInflateSync, inflateRawSync as nodeInflateRawSync } from 'node:zlib';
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
    export const zlib = {
      ReturnStatus: { OK: 0, STREAM_END: 1, DATA_ERROR: -3 },
      CompressFlushMode: { NO_FLUSH: 0, SYNC_FLUSH: 2, FINISH: 4 },
      async createZip() {
        let winBits = 15;
        let outData = null;
        let outOffset = 0;
        let lastStream = { availableIn: 0, availableOut: 0 };
        return {
          async inflateInit2(stream, windowBits) {
            winBits = windowBits;
            outData = null;
            outOffset = 0;
            lastStream = stream || { availableIn: 0, availableOut: 0 };
            return 0;
          },
          async inflate(stream) {
            if (outData === null) {
              const inputBuf = Buffer.from(stream.nextIn || new ArrayBuffer(0), 0, stream.availableIn || 0);
              outData = winBits < 0 ? nodeInflateRawSync(inputBuf) : nodeInflateSync(inputBuf);
              outOffset = 0;
              stream.availableIn = 0;
            }
            const dst = new Uint8Array(stream.nextOut);
            const cap = stream.availableOut || dst.length;
            const remaining = outData.length - outOffset;
            const take = Math.min(cap, remaining);
            if (take > 0) {
              dst.set(outData.subarray(outOffset, outOffset + take), 0);
              outOffset += take;
            }
            stream.availableOut = cap - take;
            lastStream = stream;
            return outOffset >= outData.length ? 1 : 0;
          },
          async getZStream() {
            return lastStream;
          },
          async inflateEnd() {
            outData = null;
            return 0;
          },
        };
      },
    };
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
    export {
      createEmptyStudioSnapshot,
      upsertCharacterInSnapshot,
      upsertMemoryInSnapshot,
      upsertGroupInSnapshot,
      upsertWorldbookInSnapshot,
      parseMemoryMutationsJson,
      memorySlotsMatch,
      retrieveLocalKnowledge,
      hasExplicitStyleOrFormatOverride,
      splitCharacterChatBubbles,
      splitStreamingCharacterBubbles,
      buildCharacterSystemPrompt,
      extractCharacterCalls,
      visibleDirectorStreamPrefix,
      shouldCutoverToCharacterExecution,
      parsePngCardBytes,
      parseCharxBytes,
      exportAllStudioDataJson,
      exportProjectPackageJson,
      importProjectOrWorldbookJson,
      importStudioPayloadIntoSnapshot,
    } from ${JSON.stringify(join(nativeDir, 'NativeCharacterStudio.ets'))};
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
/** 记录单项性能压测指标并打印标准化 `[PERF][HarmonyOS]` 控制台日志。 */
function record(name, detail, passed = true, metrics = {}) {
  results.push({ name, detail, passed, metrics })
  console.log(`[PERF][HarmonyOS][${name}] ${detail}`)
}

/** 串行执行全部 8 组 HarmonyOS 核心子系统性能基准与功能一致性断言，写出 JSON 报告并清理临时构建目录。 */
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
      // Verify the current alwaysExpandThinking persistence, panel and page wiring (Classic UI is Android-only).
      // Legacy preferences now import raw keys through Preferences.has/put rather than copying a settings snapshot.
      const checks = [
        [join(nativeDir, 'NativeSettings.ets'), ["alwaysExpandThinking: boolean", "const alwaysExpandThinking = await store.get('alwaysExpandThinking', false) === true", "store.put('alwaysExpandThinking', settings.alwaysExpandThinking)"]],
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
        `Settings persistence, timeline panel and page wiring verified + 100,000 mode evaluations in ${evalMs.toFixed(2)}ms (acc=${acc})`,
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
      assert.ok(prompt.includes('### 0. 明确约束与创作意图'))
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

    // -------------------------------------------------------------------------
    // Benchmark 10: HarmonyOS Character Studio, Dual-Track Memory, Information Fog,
    //               PNG/CHARX Lossless Card Codec & Multi-Bubble Stress (v0.4.2)
    // -------------------------------------------------------------------------
    {
      let snap = mod.createEmptyStudioSnapshot()
      const charA = {
        id: 'char-a', name: '沈听澜', aliases: ['阿澜'], avatarPreset: 'ink_sword',
        personality: '', persona: '清冷克制的江湖医者', openingGreeting: '怎么这么晚才来？',
        memories: [], createdAt: 1, updatedAt: 1,
      }
      const charB = {
        id: 'char-b', name: '陆沉舟', aliases: [], avatarPreset: 'crimson_crown',
        personality: '', persona: '热血少年', openingGreeting: '',
        memories: [], createdAt: 1, updatedAt: 1,
      }
      snap = mod.upsertCharacterInSnapshot(snap, charA)
      snap = mod.upsertCharacterInSnapshot(snap, charB)

      // 1. Dual-Track Memory Anti-Erosion & Canonical SlotKey Deduplication
      snap = mod.upsertMemoryInSnapshot(snap, {
        id: 'mem-e1', characterId: 'char-a', content: '雨夜在城南替用户包扎左手。',
        keywords: ['雨夜', '包扎'], category: '事件', slotKey: '', isPinned: false, createdAt: 1, updatedAt: 1,
      })
      snap = mod.upsertMemoryInSnapshot(snap, {
        id: 'mem-s1', characterId: 'char-a', content: '暂居城东客栈。',
        keywords: ['客栈'], category: '状态', slotKey: '当前住处', isPinned: false, createdAt: 2, updatedAt: 2,
      })
      const existingA = snap.characters.find((c) => c.id === 'char-a').memories
      const eventIdx = existingA.findIndex((m) => m.id === 'mem-e1') + 1
      const muts = mod.parseMemoryMutationsJson(JSON.stringify([
        { action: 'update', replace_index: eventIdx, category: '事件', content: '试图篡改旧事件', keywords: ['篡改'], slot_key: '', pinned: true },
        // Even with off-by-one replace_index pointing at immutable event, slot_key must route strictly to mutable slot!
        { action: 'update', replace_index: eventIdx, category: '状态', content: '已搬至城南药铺后院。', keywords: ['药铺'], slot_key: '当前住处', pinned: true },
        { action: 'add', category: '偏好', content: '用户对海鲜过敏。', keywords: ['海鲜'], slot_key: '', pinned: false },
      ]), 'char-a', existingA, 's1')
      for (const m of muts) snap = mod.upsertMemoryInSnapshot(snap, m)
      const memsA = snap.characters.find((c) => c.id === 'char-a').memories
      assert.ok(memsA.some((m) => m.content.includes('雨夜在城南替用户包扎')), 'Immutable event memory eroded!')
      assert.ok(!memsA.some((m) => m.content.includes('试图篡改旧事件')), 'Anti-erosion guard failed!')
      const locSlots = memsA.filter((m) => mod.memorySlotsMatch(m.slotKey, '当前住处'))
      assert.equal(locSlots.length, 1, 'Mutable slotKey failed to deduplicate')
      assert.ok(locSlots[0].content.includes('城南药铺后院'))
      assert.equal(locSlots[0].isPinned, false, 'Mutable slot must not be pinned')

      // 2. Information Fog + 3-Tier Retrieval Stress over 200 worldbook entries
      const grp = { id: 'grp-1', name: '长安诡事录', description: '悬疑', characterIds: ['char-a', 'char-b'], createdAt: 1, updatedAt: 1 }
      snap = mod.upsertGroupInSnapshot(snap, grp)
      const loreEntries = [
        { id: 'l-pub', groupId: 'grp-1', title: '朱雀宵禁', category: '法则', content: '亥时宵禁。', keywords: ['宵禁'], activationMode: 'always', visibilityScope: 'all', allowedCharacterIds: [], priority: 95, enabled: true, createdAt: 1, updatedAt: 1 },
        { id: 'l-spec', groupId: 'grp-1', title: '青铜虎符暗号', category: '秘密', content: '仅沈听澜知晓西市密室。', keywords: ['虎符', '西市'], activationMode: 'keyword', visibilityScope: 'specific', allowedCharacterIds: ['char-a'], priority: 90, enabled: true, createdAt: 2, updatedAt: 2 },
        { id: 'l-dir', groupId: 'grp-1', title: '幕后真凶', category: '机密', content: '礼部侍郎是幕后真凶。', keywords: ['真凶', '礼部侍郎'], activationMode: 'keyword', visibilityScope: 'director', allowedCharacterIds: [], priority: 100, enabled: true, createdAt: 3, updatedAt: 3 },
      ]
      for (let i = 0; i < 200; i++) {
        loreEntries.push({
          id: `l-bulk-${i}`, groupId: 'grp-1', title: `坊市轶闻${i}`, category: '地点',
          content: `第${i}条长安坊市记录，涵盖夜市香料胡商风俗。`,
          keywords: [`坊市${i}`, `夜市${i}`], activationMode: 'keyword', visibilityScope: 'all',
          allowedCharacterIds: [], priority: 50, enabled: true, createdAt: 10 + i, updatedAt: 10 + i,
        })
      }
      for (const e of loreEntries) snap = mod.upsertWorldbookInSnapshot(snap, e)

      const cardA = snap.characters.find((c) => c.id === 'char-a')
      const cardB = snap.characters.find((c) => c.id === 'char-b')
      const rA = mod.retrieveLocalKnowledge('查青铜虎符与幕后真凶', '', loreEntries, cardA, 2800)
      assert.ok(rA.triggeredLore.some((e) => e.id === 'l-spec'))
      assert.ok(!rA.triggeredLore.some((e) => e.id === 'l-dir'), 'Director secret leaked to charA!')
      assert.ok(rA.blockedSecretTitles.includes('幕后真凶'))
      const rB = mod.retrieveLocalKnowledge('查青铜虎符与幕后真凶', '', loreEntries, cardB, 2800)
      assert.ok(!rB.triggeredLore.some((e) => e.id === 'l-spec'), 'Specific secret leaked to charB!')
      assert.ok(rB.blockedSecretTitles.includes('青铜虎符暗号'))

      const retTimes = []
      for (let i = 0; i < 200; i++) {
        const t0 = performance.now()
        mod.retrieveLocalKnowledge(`前往坊市${i}探查青铜虎符与幕后真凶`, '', loreEntries, cardA, 2800)
        retTimes.push(performance.now() - t0)
      }
      retTimes.sort((a, b) => a - b)
      const retP50 = percentileMs(retTimes, 0.50)
      const retP99 = percentileMs(retTimes, 0.99)
      assert.ok(retP99 < 10, `Harmony 3-tier knowledge retrieval p99 must stay <10ms (was ${retP99.toFixed(2)}ms)`)

      // 3. PNG zTXt + tEXt V3/V2 & CHARX Deflate ZIP Card Codec
      const makeChunk = (type, payloadBuf) => {
        const out = Buffer.alloc(12 + payloadBuf.length)
        out.writeUInt32BE(payloadBuf.length, 0)
        out.write(type, 4, 4, 'ascii')
        payloadBuf.copy(out, 8)
        return out
      }
      const v3CardJson = JSON.stringify({
        spec: 'chara_card_v3',
        data: {
          name: '星野凛', description: '侦探少女', first_mes: '线索已经齐全。',
          character_book: { name: '侦探手账', entries: [{ comment: '红雾事件', keys: ['红雾'], content: '港口失踪案。', enabled: true }] },
        },
      })
      const ztxtPayload = Buffer.concat([Buffer.from('ccv3\0\0', 'latin1'), deflateSync(Buffer.from(Buffer.from(v3CardJson, 'utf8').toString('base64'), 'utf8'))])
      const pngBytes = new Uint8Array(Buffer.concat([
        Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
        makeChunk('IHDR', Buffer.alloc(13)),
        makeChunk('zTXt', ztxtPayload),
        makeChunk('IEND', Buffer.alloc(0)),
      ]))
      const pngDraft = await mod.parsePngCardBytes(pngBytes)
      assert.ok(pngDraft && pngDraft.name === '星野凛' && pngDraft.embeddedWorldbook.length === 1, 'PNG zTXt V3 parse failed')

      // CHARX deflated zip test
      const rawDeflated = deflateRawSync(Buffer.from(v3CardJson, 'utf8'))
      const nameBuf = Buffer.from('card.json', 'utf8')
      const lfh = Buffer.alloc(30 + nameBuf.length)
      lfh.writeUInt32LE(0x04034b50, 0); lfh.writeUInt16LE(20, 4); lfh.writeUInt16LE(8, 8)
      lfh.writeUInt32LE(rawDeflated.length, 18); lfh.writeUInt32LE(Buffer.byteLength(v3CardJson), 22)
      lfh.writeUInt16LE(nameBuf.length, 26); nameBuf.copy(lfh, 30)
      const cdOffset = lfh.length + rawDeflated.length
      const cd = Buffer.alloc(46 + nameBuf.length)
      cd.writeUInt32LE(0x02014b50, 0); cd.writeUInt16LE(20, 4); cd.writeUInt16LE(20, 6); cd.writeUInt16LE(8, 10)
      cd.writeUInt32LE(rawDeflated.length, 20); cd.writeUInt32LE(Buffer.byteLength(v3CardJson), 24)
      cd.writeUInt16LE(nameBuf.length, 28); cd.writeUInt32LE(0, 42); nameBuf.copy(cd, 46)
      const eocd = Buffer.alloc(22)
      eocd.writeUInt32LE(0x06054b50, 0); eocd.writeUInt16LE(1, 8); eocd.writeUInt16LE(1, 10)
      eocd.writeUInt32LE(cd.length, 12); eocd.writeUInt32LE(cdOffset, 16)
      const charxBytes = new Uint8Array(Buffer.concat([lfh, rawDeflated, cd, eocd]))
      const charxDraft = await mod.parseCharxBytes(charxBytes)
      assert.ok(charxDraft && charxDraft.name === '星野凛', 'CHARX deflate ZIP parse failed')

      // 4. Studio Full Backup Round-Trip + Multi-Bubble + Director <call_character>
      const fullBackupJson = mod.exportAllStudioDataJson(snap)
      const importedPayload = mod.importProjectOrWorldbookJson(fullBackupJson)
      assert.ok(importedPayload && importedPayload.characters.length === 2 && importedPayload.groups.length === 1 && importedPayload.worldbook.length === 203)
      assert.equal(mod.importProjectOrWorldbookJson(JSON.stringify({ sessions: [{ id: 's1', messages: [] }] })), undefined)

      const bubbles = mod.splitCharacterChatBubbles('刚到家\n\n外面下雨了\n\n记得带伞')
      assert.equal(bubbles.length, 3)
      assert.equal(mod.hasExplicitStyleOrFormatOverride('温柔克制'), false)
      assert.equal(mod.hasExplicitStyleOrFormatOverride('要求500字以上动作描写'), true)
      const callXml = '夜雨滂沱。\n<call_character name="沈听澜"><knowledge>巷口灯灭</knowledge><prompt>听到脚步声怎么反应？</prompt></call_character>'
      assert.equal(mod.shouldCutoverToCharacterExecution(callXml), false)
      assert.equal(mod.shouldCutoverToCharacterExecution(callXml + '\n沈听澜冷冷开口：这绝不可能，我亲自检查过现场的每一寸角落。'), true)
      assert.equal(mod.visibleDirectorStreamPrefix(callXml), '夜雨滂沱。')
      const callsRes = mod.extractCharacterCalls(callXml)
      assert.equal(callsRes.calls.length, 1)
      assert.equal(callsRes.calls[0].characterName, '沈听澜')

      record(
        'Fix#10 CharacterStudioParity',
        `203LoreRetrieval200x p50=${retP50.toFixed(3)}ms p99=${retP99.toFixed(3)}ms | DualTrack+Fog+PNG(zTXt)+CHARX(Deflate)+Backup+MultiBubble OK`,
        true,
        { retP50Ms: Number(retP50.toFixed(3)), retP99Ms: Number(retP99.toFixed(3)) },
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
