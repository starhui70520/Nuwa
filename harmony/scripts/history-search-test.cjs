'use strict'

/**
 * 模块职责：基于 Node 内置 `node:sqlite`（`DatabaseSync` 内存库）的历史会话全文检索离线回归测试套件，全面校验 FTS4 contentless 虚表索引、API 12/26 双游标分页、增量修订一致性、后台短会话批量回填与首屏渐进预览。
 * 调用链与依赖：需在支持 `node:sqlite` 的 Node 24+ 与 Harmony SDK ArkTS 编译器环境下执行；直接驱动生产模块 `NativeSearchIndex`、`NativeSearchText`、`NativeHistorySearch`、`NativeSidebarDirectory` 与 `NativeSidebarHistory`。
 * 核心约束：
 * 1. 验证索引与快照摘要失配、SQL 异常或 RDB 不可用时，检索引擎必须无损回退至快照扫描而不漏报任何有效匹配。
 * 2. 大规模已验证目录仅允许保留单一 `verifiedGeneration` 世代号，禁止常驻拷贝全量摘要映射；含 `partial = 1` 截断会话的目录绝不能被认定为完整覆盖。
 */
const assert = require('node:assert/strict')
const { test } = require('node:test')
const { DatabaseSync } = require('node:sqlite')
const { readFileSync } = require('node:fs')
const { join } = require('node:path')
const ts = require(process.env.ARK_TYPESCRIPT || join(process.env.DEVECO_SDK_HOME,
  'default/openharmony/ets/build-tools/ets-loader/node_modules/typescript'))
const native = join(__dirname, '../entry/src/main/ets/native')
const factories = new Map()
const never = () => false

/** 创建绑定内存 SQLite FTS4 实例、可注入读写故障及模拟 API 版本（12 或 26）的检索测试环境。 */
function environment(t, api = 26, yieldRead) {
  const sqlite = new DatabaseSync(':memory:')
  t.after(() => sqlite.close())
  const faults = { match: false, insert: false, open: false }
  const sqlReads = []
  const rdb = {
    beginTransaction() { sqlite.exec('BEGIN') },
    commit() { sqlite.exec('COMMIT') },
    rollBack() { sqlite.exec('ROLLBACK') },
    async executeSql(sql, args = []) {
      if (faults.insert && sql.startsWith('INSERT INTO search_fts')) throw new Error('write interrupted')
      sqlite.prepare(sql).run(...args)
    },
    queryByStep(sql, args) { return this.querySql(sql, args) },
    async querySql(sql, args) {
      sqlReads.push(sql)
      if (faults.match && sql.includes(' MATCH ')) throw new Error('failed read')
      const rows = sqlite.prepare(sql).all(...args).map(row => Object.values(row))
      let index = -1
      return {
        goToNextRow: () => ++index < rows.length,
        getString: n => rows[index][n],
        getLong: n => rows[index][n],
        close() {},
      }
    },
  }
  const modules = {
    '@kit.BasicServicesKit': { deviceInfo: { sdkApiVersion: api } },
    '@kit.AbilityKit': {}, '@kit.ArkTS': {}, '@kit.ArkData': { relationalStore: {
      SecurityLevel: { S1: 1 },
      getRdbStore: async () => {
        if (faults.open) throw new Error('unsupported')
        return rdb
      },
    } },
    './NativeChatStorage': {},
    './NativeDevicePerf': { isHarmonyLowPerfDevice: () => true, yieldNativeTurn: () => Promise.resolve(), onHarmonyLowMemory: () => () => {} },
  }
  function load(id) {
    if (modules[id]) return modules[id]
    assert.match(id, /^\.\/Native\w+$/)
    if (!factories.has(id)) {
      const result = ts.transpileModule(readFileSync(join(native, id + '.ets'), 'utf8'), {
        reportDiagnostics: true,
        fileName: id + '.ts',
        compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
      })
      assert.deepEqual(result.diagnostics ?? [], [])
      factories.set(id, new Function('exports', 'require', result.outputText))
    }
    modules[id] = {}
    factories.get(id)(modules[id], load)
    return modules[id]
  }
  const { searchHistory, hydrateSearchPage } = load('./NativeHistorySearch')
  const { NativeSearchIndexStore } = load('./NativeSearchIndex')
  const { groupConversations, unloadedConversation } = load('./NativeConversation')
  const index = new NativeSearchIndexStore(yieldRead)
  const snapshots = new Map()
  const revisions = new Map()
  const reads = []
  let generation = 1
  const storage = {
    searchCatalog() {
      const token = generation
      return {
        generation, size: revisions.size, current: () => token === generation,
        digest: id => revisions.get(id) ?? '',
      }
    },
    snapshotDigest: (_, id) => revisions.get(id),
    committedDigest: session => revisions.get(session.id),
    async loadSearchPreview(ctx, id) { return this.loadConversation(ctx, id) },
    async loadConversation(_, id) {
      reads.push(id)
      if (!snapshots.has(id)) throw new Error('unreadable')
      return snapshots.get(id)
    },
  }
  const put = async (session, reindex = true) => {
    generation++
    snapshots.set(session.id, session)
    const revision = String(Number(revisions.get(session.id) ?? 0) + 1)
    revisions.set(session.id, revision)
    if (reindex) await index.indexSessionIncremental({}, session, revision)
  }
  const groups = () => groupConversations([...snapshots.values()].map(unloadedConversation))
  const query = (q, cap = 60, stop = never, items = groups(), progress, firstPage, incomplete, preview) =>
    searchHistory({}, storage, index, items, q, cap, stop, progress, firstPage, incomplete, preview)
  const hydrate = (q, hits, ids, stop = never, incomplete) => hydrateSearchPage({}, storage, q, hits, ids, stop, incomplete)
  const backfill = (hooks = {}) => load('./NativeHistorySearch').backfillSearchIndex({}, storage, index,
    [...snapshots.values()].map(unloadedConversation),
    { cancelled: never, paused: never, delayMs: () => 0, ...hooks })
  return { sqlite, put, index, groups, snapshots, revisions, reads, faults, query, hydrate, load, backfill, sqlReads, storage }
}

