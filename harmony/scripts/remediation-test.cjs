'use strict'

/**
 * 模块职责：针对 2026-12-18 复核确认的 HarmonyOS 残留缺陷提供定向回归测试，覆盖分支归档/工具时间线、缩进 Markdown 切分、前后摄及横竖屏对焦映射、草稿隐私字段校验、图标回退接线与重试快照恢复。
 * 调用链与依赖：基于 `node:test` 运行，依赖 `./native-test-runtime.cjs` 加载真实 `.ets` 模块；Markdown 切分探针仅执行编译后的纯函数，不触网也不写仓库文件。
 * 核心约束：测试必须断言修复后的可观察结果而非仅匹配实现文本；拒绝损坏的草稿附件，且源会话工具状态在克隆后保持不变。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const { sandbox, transpile, native, ets, context, conversation } = require('./native-test-runtime.cjs')

/** 编译并加载纯 Markdown 结构模块；外部依赖仅供其他函数使用，本文件只调用流式切分函数。 */
function loadMarkdownStructure() {
  const source = readFileSync(join(native, 'NativeMarkdownStructure.ets'), 'utf8')
  const js = transpile(source, 'NativeMarkdownStructure')
  const module = { exports: {} }
  const localRequire = (id) => {
    if (id === '@kit.ArkTS') return { url: {} }
    return {}
  }
  new Function('exports', 'require', 'module', js)(module.exports, localRequire, module)
  return module.exports
}

/** 编译真实工具时间线模块，仅替换其 URL 校验依赖，供分支测试注入真实收敛算法。 */
function loadToolTimelineSettlement() {
  const source = readFileSync(join(native, 'NativeToolTimeline.ets'), 'utf8')
  const js = transpile(source, 'NativeToolTimeline')
  const module = { exports: {} }
  new Function('exports', 'require', 'module', js)(module.exports,
    () => ({ safeNativeSourceUrl: (value) => value }), module)
  return module.exports.settleInterruptedNativeToolTimeline
}

test('branchConversation shares archive bytes but deep-settles an independent tool timeline', () => {
  const settle = loadToolTimelineSettlement()
  const { api } = sandbox({ './NativeToolTimeline': { settleInterruptedNativeToolTimeline: settle } })
  const source = conversation(api, 1)
  source.archiveJson = JSON.stringify({ images: [{ blobId: 'shared-image' }] })
  source.messages[1].toolTimeline = {
    steps: [
      { type: 'thinking', key: 'think', active: true },
      { type: 'search', key: 'search', status: 'wip', hasSuccessfulSearch: true, resultUrls: [] },
      { type: 'read_link', key: 'read', status: 'wip', url: 'https://example.invalid/' },
      { type: 'open', key: 'open', status: 'wip', pages: [{ id: 'p', url: 'https://example.invalid/', title: 'x', status: 'wip' }] },
      { type: 'find', key: 'find', status: 'wip', patterns: [{ id: 'f', pattern: 'x', status: 'wip' }] },
    ],
    answer: '',
    answerOffset: 0,
  }
  const originalTimeline = JSON.stringify(source.messages[1].toolTimeline)
  const branched = api.branchConversation(source, new Set(), '新对话', '分支', 1_700_000_000_000)
  assert.equal(branched.archiveJson, source.archiveJson)
  const clone = branched.messages[1].toolTimeline
  assert.ok(clone && clone !== source.messages[1].toolTimeline)
  assert.notEqual(clone.steps, source.messages[1].toolTimeline.steps)
  assert.equal(clone.steps.some((step) => step.type === 'read_link'), false)
  assert.equal(clone.steps.find((step) => step.type === 'thinking').active, false)
  assert.equal(clone.steps.find((step) => step.type === 'search').status, 'done')
  assert.equal(clone.steps.find((step) => step.type === 'open').pages[0].status, 'failed')
  assert.equal(clone.steps.find((step) => step.type === 'find').patterns[0].status, 'failed')
  assert.equal(JSON.stringify(source.messages[1].toolTimeline), originalTimeline)
})

test('streaming Markdown never commits a split before an indented list continuation after a blank line', () => {
  const { findStreamingMarkdownSplitOffset } = loadMarkdownStructure()
  assert.equal(findStreamingMarkdownSplitOffset('前言段落\n\n    - 子项 A\n    - 子项 B'), 0)
  assert.equal(findStreamingMarkdownSplitOffset('前言段落\n\n  1. 子项 A'), 0)
  const raw = '前言段落\n\n- 子项 A'
  assert.equal(findStreamingMarkdownSplitOffset(raw), raw.indexOf('- 子项 A'))
  assert.equal(findStreamingMarkdownSplitOffset('前言段落\n\n| 列 | 值 |\n| --- | --- |'), 0)
})

