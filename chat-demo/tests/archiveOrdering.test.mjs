/**
 * 模块职责：归档文件名碰撞隔离、第三方工具重打包乱序 ZIP 容错、跨标签页 Web Locks 导出与删除并发顺序以及增量合并记忆保护测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs` 与 `fflate`，测试 `db.ts`、`store.ts`、`backup.ts`、`exportArchive.ts`、`merge.ts` 与 `paths.ts`。
 * 核心约束：
 * 1. 即使附件 ID/文件名存在共享前缀（`a`+`b_c.txt` vs `a_b`+`c.txt`）或含 NUL 控制字符与孤立代理项，`export_path` 也必须保持互异且清洗掉非法字符；
 * 2. 被 macOS Finder 重打包（含 `.DS_Store`、`__MACOSX` 及逆序条目）的归档仍能幂等导入，但缺失 `manifest.json` 或混入未登记会话 JSON 必须拒绝；
 * 3. 已启动的导出在 `navigator.locks` 保护下不得因并发 `removeSession` 丢失未缓存原件，而后续导出必须观测到已完成删除；
 * 4. 会话增量扩展合并（`extend`）必须保留本地用户手改记忆（`editedByUser`）与本地已确认的授权状态，同时吸收新轮次记忆与排除标记。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { unzipSync, zipSync } from 'fflate'
import { conversation, memory } from './fixtures.mjs'

const db = await import('../src/services/chat/db.ts')
const store = await import('../src/services/chat/store.ts')
const backup = await import('../src/services/chat/backup.ts')
const { exportArchive } = await import('../src/services/chat/history/exportArchive.ts')
const { planHistoryMerge } = await import('../src/services/chat/history/merge.ts')
const { sessionPath } = await import('../src/services/chat/history/paths.ts')

const asFile = (rows) => new File([zipSync(rows)], 'repacked.zip')
const unpack = async (blob) => unzipSync(new Uint8Array(await blob.arrayBuffer()))
const decode = (row) => new TextDecoder().decode(row)
const encode = (text) => new TextEncoder().encode(text)
const document = (id, name) => ({
  id,
  name,
  size: 1,
  isImage: false,
  serverId: null,
  mimeType: 'text/plain',
})

/** 验证含共享前缀或控制字符/孤立代理项的附件经过重打包逆序 ZIP 后仍保持字节与元数据一一对应，并校验清单完整性检查。 */
test('colliding and unusual original names keep distinct bytes and metadata through a repacked ZIP', async () => {
  await store.initChat()
  await backup.clearHistory()
  const session = conversation('shared-prefix', 1)
  const files = [
    document('a', 'b_c.txt'),
    document('a_b', 'c.txt'),
    document('q', 'hello\0\ud800.txt'),
  ]
  session.messages[0].files = files
  const originals = new Map(files.map((item, index) => [item.id, new Blob([String(index)])]))
  const rows = await unpack(await exportArchive([session], originals, true))
  const metadata = JSON.parse(decode(rows[sessionPath(session.id)])).messages[0].fragments[0].files
  assert.deepEqual(
    metadata.map((row) => row.file_name),
    files.map((row) => row.name)
  )
  assert.equal(new Set(metadata.map((row) => row.export_path)).size, 3)
  for (const [index, item] of metadata.entries()) {
    assert.doesNotMatch(item.export_path, /[\p{Cc}\ud800-\udfff]/u)
    assert.equal(decode(rows[item.export_path]), String(index))
  }

  const repacked = {
    '.DS_Store': encode('meta'),
    '__MACOSX/chat_sessions/._shared-prefix.json': encode('finder'),
    ...Object.fromEntries(Object.entries(rows).reverse()),
    'user.json': encode('{}'),
  }
  assert.equal(await backup.importHistory(asFile(repacked)), 1)
  assert.equal(await backup.importHistory(asFile(repacked)), 0)
  const restored = await db.loadSession(session.id)
  for (const [index, item] of restored.messages[0].files.entries()) {
    assert.equal(await (await db.loadFile(item.id)).text(), String(index))
  }
  const { 'manifest.json': manifest, ...withoutManifest } = repacked
  assert.ok(manifest)
  await assert.rejects(backup.importHistory(asFile(withoutManifest)), { key: 'backupUnrecognized' })
  await assert.rejects(backup.importHistory(asFile({ ...repacked, 'extra.json': encode('{}') })), {
    key: 'backupIncomplete',
  })
  assert.equal((await db.loadSessionSummaries()).length, 1)
})