/** 构造指定轮次正文的线性对话会话夹具。 */
function chat(index, bodies, title = '笔记 ' + index) {
  const id = 's' + index
  const messages = bodies.map((content, i) => ({
    id: id + 'm' + i,
    parentId: i ? id + 'm' + (i - 1) : null,
    selectedChildId: i < bodies.length - 1 ? id + 'm' + (i + 1) : undefined,
    createdAt: i, content, reasoning: '', role: i % 2 ? 'assistant' : 'user',
  }))
  return { id, title, createdAt: index, updatedAt: index, rootMessageId: messages[0]?.id ?? null, messages }
}

test('actual contentless FTS4, repeated bigrams, mid-word, literal punctuation and emoji', async t => {
  const { put, sqlite, query, reads } = environment(t)
  await put(chat(0, ['谁', '大观园林黛玉葬花，写作alpha39Beta ＡＢＣ 🧭 ---"降雨"?']))
  await put(chat(1, Array.from({ length: 800 }, () => '林黛与黛玉')))
  assert.equal(sqlite.prepare('SELECT COUNT(*) AS n FROM search_docs').get().n, 802)
  for (const q of ['林黛玉', '39be', 'ＡＢc', 'abc', '🧭', '葬花 林黛', '---"降雨"?', '黛玉 葬花']) {
    reads.length = 0
    const hits = await query(q)
    assert.deepEqual([...hits.keys()], ['s0'], q)
    assert.equal(hits.get('s0').messageId, 's0m1')
    assert.deepEqual(reads, ['s0'], q)
  }
  assert.equal((await query('OR -"match"* NEAR')).size, 0)
  assert.equal((await query('黛黛')).size, 0)
})

test('more than 600 postings and 80 matching sessions, one lazy page at a time', async t => {
  const { put, query, reads, hydrate } = environment(t)
  for (let i = 0; i < 162; i++) await put(chat(i, Array(9).fill('写第 100 章节')))
  const hits = await query('写第')
  assert.equal(hits.size, 162)
  assert.equal(reads.length, 60)
  assert.equal(hits.get('s161').deferred, undefined)
  const ids = [...hits.keys()].slice(60, 120)
  assert.ok(ids.every(id => hits.get(id).deferred))
  await hydrate('写第', hits, ids)
  assert.equal(reads.length, 120)
  assert.ok(ids.every(id => !hits.get(id).deferred && hits.get(id).highlightEnd > 0))
  assert.equal(new Set(reads).size, 120)
})

test('revision mismatch with equal timestamps, failed transaction and stale tombstones', async t => {
  const { put, index, sqlite, query, reads, faults } = environment(t)
  await put(chat(1, ['原文']))
  faults.insert = true
  await put(chat(1, ['修改后']))
  assert.equal(sqlite.prepare('SELECT snapshot_digest FROM indexed_sessions').get().snapshot_digest, '1')
  assert.equal((await query('原文')).size, 0)
  assert.equal((await query('修改后')).size, 1)
  faults.insert = false
  await put(chat(1, ['修改后']))
  reads.length = 0
  assert.equal((await query('原文')).size, 0)
  assert.deepEqual(reads, [])
  await index.markSessionsDeleted({}, ['s1'])
  assert.equal(sqlite.prepare('SELECT COUNT(*) n FROM search_docs').get().n, 0)
  await put(chat(1, ['第三稿']))
  assert.equal((await query('修改后')).size, 0)
  assert.equal((await query('第三稿')).size, 1)
  await index.clearAll({})
  assert.equal(sqlite.prepare('SELECT COUNT(*) n FROM indexed_sessions').get().n, 0)
  assert.equal(sqlite.prepare('SELECT COUNT(*) n FROM search_docs').get().n, 0)
  await put(chat(2, ['清空后重建']))
  assert.equal((await query('清空后重建')).size, 1)
})

