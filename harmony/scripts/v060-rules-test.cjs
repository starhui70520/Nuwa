'use strict'

// Offline checks of the real ArkTS upload, projection, and OpenAI wire paths.
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { randomUUID } = require('node:crypto')
const { conversation, pageMethods } = require('./native-test-runtime.cjs')
const { turn, config } = require('./native-test-turn.cjs')
const { finished } = require('./native-test-stream.cjs')
const { createEnv, addFixture, capture } = require('./v060-media-fixtures.cjs')

const rule = '请在今后每一轮都严格遵守这些图片与文档里的写作规则。'
const glue = '已载入此前记忆，我将保持上下文与设定连贯继续。'
const hint = '【此前用户约定】'
const count = (value, needle) => value.split(needle).length - 1
const refs = rows => rows.flatMap(row => Array.isArray(row.content) ?
  row.content.map(part => part.file_id ?? part.file?.file_id ?? part.image_url?.url).filter(Boolean) : [])

function setup(n, { role = false, inline = false } = {}) {
  const env = createEnv()
  const { api, ctx, attachments } = env
  env.encoded = []
  const encode = attachments.encodeImageDataUrl.bind(attachments)
  attachments.encodeImageDataUrl = (...args) => { env.encoded.push(args[1].id); return encode(...args) }
  env.hydrate = api.hydrateImportedAttachment
  api.setNativeOpenAIFileCapability(config.baseUrl, inline ? 'unsupported' : 'deepseek-flat')
  const state = turn(env, [], {
    attachments, host: () => ctx, imageMemory: new api.NativeImageMemory(),
    bindingForSession: () => role ? { mode: 'character_chat', characterId: 'role' } : undefined,
    imageCharacter: () => role ? 'role' : '', imageOwner: () => 'owner',
  })
  const { page, session, reply, question } = state
  const methods = ['planReplyImages', 'preparePhotoHits', 'checkPhotoSources', 'imageSource']
  const source = pageMethods(api, methods)
  for (const method of methods) page[method] = source[method]
  const previous = conversation(api, n, '答复')
  const q = number => previous.messages[2 * number - 2]
  const a = number => previous.messages[2 * number - 1]
  a(n).selectedChildId = question.id
  question.parentId = a(n).id
  session.messages.unshift(...previous.messages)
  session.rootMessageId = previous.rootMessageId
  if (role) {
    const opener = api.createConversationMessage('assistant', 'SYNTHETIC_GREETING', '', session.createdAt - 1, 'done')
    opener.selectedChildId = session.rootMessageId
    session.messages[0].parentId = opener.id
    session.messages.unshift(opener)
    session.rootMessageId = opener.id
  }
  session.compactions = []
  const span = (first, last, docTypes = undefined) => {
    const now = session.createdAt + first
    const value = { id: randomUUID(), startMessageId: q(first).id, endMessageId: a(last).id,
      coveredRounds: last - first + 1, title: '段「' + first + '–' + last + '」', summary: '唯一事实_' + first + '_END',
      originalTokensEstimate: 500, summaryTokensEstimate: 10, createdAt: now, updatedAt: now, source: 'auto', docTypes }
    session.compactions.push(value)
    return value
  }
  const copy = (item, overrides = {}) => {
    const file = { ...item.file, id: randomUUID(), ...overrides }
    env.fileIo.data.set(attachments.originalPath(ctx, file), Buffer.from(env.fileIo.data.get(item.path)))
    return file
  }
  const send = async (text = '请接着写。', files = []) => {
    question.content = text
    question.files = files
    const sent = capture(env, finished('OK'))
    await page.planReplyImages(ctx, config, reply)
    await page.requestReply(ctx, { ...config }, session, reply)
    assert.deepEqual(env.mockFailures, [])
    assert.equal(sent.length, 1)
    const rows = sent[0].body.messages
    const raw = JSON.stringify(rows)
    assert.doesNotMatch(raw, /fileOrigins|serverBinding|archiveId|\/sandbox\/|attachmentPlan/)
    assert.ok(rows.at(-1).role === 'user' && rows.at(-1).content)
    return { rows, raw, refs: refs(rows) }
  }
  return { ...state, env, api, ctx, q, a, span, copy, send }
}

// Capture the production compaction prompt, including the page's live anchor cache and commit guard.
async function foldRuleCopies(s, result = '新增要求，保留段间空行。', automatic = false) {
  const { api, page, session, env, ctx } = s
  const opening = page.bindingForSession(session.id) ? api.visibleMessages(session)[0] : undefined
  const targets = automatic ? api.selectAutoNativeCompactionTargets(session, opening, s.question) :
    api.selectBatchNativeCompactionTargets(session, opening)
  assert.equal(targets.length, 1)
  const sent = capture(env, finished(result))
  await page.executeCompaction(ctx, session, targets, false, automatic ? s.reply : undefined, 'binding')
  assert.equal(sent.length, 1)
  return sent[0].body.messages.find(row => row.role === 'user').content
}

function repeatFixture(role = false) {
  const s = setup(40, { role, inline: true })
  const first = addFixture(s.env, 'A', 'txt', { name: 'rules.txt' }, 4096)
  s.q(1).content = rule
  s.q(1).files = [first.file]
  const anchor = s.span(1, 8, { [first.file.id]: 'rule_or_persona' })
  for (let r = 9; r <= 40; r++) s.a(r).content = '海岸记录。'.repeat(40)
  const again = s.copy(first)
  s.q(12).content = '原样补发。新增要求，保留段间空行。'
  s.q(12).files = [again]
  return { s, first, anchor, again }
}

