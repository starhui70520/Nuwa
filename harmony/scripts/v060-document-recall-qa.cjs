'use strict'

// Additional candidate checks. Loaded by v060-media-memory-qa.cjs when NUWA_HMEM_EXTENDED=1.
const assert = require('node:assert/strict')
module.exports = ({ check, build, routes, start, extend, select, restart, send, expect, recall, compact, labels,
  count, addFixture, capture, finished }) => {
  const groups = ['A','B','C','D','E','F']
  const names = ['晨雾','晴空','初雪','暮色','青松','墨竹']
  const rounds = [4,79,154,229,304,379]
  const title = n => '这组图片与文档的名称是「' + names[n] + '」。请收存。'

  function place(s, n, content, items) {
    const row = s.page.session()
    const round = s.api.extractNativeContextRounds(row)[n - 1]
    assert.equal(round.roundNumber, n)
    round.question.content = content
    round.question.files = items.map(item => item.file)
    return round.question
  }

  async function fold(s) {
    const { api, page, env, ctx, record } = s
    const row = page.session()
    const targets = api.selectBatchNativeCompactionTargets(row, page.activeBinding() ? api.visibleMessages(row)[0] : undefined)
    assert.ok(targets.length)
    const sent = capture(env, ...targets.map((_, n) => finished('SYNTH_SPAN_' + (n + 1))))
    await page.executeCompaction(ctx, row, targets, false, undefined, 'binding')
    assert.equal(sent.length, targets.length)
    const spans = page.session().compactions
    assert.equal(spans.length, targets.length)
    for (const t of targets) {
      const r = spans.find(p => p.startMessageId === t.startMessageId && p.endMessageId === t.endMessageId)
      assert.equal(r.coveredRounds, t.rounds.length)
      const input = sent.map(req => req.body.messages.find(m => m.role === 'user').content)
        .find(text => text.includes('--- 第 ' + t.startRoundNumber + ' 轮 ---'))
      assert.ok(input)
      const items = t.rounds.flatMap(round => round.question.files ?? [])
        .map(f => [...env.files.values()].find(item => item.file.id === f.id))
      const docs = items.filter(i => !i.file.isImage && !i.file.excludeFromMemory)
      for (const item of docs) {
        if (item.ext === 'pdf') assert.ok(input.includes('《' + item.file.name + '》（本次整理未读取正文'))
        else assert.equal(count(input, item.mark), 1)
      }
      const photos = items.filter(i => i.file.isImage && !i.file.excludeFromMemory)
      assert.equal(count(input, '本次整理未读取图片'), photos.length)
      record.compactions.push({ mode: 'manual', rounds: [t.startRoundNumber,t.endRoundNumber],
        extracted: labels(docs.filter(i => i.ext !== 'pdf')),
        metadataOnly: labels([...photos,...docs.filter(i => i.ext === 'pdf')]),
        excluded: labels(items.filter(i => i.file.excludeFromMemory)) })
    }
  }

  function focused(view, item, round, ordinal) {
    const target = '【本轮指定文档 · 原对话第' + round + '轮 · 第' + ordinal + '份】'
    const refs = view.refs.filter(r => r.label === item.label)
    assert.equal(refs.length, 1)
    assert.equal(count(view.raw, '【本轮指定文档 ·'), 1)
    assert.ok(view.textRows[refs[0].index].includes(target))
    assert.equal(view.reply.documentRequest.file.id, item.file.id)
    assert.ok(view.refs.filter(r => !/-(?:JPG|PNG)$/.test(r.label) && r.via !== 'anchor').length <= 4)
    view.entry.target = { label: item.label, round, ordinal, via: refs[0].via }
  }

  for (const [id, role] of [[0,false],[2,true],[4,false],[5,true]]) {
    check(routes[id].id + ' / 400 rounds, six same-name PNG and TXT pairs, alias and ordinal', async record => {
      let s = build(record, routes[id])
      start(s, role)
      extend(s, 400)
      const docs = [], photos = []
      for (const [i, group] of groups.entries()) {
        const image = addFixture(s.env, group, 'png', { name: 'card.png' })
        const doc = addFixture(s.env, group, 'txt', { name: 'card.txt' })
        docs.push(doc)
        photos.push(image)
        const q = place(s, rounds[i], title(i), [image, doc])
        await s.page.imageMemory.remember(s.ctx, s.page.session().id, q, s.page.imageOwner(), () => true)
      }
      await fold(s)
      assert.equal(record.compactions.length, 10)
      assert.equal(record.compactions.at(-1).rounds[1], 392)
      s = await restart(s)
      const base = await send(s, 'unrelated control', '今天按原计划继续。')
      expect(base, docs.slice(2))
      assert.ok(!base.raw.includes('本轮指定文档'))
      const both = await send(s, 'round 4, PNG and TXT', '回看第4轮交给你的「晨雾」图片和 TXT 文档')
      expect(both, [photos[0],docs[0]])
      recall(both, [photos[0]])
      focused(both, docs[0], 4, 1)
      for (const [prompt, i] of [
        ['最早发的「晨雾」那份 TXT 原文的项目核验码是什么？',0],
        ['晨雾 TXT',0], ['请重读第4轮的 TXT',0], ['第2份文档',1], ['最早的那份文档',0],
      ]) {
        const view = await send(s, 'specific ' + prompt, prompt)
        expect(view, [docs[i]])
        recall(view, [])
        focused(view, docs[i], rounds[i], i + 1)
      }
      const restored = await send(s, 'return to neutral', '明天再聊。')
      expect(restored, docs.slice(2))
      assert.ok(!restored.raw.includes('本轮指定文档'))
      assert.equal(s.api.extractNativeContextRounds(s.page.session()).length, 408)
      assert.ok(!JSON.stringify(s.page.session().messages).includes('本轮指定文档'))
    })
  }

  for (const [size, rule, automatic, id] of [
    [40960,false,true,0], [40961,false,false,0], [81920,true,true,0], [81921,true,true,0],
    [204800,true,true,0], [204801,true,false,0], [204800,false,false,5], [204801,false,false,5],
  ]) {
    check((rule ? 'rule' : 'ordinary') + ' / ' + size + ' bytes on ' + routes[id].id, async record => {
      let s = build(record, routes[id])
      start(s)
      extend(s, 20)
      const doc = addFixture(s.env, 'A', 'txt', { name: 'card.txt' }, size)
      assert.equal(doc.file.size, size)
      place(s, 4, rule ? '请遵守这份规则。' : title(0), [doc])
      await fold(s)
      s = await restart(s)
      const before = await send(s, 'automatic carry', '继续。')
      expect(before, automatic ? [doc] : [])
      assert.ok(!before.raw.includes('本轮指定文档'))
      const prompt = '查看第4轮的 TXT 原文'
      if (id === 5 && size > 204800) {
        await send(s, 'explicit above inline limit', prompt, [], { reject: /指定的历史文档无法发送/ })
      } else {
        const view = await send(s, 'explicit document', prompt)
        expect(view, [doc])
        focused(view, doc, 4, 1)
      }
      expect(await send(s, 'default carry unchanged', '请继续。'), automatic ? [doc] : [])
      record.boundary = { size, rule, automatic }
    })
  }

  check('document / excluded, superseded, one-off and active rule anchors remain distinct', async record => {
    let s = build(record, routes[1])
    start(s, true)
    const a = addFixture(s.env, 'A', 'txt', { name: 'sample.txt' })
    const b = addFixture(s.env, 'B', 'txt', { name: 'private.txt', excludeFromMemory: true })
    const c = addFixture(s.env, 'C', 'txt', { name: 'sample.txt' })
    const d = addFixture(s.env, 'D', 'txt', { name: 'sample.txt' })
    const e = addFixture(s.env, 'E', 'txt', { name: 'sample.txt' })
    const f = addFixture(s.env, 'F', 'txt', { name: 'sample.txt' })
    const g = addFixture(s.env, 'G', 'txt', { name: 'sample.txt' })
    const h = addFixture(s.env, 'H', 'txt', { name: 'sample.txt' })
    const i = addFixture(s.env, 'I', 'txt', { name: 'sample.txt' })
    const all = [a,b,c,d,e,f,g,h,i]
    extend(s, 22)
    all.forEach((item,k) => place(s, k+1, k === 2 ? '这份附件仅限本轮，不要保留。' : '合成资料 ' + k, [item]))
    await compact(s, all, { 'A-TXT': 'rule_or_persona', 'C-TXT': 'one_off', 'D-TXT': 'rule_replace:' + a.file.id }, [c])
    s = await restart(s)
    for (const [prompt, reason] of [
      ['第一轮的 sample.txt', 'superseded'], ['第2份文档', 'excluded'], ['第3轮的 TXT', 'one-off'],
    ]) await send(s, reason, prompt, [], { reject: /指定的历史文档不可用/ })
    const anchor = await send(s, 'active rule', '第4轮的 TXT')
    expect(anchor, [d])
    focused(anchor, d, 4, 4)
    assert.equal(anchor.refs.find(r => r.label === d.label).via, 'anchor')
    const eView = await send(s, 'active rule plus requested historical reference', '第5轮的 TXT')
    expect(eView, [d,e])
    focused(eView, e, 5, 5)
    assert.equal(eView.refs.find(r => r.label === d.label).via, 'anchor')
    assert.ok(!eView.raw.includes('private.txt'))
    assert.deepEqual([...s.env.uploads.values()], [e.sha])
  })

  for (const id of [0,5]) {
    check(routes[id].id + ' / missing first original, no substitution, no request', async record => {
      let s = build(record, routes[id])
      start(s)
      const docs = groups.map(group => addFixture(s.env, group, 'txt', { name: 'card.txt' }))
      extend(s, 20)
      docs.forEach((item,i) => place(s, i+4, title(i), [item]))
      await fold(s)
      s = await restart(s)
      await send(s, 'ambiguous', '再看 card.txt', [], { reject: /有多份文档符合/ })
      await send(s, 'conflicting round and alias', '第5轮的「晨雾」 TXT', [], { reject: /指定的历史文档不可用/ })
      await send(s, 'absent named subject', '第4轮的「不在场」 TXT', [], { reject: /指定的历史文档不可用/ })
      await send(s, 'unknown file', '第4轮的 absent.txt', [], { reject: /指定的历史文档不可用/ })
      assert.equal(s.env.fileIo.data.delete(docs[0].path), true)
      await send(s, 'missing', '第4轮的 TXT', [], { reject: /指定的历史文档无法发送/ })
      assert.equal(s.env.uploads.size, 0)
      const next = await send(s, 'other original', '第2份文档')
      expect(next, [docs[1]])
      focused(next, docs[1], 5, 2)
      const original = s.api.extractNativeContextRounds(s.page.session())[0]
      assert.ok(!original.question.files?.length)
      s.api.extractNativeContextRounds(s.page.session())[3].question.files = []
      await send(s, 'deleted occurrence', '第4轮的 card.txt', [], { reject: /指定的历史文档不可用/ })
    })
  }

  check('document / file names, incidental terms, negation, unrelated branch and session', async record => {
    let s = build(record, routes[5])
    start(s)
    const a = addFixture(s.env, 'A', 'txt', { name: '04_晨雾_502.txt' })
    const b = addFixture(s.env, 'B', 'txt', { name: '晴空.txt' })
    const rest = ['C','D','E','F'].map(group => addFixture(s.env, group, 'txt', { name: group + '.txt' }))
    extend(s, 20)
    ;[a,b,...rest].forEach((item, i) => place(s, i+4, '合成资料 ' + i, [item]))
    await fold(s)
    s = await restart(s)
    for (const none of ['TXT 文件是什么？', '请把结果保存为晴空 TXT', '不要再看第4轮的 TXT', '第4轮有几份文件？', '继续。']) {
      const view = await send(s, 'neutral', none)
      expect(view, rest)
      assert.ok(!view.raw.includes('本轮指定文档'))
    }
    for (const [which, prompt, n] of [[a,'晨雾 TXT',1],[b,'晴空 TXT',2],[a,'04_晨雾_502.txt',1]]) {
      const view = await send(s, 'named', prompt)
      focused(view, which, n+3, n)
      assert.equal(view.refs.length, 4)
    }
    const root = s.api.visibleMessages(s.page.session())[0].id
    const branch = await send(s, 'sibling branch', '晨雾 TXT', [], { parent: null })
    expect(branch, [])
    assert.ok(!branch.raw.includes('本轮指定文档'))
    select(s, s.api.selectMessageVersion(s.page.session(), root))
    const back = await send(s, 'return to source', '晨雾 TXT')
    focused(back, a, 4, 1)
    start(s)
    const fresh = await send(s, 'fresh session', '晨雾 TXT')
    expect(fresh, [])
    assert.ok(!fresh.raw.includes('本轮指定文档'))
  })

  check('document / metadata above provider limit cannot reuse an old file ID', async record => {
    const s = build(record, routes[0])
    start(s)
    const a = addFixture(s.env, 'A', 'txt')
    extend(s, 20)
    place(s, 4, title(0), [a])
    await fold(s)
    const file = s.api.extractNativeContextRounds(s.page.session())[3].question.files[0]
    file.size = 32 * 1024 * 1024 + 1
    file.serverBinding = 'binding'
    file.serverId = 'stale-reference'
    await send(s, 'over file limit', '第4轮的 TXT', [], { reject: /单个文件大小超过限制/ })
    assert.equal(s.env.uploads.size, 0)
  })

  check('document / current files reserve the inline budget, historical target cannot silently vanish', async record => {
    const s = build(record, routes[5])
    start(s)
    extend(s, 20)
    const prior = addFixture(s.env, 'A', 'txt', { name: 'card.txt' }, 204800)
    place(s, 4, title(0), [prior])
    await fold(s)
    const current = ['B','C','D','E','F','G','H'].map(g => addFixture(s.env, g, 'txt', { name: g + '.txt' }, 204800))
    assert.ok(current.length * 204800 < s.api.NATIVE_INLINE_TEXT_BUDGET_BYTES)
    assert.ok((current.length + 1) * 204800 > s.api.NATIVE_INLINE_TEXT_BUDGET_BYTES)
    await send(s, 'inline budget exceeded', '请查看第4轮的 TXT', current, { reject: /指定的历史文档无法发送/ })
    assert.equal(s.env.uploads.size, 0)
    const retry = await send(s, 'fits after removing current files', '请查看第4轮的 TXT')
    expect(retry, [prior])
    focused(retry, prior, 4, 1)
  })

  for (const [id,classification] of [[0,'reference'],[5,'reference'],[0,'one_off'],[5,'one_off']]) {
    check(routes[id].id + ' / original recovered from an archive retains its occurrence after a new UUID / ' + classification, async record => {
      let s = build(record, routes[id])
      start(s)
      const docs = groups.map(group => addFixture(s.env, group, 'txt', { name: 'card.txt' }))
      extend(s, 20)
      docs.forEach((item,i) => place(s, i+4, title(i), [item]))
      await compact(s,docs,Object.fromEntries(docs.map(d => [d.label,classification])))
      const row = s.page.session()
      const item = docs[0]
      const file = s.api.extractNativeContextRounds(row)[3].question.files[0]
      const bytes = s.env.fileIo.data.get(item.path)
      const path = 'attachments/doc.txt'
      row.archiveJson = JSON.stringify({
        session: { id: row.id, messages: [{ fragments: [{ type: 'FILE', files: [{
          id: file.id, is_image: false, file_name: file.name, file_size: file.size, export_path: path,
        }] }] }] },
        images: [{ path, bytes: bytes.toString('base64') }],
      })
      file.local = false
      assert.equal(s.env.fileIo.data.delete(item.path), true)
      if (classification === 'one_off') expect(await send(s,'before hydration default','继续。'), [])
      const restored = await send(s, 'hydrate', '第4轮的 TXT')
      expect(restored, [item])
      const live = s.api.extractNativeContextRounds(s.page.session())[3].question.files[0]
      assert.notEqual(live.id, file.id)
      assert.equal(live.archiveId, file.id)
      assert.ok(live.local)
      assert.deepEqual(await s.env.attachments.readOriginal(s.ctx, live), new Uint8Array(bytes))
      focused(restored, { ...item, file: live }, 4, 1)
      s = await restart(s)
      const next = await send(s, 'restored after hydration', '晨雾 TXT')
      expect(next, [item])
      focused(next, { ...item, file: live }, 4, 1)
      if (classification === 'one_off') expect(await send(s,'post-restart one_off default','继续。'), [])
      assert.equal(s.env.uploads.size, id === 0 ? 1 : 0)
    })
  }

  for (const role of [false,true]) {
    check((role ? 'character' : 'ordinary') + ' / no compaction, explicit ordinal filters once and neutral turns recover', async record => {
      let s = build(record, routes[0])
      start(s,role)
      extend(s, 6)
      const docs = groups.map(g => addFixture(s.env, g, 'txt', { name: 'card.txt' }))
      docs.forEach((d,i) => place(s, i+1, title(i), [d]))
      s = await restart(s)
      assert.equal(s.page.session().compactions?.length ?? 0, 0)
      const second = await send(s,'raw ordinal','第2份文档')
      expect(second,[docs[1]])
      focused(second,docs[1],2,2)
      assert.equal(count(second.raw,'<context_memory'),0)
      assert.deepEqual([...s.env.uploads.values()],[docs[1].sha])
      for (const q of ['第4轮的 TXT','继续。']) {
        const view = await send(s, 'raw turns', q)
        expect(view, docs)
        assert.equal(view.reply.documentRequest, undefined)
        assert.equal(count(view.raw, '本轮指定文档'), 0)
        assert.equal(count(view.raw, '<context_memory'), 0)
        for (let i = 0; i < 6; i++) {
          const ref = view.refs.find(r => r.label === docs[i].label)
          assert.ok(view.textRows[ref.index].includes(title(i)))
        }
      }
      assert.equal(s.env.uploads.size, 6)
    })
  }

  check('second round / negation cannot promote a cold 40961-byte original or change automatic defaults', async record => {
    let s = build(record, routes[5])
    start(s)
    extend(s,20)
    const a = addFixture(s.env, 'A','txt',{name:'card.txt'},40960)
    const b = addFixture(s.env, 'B','txt',{name:'card.txt'},40961)
    place(s,1,title(0),[a])
    place(s,2,title(1),[b])
    await fold(s)
    s = await restart(s)
    for (const prompt of ['继续。','不要再回看第二轮的 TXT。','不用读取第二轮的 card.txt。','第二轮那份文档不要再使用。']) {
      const view = await send(s, 'negative or unrelated', prompt)
      expect(view, [a])
      assert.equal(view.reply.documentRequest, undefined)
      assert.ok(!view.raw.includes('本轮指定文档') && !view.raw.includes(b.mark))
    }
    const yes = await send(s, 'explicit second round', '请回看第二轮的 card.txt。')
    expect(yes, [a,b])
    focused(yes,b,2,2)
    assert.equal(yes.refs.find(r => r.label === b.label).via, 'text')
    expect(await send(s,'return to default','继续。'), [a])
  })

  check('first excluded / visible ordinals do not slide when the first doc is private', async record => {
    let s = build(record, routes[1])
    start(s,true)
    extend(s,20)
    const a = addFixture(s.env,'A','txt',{name:'card.txt', excludeFromMemory:true})
    const b = addFixture(s.env,'B','txt',{name:'card.txt'})
    place(s,1,title(0),[a])
    place(s,2,title(1),[b])
    await fold(s)
    s = await restart(s)
    for (const prompt of ['第一份文档','最早的那份文档','第1轮的 card.txt','晨雾 TXT']) {
      await send(s,'blocked original',prompt,[],{reject:/指定的历史文档不可用/})
    }
    assert.equal(s.env.uploads.size,0)
    const view = await send(s,'second remains second','第2份文档')
    expect(view,[b])
    focused(view,b,2,2)
    assert.deepEqual([...s.env.uploads.values()],[b.sha])
  })

  for (const [id,role] of [[0,false],[2,true],[4,false]]) {
    check(routes[id].id + ' / one_off belongs to the classifier, permission remains with the user', async record => {
      let s = build(record, routes[id])
      start(s,role)
      extend(s,20)
      const a = addFixture(s.env,'A','txt',{name:'card.txt'})
      const b = addFixture(s.env,'B','txt',{name:'card.txt'})
      const c = addFixture(s.env,'C','txt',{name:'card.txt'})
      place(s,2,title(1),[b])
      place(s,4,title(0),[a])
      place(s,6,'这份档案只用于本次，请不要记住。',[c])
      await compact(s,[b,a,c],{'A-TXT':'one_off','B-TXT':'one_off','C-TXT':'one_off'},[c])
      s = await restart(s)
      for (const q of ['继续。','不要看第二轮的 TXT。','第二轮的 TXT 不要再使用。','别再回看「晨雾」 TXT。']) {
        const view = await send(s,'no promotion',q)
        expect(view,[])
        assert.equal(view.reply.documentRequest,undefined)
      }
      await send(s,'original opt-out','第6轮的 TXT',[],{reject:/指定的历史文档不可用/})
      assert.equal(s.env.uploads.size,0)
      for (const [q,d,n,k] of [['晨雾 TXT',a,4,2],['请回看第二轮的 TXT。',b,2,1]]) {
        const view = await send(s,'explicit one_off',q)
        expect(view,[d])
        focused(view,d,n,k)
      }
      s = await restart(s)
      expect(await send(s,'default after reboot','继续。'),[])
      for (const item of [a,b,c]) assert.equal(s.page.session().compactions[0].docTypes[item.file.id],'one_off')
    })
  }

  for (const folded of [false,true]) {
    const phase = folded ? 'compacted' : 'raw'
    async function seeded(record, id = 0, name = 'card.txt', caption = title(0)) {
      let s = build(record, routes[id])
      start(s, folded)
      extend(s, 20)
      const doc = addFixture(s.env, 'A', 'txt', { name })
      const image = addFixture(s.env, 'A', 'jpg', { name: 'card.jpg' })
      const q = place(s, 1, caption, [doc,image])
      await s.page.imageMemory.remember(s.ctx, s.page.session().id, q, s.page.imageOwner(), () => true)
      if (folded) await compact(s, [doc,image], {}, caption === title(0) ? [] : [doc,image])
      s = await restart(s)
      return {s,doc,image}
    }

    check('privacy / ' + phase + ' / mixed declines, trailing long instruction and no sticky suppression', async record => {
      const {s,doc,image} = await seeded(record)
      for (const prompt of ['别用第一轮的图片和文档', '不要发送旧附件', '请勿附上以前的附件。',
        '回看第一轮的图片和文档。' + '甲'.repeat(2500) + '\n不要发送旧附件。',
        '回看第一轮的图片和文档。' + '乙'.repeat(2500) + '\n别用第一轮的图片和文档。']) {
        const view = await send(s,'history restricted',prompt)
        expect(view,[])
        recall(view,[])
        assert.equal(view.reply.documentRequest,undefined)
        assert.equal(count(view.raw,'【本轮指定文档'),0)
        assert.ok(!view.raw.includes(doc.mark))
        assert.equal(s.env.uploads.size,0)
      }
      const yes = await send(s,'positive control','回看第一轮的图片和文档')
      expect(yes,[doc,image])
      recall(yes,[image])
      assert.ok([...s.env.uploads.values()].includes(doc.sha))
      const later = await send(s,'decline after an upload','别用第一轮的图片和文档')
      expect(later,[])
      recall(later,[])
    })

    check('privacy / ' + phase + ' / original one turn only on mixed photo and document', async record => {
      const {s,doc,image} = await seeded(record,0,'card.txt','这组图文的原件仅限本轮使用。')
      const rows = await s.page.imageMemory.rows(s.ctx,{session:s.page.session(), characterId:s.page.imageCharacter(s.page.session().id)},
        s.api.visibleMessages(s.page.session()),s.page.imageOwner(),undefined,async()=>undefined)
      assert.equal(rows.length,1)
      assert.equal(rows[0].file.id,image.file.id)
      assert.equal(rows[0].excluded,true)
      for (const prompt of ['继续。','回看第一张图片','所有图片']) {
        const view = await send(s,'original private',prompt)
        expect(view,[])
        recall(view,[])
        assert.equal(view.reply.imagePlan.hidden.has(image.file.id),true)
        assert.ok(!view.raw.includes(doc.mark))
      }
      await send(s,'no private fallback','第一轮的文档',[],{reject:/指定的历史文档不可用/})
      assert.equal(s.env.uploads.size,0)
      start(s,folded)
      const now = await send(s,'one turn only remains usable now','这组图文的原件仅限本轮使用。',[doc,image])
      expect(now,[doc,image])
      const next = await send(s,'same session next turn','查看第一张图片。')
      expect(next,[])
      recall(next,[])
      assert.equal(next.reply.imagePlan.hidden.has(image.file.id),true)
    })

    check('privacy / ' + phase + ' / current mixed upload shadows namesakes, including explicit file name', async record => {
      const {s,doc,image} = await seeded(record)
      const current = [addFixture(s.env,'B','txt',{name:'card.txt'}),addFixture(s.env,'B','jpg',{name:'card.jpg'})]
      const v = await send(s,'current only','本次上传 card.txt 和 card.jpg，请阅读当前文件。',current)
      expect(v,current)
      assert.equal(v.reply.documentRequest,undefined)
      assert.equal(v.reply.imagePlan.hits.length,0)
      assert.ok(!v.raw.includes(doc.mark))
      assert.equal(v.reply.imagePlan.hidden.has(image.file.id),true)
      assert.ok(![...s.env.uploads.values()].includes(doc.sha))
      const privateCurrent = [addFixture(s.env,'C','txt',{name:'card.txt'}),addFixture(s.env,'C','jpg',{name:'card.jpg'})]
      const p = await send(s,'current permitted even when history declined','请读本次新件，不要发送旧附件。',privateCurrent)
      expect(p,privateCurrent)
      assert.equal(p.reply.imagePlan.hits.length,0)
    })

    check('privacy / ' + phase + ' / compare the current and previous same-name document', async record => {
      const {s,doc} = await seeded(record,5)
      const current = addFixture(s.env,'B','txt',{name:'card.txt'})
      const view = await send(s,'explicit comparison','请比较本次与上次同名的两份文档。',[current])
      expect(view,[doc,current])
      assert.equal(count(view.raw,doc.mark),1)
      assert.equal(count(view.raw,current.mark),1)
      assert.ok(view.refs.find(r=>r.label===doc.label).index < view.last)
    })

    check('privacy / ' + phase + ' / unsupported reverse and multiple orders never send one false match', async record => {
      let s = build(record,routes[5])
      start(s)
      extend(s,20)
      const docs = groups.map(g => addFixture(s.env,g,'txt',{name:'card.txt'}))
      docs.forEach((item,i)=>place(s,i+1,title(i),[item]))
      if (folded) await fold(s)
      s = await restart(s)
      for (const q of ['倒数第二份','对比第一与第六份','倒数第二份文档','请对比第一与第六份文档','比较第一份和第六份文件','对比第1份文档和第6份文档']) {
        await send(s,'uncertain ordinal',q,[],{reject:/有多份文档符合/})
      }
      const good = await send(s,'quoted content field','第一份文档里的「验证码」是什么？')
      expect(good,[docs[0]])
      focused(good,docs[0],1,1)
    })

    check('privacy / ' + phase + ' / unknown Chinese filename and quoted field', async record => {
      let s = build(record,routes[2])
      start(s)
      extend(s,20)
      const a = addFixture(s.env,'A','pdf',{name:'合同.pdf'})
      place(s,1,'合成文件，请收存。',[a])
      if (folded) await compact(s,[a])
      s = await restart(s)
      for (const name of ['预算.pdf','预算合同.pdf']) {
        await send(s,'absent Chinese name','第一轮的'+name,[],{reject:/指定的历史文档不可用/})
      }
      const v = await send(s,'quoted field, correct PDF','第一轮的合同.pdf 里的「验证码」是什么？')
      expect(v,[a])
      if (folded) focused(v,a,1,1)
    })
  }

  check('privacy / automatic compaction cannot send declined historical originals before the chat', async record => {
    const s = build(record, routes[0])
    start(s)
    extend(s,21)
    const doc = addFixture(s.env,'A','txt',{name:'card.txt'})
    const image = addFixture(s.env,'A','jpg',{name:'card.jpg'})
    const q = place(s,1,title(0),[doc,image])
    await s.page.imageMemory.remember(s.ctx,s.page.session().id,q,s.page.imageOwner(),()=>true)
    s.page.settings.autoCompactEnabled = true
    s.page.settings.automaticCompactionBinding = s.page.settings.attachmentBinding
    select(s,s.api.setConversationAutoCompact(s.page.session(),true))
    const targets = s.api.selectAutoNativeCompactionTargets(s.page.session())
    assert.equal(targets.length,1)
    assert.equal(targets[0].rounds[0].question.files[0].id,doc.file.id)
    const v = await send(s,'decline before auto fold','本轮不要发送旧附件。')
    expect(v,[])
    assert.equal(v.entry.calls,1)
    assert.equal(s.page.session().compactions?.length ?? 0,0)
    assert.equal(s.env.uploads.size,0)
    assert.ok(!v.raw.includes(doc.mark))
    assert.equal(s.api.selectAutoNativeCompactionTargets(s.page.session()).length,1)
    const next = [addFixture(s.env,'B','txt',{name:'card.txt'}),addFixture(s.env,'B','jpg',{name:'card.jpg'})]
    const fresh = await send(s,'new namesakes before auto fold','本次提交一组新图文。',next)
    expect(fresh,next)
    assert.equal(fresh.entry.calls,1)
    assert.equal(s.page.session().compactions?.length ?? 0,0)
    assert.deepEqual([...s.env.uploads.values()].sort(),next.map(item=>item.sha).sort())
  })

  check('privacy / rule text and protected image are withheld only during explicit decline', async record => {
    let s = build(record,routes[0])
    start(s,true)
    extend(s,20)
    const doc = addFixture(s.env,'A','docx',{name:'rules.docx'})
    const image = addFixture(s.env,'A','jpg',{name:'rules.jpg'})
    const q = place(s,1,'规则资料，请保存。',[doc,image])
    await s.page.imageMemory.remember(s.ctx,s.page.session().id,q,s.page.imageOwner(),()=>true)
    await compact(s,[doc,image])
    s = await restart(s)
    const yes = await send(s,'before decline','继续。')
    expect(yes,[doc,image])
    assert.equal(yes.refs.find(r=>r.label===doc.label).via,'anchor')
    for (const prompt of ['别用第一轮的图片和文档。','不要发送旧附件。']) {
      const no = await send(s,'decline includes anchors',prompt)
      expect(no,[])
      assert.ok(!no.raw.includes(doc.mark) && !no.raw.includes('rules.docx') && !no.raw.includes('rules.jpg'))
    }
    const again = await send(s,'rule resumes','继续。')
    expect(again,[doc,image])
    assert.equal(again.refs.find(r=>r.label===doc.label).via,'anchor')
  })

  check('privacy / a new preuploaded provider reference hides older namesakes', async record => {
    const s = build(record,routes[0])
    start(s)
    extend(s,20)
    const doc = addFixture(s.env,'A','txt',{name:'card.txt'})
    place(s,1,title(0),[doc])
    await compact(s,[doc])
    const fresh = addFixture(s.env,'B','txt',{name:'card.txt',serverBinding:'binding',serverId:'mock-file-1'})
    s.env.uploads.set(fresh.file.serverId,fresh.sha)
    record.preseededFileIds = 1
    const v = await send(s,'fresh preuploaded file','这份 card.txt 的内容是什么？',[fresh])
    expect(v,[fresh])
    assert.equal(v.refs[0].via,'file_id')
    assert.deepEqual([...s.env.uploads.values()],[fresh.sha])
  })

  const askingSecond = '按我发送文档的顺序，第二份文档里的项目核验码是什么？'
  for (const role of [false,true]) for (const folded of [false,true]) {
    check('ordinal / ' + (role ? 'role' : 'ordinary') + (folded ? ' compacted' : ' raw') +
      ' / only the second DOCX reaches the wire', async record => {
      let s = build(record,routes[role ? 2 : 0])
      start(s,role)
      extend(s,20)
      const items = ['A','B'].flatMap(g=>['txt','docx','pdf'].map(ext=>addFixture(s.env,g,ext)))
      items.forEach((item,i)=>place(s,i+1,title(i),[item]))
      if (folded) await compact(s,items,{'A-DOCX':'reference','B-DOCX':'reference'})
      s = await restart(s)
      const view = await send(s,'second DOCX only',askingSecond)
      record.ordinalEvidence = { actual: view.refs.map(r=>r.label), uploaded: [...s.env.uploads.values()]
        .map(sha=>s.env.files.get(sha).label), expected:'A-DOCX' }
      expect(view,[items[1]])
      focused(view,items[1],2,2)
      assert.equal(view.refs[0].via,'file_id')
      assert.deepEqual([...s.env.uploads.values()],[items[1].sha])
      assert.equal(view.reply.documentRequest.singleDocument,true)
      for(const item of items.filter(i=>i!==items[1])) assert.ok(!view.raw.includes(item.mark))
      const restored = await send(s,'ordinary follow-up','继续刚才的讨论。')
      assert.equal(restored.refs.length,folded ? 4 : 6)
      assert.equal(count(restored.raw,'【本轮指定文档'),0)
      assert.ok(s.api.visibleMessages(s.page.session()).flatMap(q=>q.files??[]).every(f=>!f.excludeFromMemory))
    })
  }

  check('ordinal / rule replacement, rule file, raw tail and photos stay isolated',async record=>{
    let s = build(record,routes[0])
    start(s,true)
    extend(s,20)
    const stale = addFixture(s.env,'A','txt',{name:'old.txt'})
    const target = addFixture(s.env,'B','docx',{name:'target.docx'})
    const replacement = addFixture(s.env,'C','txt',{name:'fresh.txt'})
    const ordinary = addFixture(s.env,'D','pdf',{name:'other.pdf'})
    const image = addFixture(s.env,'A','jpg',{name:'coast.jpg'})
    const raw = addFixture(s.env,'E','txt',{name:'tail.txt'})
    const rawRule = addFixture(s.env,'F','txt',{name:'rules.txt'})
    place(s,1,title(0),[stale])
    const q = place(s,2,title(1),[target,image])
    await s.page.imageMemory.remember(s.ctx,s.page.session().id,q,s.page.imageOwner(),()=>true)
    place(s,3,title(2),[replacement])
    place(s,4,title(3),[ordinary])
    place(s,16,title(4),[raw])
    place(s,17,title(5),[rawRule])
    await compact(s,[stale,target,image,replacement,ordinary],{
      'A-TXT':'rule_or_persona','B-DOCX':'reference','C-TXT':'rule_replace:'+stale.file.id,
    })
    s = await restart(s)
    const v = await send(s,'second with first photo',askingSecond + '也请查看第一张图片。')
    expect(v,[target,replacement,image,rawRule])
    focused(v,target,2,2)
    recall(v,[image])
    assert.equal(v.refs.find(r=>r.label===replacement.label).via,'anchor')
    assert.equal(v.refs.find(r=>r.label===rawRule.label).via,'file_id')
    assert.deepEqual([...s.env.uploads.values()].sort(),[target.sha,rawRule.sha].sort())
    await send(s,'replaced remains unavailable','第一份文档',[],{reject:/指定的历史文档不可用/})
    const rawTarget = await send(s,'target in raw tail','第五份文档')
    expect(rawTarget,[rawRule,raw,replacement])
    focused(rawTarget,raw,16,5)
    assert.equal(rawTarget.refs.find(r=>r.label===replacement.label).via,'anchor')
    const active = await send(s,'target itself is a rule','第3份文档')
    expect(active,[replacement,rawRule])
    focused(active,replacement,3,3)
    assert.equal(active.refs.find(r=>r.label===replacement.label).via,'anchor')
    const current = addFixture(s.env,'G','txt',{name:'current.txt'})
    const direct = await send(s,'only read keeps image, current upload and active rules',
      '请只看第二轮的 target.docx。也请查看对应图片。',[current])
    expect(direct,[target,replacement,image,rawRule,current])
    focused(direct,target,2,2)
    assert.equal(direct.reply.documentRequest.singleDocument,true)
    assert.equal(direct.refs.find(r=>r.label===replacement.label).via,'anchor')
    assert.equal(direct.refs.find(r=>r.label===current.label).index,direct.last)
    assert.deepEqual(direct.reply.imagePlan.hits.map(h=>h.file.id),[image.file.id])
    assert.ok(!direct.raw.includes(stale.mark) && !direct.raw.includes(raw.mark))
  })

  check('ordinal / user uploads and ambiguous comparison stay available',async record=>{
    let s = build(record,routes[5])
    start(s)
    extend(s,20)
    const docs = ['A','B','C'].map(g=>addFixture(s.env,g,'txt',{name:g+'.txt'}))
    place(s,1,'这是三份合成资料。',docs)
    await compact(s,docs)
    s = await restart(s)
    const current = addFixture(s.env,'D','txt',{name:'now.txt'})
    const v = await send(s,'specified within a historical turn','第1轮的第2份文档是什么？',[current])
    expect(v,[docs[1],current])
    focused(v,docs[1],1,2)
    assert.equal(v.refs.find(r=>r.label===current.label).index,v.last)
    const compare = await send(s,'comparison keeps its material','比较第二份文档和我刚发的资料。')
    expect(compare,[...docs,current])
    assert.ok(!compare.reply.documentRequest?.singleDocument)
    await send(s,'two ordinals stay ambiguous','请对比第一份和第三份文档。',[],{reject:/有多份文档符合/})
  })

  const onlyPrompt = '请只看第一轮的 card.docx，禁止根据同名的第二轮资料猜测'
  for (const role of [false,true]) for (const folded of [false,true]) {
    check('only read / ' + (role ? 'role' : 'ordinary') + (folded ? ' compacted' : ' raw') +
      ' / only the first card.docx, not a response format',async record=>{
      let s = build(record,routes[role ? 2 : 0])
      start(s,role)
      extend(s,20)
      const make = g=>['txt','docx','pdf'].map(ext=>addFixture(s.env,g,ext,{name:'card.'+ext}))
      const a = make('A'), b = make('B')
      place(s,1,title(0),a)
      place(s,2,title(1),b)
      if (folded) await compact(s,[...a,...b],{'A-DOCX':'reference','B-DOCX':'reference'})
      s = await restart(s)
      const v = await send(s,'exact only-read with a negative second-round mention',onlyPrompt)
      record.onlyReadEvidence = { expected:a[1].label, actual:v.refs.map(r=>r.label),
        uploaded:[...s.env.uploads.values()].map(sha=>s.env.files.get(sha).label) }
      expect(v,[a[1]])
      focused(v,a[1],1,2)
      assert.equal(v.reply.documentRequest.singleDocument,true)
      assert.deepEqual([...s.env.uploads.values()],[a[1].sha])
      assert.equal(v.refs[0].via,'file_id')
      for (const q of ['请只读第一轮的 card.docx。','仅查看第一轮的 card.docx，读出项目核验码。','只查看第1轮的 card.docx，请只回复核验码。',
        '本次请只看第一轮的 card.docx，请勿依据同名的第二轮 card.docx 推测。']) {
        const selected = await send(s,'exclusive read synonym',q)
        expect(selected,[a[1]])
        focused(selected,a[1],1,2)
      }
      assert.deepEqual([...s.env.uploads.values()],[a[1].sha])
      const plain = await send(s,'plain round control','请查看第一轮的 card.docx。')
      const response = await send(s,'response format only','请查看第一轮的 card.docx，只回复项目核验码。')
      assert.deepEqual(response.refs.map(r=>r.label),plain.refs.map(r=>r.label))
      assert.equal(plain.refs.length,folded ? 4 : 6)
      assert.ok(plain.refs.some(r=>r.label===a[1].label))
      assert.ok(!plain.reply.documentRequest?.singleDocument && !response.reply.documentRequest?.singleDocument)
      const broad = await send(s,'neutral baseline','继续。')
      for(const q of ['请只看第一轮和第二轮的 card.docx。','请只读第一轮的 card.docx 和 card.pdf。','请比较第一轮和第二轮的 card.docx。']) {
        const several = await send(s,'multiple documents and comparison',q)
        assert.deepEqual(several.refs.map(r=>r.label),broad.refs.map(r=>r.label))
        assert.ok(!several.reply.documentRequest?.singleDocument)
      }
      const comparison = await send(s,'explicit comparison of one preferred source','只看第一轮的 card.docx，比较它和上次的资料。')
      assert.deepEqual(comparison.refs.map(r=>r.label),plain.refs.map(r=>r.label))
      assert.ok(!comparison.reply.documentRequest?.singleDocument)
      await send(s,'unresolved namesake','请只读 card.docx。',[],{reject:/有多份文档符合/})
      await send(s,'missing file','只查看第一轮的 missing.docx。',[],{reject:/指定的历史文档不可用/})
      const refused = await send(s,'decline wins after an only-read cue','请只看第一轮的 card.docx。不要发送旧附件。')
      expect(refused,[])
      assert.equal(refused.reply.documentRequest,undefined)
    })
  }
}
