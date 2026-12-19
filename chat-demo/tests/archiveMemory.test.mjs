/**
 * 模块职责：全量设备备份与单会话公开导出在文档原件、上下文压缩记忆（Compaction Memory）隐私边界及异常锚点防御上的回归测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs` 与 `fflate`，覆盖 `db.ts`、`store.ts`、`backup.ts`、`exportArchive.ts`、
 * `toArchive.ts`、`schema.ts`、`toLocal.ts`、`reply.ts` 与 `compaction.ts`。
 * 核心约束：
 * 1. 仅全量设备备份（`exportHistory`）打包非图片文档原件与 `nuwa_compactions` / `nuwa_auto_compact` 记忆元数据；单会话公开导出（`exportSession`）必须剥离上述隐私数据；
 * 2. 恢复含 `autoCompact: true` 的备份后必须置位 `autoCompactNeedsConsent = true`，防止未经当前设备授权自动外发摘要请求；
 * 3. `excludeFromMemory: true` 的私密附件不进入常规历史回放或压缩携带文件，而跨会话篡改 `export_path` 的恶意归档必须原子回滚并拒绝（`backupInvalidFiles`）；
 * 4. 锚点缺失、跨分支兄弟节点、空摘要或超范围的畸形 `nuwa_compactions` 必须被丢弃，绝不能遮蔽原始对话消息。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { unzipSync, zipSync } from 'fflate'
import { conversation, memory } from './fixtures.mjs'

const db = await import('../src/services/chat/db.ts')
const store = await import('../src/services/chat/store.ts')
const backup = await import('../src/services/chat/backup.ts')
const { exportArchive } = await import('../src/services/chat/history/exportArchive.ts')
const { toSessionFile } = await import('../src/services/chat/history/toArchive.ts')
const { readSessionFile } = await import('../src/services/chat/history/schema.ts')
const { toLocalSession } = await import('../src/services/chat/history/toLocal.ts')
const { getContextRounds } = await import('../src/services/chat/reply.ts')
const { projectContextItems } = await import('../src/services/chat/compaction.ts')
const { sessionPath, imagePath } = await import('../src/services/chat/history/paths.ts')

const original = new Blob(['local synthetic document'])
const doc = {
  id: 'private-doc',
  name: 'note.txt',
  isImage: false,
  serverId: null,
  size: original.size,
  mimeType: 'text/plain',
  excludeFromMemory: true,
}
const makeSession = () => ({
  ...conversation('memory-export', 5, { file: doc }),
  autoCompact: true,
  compactionsUpdatedAt: 77,
  compactions: [
    { ...memory(1, 2), keywords: ['Project Pine'] },
    { ...memory(3, 4), disabled: true },
  ],
})
const file = (blob) => new File([blob], 'export.zip')
const unpack = async (blob) => unzipSync(new Uint8Array(await blob.arrayBuffer()))
const parse = (row) => JSON.parse(new TextDecoder().decode(row))

/** 验证全量备份保留私密文档原件、排除标记与压缩记忆锚点重编号，而单会话公开归档严格剔除原件与记忆字段。 */
test('only the full device backup includes document originals and memory, preserving exclusion and message numbers', async () => {
  const session = makeSession()
  await db.saveSession(session, [{ id: doc.id, blob: original }])
  await store.initChat()
  const path = imagePath(session.id, doc.id, doc.name)
  const record = sessionPath(session.id)
  const full = await backup.exportHistory()
  const all = await unpack(full.blob)
  const body = parse(all[record])
  assert.equal(new TextDecoder().decode(all[path]), await original.text())
  assert.equal(body.nuwa_auto_compact, true)
  assert.deepEqual(
    body.nuwa_compactions.map((span) => [span.startMessageId, span.endMessageId]),
    [
      ['1', '4'],
      ['5', '8'],
    ]
  )
  const publicArchive = await unpack((await backup.exportSession(session.id)).blob)
  assert.equal(publicArchive[path], undefined)
  assert.equal(parse(publicArchive[record]).nuwa_compactions, undefined)
  assert.equal(parse(publicArchive[record]).nuwa_auto_compact, undefined)
  assert.equal(parse(publicArchive[record]).messages[0].fragments[0].files[0].export_path, null)
  await backup.clearHistory()
  assert.equal(await backup.importHistory(file(full.blob)), 1)
  assert.equal(await backup.importHistory(file(full.blob)), 0)
  const restored = await db.loadSession(session.id)
  assert.equal(restored.compactionsUpdatedAt, 77)
  assert.equal(restored.autoCompact, true)
  assert.equal(restored.autoCompactNeedsConsent, true)
  assert.equal(restored.compactions[1].disabled, true)
  assert.deepEqual(restored.compactions[0].keywords, ['Project Pine'])
  const attachment = restored.messages[0].files[0]
  assert.equal(attachment.isImage, false)
  assert.equal(attachment.serverId, null)
  assert.equal(attachment.excludeFromMemory, true)
  assert.equal(await (await db.loadFile(attachment.id)).text(), await original.text())
  assert.deepEqual(getContextRounds(restored.messages)[0][0].files, [])
  assert.deepEqual(getContextRounds(restored.messages, true)[0][0].files, [attachment])
  assert.equal(
    projectContextItems(restored.messages, restored.compactions)[0].carriedFiles,
    undefined
  )
  assert.equal(backup.buildFilteredSession(restored, new Set([0])).messages[0].files.length, 1)
  assert.equal(await store.removeSession(session.id), true)
  assert.equal(await db.hasFile(attachment.id), false)
})