for (const role of [false, true]) {
  test('compaction omits a proven earlier rule copy, retains the new request and one original / ' +
    (role ? 'character' : 'ordinary'), async () => {
    const { s, first, again } = repeatFixture(role)
    const next = addFixture(s.env, 'B', 'txt', { name: 'rules.txt' }, 4096)
    s.q(13).files = [next.file]
    s.q(16).files = [s.copy(first, { name: 'renamed.txt' })]
    const prompt = await foldRuleCopies(s, JSON.stringify({ doc_types: {
      [again.id]: 'rule_replace:' + first.file.id, [next.file.id]: 'reference',
    } }) + '\n已保留新增要求。')
    assert.equal(count(prompt, first.mark), 0)
    assert.equal(count(prompt, next.mark), 1)
    assert.equal(count(prompt, '此前已完整保留'), 2)
    assert.ok(prompt.includes(s.q(12).content))
    assert.ok(!prompt.includes(again.id))
    assert.ok(prompt.includes(next.file.id))
    const current = s.page.session()
    assert.equal(current.compactions.length, 2)
    assert.equal(current.compactions[1].docTypes?.[again.id], undefined)
    assert.equal(current.compactions[1].docTypes?.[next.file.id], 'reference')
    const { raw } = await s.send()
    assert.equal(count(raw, first.mark), 1)
    assert.equal(count(raw, next.mark), 1)
    assert.equal(count(raw, hint), 1)
  })
}

test('automatic compaction keeps both originals from the first span across a 3000-round archive', async () => {
  const s = setup(3000, { inline: true })
  const docs = ['A', 'B'].map(key => addFixture(s.env, key, 'txt', { name: key + '.txt' }, 4096))
  s.q(1).content = rule
  s.q(1).files = docs.map(d => d.file)
  const types = Object.fromEntries(docs.map(d => [d.file.id, 'rule_or_persona']))
  for (let i = 1; i <= 2968; i += 25) s.span(i, Math.min(i + 24, 2968), i === 1 ? types : undefined)
  for (let r = 2969; r <= 3000; r++) s.a(r).content = '海岸记录。'.repeat(40)
  for (const r of [2970, 2973, 2976]) {
    s.q(r).content = '补发资料 ' + r
    s.q(r).files = docs.map(d => s.copy(d))
  }
  const prompt = await foldRuleCopies(s, '这一段的新增事项。', true)
  assert.equal(count(prompt, '此前已完整保留'), 6)
  assert.equal(count(prompt, '补发资料'), 3)
  assert.equal(count(prompt, 'doc_types'), 0)
  assert.equal(s.page.session().compactions.at(-1).source, 'auto')
  const { raw } = await s.send()
  for (const doc of docs) {
    assert.ok(!prompt.includes(doc.mark))
    assert.equal(count(raw, doc.mark), 1)
  }
})

test('compaction requires an independent active, readable, byte-identical earlier rule in the same media type', async () => {
  for (const scenario of ['missing', 'stale', 'revoked', 'unclassified', 'disabled', 'excluded',
    'tail', 'media', 'incomplete', 'changed bytes', 'replaced', 'future', 'budget', 'turn-only']) {
    const { s, first, anchor, again } = repeatFixture()
    if (scenario === 'missing' || scenario === 'stale') {
      if (scenario === 'stale') s.api.cacheNativeCompactionDocText(s.session, first.file, first.text)
      s.env.fileIo.data.delete(first.path)
    }
    if (scenario === 'revoked') s.q(10).content = '从现在起永久停用此前约定的全部规则。'
    if (scenario === 'unclassified') anchor.docTypes[first.file.id] = 'reference'
    if (scenario === 'disabled') anchor.disabled = true
    if (scenario === 'excluded') first.file.excludeFromMemory = true
    if (scenario === 'turn-only') s.q(1).content = '仅限本轮阅读这些文档。'
    if (scenario === 'future') {
      anchor.docTypes = undefined
      const later = s.copy(first)
      s.q(29).content = rule
      s.q(29).files = [later]
      s.span(25, 32, { [later.id]: 'rule_or_persona' })
    }
    if (scenario === 'budget') {
      for (const key of ['B', 'C', 'D']) {
        const extra = addFixture(s.env, key, 'txt', { name: key + '.txt' }, 4096)
        s.q(1).files.push(extra.file)
        anchor.docTypes[extra.file.id] = 'rule_or_persona'
      }
    }
    if (scenario === 'tail') {
      anchor.docTypes = undefined
      s.q(40).files = [s.copy(first)]
    }
    if (scenario === 'media') again.mimeType = 'text/markdown'
    if (scenario === 'incomplete') {
      const read = s.env.attachments.readTextForCompactionDetailed.bind(s.env.attachments)
      s.env.attachments.readTextForCompactionDetailed = async (ctx, file, max) =>
        file.id === first.file.id ? { text: first.text, complete: false } : read(ctx, file, max)
    }
    if (scenario === 'changed bytes') {
      // Extractions trim whitespace, so even a matching full extraction cannot prove equal original bytes.
      s.env.fileIo.data.get(first.path).fill(32, 4095)
      s.env.fileIo.data.get(s.env.attachments.originalPath(s.ctx, again)).fill(10, 4095)
    }
    if (scenario === 'replaced') {
      const replacement = addFixture(s.env, 'C', 'txt')
      s.q(5).files = [replacement.file]
      anchor.docTypes[replacement.file.id] = 'rule_replace:' + first.file.id
    }
    const prompt = await foldRuleCopies(s)
    assert.ok(prompt.includes(first.mark), scenario)
    assert.ok(!prompt.includes('此前已完整保留'), scenario)
  }
})

test('a repeated original cannot relax the no-savings check', async () => {
  const { s, first } = repeatFixture()
  const prompt = await foldRuleCopies(s, '照抄原文。'.repeat(6000))
  assert.ok(!prompt.includes(first.mark))
  assert.equal(s.page.session().compactions.length, 1)
  assert.ok(s.env.logs.some(log => /status=no_savings/.test(log[3])))
})

