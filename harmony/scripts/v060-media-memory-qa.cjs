'use strict'

/**
 * v0.6.0, no-device QA. Run from the repository root with the Harmony SDK configured:
 *   node --test harmony/scripts/v060-media-memory-qa.cjs
 * To write a sanitized report beside this script, set NUWA_HMEM_REPORT=1.
 * The only model output is a fixed SSE stub. Assertions inspect the actual request bytes,
 * uploaded file ledger and committed state, never the model's ability to answer.
 */
const { test, after } = require('node:test')
const assert = require('node:assert/strict')
const { join } = require('node:path')
const { writeFileSync } = require('node:fs')
const { pageMethods, conversation } = require('./native-test-runtime.cjs')
const { turn, studioSnapshot, config } = require('./native-test-turn.cjs')
const { event, finished } = require('./native-test-stream.cjs')
const { createEnv, addFixture, capture, digest } = require('./v060-media-fixtures.cjs')

const routes = [
  ['flat', 'openai', 'deepseek-flat'], ['nested', 'openai', 'openai-nested'],
  ['proxy', 'anthropic'], ['files', 'anthropic'], ['gemini', 'gemini'], ['inline', 'openai', 'unsupported'],
].map(([id, protocol, cap]) => ({
  id, cap, config: { ...config, protocol,
    baseUrl: id === 'files' ? 'https://api.deepseek.com' : 'https://' + id + '.invalid/v1' },
  types: id === 'gemini' ? ['jpg','txt','pdf'] : id === 'inline' ? ['jpg','txt'] : ['jpg','txt','docx','pdf'],
}))
const summary = 'SYNTH_COMPACTED_0821'
const greeting = 'SYNTH_ROLE_GREETING_731'
const persona = 'SYNTH_ROLE_PERSONA_919'
const first = 'SYNTH_ORIGINAL_TURN_ONE'
const second = 'SYNTH_ORIGINAL_TURN_TWO'
const ack = 'SYNTH_ACK'
const responses = {
  openai: finished(ack),
  gemini: event({ candidates: [{ content: { parts: [{ text: ack }] }, finishReason: 'STOP' }] }),
  anthropic: [
    { type: 'message_start', message: {} },
    { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } },
    { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: ack } },
    { type: 'content_block_stop', index: 0 },
    { type: 'message_delta', delta: { stop_reason: 'end_turn' } }, { type: 'message_stop' },
  ].map(event).join(''),
}
const count = (str, needle) => str.split(needle).length - 1
const labels = list => list.map(item => item.label)
const results = []
let registered = 0
function check(name, fn) {
  registered++
  test(name, async () => {
    const record = { name, status: 'running', requests: [], compactions: [], restarts: 0, uploads: 0 }
    results.push(record)
    try {
      await fn(record)
      assert.ok(record.requests.length > 0, 'case must inspect a request or an explicit pre-send rejection')
      record.status = 'pass'
    } catch (error) {
      record.status = 'fail'
      record.error = error.code ?? error.name
      throw error
    }
  })
}

function build(record, route, prior) {
  const env = createEnv(prior?.env)
  const { api, ctx, attachments } = env
  env.hydrate = api.hydrateImportedAttachment
  if (route.cap) api.setNativeOpenAIFileCapability(route.config.baseUrl, route.cap)
  const { page, notices } = turn(env, [], {
    settings: { authMode: 'api-key', attachmentBinding: 'binding', locale: 'zh-CN', ttsMuted: true, autoCompactEnabled: false },
    attachments, host: () => ctx, imageMemory: new api.NativeImageMemory(), storage: new api.NativeChatStorage(),
    requestConfig: () => ({ ...route.config }), compactionRequestConfig: () => ({ ...config, baseUrl: 'https://summary.invalid/v1' }),
    session(id = this.history.activeId) { return this.history.sessions.find(row => row.id === id) },
    reply(id) { return this.replies.find(r => r.sessionId === id) },
    history: { sessions: [], activeId: null }, replies: [], studioSnapshot: api.createEmptyStudioSnapshot(),
  })
  const methods = ['planReplyImages','preparePhotoHits','checkPhotoSources','imageOwner','imageCharacter',
    'imageSource','bindingForSession','activeBinding','characterById','runAutoCompactionBeforeSend']
  const added = pageMethods(api, methods)
  for (const method of methods) page[method] = added[method]
  return { record, route, env, api, ctx, page, notices, studio: new api.NativeCharacterStudioStorage() }
}

function select(state, row) {
  state.page.history = state.api.selectConversation(state.api.upsertConversation(state.page.history, row), row.id)
  assert.equal(state.page.session()?.id, row.id)
}

function start(state, role = false) {
  const { api, page } = state
  let row = conversation(api, 0)
  row.autoCompact = false
  if (role) {
    const snap = studioSnapshot(api, row)
    if (!page.studioSnapshot.characters.length) {
      page.studioSnapshot = snap
      page.studioSnapshot.characters[0].persona = persona
    } else page.studioSnapshot.bindings.push(snap.bindings[0])
    const opening = api.createConversationMessage('assistant', greeting, '', row.createdAt, 'done')
    row = api.appendBranch(row, null, [opening])
  }
  select(state, row)
  assert.equal(Boolean(page.activeBinding()), role)
  return row.id
}

function extend(state, count) {
  const { page, api } = state
  const row = page.session()
  const extra = conversation(api, count, '合成填充轮，仅用于达到手动压缩阈值。'.repeat(30))
  select(state, api.appendBranch(row, api.visibleMessages(row).at(-1)?.id ?? null, extra.messages))
}

