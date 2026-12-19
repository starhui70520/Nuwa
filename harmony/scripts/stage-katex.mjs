/**
 * 模块职责：HarmonyOS 构建期数学公式渲染资源暂存脚本，从 `chat-demo` 锁定依赖中提取 KaTeX 0.16.22 核心脚本、`mhchem` 化学扩展及全部 `.woff2` 字体内联 Base64 样式表。
 * 调用链与依赖：在 HarmonyOS 打包前由 Node 执行；读取 `chat-demo/node_modules/katex/`，将 `katex.min.js`、`mhchem.min.js`、`fonts.js`（`window.NuwaKaTeXStyles`）及 MIT 许可证写出至 `entry/src/main/resources/rawfile/math/`，供端侧离屏公式渲染会话加载。
 * 核心约束：
 * 1. 强制锁定 KaTeX 版本号为 `0.16.22`（与 Android v0.1.31 保持跨端渲染一致）。
 * 2. 必须将 `katex.min.css` 中所有 `url(fonts/*.woff2)` 全部内联替换为 `data:font/woff2;base64,...` 并断言零残留外部字体引用，确保完全离线无网络请求渲染。
 * 3. 写出前用 `mkdir({ recursive: true })` 创建 `rawfile/math/`，干净检出也能暂存。
 */
import { copyFile, mkdir, readFile, writeFile } from 'node:fs/promises'

// The Android v0.1.31 lockfile pins KaTeX, including its mhchem extension.
const source = new URL('../../chat-demo/node_modules/katex/', import.meta.url)
const destination = new URL('../entry/src/main/resources/rawfile/math/', import.meta.url)
const manifest = JSON.parse(await readFile(new URL('package.json', source), 'utf8'))
if (manifest.version !== '0.16.22') {
  throw new Error('Harmony math requires the Android v0.1.31 KaTeX version 0.16.22')
}

const css = await readFile(new URL('dist/katex.min.css', source), 'utf8')
const fonts = Array.from(css.matchAll(/url\((fonts\/[A-Za-z0-9_-]+\.woff2)\) format\("woff2"\)(?:,url\([^)]*\) format\("[^"]*"\))*/g))
if (fonts.length === 0) throw new Error('KaTeX font URLs were not recognized')
let embedded = css
for (const [match, name] of fonts) {
  const font = await readFile(new URL('dist/' + name, source))
  embedded = embedded.replace(match, 'url(data:font/woff2;base64,' + font.toString('base64') + ') format("woff2")')
}
if (embedded.includes('url(fonts/')) throw new Error('KaTeX stylesheet still has external font references')

await mkdir(destination, { recursive: true })
await Promise.all([
  copyFile(new URL('dist/katex.min.js', source), new URL('katex.min.js', destination)),
  copyFile(new URL('dist/contrib/mhchem.min.js', source), new URL('mhchem.min.js', destination)),
  copyFile(new URL('LICENSE', source), new URL('KATEX-LICENSE.txt', destination)),
  writeFile(new URL('fonts.js', destination), 'window.NuwaKaTeXStyles = ' + JSON.stringify(embedded) + ';\n'),
])
console.log('Staged KaTeX ' + manifest.version + ', mhchem, ' + fonts.length + ' embedded fonts, and the MIT license')