test('partial index, many clauses, missing index, SQL errors and per-session read failure', async t => {
  const { put, query, groups, snapshots, faults, load } = environment(t)
  const { MAX_INDEXED_UNITS } = load('./NativeSearchText')
  await put(chat(0, ['长'.repeat(MAX_INDEXED_UNITS + 1) + '尾部标记']))
  await put(chat(1, ['x1 x2 x3 x4 x5 x6 x7 x8 x9']))
  await put(chat(2, ['abc 🧭 尾部标记']), false)
  assert.equal((await query('尾部标记')).size, 2)
  assert.equal((await query('x1 x2 x3 x4 x5 x6 x7 x8 no')).size, 0)
  assert.equal((await query('x1 x2 x3 x4 x5 x6 x7 x8 x9')).size, 1)
  assert.equal((await query('长'.repeat(150) + 'xxx')).size, 0)
  faults.match = true
  const view = groups()
  snapshots.delete('s2')
  assert.deepEqual([...(await query('尾部标记', 60, never, view)).keys()], ['s0'])
  assert.equal((await query('x4 x1')).size, 1)
})

test('loaded edits and visible branch win, cancellation stops further queued reads', async t => {
  const { put, query, reads, groups, load } = environment(t)
  const { groupConversations } = load('./NativeConversation')
  const visible = chat(4, ['正文', '回答', '旧分支'])
  visible.messages[1].selectedChildId = undefined
  await put(visible)
  assert.equal((await query('旧分支')).size, 0)
  const live = groupConversations([chat(4, ['正在编辑'])])
  assert.equal((await query('正文', 60, never, live)).size, 0)
  assert.equal((await query('正在编辑', 60, never, live)).size, 1)
  for (let i = 7; i < 34; i++) await put(chat(i, ['内容']), false)
  reads.length = 0
  let notifications = 0
  await query('内容', 60, () => reads.length === 2, groups(), () => notifications++)
  assert.equal(reads.length, 2)
  assert.equal(notifications, 0)
})

test('an unavailable database still finds unloaded bodies and titles', async t => {
  const { put, query, faults } = environment(t)
  faults.open = true
  await put(chat(7, ['内容🧭叶落'], '特别 标题'))
  assert.equal((await query('叶落')).size, 1)
  assert.equal((await query('标题 特别')).get('s7').isTitleHit, true)
})

test('stable ties, pinned order, local calendar boundaries and case-insensitive title filtering', t => {
  const { load } = environment(t)
  const { groupConversations } = load('./NativeConversation')
  const { createSidebarRows, filterSidebarGroups, normalizeSidebarQuery } = load('./NativeSidebarHistory')
  const now = new Date(2026, 2, 10, 15)
  const stamp = days => new Date(2026, 2, 10 - days).getTime()
  const source = [29, 1, 30, 6, 2, 0, 7, -1, 1, 60, 500].map((day, i) => ({
    ...chat(i, [], 'Title 写作 ' + i), updatedAt: stamp(day),
  }))
  source[10].pinnedAt = 5
  source[9].title = ''
  for (const input of [
    source, [...source].reverse(), [...source].sort((a, b) => a.updatedAt - b.updatedAt),
    source.slice(0, 6).sort((a, b) => b.updatedAt - a.updatedAt),
    source.slice(0, 6).sort((a, b) => a.updatedAt - b.updatedAt),
  ]) {
    const original = input.slice()
    const expected = [...input].sort((a, b) => (b.pinnedAt ?? 0) - (a.pinnedAt ?? 0) || b.updatedAt - a.updatedAt)
    const groups = groupConversations(input, now.getTime())
    assert.deepEqual(groups.flatMap(g => g.sessions.map(s => s.id)), expected.map(s => s.id))
    assert.deepEqual(input, original)
    for (const group of groups) {
      for (const s of group.sessions) {
        const d = new Date(s.updatedAt)
        const calendar = date => Date.UTC(date.getFullYear(), date.getMonth(), date.getDate()) / 86400000
        const diff = calendar(now) - calendar(d)
        const key = s.pinnedAt ? 'pinned' : diff <= 0 ? 'today' : diff === 1 ? 'yesterday'
          : diff < 7 ? 'week' : diff < 30 ? 'month' : d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0')
        assert.equal(group.key, key, s.id)
      }
    }
    const rows = createSidebarRows(groups, 3)
    assert.deepEqual(rows.filter(r => r.session).map(r => r.session.id), expected.slice(0, 3).map(s => s.id))
    for (const query of ['TiTLe', '写作', '9', '新对话', 'not-found']) {
      const q = normalizeSidebarQuery(query)
      const ids = new Set(['s3'])
      const found = filterSidebarGroups(groups, q, '新对话', ids)
      const expectedMatches = expected.filter(s => ids.has(s.id) || (s.title || '新对话').toLowerCase().includes(q))
      assert.deepEqual(found.flatMap(g => g.sessions.map(s => s.id)), expectedMatches.map(s => s.id))
    }
  }
})