/** 验证文件尺寸自愈、原件缺失降级、旧版纯元数据兼容以及跨会话非法 `export_path` 引用的拒绝与事务回滚。 */
test('legacy metadata-only, missing originals and wrong file references have distinct outcomes', async () => {
  const session = makeSession()
  const data = await unpack(await exportArchive([session], new Map([[doc.id, original]]), true))
  const record = sessionPath(session.id)
  const path = imagePath(session.id, doc.id, doc.name)
  const json = parse(data[record])
  const ref = json.messages[0].fragments[0].files[0]
  const zip = () =>
    file(zipSync({ ...data, [record]: new TextEncoder().encode(JSON.stringify(json)) }))
  ref.file_size = 0
  assert.equal(await backup.importHistory(zip()), 1)
  assert.equal((await db.loadSession(session.id)).messages[0].files[0].size, original.size)
  await backup.clearHistory()
  delete data[path]
  assert.equal(await backup.importHistory(zip()), 1)
  assert.equal(await db.hasFile(doc.id), false)
  await backup.clearHistory()
  delete json.nuwa_compactions
  delete json.nuwa_auto_compact
  delete json.nuwa_compactions_updated_at
  ref.export_path = null
  assert.equal(await backup.importHistory(zip()), 1)
  const legacy = await db.loadSession(session.id)
  assert.equal(legacy.autoCompact, undefined)
  assert.equal(legacy.compactions, undefined)
  assert.equal(await db.hasFile(doc.id), false)
  ref.export_path = imagePath('different-session', doc.id, doc.name)
  await assert.rejects(backup.importHistory(zip()), { key: 'backupInvalidFiles' })
  assert.deepEqual(await db.loadSession(session.id), legacy)
  await backup.clearHistory()
})

/** 验证各类非法压缩锚点（越界 ID、兄弟分支节点、空摘要、错位角色或虚报轮数）在反序列化时被安全剥离且保留全部原始消息。 */
test('malformed, sibling and missing anchors cannot replace chat content with a memory', () => {
  const raw = toSessionFile(makeSession(), () => null, true)
  const memory = raw.nuwa_compactions[0]
  raw.messages.push({ ...raw.messages[1], id: 11, parent_id: 1 })
  const invalid = [
    { ...memory, endMessageId: '99' },
    { ...memory, startMessageId: '3', endMessageId: '11' },
    { ...memory, summary: '' },
    { ...memory, startMessageId: '2' },
    { ...memory, startMessageId: 'not-an-id' },
    { ...memory, coveredRounds: 80 },
  ]
  for (const span of invalid) {
    const restored = toLocalSession(readSessionFile({ ...raw, nuwa_compactions: [span] })).session
    assert.equal(restored.compactions, undefined)
    assert.equal(restored.messages.length, 11)
  }
})
