'use strict'

/**
 * 模块职责：HarmonyOS Node 侧零设备离线单元测试核心沙箱运行时，使用 Harmony SDK 内置的 ArkTS `typescript` 编译器在内存中即时转译 `.ets` 模块与 ArkUI `@Component` 组件非 UI 方法，并提供内存版 `@kit.*` 系统能力桩。
 * 调用链与依赖：被 `harmony/scripts/*-test.cjs` 所有回归测试套件共同导入；上游依赖环境变量 `ARK_TYPESCRIPT` 或 `DEVECO_SDK_HOME` 定位 OpenHarmony `ets-loader` 的 TypeScript 发行版，下游加载 `harmony/entry/src/main/ets/native/*.ets` 与 `pages/NativeChat.ets`。
 * 核心约束：
 * 1. 转译必须开启 `reportDiagnostics: true` 并断言零编译诊断错误；对混合了业务逻辑与声明式 UI 的 `.ets` 文件，按首个装饰器边界裁剪纯逻辑前缀编译，并通过 AST（`ts.ScriptKind.ETS`）精确抽取 `struct` 方法体独立验证。
 * 2. `memoryStorage()` 强制校验 `openSync(CREATE)` 前父目录已完成 `mkdir`，且默认拦截任何未显式打桩的 `http.createHttp()` 调用（`assert.fail`），杜绝测试意外触网或落盘。
 */
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join, basename, dirname } = require('node:path')
const { createHash, randomUUID } = require('node:crypto')
const ts = require(process.env.ARK_TYPESCRIPT || join(process.env.DEVECO_SDK_HOME,
  'default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'))
const ets = join(__dirname, '../entry/src/main/ets')
const native = join(ets, 'native')
const MiB = 1024 * 1024
const context = () => ({ filesDir: '/sandbox/' + randomUUID() })
const buffer = value => new TextEncoder().encode(value).buffer
const noEntry = () => Object.assign(new Error('missing'), { code: 13900002 })

/** 创建纯内存版 `@kit.CoreFileKit` `fileIo` 存储桩，校验建文件前目录已创建并同步提供同步/异步双套 I/O 接口。 */
function memoryStorage() {
  const data = new Map()
  const dirs = new Set()
  const positions = new Map()
  const io = {
    data, dirs, OpenMode: { READ_ONLY: 0, WRITE_ONLY: 1, CREATE: 2, TRUNC: 4, DIR: 8 },
    mkdir: async path => { dirs.add(path) },
    openSync(path, flags) {
      if (flags & 8) return { fd: path }
      if (flags & 2) {
        assert.ok(dirs.has(dirname(path).replaceAll('\\', '/')), 'mkdir must complete before open')
        data.set(path, Buffer.alloc(0))
      }
      if (!data.has(path)) throw noEntry()
      positions.set(path, 0)
      return { fd: path, name: basename(path) }
    },
    statSync(path) {
      if (!data.has(path)) throw noEntry()
      return { size: data.get(path).length, isFile: () => true }
    },
    // Callers that pass opts.offset keep the old absolute-start contract.
    // Callers that omit it follow and advance the fd cursor (matching POSIX/Harmony sequential read and lseek).
    lseek(fd, position) {
      positions.set(fd, position)
      return position
    },
    readSync(fd, output, opts = {}) {
      const start = opts.offset ?? positions.get(fd) ?? 0
      const copied = data.get(fd).copy(Buffer.from(output), 0, start, start + (opts.length ?? output.byteLength))
      if (opts.offset === undefined) positions.set(fd, start + copied)
      return copied
    },
    writeSync(fd, input) {
      const bytes = Buffer.from(input)
      data.set(fd, Buffer.concat([data.get(fd), bytes]))
      return bytes.length
    },
    closeSync() {},
    fsyncSync() {},
    renameSync(from, to) { data.set(to, data.get(from)); data.delete(from) },
    async unlink(file) { data.delete(file) },
    async readText(file) { if (!data.has(file)) throw noEntry(); return data.get(file).toString('utf8') },
    async listFile(dir) { return [...data.keys()].filter(file => file.startsWith(dir + '/')).map(file => basename(file)) },
  }
  for (const fn of ['open', 'read', 'write', 'close', 'fsync', 'rename', 'stat']) {
    io[fn] = async (...args) => io[fn + 'Sync'](...args)
  }
  return io
}

const util = {
  TextEncoder: class { encodeInto(s) { return new TextEncoder().encode(s) } },
  TextDecoder: { create(encoding, options) {
    const decoder = new TextDecoder(encoding, options)
    return { decodeToString: (bytes, opt) => decoder.decode(bytes, opt) }
  } },
  generateRandomUUID: () => randomUUID(),
  Base64Helper: class {
    encodeToStringSync(bytes) { return Buffer.from(bytes).toString('base64') }
    decodeSync(text) { return new Uint8Array(Buffer.from(text, 'base64')) }
  },
}
const cryptoFramework = { createMd() {
  const hash = createHash('sha256')
  return { updateSync: ({ data }) => hash.update(data), digestSync: () => ({ data: hash.digest() }) }
} }

/** 调用 Harmony SDK 的 TypeScript 编译器将 `.ets` 源码即时转译为 CommonJS 模块代码，并断言无任何语法或类型诊断错误。 */
function transpile(source, name) {
  const compiled = ts.transpileModule(source, {
    fileName: name + '.ts', reportDiagnostics: true,
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
  })
  assert.deepEqual((compiled.diagnostics ?? []).map(d => ts.flattenDiagnosticMessageText(d.messageText, '\n')), [])
  return compiled.outputText
}