test('tap-to-focus mapping covers all display rotations and mirrors the front preview before rotation', () => {
  const env = sandbox({
    '@kit.CameraKit': { camera: {}, cameraPicker: {} },
    '@kit.ImageKit': { image: { ComponentType: { JPEG: 1 } } },
  })
  const { mapNativeCameraFocusPoint: map } = env.load('./NativeInlineCamera')
  const corners = [[0, 0], [1, 0], [0, 1], [1, 1]]
  const rear = [
    [{ x: 0, y: 1 }, { x: 0, y: 0 }, { x: 1, y: 1 }, { x: 1, y: 0 }],
    [{ x: 0, y: 0 }, { x: 1, y: 0 }, { x: 0, y: 1 }, { x: 1, y: 1 }],
    [{ x: 1, y: 0 }, { x: 1, y: 1 }, { x: 0, y: 0 }, { x: 0, y: 1 }],
    [{ x: 1, y: 1 }, { x: 0, y: 1 }, { x: 1, y: 0 }, { x: 0, y: 0 }],
  ]
  const front = [
    [{ x: 0, y: 0 }, { x: 0, y: 1 }, { x: 1, y: 0 }, { x: 1, y: 1 }],
    [{ x: 1, y: 0 }, { x: 0, y: 0 }, { x: 1, y: 1 }, { x: 0, y: 1 }],
    [{ x: 1, y: 1 }, { x: 1, y: 0 }, { x: 0, y: 1 }, { x: 0, y: 0 }],
    [{ x: 0, y: 1 }, { x: 1, y: 1 }, { x: 0, y: 0 }, { x: 1, y: 0 }],
  ]
  for (let rotation = 0; rotation < 4; rotation++) {
    corners.forEach(([u, v], index) => {
      assert.deepEqual(map(u, v, rotation, false), rear[rotation][index])
      assert.deepEqual(map(u, v, rotation, true), front[rotation][index])
    })
    assert.deepEqual(map(0.25, 0.5, rotation, false), map(0.25, 0.5, rotation + 4, false))
  }
  assert.deepEqual(map(-4, 9, 0, false), map(0, 1, 0, false))
})

test('draft storage rejects non-boolean excludeFromMemory instead of restoring a tampered privacy flag', async () => {
  const env = sandbox()
  const { NativeDraftStorage } = env.load('./NativeDraftStorage')
  const storage = new NativeDraftStorage()
  const ctx = context()
  await env.fileIo.mkdir(ctx.filesDir, { recursive: true })
  const base = {
    id: 'remote-doc', name: 'notes.txt', size: 12, isImage: false, mimeType: 'text/plain', purpose: 'user_data',
    createdAt: 1_700_000_000_000, serverId: 'server-doc', local: false,
  }
  const draft = (excludeFromMemory) => [{ sessionId: null, text: 'draft', files: [{ ...base, excludeFromMemory }] }]
  await assert.rejects(storage.save(ctx, draft('false')), /Invalid native composer draft attachment/)
  await assert.rejects(storage.save(ctx, draft(1)), /Invalid native composer draft attachment/)
  await storage.save(ctx, draft(true))
  const loaded = await storage.load(ctx)
  assert.equal(loaded.length, 1)
  assert.equal(loaded[0].files[0].excludeFromMemory, true)
  await storage.save(ctx, draft(undefined))
  assert.equal((await storage.load(ctx))[0].files[0].excludeFromMemory, undefined)
})

test('source cards and Markdown citation previews pass pageUrl for favicon fallback', () => {
  const panel = readFileSync(join(native, 'NativeSourcesPanel.ets'), 'utf8')
  const markdown = readFileSync(join(native, 'NativeMarkdown.ets'), 'utf8')
  assert.match(panel, /NativeSourceLogo\(\{\s*iconUrl: source\.siteIcon,\s*pageUrl: source\.url,/)
  assert.match(markdown, /NativeSourceLogo\(\{\s*iconUrl: this\.citationAnchor\.source\.siteIcon,\s*pageUrl: this\.citationAnchor\.source\.url,/)
})

test('retry snapshot restores the original reply and NativeChat wires it for error, stop and rejected output', () => {
  const { api } = sandbox()
  const session = conversation(api, 1)
  const original = session.messages[1]
  original.content = '原角色回复'
  original.status = 'done'
  original.stopReason = 'end_turn'
  const snapshot = JSON.parse(JSON.stringify(original))
  original.content = ''
  original.status = 'pending'
  original.stopReason = ''
  const restored = api.restoreConversationMessage(session, snapshot, 42)
  assert.notEqual(restored, session)
  assert.equal(restored.messages[1].content, '原角色回复')
  assert.equal(restored.messages[1].status, 'done')
  assert.equal(restored.messages[1].stopReason, 'end_turn')
  assert.equal(restored.updatedAt, 42)
  assert.equal(session.messages[1].content, '')
  const page = readFileSync(join(ets, 'pages/NativeChat.ets'), 'utf8')
  assert.match(page, /retrySnapshot\?: NativeConversationMessage/)
  // CR-05：仅对有效已完成旧回复拍快照；普通/创作会话保留 max_tokens，回滚新错误时显式提示。
  assert.match(page, /if \(usableNativeReplyText\(previous\)\) \{\s*reply\.retrySnapshot = JSON\.parse\(JSON\.stringify\(previous\)\) as NativeConversationMessage;/)
  assert.match(page, /const rejectedRetry = reply\.message\.stopReason === 'refusal' \|\| \(characterSession && reply\.message\.stopReason === 'max_tokens'\) \|\|/)
  assert.match(page, /reply\.retrySnapshot && \(error \|\| reply\.stopped \|\| rejectedRetry\)/)
  assert.match(page, /restoreConversationMessage\(current, restored\)/)
  assert.match(page, /describeNativeReplyFailure\(newFailure, this\.settings\.locale\)\.text/)
  assert.match(page, /!restoredRetry && !error && !reply\.stopped/)
})
