import assert from 'node:assert/strict'
import test from 'node:test'
import './fixtures.mjs'

const {
  countDisplayChars,
  extractSelectedText,
  joinSelectedBlocks,
  splitSelectableBlocks,
  toggleBlockIndex,
} = await import('../src/utils/textSelection.ts')

test('extractSelectedText normalizes reversed bounds and preserves UTF-16 surrogate pairs', () => {
  const sample = '你好😀世界'
  assert.equal(extractSelectedText(sample, 0, 2), '你好')
  assert.equal(extractSelectedText(sample, 2, 0), '你好')
  assert.equal(extractSelectedText(sample, 2, 2), '')
  assert.equal(extractSelectedText(sample, -10, 999), sample)
  assert.equal(extractSelectedText(sample, 2, 3), '😀')
  assert.equal(extractSelectedText(sample, 3, sample.length), '😀世界')
  assert.equal(countDisplayChars(sample), 5)
})

test('splitSelectableBlocks, toggleBlockIndex, and joinSelectedBlocks keep document order', () => {
  const blocks = splitSelectableBlocks('第一段\r\n含续行\r\n\r\n第二段\n   \n第三段')
  assert.deepEqual(blocks.items, ['第一段\n含续行', '第二段', '第三段'])
  assert.equal(blocks.separator, '\n\n')
  assert.equal(joinSelectedBlocks(blocks, [2, 0, -1, 99, 0]), '第一段\n含续行\n\n第三段')

  let selected = []
  selected = toggleBlockIndex(selected, 2)
  selected = toggleBlockIndex(selected, 0)
  assert.deepEqual(selected, [0, 2])
  selected = toggleBlockIndex(selected, 0)
  assert.deepEqual(selected, [2])

  const lineBlocks = splitSelectableBlocks('条目一\n条目二\n条目三')
  assert.deepEqual(lineBlocks.items, ['条目一', '条目二', '条目三'])
  assert.equal(lineBlocks.separator, '\n')
  assert.equal(joinSelectedBlocks(lineBlocks, [2, 1]), '条目二\n条目三')
})