for (const role of [false, true]) for (const inline of [false, true]) {
  test('3000 rounds, 120 spans, eight raw turns, four repeated rules / ' +
    (role ? 'character' : 'ordinary') + (inline ? ' / inline' : ' / files'), async t => {
    const s = setup(3000, { role, inline })
    const items = ['A','B'].flatMap(k => [addFixture(s.env, k, 'jpg', { name: k + '.jpg' }),
      addFixture(s.env, k, 'txt', { name: k + '.txt' }, 4096)])
    s.q(1).content = rule
    s.q(1).files = items.map(item => item.file)
    const types = Object.fromEntries(items.filter(i => !i.file.isImage).map(i => [i.file.id, 'rule_or_persona']))
    for (let i = 1; i <= 2992; i += 25) s.span(i, Math.min(i + 24, 2992), i === 1 ? types : undefined)
    const edited = s.session.compactions[55]
    edited.summary += '\n\n手动修改的正文，保留空行。'
    edited.updatedAt++
    for (const i of [2993, 2996, 2999]) {
      s.q(i).content = '重发材料 ' + i
      s.q(i).files = items.map(item => s.copy(item))
    }
    const original = JSON.parse(JSON.stringify(s.session.compactions))
    const ids = s.api.visibleMessages(s.session).map(m => m.id)
    const { rows, raw, refs: sent } = await s.send()
    const inlineDocs = items.filter(i => !i.file.isImage).reduce((n, item) => n + count(raw, item.mark), 0)
    const stats = { sent: sent.length + inlineDocs, uploads: s.env.uploads.size, imagesEncoded: s.env.encoded.length,
      wrappers: count(raw, glue), summaries: count(raw, '<context_memory '), bytes: Buffer.byteLength(raw) }
    t.diagnostic(JSON.stringify(stats))
    assert.equal(stats.sent, 4)
    assert.equal(stats.uploads, inline ? 0 : 4)
    assert.equal(stats.imagesEncoded, inline ? 2 : 0)
    assert.equal(stats.summaries, 120)
    assert.equal(stats.wrappers, 1)
    assert.equal(count(raw, hint), 1)
    assert.ok(JSON.stringify(rows.at(-1)).includes(hint))
    assert.ok(!rows.filter(r => r.role === 'system').some(r => JSON.stringify(r).includes(hint)))
    assert.equal(count(raw, 'SYNTHETIC_GREETING'), role ? 1 : 0)
    assert.equal(count(raw, '重发材料'), 3)
    assert.equal(count(raw, '答复'), 8)
    const newest = rows.find(r => JSON.stringify(r).includes('重发材料 2999'))
    assert.equal(refs([newest]).length, inline ? 2 : 4)
    let pos = -1
    for (const span of s.session.compactions) {
      const title = raw.indexOf(span.title)
      const summary = raw.indexOf(JSON.stringify(span.summary).slice(1, -1))
      assert.ok(pos < title && title < summary)
      pos = summary
    }
    assert.deepEqual(JSON.parse(JSON.stringify(s.page.session().compactions)), original)
    assert.deepEqual(s.api.visibleMessages(s.page.session()).map(m => m.id), ids)
    assert.equal(s.api.visibleMessages(s.page.session()).flatMap(m => m.files ?? []).length, 16)
  })
}

test('same size and name do not prove equality, identical renamed originals do, and only the latest occurrence wins', async () => {
  const s = setup(4, { inline: true })
  const a = addFixture(s.env, 'A', 'txt', {}, 524)
  const b = addFixture(s.env, 'B', 'txt', {}, 524)
  const left = addFixture(s.env, 'A', 'jpg')
  const right = addFixture(s.env, 'B', 'jpg')
  assert.equal(left.file.size, right.file.size)
  s.q(1).files = [a.file, left.file]
  s.q(2).files = [b.file, right.file]
  s.q(3).files = [s.copy(a, { name: 'another.txt' }), s.copy(left, { name: 'another.jpg' })]
  s.q(4).files = [a.file, left.file]
  const view = await s.send()
  assert.equal(view.refs.length, 2)
  assert.equal(s.env.encoded.length, 2)
  assert.equal(count(view.raw, a.mark), 1)
  assert.equal(count(view.raw, b.mark), 1)
  const latest = view.rows.find(row => JSON.stringify(row).includes('问3'))
  assert.equal(refs([latest]).length, 1)
  assert.ok(JSON.stringify(latest).includes(a.mark))
  assert.equal(count(view.raw, hint), 0)
})

test('the same bytes deliberately attached twice now keep both current slots and no older copy', async () => {
  const s = setup(3, { inline: true })
  const d = addFixture(s.env, 'A', 'txt')
  const img = addFixture(s.env, 'A', 'jpg')
  s.q(1).files = [d.file, img.file]
  const now = [s.copy(d, { name: 'new.txt' }), s.copy(img, { name: 'new.jpg' }),
    s.copy(d, { name: 'new.txt' }), s.copy(img, { name: 'new.jpg' })]
  const { raw, rows } = await s.send('本次两组附件。', now)
  assert.equal(count(raw, d.mark), 2)
  assert.equal(refs(rows).length, 2)
  assert.equal(refs([rows.at(-1)]).length, 2)
  assert.deepEqual(s.env.encoded, [now[1].id, now[3].id])
})

test('long originals with matching ends are compared through the middle and across read chunks', async () => {
  const s = setup(3)
  const a = addFixture(s.env, 'A', 'txt', { serverId: 'first', serverBinding: 'binding' }, 700 * 1024)
  const b = s.copy(a, { serverId: 'changed-middle' })
  const c = s.copy(a, { serverId: 'latest' })
  const bytes = s.env.fileIo.data.get(s.env.attachments.originalPath(s.ctx, b))
  bytes[350 * 1024] ^= 1
  s.q(1).files = [a.file]
  s.q(2).files = [b]
  s.q(3).files = [c]
  const view = await s.send()
  assert.deepEqual(view.refs, ['changed-middle', 'latest'])
  assert.equal(s.env.uploads.size, 0)
})