async function restart(state) {
  const { api, ctx, page, studio, record } = state
  const before = page.session()
  await page.storage.saveConversations(ctx, page.history)
  await studio.load(ctx)
  await studio.save(ctx, page.studioSnapshot)
  const boot = build(record, state.route, state)
  boot.page.studioSnapshot = await boot.studio.load(ctx)
  boot.page.history = await boot.page.storage.loadConversations(ctx)
  assert.equal(boot.page.history.activeId, before.id)
  const lazy = await boot.page.storage.loadSelectedConversation(ctx, before.id)
  const snapshot = row => ({
    id: row.id, path: api.visibleMessages(row).map(m => m.id), files: row.messages.flatMap(m =>
      (m.files ?? []).map(f => [f.id, f.name, f.size, f.serverId ?? null, Boolean(f.excludeFromMemory)])),
    spans: (row.compactions ?? []).map(s => [s.startMessageId, s.endMessageId, s.summary, s.docTypes]),
  })
  for (const row of [lazy, boot.page.session()]) assert.deepEqual(snapshot(row), snapshot(before))
  assert.equal(boot.page.imageCharacter(before.id), page.imageCharacter(before.id))
  for (const item of boot.env.files.values()) {
    if (state.env.fileIo.data.has(item.path)) assert.equal(digest(boot.env.fileIo.data.get(item.path)), item.sha)
  }
  record.restarts++
  return boot
}

function decode(state, body) {
  const { env, route } = state
  const raw = JSON.stringify(body)
  assert.doesNotMatch(raw, /fileOrigins|serverBinding|archiveId|\/sandbox\/|mock-key|simulated/)
  const rows = body.messages ?? body.contents
  assert.ok(Array.isArray(rows) && rows.length)
  const refs = []
  const textRows = rows.map((row, index) => {
    const parts = row.parts ?? (typeof row.content === 'string' ? [{ text: row.content }] : row.content)
    assert.ok(Array.isArray(parts))
    let text = ''
    for (const part of parts) {
      if (typeof part.text === 'string') {
        text += part.text
        continue
      }
      const id = part.file?.file_id ?? part.file_id ?? part.source?.file_id
      const inline = part.inlineData ?? part.source
      let sha
      if (id) {
        assert.equal(id, route.id === 'nested' ? part.file?.file_id : route.id === 'flat' ? part.file_id : part.source?.file_id)
        sha = env.uploads.get(id)
      } else {
        const url = /^data:([^;]+);base64,(.+)$/.exec(part.image_url?.url ?? '')
        const data = url?.[2] ?? inline?.data
        assert.ok(data, 'each non-text part needs a known reference or binary payload')
        const bytes = Buffer.from(data, 'base64')
        assert.equal(data, bytes.toString('base64'))
        sha = digest(bytes)
        assert.equal(url?.[1] ?? inline?.mimeType ?? inline?.media_type,
          env.conversions.has(sha) ? 'image/jpeg' : env.files.get(sha)?.file.mimeType)
      }
      const item = env.files.get(sha) ?? env.conversions.get(sha)
      assert.ok(item, 'unknown synthetic attachment in sent JSON')
      assert.equal(row.role, 'user')
      if (route.config.protocol === 'anthropic') assert.equal(part.type, item.file.isImage ? 'image' : 'document')
      refs.push({ label: item.label, index, via: id ? 'file_id' : 'base64' })
    }
    for (const item of env.files.values()) {
      if (item.file.isImage) continue
      const occurrences = count(text, item.mark)
      if (!occurrences) continue
      assert.equal(count(text, item.text), occurrences, item.label + ' partial content')
      const anchor = text.includes('全局规则与设定原文锚定')
      if (!anchor) assert.ok(text.includes('<attached_file name="' + item.file.name + '">\n' + item.text + '\n</attached_file>'))
      for (let n = 0; n < occurrences; n++) refs.push({ label: item.label, index, via: anchor ? 'anchor' : 'text' })
    }
    return text
  })
  return { raw, textRows, refs, last: textRows.length - 1 }
}

