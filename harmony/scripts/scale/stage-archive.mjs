/**
 * 模块职责：在仓库外构建面向大规模归档导出（`source`）、空库恢复（`restore-<name>`）、变更回滚（`trial-<name>`）与大目录选中项原子切换（`switch-<name>`）的四类独立命名空间测试工程。
 * 调用链与依赖：先链接执行 `./stage-dense.mjs` 生成高密度基础工程，再将 `ArchiveProbe.ets` / `MutationProbe.ets` / `SelectionProbe.ets` 拷贝入暂存目录并重写存储路径常量与 `EntryAbility` 允许模式集。
 * 核心约束：
 * 1. 每个非 `source` 作用域均分配独立的数据库名、历史目录、旧版转录名与图片附件目录，物理阻断恢复测试向高密度源库或正式应用写入任何数据。
 * 2. 所有源码替换（`replaceIn`）均强制断言锚点在目标文件中精确出现一次（`split(from).length === 2`），防止上游代码结构漂移导致静默注入失败。
 */
import { readFileSync, writeFileSync, copyFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const scope = process.argv[4]
if (!/^(?:source|(?:restore|trial|switch)-[a-z0-9]{1,16})$/.test(scope ?? '')) {
  throw new Error('Specify source, restore-<new name>, trial-<new name> or switch-<new name>')
}
await import('./stage-dense.mjs')
const here = dirname(fileURLToPath(import.meta.url))
const ets = resolve(process.argv[2], 'entry/src/main/ets')
/** 在暂存工程指定 `.ets` 文件内执行严格单次匹配替换，锚点缺失或重复时立即抛错中止。 */
function replaceIn(file, from, to) {
  const path = join(ets, file + '.ets')
  const text = readFileSync(path, 'utf8')
  if (text.split(from).length !== 2) throw new Error('Unexpected definition: ' + from)
  writeFileSync(path, text.replace(from, to))
}
const entry = 'entryability/EntryAbility'
const trial = scope.startsWith('trial-')
const selection = scope.startsWith('switch-')
const probe = selection ? 'Selection' : trial ? 'Mutation' : 'Archive'
const target = 'entryability/' + probe + 'Probe'
copyFileSync(join(here, probe + 'Probe.ets'), join(ets, target + '.ets'))
if (scope !== 'source') {
  const prefix = 'scale-' + scope
  replaceIn('native/NativeSearchIndex', "'dense_search_index.db'", "'" + prefix + ".db'")
  replaceIn('native/NativeChatStorage', "'nuwa-dense-history'", "'" + prefix + "-history'")
  replaceIn('native/NativeChatStorage', "'nuwa-dense-legacy.json'", "'" + prefix + "-legacy.json'")
  replaceIn('native/NativeBackupFiles', "'nuwa-history-images'", "'" + prefix + "-images'")
  replaceIn('native/NativeChatAttachments', "'nuwa-attachments'", "'" + prefix + "-attachments'")
  if (trial || selection) replaceIn(target, 'REPLACE_TEST_HISTORY', prefix + '-history')
  else replaceIn(target, 'const TEST_RESTORE = false', 'const TEST_RESTORE = true')
}
if (selection) {
  // Pause only after the sealed temporary catalog has passed the actual byte checks.
  const catalog = 'native/NativeCatalogPayload'
  replaceIn(catalog, "import { util }", "import { hilog } from '@kit.PerformanceAnalysisKit';\nimport { util }")
  replaceIn(catalog, '    await result.readVerified(temporary);', [
    '    await result.readVerified(temporary);',
    "    if (AppStorage.get<boolean>('nuwa_pause_selection') === true) {",
    "      hilog.info(0x0000, 'NuwaDense', '%{public}s', 'selection-window verified=true');",
    '      await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 90000); });',
    "      throw new Error('Expected a process restart');",
    '    }',
  ].join('\n'))
}
const allowed = selection ? "['selection-hold', 'selection-retry', 'selection-verify']"
  : trial ? "['mutation-hold', 'mutate', 'mutation-verify']"
  : scope === 'source' ? "['export']" : "['restore', 'empty', 'verify', 'ui']"
replaceIn(entry, 'import { AbilityConstant, common, UIAbility, Want }',
  "import { probe" + probe + " } from './" + probe + "Probe';\nimport { AbilityConstant, common, UIAbility, Want }")
replaceIn(entry, "['seed', 'index', 'read', 'ui']", allowed)
replaceIn(entry, "if (mode === 'seed') {",
  "if (" + allowed + ".includes(mode)) {\n" +
  "        await probe" + probe + "(context, this.storage, state, mode, count, " + (trial || selection ? 'sample, ' : '') +
  "(line: string): void => this.report(line));\n" +
  (trial ? "        count -= 2;\n" : "        if (mode === 'empty') count = 0;\n") +
  "      } else if (mode === 'seed') {")
console.log('Configured isolated archive benchmark', scope)
