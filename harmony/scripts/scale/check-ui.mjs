/**
 * 模块职责：面向 HarmonyOS 模拟器 `com.rankchord.nuwascale` 隔离测试包的真实 ArkUI 自动化冒烟与交互延迟采样脚本，通过 `hdc` + `uitest` 驱动十万/三十万会话侧边栏搜索、首屏预览点击、项目折叠展开与跨重启选中态持久化验证。
 * 调用链与依赖：由宿主机 Node 直接运行，内部调用同目录 `run.mjs` 启动模拟器进程，并通过 `hdc shell uitest dumpLayout` / `screenCap` / `uiInput` 与 `hilog` 采集布局树、截图及 `BlockMonitor` 线程阻塞日志。
 * 核心约束：
 * 1. 输出产物目录（`--out`）强制校验位于仓库目录之外，严禁将截图与大体积布局 JSON 写入代码库；布局树必须经 `hdc file recv` 二进制拉取以规避 `hdc shell` 标准输出截断。
 * 2. 每次点击前必须通过 `stableTarget` 二次确认进程未重启、页面处于前台聚焦且目标坐标未因软键盘动画漂移；只读 `dumpLayout` 超时可重试，但点击与文本输入事件严禁重放。
 */
import { execFile, execFileSync } from 'node:child_process'
import { mkdirSync, readFileSync, realpathSync, writeFileSync } from 'node:fs'
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import { setTimeout as delay } from 'node:timers/promises'
import { parseArgs, promisify } from 'node:util'

const { values: args } = parseArgs({ options: {
  studio: { type: 'boolean' }, 'tap-complete': { type: 'boolean' },
  device: { type: 'string' }, sessions: { type: 'string' }, out: { type: 'string' },
  cpus: { type: 'string' }, 'ram-mib': { type: 'string' }, 'tap-preview': { type: 'boolean' },
} })
const count = Number(args.sessions)
const tapPreview = args['tap-preview'] === true
const tapComplete = args['tap-complete'] === true
if (tapComplete && (tapPreview || args.studio || count !== 300000)) {
  throw new Error('Use --tap-complete alone on the instrumented 300,000-session UI fixture')
}
const studio = args.studio === true
if (studio && (tapPreview || count !== 300000)) throw new Error('Use the isolated studio fixture with --sessions 300000')
if (tapPreview && count !== 300000) throw new Error('Use the instrumented 300,000-session UI fixture for --tap-preview')
const here = dirname(fileURLToPath(import.meta.url))
if (!args.out || !/^127\.0\.0\.1:\d{1,5}$/.test(args.device ?? '') ||
    ![1000, 30000, 100000, 300000].includes(count)) throw new Error('Specify --device, --sessions and --out')
