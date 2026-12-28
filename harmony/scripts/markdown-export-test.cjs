'use strict'

/**
 * 模块职责：HarmonyOS 端“Markdown 导出选项”回归测试套件（NW-MDEO），覆盖导出选项接口与默认值、本地时间格式化、文档头、深度思考/消息时间开关、自选轮次导出与整会话导出的结构统一、`exportSessionsAsMarkdown` 选项透传、设置持久化往返与非法值回退，以及 `NativeChat` 页面方法、记忆面板与自定义弹窗组件的非 UI 接线。
 * 调用链与依赖：基于 `node:test` 运行，依赖 `./native-test-runtime.cjs` 在内存中即时转译并沙箱加载 `NativeContextCompaction`、`NativeHarmonyShare`、`NativeSettings`，并提取 `NativeChat` 页面方法与 `NativeMarkdownExportDialog` / `NativeContextMemorySheet` 组件方法。
 * 核心约束：
 * 1. 默认选项输出 = 既有整会话输出 + 文档头一行；`.zip` 备份路径不受导出选项影响。
 * 2. 仅用户消息输出 `*YYYY-MM-DD HH:mm*`（本地时区、24 小时制、补零），非法时间跳过；`includeThinking === false` 时完全不输出 `<details>` 块。
 *    每轮顺序与四端统一：`**用户：**` → 可选时间行 → 可选附件名 → 用户正文 → `**助手：**` → 可选思考块 → 助手正文 → `---`。
 * 3. 选项“切换即保存”：弹窗开关变更即时写入设置并持久化，所有 Markdown 导出入口均从设置构造选项传入；仅在用户选用 Markdown 时弹出选项对话框。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { sandbox, pageMethods, componentMethods, context, ets, native, transpile } = require('./native-test-runtime.cjs')

const TIME_LINE = /^\*\d{4}-\d{2}-\d{2} \d{2}:\d{2}\*$/m
const HEADER_EN = /^> Exported at \d{4}-\d{2}-\d{2} \d{2}:\d{2} · (\d+) rounds$/m
const localTime = (month, day, hour, minute) => new Date(2026, month - 1, day, hour, minute, 0, 0)
const NO_THINKING = { includeThinking: false, includeTimestamps: false }
const FIXED_NOW = localTime(12, 26, 0, 30).getTime()

/** 构造线性可见会话：每个轮次为 `{ q, a, reasoning?, files?, at? }`，助手消息均为已完成可用回复。 */
function linearSession(id, title, rounds) {
  const messages = []
  let previous = null
  rounds.forEach((round, index) => {
    const at = round.at ?? 1700000000000 + index * 60000
    const q = {
      id: `${id}-q${index}`, role: 'user', content: round.q, reasoning: '', createdAt: at,
      parentId: previous ? previous.id : null, files: round.files,
    }
    const a = {
      id: `${id}-a${index}`, role: 'assistant', content: round.a, reasoning: round.reasoning ?? '', createdAt: at + 1000,
      status: 'done', stopReason: 'end_turn',
    }
    if (previous) previous.selectedChildId = q.id
    q.selectedChildId = a.id
    a.parentId = q.id
    messages.push(q, a)
    previous = a
  })
  return { id, title, createdAt: 1700000000000, updatedAt: 1700000000000, rootMessageId: messages.length ? messages[0].id : null, messages }
}

/** 返回文档中所有时间行的行号（用于断言时间行仅出现在用户标签之后）。 */
const timeLineIndexes = lines => lines.map((line, index) => TIME_LINE.test(line) ? index : -1).filter(index => index >= 0)

/** 在固定的 `Date.now()` 下执行函数，便于精确断言文档头导出时间。 */
function withFixedNow(epochMs, run) {
  const realNow = Date.now
  Date.now = () => epochMs
  try {
    return run()
  } finally {
    Date.now = realNow
  }
}