async function send(state, stage, prompt, files = [], opts = {}) {
  const { env, api, route, page, ctx, record } = state
  const row = page.session()
  const q = api.createConversationMessage('user', prompt, '')
  q.files = files.map(f => f.file)
  const a = api.createConversationMessage('assistant', '', '', Date.now(), 'pending')
  const parent = opts.parent === undefined ? api.visibleMessages(row).at(-1)?.id ?? null : opts.parent
  select(state, api.appendBranch(row, parent, [q, a]))
  const reply = { message: a, sessionId: row.id, stopped: false, client: new api.NativeChatClient(),
    attachmentBinding: 'binding', uploadingIds: [], newPrompt: true }
  page.replies = [reply]
  const stream = responses[route.config.protocol]
  const sent = opts.auto ? capture(env, finished(opts.auto.output), stream) : capture(env, stream)
  const priorRepacked = env.repacked.length
  await page.receive(ctx, { ...route.config }, page.session(), reply)
  if (env.mockFailures.length) throw env.mockFailures[0]
  if (opts.auto) {
    assert.equal(sent.length, 2, 'one automatic compaction followed by exactly one chat request')
    const { items, marker, range, previous, types } = opts.auto
    const input = sent.shift().body.messages.find(m => m.role === 'user').content
    assert.equal(typeof input, 'string')
    const span = page.session().compactions.at(-1)
    assert.equal(span.source, 'auto')
    assert.equal(span.summary, marker)
    assert.deepEqual(span.docTypes, types)
    assert.equal(span.coveredRounds, range[1] - range[0] + 1)
    assert.ok(input.includes('第 ' + range[0] + '–' + range[1] + ' 轮'))
    if (previous) assert.equal(count(input, previous), 1)
    const docs = items.filter(i => ['txt','docx'].includes(i.ext))
    for (const d of docs) assert.equal(count(input, d.text), 1)
    assert.equal(count(input, '本次整理未读取图片'), 1)
    assert.equal(count(input, '本次整理未读取正文'), 1)
    record.compactions.push({ mode: 'auto', rounds: range, extracted: labels(docs),
      metadataOnly: labels(items.filter(i => ['jpg','pdf'].includes(i.ext))), excluded: [] })
  }
  const entry = { stage, calls: sent.length, repacked: env.repacked.slice(priorRepacked) }
  record.requests.push(entry)
  record.uploads = env.uploads.size - (record.preseededFileIds ?? 0)
  if (opts.reject) {
    assert.equal(sent.length, 0)
    assert.equal(reply.message.failure?.kind, 'upload')
    assert.match(reply.message.failure.detail, opts.reject)
    entry.rejected = 'upload'
    entry.reason = opts.reject.source
    return
  }
  assert.equal(reply.message.failure, undefined, reply.message.failure?.detail)
  assert.equal(sent.length, 1)
  assert.equal(sent[0].destroyed, true)
  assert.equal(reply.message.content, ack)
  assert.equal(api.visibleMessages(page.session()).at(-1).status, 'done')
  const view = decode(state, sent[0].body)
  entry.payload = view.refs.map(r => r.label + '/' + r.via)
  assert.ok(view.textRows.at(-1).includes(prompt))
  const role = Boolean(page.activeBinding())
  assert.equal(count(view.raw, persona), role ? 1 : 0)
  assert.equal(count(view.raw, greeting), role ? 1 : 0)
  assert.deepEqual(view.refs.filter(r => r.index === view.last).map(r => r.label).sort(), labels(files).sort())
  assert.ok(![...env.fileIo.data.keys()].some(path => path.endsWith('.upload')))
  return { ...view, reply, entry, question: q }
}

function expect(view, fixtures) {
  assert.deepEqual(view.refs.map(r => r.label).sort(), labels(fixtures).sort(), view.entry.stage + ' sent wrong attachment(s)')
}

function recall(view, images, external = false) {
  assert.deepEqual(view.refs.filter(r => /-(?:JPG|PNG)$/.test(r.label)).map(r => r.label), labels(images))
  assert.deepEqual(view.entry.repacked, labels(images))
  assert.equal(view.reply.imagePlan.hits.length, images.length)
  assert.equal(view.reply.imagePlan.missing, false)
  assert.equal(count(view.raw, external ? '用户授权的参考图片' : '【历史图片 ·'), images.length)
  images.forEach((item, i) => {
    const ref = view.refs.find(r => r.label === item.label)
    assert.equal(ref.via, 'base64')
    assert.equal(ref.index, view.last - 2 * (images.length - i))
    if (external) assert.match(view.textRows[ref.index], /用户授权的参考图片/)
    else {
      const hit = view.reply.imagePlan.hits[i]
      assert.equal(hit.file.id, item.file.id)
      assert.ok(view.textRows[ref.index].includes('原对话第' + hit.round + '轮 · 第' + hit.ordinal + '张'))
    }
  })
}

async function compact(state, fixtures, classes = {}, turnOnly = []) {
  const { api, page, ctx, env, record } = state
  const row = page.session()
  const opening = page.activeBinding() ? api.visibleMessages(row)[0] : undefined
  const targets = api.selectBatchNativeCompactionTargets(row, opening)
  assert.equal(targets.length, 1)
  const [target] = targets
  assert.ok(target.rounds.length >= 6)
  const ids = target.rounds.flatMap(round => (round.question.files ?? []).map(file => file.id))
  assert.deepEqual(ids.sort(), fixtures.map(item => item.file.id).sort())
  const masked = target.rounds.flatMap(r => r.question.files ?? []).filter(f=>f.excludeFromMemory).map(f=>f.id)
  assert.deepEqual(masked.sort(), fixtures.filter(i => i.file.excludeFromMemory || turnOnly.includes(i)).map(i=>i.file.id).sort())
  const types = {}
  for (const item of fixtures) {
    if (!item.file.excludeFromMemory && ['txt','docx'].includes(item.ext)) {
      types[item.file.id] = classes[item.label] ?? (item.ext === 'docx' ? 'rule_or_persona' : 'reference')
    }
  }
  const synthetic = (Object.keys(types).length ? JSON.stringify({ doc_types: types }) + '\n' : '') + summary
  const requests = capture(env, finished(synthetic))
  await page.executeCompaction(ctx, row, targets, false, undefined, 'binding')
  assert.equal(requests.length, 1)
  const input = requests[0].body.messages.find(m => m.role === 'user').content
  assert.equal(typeof input, 'string')
  assert.ok(input.length > 100)
  const span = page.session().compactions?.at(-1)
  assert.ok(span, 'a real compaction span must commit')
  assert.equal(span.summary, summary)
  assert.equal(span.source, 'manual')
  assert.deepEqual(span.docTypes ?? {}, types)
  assert.equal(span.coveredRounds, target.rounds.length)
  const info = { mode: 'manual', rounds: [target.startRoundNumber, target.endRoundNumber], extracted: [], metadataOnly: [], excluded: [] }
  for (const item of fixtures) {
    if (item.file.excludeFromMemory || turnOnly.includes(item)) {
      const permittedNamesake = fixtures.some(i=>i!==item && i.file.name===item.file.name && !turnOnly.includes(i) && !i.file.excludeFromMemory)
      assert.ok((permittedNamesake || !input.includes(item.file.name)) && !input.includes(item.mark) && !input.includes(item.file.id))
      info.excluded.push(item.label)
    } else if (item.ext === 'pdf' || item.ext === 'jpg') {
      assert.ok(input.includes('《' + item.file.name + '》（本次整理未读取' + (item.ext === 'pdf' ? '正文' : '图片')))
      assert.ok(!input.includes(item.mark))
      info.metadataOnly.push(item.label)
    } else {
      assert.equal(count(input, item.text), 1, item.label + ' not read exactly once by compaction')
      assert.ok(input.includes('"' + item.file.id + '": 《' + item.file.name + '》'))
      info.extracted.push(item.label)
    }
  }
  for (const ext of ['jpg','pdf']) {
    const items = fixtures.filter(i => i.ext === ext && !i.file.excludeFromMemory && !turnOnly.includes(i))
    assert.equal(count(input, ext === 'jpg' ? '本次整理未读取图片' : '本次整理未读取正文'), items.length)
  }
  record.compactions.push(info)
  return span
}