test('migrates legacy derived tables and refuses a future index without erasing it', async t => {
  const legacy = environment(t)
  legacy.sqlite.exec('CREATE TABLE indexed_sessions(session_id TEXT); CREATE TABLE search_docs(doc_id INTEGER);' +
    'CREATE VIRTUAL TABLE search_fts USING fts4(tokens, content="");')
  await legacy.put(chat(1, ['升级验证']))
  assert.equal(legacy.sqlite.prepare('SELECT format FROM search_meta').get().format, 2)
  const found = await legacy.query('升级')
  assert.equal(found.size, 1)
  const future = environment(t)
  future.sqlite.exec('CREATE TABLE search_meta(format INTEGER); INSERT INTO search_meta VALUES(999)')
  await future.put(chat(2, ['读取新版']))
  assert.equal((await future.query('新版')).size, 1)
  assert.equal(future.sqlite.prepare('SELECT format FROM search_meta').get().format, 999)
})

test('cooperative directory merges unsorted runs, keeps stable ties and respects cancellation', async t => {
  const { load } = environment(t)
  const { groupConversations } = load('./NativeConversation')
  const { groupLargeSidebar } = load('./NativeSidebarDirectory')
  const { filterSidebarGroups, filterLargeSidebar } = load('./NativeSidebarHistory')
  const now = new Date(2026, 2, 10, 15).getTime()
  const data = Array.from({ length: 16277 }, (_, i) => ({
    ...chat(i, [], i % 749 === 1 ? 'Title 稀有' : '普通标题'),
    updatedAt: now - ((i * 131) % 823) * 86400000,
    pinnedAt: i % 301 === 0 ? 5 : undefined,
  }))
  const ids = list => list.map(g => [g.key, ...g.sessions.map(s => s.id)])
  const hits = new Map([['s99', {}]])
  const forward = data.map((s, i) => ({ ...s, updatedAt: now - i * 60000, pinnedAt: undefined }))
  for (const source of [data, forward, [...forward].reverse()]) {
    const before = source.map(s => s.id)
    const expected = groupConversations(source, now)
    const actual = await groupLargeSidebar(source, never, now)
    assert.deepEqual(ids(actual), ids(expected))
    assert.deepEqual(source.map(s => s.id), before)
    for (const q of ['稀有', 'tit', '']) {
      const filtered = await filterLargeSidebar(actual, q, '', hits, never)
      assert.deepEqual(ids(filtered), ids(filterSidebarGroups(expected, q, '', hits)))
    }
    assert.equal(await groupLargeSidebar(source, () => true, now), undefined)
    assert.equal(await filterLargeSidebar(actual, 'tit', '', hits, () => true), undefined)
  }
})

test('project chat bodies remain searchable without entering the plain sidebar', async t => {
  const { load, put, query, snapshots, reads } = environment(t)
  const { groupConversations, unloadedConversation } = load('./NativeConversation')
  const { partitionSidebarSessions, sidebarSearchGroups } = load('./NativeSidebarDirectory')
  const { filterSidebarGroups } = load('./NativeSidebarHistory')
  for (let i = 0; i < 5; i++) await put(chat(i, [i === 0 ? '普通会话' : '项目正文']))
  const sessions = [...snapshots.values()].map(unloadedConversation)
  assert.equal(partitionSidebarSessions(sessions, []).plain, sessions)
  const directory = partitionSidebarSessions(sessions, [
    { sessionId: 's1', groupId: 'g1', mode: 'creation_session' },
    { sessionId: 's2', groupId: 'g2', mode: 'creation_session' },
    { sessionId: 's3', mode: 'character_chat' },
    { sessionId: 's4', groupId: 'g1', mode: 'creation_session' },
  ])
  assert.deepEqual(directory.projects.get('g1').map(s => s.id), ['s1', 's4'])
  assert.deepEqual(directory.plain.map(s => s.id), ['s0'])
  const groups = groupConversations(directory.plain)
  const hits = await query('项目正文', 1, never, sidebarSearchGroups(groups, directory.searchableProjects))
  assert.deepEqual([...hits.keys()], ['s1', 's2', 's4'])
  assert.deepEqual(filterSidebarGroups(groups, '项目正文', '', hits), [])
  assert.deepEqual(reads, ['s1'])
})