for (const mode of ['bound', 'bytes', 'missing', 'upload failure', 'excluded']) {
  test('opening rule keeps its protected slot after a late resend and seven competing pictures / ' + mode, async () => {
    const s = setup(410)
    const remote = (id, name) => ({ serverBinding: 'binding', serverId: id, name })
    const first = addFixture(s.env, 'A', 'jpg', remote('opening', 'first.jpg'))
    s.q(2).content = rule
    s.q(2).files = [first.file]
    const latest = s.copy(first, { name: 'later.jpg', serverId: mode === 'bound' ? 'opening' : 'late' })
    s.q(380).content = '重新提交一份。'
    s.q(380).files = [latest]
    if (mode === 'excluded') latest.excludeFromMemory = true
    if (mode === 'missing' || mode === 'upload failure') {
      latest.serverId = null
      if (mode === 'missing') s.env.fileIo.data.delete(s.env.attachments.originalPath(s.ctx, latest))
      else s.env.attachments.upload = async () => { throw new Error('unavailable') }
    }
    for (let i = 0; i < 7; i++) {
      const ext = i < 5 ? 'jpg' : 'png'
      const item = addFixture(s.env, 'BCDEFBC'[i], ext, remote('extra-' + i, 'rule-' + i + '.' + ext))
      s.q(20 + i).content = '其他规则图。'
      s.q(20 + i).files = [item.file]
    }
    for (let i = 1; i <= 400; i += 25) s.span(i, i + 24)
    const view = await s.send()
    const useLatest = mode === 'bound' || mode === 'bytes'
    assert.equal(view.refs.length, 6)
    assert.deepEqual(view.refs.filter(id => id.startsWith('extra-')), ['extra-0','extra-1','extra-2','extra-3','extra-4'])
    const winner = mode === 'bytes' ? 'late' : 'opening'
    const article = view.rows.find(row => refs([row]).includes(winner))
    assert.ok(article && JSON.stringify(article).includes(useLatest ? '376–400' : '1–25'))
    assert.equal(count(view.raw, hint), 1)
    assert.equal(s.env.uploads.size, 0)
  })
}

const confirmation = '刚才的两张图和两份文档，以后每轮都要遵守。'
const stationQuery = '我们走到第1站了，继续。'

function neutralGroup(n, role = false, inline = false) {
  const s = setup(n, { role, inline })
  const images = ['A', 'B'].map((key, i) => addFixture(s.env, key, 'png', { name: 'IMG_00' + i + '.png' }))
  const docs = [addFixture(s.env, 'A', 'txt', { name: 'road.txt' }),
    addFixture(s.env, 'B', 'docx', { name: 'people.docx' })]
  s.q(1).content = '我先发两张资料图片。'
  s.q(1).files = images.map(item => item.file)
  s.q(2).content = '这是另外两份文档。'
  s.q(2).files = docs.map(item => item.file)
  s.q(3).content = confirmation
  const types = Object.fromEntries(docs.map(item => [item.file.id, 'rule_or_persona']))
  return { s, images, docs, types }
}

for (const role of [false, true]) {
  test('neutral split batch survives ordinary image trimming after 3000 rounds / ' +
    (role ? 'character' : 'ordinary'), async t => {
    const { s, images, docs, types } = neutralGroup(3000, role)
    for (let i = 1; i <= 2992; i += 25) s.span(i, Math.min(i + 24, 2992), i === 1 ? types : undefined)
    const { raw, refs } = await s.send(stationQuery)
    const plan = s.reply.imagePlan
    t.diagnostic(JSON.stringify({ trimmed: plan.trimmed.size, uploads: s.env.uploads.size, sent: refs.length,
      documents: docs.map(d => count(raw, d.mark)), reminder: count(raw, hint) }))
    assert.equal(count(raw, '<context_memory '), 121)
    for (const doc of docs) assert.equal(count(raw, doc.mark), 1)
    assert.equal(refs.length, 2)
    assert.deepEqual([...s.env.uploads.values()].sort(), images.map(i => i.sha).sort())
    assert.equal(count(raw, hint), 1)
    assert.equal(plan.hits.length, 0)
  })
}

test('neutral split batch after automatic compaction uses both selected images and both anchored documents', async () => {
  const { s, images, docs, types } = neutralGroup(33, true, true)
  for (let r = 1; r <= 33; r++) s.a(r).content = '沿海岸前往下一站。'.repeat(30)
  const prompt = await foldRuleCopies(s, JSON.stringify({ doc_types: types }) + '\n记录了前面的旅程。', true)
  assert.ok(prompt.includes(confirmation))
  for (const doc of docs) assert.ok(prompt.includes(doc.mark))
  assert.equal(s.page.session().compactions[0].coveredRounds, 25)
  s.api.clearNativeCompactionDocTextCache()
  const { raw, refs } = await s.send(stationQuery)
  assert.equal(refs.length, 2)
  assert.deepEqual(s.env.encoded.sort(), images.map(i => i.file.id).sort())
  for (const doc of docs) assert.equal(count(raw, doc.mark), 1)
  assert.equal(count(raw, hint), 1)
})