function compacted(view) {
  assert.equal(count(view.raw, summary), 1)
  assert.ok(view.raw.includes('<context_memory'))
  assert.ok(!view.raw.includes(first) && !view.raw.includes(second), 'raw old prompts must really be compacted')
}

for (const route of routes) {
  for (const role of [false, true]) check(route.id + ' / ' + (role ? 'character' : 'ordinary') + ' / same-name media', async record => {
    let s = build(record, route)
    start(s, role)
    const group = key => route.types.map(ext => addFixture(s.env, key, ext))
    const a = group('A'), b = group('B')
    const all = [...a,...b]
    const docs = all.filter(item => !item.file.isImage)
    for (let i = 0; i < a.length; i++) {
      assert.equal(a[i].file.name, b[i].file.name)
      assert.notEqual(a[i].sha, b[i].sha)
    }
    const initial = await send(s, 'first', first, a)
    expect(initial, a)
    const latest = await send(s, 'new upload', second, b)
    // Original v0.6.0 also sent earlier namesakes here. A fresh upload now stands on its own.
    expect(latest, b)
    const before = await send(s, 'before compaction', '再看看第一张图')
    expect(before, [...docs,a[0]])
    recall(before, [a[0]])
    assert.equal(before.reply.imagePlan.hits[0].round, 1)
    extend(s, 17)
    await compact(s, all)
    const both = await send(s, 'after compaction', '对比第一张和第二张图')
    compacted(both)
    expect(both, all)
    recall(both, [a[0],b[0]])
    assert.deepEqual(both.reply.imagePlan.hits.map(h => [h.round,h.ordinal]), [[1,1],[2,2]])
    const via = route.id === 'gemini' || route.id === 'proxy' || route.id === 'inline'
    for (const d of docs) {
      const item = both.refs.find(ref => ref.label === d.label)
      assert.equal(item.via, d.ext === 'docx' ? 'anchor' : via ? d.ext === 'pdf' ? 'base64' : 'text' : 'file_id')
    }
    s = await restart(s)
    const restored = await send(s, 'restored second', '再看看第二张图')
    compacted(restored)
    expect(restored, [...docs,b[0]])
    recall(restored, [b[0]])
    assert.equal(restored.reply.imagePlan.hits[0].round, 2)
    const plain = await send(s, 'unrelated prompt', '继续讨论今天的计划')
    compacted(plain)
    expect(plain, docs)
    recall(plain, [])
    assert.equal(s.env.uploads.size, route.id === 'proxy' ? 2 : via ? 0 : all.length)
  })
}

for (const role of [false,true]) check((role ? 'character' : 'ordinary') + ' / sibling branch and new session', async record => {
  let s = build(record, routes[2])
  const sourceId = start(s, role)
  const root = s.api.visibleMessages(s.page.session()).at(-1)?.id ?? null
  const a = s.route.types.map(ext => addFixture(s.env, 'A', ext))
  const b = s.route.types.map(ext => addFixture(s.env, 'B', ext))
  const branchA = await send(s, 'source branch', first, a)
  expect(branchA, a)
  extend(s, 19)
  await compact(s, a)
  const branchB = await send(s, 'sibling', second, b, { parent: root })
  expect(branchB, b)
  assert.ok(!branchB.raw.includes(summary) && !branchB.raw.includes(first))
  s = await restart(s)
  const bRead = await send(s, 'restored sibling', '再看第一张图')
  expect(bRead, b)
  recall(bRead, [b[0]])
  assert.ok(!bRead.raw.includes(first) && !bRead.raw.includes(summary))
  select(s, s.api.selectMessageVersion(s.page.session(), branchA.question.id))
  const aRead = await send(s, 'switch back to compacted source', '再看第一张图')
  expect(aRead, a)
  compacted(aRead)
  recall(aRead, [a[0]])
  const dest = start(s, role)
  assert.notEqual(dest, sourceId)
  s = await restart(s)
  const fresh = await send(s, 'new session after restart', '再看第一张图')
  expect(fresh, [])
  recall(fresh, [])
  assert.doesNotMatch(fresh.raw, /SYNTH_ORIGINAL|SYNTH_COMPACTED|sample\.(?:jpg|pdf|txt|docx)/)
  assert.equal(s.page.history.sessions.length, 2)
})