test('short-session backfill batches revisions with their postings and retries after rollback', async t => {
  const { sqlite, put, backfill, query, reads, faults, index } = environment(t)
  for (let i = 0; i < 45; i++) await put(chat(i, ['提问', '青石街道 Jump' + i + 'x']), false)
  faults.insert = true
  await backfill()
  assert.equal((await index.getIndexedRevisions({})).size, 0)
  assert.equal(sqlite.prepare('SELECT COUNT(*) n FROM search_docs').get().n, 0)
  assert.equal((await query('青石街道')).size, 45, 'failed index must leave the snapshot fallback usable')
  faults.insert = false
  const chunks = []
  await backfill({ progress: n => chunks.push(n) })
  assert.deepEqual(chunks, [20, 40, 45])
  assert.equal(sqlite.prepare('SELECT COUNT(*) n FROM search_docs').get().n, 90)
  assert.equal((await index.getIndexedRevisions({})).size, 45)
  reads.length = 0
  await backfill()
  assert.deepEqual(reads, [])
  assert.equal((await query('jump0x')).get('s0').messageId, 's0m1')
  assert.deepEqual(reads, ['s0'])
})

test('an interrupted backfill leaves only whole batches and resumes mixed histories', async t => {
  const { sqlite, put, backfill, query, reads, index, load } = environment(t)
  for (let i = 0; i < 50; i++) await put(chat(i, ['短消息', '第' + i + '篇']), false)
  const { MAX_INDEXED_UNITS } = load('./NativeSearchText')
  await put(chat(50, ['旧记录', '长'.repeat(MAX_INDEXED_UNITS) + '末端']), false)
  await put(chat(51, ['第一问', '答一', '第二问', '答二']), false)
  await backfill({ cancelled: () => reads.length === 29 })
  assert.equal((await index.getIndexedRevisions({})).size, 20)
  assert.equal(sqlite.prepare('SELECT COUNT(*) n FROM search_docs').get().n, 40)
  assert.equal((await query('第49篇')).get('s49').messageId, 's49m1')
  await put(chat(3, ['短消息', '重写正文']), false)
  reads.length = 0
  await backfill()
  assert.equal(reads.length, 33)
  assert.equal((await index.getIndexedRevisions({})).size, 52)
  assert.equal((await query('末端')).get('s50').messageId, 's50m1')
  assert.equal((await query('答二')).get('s51').roundNum, 2)
  assert.equal((await query('第3篇')).size, 0)
  assert.equal((await query('重写正文')).size, 1)
})

test('a prepared short batch never replaces a newer committed index record', async t => {
  const { put, index, query, load, sqlite } = environment(t)
  const { prepareNewShortSession } = load('./NativeSearchIndex')
  const old = prepareNewShortSession(chat(4, ['旧稿']), 'stale')
  await put(chat(4, ['新稿']))
  await index.indexNewShortSessions({}, [old, prepareNewShortSession(chat(5, ['新会话']), 'another')])
  assert.equal((await index.getIndexedRevisions({})).get('s4'), '1')
  assert.equal(sqlite.prepare('SELECT COUNT(*) n FROM search_docs').get().n, 2)
  assert.equal((await query('新稿')).size, 1)
  assert.equal((await query('旧稿')).size, 0)
  assert.equal(prepareNewShortSession(chat(1, ['长'.repeat(4000)]), 'x'), undefined)
  assert.equal(prepareNewShortSession(chat(1, ['问', '答', '续']), 'x'), undefined)
})


test('a queued backfill reuses verified coverage and retries when that coverage is invalidated', async t => {
  const { put, query, index, backfill, sqlReads, reads } = environment(t)
  for (let i = 0; i < 25; i++) await put(chat(i, ['提问', '青石街']))
  const scans = () => sqlReads.filter(s => s.includes('snapshot_digest,partial FROM indexed_sessions')).length
  const [hits] = await Promise.all([query('青石街', 0), backfill()])
  assert.equal(hits.size, 25)
  assert.equal(scans(), 1, 'no second full revision scan after a foreground search')
  assert.deepEqual(reads, [])
  await index.markSessionsDeleted({}, ['s7'])
  await backfill()
  assert.equal(scans(), 2, 'derived table mutation invalidates proof')
  assert.deepEqual(reads, ['s7'])
  assert.equal((await query('青石街')).size, 25)
  await put(chat(7, ['新正文']), false)
  await backfill()
  assert.equal((await query('青石街')).size, 24)
  assert.equal((await query('新正文')).size, 1)
})