test('neutral split batch respects revocation, focus, access, exclusions and actual original availability', async () => {
  const pause = '仅限本轮，停用此前规则。'
  const revoke = '永久停用此前约定的规则。'
  for (const [scenario, expected, query = stationQuery] of [
    ['wrong count', 0], ['image off', 0], ['different owner', 0], ['excluded document', 0],
    ['once', 0], ['one off', 0], ['missing image', 0], ['missing document', 0], ['refused confirmation', 0],
    ['revoked', 0], ['restored', 2], ['pause', 0, pause], ['after pause', 2],
    ['declined', 0, '本轮不要使用之前的图片，继续。'], ['focused', 1, '只看第1轮的第一张图片。'],
    ['document', 0, '请只阅读第2轮的第一份文档。'], ['unconfirmed', 0], ['unrelated', 2],
  ]) {
    const { s, images, docs, types } = neutralGroup(33)
    if (scenario === 'wrong count') s.q(3).content = confirmation.replace('两份', '一份')
    if (scenario === 'unconfirmed') s.q(3).content = '都收到了。'
    if (scenario === 'image off' || scenario === 'different owner') {
      const rows = s.page.imageMemory.rows.bind(s.page.imageMemory)
      s.page.imageMemory.rows = async (...args) => {
        const result = await rows(...args)
        if (scenario === 'different owner') return result.slice(1)
        result[0].visibility = 'off'
        return result
      }
    }
    if (scenario === 'excluded document') docs[0].file.excludeFromMemory = true
    if (scenario === 'once') s.q(1).content += '仅限本轮查看。'
    if (scenario === 'one off') types[docs[0].file.id] = 'one_off'
    if (scenario === 'missing image') s.env.fileIo.data.delete(images[0].path)
    if (scenario === 'missing document') s.env.fileIo.data.delete(docs[1].path)
    if (scenario === 'refused confirmation') s.a(3).stopReason = 'refusal'
    if (scenario === 'revoked' || scenario === 'restored') s.q(28).content = revoke
    if (scenario === 'restored') s.q(29).content = '今后重新遵守之前的规则。'
    if (scenario === 'after pause') s.q(29).content = pause
    if (scenario === 'unrelated') s.q(7).files = [addFixture(s.env, 'C', 'png').file]
    s.span(1, 25, types)
    const { raw, refs } = await s.send(query)
    const uploads = [...s.env.uploads.values()].filter(sha => s.env.files.get(sha).file.isImage)
    if (scenario === 'focused') {
      assert.deepEqual(s.reply.imagePlan.hits.map(hit => hit.file.id), [images[0].file.id])
      assert.deepEqual(s.env.encoded, [images[0].file.id])
      assert.equal(refs.filter(ref => ref.startsWith('data:image/')).length, 1)
      assert.equal(uploads.length, 0)
    } else assert.deepEqual(uploads.sort(), images.slice(0, expected).map(item => item.sha).sort(), scenario)
    assert.equal(count(raw, hint), expected === 2 ? 1 : 0, scenario)
  }
})

test('neutral split batch cannot recover any picture outside the six selected carries', async () => {
  const { s, images, types } = neutralGroup(33)
  for (let i = 1; i <= 3; i++) {
    s.q(i + 3).content = s.q(i).content
    s.q(i + 3).files = s.q(i).files
    s.q(i).content = '普通问答。'
    s.q(i).files = []
  }
  const others = ['C', 'D', 'E', 'F', 'A', 'B'].map(key => addFixture(s.env, key, 'jpg'))
  s.q(1).content = '这是规则图片。'
  s.q(1).files = others.map(item => item.file)
  s.span(1, 25, types)
  const { raw, refs } = await s.send(stationQuery)
  assert.equal(refs.length, 6)
  assert.deepEqual([...s.env.uploads.values()].sort(), others.map(item => item.sha).sort())
  for (const image of images) assert.ok(!s.reply.requestAttachments.alternative(image.file.id))
  assert.equal(count(raw, hint), 0)
})

function splitRules(text, role = false, layout = ['ii', 'dd']) {
  const s = setup(18, { role, inline: true })
  const types = {}
  let images = 0
  let docs = 0
  layout.forEach((slots, i) => {
    const q = s.q(i + 1)
    q.content = '发送规则材料 ' + (i + 1)
    q.files = [...slots].map(slot => {
      const image = slot === 'i'
      const key = 'ABCDEF'[image ? images++ : docs++]
      const file = addFixture(s.env, key, image ? 'jpg' : 'txt').file
      if (!image) types[file.id] = 'rule_or_persona'
      return file
    })
  })
  s.q(layout.length + 1).content = text
  s.span(1, 7, types)
  return s
}

test('a separate completed confirmation binds exactly the adjacent original image and document group', async () => {
  for (const [text, layout, role] of [
    [confirmation, ['ii', 'dd'], false],
    ['刚上传的两张规则长图和两份规则文档，今后每一轮请严格遵守。', ['ii', 'dd'], true],
    ['上面的2份文档、2张图，长期遵循。', ['dd', 'ii'], false],
    ['前面两张图、两个文档是长期写作规则，每次都要遵守。', ['i', 'd', 'i', 'd'], true],
    ['今后每次请严格遵守刚发的一张图片和一份文档里的规则。', ['id'], false],
    ['刚才发的三张长图与四份文档，后续每轮都必须执行。', ['iii', 'dd', 'dd'], true],
    ['我刚才发给你的两张图+两份文档，今后请逐条遵守里面的所有规则。', ['ii', 'dd'], false],
  ]) {
    const s = splitRules(text, role, layout)
    const { raw, rows } = await s.send()
    assert.equal(count(raw, hint), 1, text)
    assert.ok(JSON.stringify(rows.at(-1)).includes(hint) && rows.at(-1).role === 'user')
    assert.equal(s.q(layout.length + 1).content, text)
  }
})