const moduleFactories = new Map()
/** 创建隔离的原生模块执行沙箱，按需注入 `@kit.*` 覆盖桩并加载核心 `Native*` 业务模块导出集。 */
function sandbox(overrides = {}) {
  const fileIo = memoryStorage()
  const logs = []
  const http = { createHttp: () => assert.fail('Unexpected HTTP request'), RequestMethod: { POST: 'POST' } }
  const kits = {
    '@kit.ArkTS': { util, url: { URL: { parseURL: value => new URL(value) } } },
    '@kit.CoreFileKit': { fileIo }, '@kit.CryptoArchitectureKit': { cryptoFramework },
    '@kit.NetworkKit': { http }, '@kit.BasicServicesKit': { BusinessError: Error },
    '@kit.ImageKit': { image: {} }, '@kit.ArkData': {}, '@kit.AbilityKit': {},
    './NativeFeedbackService': { recordNativeFeedbackLog: async (...args) => { logs.push(args.slice(1)) } },
    './NativeDevicePerf': {
      isHarmonyLowPerfDevice: () => false,
      yieldNativeTurn: async () => {},
      onHarmonyLowMemory: () => () => {},
    },
    './NativeAvifPreview': { NATIVE_AVIF_PREVIEW_SUFFIX: '.preview', writeNativeAvifPreview: async () => {} },
    './NativeToolTimeline': {}, './NativeChatSources': {}, './NativeReadLinks': {},
    ...overrides,
  }
  const load = spec => {
    if (kits[spec]) return kits[spec]
    assert.match(spec, /^\.\/Native\w+$/)
    const exports = {}
    kits[spec] = exports
    if (!moduleFactories.has(spec)) {
      const source = readFileSync(join(native, spec + '.ets'), 'utf8').split('\n@Component')[0]
      moduleFactories.set(spec, new Function('exports', 'require', transpile(source, basename(spec))))
    }
    moduleFactories.get(spec)(exports, load)
    return exports
  }
  const api = {}
  for (const name of ['NativeRequestUsage', 'NativeReplyNotice', 'NativeConversation', 'NativeHistoryExport', 'NativeBackupFiles', 'NativeChatStorage', 'NativeChatBackup', 'NativeDraftStorage',
    'NativeChatClient', 'NativeModelRoute', 'NativeChatQuotas', 'NativeImageMemory', 'NativeImageRecall', 'NativeWireImages', 'NativeDirectorTurn', 'NativeRequestCompatibility', 'NativeChatAttachments', 'NativeCharacterStudio', 'NativeCharacterStudioStorage',
    'NativeContextCompaction', 'NativeRequestAttachments', 'NativeFixedMemory', 'NativeFixedRules', 'NativeFeedbackService']) Object.assign(api, load('./' + name))
  return { api, fileIo, http, logs, load }
}

const pageFile = join(ets, 'pages/NativeChat.ets')
const pageSource = ts.createSourceFile(pageFile, readFileSync(pageFile, 'utf8'), ts.ScriptTarget.Latest, true, ts.ScriptKind.ETS)
// Declarative ArkUI builders require hvigor. Validate each selected non-UI method separately below.
const pageStruct = pageSource.statements.find(item => item.name?.getText(pageSource) === 'NativeChat')
/** 从 ArkUI `struct`（默认为 `NativeChat` 页面）AST 中按方法名精确提取非 UI 成员方法并编译为可独立实例化的测试类。 */
function pageMethods(api, names, struct = pageStruct, source = pageSource) {
  const methods = names.map(name => {
    const method = struct.members.find(m => ts.isMethodDeclaration(m) && m.name?.getText(source) === name)
    assert.ok(method, 'Missing method ' + name)
    return method.getText(source)
  })
  const js = transpile('class Page {\n' + methods.join('\n') + '\n}', 'NativeChatMethods')
  const Page = new Function(...Object.keys(api), js + '\nreturn Page')(...Object.values(api))
  return new Page()
}

/** 构造包含 `count` 轮标准一问一答且父子指针闭合的 `NativeConversation` 测试会话。 */
function conversation(api, count, answer = '城门已开启。'.repeat(60)) {
  const session = api.createConversation(1700000000000)
  for (let i = 0; i < count; i++) {
    const q = api.createConversationMessage('user', '问' + i, '', session.createdAt + i * 2)
    const a = api.createConversationMessage('assistant', answer, '', session.createdAt + i * 2 + 1, 'done')
    const last = session.messages.at(-1)
    if (last) last.selectedChildId = q.id
    else session.rootMessageId = q.id
    q.parentId = last?.id ?? null
    q.selectedChildId = a.id
    a.parentId = q.id
    session.messages.push(q, a)
  }
  return session
}

/** 从 `ets/native/<file>.ets` 指定 `@Component` 结构体 AST 中提取成员方法子集供组件级状态机单测调用。 */
function componentMethods(api, file, structName, names) {
  const path = join(native, file + '.ets')
  const source = ts.createSourceFile(path, readFileSync(path, 'utf8'), ts.ScriptTarget.Latest, true, ts.ScriptKind.ETS)
  const struct = source.statements.find(item => item.name?.getText(source) === structName)
  assert.ok(struct, 'Missing ' + structName)
  return pageMethods(api, names, struct, source)
}

/** 创建可由外部手动触发 `resolve`/`reject` 的异步栅栏辅助对象，用于精确编排并发竞态时序。 */
function gate() {
  let resolve, reject
  const promise = new Promise((done, fail) => { resolve = done; reject = fail })
  return { promise, resolve, reject }
}

module.exports = {
  ts, ets, native, MiB, context, buffer, noEntry, memoryStorage, util, cryptoFramework, transpile, sandbox,
  pageFile, pageSource, pageStruct, pageMethods, conversation, componentMethods, gate
}