async function ownRows(s, id = s.page.history.activeId) {
  const src = await s.page.imageSource(id)
  return s.page.imageMemory.rows(s.ctx, src, s.api.visibleMessages(src.session), s.page.imageOwner(), '',
    key => s.page.imageSource(key), false)
}
async function setVisibility(s, row, visibility, alias = '') {
  await s.page.imageMemory.update(s.ctx, row, s.page.imageOwner(), alias, visibility,
    id => s.page.imageSource(id), () => true)
}

check('character / only explicit sharing can cross chats, role and revocation survive restart', async record => {
  let s = build(record, routes[2])
  const src = start(s, true)
  const original = s.route.types.map(ext => addFixture(s.env, 'A', ext, { name: 'source-only.' + ext }))
  const initial = await send(s, 'private source', first, original)
  expect(initial, original)
  const [photo] = await ownRows(s)
  assert.equal(photo.file.id, original[0].file.id)
  await setVisibility(s, photo, 'session', '云塔')
  const dst = start(s, true)
  const ask = '还记得云塔的照片吗'
  const denied = await send(s, 'session-only', ask)
  expect(denied, [])
  recall(denied, [])
  await setVisibility(s, (await ownRows(s, src))[0], 'character', '云塔')
  s = await restart(s)
  assert.equal(s.page.activeBinding().characterId, s.page.imageCharacter(src))
  const shared = await send(s, 'grant to same role', ask)
  expect(shared, [original[0]])
  recall(shared, [original[0]], true)
  assert.doesNotMatch(shared.raw, /source-only|SYNTH_ORIGINAL|SYNTH_A_|mock-file-/)
  assert.ok(!shared.raw.includes(src) && !shared.raw.includes(photo.messageId))
  assert.ok(shared.textRows.some(t => t.includes('用户授权的参考图片「云塔」')))
  assert.ok(!s.page.session().messages.some(m => m.files?.length), 'shared photo must be ephemeral')
  const other = start(s, true)
  const snap = s.page.studioSnapshot
  snap.characters.push({ ...snap.characters[0], id: 'other', name: '同伴', memories: [] })
  snap.bindings.find(b => b.sessionId === other).characterId = 'other'
  assert.notEqual(s.page.imageCharacter(other), s.page.imageCharacter(src))
  const wrong = await send(s, 'different role', ask)
  expect(wrong, [])
  recall(wrong, [])
  await setVisibility(s, (await ownRows(s, src))[0], 'off')
  select(s, s.page.session(dst))
  s = await restart(s)
  const revoked = await send(s, 'revoked', ask)
  expect(revoked, [])
  recall(revoked, [])
  assert.equal((await ownRows(s, src))[0].visibility, 'off')
})

check('private attachments / current only, excluded from transcript, subsequent sends and persisted recall', async record => {
  let s = build(record, routes[1])
  start(s)
  const a = s.route.types.map(ext => addFixture(s.env, 'A', ext, { name: 'excluded.' + ext, excludeFromMemory: true }))
  const b = s.route.types.map(ext => addFixture(s.env, 'B', ext))
  expect(await send(s, 'private current', first, a), a)
  expect(await send(s, 'permitted current', second, b), b)
  extend(s, 18)
  await compact(s, [...a,...b])
  s = await restart(s)
  const removed = await send(s, 'excluded first', '再看第一张图')
  compacted(removed)
  expect(removed, b.slice(1))
  recall(removed, [])
  assert.ok(!removed.raw.includes('excluded.'))
  const next = await send(s, 'permitted second', '再看第二张图')
  expect(next, b)
  recall(next, [b[0]])
  assert.equal(next.reply.imagePlan.hits[0].ordinal, 2)
  const no = await send(s, 'decline history', '不要再看之前的图片')
  expect(no, b.slice(1))
  recall(no, [])
})

check('same name / ambiguous photo and missing original must never select the other photograph', async record => {
  let s = build(record, routes[0])
  start(s)
  const a = addFixture(s.env,'A','jpg'), b = addFixture(s.env,'B','jpg')
  expect(await send(s, 'first', first, [a]), [a])
  expect(await send(s, 'second', second, [b]), [b])
  extend(s, 18)
  await compact(s, [a,b])
  s = await restart(s)
  const amb = await send(s, 'ambiguous filename', '请再看 sample.jpg 这张图片')
  expect(amb, [])
  recall(amb, [])
  assert.equal(amb.reply.imagePlan.ambiguous, true)
  assert.match(s.notices.at(-1), /有多张图片符合/)
  assert.equal(s.env.fileIo.data.delete(a.path), true)
  const missing = await send(s, 'missing original', '再看第一张图')
  expect(missing, [])
  assert.equal(missing.reply.imagePlan.hits[0].file.id, a.file.id)
  assert.equal(missing.reply.imagePlan.missing, true)
  assert.doesNotMatch(missing.raw, /已载入参考图片|【历史图片/)
  assert.match(s.notices.at(-1), /部分原图不可用/)
  const ok = await send(s, 'other original remains available', '再看第二张图')
  expect(ok, [b])
  recall(ok, [b])
})