/** 验证 Web Locks 并发控制下在途导出保护未缓存附件原件不被并发删除破坏，且锁释放后的下一轮导出反映删除结果。 */
test('an export protects uncached originals, and a later export observes completed deletion', async () => {
  await backup.clearHistory()
  const session = conversation('uncached', 2, { file: document('uncached-file', 'notes.txt') })
  const original = new Map([['uncached-file', new Blob(['!'])]])
  const rows = await unpack(await exportArchive([session], original, true))
  await backup.importHistory(asFile(rows))
  store.useChatStore.setState({ sessionCache: {} })
  const started = Promise.withResolvers()
  const release = Promise.withResolvers()
  Object.defineProperty(navigator, 'locks', {
    configurable: true,
    value: {
      request: async (_, run) => {
        started.resolve()
        await release.promise
        return run()
      },
    },
  })
  try {
    const first = backup.exportHistory()
    await started.promise
    const deletion = store.removeSession(session.id)
    const second = backup.exportHistory()
    const single = backup.exportSession(session.id)
    const rejected = assert.rejects(single, /disappeared/)
    release.resolve()
    const archive = await unpack((await first).blob)
    assert.equal(decode(archive[Object.keys(archive).find((name) => name.endsWith('.txt'))]), '!')
    assert.equal(await deletion, true)
    assert.equal((await unpack((await second).blob))[sessionPath(session.id)], undefined)
    await rejected
  } finally {
    release.resolve()
    delete navigator.locks
  }
})

/** 验证全量备份绕过过期的内存 `sessionCache`，始终以 IndexedDB 已提交的跨标签页增删改结果为准。 */
test('full backups observe committed edits, deletes and additions from another tab despite cached rows', async () => {
  await backup.clearHistory()
  const first = conversation('cached-a', 1)
  const removed = conversation('cached-b', 1)
  await store.importSingleSession(first)
  await store.importSingleSession(removed)
  await db.saveSession({ ...conversation(first.id, 2), title: 'new title' })
  await db.deleteSession(removed.id)
  await db.saveSession(conversation('added', 1))
  const archive = await unpack((await backup.exportHistory()).blob)
  assert.equal(archive[sessionPath(removed.id)], undefined)
  assert.ok(archive[sessionPath('added')])
  assert.equal(JSON.parse(decode(archive[sessionPath(first.id)])).messages.length, 4)
  assert.equal(JSON.parse(decode(archive[sessionPath(first.id)])).title, 'new title')
  await assert.rejects(backup.exportSession(removed.id), /disappeared/)
})

/** 验证增量扩展合并（`planHistoryMerge`）保留用户手改摘要与本地免重复授权状态，并无副作用地合入新片段与文件排除属性。 */
test('an extension preserves local consent, edited memory and file exclusions while appending new spans', () => {
  const file = document('notes', 'notes.txt')
  const existing = conversation('merge', 2, { file })
  existing.autoCompact = true
  existing.compactions = [{ ...memory(1, 2, 'user edit'), editedByUser: true }]
  const incoming = conversation('merge', 4, { file })
  incoming.messages[0].files[0].excludeFromMemory = true
  incoming.compactions = [memory(1, 2, 'old copy'), memory(3, 4, 'new')]
  incoming.autoCompact = true
  incoming.autoCompactNeedsConsent = true
  const plan = planHistoryMerge(existing, incoming)
  assert.equal(plan.kind, 'extend')
  assert.deepEqual(
    plan.session.compactions.map((item) => item.summary),
    ['user edit', 'new']
  )
  assert.equal(plan.session.autoCompactNeedsConsent, undefined)
  assert.equal(plan.session.messages[0].files[0].excludeFromMemory, true)
  assert.equal(existing.messages[0].files[0].excludeFromMemory, undefined)
})
