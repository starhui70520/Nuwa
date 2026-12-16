// Only runs the isolated benchmark. Never install, stop or clear the production bundle.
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
for (const key of ['cpus', 'ram-mib']) {
  if (args[key] !== undefined && !/^[1-9][0-9]{0,5}$/.test(args[key])) {
    throw new Error('Expected a positive integer for --' + key)
  }
}
if (!/^127\.0\.0\.1:\d{1,5}$/.test(args.device ?? '') ||
    !['seed', 'resume', 'read', 'listing'].includes(args.mode) ||
    !(listing ? [100000, 300000] : [20, 100, 1000, 3000]).includes(count)) {
  throw new Error('Use --device 127.0.0.1:<hdc-port> --mode seed|resume|read --sessions 20|100|1000|3000, or --mode listing --sessions 100000|300000')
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
shell('aa force-stop ' + id)
const start = shell('aa start -a EntryAbility -b ' + id + ' --ps mode ' + args.mode + ' --pi count ' + count)
if (!start.includes('start ability successfully')) throw new Error(start)
const deadline = Date.now() + 20 * 60 * 1000
let pid = ''
let observed = 0
while (Date.now() < deadline) {
  await delay(2000)
  const current = shell('pidof ' + id)
  if (!pid) {
    if (!/^\d+$/.test(current)) throw new Error('Probe did not start')
    pid = current
  }
  const rows = shell('hilog -x -T NuwaScale -P ' + pid).split(/\r?\n/)
    .filter(line => line.includes('/NuwaScale: ')).map(line => line.split('/NuwaScale: ')[1])
  for (const row of rows.slice(observed)) console.log(row)
  observed = rows.length
  if (current !== pid) throw new Error('Benchmark process died or was restarted')
  if (rows.some(row => row.startsWith('failed'))) throw new Error('Benchmark failed')
  const result = rows.find(row => row.startsWith('complete '))
  if (!result) continue
  if (!result.includes('sessions=' + count + ' messages=' + (listing ? 0 : count * 100) + ' failures=0 ') ||
    rows.filter(row => row.includes('valid=true')).length !== (listing ? 2 : 10)) {
    throw new Error('A search, record count or page check failed')
  }
  process.exitCode = 0
  break
}
if (Date.now() >= deadline) throw new Error('Probe timed out')