test('ambiguous, negative, temporary or incomplete attachment-free confirmations are not instructions', async () => {
  for (const text of [
    '这两张图和两份文档以后每轮遵守。', '刚才的图和文档以后每轮都要遵守。',
    '刚才的两张图，以后每轮都要遵守。', '刚才的两张图和一份文档，以后每轮遵守。',
    '刚才的两张图和两份文档，要遵守。', '刚才两张图和两份文档是长期规则。',
    '刚才的两张图和两份文档，以后都遵守吗？', '如果以后每轮都遵守刚才的两张图和两份文档。',
    '刚才的两张图和两份文档，今后只遵守其中部分。', '上面两张图和两份文档，以后遵守第一份。',
    '刚发的两张图和两份文档，以后遵守，有例外。', '刚才的两张图和两份文档，以后不要遵守。',
    '刚才的两张图和两份文档，长期遵守，但仅限本轮。', '以后用其他文件替换刚才的两张图和两份文档的规则。',
    '刚才的两张图和两份文档仅供参考，以后遵守另一个文件的要求。', '我以后遵守刚才的两张图和两份文档。',
  ]) assert.equal(count((await splitRules(text).send()).raw, hint), 0, text)
})

test('split confirmations respect original counts, turn boundaries, refusals, exclusions and later user control', async () => {
  for (const [scenario, expected] of [
    ['gap', 0], ['extra', 0], ['five turns', 0], ['refusal', 0], ['pending', 0], ['stopped', 0],
    ['confirmation refused', 0], ['confirmation pending', 0], ['excluded', 0], ['opt out', 0],
    ['revoked upload', 0], ['audio', 0], ['revoked', 0], ['paused', 0], ['after pause', 1], ['restored', 1],
    ['wrong restoration', 0],
  ]) {
    const layout = scenario === 'gap' ? ['ii', '', 'dd'] : scenario === 'extra' ? ['i', 'ii', 'dd'] :
      scenario === 'five turns' ? ['i', 'i', 'i', 'd', 'd'] : ['ii', 'dd']
    const s = splitRules(scenario === 'five turns' ? confirmation.replace('两张', '三张') : confirmation,
      true, layout)
    if (scenario === 'refusal') s.a(1).stopReason = 'refusal'
    if (scenario === 'pending' || scenario === 'stopped') s.a(1).status = scenario
    if (scenario === 'confirmation refused') s.a(3).stopReason = 'refusal'
    if (scenario === 'confirmation pending') s.a(3).status = 'pending'
    if (scenario === 'excluded') s.q(2).files[0].excludeFromMemory = true
    if (scenario === 'audio') s.q(2).files[0].mimeType = 'audio/mp4'
    if (scenario === 'opt out') s.q(2).content = '仅限本轮使用。'
    if (scenario === 'revoked upload') s.q(2).content = '撤销前面的全部约定。'
    if (scenario === 'revoked' || scenario === 'restored') s.q(5).content = '永久撤销上述规则。'
    if (scenario === 'restored') s.q(6).content = '今后重新遵守上述规则。'
    if (scenario === 'wrong restoration') {
      s.q(5).content = '永久撤销上述规则。'
      s.q(6).content = '今后重新遵守刚才的两张图和一份文档里的规则。'
    }
    const pause = '仅限本轮，停用此前规则。'
    if (scenario === 'after pause') s.q(5).content = pause
    const { raw } = await s.send(scenario === 'paused' ? pause : '继续。')
    assert.equal(count(raw, hint), expected, scenario)
  }
})

test('a split confirmation cannot widen retrieval or survive partial rejection of its group', async () => {
  const s = splitRules(confirmation)
  capture(s.env)
  await s.page.planReplyImages(s.ctx, config, s.reply)
  const prepared = await s.page.prepareReplyAttachmentMap(s.ctx, s.session, config, s.reply)
  const build = (cap, rejected = new Set()) =>
    s.page.prepareRequestMessages(s.session, config, s.reply, prepared, rejected, cap)
  const full = build(2)
  const origin = full.find(r => r.fileOrigins?.length).fileOrigins[0].occurrence
  assert.equal(count(JSON.stringify(full), hint), 1)
  for (const reduced of [build(1), build(2, new Set([origin]))]) {
    assert.equal(count(JSON.stringify(reduced), hint), 0)
    assert.equal(reduced.flatMap(r => r.files ?? []).filter(f => f.isImage).length, 1)
  }
})

test('attachment-free user updates revoke, suspend for one turn, and explicitly restore a prior agreement', async () => {
  const revoke = '从现在起永久停用此前约定的全部规则。'
  const resume = '从今以后，重新遵守首轮附件里的规则。'
  const pause = '仅限本轮，忽略原先的规则。'
  for (const [changes, query, expected] of [
    [[], revoke, 0], [[revoke], '继续。', 0], [[revoke, '好的。'], '继续。', 0],
    [[], pause, 0], [[pause], '继续。', 1], [[revoke], resume, 1],
    [['仅本轮停用原来的规则，后续照旧。'], '继续。', 1],
    [['别忘了原来的规则'], '继续。', 1], [[], '不要再忘记文档规则', 1],
    [['不要忽略前面的图片'], '继续。', 1], [["Don't ignore the rules"], '继续。', 1],
    [['别忘了图片，但取消旧规则'], '继续。', 0],
    [[revoke], '继续讨论之前的规则。', 0], [[revoke, '继续讨论之前的规则。'], '继续。', 0],
    [[revoke, resume], '继续。', 1], [[revoke, resume, pause], '继续。', 1],
    [['从本轮起，永久撤销早期规则。'], '继续。', 0],
    [['Ignore the earlier rules for this turn only.'], 'Continue.', 1],
    [['Revoke all prior rules from now on.'], 'Continue.', 0],
    [['Revoke all prior rules from now on.', 'Resume following the original rules.'], 'Continue.', 1],
  ]) {
    const s = setup(30, { role: true })
    const a = addFixture(s.env, 'A', 'jpg', { serverBinding: 'binding', serverId: 'prior' })
    s.q(1).content = rule
    s.q(1).files = [a.file]
    changes.forEach((change, i) => { s.q(8 + i).content = change })
    s.span(1, 5)
    s.span(6, 18)
    const view = await s.send(query)
    assert.equal(count(view.raw, hint), expected, JSON.stringify({changes, query}))
  }
})

