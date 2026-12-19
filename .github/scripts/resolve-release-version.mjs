/**
 * @file 跨平台（Android / HarmonyOS / iOS）统一发布版本号与构建号解析脚本。
 *
 * 模块职责：
 * - 校验数字型语义化版本 `X.Y.Z`，按 `major * 1_000_000 + minor * 10_000 + patch` 映射为 32 位正整数 `versionCode`（上限 `2_100_000_000`）。
 * - 优先从 `refs/tags/vX.Y.Z` 提取发布版本，非标签构建时回退读取 `chat-demo/package.json` 的 `version`，并在全部校验通过后一次性写入 `GITHUB_OUTPUT`。
 *
 * 调用链与依赖：
 * - 上游：`android-apk.yml`、`harmony-hap.yml`、`ios-ipa.yml`、`build-harmony-hap.sh`、`ios-release-policy.mjs` 调用。
 * - 下游：读取 `chat-demo/package.json` 并追加键值至 `GITHUB_OUTPUT`。
 *
 * 核心安全约束：严格正则限定无前导零、无换行符与无预发布后缀，杜绝未校验的分支名或输入注入 GitHub Actions 输出文件。
 */
import { appendFileSync, readFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'

// Android, HarmonyOS and iOS all use the repository's numeric X.Y.Z tags.
// Bound each field to the existing decimal versionCode layout. No unchecked
// ref, input or package metadata is ever appended to an Actions output file.
/**
 * 解析带 `//` 单行注释、`/* ... *\/` 块注释、单引号字符串或尾随逗号的 HarmonyOS `.json5` 配置文件。
 * 严格按字符串字面量状态机扫描，避免误伤字符串内部的 `//`、`/*` 或逗号。
 */
export function parseJson5(raw) {
  if (typeof raw !== 'string') throw new Error('Expected a JSON5 text string.')
  const src = raw.replace(/^\uFEFF/, '')
  let stripped = ''
  for (let i = 0; i < src.length; i++) {
    const ch = src[i]
    if (ch === '"' || ch === "'") {
      const quote = ch
      stripped += '"'
      i++
      while (i < src.length && src[i] !== quote) {
        if (src[i] === '\\' && i + 1 < src.length) {
          const next = src[i + 1]
          if (quote === "'" && next === "'") {
            stripped += "'"
          } else if (quote === "'" && next === '"') {
            stripped += '\\"'
          } else {
            stripped += '\\' + next
          }
          i += 2
          continue
        }
        stripped += quote === "'" && src[i] === '"' ? '\\"' : src[i]
        i++
      }
      if (i >= src.length) throw new Error('Unterminated string literal in JSON5.')
      stripped += '"'
      continue
    }
    if (ch === '/' && src[i + 1] === '/') {
      i += 2
      while (i < src.length && src[i] !== '\n' && src[i] !== '\r') i++
      i--
      continue
    }
    if (ch === '/' && src[i + 1] === '*') {
      const end = src.indexOf('*/', i + 2)
      if (end < 0) throw new Error('Unterminated block comment in JSON5.')
      i = end + 1
      continue
    }
    stripped += ch
  }
  let normalized = ''
  for (let i = 0; i < stripped.length; i++) {
    const ch = stripped[i]
    if (ch === '"') {
      normalized += ch
      i++
      while (i < stripped.length && stripped[i] !== '"') {
        if (stripped[i] === '\\' && i + 1 < stripped.length) {
          normalized += stripped[i] + stripped[i + 1]
          i += 2
          continue
        }
        normalized += stripped[i]
        i++
      }
      if (i < stripped.length) normalized += '"'
      continue
    }
    if (ch === ',') {
      let j = i + 1
      while (j < stripped.length && /\s/.test(stripped[j])) j++
      if (stripped[j] === '}' || stripped[j] === ']') continue
    }
    normalized += ch
  }
  return JSON.parse(normalized)
}

/** 解析并校验 `X.Y.Z` 版本字符串，返回规范名称与十进制分段编码的整数 `code`。 */
export function parseVersion(value) {
  if (typeof value !== 'string' || !/^(0|[1-9]\d{0,3})\.(0|[1-9]\d?)\.(0|[1-9]\d{0,3})$/.test(value)) {
    throw new Error('Expected a numeric X.Y.Z release version.')
  }
  const [major, minor, patch] = value.split('.').map(Number)
  const code = major * 1_000_000 + minor * 10_000 + patch
  if (code < 1 || code > 2_100_000_000) throw new Error('Release versionCode is out of range.')
  return { name: value, code }
}

/** 综合 Git 引用、`package.json` 版本、Actions 运行序号与期望 Tag 解析完整发布版本元组。 */
export function resolveReleaseVersion({ ref, packageVersion, build, releaseTag = '' }) {
  const tagged = ref.startsWith('refs/tags/')
  if (tagged && !ref.startsWith('refs/tags/v')) throw new Error('Expected a vX.Y.Z tag.')
  const { name, code } = parseVersion(tagged ? ref.slice('refs/tags/v'.length) : packageVersion)
  if (!/^[1-9]\d{0,17}$/.test(build)) throw new Error('Invalid Actions run number.')
  const tag = 'v' + name
  if (releaseTag && releaseTag !== tag) throw new Error('Select a ref matching the requested release tag.')
  return { name, code, build, tag }
}

/** 从环境变量读取构建上下文并原子追加 `name`/`code`/`build`/`tag` 至 `GITHUB_OUTPUT`。 */
export function writeVersion(env) {
  if (!env.GITHUB_OUTPUT) throw new Error('Missing Actions output file.')
  const result = resolveReleaseVersion({
    ref: env.GITHUB_REF || '',
    packageVersion: JSON.parse(readFileSync('chat-demo/package.json', 'utf8')).version,
    build: env.GITHUB_RUN_NUMBER,
    releaseTag: env.NUWA_RELEASE_TAG || '',
  })
  appendFileSync(env.GITHUB_OUTPUT, Object.entries(result).map(([key, value]) => key + '=' + value + '\n').join(''))
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) writeVersion(process.env)
