/**
 * 模块职责：上下文压缩中的本地文档摘录（纯文本/Markdown/DOCX 头尾保真截取）、1M 长窗口退出判定、6 图携带预算、场景识别、关键词短语召回与 Gemini 续写格式测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs` 与 `fflate`，覆盖 `compaction.ts`、`compactionAttachments.ts`、`textExcerpt.ts`、`providerMessages.ts` 与 `gemini.ts`。
 * 核心约束：
 * 1. 二进制（PDF/RTF/BIN）、图片或标记 `excludeFromMemory` 的文件在打开本地 Blob 前即被拒绝（零磁盘读取），损坏 UTF-8 或含 NUL 字节文本同样剔除；
 * 2. 超长文本与 DOCX（仅解析 `word/document.xml` 且限制解压 XML 体积上限）采用头尾双向保留（`headAndTail`），绝不劈裂 UTF-16 代理对（`isWellFormed()`）；
 * 3. 携带富格式（DOCX）、未知尺寸（`size: 0`）或超大文本附件时禁止提前退出 1M 扩展上下文模式；图片按时间保留最早 6 张且不在压缩转录中伪造视觉读取声明；
 * 4. 历史关键词召回要求完整中英文词组匹配且当近期未压缩尾部已出现该词时抑制重复召回。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { strToU8, zipSync } from 'fflate'
import { attachment, conversation, memory } from './fixtures.mjs'

const {
  selectBatchCompactionTargets,
  splitCompactionTarget,
  shouldRelease1MMode,
  recallRelevantHistory,
  projectContextItems,
  formatTranscriptForCompaction,
  MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE,
} = await import('../src/services/chat/compaction.ts')
const { compactionDocumentText } = await import('../src/services/chat/compactionAttachments.ts')
const { headAndTail } = await import('../src/services/chat/textExcerpt.ts')
const { buildGeminiRequestMessages } = await import('../src/services/chat/providerMessages.ts')
const { buildGeminiRequestBody } = await import('../src/services/api/gemini.ts')

const doc = (name = 'rules.txt', size = 1024) => ({
  ...attachment('text', size),
  name,
  isImage: false,
})
const read = (name, data, limit = MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE) =>
  compactionDocumentText(doc(name), async () => new Blob([data]), undefined, limit)

/** 验证不支持的二进制扩展名、排除记忆文档与图片在调用底层 Blob 加载器之前即短路返回 null，且拦截非法 UTF-8 与 NUL 内容。 */
test('small binary and excluded documents are rejected before opening local data', async () => {
  let reads = 0
  for (const file of [
    doc('small.pdf'),
    doc('memo.rtf'),
    doc('x.bin'),
    { ...doc(), excludeFromMemory: true },
    attachment(),
  ]) {
    assert.equal(
      await compactionDocumentText(file, async () => {
        reads++
        return new Blob(['sample'])
      }),
      null
    )
  }
  assert.equal(reads, 0)
  assert.equal(await read('broken.txt', new Uint8Array([0xff])), null)
  assert.equal(await read('binary.txt', 'first\0last'), null)
  assert.equal(await read('notes.md', 'first\nlast'), 'first\nlast')
})

/** 验证包含大量 Emoji 代理对的超长 Unicode 规则文档经字节与字符双重限流后仍完整保留首尾规则且无乱码替代符。 */
test('large Unicode text retains the final constraint through both byte and character limits', async () => {
  const source = '开头规则' + '中间😀'.repeat(20000) + '尾部规则'
  const file = doc('规则.txt', new Blob([source]).size)
  const excerpt = await read(file.name, source)
  assert.ok(excerpt.length <= MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE)
  assert.ok(excerpt.startsWith('开头规则') && excerpt.endsWith('尾部规则'))
  assert.doesNotMatch(excerpt, /�/)
  assert.equal(headAndTail('a😀😀😀bcde', 6).isWellFormed(), true)
  const target = selectBatchCompactionTargets(conversation('doc', 16, { file }).messages)[0]
  const transcript = formatTranscriptForCompaction(target, new Map([[file.id, source]]))
  assert.match(transcript, /开头规则/)
  assert.match(transcript, /尾部规则/)
  assert.ok(transcript.length < 10_000)
  const projection = projectContextItems(conversation('doc', 16, { file }).messages, [memory(1, 8)])
  assert.equal(projection[0].omittedFiles, 1)
})

/** 验证 DOCX 仅提取 `word/document.xml` 正文头尾摘要、忽略其他 XML 部件，并拒绝超 2MiB XML 膨胀包与损坏归档。 */
test('DOCX reads only the main document with bounded XML and a complete head/tail excerpt', async () => {
  const document = (text) =>
    zipSync(
      {
        'word/document.xml': strToU8('<w:document><w:p><w:t>' + text + '</w:t></w:p></w:document>'),
        'word/other.xml': strToU8('ignored'),
      },
      { level: 0 }
    )
  const text = await read('sample.docx', document('head ' + '中'.repeat(7000) + ' tail'), 400)
  assert.ok(text.length <= 400 && text.startsWith('head') && text.endsWith('tail'))
  assert.doesNotMatch(text, /ignored/)
  assert.equal(await read('oversize.docx', document('a'.repeat(2 * 1024 * 1024))), null)
  assert.equal(await read('broken.docx', 'invalid'), null)
})