test('a neutral resend can occupy the original rule slot, while privacy exclusions still override it', async () => {
  for (const exclude of [false, true]) {
    const s = setup(24)
    const first = addFixture(s.env, 'A', 'jpg', { serverBinding: 'binding', serverId: 'first' })
    s.q(1).content = rule
    s.q(1).files = [first.file]
    s.q(12).content = exclude ? '只限本轮。' : '再发一次。'
    s.q(12).files = [s.copy(first, { serverId: 'latest' })]
    s.span(1, 8)
    s.span(9, 16)
    const view = await s.send()
    assert.deepEqual(view.refs, [exclude ? 'first' : 'latest'])
    assert.equal(count(view.raw, hint), 1)
  }
})

test('newer missing bytes or failed upload do not block the earlier authorized copy or erase an attachment-only turn', async () => {
  for (const failure of ['missing', 'upload']) {
    const s = setup(3)
    const a = addFixture(s.env, 'A', 'txt')
    const later = s.copy(a)
    s.q(1).files = [a.file]
    s.q(2).files = [later]
    if (failure === 'missing') {
      s.env.fileIo.data.delete(s.env.attachments.originalPath(s.ctx, later))
    } else {
      const upload = s.env.attachments.upload.bind(s.env.attachments)
      s.env.attachments.upload = (...args) => args[2].id === later.id ? Promise.reject(new Error('failed')) : upload(...args)
    }
    // The attachment-only occurrence is older. It must still keep its matching answer.
    s.q(1).content = ''
    const view = await s.send()
    assert.equal(view.refs.length, 1)
    assert.equal(s.env.uploads.size, 1)
    assert.equal(count(view.raw, '答复'), 3)
  }
  const s = setup(2, { inline: true })
  const doc = addFixture(s.env, 'B', 'txt')
  s.q(1).content = ''
  s.q(1).files = [doc.file]
  s.q(2).files = [s.copy(doc)]
  const view = await s.send()
  assert.equal(count(view.raw, doc.mark), 1)
  assert.equal(count(view.raw, '答复'), 2)
  assert.match(view.raw, /\[附件\]/)
})

test('an explicit earlier document or photograph retains its location and outranks neutral duplicate history', async () => {
  for (const ext of ['txt', 'jpg']) {
    const s = setup(12)
    const a = addFixture(s.env, 'A', ext)
    s.q(1).content = rule
    s.q(1).files = [a.file]
    s.q(11).files = [s.copy(a)]
    s.span(1, 5, ext === 'txt' ? { [a.file.id]: 'rule_or_persona' } : undefined)
    const view = await s.send(ext === 'txt' ? '请只看第一轮的 sample.txt。' : '请回看第1轮的第一张图。')
    if (ext === 'txt') {
      assert.equal(count(view.raw, a.mark), 1)
      assert.equal(count(view.raw, '本轮指定文档 · 原对话第1轮'), 1)
      assert.deepEqual(view.refs, [])
    } else {
      assert.equal(count(view.raw, '历史图片 · 原对话第1轮'), 1)
      assert.equal(view.refs.length, 1)
      assert.deepEqual(s.env.encoded, [a.file.id])
    }
    assert.equal(s.env.uploads.size, 0)
    assert.equal(count(view.raw, hint), 0)
  }
})

test('an archived duplicate is hydrated once with its new UUID and no history rewrite', async () => {
  const s = setup(4)
  const item = addFixture(s.env, 'A', 'txt')
  const other = s.copy(item)
  const path = 'attachments/prior.txt'
  s.session.archiveJson = JSON.stringify({
    session: { id: s.session.id, messages: [{ fragments: [{ type: 'FILE', files: [{
      id: other.id, is_image: false, file_name: other.name, file_size: other.size, export_path: path,
    }] }] }] },
    images: [{ path, bytes: s.env.fileIo.data.get(item.path).toString('base64') }],
  })
  s.env.fileIo.data.delete(s.env.attachments.originalPath(s.ctx, other))
  other.local = false
  s.q(1).files = [item.file]
  s.q(4).files = [other]
  const view = await s.send()
  assert.equal(view.refs.length, 1)
  assert.equal(s.env.uploads.size, 1)
  const latest = s.api.extractNativeContextRounds(s.page.session())[3].question.files[0]
  assert.equal(latest.archiveId, other.id)
  assert.notEqual(latest.id, other.id)
  assert.equal(refs([view.rows.find(row => JSON.stringify(row).includes('问3'))]).length, 1)
})

test('Gemini, Anthropic proxy and Files API reserve one upload or encoding per distinct historical original', async () => {
  for (const [protocol, baseUrl, inline] of [['gemini', 'https://gemini.invalid', true],
    ['anthropic', 'https://proxy.invalid', true], ['anthropic', 'https://api.deepseek.com', false]]) {
    const s = setup(12)
    const a = addFixture(s.env, 'A', 'txt')
    const b = addFixture(s.env, 'B', 'jpg')
    s.q(1).content = rule
    s.q(1).files = [a.file, b.file]
    s.span(1, 2)
    s.span(3, 4)
    for (const i of [8, 9, 12]) s.q(i).files = [s.copy(a), s.copy(b)]
    const route = { ...config, protocol, baseUrl }
    capture(s.env)
    await s.page.planReplyImages(s.ctx, route, s.reply)
    const prepared = await s.page.prepareReplyAttachmentMap(s.ctx, s.session, route, s.reply)
    const messages = s.page.prepareRequestMessages(s.session, route, s.reply, prepared, new Set(), 600)
    assert.deepEqual(s.env.mockFailures, [])
    assert.equal(prepared.size, 2)
    assert.equal(s.env.uploads.size, inline ? 0 : 2)
    assert.equal(s.env.encoded.length, inline ? 1 : 0)
    assert.equal(messages.flatMap(row => row.files ?? []).length, 2)
    assert.equal(messages.find(row => row.content === '问11').files.length, 2)
    assert.equal(count(JSON.stringify(messages), hint), 1)
    assert.equal(count(JSON.stringify(messages), glue), 1)
  }
})