for (const [route, ext] of [[routes[4], 'docx'], [routes[5], 'docx'], [routes[5], 'pdf']]) {
  check(route.id + ' / reject an unsupported current ' + ext + ' before sending', async record => {
    const s = build(record, route)
    start(s)
    const mixed = ['jpg','txt',ext].map(type => addFixture(s.env, 'A', type))
    await send(s, 'unsupported current ' + ext, first, mixed, {
      reject: route.id === 'inline' ? /不支持文件上传解析/ : /附件无法加入本轮请求/,
    })
    assert.equal(s.env.uploads.size, 0)
    assert.equal(s.api.visibleMessages(s.page.session()).at(-1).status, 'error')
  })
}

for (const role of [false, true]) {
  check((role ? 'character' : 'ordinary') + ' / six reference documents and explicit original-version request', async record => {
    let s = build(record, routes[0])
    start(s, role)
    const make = group => ['txt','docx','pdf'].map(ext => addFixture(s.env, group, ext))
    const a = make('A'), b = make('B')
    const all = [...a,...b]
    expect(await send(s, 'round one', first, a), a)
    expect(await send(s, 'round two', second, b), b)
    extend(s, 18)
    await compact(s, all, { 'A-DOCX': 'reference', 'B-DOCX': 'reference' })
    s = await restart(s)
    const view = await send(s, 'request first DOCX', '请重新查阅第一轮上传的 sample.docx，逐字引用开头。')
    assert.equal(count(view.raw, summary), 1)
    assert.equal(s.api.MAX_CARRIED_COMPACTION_DOCS, 4)
    const sent = view.refs.map(r => r.label)
    assert.equal(sent.length, 4)
    assert.equal(new Set(sent).size, 4)
    assert.equal(view.refs.filter(ref => ref.via === 'file_id').length, 4)
    const stored = s.page.session().messages.flatMap(m => m.files ?? [])
    assert.equal(stored.length, 6)
    for (const item of all) {
      assert.equal(digest(s.env.fileIo.data.get(item.path)), item.sha)
      assert.equal(s.env.uploads.get(stored.find(f => f.id === item.file.id).serverId), item.sha)
    }
    record.probe = { requested: 'A-DOCX', present: sent.includes('A-DOCX'), otherVersion: sent.includes('B-DOCX'),
      omitted: labels(all).filter(name => !sent.includes(name)), storedOriginals: stored.length,
      notices: s.notices.length, carryLimit: s.api.MAX_CARRIED_COMPACTION_DOCS }
    assert.ok(record.probe.present, 'Explicitly requested first DOCX is absent: ' + JSON.stringify(record.probe))
    assert.equal(record.probe.otherVersion, false)
    assert.equal(count(view.raw, '【本轮指定文档 · 原对话第1轮 · 第2份】'), 1)
  })
}

function automatic(s, items, range, marker, previous) {
  const { api, page } = s
  page.settings.autoCompactEnabled = true
  page.settings.automaticCompactionBinding = page.settings.attachmentBinding
  select(s, api.setConversationAutoCompact(page.session(), true))
  const opening = page.activeBinding() ? api.visibleMessages(page.session())[0] : undefined
  const targets = api.selectAutoNativeCompactionTargets(page.session(), opening)
  assert.deepEqual(targets.map(t => [t.startRoundNumber,t.endRoundNumber]), [range])
  const types = { [items[1].file.id]: 'reference', [items[2].file.id]: 'rule_or_persona' }
  return { auto: { items, marker, range, previous, types, output: JSON.stringify({ doc_types: types }) + '\n' + marker } }
}

for (const role of [false, true]) {
  check((role ? 'character' : 'ordinary') + ' / two automatic compactions and cross-span comparison', async record => {
    let s = build(record, routes[2])
    start(s, role)
    const a = s.route.types.map(ext => addFixture(s.env, 'A', ext))
    const b = s.route.types.map(ext => addFixture(s.env, 'B', ext))
    expect(await send(s, 'first', first, a), a)
    extend(s, 20)
    const one = await send(s, 'auto one', '再看第一张图', [], automatic(s, a, [1,13], 'AUTO_ALPHA'))
    expect(one, a)
    recall(one, [a[0]])
    assert.equal(count(one.raw, 'AUTO_ALPHA'), 1)
    expect(await send(s, 'new batch', second, b), b)
    extend(s, 18)
    const both = await send(s, 'auto two', '对比第一张和第二张图', [], automatic(s, b, [14,33], 'AUTO_BETA', 'AUTO_ALPHA'))
    expect(both, [...a,...b])
    recall(both, [a[0],b[0]])
    assert.deepEqual(both.reply.imagePlan.hits.map(h => [h.round, h.ordinal]), [[1,1],[23,2]])
    s = await restart(s)
    const restored = await send(s, 'post-restart cross-span', '对比第一张和第二张图')
    expect(restored, [...a,...b])
    recall(restored, [a[0],b[0]])
    assert.equal(s.page.session().compactions.length, 2)
    for (const view of [both,restored]) {
      assert.equal(count(view.raw, 'AUTO_ALPHA'), 1)
      assert.equal(count(view.raw, 'AUTO_BETA'), 1)
      assert.ok(!view.raw.includes(first) && !view.raw.includes(second))
    }
  })
}