/** 构造内存版 `Preferences` 与 `AssetStoreKit`（无任何已存凭据）设置沙箱，用于 `NativeSettingsController` 往返测试。 */
function settingsDevice() {
  const stored = new Map()
  let cache = new Map(stored)
  const preferences = {
    async getPreferences() {
      return {
        async get(key, fallback) { return cache.get(key) ?? fallback },
        async has(key) { return cache.has(key) },
        async put(key, value) { cache.set(key, value) },
        async flush() { for (const [key, value] of cache) stored.set(key, value) },
      }
    },
    async removePreferencesFromCache() { cache = new Map(stored) },
  }
  const asset = {
    Tag: { ALIAS: 'alias', SECRET: 'secret', DATA_LABEL_NORMAL_1: 'binding', DATA_LABEL_CRITICAL_1: 'oldBinding', RETURN_TYPE: 'mode' },
    ReturnType: { ALL: 0 }, Accessibility: {},
    async query() { throw Object.assign(new Error('not found'), { code: 24000002 }) },
  }
  const env = sandbox({
    '@kit.ArkData': { preferences }, '@kit.AssetStoreKit': { asset },
    './NativeLocation': { defaultNativeLocale: () => 'zh-CN', restoreNativeLocation: () => null },
    './NativeDevicePerf': { isHarmonyLowPerfDevice: () => false, yieldNativeTurn: async () => {}, onHarmonyLowMemory: () => () => {},
      normalizeHarmonyVisualEffectMode: () => 'auto', setHarmonyVisualEffectMode() {} },
  })
  const controller = new (env.load('./NativeSettings').NativeSettingsController)()
  // `reboot` 模拟进程重启：丢弃内存缓存，后续读取全部回落到已刷盘的 `stored`。
  return { stored, reboot: () => { cache = new Map(stored) }, controller, ctx: context() }
}

/** 构造带文件保存器桩的 `NativeHarmonyShare` 沙箱，捕获 `exportSessionsAsMarkdown` 实际写出的 Markdown 文本。 */
function sharing() {
  const env = sandbox({
    '@kit.ArkData': { uniformTypeDescriptor: { UniformDataType: { MARKDOWN: 'md' } } },
    '@kit.ShareKit': { systemShare: {}, harmonyShare: {} },
    './NativeImmersiveUI': {},
  })
  const target = '/sandbox/fixture-export.md'
  env.fileIo.data.set(target, Buffer.alloc(0))
  const kit = env.load('@kit.CoreFileKit')
  kit.picker = {
    DocumentSaveOptions: class { constructor() { this.newFileNames = [] } },
    DocumentViewPicker: class { async save() { return [target] } },
  }
  kit.fileUri = { getUriFromPath: path => 'file://docs' + path }
  const share = env.load('./NativeHarmonyShare')
  /** 每次导出前清空目标文件（内存桩的 TRUNC 不会重置已有内容），返回写出的文本。 */
  const written = async (...args) => {
    env.fileIo.data.set(target, Buffer.alloc(0))
    assert.equal(await share.exportSessionsAsMarkdown(context(), ...args), true)
    return env.fileIo.data.get(target).toString('utf8')
  }
  return { env, target, share, written }
}

test('NW-MDEO-01 default options, local 24h time formatting and invalid timestamps', () => {
  const { api } = sandbox()
  assert.deepEqual(api.defaultNativeMarkdownExportOptions(), { includeThinking: true, includeTimestamps: false })
  assert.equal(api.formatNativeMarkdownExportTime(localTime(1, 5, 7, 8).getTime()), '2026-01-05 07:08')
  assert.equal(api.formatNativeMarkdownExportTime(localTime(11, 23, 18, 45).getTime()), '2026-11-23 18:45')
  assert.equal(api.formatNativeMarkdownExportTime(localTime(12, 31, 0, 0).getTime()), '2026-12-31 00:00')
  for (const bad of [0, -1, NaN, Infinity, -Infinity, undefined, null, 1e20]) {
    assert.equal(api.formatNativeMarkdownExportTime(bad), '', `expected empty for ${String(bad)}`)
  }
})

test('NW-MDEO-02 default session export equals the legacy structure plus exactly one header line', () => {
  const { api } = sandbox()
  const s1 = linearSession('m1', '架构评审', [{
    q: '请检查导出方案', a: '建议流式写出 Markdown。', reasoning: '先分析内存开销',
    files: [{ id: 'f1', name: 'spec.pdf', size: 120, isImage: false }], at: localTime(1, 5, 7, 8).getTime(),
  }])
  const md = withFixedNow(FIXED_NOW, () => api.formatNativeSessionAsMarkdown(s1, 'zh-CN'))
  const lines = md.split('\n')
  // 文档头：`# 标题`、空行、元信息行（导出时间取 Date.now()）、空行
  assert.deepEqual(lines.slice(0, 4), ['# 架构评审', '', '> 导出时间：2026-12-26 00:30 · 共 1 轮对话', ''])
  // 其余结构与既有整会话输出逐行一致（无时间行）
  assert.equal(lines.slice(4).join('\n'), [
    '## 第 1 轮', '', '**用户：**', '', '> 附件：spec.pdf', '', '请检查导出方案', '',
    '**助手：**', '',
    '<details>', '<summary>深度思考</summary>', '', '先分析内存开销', '', '</details>', '',
    '建议流式写出 Markdown。', '',
  ].join('\n'))
  assert.equal(TIME_LINE.test(md), false)
  // 既有两参数调用与显式默认选项完全等价
  assert.equal(withFixedNow(FIXED_NOW, () => api.formatNativeSessionAsMarkdown(s1, 'zh-CN', api.defaultNativeMarkdownExportOptions())), md)
})

