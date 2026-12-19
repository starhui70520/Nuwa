/**
 * 模块职责：公开分享树清洗构建、冷启动失败门控与排队恢复、单会话导入冲突回滚、清空与分支并发竞态、全量替换回滚及跨页批量更新事务一致性测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`、`idb` 与 `fflate`，测试 `branches.ts`、`shareSession.ts`、`operations.ts`、`db.ts`、`store.ts` 与 `backup.ts`。
 * 核心约束：
 * 1. 公开分享导入（`buildSessionFromShare`）支持 0 基 ID、乱序父子链并自动跳过中间 `SYSTEM`/`TOOL` 节点重连对话树，不向 UI 暴露工具内部事件；
 * 2. 冷启动 `initChat` 失败期间必须阻塞单条导入与全量导出，重试恢复后排队任务须完整观测到所有本地与并发标签页会话；
 * 3. `clearHistory` 与排队的 `branchSession` 无论先后顺序均不得在清空后残留孤儿分支，全量替换或跨页 `disableAllAutoCompact` 尾部写入失败必须完整回滚数据、内存缓存与全局偏好。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { openDB } from 'idb'
import { unzipSync } from 'fflate'
import { attachment, conversation } from './fixtures.mjs'

const { getVisibleMessages } = await import('../src/services/chat/branches.ts')
const { buildSessionFromShare } = await import('../src/services/chat/history/shareSession.ts')
const { historyOperations } = await import('../src/services/chat/history/operations.ts')
const { INDEX_PATH } = await import('../src/services/chat/history/paths.ts')
const db = await import('../src/services/chat/db.ts')
const store = await import('../src/services/chat/store.ts')
const backup = await import('../src/services/chat/backup.ts')

const state = store.useChatStore.getState
const ids = (rows) => rows.map((row) => row.id).sort()
const tick = () => new Promise((resolve) => setImmediate(resolve))
const summaryIds = async () => ids(await db.loadSessionSummaries())
const archiveIds = async ({ blob }) => {
  const body = unzipSync(new Uint8Array(await blob.arrayBuffer()))[INDEX_PATH]
  return ids(JSON.parse(new TextDecoder().decode(body)))
}
/** 在指定 `IDBObjectStore` 原型方法上注入故障钩子，并在测试结束或手动调用时还原。 */
function inject(t, method, callback) {
  const original = IDBObjectStore.prototype[method]
  IDBObjectStore.prototype[method] = function (...args) {
    callback(this, args)
    return original.apply(this, args)
  }
  const restore = () => {
    IDBObjectStore.prototype[method] = original
  }
  t.after(restore)
  return restore
}

/** 验证分享快照解析器支持 0 起始消息号、乱序父子引用，并透明折叠跨过 `SYSTEM` 与 `TOOL` 中间节点。 */
test('a share imports zero-based, interleaved and reordered parent chains without exposing tool events', () => {
  const user = (id, parent_id) => ({
    id,
    parent_id,
    role: 'USER',
    fragments: [{ type: 'REQUEST', content: String(id) }],
  })
  const answer = (id, parent_id) => ({
    id,
    parent_id,
    role: 'assistant',
    fragments: [{ type: 'RESPONSE', content: String(id) }],
  })
  const share = buildSessionFromShare(null, [
    user(0, null),
    answer(1, 0),
    { id: 2, parent_id: 1, role: 'SYSTEM' },
    { id: 3, parent_id: 2, role: 'TOOL' },
    user(4, 3),
    answer(5, 4),
    answer(7, 6),
    user(6, 5),
  ])
  assert.deepEqual(
    getVisibleMessages(share).map((m) => m.content ?? m.blocks[0].text),
    ['0', '1', '4', '5', '6', '7']
  )
  assert.equal(share.messages.length, 6)
})

/** 验证启动读库失败时安全拦截导入与导出，且修复后并发排队的初始化、导入与导出任务按序观测完整数据集。 */
test('failed startup gates single import and full export, then queued retry sees every local row', async (t) => {
  await db.saveSession(conversation('old', 1))
  const restore = inject(t, 'getAll', (table) => {
    if (table.name === 'sessionSummaries') throw new Error('simulated unavailable directory')
  })
  await store.initChat()
  await assert.rejects(store.importSingleSession(conversation('share', 1)), /directory/)
  await assert.rejects(backup.exportHistory(), /directory/)
  assert.equal(state().ready, false)
  assert.equal(await db.loadSession('share'), undefined)
  restore()
  const startup = store.initChat()
  const importing = store.importSingleSession(conversation('share', 2))
  const exporting = backup.exportHistory()
  await Promise.all([startup, importing])
  assert.deepEqual(ids(state().sessions), ['old', 'share'])
  assert.deepEqual(await archiveIds(await exporting), ['old', 'share'])
  await db.saveSession(conversation('other-tab', 1))
  assert.deepEqual(await archiveIds(await backup.exportHistory()), ['old', 'other-tab', 'share'])
  await backup.clearHistory()
})

/** 验证单会话导入遇到主键冲突或摘要表配额溢出时整单回滚，绝不留下半写入会话或修改当前选中态。 */
test('single import rejects a key collision or late summary failure without publishing half a session', async (t) => {
  await store.importSingleSession(conversation('saved', 2))
  await assert.rejects(store.importSingleSession(conversation('saved', 5)), {
    name: 'ConstraintError',
  })
  const restore = inject(t, 'add', (table) => {
    if (table.name === 'sessionSummaries')
      throw new DOMException('simulated quota', 'QuotaExceededError')
  })
  await assert.rejects(store.importSingleSession(conversation('lost', 1)), {
    name: 'QuotaExceededError',
  })
  restore()
  assert.equal((await db.loadSession('saved')).messages.length, 4)
  assert.equal(await db.loadSession('lost'), undefined)
  assert.deepEqual(await summaryIds(), ['saved'])
  assert.deepEqual(ids(state().sessions), ['saved'])
  assert.equal(state().activeId, 'saved')
  await backup.clearHistory()
})