for (const api of [12, 26]) {
  test('large verified inventory drops its temporary map and rejects partial or cancelled proof on API ' + api, async t => {
    const { sqlite, index, snapshots, revisions, storage, sqlReads, backfill, put, query, reads } = environment(t, api)
    await put(chat(0, ['唯一命中']))
    const insert = sqlite.prepare('INSERT INTO indexed_sessions(session_id,snapshot_digest,partial) VALUES (?, ?, ?)')
    for (let i = 1; i <= 9000; i++) {
      insert.run('s' + i, '1', 0)
      revisions.set('s' + i, '1')
      snapshots.set('s' + i, chat(i, ['另一条']))
    }
    const catalog = storage.searchCatalog()
    const scans = () => sqlReads.filter(s => s.includes('snapshot_digest,partial FROM indexed_sessions')).length
    let checks = 0
    await backfill({ cancelled: () => ++checks > 512 })
    assert.equal(index.hasVerifiedCatalog(catalog), false)
    assert.equal(scans(), 1)
    assert.deepEqual(reads, [])
    const afterStop = scans()
    const inventory = await index.readRevisions({}, true, never, catalog, true)
    assert.equal(scans() - afterStop, api === 26 ? 1 : 3)
    assert.equal(index.hasVerifiedCatalog(catalog), true)
    assert.equal(inventory.size, 0, 'no transient map retained')
    assert.equal(index.cachedCoverage, null)
    assert.equal((await query('唯一命中')).size, 1)
    assert.deepEqual(reads, ['s0'])
    assert.equal((await index.getIndexedRevisions({}, catalog)).size, 9001,
      'callers requesting the full map still receive it')
    await index.markSessionsDeleted({}, ['s8'])
    sqlite.exec("UPDATE indexed_sessions SET partial=1 WHERE session_id='s5'")
    sqlite.exec("UPDATE indexed_sessions SET snapshot_digest='stale' WHERE session_id='s6'")
    const partial = await index.getBackfillRevisions({}, catalog)
    assert.equal(index.hasVerifiedCatalog(catalog), false)
    assert.equal(partial.size, 9000)
    assert.equal(partial.get('s5'), '1')
    assert.equal(partial.get('s6'), 'stale')
    assert.equal(partial.has('s8'), false)
    reads.length = 0
    assert.equal((await query('唯一命中')).get('s0').messageId, 's0m0')
    assert.deepEqual(reads.sort(), ['s0', 's5', 's6', 's8'])
    await backfill()
    assert.equal(index.hasVerifiedCatalog(catalog), false, 'partial snapshots are never complete coverage')
    sqlite.exec("UPDATE indexed_sessions SET partial=0 WHERE session_id='s5'")
    const changed = { ...catalog, current: () => false }
    const unverified = await index.getBackfillRevisions({}, changed)
    assert.equal(unverified.size, 9001)
    assert.equal(index.hasVerifiedCatalog(catalog), false)
    assert.equal(await index.getBackfillRevisions({}, catalog), undefined)
    assert.equal(index.hasVerifiedCatalog(catalog), true)
  })
}

test('an empty verified FTS plan lets title preview finish before ranking or cancellation', async t => {
  const { put, query, groups, index } = environment(t)
  for (let i = 0; i < 36; i++) await put(chat(i, ['提问', '青石街'], i === 0 ? '稀有标题' : '常规标题'))
  for (const cancel of [false, true]) {
    const items = groups()
    let released = false
    let stopped = false
    let release
    const title = new Promise(resolve => { release = resolve })
    const phases = []
    const plan = index.plan.bind(index)
    index.plan = async (...args) => {
      const result = await plan(...args)
      assert.equal(result.verifiedCatalog, true)
      assert.equal(result.matches.size, 0)
      setImmediate(() => {
        released = true
        stopped = cancel
        phases.push('titles')
        release()
      })
      return result
    }
    const last = items[0].sessions.at(-1)
    const value = last.title
    Object.defineProperty(last, 'title', { get() {
      if (!released) phases.push('ranked before title')
      return value
    } })
    const hits = await query('稀有标题', 60, () => stopped, items, undefined, () => assert.fail(), undefined,
      { rows: 12, empty: () => title, through: async () => {} })
    await title
    assert.deepEqual(phases, ['titles'])
    assert.equal(hits.size, cancel ? 0 : 1)
    if (!cancel) assert.equal(hits.get('s0').isTitleHit, true)
    index.plan = plan
  }
})