test('NW-MDEO-03 includeThinking=false omits the collapsible thinking block entirely', () => {
  const { api } = sandbox()
  const s1 = linearSession('m1', '架构评审', [{ q: '请检查导出方案', a: '建议流式写出 Markdown。', reasoning: '先分析内存开销' }])
  const md = api.formatNativeSessionAsMarkdown(s1, 'zh-CN', NO_THINKING)
  assert.doesNotMatch(md, /<details>|<\/details>|<summary>|深度思考|Deep Thinking|先分析内存开销/)
  assert.equal(md.split('\n').slice(4).join('\n'), [
    '## 第 1 轮', '', '**用户：**', '', '请检查导出方案', '', '**助手：**', '', '建议流式写出 Markdown。', '',
  ].join('\n'))
  // 无思考内容时默认输出也不产生空折叠块
  const plain = api.formatNativeSessionAsMarkdown(linearSession('p1', '', [{ q: '问', a: '答' }]), 'en-US')
  assert.ok(plain.includes('## Round 1\n\n**User:**\n\n问\n\n**Assistant:**\n\n答\n'))
})

test('NW-MDEO-04 includeTimestamps adds a padded local time line only after the user label; invalid times are skipped', () => {
  const { api } = sandbox()
  const chat = linearSession('t1', '时间', [
    { q: '第一问', a: '第一答', reasoning: '思考一', at: localTime(2, 3, 9, 5).getTime() },
    { q: '第二问', a: '第二答', at: localTime(2, 3, 23, 59).getTime() + 60000 },
  ])
  for (const invalid of [0, -5, NaN, Infinity]) {
    chat.messages[0].createdAt = invalid
    const skippedLines = api.formatNativeSessionAsMarkdown(chat, 'zh-CN', { includeThinking: true, includeTimestamps: true }).split('\n')
    // 非法时间：第 1 轮无时间行，`**用户：**` 后空行直接接正文；仅第 2 轮保留时间行
    assert.deepEqual(skippedLines.slice(4, 9), ['## 第 1 轮', '', '**用户：**', '', '第一问'], String(invalid))
    assert.deepEqual(timeLineIndexes(skippedLines).map(index => skippedLines[index]), ['*2026-02-04 00:00*'], String(invalid))
  }
  chat.messages[0].createdAt = localTime(2, 3, 9, 5).getTime()
  const lines = api.formatNativeSessionAsMarkdown(chat, 'zh-CN', { includeThinking: true, includeTimestamps: true }).split('\n')
  // 时间行紧跟 `**用户：**`（中间空行），其后空行再接正文
  assert.deepEqual(lines.slice(4, 11), ['## 第 1 轮', '', '**用户：**', '', '*2026-02-03 09:05*', '', '第一问'])
  const second = lines.indexOf('## 第 2 轮')
  assert.deepEqual(lines.slice(second, second + 7), ['## 第 2 轮', '', '**用户：**', '', '*2026-02-04 00:00*', '', '第二问'])
  // 仅两条用户消息各有一行时间；每个时间行的上方两行都是 `**用户：**`
  const timeIndexes = timeLineIndexes(lines)
  assert.equal(timeIndexes.length, 2)
  assert.deepEqual(timeIndexes.map(index => lines[index - 2]), ['**用户：**', '**用户：**'])
  // 助手区块不含时间行：`**助手：**` 后依次为折叠思考块与正文（第 2 轮无思考，空行后直接接正文）
  const assistantIndexes = lines.map((line, index) => line === '**助手：**' ? index : -1).filter(index => index >= 0)
  assert.deepEqual(assistantIndexes.map(index => [lines[index + 1], lines[index + 2]]), [['', '<details>'], ['', '第二答']])
  assert.equal(lines[assistantIndexes[0] + 5], '思考一')
  assert.equal(lines[assistantIndexes[0] + 9], '第一答')
  assert.equal(TIME_LINE.test(lines.slice(assistantIndexes[0], assistantIndexes[0] + 10).join('\n')), false)
  // 附件名仍位于时间行之后
  const withFile = linearSession('t2', '', [{ q: '看图', a: '好的', files: [{ id: 'i', name: 'a.png' }], at: localTime(2, 3, 9, 5).getTime() }])
  assert.ok(api.formatNativeSessionAsMarkdown(withFile, 'en-US', { includeThinking: true, includeTimestamps: true })
    .includes('**User:**\n\n*2026-02-03 09:05*\n\n> Attachments: a.png\n\n看图\n'))
})

