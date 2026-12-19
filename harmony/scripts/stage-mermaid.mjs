/**
 * 模块职责：HarmonyOS 构建期 Mermaid 图表渲染资源暂存脚本，拉取并按 SHA-512 SRI 校验 Mermaid 11.17.2 官方 npm tarball，提取 `mermaid.min.js`、MIT 许可证并合成基于 `JSON_SCHEMA` 的安全 YAML Frontmatter 标题提取脚本（`yaml-title.js`）。
 * 调用链与依赖：构建期由 Node 执行（依赖系统 `tar` 解包）；缓存存放于 `harmony/.hvigor/mermaid/`，产物写入 `entry/src/main/resources/rawfile/mermaid/` 供端侧 Mermaid 图表预览 WebView 离线加载。
 * 核心约束：
 * 1. 严格锁定 Mermaid `11.17.2`（修复 2026 年 8 月渲染器安全公告后的 v11 版本）与 Base64 SHA-512 完整性摘要，下载禁止跟随任何 HTTP 重定向（`redirect: 'error'`）。
 * 2. 生成的 `window.NuwaMermaidYamlTitle` 必须强制传入 `{ schema: JSON_SCHEMA }` 调用内嵌 `js-yaml`，杜绝自定义 YAML 标签反序列化风险，且仅提取原始类型 `title` 字段。
 */
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { mkdir, readFile, writeFile } from 'node:fs/promises'
import { dirname } from 'node:path'
import { fileURLToPath } from 'node:url'

// Last v11 release. Mermaid v11.16.1 fixed the upstream August 2026 renderer advisories.
const version = '11.17.2'
const integrity = 'V6K3C8EBdEsPFZXSKMJe6ppQOENxuHARr9GvHX4hh47lAbhMRD9qf4oEK7LoaRQxULMa80/qt5gHO73aCleBBg=='
const packageName = 'mermaid-' + version + '.tgz'
const tarball = new URL(packageName, 'https://registry.npmjs.org/mermaid/-/')
const cache = fileURLToPath(new URL('../.hvigor/mermaid/' + packageName, import.meta.url))
const resources = new URL('../entry/src/main/resources/rawfile/mermaid/', import.meta.url)

/** 核验 Mermaid `.tgz` 字节流的 SHA-512 Base64 摘要与锁定 SRI 值一致。 */
function verify(archive) {
  if (createHash('sha512').update(archive).digest('base64') !== integrity) {
    throw new Error('Mermaid archive does not match the pinned npm integrity value')
  }
}

/** 优先复用并校验本地缓存的 Mermaid tarball，缓存缺失时直连 npm 源无重定向下载并写入缓存。 */
async function prepareArchive() {
  try {
    const archive = await readFile(cache)
    verify(archive)
    return
  } catch (error) {
    if (error.code !== 'ENOENT') throw error
  }

  const response = await fetch(tarball, { redirect: 'error', signal: AbortSignal.timeout(120_000) })
  if (!response.ok) throw new Error('Mermaid download failed (HTTP ' + response.status + ')')
  const archive = Buffer.from(await response.arrayBuffer())
  verify(archive)
  await mkdir(dirname(cache), { recursive: true })
  await writeFile(cache, archive)
}

function readMember(member) {
  return execFileSync('tar', ['-xOzf', cache, 'package/' + member], { maxBuffer: 16 * 1024 * 1024 })
}

/** 从已校验的 Mermaid tarball 内部 chunks 中提取 `js-yaml` 与 esbuild 辅助函数，封装为挂载于 `window.NuwaMermaidYamlTitle` 的独立 IIFE 脚本。 */
function yamlTitleScript(mermaidLicense) {
  // The pinned Mermaid tarball ships js-yaml and its only import, the shared esbuild name helper.
  const chunks = 'dist/chunks/mermaid.core/'
  const runtime = readMember(chunks + 'chunk-Y2CYZVJY.mjs').toString('utf8')
  const parser = readMember(chunks + 'chunk-LNGE3PJU.mjs').toString('utf8')
  const runtimeBody = /^([\s\S]+)\nexport \{\s*__name,\s*__export\s*\};\s*$/.exec(runtime)?.[1]
  const parserBody = /^import \{\s*__name\s*\} from "\.\/chunk-Y2CYZVJY\.mjs";\s*([\s\S]+)\nexport \{\s*JSON_SCHEMA,\s*load\s*\};\s*$/.exec(parser)?.[1]
  if (!runtimeBody || !parserBody) {
    throw new Error('The pinned Mermaid YAML parser bundle has changed')
  }
  const license = mermaidLicense.toString('utf8').replace(/^Copyright.*$/m,
    'Copyright (C) 2011-2015 by Vitaly Puzrin')
  return '/* js-yaml 4.3.0\n' + license + '\n*/\n' +
    '(() => {\n"use strict";\n' + runtimeBody + '\n' + parserBody + '\n' +
    'window.NuwaMermaidYamlTitle = (fields) => {\n' +
    '  const data = load(fields, { schema: JSON_SCHEMA });\n' +
    '  if (!data || typeof data !== "object" || Array.isArray(data) || !Object.hasOwn(data, "title")) return "";\n' +
    '  const title = data.title;\n' +
    '  return title && ["string", "number", "boolean"].includes(typeof title) ? String(title) : "";\n' +
    '};\n})();\n'
}

await prepareArchive()
const renderer = readMember('dist/mermaid.min.js')
const license = readMember('LICENSE')
const yamlTitle = yamlTitleScript(license)
await mkdir(resources, { recursive: true })
await writeFile(new URL('mermaid.min.js', resources), renderer)
await writeFile(new URL('MERMAID-LICENSE.txt', resources), license)
await writeFile(new URL('yaml-title.js', resources), yamlTitle)
console.log('Staged Mermaid ' + version + ' and its license for HarmonyOS (' + renderer.length + ' renderer bytes)')
