/**
 * 模块职责：在交互插桩隔离工程（`stage-interaction.mjs`）之上配置 27 万绑定 / 30 万会话规模的创作工作室（Character Studio）性能与导入基准变体。
 * 调用链与依赖：前置运行 `./stage-interaction.mjs`，拷贝 `StudioProbe.ets` 并向暂存版 `EntryAbility.ets`、`NativeChat.ets` 及 `NativeCharacterStudioStorage.ets` 注入 `StudioPage.ets.inc`（及可选 `--sample-lookups`、`--startup-save`、`--sample-parser`、`--sample-import` 专项采样代码）。
 * 核心约束：
 * 1. 使用独立的工作室状态目录命名空间，且 `--startup-save` 再额外隔离至专属目录进行双次冷启动往返校验，严禁覆写主夹具。
 * 2. `--sample-import` 变体仅暴露四个只读绑定解析探针模式，从入口层禁用任何夹具写入模式。
 */
import { copyFileSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import './stage-interaction.mjs'

const here = dirname(fileURLToPath(import.meta.url))
const root = resolve(process.argv[2])
const ets = join(root, 'entry/src/main/ets')
if (JSON.parse(readFileSync(join(root, 'AppScope/app.json5'), 'utf8')).app.bundleName !== 'com.rankchord.nuwascale') {
  throw new Error('Isolated benchmark package expected')
}
/** 在暂存工程目标 `.ets` 文件中执行归一化换行后的唯一字符串锚点替换。 */
function replace(file, from, to) {
  const path = join(ets, file + '.ets')
  const body = readFileSync(path, 'utf8').replaceAll('\r\n', '\n')
  if (body.split(from).length !== 2) throw new Error('Unexpected ' + file + ' definition: ' + from)
  writeFileSync(path, body.replace(from, () => to))
}

const entry = 'entryability/EntryAbility'
const page = 'pages/NativeChat'
copyFileSync(join(here, 'StudioProbe.ets'), join(ets, 'entryability/StudioProbe.ets'))
replace('native/NativeCharacterStudioStorage', "'nuwa-character-studio'", "'scale-studio-membership'")
replace(entry, "import { window }", "import { seedStudioFixture } from './StudioProbe';\nimport { window }")
replace(entry, "['seed', 'index', 'read', 'ui', 'interaction', 'typing', 'switch']", "['studio-seed', 'studio-read', 'studio-search', 'ui']")
replace(entry, "this.mode === 'ui' || this.mode === 'interaction'", "this.mode === 'ui' || this.mode === 'studio-read' || this.mode === 'studio-search'")
replace(entry, '      new DenseProbe().run(this.context, this.mode, this.count).catch((e: Error): void => {',
  '      void seedStudioFixture(this.context, this.count).catch((e: Error): void => {')
replace(page, 'import { hidebug as scaleDebug,', "import { traceStudio, studioFixtureProject } from '../entryability/StudioProbe';\nimport { hidebug as scaleDebug,")
replace(page, '  private beginScaleDriver(): void {',
  readFileSync(join(here, 'StudioPage.ets.inc'), 'utf8') + '\n  private beginScaleDriver(): void {')
replace(page, "const driver = mode === 'switch'", "const driver = mode === 'studio-read' || mode === 'studio-search' ? this.runStudioDriver(size) : mode === 'switch'")
replace(page, '    const sessions = this.history.sessions;\n    const directory = partitionSidebarSessions',
  '    const studioStarted = Date.now();\n    const sessions = this.history.sessions;\n    const directory = partitionSidebarSessions')
replace(page, '    this.sidebarProjectChats = directory.searchableProjects;',
  '    this.sidebarProjectChats = directory.searchableProjects;\n' +
  "    if (this.studioSnapshot.bindings.length) traceStudio('studio partition=' + (Date.now() - studioStarted) + ' rows=' + sessions.length);")
replace(page, '      const stored = await this.studioStorage.load(context);',
  "      const studioLoading = Date.now();\n      traceStudio('studio reading=true');\n" +
  "      const stored = await this.studioStorage.load(context);\n" +
  "      traceStudio('studio disk=' + (Date.now() - studioLoading) + ' links=' + stored.bindings.length);\n" +
  "      const studioLoaded = Date.now();")
replace(page, '      this.studioSnapshot = resolveStudioBindings(stored, this.history.sessions);',
  "      this.studioSnapshot = resolveStudioBindings(stored, this.history.sessions);\n" +
  "      traceStudio('studio resolved=' + (Date.now() - studioLoaded));")
// Keep the same 64 lookups and all assertions. Optional per-call spacing makes
// a slow baseline measurable without one long timer task hiding which read stalled.
if (process.argv[4] === '--sample-lookups') {
  replace(page, '    let lookupMs = 0;', "    scaleTrace('studio lookupStart=64');\n    let lookupMs = 0;")
  replace(page, '      lookupMs += Date.now() - before;',
    "      const took = Date.now() - before;\n      lookupMs += took;\n" +
    "      scaleTrace('studio probe=' + i + ' elapsedMs=' + took);")
  replace(page, '      if (i % 4 === 3) await this.scalePause(1);', '      await this.scalePause(16);')
}
// Run twice after a separate seed. The second cold start must observe the
// first edit and restore exactly the original bytes. Never touch the main fixture.
if (process.argv[4] === '--startup-save') {
  replace('native/NativeCharacterStudioStorage', "'scale-studio-membership'", "'scale-studio-startup'")
  replace('entryability/StudioProbe', '/scale-studio-membership/', '/scale-studio-startup/')
  const marker = '      const stored = await this.studioStorage.load(context);'
  replace(page, marker, marker + `
      if (AppStorage.get<string>('nuwa_interaction_mode') === 'studio-read') {
        const started = Date.now();
        const first = stored.characters[0];
        if (context.abilityInfo.bundleName !== 'com.rankchord.nuwascale' ||
          stored.bindings.length !== 270000 || stored.characters.length !== 240 ||
          first.id !== 'c0' || (first.persona !== '观察员' && first.persona !== '观察员（复核）')) {
          throw new Error('Unexpected synthetic startup fixture');
        }
        const reopened = first.persona === '观察员（复核）';
        first.persona = reopened ? '观察员' : '观察员（复核）';
        await this.studioStorage.save(context, stored);
        traceStudio('studio startupReopened=' + reopened + ' saveMs=' + (Date.now() - started));
      }`)
}
// Measure the exact production parser by surrounding the staged statements. The
// last tick also measures a synchronous parse that did not release the event loop.
if (process.argv[4] === '--sample-parser') {
  const storage = 'native/NativeCharacterStudioStorage'
  replace(storage, "import { common }", "import { hilog as clockLog } from '@kit.PerformanceAnalysisKit';\nimport { common }")
  const source = readFileSync(join(ets, storage + '.ets'), 'utf8')
  const start = source.indexOf('    const large = raw.length')
  const end = source.indexOf('    validateSnapshot(snapshot);', start)
  if (start < 0 || end <= start) throw new Error('Expected a single Studio parser before validation')
  const parse = source.slice(start, end)
  const body = parse.replace('const snapshot =', 'snapshot =').trimEnd().split('\n').map(line => '  ' + line).join('\n')
  replace(storage, parse, `    const began = Date.now();
    let last = began;
    let ticks = 0;
    let gap = 0;
    const sample = (): void => {
      const now = Date.now();
      gap = Math.max(gap, now - last);
      last = now;
      ticks++;
    };
    const timer = setInterval(sample, 32);
    let snapshot: CharacterStudioSnapshot;
    try {
${body}
    } finally {
      clearInterval(timer);
      sample();
      clockLog.info(0, 'NuwaDense', '%{public}s', 'studio parserTicks=' + ticks +
        ' maxGapMs=' + gap + ' parseMs=' + (last - began));
    }
`)
}
// Test the actual binding resolver against a resident catalog. This variant
// accepts only the four read-only import probes, never the fixture writer.
if (process.argv[4] === '--sample-import') {
  const modes = ['local', 'single', 'twins', 'many'].map(shape => 'studio-import-' + shape)
  replace(entry, "['studio-seed', 'studio-read', 'studio-search', 'ui']", JSON.stringify(modes))
  replace(entry, "this.mode === 'ui' || this.mode === 'studio-read' || this.mode === 'studio-search'",
    "this.mode.startsWith('studio-import-')")
  replace(page, "import { traceStudio, studioFixtureProject }",
    "import { NativeConversationSummary } from '../native/NativeConversation';\nimport { traceStudio, studioFixtureProject }")
  replace(page, "mode === 'studio-read' || mode === 'studio-search' ?", "mode?.startsWith('studio-import-') ?")
  replace(page, "    const search = AppStorage.get<string>('nuwa_interaction_mode') === 'studio-search';\n" +
    "    if (search) await this.verifyStudioSearch();\n" +
    "    traceStudio('complete mode=' + (search ? 'studio-search' : 'studio-read') +",
    "    const mode = AppStorage.get<string>('nuwa_interaction_mode') ?? '';\n" +
    "    await this.runStudioImports(mode);\n" +
    "    traceStudio('complete mode=' + mode +")
  replace(page, '  private async verifyStudioSearch(): Promise<void> {',
    readFileSync(join(here, 'StudioImport.ets.inc'), 'utf8') + '\n  private async verifyStudioSearch(): Promise<void> {')
}
console.log('Configured synthetic studio bindings, independent snapshot and the real chat page')
