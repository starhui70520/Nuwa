'use strict'

// Offline SQLite regression tests. Run with Node 24 and the ArkTS SDK. The emulator exercises
// the same production index against the platform RDB, including persistence and process restart.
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

function environment(t) {
  const sqlite = new DatabaseSync(':memory:')
  t.after(() => sqlite.close())
  const faults = { match: false, insert: false, open: false }
  const rdb = {
    beginTransaction() { sqlite.exec('BEGIN') },
    commit() { sqlite.exec('COMMIT') },
    rollBack() { sqlite.exec('ROLLBACK') },
    async executeSql(sql, args = []) {
      if (faults.insert && sql.startsWith('INSERT INTO search_fts')) throw new Error('write interrupted')
      sqlite.prepare(sql).run(...args)
    },
    async querySql(sql, args) {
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
    '@kit.AbilityKit': {}, '@kit.ArkTS': {}, '@kit.ArkData': { relationalStore: {
      SecurityLevel: { S1: 1 },
      getRdbStore: async () => {
        if (faults.open) throw new Error('unsupported')
        return rdb
      },
    } },
    './NativeChatStorage': {},
    './NativeDevicePerf': { isHarmonyLowPerfDevice: () => true, yieldNativeTurn: () => Promise.resolve() },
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
  const index = new NativeSearchIndexStore()
  const snapshots = new Map()
  const revisions = new Map()
  const reads = []
  const storage = {
    snapshotDigest: (_, id) => revisions.get(id),
    async loadConversation(_, id) {
      reads.push(id)
      if (!snapshots.has(id)) throw new Error('unreadable')
      return snapshots.get(id)
    },
  }
  const put = async (session, reindex = true) => {
    snapshots.set(session.id, session)
    const revision = String(Number(revisions.get(session.id) ?? 0) + 1)
    revisions.set(session.id, revision)
    if (reindex) await index.indexSessionIncremental({}, session, revision)
  }
  const groups = () => groupConversations([...snapshots.values()].map(unloadedConversation))
  const query = (q, cap = 60, stop = never, items = groups(), progress) =>
    searchHistory({}, storage, index, items, q, cap, stop, progress)
  const hydrate = (q, hits, ids, stop = never) => hydrateSearchPage({}, storage, q, hits, ids, stop)
  return { sqlite, put, index, groups, snapshots, revisions, reads, faults, query, hydrate, load }
}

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
