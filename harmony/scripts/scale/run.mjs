/**
 * 模块职责：宿主机端 HarmonyOS 模拟器隔离规模基准测试编排器，通过 `hdc` 校验模拟器软硬件规格（CPU 核数、内存容差、`/data` 剩余空间与 inode）、确保前序测试进程彻底退出、拉起 `com.rankchord.nuwascale` 指定模式并流式采集核验 `hilog` 环形缓冲指标。
 * 调用链与依赖：由开发者、CI 或同目录 `check-ui.mjs` 通过 Node CLI 调用；通过 `hdc shell` 控制已安装隔离测试 HAP 的模拟器实例（对应 `ScaleAbility` 或 `DenseAbility` 各子探针）。
 * 核心约束：
 * 1. 严格锁定操作包名为 `com.rankchord.nuwascale` 并校验宿主为 `emulator`，绝不安装、停止或清理正式版客户端包数据。
 * 2. 启动新探针前必须执行 `aa force-stop` 并连续两次观测到空 PID，防止前序 Ability 异步销毁竞态吞掉新 `onCreate` 参数或复用热进程。
 * 3. `hilog` 为有限容量环形缓冲区，必须以 2 秒轮询增量去重转存每一行输出，并实时检测探针 PID 存活与跨测试包类型误装。
 */
import { execFileSync } from 'node:child_process'
import { setTimeout as delay } from 'node:timers/promises'
import { parseArgs } from 'node:util'

const { values: args } = parseArgs({ options: {
  device: { type: 'string' }, mode: { type: 'string', default: 'read' },
  sessions: { type: 'string', default: '1000' },
  cpus: { type: 'string' }, 'ram-mib': { type: 'string' },
} })
const id = 'com.rankchord.nuwascale'
const count = Number(args.sessions)
const listing = args.mode === 'listing'
const dense = args.mode.startsWith('dense-')
const mode = dense ? args.mode.slice(6) : args.mode
const mutationModes = ['mutation-hold', 'mutate', 'mutation-verify']
const selectionModes = ['selection-hold', 'selection-retry', 'selection-verify']
const studioImportModes = ['studio-import-local', 'studio-import-single', 'studio-import-twins', 'studio-import-many']
const studioImport = dense && studioImportModes.includes(mode)
const modes = dense
  ? ['seed', 'index', 'read', 'ui', 'interaction', 'typing', 'switch', 'studio-seed', 'studio-read', 'studio-search', 'export', 'restore', 'empty', 'verify',
      ...mutationModes, ...selectionModes, ...studioImportModes]
  : ['seed', 'resume', 'read', 'listing']