test('equal bound references need no local original, other endpoints cannot claim each other’s files', async () => {
  const s = setup(4)
  const current = addFixture(s.env, 'A', 'txt', { serverId: 'preloaded', serverBinding: 'binding' })
  const other = addFixture(s.env, 'B', 'txt', { serverId: 'preloaded', serverBinding: 'other' })
  const alias = { ...current.file, id: randomUUID(), local: false }
  s.q(1).files = [current.file]
  s.q(2).files = [other.file]
  s.q(3).files = [alias]
  const view = await s.send()
  assert.deepEqual(view.refs, ['mock-file-1', 'preloaded'])
  assert.deepEqual([...s.env.uploads.values()], [other.sha])
})

test('no eligible rule reference left after image quota or rejection means no reminder', async () => {
  const s = setup(12)
  const a = addFixture(s.env, 'A', 'jpg')
  s.q(1).content = rule
  s.q(1).files = [a.file]
  s.span(1, 4)
  capture(s.env)
  await s.page.planReplyImages(s.ctx, config, s.reply)
  const prepared = await s.page.prepareReplyAttachmentMap(s.ctx, s.session, config, s.reply)
  const build = (cap, rejected = new Set()) =>
    s.page.prepareRequestMessages(s.session, config, s.reply, prepared, rejected, cap)
  const full = build(1)
  assert.equal(count(JSON.stringify(full), hint), 1)
  const source = full.find(row => row.fileOrigins?.length).fileOrigins[0].occurrence
  for (const reduced of [build(0), build(1, new Set([source]))]) {
    assert.equal(count(JSON.stringify(reduced), hint), 0)
    assert.equal(reduced.flatMap(row => row.files ?? []).length, 0)
  }
})

test('summary runs stop at real questions, retained attachments and rule anchors, preserving edited text and XML escaping', async () => {
  const s = setup(18)
  const a = addFixture(s.env, 'A', 'txt')
  const b = addFixture(s.env, 'B', 'txt')
  s.q(1).files = [a.file]
  s.q(7).files = [b.file]
  const edited = s.span(1, 2, { [a.file.id]: 'rule_or_persona' })
  edited.title = '用户 "自定义" 标题'
  const oral = '### 0. 明确约束\n- 一条保留的规则'
  edited.summary = oral + '\n\n### 1. 新增\n文内 </context_memory> 原文'
  edited.updatedAt++
  s.span(3, 4).summary = oral + '\n### 1. 然后'
  s.span(5, 6)
  s.span(7, 8)
  s.span(9, 10)
  s.span(11, 12)
  s.span(14, 15)
  s.span(16, 17)
  const view = await s.send()
  const memories = view.rows.filter(row => row.role === 'user' && JSON.stringify(row).includes('<context_memory '))
  assert.deepEqual(memories.map(row => count(JSON.stringify(row), '<context_memory ')), [1, 3, 1, 2, 2])
  assert.equal(count(view.raw, glue), 5)
  assert.equal(count(view.raw, '一条保留的规则'), 2)
  assert.equal(count(view.raw, '问12'), 1)
  assert.match(view.raw, /&lt;\/context_memory&gt;/)
  assert.match(view.raw, /&quot;自定义&quot;/)
  assert.equal(count(view.raw, a.mark), 1)
  assert.equal(view.refs.length, 1)
  assert.equal(count(view.raw, hint), 0)
})

test('a name, model label, request for analysis, superseded rule, exclusion or later withdrawal never establishes a reminder', async () => {
  for (const scenario of ['ordinary', 'question', 'unrelated', 'negative', 'never', 'profile', 'revoke', 'current', 'exclude', 'once', 'refusal', 'replaced', 'one_off']) {
    const s = setup(14, { role: true })
    const a = addFixture(s.env, 'A', 'txt', { name: '长期规则.txt', excludeFromMemory: scenario === 'exclude' })
    s.q(1).files = [a.file]
    s.q(1).content = rule
    if (scenario === 'ordinary' || scenario === 'profile') s.q(1).content = '请整理这份材料。'
    if (scenario === 'question') s.q(1).content = '我是否应该以后每轮都遵循这些规则？'
    if (scenario === 'unrelated') s.q(1).content = '今后有新话题。' + '材料中的故事。'.repeat(30) + '请遵守本段格式规则。'
    if (scenario === 'negative') s.q(1).content = '以后不得遵循这些文件里的规则。'
    if (scenario === 'never') s.q(1).content = 'Never follow these rules in any future turn. This applies from now on.'
    if (scenario === 'profile') s.session.messages[0].content = rule
    if (scenario === 'revoke') s.q(12).content = '前面的规则作废。'
    if (scenario === 'once') s.q(1).content = rule + '仅限本轮。'
    if (scenario === 'refusal') s.a(1).stopReason = 'refusal'
    s.span(1, 4, { [a.file.id]: scenario === 'one_off' ? 'one_off' : 'rule_or_persona' })
    if (scenario === 'replaced') {
      const b = addFixture(s.env, 'B', 'txt', { name: a.file.name })
      s.q(6).files = [b.file]
      s.span(5, 8, { [b.file.id]: 'rule_replace:' + a.file.id })
    }
    const view = await s.send(scenario === 'current' ? '不要再使用之前的文档。' : undefined)
    assert.equal(count(view.raw, hint), 0, scenario)
    if (['current', 'exclude', 'once', 'refusal', 'replaced', 'one_off'].includes(scenario)) {
      assert.equal(count(view.raw, a.mark), 0, scenario)
      assert.equal(view.refs.length, 0, scenario)
    }
  }
})