const dest = resolve(args.out)
const out = join(realpathSync(dirname(dest)), basename(dest))
const localPath = relative(realpathSync(resolve(here, '../../..')), out)
if (!isAbsolute(localPath) && !localPath.startsWith('..' + sep)) throw new Error('Place UI artifacts outside the repository')
mkdirSync(out)
const pkg = 'com.rankchord.nuwascale'
const remote = '/data/local/tmp/nuwa-dense-' + process.pid
const options = { timeout: 30000, windowsHide: true, encoding: 'utf8', maxBuffer: 4 * 1024 * 1024 }
const hdc = (...argsList) => execFileSync(process.env.HDC || 'hdc', ['-t', args.device, ...argsList], options).trim()
const shell = cmd => hdc('shell', cmd)
const artifacts = []
const timer = Date.now()
const startOptions = ['--device', args.device, '--sessions', String(count), '--mode', 'dense-ui']
for (const opt of ['cpus', 'ram-mib']) {
  if (args[opt]) startOptions.push('--' + opt, args[opt])
}
let pid
let query
const starts = []
const launch = () => {
  const run = execFileSync(process.execPath, [join(here, 'run.mjs'), ...startOptions], { ...options, timeout: 120000 })
  writeFileSync(join(out, query + '-start.log'), run)
  pid = shell('pidof ' + pkg)
  if (!/^\d+$/.test(pid) || starts.some(prev => prev.pid === pid)) throw new Error('No new probe process')
  starts.push({ query, pid })
}
const checkProcess = () => {
  const alive = () => shell('pidof ' + pkg).split(/\s+/).includes(pid)
  if (!alive() && !alive()) throw new Error('Probe process was restarted')
}
const flatten = tree => [tree.attributes, ...(tree.children || []).flatMap(flatten)]
const center = item => {
  const coords = item?.bounds?.match(/-?\d+/g)?.map(Number)
  if (coords?.length !== 4 || coords[2] <= coords[0] || coords[3] <= coords[1]) throw new Error('Invalid target')
  return [Math.floor((coords[0] + coords[2]) / 2), Math.floor((coords[1] + coords[3]) / 2)]
}
const dump = () => {
  if (!shell('uitest dumpLayout -b ' + pkg + ' -p ' + remote + '.json').includes('saved to:')) return null
  // HDC shell stdout can truncate large component trees. Receive the file as binary data.
  if (!hdc('file', 'recv', remote + '.json', join(out, 'current.json')).includes('FileTransfer finish')) {
    throw new Error('Unable to receive layout')
  }
  const tree = JSON.parse(readFileSync(join(out, 'current.json'), 'utf8'))
  const nodes = flatten(tree)
  if (!nodes.some(n => n?.bundleName === pkg && n.pagePath === 'pages/NativeChat' &&
    n.focused === 'true' && n.visible === 'true')) return null
  return { tree, nodes }
}
const captureScreen = label => {
  if (!shell('uitest screenCap -p ' + remote + '-' + label + '.png').includes('saved to')) {
    throw new Error('Unable to capture screen')
  }
}
// Run the screen capture alongside the independent second foreground/layout
// check for the early tap. Both must pass before the one input event is issued.
const captureAtRecheck = async label => {
  const { stdout } = await promisify(execFile)(process.env.HDC || 'hdc',
    ['-t', args.device, 'shell', 'uitest screenCap -p ' + remote + '-' + label + '.png'], options)
  if (!stdout.includes('saved to')) throw new Error('Unable to capture pending result')
}
const receiveScreen = label => {
  if (!hdc('file', 'recv', remote + '-' + label + '.png', join(out, label + '.png')).includes('FileTransfer finish')) {
    throw new Error('Unable to receive screenshot')
  }
}
const waitFor = async (label, match, capture = true) => {
  const start = Date.now()
  while (Date.now() - start < 90000) {
    checkProcess()
    let page
    try {
      page = dump()
    } catch (error) {
      // A system overlay or a busy emulator can stall the read-only layout capture.
      // Retry only the dump within this wait budget. Never replay a tap or text input.
      if (error.code !== 'ETIMEDOUT') throw error
      console.warn(label, 'layout capture timed out, checking the same process again')
      continue
    }
    if (page && match(page.nodes)) {
      const ms = Date.now() - start
      if (capture) {
        writeFileSync(join(out, label + '.json'), JSON.stringify(page.tree))
        if (!tapPreview || label !== 'jump') {
          captureScreen(label)
          receiveScreen(label)
        }
      }
      artifacts.push({ label, ms })
      console.log(label, ms, 'ms including UI automation polling')
      return page.nodes
    }
    await delay(300)
  }
  throw new Error('Timed out waiting for ' + label)
}
const enter = (item, text) => {
  checkProcess()
  const [x, y] = center(item)
  if (!shell('uitest uiInput ' + (text ? 'inputText ' : 'click ') + x + ' ' + y + (text ? ' ' + text : ''))
    .includes('No Error')) throw new Error('UI action failed')
}
const search = nodes => nodes.find(n => n.type === 'TextInput' && n.hint?.includes('搜索对话内容'))
// Recheck the keyboard overlay between the captured search result and the only tap.
const stableTarget = async (match, first) => {
  const start = Date.now()
  let candidate = first?.visible === 'true' ? first.bounds : undefined
  while (Date.now() - start < 90000) {
    if (!candidate) await delay(500)
    checkProcess()
    const page = dump()
    if (!page) {
      candidate = undefined
      await delay(400)
      continue
    }
    const item = page.nodes.find(match)
    if (!item || search(page.nodes)?.text !== query || item.visible !== 'true') {
      candidate = undefined
      continue
    }
    if (candidate === item.bounds) {
      console.log(query, 'target rechecked in the foreground in', Date.now() - start, 'ms')
      return item
    }
    candidate = item.bounds
  }
  throw new Error('No stable foreground target for ' + query)
}
const newest = '短篇 第' + (count - 1) + '册'
const list = ns => !!search(ns) && ns.some(n => n.text === newest)
const menu = ns => ns.find(n => n.type === 'Button' && n.clickable === 'true' &&
  center(n)[0] < 130 && center(n)[1] < 250)