const mutation = dense && mutationModes.includes(mode)
const selection = dense && selectionModes.includes(mode)
const interaction = mode === 'interaction' || mode === 'typing'
/** 根据当前请求的基准模式（标准长会话、仅目录、高密度、交互、工作室或事务变更）返回允许的会话规模白名单。 */
function sessionCounts() {
  if (interaction || studioImport || mode === 'switch' || mode === 'studio-seed' || mode === 'studio-read' || mode === 'studio-search') return [300000]
  if (mutation || selection) return [1000]
  if (dense) return [1000, 30000, 100000, 300000]
  return listing ? [100000, 300000] : [20, 100, 1000, 3000]
}
const counts = sessionCounts()
const tag = dense ? 'NuwaDense' : 'NuwaScale'
for (const key of ['cpus', 'ram-mib']) {
  if (args[key] !== undefined && !/^[1-9][0-9]{0,5}$/.test(args[key])) {
    throw new Error('Expected a positive integer for --' + key)
  }
}
if (!/^127\.0\.0\.1:\d{1,5}$/.test(args.device ?? '') ||
    !modes.includes(mode) || !counts.includes(count)) {
  throw new Error('Use --device 127.0.0.1:<hdc-port> and a valid --mode and --sessions (see scripts/scale/README.md)')
}
const shell = instruction => execFileSync(process.env.HDC || 'hdc', ['-t', args.device, 'shell', instruction], {
  timeout: 30000, encoding: 'utf8', windowsHide: true, maxBuffer: 4 * 1024 * 1024,
}).trim()
const version = shell('param get const.product.software.version')
if (!/emulator/i.test(version) || !shell('bm dump -n ' + id).includes('"' + id + '"')) {
  throw new Error('A booted HarmonyOS emulator with the isolated scale HAP is required')
}
const cpu = shell('nproc')
const memory = shell('head -n 1 /proc/meminfo')
const actualKiB = Number(memory.match(/^MemTotal:\s+(\d+)\s+kB$/)?.[1])
if (!/^\d+$/.test(cpu) || !(actualKiB > 0)) throw new Error('Cannot verify guest hardware')
console.log('device', version, 'cpu', cpu, memory)
// Unsupported HVD values can silently revert to a larger profile. Check the guest, allowing
// for kernel-reserved memory, before touching the test process or attributing a timing sample.
if (args.cpus !== undefined && Number(args.cpus) !== Number(cpu)) {
  throw new Error('Guest CPU count differs from --cpus')
}
if (args['ram-mib'] !== undefined && Math.abs(actualKiB / (1024 * Number(args['ram-mib'])) - 1) > 0.10) {
  throw new Error('Guest MemTotal differs from --ram-mib by more than 10%')
}
if (dense) {
  const disk = shell('df -k /data').split(/\r?\n/).at(-1).trim().split(/\s+/)
  const inodes = shell('df -i /data').split(/\r?\n/).at(-1).trim().split(/\s+/)
  const freeKiB = Number(disk[3])
  const freeInodes = Number(inodes[3])
  if (!(freeKiB > 384 * 1024) || !(freeInodes > 1000)) throw new Error('Too little emulator storage')
  console.log('storage before launch', freeKiB, 'KiB available,', freeInodes, 'free inodes')
}
const previousPid = shell('pidof ' + id)
if (previousPid && !/^\d+$/.test(previousPid)) throw new Error('Ambiguous isolated process')
shell('aa force-stop ' + id)
// The command can return while the previous ability is still being torn down.
// Do not let a second launch race its onCreate parameters or reuse a warm process.
const stopUntil = Date.now() + 20000
const retryAt = Date.now() + 5000
let retriedStop = false
let idleChecks = 0
while (idleChecks < 2) {
  if (Date.now() >= stopUntil) throw new Error('Previous isolated process did not stop')
  await delay(200)
  const pendingPid = shell('pidof ' + id)
  if (pendingPid && pendingPid !== previousPid) throw new Error('Unexpected replacement process before launch')
  // An emulator may ignore a stop request. Retry once for the same test PID,
  // keeping the original deadline and both consecutive empty observations.
  if (pendingPid && !retriedStop && Date.now() >= retryAt) {
    console.log('retrying stop of previous isolated process')
    shell('aa force-stop ' + id)
    retriedStop = true
  }
  idleChecks = pendingPid === '' ? idleChecks + 1 : 0
}
const start = shell('aa start -a EntryAbility -b ' + id + ' --ps mode ' + args.mode + ' --pi count ' + count)
if (!start.includes('start ability successfully')) throw new Error(start)
const deadline = Date.now() + (dense && ['seed', 'index', 'export', 'restore', 'verify'].includes(mode) ? 120 : 20) * 60 * 1000
let pid = ''
// hilog is a ring buffer. Preserve each line as it arrives even if a long import later evicts it.
const seen = new Set()
const rows = []
while (Date.now() < deadline) {
  await delay(2000)
  const current = shell('pidof ' + id)
  if (!pid) {
    if (!/^\d+$/.test(current)) throw new Error('Probe did not start')
    pid = current
  }
  for (const line of shell('hilog -x -T ' + tag + ' -P ' + pid).split(/\r?\n/)) {
    const token = '/' + tag + ': '
    if (!line.includes(token) || seen.has(line)) continue
    seen.add(line)
    const row = line.slice(line.indexOf(token) + token.length)
    rows.push(row)
    console.log(row)
  }
  if (current !== pid) throw new Error('Benchmark process died or was restarted')
  if (!rows.length) {
    const other = dense ? 'NuwaScale' : 'NuwaDense'
    if (shell('hilog -x -T ' + other + ' -P ' + pid).includes('/' + other + ': ')) {
      throw new Error('The installed HAP uses a different benchmark. Check stage.mjs and stage-dense.mjs.')
    }
  }
  if (rows.some(row => row.startsWith('failed'))) throw new Error('Benchmark failed')
  if (dense && mode === 'ui' && rows.some(row => row.startsWith('ui loaded'))) break
  if (mutation && mode === 'mutation-hold' &&
      rows.some(row => row.startsWith('interrupt-window rows=24 originals=2 '))) break
  if (selection && mode === 'selection-hold' && rows.includes('selection-window verified=true') &&
      rows.some(row => row.startsWith('selection-loaded active=d-0 verified=1000 messages=2000 '))) break
  const result = rows.find(row => row.startsWith('complete '))
  if (!result) continue
  if (dense) {
    const actual = mutation ? count - 2 : mode === 'empty' ? 0 : count
    if (!result.startsWith('complete mode=' + mode + ' sessions=' + actual + ' messages=' + (actual * 2) + ' ') ||
        (mode === 'read' && (rows.filter(row => row.includes('valid=true')).length !== 5 ||
         !rows.some(row => row.startsWith('page2 verified=60 '))))) throw new Error('Dense check failed')
    if (mode === 'studio-seed' && !rows.some(row => row.startsWith('studio saved=270000 bytes='))) {
      throw new Error('Studio seeding failed')
    }
    if ((studioImport || mode === 'studio-read' || mode === 'studio-search') && (!result.includes('checks=passed') ||
        !rows.some(row => row.startsWith('studio verified=300000 plain=30000 chapters=269760 characters=240 projects=180 major=135000 ')) ||
        !rows.some(row => row.startsWith('studio lookups=64 ')))) throw new Error('Studio verification failed')
    if (studioImport) {
      const shape = mode.slice('studio-import-'.length)
      const phases = shape === 'local' ? 3 : 2
      for (const size of [100, 1000, 3000, 30000, 100000, 270000]) {
        if (!rows.some(row => row.startsWith('studio imported=' + shape + ' count=' + size +
          ' phases=' + phases + ' verified=true '))) throw new Error('Incomplete import probe: ' + shape + ' ' + size)
      }
    }
    if (mode === 'studio-search' && (
      !rows.some(row => row.startsWith('studio title=d-0 ') && row.includes(' cancel=true ')) ||
      !rows.some(row => row.startsWith('studio hits=299760 plain=30000 project=269760 pages=2 ')) ||
      !rows.some(row => row.startsWith('studio body=d-0-a ')))) throw new Error('Studio search check failed')
    if (selection) {
      const before = mode === 'selection-verify' ? 'd-999' : 'd-0'
      const after = mode === 'selection-verify' ? 'd-0' : 'd-999'
      if (mode === 'selection-hold' ||
          !rows.some(row => row.startsWith('selection-loaded active=' + before + ' verified=1000 messages=2000 ')) ||
          !rows.some(row => row.startsWith('selection-committed active=' + after + ' rows=1000 '))) {
        throw new Error('Selection recovery failed')
      }
    }
    if (mode === 'switch' && (!result.includes('checks=passed') ||
        !rows.some(row => row.startsWith('verified switches=2 first=d-299999 second=d-299998 ') &&
          row.includes(' fallback=0 ')) || !rows.some(row => row.startsWith('selected early=false id=d-0 ')))) {
      throw new Error('Overlapping selections failed')
    }
    if (mode === 'typing' && ![1, 2, 3].every(n => rows.some(row => row.startsWith('verified chars=' + n + ' ') &&
        row.includes(' ordered=' + count + ' highlighted=120 ')))) throw new Error('Chinese query verification failed')
    if (mode === 'interaction' && !rows.some(row => row.startsWith('verified preview=') &&
        row.includes('ordered=120 total=' + count + ' '))) throw new Error('Page verification failed')
    const replacement = mode === 'typing' ? '青石街' : 'titlepin'
    if (interaction && (!result.includes('checks=passed') ||
        !rows.some(row => row.startsWith('verified cancellation=true final=' + replacement + ' ')) ||
        !rows.some(row => row.startsWith('selected early=true id=d-' + (count - 1) + ' ')) ||
        !rows.some(row => row.startsWith('verified resume=true id=d-' + (count - 1) + ' ')) ||
        !rows.some(row => row.startsWith('selected early=false id=d-0 ')))) throw new Error('Interaction check failed')
    break
  }
  if (!result.includes('sessions=' + count + ' messages=' + (listing ? 0 : count * 100) + ' failures=0 ') ||
    rows.filter(row => row.includes('valid=true')).length !== (listing ? 2 : 10)) {
    throw new Error('A search, record count or page check failed')
  }
  process.exitCode = 0
  break
}
if (Date.now() >= deadline) throw new Error('Probe timed out')