/** 验证排队中的创建分支与清空历史在任意交错顺序下最终均保证会话库与侧边栏彻底清空。 */
test('a queued branch and replacement cannot publish a stale branch after clear, in either order', async () => {
  for (const clearFirst of [false, true]) {
    await store.importSingleSession(conversation('source', 2))
    const gate = Promise.withResolvers()
    const wait = historyOperations.run(() => gate.promise)
    const clear = clearFirst ? backup.clearHistory() : undefined
    const created = store.branchSession('source')
    const cleared = clear ?? backup.clearHistory()
    gate.resolve()
    await Promise.all([wait, cleared, created])
    assert.equal(Boolean(await created), !clearFirst)
    assert.deepEqual(state().sessions, [])
    assert.deepEqual(await summaryIds(), [])
    assert.equal(state().activeId, null)
  }
})

/** 验证已被其他连接从 IndexedDB 删除但仍残留在内存缓存中的源会话无法被克隆复活。 */
test('a stale cached branch source removed by another connection cannot be reinserted', async () => {
  await store.importSingleSession(conversation('removed', 1))
  await db.deleteSession('removed')
  assert.equal(await store.branchSession('removed'), null)
  assert.deepEqual(await summaryIds(), [])
  await backup.clearHistory()
})

/** 验证 `replaceHistory` 写文件失败时原数据无损保留，且冷启动仅在获取 `nuwa-history-staging` 跨标签页锁后才清理未提交暂存表。 */
test('failed replacement restores originals and old UI, and cold recovery clears unfinished staging only under the lock', async (t) => {
  const file = attachment('old-original')
  const session = conversation('original', 1, { file })
  await db.saveSession(session, [{ id: file.id, blob: new Blob(['old']) }])
  store.useChatStore.setState({ sessions: await db.loadSessionSummaries(), ready: true })
  const restore = inject(t, 'put', (table) => {
    if (table.name === 'files') throw new DOMException('simulated quota', 'QuotaExceededError')
  })
  await assert.rejects(
    store.replaceHistory(async () => {
      await db.addStagingSession(conversation('new', 1, { file }))
      await db.saveStagingFiles([{ id: file.id, blob: new Blob(['new']) }])
    }),
    { name: 'QuotaExceededError' }
  )
  restore()
  assert.deepEqual(ids(state().sessions), ['original'])
  assert.equal(state().importingHistory, false)
  const read = await openDB('chat-demo')
  assert.equal((await read.get('sessions', 'original')).messages.length, 2)
  assert.equal(await (await read.get('files', file.id)).blob.text(), 'old')
  assert.equal(await read.count('sessionsStaging'), 0)
  await db.addStagingSession(conversation('uncommitted', 1))
  await db.saveStagingFiles([{ id: 'scratch', blob: new Blob(['scratch']) }])
  const lock = Promise.withResolvers()
  Object.defineProperty(navigator, 'locks', {
    configurable: true,
    value: {
      request: async (name, run) => {
        assert.equal(name, 'nuwa-history-staging')
        await lock.promise
        return run()
      },
    },
  })
  t.after(() => {
    delete navigator.locks
    read.close()
  })
  store.useChatStore.setState({ ready: false, sessions: [] })
  await store.initChat()
  assert.deepEqual(ids(state().sessions), ['original'])
  await tick()
  assert.equal(await read.count('sessionsStaging'), 1)
  lock.resolve()
  await historyOperations.run(async () => {})
  assert.equal(await read.count('sessionsStaging'), 0)
  assert.equal(await read.count('filesStaging'), 0)
  assert.equal(await read.count('sessions'), 1)
  await backup.clearHistory()
})

/** 验证跨多页的批量关闭自动压缩在最后一行触发配额异常时，前面已更新分页、活跃缓存与全局开关全部原子回滚。 */
test('a late bulk failure rolls back earlier pages, the active cache and the global preference', async (t) => {
  const { useSettings } = await import('../src/services/settings.ts')
  const rows = Array.from({ length: 35 }, (_, i) => ({
    ...conversation('bulk-' + String(i).padStart(2, '0'), 1),
    autoCompact: true,
  }))
  for (const row of rows) await db.saveSession(row)
  store.useChatStore.setState({
    ready: true,
    sessions: await db.loadSessionSummaries(),
    sessionCache: { [rows[0].id]: rows[0] },
    activeId: rows[0].id,
  })
  useSettings.setState({ autoCompactEnabled: true })
  const restore = inject(t, 'put', (table, [row]) => {
    if (table.name === 'sessionSummaries' && row.id === rows.at(-1).id) {
      throw new DOMException('simulated late failure', 'QuotaExceededError')
    }
  })
  await assert.rejects(store.disableAllAutoCompact(), { name: 'QuotaExceededError' })
  restore()
  for (const row of [rows[0], rows.at(-1)]) {
    assert.equal((await db.loadSession(row.id)).autoCompact, true)
  }
  assert.equal(state().sessionCache[rows[0].id].autoCompact, true)
  assert.equal(useSettings.getState().autoCompactEnabled, true)
  assert.equal(await store.disableAllAutoCompact(), rows.length)
  assert.equal((await db.loadSession(rows[0].id)).autoCompact, false)
  assert.equal(state().sessionCache[rows[0].id].autoCompact, false)
  assert.equal(useSettings.getState().autoCompactEnabled, false)
  await backup.clearHistory()
})
