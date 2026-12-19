/**
 * 模块职责：在代码仓库与构建模板目录之外生成纯净、无签名、无网络/扩展权限的 HarmonyOS 隔离基准测试工程（包名 `com.rankchord.nuwascale`）。
 * 调用链与依赖：作为所有模拟器规模基准暂存脚本（`stage-dense.mjs`、`stage-archive.mjs`、`stage-interaction.mjs`、`stage-studio.mjs`）的根基座，或直接由 Node CLI 调用以暂存 `ScaleAbility.ets` + `ScalePage.ets`。
 * 核心约束：
 * 1. 输出目标路径必须尚不存在，且经 `realpathSync` 校验严格位于仓库父目录与模板目录之外，防止误覆盖开发工作区。
 * 2. 拷贝时自动过滤构建缓存、`.git`、符号链接以及所有环境变量、私钥、证书与签名配置文件（`privateFile`），并清空 `signingConfigs`、`requestPermissions`、`extensionAbilities`、`backgroundModes` 与跨端流转元数据，确保测试包与真实客户端完全隔离。
 */
import { cpSync, existsSync, lstatSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from 'node:fs'
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'

const here = dirname(fileURLToPath(import.meta.url))
const app = realpathSync(resolve(here, '../..'))
if (!process.argv[2]) throw new Error('Specify an empty, new output path')
const template = realpathSync(resolve(process.argv[3] || app))
const destination = resolve(process.argv[2])
const parentDir = realpathSync(dirname(destination))
const target = join(parentDir, basename(destination))
/** 判断路径 `path` 是否位于目录 `parent` 内部（或与其重合），用于拦截向仓库内暂存的违规路径。 */
function below(parent, path) {
  const rel = relative(parent, path)
  return !isAbsolute(rel) && rel !== '..' && !rel.startsWith('..' + sep)
}
if (existsSync(target) || below(template, target) || below(dirname(app), target)) {
  throw new Error('Use a new staging directory outside the project and build template')
}
function load(file) { return JSON.parse(readFileSync(file, 'utf8')) }
function save(file, value) { writeFileSync(join(target, file), JSON.stringify(value, null, 2) + '\n') }

const appScope = load(join(app, 'AppScope/app.json5'))
appScope.app.bundleName = 'com.rankchord.nuwascale'
const appProfile = load(join(app, 'build-profile.json5'))
appProfile.app.signingConfigs = []
const moduleConfig = load(join(app, 'entry/src/main/module.json5'))
const entry = moduleConfig.module
const ability = entry.abilities.find(item => item.name === 'EntryAbility')
if (!ability) throw new Error('No entry ability')
for (const field of ['requestPermissions', 'metadata', 'extensionAbilities', 'preloads']) delete entry[field]
for (const field of ['backgroundModes', 'continueType', 'continuable', 'metadata']) delete ability[field]
ability.skills = [{ entities: ['entity.system.home'], actions: ['ohos.want.action.home'] }]
entry.abilities = [ability]

const exclude = new Set(['build', '.cxx', '.hvigor', 'oh_modules', 'node_modules', '.cache', '.git'])
const privateFile = name => /^(?:\.env(?:\.|$)|local\.properties$|signing-configs?\.json5?$)/i.test(name) ||
  /\.(?:p12|p7b|pem|keystore|jks|cer|pfx|crt|key|p8|der|csr|log)$/i.test(name)
const options = {
  recursive: true, filter: path => !exclude.has(basename(path)) && !privateFile(basename(path)) &&
    !lstatSync(path).isSymbolicLink(),
}
mkdirSync(target)
for (const part of ['AppScope', 'entry', 'hvigor', 'hvigorfile.ts', 'oh-package.json5', 'vendor']) {
  const src = join(template, part)
  if (existsSync(src)) cpSync(src, join(target, part), options)
}
const main = 'entry/src/main'
cpSync(join(app, main, 'ets'), join(target, main, 'ets'), options)
save('AppScope/app.json5', appScope)
save('build-profile.json5', appProfile)
save(main + '/module.json5', moduleConfig)
save(main + '/resources/base/profile/main_pages.json', { src: ['pages/ScalePage'] })
cpSync(join(here, 'ScaleAbility.ets'), join(target, main, 'ets/entryability/EntryAbility.ets'))
cpSync(join(here, 'ScalePage.ets'), join(target, main, 'ets/pages/ScalePage.ets'))
console.log('Staged unsigned com.rankchord.nuwascale at', target)