test('NW-MDEO-05 header round count follows body numbering, English header wording, multi-session separators', () => {
  const { api } = sandbox()
  const three = linearSession('c2', '', [{ q: 'a', a: 'A' }, { q: 'b', a: 'B' }, { q: 'c', a: 'C' }])
  const md = withFixedNow(FIXED_NOW, () => api.formatNativeSessionAsMarkdown(three, 'zh-CN'))
  assert.ok(md.startsWith('# 未命名对话\n\n> 导出时间：2026-12-26 00:30 · 共 3 轮对话\n\n'))
  assert.equal((md.match(/^## 第 \d+ 轮$/gm) ?? []).length, 3)
  // 助手开场的可见链路：正文把开场白计为第 1 轮，文档头 N 与之一致
  const opening = linearSession('o1', '开场', [{ q: '你好', a: '你好！' }])
  const greeting = { id: 'g0', role: 'assistant', content: '我是角色。', reasoning: '', createdAt: 1700000000000,
    parentId: null, status: 'done', selectedChildId: opening.messages[0].id }
  opening.messages[0].parentId = greeting.id
  opening.rootMessageId = greeting.id
  opening.messages.unshift(greeting)
  const withOpening = api.formatNativeSessionAsMarkdown(opening, 'en-US')
  assert.match(withOpening, HEADER_EN)
  assert.equal(withOpening.match(HEADER_EN)[1], '2')
  assert.equal((withOpening.match(/^## Round \d+$/gm) ?? []).length, 2)
  assert.ok(withOpening.includes('## Round 1\n\n**Assistant:**\n\n我是角色。\n'))
  const en = api.formatNativeSessionAsMarkdown(linearSession('e1', '', [{ q: 'Q', a: 'A', reasoning: 'R', files: [{ id: 'f', name: 'spec.pdf' }] }]), 'en-US')
  assert.match(en, /^> Exported at \d{4}-\d{2}-\d{2} \d{2}:\d{2} · 1 rounds$/m)
  for (const piece of ['# Untitled Chat', '**User:**', '> Attachments: spec.pdf', '<summary>Deep Thinking</summary>', '**Assistant:**']) {
    assert.ok(en.includes(piece), piece)
  }
  const multi = api.formatNativeSessionsAsMarkdown([three, opening], 'en-US', NO_THINKING)
  assert.equal((multi.match(/^> Exported at .* · \d+ rounds$/gm) ?? []).length, 2)
  assert.equal((multi.match(/^# /gm) ?? []).length, 2)
  assert.ok(multi.includes('\n\n---\n\n'))
  assert.doesNotMatch(multi, /<details>/)
  assert.equal(api.formatNativeSessionsAsMarkdown([], 'zh-CN'), '')
})

test('NW-MDEO-06 selected rounds export shares the whole-session structure with renumbered rounds', () => {
  const { api } = sandbox()
  const chat = linearSession('sel', '选段', [
    { q: '问题一', a: '回答一', reasoning: '思考一', at: localTime(3, 1, 8, 1).getTime() },
    { q: '问题二', a: '回答二', at: localTime(3, 2, 8, 2).getTime() },
    { q: '', a: '回答三', reasoning: '思考三', at: localTime(3, 3, 8, 3).getTime(),
      files: [{ id: 'x', name: 'a.png' }, { id: 'y', name: 'b.pdf' }, { id: 'z', name: '  ' }] },
  ])
  let md = ''
  let whole = ''
  withFixedNow(FIXED_NOW, () => {
    // 乱序、越界与负数下标：过滤后升序，轮次自 1 重新编号，附件名列出（空白名忽略），默认含折叠思考块
    md = api.exportSelectedNativeRoundsMarkdown(chat, [2, 0, 7, -1], 'zh-CN')
    // 与整会话导出结构逐字节一致（仅多出轮次间的 `---` 分隔）
    const filtered = api.buildFilteredConversationForRounds(chat, [2, 0], 'zh-CN')
    filtered.title = chat.title
    whole = api.formatNativeSessionAsMarkdown(filtered, 'zh-CN')
  })
  assert.equal(md, [
    '# 选段', '', '> 导出时间：2026-12-26 00:30 · 共 2 轮对话', '',
    '## 第 1 轮', '', '**用户：**', '', '问题一', '',
    '**助手：**', '', '<details>', '<summary>深度思考</summary>', '', '思考一', '', '</details>', '', '回答一', '', '---', '',
    '## 第 2 轮', '', '**用户：**', '', '> 附件：a.png、b.pdf', '',
    '**助手：**', '', '<details>', '<summary>深度思考</summary>', '', '思考三', '', '</details>', '', '回答三', '', '---', '',
  ].join('\n'))
  assert.doesNotMatch(md, /^### /m)
  assert.equal(TIME_LINE.test(md), false)
  assert.equal(md.replace(/\n\n---\n\n/g, '\n\n').replace(/\n---\n$/, ''), whole)
  // 选项：关闭思考、开启时间（英文文案）
  const custom = api.exportSelectedNativeRoundsMarkdown(chat, [1], 'en-US', { includeThinking: false, includeTimestamps: true })
  assert.equal(custom.split('\n').slice(4).join('\n'), [
    '## Round 1', '', '**User:**', '', '*2026-03-02 08:02*', '', '问题二', '', '**Assistant:**', '', '回答二', '', '---', '',
  ].join('\n'))
  // 既有三参数调用保持可用；空选择仅输出标题与 0 轮文档头
  assert.match(api.exportSelectedNativeRoundsMarkdown(chat, [1], 'zh-CN'), /^> 导出时间：.* · 共 1 轮对话$/m)
  assert.match(api.exportSelectedNativeRoundsMarkdown(chat, [], 'zh-CN'), /^> 导出时间：.* · 共 0 轮对话$/m)
})

test('NW-MDEO-07 exportSessionsAsMarkdown forwards options to the file writer', async () => {
  const { written } = sharing()
  const chat = linearSession('s1', '透传', [{ q: '问', a: '答', reasoning: '思考', at: localTime(3, 1, 8, 1).getTime() }])
  const custom = await written([chat], false, 'zh-CN', undefined, undefined, { includeThinking: false, includeTimestamps: true })
  assert.match(custom, /^# 透传\n\n> 导出时间：.*共 1 轮对话$/m)
  assert.ok(custom.includes('**用户：**\n\n*2026-03-01 08:01*\n\n问\n\n**助手：**\n\n答\n'))
  assert.doesNotMatch(custom, /<details>|思考/)
  // 缺省参数：既有六参数以内调用保持默认行为（含思考块、无时间行）
  const legacy = await written([chat], false, 'zh-CN')
  assert.ok(legacy.includes('<summary>深度思考</summary>') && legacy.includes('思考'))
  assert.equal(TIME_LINE.test(legacy), false)
})

test('NW-MDEO-08 markdown export preferences round-trip with defaults for missing or invalid values', async () => {
  const device = settingsDevice()
  const fresh = await device.controller.load(device.ctx)
  assert.equal(fresh.markdownExportIncludeThinking, true)
  assert.equal(fresh.markdownExportIncludeTimestamps, false)
  await device.controller.save(device.ctx, { ...fresh, markdownExportIncludeThinking: false, markdownExportIncludeTimestamps: true })
  device.reboot()
  const persisted = await device.controller.load(device.ctx)
  assert.equal(persisted.markdownExportIncludeThinking, false)
  assert.equal(persisted.markdownExportIncludeTimestamps, true)
  assert.equal(device.stored.get('markdownExportIncludeThinking'), false)
  assert.equal(device.stored.get('markdownExportIncludeTimestamps'), true)
  // 缺省字段（旧版本快照）保存时回退默认值，而非写入 undefined
  await device.controller.save(device.ctx, { ...persisted, markdownExportIncludeThinking: undefined, markdownExportIncludeTimestamps: undefined })
  assert.equal(device.stored.get('markdownExportIncludeThinking'), true)
  assert.equal(device.stored.get('markdownExportIncludeTimestamps'), false)
  // 存储中的非法值回退默认
  for (const bad of ['nope', 1, null, 'false', 'true', false, true]) {
    device.stored.set('markdownExportIncludeThinking', bad)
    device.stored.set('markdownExportIncludeTimestamps', bad)
    device.reboot()
    const loaded = await device.controller.load(device.ctx)
    // 仅布尔 `false` 关闭“包含深度思考”（其余一律视为默认开启）；仅布尔 `true` 开启“包含消息时间”
    assert.equal(loaded.markdownExportIncludeThinking, bad !== false, `thinking fallback for ${String(bad)}`)
    assert.equal(loaded.markdownExportIncludeTimestamps, bad === true, `timestamps fallback for ${String(bad)}`)
  }
})

test('NW-MDEO-09 page resolves options from settings, saves toggles immediately and settles the dialog promise', async () => {
  const { api } = sandbox()
  const saved = []
  const dialog = { opens: 0, closes: 0 }
  const page = pageMethods(api, ['currentMarkdownExportOptions', 'updateMarkdownExportOption', 'resizeMarkdownExportNotice',
    'confirmMarkdownExportOptions', 'closeMarkdownExportNotice', 'onBackPress', 'settingsSnapshot'])
  Object.assign(page, {
    settings: { locale: 'zh-CN', markdownExportIncludeThinking: 'nope', markdownExportIncludeTimestamps: 1 },
    markdownExportNoticeResolve: null,
    markdownExportNoticeController: { open() { dialog.opens++ }, close() { dialog.closes++ } },
    saveSettings: async () => { saved.push(page.settingsSnapshot()) },
    viewportWidth: 390, viewportHeight: 820, compact: () => false, appFontScale: () => 1.25,
  })
  // 缺省/非法值回退默认
  assert.deepEqual(page.currentMarkdownExportOptions(), { includeThinking: true, includeTimestamps: false })
  page.settings = { locale: 'en-US', markdownExportIncludeThinking: false, markdownExportIncludeTimestamps: true }
  assert.deepEqual(page.currentMarkdownExportOptions(), { includeThinking: false, includeTimestamps: true })
  // 设置快照（`saveSettings` 持久化入口）携带两个新字段，避免保存时被重置为默认值
  const snapshot = page.settingsSnapshot()
  assert.equal(snapshot.markdownExportIncludeThinking, false)
  assert.equal(snapshot.markdownExportIncludeTimestamps, true)
  page.settings = { locale: 'zh-CN' }
  // 弹窗视图模型取自设置；确认/取消分别结算 Promise
  const first = page.confirmMarkdownExportOptions()
  assert.equal(dialog.opens, 1)
  assert.deepEqual(page.markdownExportNotice, {
    includeThinking: true, includeTimestamps: false, locale: 'zh-CN', fontScale: 1.25, compact: false, width: 358, maxHeight: 796,
  })
  // 切换即保存：写入设置、同步视图模型并持久化；未变化时不重复保存
  page.updateMarkdownExportOption('timestamps', true)
  page.updateMarkdownExportOption('thinking', false)
  page.updateMarkdownExportOption('thinking', false)
  assert.equal(saved.length, 2)
  assert.equal(page.settings.markdownExportIncludeThinking, false)
  assert.equal(page.settings.markdownExportIncludeTimestamps, true)
  assert.equal(page.markdownExportNotice.includeThinking, false)
  assert.equal(page.markdownExportNotice.includeTimestamps, true)
  page.closeMarkdownExportNotice(true)
  assert.equal(await first, true)
  assert.equal(page.markdownExportNotice, null)
  assert.equal(page.markdownExportNoticeResolve, null)
  assert.equal(dialog.closes, 1)
  assert.equal(page.currentMarkdownExportOptions().includeThinking, false)
  const cancelled = page.confirmMarkdownExportOptions()
  // 对话框已显示时不重复弹出，直接解析为 false
  assert.equal(await page.confirmMarkdownExportOptions(), false)
  assert.equal(dialog.opens, 2)
  page.closeMarkdownExportNotice(false)
  assert.equal(await cancelled, false)
  // 返回键拦截链关闭弹窗并消费事件
  page.confirmMarkdownExportOptions()
  assert.equal(page.onBackPress(), true)
  assert.equal(page.markdownExportNotice, null)
  // 紧凑布局下重建视图模型仍取自设置
  page.settings = { locale: 'en-US' }
  page.compact = () => true
  const compact = page.confirmMarkdownExportOptions()
  assert.equal(page.markdownExportNotice.compact, true)
  assert.equal(page.markdownExportNotice.locale, 'en-US')
  assert.equal(page.markdownExportNotice.width, 374)
  page.closeMarkdownExportNotice(false)
  assert.equal(page.markdownExportNotice, null)
  assert.equal(await compact, false)
})

test('NW-MDEO-10 every markdown entry applies saved options and asks for options only after choosing Markdown', async () => {
  const { api } = sandbox()
  const chat = linearSession('flow', '流程', [{ q: '问', a: '答', reasoning: '思考', at: localTime(3, 1, 8, 1).getTime() }])
  const plan = { sessions: [chat], skipped: 0, loadBody: async () => chat, checkCurrent: () => true }
  for (const settings of [
    { locale: 'zh-CN', markdownExportIncludeThinking: true, markdownExportIncludeTimestamps: false },
    { locale: 'zh-CN', markdownExportIncludeThinking: false, markdownExportIncludeTimestamps: true },
  ]) {
    const expected = { includeThinking: settings.markdownExportIncludeThinking, includeTimestamps: settings.markdownExportIncludeTimestamps }
    const events = []
    const mdExports = []
    const page = pageMethods({
      ...api,
      prepareHistoryExport: () => plan,
      exportSessionsAsMarkdown: async (_ctx, rows, viaShare, _locale, loadBody, current, options) => {
        mdExports.push({ rows, viaShare, loadBody, current, options })
        return true
      },
      exportSelectedNativeRoundsMarkdown: (session, indices, locale, options) => {
        mdExports.push({ options })
        return api.exportSelectedNativeRoundsMarkdown(session, indices, locale, options)
      },
      exportMarkdownDocument: async (_ctx, _title, markdown) => { mdExports.push({ markdown }); return true },
      shareSessionWithSystemPanel: async () => { events.push('zip-share') },
      shareSessionsWithSystemPanel: async () => { events.push('zip-share') },
    }, ['exportChatHistory', 'exportSidebarSelection', 'shareSessionById', 'exportSessionMarkdownById',
      'exportSelectedSessionRounds', 'currentMarkdownExportOptions', 'historyExportError', 'showHistoryExportCount'])
    let choice = 2
    let confirmations = 0
    let confirmed = true
    const dialogs = []
    const prompt = pick => () => ({ getPromptAction: () => ({ showDialog: async () => { dialogs.push(choice); return { index: pick() } } }) })
    let step = 0
    Object.assign(page, {
      loaded: true, settings, selectedIds: [chat.id], replies: [],
      storage: {}, backupBusy: false, historyWithPartialReplies: () => ({ sessions: [chat] }),
      backup: { exportToPicker: async () => { events.push('zip-save'); return true } },
      host: () => context(), session: () => chat, loadSessionForShare: async () => chat,
      label: zh => zh, toast() {}, trimConversationCache() {}, resetSelection() { events.push('cleared') },
      getUIContext: prompt(() => choice),
      confirmMarkdownExportOptions: async () => { confirmations++; events.push(confirmed ? 'confirm' : 'cancel'); return confirmed },
    })
    // 全部导出：Markdown → 选项对话框确认 → 按设置导出；ZIP 不弹选项
    await page.exportChatHistory()
    assert.deepEqual(events.splice(0), ['confirm'])
    assert.deepEqual(dialogs.splice(0), [2])
    assert.deepEqual(mdExports.pop(), { rows: plan.sessions, viaShare: false, loadBody: plan.loadBody, current: plan.checkCurrent, options: expected })
    choice = 1
    await page.exportChatHistory()
    assert.deepEqual(events.splice(0), ['zip-save'])
    assert.deepEqual(dialogs.splice(0), [1])
    assert.equal(confirmations, 1)
    // 多选导出：取消选项对话框不进入“保存/分享”选择，也不导出
    choice = 2
    confirmed = false
    await page.exportSidebarSelection()
    assert.deepEqual(events.splice(0), ['cancel'])
    assert.deepEqual(dialogs.splice(0), [2])
    assert.equal(mdExports.length, 0)
    assert.equal(page.backupBusy, false)
    // 确认后再选择“保存到文件”，按设置导出
    confirmed = true
    step = 0
    page.getUIContext = prompt(() => step++ === 0 ? 2 : 1)
    await page.exportSidebarSelection()
    assert.deepEqual(events.splice(0), ['confirm', 'cleared'])
    assert.deepEqual(dialogs.splice(0), [2, 2])
    assert.deepEqual(mdExports.pop().options, expected)
    // 单会话分享：Markdown 先确认选项；单会话直接导出 Markdown 不弹选项但沿用设置
    step = 0
    page.getUIContext = prompt(() => step++ === 0 ? 2 : 1)
    await page.shareSessionById(chat.id)
    assert.deepEqual(mdExports.pop(), { rows: [chat], viaShare: true, loadBody: undefined, current: undefined, options: expected })
    assert.deepEqual(events.splice(0), ['confirm'])
    const before = confirmations
    await page.exportSessionMarkdownById(chat.id, false)
    assert.deepEqual(mdExports.pop(), { rows: [chat], viaShare: false, loadBody: undefined, current: undefined, options: expected })
    // 自选轮次 Markdown 导出沿用设置；ZIP 选段导出不受影响
    await page.exportSelectedSessionRounds([0], true, false)
    assert.deepEqual(mdExports.shift(), { options: expected })
    const picked = mdExports.pop().markdown
    assert.equal(picked.includes('<summary>深度思考</summary>'), expected.includeThinking)
    assert.equal(TIME_LINE.test(picked), expected.includeTimestamps)
    await page.exportSelectedSessionRounds([0], false, false)
    assert.deepEqual(events.splice(0), ['zip-save'])
    assert.equal(confirmations, before)
    assert.equal(page.backupBusy, false)
  }
})

test('NW-MDEO-11 export options dialog and memory sheet wiring reuse the existing custom dialog pattern', async () => {
  const { api } = sandbox()
  // 弹窗组件非 UI 方法：双语文案与字号缩放
  const dialog = componentMethods(api, 'NativeMarkdownExportDialog', 'NativeMarkdownExportDialog', ['label', 'scaled'])
  Object.assign(dialog, { model: { locale: 'en-US', fontScale: 1.5 } })
  assert.equal(dialog.label('包含深度思考', 'Include deep thinking'), 'Include deep thinking')
  assert.equal(dialog.scaled(14), 21)
  dialog.model = { locale: 'zh-CN', fontScale: 1 }
  assert.equal(dialog.label('包含消息时间', 'Include message time'), '包含消息时间')
  // 记忆面板：Markdown 模式先经宿主确认选项，ZIP 模式与空选择不触发
  const sheet = componentMethods(api, 'NativeContextMemorySheet', 'NativeContextMemorySheet', ['exportSelectedRounds', 'promptExportMode'])
  const prompts = []
  sheet.promptExportMode = asMarkdown => prompts.push(asMarkdown)
  sheet.selectedRoundIndices = [0, 2]
  for (const confirmed of [true, false]) {
    sheet.onConfirmMarkdownExportOptions = async () => confirmed
    await sheet.exportSelectedRounds(true)
    assert.deepEqual(prompts.splice(0), confirmed ? [true] : [])
  }
  await sheet.exportSelectedRounds(false)
  assert.deepEqual(prompts.splice(0), [false])
  sheet.selectedRoundIndices = []
  await sheet.exportSelectedRounds(false)
  await sheet.exportSelectedRounds(true)
  assert.deepEqual(prompts, [])
  // 源码接线：复用 `CustomDialogController` + `@CustomDialog` 模式，文案走 `label(中文, 英文)`
  const dialogSource = readFileSync(join(native, 'NativeMarkdownExportDialog.ets'), 'utf8')
  assert.match(dialogSource, /^@CustomDialog\nexport struct NativeMarkdownExportDialog/m)
  assert.match(dialogSource, /@Link model: NativeMarkdownExportDialogModel \| null;/)
  assert.match(dialogSource, /Toggle\(\{ type: ToggleType\.Switch, isOn: isOn\(\) \}\)/)
  for (const label of ["'包含深度思考', 'Include deep thinking'", "'包含消息时间', 'Include message time'", "'导出', 'Export'", "'取消', 'Cancel'", "'Markdown 导出选项', 'Markdown Export Options'"]) {
    assert.ok(dialogSource.includes(`this.label(${label})`), label)
  }
  const pageSource = readFileSync(join(ets, 'pages/NativeChat.ets'), 'utf8')
  assert.match(pageSource, /new CustomDialogController\(\{\s*builder: NativeMarkdownExportDialog\(\{\s*model: this\.\$markdownExportNotice,/)
  assert.ok(pageSource.includes('onConfirmMarkdownExportOptions: (): Promise<boolean> => this.confirmMarkdownExportOptions(),'))
  assert.ok(pageSource.includes('} else if (this.markdownExportNotice) {\n      this.closeMarkdownExportNotice(false);'))
  // 三处格式选择弹窗保持不变（取消 / Nuwa 备份 (.zip) / Markdown (.md)），且 ZIP 分支不经过选项对话框
  assert.equal((pageSource.match(/\{ text: this\.label\('Nuwa 备份 \(\.zip\)', 'Backup \(\.zip\)'\), color: '#2563EB' \},/g) ?? []).length, 3)
  assert.equal((pageSource.match(/\{ text: this\.label\('Markdown \(\.md\)', 'Markdown \(\.md\)'\), color: '#2563EB' \},/g) ?? []).length, 3)
  assert.equal((pageSource.match(/if \(asMarkdown && !await this\.confirmMarkdownExportOptions\(\)\)/g) ?? []).length, 3)
  assert.equal((pageSource.match(/this\.currentMarkdownExportOptions\(\)/g) ?? []).length, 5)
  // ArkTS 严格约束静态守卫：组件文件的非 UI 前缀（模块头与视图模型）零诊断转译，且不得出现 any 或解构
  transpile(dialogSource.split('\n@CustomDialog')[0], 'NativeMarkdownExportDialog')
  assert.doesNotMatch(dialogSource, /:\s*any\b|\bas any\b|const \{|let \{/)
  assert.ok(dialogSource.startsWith('/**\n * 模块职责：'))
  // 全部改动的 Harmony 源文件：UTF-8 无 BOM、LF 换行
  for (const file of ['NativeMarkdownExportDialog.ets', 'NativeContextCompaction.ets', 'NativeContextMemorySheet.ets',
    'NativeHarmonyShare.ets', 'NativeSettings.ets', join('pages', 'NativeChat.ets')]) {
    const bytes = readFileSync(join(file.startsWith('pages') ? ets : native, file))
    assert.equal(bytes[0] === 0xEF && bytes[1] === 0xBB, false, `${file} must not start with a BOM`)
    assert.equal(bytes.includes(13), false, `${file} must use LF line endings`)
  }
})
