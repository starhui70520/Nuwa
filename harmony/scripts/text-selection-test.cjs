'use strict'

/**
 * 覆盖鸿蒙端消息裁剪复制纯算法工具（`NativeMessageSelectionHelper.ets`）的单元测试套件：
 * 1. `extractSelectedText` 的反向坐标规整、越界裁剪与 UTF-16 代理对完整性保护；
 * 2. `countDisplayChars` 对多字节 Emoji 的码点字数统计；
 * 3. `splitSelectableBlocks`、`toggleBlockIndex` 与 `joinSelectedBlocks` 的段落拆分及有序合并。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { sandbox } = require('./native-test-runtime.cjs')

test('extractSelectedText handles reversed bounds and UTF-16 surrogate pairs safely', () => {
  const { load } = sandbox()
  const helper = load('./NativeMessageSelectionHelper')
  const sample = '你好😀世界'
  assert.equal(helper.extractSelectedText(sample, 0, 2), '你好')
  assert.equal(helper.extractSelectedText(sample, 2, 0), '你好')
  assert.equal(helper.extractSelectedText(sample, 2, 2), '')
  assert.equal(helper.extractSelectedText(sample, -10, 999), sample)
  assert.equal(helper.extractSelectedText(sample, 2, 3), '😀')
  assert.equal(helper.extractSelectedText(sample, 3, sample.length), '😀世界')
  assert.equal(helper.countDisplayChars(sample), 5)
})

test('splitSelectableBlocks, toggleBlockIndex, and joinSelectedBlocks preserve order and separator', () => {
  const { load } = sandbox()
  const helper = load('./NativeMessageSelectionHelper')
  const blocks = helper.splitSelectableBlocks('第一段\r\n含续行\r\n\r\n第二段\n   \n第三段')
  assert.deepEqual(blocks.items, ['第一段\n含续行', '第二段', '第三段'])
  assert.equal(blocks.separator, '\n\n')
  assert.equal(helper.joinSelectedBlocks(blocks, [2, 0, -1, 99, 0]), '第一段\n含续行\n\n第三段')

  let selected = []
  selected = helper.toggleBlockIndex(selected, 2)
  selected = helper.toggleBlockIndex(selected, 0)
  assert.deepEqual(selected, [0, 2])
  selected = helper.toggleBlockIndex(selected, 0)
  assert.deepEqual(selected, [2])

  const lineBlocks = helper.splitSelectableBlocks('条目一\n条目二\n条目三')
  assert.deepEqual(lineBlocks.items, ['条目一', '条目二', '条目三'])
  assert.equal(lineBlocks.separator, '\n')
  assert.equal(helper.joinSelectedBlocks(lineBlocks, [2, 1]), '条目二\n条目三')
})