check('document classification / one-off and superseded same-name rule must stay out', async record => {
  let s = build(record, routes[1])
  start(s, true)
  const a = ['txt','docx'].map(ext => addFixture(s.env, 'A', ext))
  const b = ['txt','docx'].map(ext => addFixture(s.env, 'B', ext))
  expect(await send(s, 'first version', first, a), a)
  expect(await send(s, 'second version', second, b), b)
  extend(s, 18)
  await compact(s, [...a,...b], { 'A-TXT': 'rule_or_persona', 'A-DOCX': 'one_off',
    'B-TXT': 'rule_replace:' + a[0].file.id, 'B-DOCX': 'reference' })
  s = await restart(s)
  const latest = await send(s, 'only latest rule and reference', '请按最新规则继续')
  compacted(latest)
  expect(latest, b)
  assert.equal(latest.refs.find(r => r.label === 'B-TXT').via, 'anchor')
  assert.equal(latest.refs.find(r => r.label === 'B-DOCX').via, 'file_id')
})

check('four references fit / same-name TXT and DOCX are distinct without rule anchoring', async record => {
  let s = build(record, routes[1])
  start(s)
  const a = ['txt','docx'].map(ext => addFixture(s.env, 'A', ext))
  const b = ['txt','docx'].map(ext => addFixture(s.env, 'B', ext))
  const all = [...a,...b]
  expect(await send(s, 'first version', first, a), a)
  expect(await send(s, 'second version', second, b), b)
  extend(s, 18)
  await compact(s, all, { 'A-DOCX': 'reference', 'B-DOCX': 'reference' })
  s = await restart(s)
  const view = await send(s, 'request first DOCX below limit', '请重新查阅第一轮上传的 sample.docx，逐字引用开头。')
  assert.equal(count(view.raw, summary), 1)
  expect(view, all)
  assert.deepEqual(view.refs.map(r => r.label), labels(all))
  assert.equal(view.refs.filter(r => r.via === 'file_id').length, 4)
})

check('new and compacted photos / compare by ordinal, distinguish current and recalled content', async record => {
  let s = build(record, routes[4])
  start(s, true)
  const a = s.route.types.map(ext => addFixture(s.env, 'A', ext))
  const b = s.route.types.map(ext => addFixture(s.env, 'B', ext))
  expect(await send(s, 'first version', first, a), a)
  extend(s, 19)
  await compact(s, a)
  s = await restart(s)
  const view = await send(s, 'current and first', '比较这张和第一张图片', b)
  expect(view, [a[0],...b])
  assert.deepEqual(view.entry.repacked, ['A-JPG'])
  assert.equal(view.reply.imagePlan.hits.length, 1)
  assert.equal(view.reply.imagePlan.hits[0].file.id, a[0].file.id)
  assert.equal(view.refs.find(r => r.label === 'A-JPG').index, view.last - 2)
  assert.equal(view.refs.find(r => r.label === 'B-JPG').index, view.last)
  assert.equal(count(view.raw, summary), 1)
  assert.equal(count(view.raw, '【历史图片 ·'), 1)
})

if (process.env.NUWA_HMEM_EXTENDED === '1') {
  require('./v060-document-recall-qa.cjs')({ check, build, routes, start, extend, select, restart, send, expect,
    recall, compact, labels, count, addFixture, capture, finished })
}

