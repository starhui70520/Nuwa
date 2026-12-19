/**
 * 模块职责：向仓库外高密度隔离暂存工程注入细粒度交互打点（`scaleTrace`）与自动化页面驱动片段（`InteractionPage.ets.inc`），支持 30 万会话实时中文打字检索、首屏预览抢先点击与连续会话切换延迟测量。
 * 调用链与依赖：前置执行 `./stage-dense.mjs`，随后对暂存目录中的 `EntryAbility.ets`、`NativeChatStorage.ets`、`NativeHistorySearch.ets`、`NativeSearchIndex.ets` 与 `NativeChat.ets` 实施锚点级源码插桩；同时作为 `stage-studio.mjs` 的上游依赖。
 * 核心约束：
 * 1. 校验暂存包 `bundleName === 'com.rankchord.nuwascale'`，确保所有 UI 计时探针与脚本化输入逻辑仅存在于一次性暂存目录，绝不污染正式生产构建。
 * 2. 每一处插桩锚点均断言唯一匹配（`split(anchor).length === 2`）。
 */
import { readFileSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import './stage-dense.mjs'

const root = resolve(process.argv[2])
const here = dirname(fileURLToPath(import.meta.url))
if (JSON.parse(readFileSync(join(root, 'AppScope/app.json5'), 'utf8')).app.bundleName !== 'com.rankchord.nuwascale') {
  throw new Error('Not the isolated scale package')
}
/** 对暂存工程内的指定 `.ets` 文件批量应用唯一锚点替换，并按需注入 `scaleTrace` `hilog` 打点辅助函数。 */
function transform(file, substitutions, withTrace = false) {
  const path = join(root, 'entry/src/main/ets', file + '.ets')
  let text = readFileSync(path, 'utf8').replaceAll('\r\n', '\n')
  for (const [anchor, replacement] of substitutions) {
    if (text.split(anchor).length !== 2) throw new Error('Unexpected source in ' + file + ': ' + anchor)
    text = text.replace(anchor, () => replacement)
  }
  if (withTrace) {
    text = "import { hidebug as scaleDebug, hilog as scaleLog } from '@kit.PerformanceAnalysisKit';\n" + text +
      "\nfunction scaleTrace(value: string): void {\n" +
      "  scaleLog.info(0x0000, 'NuwaDense', '%{public}s', value + ' at=' + Date.now());\n}\n"
  }
  writeFileSync(path, text)
}
const before = (anchor, prefix) => [anchor, prefix + anchor]
const after = (anchor, suffix) => [anchor, anchor + suffix]

transform('entryability/EntryAbility', [
  ["'read', 'ui'", "'read', 'ui', 'interaction', 'typing', 'switch'"],
  ["if (this.mode === 'ui') {", "if (this.mode === 'ui' || this.mode === 'interaction' || this.mode === 'typing' || this.mode === 'switch') {\n" +
    "      AppStorage.setOrCreate<string>('nuwa_interaction_mode', this.mode);\n" +
    "      AppStorage.setOrCreate<number>('nuwa_interaction', this.mode === 'ui' ? 0 : this.count);"],
])
transform('native/NativeChatStorage', [
  before('      return this.readConversation(context, id, true, true);',
    "      scaleTrace('selection short=' + small);\n"),
], true)
transform('native/NativeHistorySearch', [
  after('const parsed = parseSearchQuery(query);\n  if (!parsed || cancelled()) return hits;',
    "\n  const stamp = Date.now();\n  scaleTrace('query start=' + stamp);"),
  before('const plan = await index.plan(context, parsed, cancelled, catalog);',
    "scaleTrace('query preview=' + stamp + ' hits=' + (early?.size ?? 0));\n  "),
  after('const plan = await index.plan(context, parsed, cancelled, catalog);',
    "\n  scaleTrace('query postings=' + stamp + ' matches=' + plan.matches.size + ' cancelled=' + cancelled());"),
  before('await hydrateSearchPage(context, storage, query, hits, previewIds, cancelled, incomplete);',
    "scaleTrace('query ranked=' + stamp + ' hits=' + hits.size + ' pending=' + pending.length);\n  "),
  before('  return hits;\n}\n\nexport interface SearchBackfillHooks',
    "  scaleTrace('query hydrated=' + stamp + ' hits=' + hits.size);\n"),
], true)
transform('native/NativeSearchIndex', [
  before('let verified = 0;', 'let scanned = 0;\n    '),
  before('            after = id;', '            scanned++;\n'),
  before('if (completeOnly && this.cachedCoverage) return this.cachedCoverage;',
    "scaleTrace('revisions start=' + completeOnly + ' pss=' + scaleDebug.getPss());\n    "),
  after('    } catch {\n      revisions.clear();\n    }',
    "\n    scaleTrace('revisions end=' + completeOnly + ' count=' + scanned + ' verified=' + verified + ' retained=' + revisions.size + ' pss=' + scaleDebug.getPss());"),
  before('const plan: NativeSearchPlan = { revisions, matches, verifiedCatalog: verified() };',
    "scaleTrace('fts ready=' + verified() + ' cancelled=' + cancelled());\n    "),
], true)
const driver = readFileSync(join(here, 'InteractionPage.ets.inc'), 'utf8')
transform('pages/NativeChat', [
  before('  private changeSidebarQuery(value: string): void {', driver + '\n'),
  after('    void this.load();\n', '    this.beginScaleDriver();\n'),
  after('    this.sidebarQuery = query;', '\n    this.scaleInput(query);'),
  after('    this.sidebarSearch.schedule((): void => {',
    "\n      if (!this.scaleFirstFrame) this.scaleFirstRows = false;\n      this.scaleMark('scheduled');"),
  after('    this.sidebarRows = rows;\n    this.sidebarSections = createSidebarSections(this.sidebarRows);',
    '\n    this.scalePublished();'),
  after('if (!cancelled()) this.sidebarSearching = false;',
    "\n          if (!cancelled()) this.scaleMark('done');"),
  after('    this.lastSearchFrame = now;', '\n    const frameStart = Date.now();'),
  after('        this.lastSearchFrame = Date.now();\n        resolve();',
    '\n        this.scaleFrameCount++;\n        this.scaleFrameMs += Date.now() - frameStart;'),
  before('    const switched = this.history.activeId !== id;',
    "    if (targetMessageId) this.scaleMark('open');\n"),
  after('    this.blinkingJumpMessageId = targetId;', "\n    this.scaleMark('blink');"),
  before('          // Retry with the current history after the import replaces its snapshot.',
    '          if (this.scaleSwitchAt) this.scaleFallbacks++;\n'),
  after('      this.historyWritesPending--;',
    "\n      this.scaleSaveComplete();\n      if (!this.historyWritesPending && !this.hasPendingHistorySave()) " +
    "this.scaleMark('checkpoint');"),
], true)
console.log('Instrumented isolated page, storage and RDB timings')