test('a complete inventory reuses only a generation number, mismatches and query faults still scan', async t => {
  const { put, sqlite, sqlReads, reads, query, index, faults } = environment(t)
  await put(chat(0, ['旧答案']))
  const insert = sqlite.prepare('INSERT INTO indexed_sessions VALUES (?,?,?)')
  sqlite.exec('BEGIN')
  for (let i = 1; i < 8250; i++) {
    await put(chat(i, []), false)
    insert.run('s' + i, '1', 0)
  }
  sqlite.exec('COMMIT')
  const scans = () => sqlReads.filter(s => s.includes('snapshot_digest,partial FROM indexed_sessions')).length
  assert.equal((await query('旧答案')).size, 1)
  assert.equal((await query('无匹配')).size, 0)
  assert.equal(scans(), 1, 'a covered inventory can serve many queries')
  assert.deepEqual(reads, ['s0'])
  await put(chat(0, ['新答案']), false)
  assert.equal((await query('旧答案')).size, 0)
  assert.equal((await query('新答案')).size, 1)
  assert.equal(scans(), 3, 'an unindexed edit invalidates proof even without an index write')
  await put(chat(0, ['重建稿']))
  assert.equal((await query('重建稿')).size, 1)
  assert.equal((await query('重建稿')).size, 1)
  assert.equal(scans(), 4)
  faults.match = true
  reads.length = 0
  assert.equal((await query('重建稿')).size, 1)
  assert.equal(reads.length, 8250)
  faults.match = false
  await index.markSessionsDeleted({}, ['s0'])
  assert.equal((await query('重建稿')).size, 1)
  assert.equal(scans(), 5)
})

test('backfill cannot attest to a partial conversation even if every digest matches', async t => {
  const { put, query, reads, backfill, load } = environment(t)
  const { MAX_INDEXED_UNITS } = load('./NativeSearchText')
  await put(chat(4, ['长'.repeat(MAX_INDEXED_UNITS) + '末尾标志']))
  await put(chat(5, ['完整']))
  await backfill()
  assert.equal((await query('末尾标志')).get('s4').messageId, 's4m0')
  assert.deepEqual(reads, ['s4'])
})

for (const api of [12, 26]) {
  test('API ' + api + ' search cursors cross every page, preserving the latest role across repeated postings', async t => {
    let turns = 0
    const { load, put, query, index, sqlReads, reads } = environment(t, api, async () => { turns++ })
    const { prepareNewShortSession, MAX_NEW_SHORT_SESSIONS } = load('./NativeSearchIndex')
    const n = 4121
    const batch = []
    for (let i = 0; i < n; i++) {
      const row = chat(i, ['青石街道', '宽词 青石街道'])
      await put(row, false)
      batch.push(prepareNewShortSession(row, '1'))
      if (batch.length === MAX_NEW_SHORT_SESSIONS || i === n - 1) {
        await index.indexNewShortSessions({}, batch.splice(0))
      }
    }
    const long = chat(n, Array(4102).fill('青石街道'))
    await put(long)
    let now = Date.now()
    t.mock.method(Date, 'now', () => (now += 13))
    assert.equal((await index.getIndexedRevisions({})).size, n + 1)
    const afterCoverage = turns
    assert.ok(afterCoverage >= Math.floor(n / 128), 'revision scan must yield inside a page')
    const hits = await query('青石街道', 0)
    assert.ok(turns - afterCoverage > Math.floor(n / 128), 'postings must also yield inside a page')
    assert.equal(hits.size, n + 1)
    assert.equal(reads.length, 0)
    for (const i of [0, 2047, 2048, 4095, 4096, n - 1]) {
      assert.equal(hits.get('s' + i).messageId, 's' + i + 'm1')
    }
    assert.equal(hits.get('s' + n).messageId, 's' + n + 'm4101')
    assert.equal(hits.get('s' + n).roundNum, 2051)
    const postings = sqlReads.filter(sql => sql.includes(' MATCH '))
    assert.equal(postings.length, api >= 26 ? 1 : 4)
    assert.ok(postings.every(sql => !sql.includes('GROUP BY') && !sql.includes('OFFSET')))
    if (api < 26) assert.ok(postings.every(sql => sql.includes('f.rowid<?') && sql.includes('LIMIT 4096')))
  })
}

test('first-page previews are ordered, bounded, cancellable, and superseded by changed snapshots', async t => {
  const { query, put, groups, reads, index, snapshots } = environment(t)
  for (let i = 0; i < 180; i++) await put(chat(i, ['问', '青石街道 Jump' + i]))
  const published = []
  const first = (page, hits) => {
    published.push(page.flatMap(g => g.sessions.map(s => s.id)))
    assert.deepEqual([...hits.keys()], published.at(-1))
    assert.ok([...hits.values()].every(hit => hit.snippet && !hit.deferred))
  }
  const hits = await query('青石街道', 60, never, groups(), undefined, first)
  assert.equal(hits.size, 180)
  assert.equal(reads.length, 60)
  assert.deepEqual(published, [Array.from({length: 60}, (_, i) => 's' + (179 - i))])
  assert.ok(!hits.get('s179').deferred)
  assert.ok(hits.get('s0').deferred)
  reads.length = 0
  const rare = await query('Jump0', 60, never, groups(), undefined, first)
  assert.equal(rare.size, 1)
  assert.equal(reads.length, 61)
  assert.equal(published.length, 1)
  reads.length = 0
  const cancelled = await query('青石街道', 60, () => reads.length >= 4, groups(), undefined, first)
  assert.equal(cancelled.size, 0)
  assert.equal(reads.length, 4)
  assert.equal(published.length, 1)
  const original = index.plan.bind(index)
  index.plan = async (...args) => {
    await put(chat(179, ['问', '新正文']), false)
    return original(...args)
  }
  const changed = await query('青石街道', 60, never, groups(), undefined, first)
  assert.equal(changed.size, 179)
  assert.ok(!changed.has('s179') && snapshots.has('s179'))
})

