// Stage an isolated test bundle outside the repository, preserving the original app and its data.
// Usage: node scripts/scale/stage.mjs <new-folder> [prepared-HarmonyOS-build-folder]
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
const options = {
  recursive: true, filter: path => !exclude.has(basename(path)) && !lstatSync(path).isSymbolicLink() &&
    !/\.(?:p12|p7b|pem|keystore|jks|cer|log)$/i.test(path),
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