after(() => {
  if (process.env.NUWA_HMEM_REPORT !== '1') return
  if (results.length !== registered || results.some(r => r.status === 'running')) {
    console.warn('Partial run. The full QA report was left intact.')
    return
  }
  const { execFileSync } = require('node:child_process')
  const revision = execFileSync('git', ['rev-parse','HEAD'], { cwd: __dirname, encoding: 'utf8' }).trim()
  assert.match(revision, /^[0-9a-f]{40}$/)
  const requests = results.flatMap(r => r.requests)
  const spans = results.flatMap(r => r.compactions)
  const routesUsed = requests.flatMap(r => r.payload ?? []).map(item => item.split('/')[1])
  const failures = results.filter(r => r.status === 'fail')
  const absent = failures.filter(r => r.probe?.present === false && r.probe.otherVersion)
  const extended = process.env.NUWA_HMEM_EXTENDED === '1'
  const candidateFiles = ['native/NativeContextCompaction.ets','native/NativeDocumentRecall.ets',
    'native/NativeImageRecall.ets','native/NativeImageMemory.ets','pages/NativeChat.ets']
  const sourceDigests = Object.fromEntries(candidateFiles.map(name =>
    [name, digest(require('node:fs').readFileSync(join(__dirname, '../entry/src/main/ets', name)))]))
  const output = {
    version: 'v0.6.0 + uncommitted document recall candidate', platform: 'HarmonyOS', baseRevision: revision,
    sourceDigests, node: process.version,
    compiler: require('./native-test-runtime.cjs').ts.version,
    result: failures.length ? 'fail' : 'pass',
    rerunPowerShell: "$env:NUWA_HMEM_REPORT='1'; $env:NUWA_HMEM_EXTENDED='" + (extended ? '1' : '0') +
      "'; node --test harmony/scripts/v060-media-memory-qa.cjs",
    prerequisites: 'Run from the repository root. Native test runtime requires DEVECO_SDK_HOME or ARK_TYPESCRIPT. A failed assertion exits nonzero.',
    scope: {
      type: 'Offline Node sandbox, real transpiled ArkTS methods and serializers, synthetic fixtures only',
      path: ['NativeChat.receive','NativeImageMemory','NativeChatAttachments','NativeCompactionRunner',
        'NativeChatStorage','NativeCharacterStudioStorage','NativeChatClient','mock NetStack requestInStream JSON'],
      modes: ['ordinary','character_chat'],
      routes: routes.map(r => ({ name: r.id, protocol: r.config.protocol, supportedFixtures: r.types })),
      notes: [
        'Two same-name groups with distinct JPEG pixels and TXT, DOCX, PDF bytes. Synthetic JPEG has no EXIF.',
        'Changed expectation from v0.6.0: a current upload suppresses older namesakes. Comparing pictures brings back the specified image only. Extended checks separately request both current and previous documents.',
        'All multipart file IDs resolve to byte digests from the actual upload path. Inline Base64 is decoded and matched to the fixture. Text and rule anchors must contain the full expected content.',
        'The standard matrix gives both DOCX documents a controlled rule_or_persona classification. Separate tests exercise reference, one_off and rule_replace.',
        'The compactor reads TXT and DOCX. For these JPEG and PDF samples its transcript explicitly says that only the attachment metadata is available.',
        'Restart means a fresh ArkTS module sandbox seeded only with cloned in-memory filesystem state, plus the mock provider file ledger. Both full and selected-session loads are checked.',
        'The fixed summaries contain no attachment answers. The tests inspect requests. Model recollection and output accuracy are outside scope.',
        'A real device, UI, Harmony ImageKit codec, networking, provider file resolution, billing and cloud inference are outside scope. The ImageKit stub preserves JPEGs and converts constant-gray PNG fixtures into matching synthetic JPEGs. No external requests.',
        ...(extended ? [
          'Four 400-round sessions each use six card.png/card.txt pairs placed at rounds 4, 79, 154, 229, 304 and 379. Ten manual spans cover 1 through 392. Questions include the assigned name, round, document ordinal and first document.',
          'TXT boundaries cover 40960/40961, 81920/81921, 204800/204801, and the combined inline text budget. The 32 MiB + 1 rejection uses metadata only and verifies that an old provider ID cannot bypass preflight.',
          'Archived TXT fixtures use the real hydration and UUID replacement path. Conflict, exclusion, replacement, missing original and unavailable transport cases require an explicit error before the chat request.',
          'The controlled one_off decision never enables automatic sending. Explicitly named permitted originals can be selected per turn. Original and current refusals, first-file exclusion, aliases, ordinal stability, and archive ID changes have dedicated controls.',
          'Uncompressed ordinary and character sessions retain all six historical documents on a neutral follow-up. Explicit mixed-media refusals also cover long-prompt suffixes and protected originals in a rule anchor.',
          'A single explicit document ordinal selects only that ordinary original for this turn. Previously the same second-DOCX question sent six ordinary documents on the raw path and four after compaction. Comparisons, active rule text, replacement rules, images and current uploads have separate controls.',
          'Explicit read-only requests now separate a positive first-round target from a clause forbidding guesses based on another round. Before this change, both raw sessions sent all six documents and both compacted sessions sent four, including the second DOCX instead of the first. Response-format-only and multi-target controls preserve their previous attachments.',
          'The initial 12 privacy scenarios ran before the added safeguards. Ten failed. The two controls that explicitly compare current and previous documents passed. The updated candidate also covers automatic compaction, primed rule anchors and one preseeded provider ID.',
          'A one-turn-only mixed upload remains usable on its original turn. Later projections and compaction transcripts must omit it. A current refusal can postpone automatic compaction until a subsequent permitted turn.',
          'Reverse and multiple document ordinals fail before the request. A missing Chinese filename must not match an existing suffix. Quotes around a field name such as 验证码 must not act as a filename.',
        ] : []),
      ],
    },
    counts: {
      cases: results.length, passed: results.filter(r => r.status === 'pass').length, failed: failures.length,
      chatRequests: requests.reduce((n,r) => n + r.calls, 0),
      preSendRejections: requests.filter(r => r.rejected).length,
      fileUploads: results.reduce((n,r) => n + r.uploads, 0),
      preseededFileIds: results.reduce((n,r) => n + (r.preseededFileIds ?? 0), 0),
      manualCompactions: spans.filter(r => r.mode === 'manual').length,
      automaticCompactions: spans.filter(r => r.mode === 'auto').length,
      restarts: results.reduce((n,r) => n + r.restarts, 0),
      payloadParts: Object.fromEntries(['file_id','base64','text','anchor'].map(k => [k, routesUsed.filter(r => r === k).length])),
    },
    findings: absent.length ? [{
      id: 'HMY-DOC-CARRY', observedIn: absent.map(r => r.name),
      reproduction: 'Attach TXT, DOCX and PDF in each of the first two rounds. Names repeat but content differs. Reach 20 rounds, manually compact, classify both TXT and DOCX pairs as reference, reload and ask specifically for round one sample.docx.',
      observed: 'All six originals and references remain stored. Only four are serialized. A-TXT and A-DOCX are absent, while B-DOCX with the same name is sent. No warning appeared.',
      control: 'With four references, including both versions of the DOCX, all four IDs are serialized in chronological order.',
      interpretation: 'Originals remain stored. The four-document carry limit and ranking do not prioritize the explicit request for an older document.',
      source: ['native/NativeContextCompaction.ets:204','native/NativeContextCompaction.ets:610-615',
        'native/NativeContextCompaction.ets:682-694','pages/NativeChat.ets:6445-6464','pages/NativeChat.ets:6616-6643'],
    }] : [],
    cases: results,
  }
  const json = JSON.stringify(output, null, 2) + '\n'
  assert.doesNotMatch(json, /[a-z]:\\\\|\/sandbox\/|https?:\/\/|authorization|bearer |apiKey|accountToken|mock-file-|data:image|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}/i)
  writeFileSync(join(__dirname, extended ? 'v060-document-recall-qa.json' : 'v060-media-memory-qa.json'), json)
})