test('large search makes the first screen clickable before the complete index scan', async t => {
  const { query, put, groups, reads, index, storage } = environment(t)
  for (let i = 0; i < 100; i++) await put(chat(i, ['问题', '正文匹配' + i]))
  const original = index.plan.bind(index)
  const phases = []
  const early = (page, hits) => {
    phases.push('page')
    assert.equal(reads.length, 12)
    assert.equal(page[0].sessions.length, 12)
    assert.equal(hits.get('s99').messageId, 's99m1')
    assert.equal(hits.get('s88').messageId, 's88m1')
  }
  const preview = { rows: 12, empty: async () => { phases.push('titles') }, through: async () => {} }
  index.plan = async (...args) => {
    phases.push('fts')
    return original(...args)
  }
  const hits = await query('正文', 60, never, groups(), undefined, early, undefined, preview)
  assert.deepEqual(phases, ['page', 'fts'])
  assert.equal(hits.size, 100)
  assert.equal(reads.length, 60, 'previews are reused for the final result')
  assert.ok([...hits.values()].slice(0, 60).every(hit => hit.snippet && !hit.deferred))
  phases.length = 0
  reads.length = 0
  await query('笔记 17', 60, never, groups(), undefined, () => assert.fail(), undefined, preview)
  assert.deepEqual(phases, ['titles', 'fts'])
  assert.equal(reads.length, 12)
  storage.loadSearchPreview = async () => undefined
  const unindexed = chat(101, ['问题', '正文匹配'])
  await put(unindexed, false)
  phases.length = 0
  const partial = await query('正文', 60, never, groups(), undefined, () => assert.fail(), undefined,
    { ...preview, through: async (_hits, next) => phases.push(next) })
  assert.deepEqual(phases, ['titles', 'fts', 's101'])
  assert.equal(partial.size, 101)
})

test('early results never skip over an unverified earlier snapshot, including across groups', async t => {
  const { query, put, groups, storage } = environment(t)
  for (let i = 0; i < 6; i++) await put(chat(i, ['问', '正文已匹配']))
  const all = groups()[0].sessions
  const split = [
    { key: 'first', label: 'First', sessions: all.slice(0, 4) },
    { key: 'next', label: 'Next', sessions: all.slice(4) },
  ]
  const original = storage.loadSearchPreview.bind(storage)
  for (const stopped of ['s3', 's5']) {
    for (const unavailable of ['long', 'missing', 'wrong']) {
      const emitted = []
      storage.loadSearchPreview = async (ctx, id) => {
        if (id !== stopped) return original(ctx, id)
        if (unavailable === 'missing') throw new Error('preview read failed')
        if (unavailable === 'wrong') return chat(77, ['正文已匹配'])
        return undefined
      }
      const hits = await query('已匹配', 60, never, split, undefined, page => {
        emitted.push(...page.flatMap(g => g.sessions.map(s => s.id)))
      })
      assert.deepEqual(emitted, stopped === 's3' ? ['s5', 's4'] : [], stopped + ': ' + unavailable)
      assert.deepEqual([...hits.keys()], ['s5', 's4', 's3', 's2', 's1', 's0'])
      assert.ok([...hits.values()].every(hit => hit.snippet && !hit.deferred))
    }
  }
})

test('storage read failures report incomplete search without suppressing valid matches', async t => {
  const { query, put, groups, snapshots, hydrate } = environment(t)
  for (let i = 0; i < 4; i++) await put(chat(i, ['正文命中']))
  const source = groups()
  const deferred = await query('正文命中', 0, never, source)
  assert.equal(deferred.size, 4)
  let partial = 0
  const note = () => { partial++ }
  snapshots.delete('s1')
  const matches = await query('正文命中', 60, never, source, undefined, undefined, note)
  assert.equal(partial, 1)
  assert.equal(matches.size, 3)
  assert.ok(!matches.has('s1'))
  await hydrate('正文命中', deferred, ['s1'], never, note)
  assert.equal(partial, 2)
  assert.ok(!deferred.has('s1'))
  await query('正文命中', 60, () => true, source, undefined, undefined, note)
  assert.equal(partial, 2)
  const known = groups()
  known[0].sessions[0].unreadable = true
  await query('缺失', 60, never, known, undefined, undefined, note)
  assert.equal(partial, 3)
})