// In --tap-preview mode the instrumented page records whether the search was still
// pending at the actual click. Wait for the durable selection before each restart.
let clickedEarly = false
const waitForCheckpoint = async () => {
  const end = Date.now() + 90000
  while (Date.now() < end) {
    checkProcess()
    const logs = shell('hilog -x -T NuwaDense -P ' + pid)
    if (logs.includes('phase=checkpoint q=' + query + ' ')) {
      if (query === 'jump') clickedEarly = logs.split(/\r?\n/).some(line =>
        line.includes('phase=open q=jump ') && line.includes('pending=true'))
      return
    }
    await delay(500)
  }
  throw new Error('No durable selection in instrumented HAP for ' + query)
}
// Reopen the application between queries. This also avoids repeated taps on a focused field
// that would open first-use permissions for the system input method on a fresh emulator.
for (query of (tapPreview || tapComplete ? ['jump', 'bodypin'] : ['titlepin', 'jump', 'bodypin'])) {
  launch()
  const home = await waitFor(query + '-home', ns => !!menu(ns) && ns.some(n => n.text?.includes('你好，让我们开始聊天吧')))
  enter(menu(home))
  const drawer = await waitFor(query + '-drawer', studio ?
    ns => !!search(ns) && ns.some(n => n.text === '角色0') : list)
  enter(search(drawer), query)
  const page = await waitFor(query, ns => {
    if (search(ns)?.text !== query) return false
    if (studio && query !== 'jump') {
      return ns.some(n => n.text === '分卷0') && ns.some(n => n.text === '旧档案 TitlePin') &&
        !ns.some(n => n.text?.startsWith('短篇 第'))
    }
    if (query === 'titlepin') return ns.some(n => n.text === '旧档案 TitlePin')
    if (query === 'jump') return list(ns) && ns.some(n => n.text?.includes('Jump' + (count - 1) + 'x'))
    return ns.some(n => n.text?.includes('Jump0x') && n.text.includes('BodyPin'))
  })
  if (query === 'titlepin') {
    await waitFor('titlepin-complete', ns => search(ns)?.text === query &&
      ns.some(n => n.text === '旧档案 TitlePin') && !ns.some(n => n.text?.includes('正在搜索会话')))
  }
  if (query === 'jump' && tapPreview) {
    const text = 'Jump' + (count - 1) + 'x'
    const hit = n => n.text?.includes(text)
    const [, target] = await Promise.all([captureAtRecheck('jump'), stableTarget(hit, page.find(hit))])
    enter(target)
    receiveScreen('jump')
    const logs = shell('hilog -x -T NuwaDense -P ' + pid)
    if (!logs.includes('phase=rows q=jump ') || !logs.includes('pending=')) {
      throw new Error('Build with stage-interaction.mjs for --tap-preview')
    }
    await waitFor('preview-target', ns => !search(ns) && ns.some(n => n.text === '续写第' + (count - 1) + '章') &&
      ns.some(n => n.text?.includes('风吹过青石街道。' + text)))
    await waitForCheckpoint()
  } else if (query === 'jump') {
    const text = 'Jump' + (count - 1) + 'x'
    const hit = n => n.text?.includes(text)
    const pending = page.some(n => n.text?.includes('正在搜索会话'))
    if (tapComplete && !pending) throw new Error('No live preview before the completed tap')
    const finalPage = await waitFor('jump-complete', ns => search(ns)?.text === query && list(ns) &&
      ns.some(hit) && !ns.some(n => n.text?.includes('正在搜索会话')))
    const preview = page.find(hit)
    const completed = finalPage.find(hit)
    if (pending && preview?.visible === 'true' && preview.bounds !== completed?.bounds) {
      throw new Error('First body hit moved between preview and completion')
    }
    if (tapComplete) {
      const current = await stableTarget(hit, completed)
      if (preview?.visible !== 'true' || current.bounds !== preview.bounds) {
        throw new Error('Saved hit coordinates no longer safe to tap')
      }
      enter(preview)
      await waitFor('completed-target', ns => !search(ns) && ns.some(n => n.text === '续写第' + (count - 1) + '章') &&
        ns.some(n => n.text?.includes('风吹过青石街道。' + text)))
      await waitForCheckpoint()
      const logs = shell('hilog -x -T NuwaDense -P ' + pid)
      if (clickedEarly || !logs.split(/\r?\n/).some(line => line.includes('phase=open q=jump ') &&
        line.includes('pending=false'))) throw new Error('Expected a tap on completed results')
    }
  }
  if (studio && query === 'jump') {
    const show = n => n.text === '展开 (180)'
    await waitFor('studio-matches', ns => list(ns) && ns.some(show))
    enter(await stableTarget(show))
    await waitFor('studio-open', ns => ns.some(n => n.text === '分卷0') &&
      ns.some(n => n.text === '收起 (180)') && ns.some(n => n.text?.startsWith('短篇 第')))
  }
  if (query === 'bodypin') {
    enter(await stableTarget(studio ? n => n.text === '旧档案 TitlePin' :
      n => n.text?.includes('Jump0x') && n.text.includes('BodyPin')))
    await waitFor('jump-target', ns => !search(ns) && ns.some(n => n.text === '续写第0章') &&
      ns.some(n => n.text?.includes('风吹过青石街道。Jump0x 旧档案 BodyPin')))
    if (tapPreview || tapComplete || studio) await waitForCheckpoint()
  }
  checkProcess()
  const runtime = shell("hilog -x -P " + pid + " | grep -Ei 'BlockMonitor|THREAD_BLOCK|NuwaDense'")
  writeFileSync(join(out, query + '-runtime.log'), runtime + '\n')
  const logs = shell('hilog -x -T NuwaDense -P ' + pid)
  if (studio && query === 'bodypin' && !logs.includes('phase=blink q=bodypin ')) {
    throw new Error('Expected an in-message jump from the project result')
  }
  writeFileSync(join(out, query + '-test-only.log'), logs + '\n')
}
if (tapPreview && !clickedEarly) throw new Error('Tap occurred after full results arrived')
const result = { sessions: count, messages: count * 2, starts, package: pkg, page: 'pages/NativeChat',
  hostElapsedMs: Date.now() - timer, samples: artifacts }
writeFileSync(join(out, studio ? 'studio-results.json' : tapPreview ? 'tap-results.json' : tapComplete ? 'complete-results.json' : 'ui-results.json'), JSON.stringify(result, null, 2) + '\n')
console.log('UI checks passed for', count, 'conversations')