/** 验证携带 DOCX、零字节未知大小文件或超 60KiB 大文本时保持 1M 扩展上下文激活，普通小文本与图片允许释放。 */
test('rich, unknown-sized and oversized carried files keep the extended context active', () => {
  const canRelease = (file) =>
    shouldRelease1MMode(1000, 30, [{ type: 'compaction', carriedFiles: [file] }])
  assert.equal(canRelease(doc('short.docx', 4600)), false)
  assert.equal(canRelease(doc('short.txt', 0)), false)
  assert.equal(canRelease(doc('rules.txt', 60 * 1024)), false)
  assert.equal(canRelease(doc()), true)
  assert.equal(canRelease(attachment()), true)
})

/** 验证压缩区间最多携带前 6 张未排除图片（保住开篇视觉规则）、准确统计省略数，并在压缩提示词中明确标注未读取图像。 */
test('opening rules survive the six-image budget and omissions are counted without claiming vision', () => {
  const { messages } = conversation('images', 14)
  for (let i = 0; i < 8; i++) {
    messages[2 * i].files = [{ ...attachment('image-' + i), name: '规则' + i + '.png' }]
  }
  messages[2].files[0].excludeFromMemory = true
  const [span] = projectContextItems(messages, [memory(1, 8)])
  assert.equal(span.carriedFiles.length, 6)
  assert.equal(span.carriedFiles[0].id, 'image-0')
  assert.equal(span.omittedFiles, 1)
  assert.ok(span.carriedFiles.every((file) => file.id !== 'image-1'))
  const transcript = formatTranscriptForCompaction(selectBatchCompactionTargets(messages)[0])
  assert.doesNotMatch(transcript, /规则1.png|原图已随记忆保留/)
  assert.match(transcript, /本次未读取图像/)
})

/** 验证 42 轮待压缩积压均匀切分为两段且二分拆解后的左右子目标均完整继承前置记忆与无重叠轮次边界。 */
test('a 42-round backlog is balanced; both child targets retain earlier memory and exact boundaries', () => {
  const { messages } = conversation('tail', 50, { text: '甲'.repeat(190) })
  const targets = selectBatchCompactionTargets(messages)
  assert.deepEqual(
    targets.map((t) => [t.startRoundNumber, t.endRoundNumber]),
    [
      [1, 21],
      [22, 42],
    ]
  )
  const previous = [memory(1, 21)]
  const [left, right] = splitCompactionTarget({ ...targets[1], previousSummaries: previous })
  assert.equal(left.endRoundNumber + 1, right.startRoundNumber)
  assert.equal(right.endMessageId, targets[1].endMessageId)
  assert.deepEqual(left.previousSummaries, previous)
  assert.deepEqual(right.previousSummaries, previous)
})

/** 验证文学创作与情感陪伴对话自动切换为 `creative` 记忆模板，而常规问答维持 `general` 模板。 */
test('modern prose and companionship use creative memory while ordinary tasks remain general', () => {
  for (const [q, scene] of [
    ['续写一段现代都市散文，保留第一人称笔触。', 'creative'],
    ['想要情感陪伴，陪我聊一会，安慰我。', 'creative'],
    ['请解释表格的统计方法。', 'general'],
  ]) {
    const { messages } = conversation('scene', 20)
    messages[0].content = q
    const target = selectBatchCompactionTargets(messages)[0]
    assert.equal(target.scene, scene)
    assert.doesNotMatch(formatTranscriptForCompaction(target), /### 0\./)
  }
})

/** 验证压缩记忆索引按完整中英文短语与单词边界召回原始轮次，并在近期未压缩上下文已包含该词组时跳过冗余召回。 */
test('index lookup recognizes complete Chinese and English phrases, respects words and tail suppression', () => {
  const { messages } = conversation('phrase', 45)
  messages[4].content = '琥珀色望远镜，刻有 White River'
  const spans = [{ ...memory(1, 35), keywords: ['琥珀色望远镜', 'White River'] }]
  const recall = (q) => recallRelevantHistory(q, messages, spans)
  assert.deepEqual(recall('琥珀色望远镜在哪里')?.roundNumbers, [3])
  assert.deepEqual(recall('WHITE   River')?.roundNumbers, [3])
  assert.equal(recall('offwhite rivers'), null)
  assert.equal(recall('望远镜'), null)
  messages.at(-2).content = 'White River'
  assert.equal(recall('White River'), null)
})

/** 验证 Gemini 截断续写（`prefix: true`）将半截回答作为单轮 `model` 消息置于新增 `user`「继续」指令之前。 */
test('Gemini continuation sends the partial answer once as a model turn before a fresh user instruction', async () => {
  const {
    messages: [question, partial],
  } = conversation('gemini', 1)
  const build = async (prefix) => {
    const { messages } = await buildGeminiRequestMessages(
      'gemini',
      { history: [], question, prefix },
      new AbortController().signal,
      1
    )
    return buildGeminiRequestBody({ messages }).contents
  }
  assert.equal((await build(undefined)).length, 1)
  const turns = await build({ ...partial, prefix: true })
  assert.deepEqual(
    turns.map((turn) => turn.role),
    ['user', 'model', 'user']
  )
  assert.equal(turns[1].parts[0].text, 'A1')
  assert.match(turns[2].parts[0].text, /继续/)
})
