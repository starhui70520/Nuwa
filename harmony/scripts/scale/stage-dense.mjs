/**
 * 模块职责：在 `stage.mjs` 生成的无签名隔离工程基础上配置高密度短会话（最高 30 万会话）存储命名空间、真实 `NativeChat` 页面路由及可选外接键盘无弹窗测试表面。
 * 调用链与依赖：导入执行 `./stage.mjs` 后，重写暂存工程内 `NativeSearchIndex.ets` 与 `NativeChatStorage.ets` 的存储文件名，并将同目录 `DenseAbility.ets` 安装为 `EntryAbility.ets`；同时作为 `stage-archive.mjs` 与 `stage-interaction.mjs` 的前置基座。
 * 核心约束：
 * 1. 独立使用 `dense_search_index.db` 与 `nuwa-dense-history`，保证同一 `com.rankchord.nuwascale` 测试包内既有的 3,000 x 100 消息标准基准数据不被覆盖。
 * 2. `--external-keyboard` 仅在暂存副本的搜索框上挂载 1vp 空自定义键盘以屏蔽新模拟器首次输入法权限弹窗，严禁修改系统级输入法设置或仓库内源码。
 */
import { existsSync, readFileSync, writeFileSync, copyFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import './stage.mjs'

const here = dirname(fileURLToPath(import.meta.url))
const main = resolve(process.argv[2], 'entry/src/main')
const write = (path, text) => writeFileSync(join(main, path), text)
const bridge = join(main, 'resources/rawfile/web')
if (!['index.html', 'legacy-migration.js'].every(name => existsSync(join(bridge, name)))) {
  console.warn('Missing legacy migration bridge. Prepare the template with scripts/stage-legacy-migration.mjs ' +
    'before profiling NativeChat. A missing bridge can launch an extra WebView on every cold start.')
}
for (const [module, replacements] of [
  ['NativeSearchIndex', [['nuwa_search_index.db', 'dense_search_index.db']]],
  ['NativeChatStorage', [['nuwa-native-history', 'nuwa-dense-history'], ['nuwa-native-chat.json', 'nuwa-dense-legacy.json']]],
]) {
  const path = 'ets/native/' + module + '.ets'
  let body = readFileSync(join(main, path), 'utf8')
  for (const [original, replacement] of replacements) {
    const token = "'" + original + "'"
    if (body.split(token).length !== 2) throw new Error('Unexpected fixture storage definition: ' + original)
    body = body.replace(token, "'" + replacement + "'")
  }
  write(path, body)
}
// Clean emulators can interrupt injected keys with a first-use system dialog.
// Optional external-keyboard runs leave the native field and its callbacks in
// place, with a test-only keyboard surface. Do not change system IME settings.
if (process.argv[4] === '--external-keyboard') {
  const page = 'ets/pages/NativeChat.ets'
  const field = `TextInput({ text: this.searchText, placeholder: this.label('搜索对话内容...', "Search chats…") })`
  const point = '  @Builder\n  private drawerSearchHeader() {'
  const method = '  @Builder\n  private isolatedExternalKeyboard() {\n    Row() {}.height(1).width(\'100%\')\n  }\n\n'
  const body = readFileSync(join(main, page), 'utf8').replaceAll('\r\n', '\n')
  if (body.split(field).length !== 2 || body.split(point).length !== 2) throw new Error('Expected one search field')
  write(page, body.replace(point, method + point)
    .replace(field, field + '\n            .customKeyboard(this.isolatedExternalKeyboard())'))
  console.log('Isolated search field configured for HDC keyboard events')
}
write('resources/base/profile/main_pages.json', JSON.stringify({ src: ['pages/ScalePage', 'pages/NativeChat'] }) + '\n')
copyFileSync(join(here, 'DenseAbility.ets'), join(main, 'ets/entryability/EntryAbility.ets'))
console.log('Configured independent dense snapshots, RDB and the real chat page')
