'use strict'

// Regression test for prepend paging. Existing rows must retain their keys and
// the data source must emit ADD(0, count), so ArkUI does not reload visible
// Markdown/image rows.
global.Observed = () => {}
global.IDataSource = class {}
global.DataChangeListener = class {}
global.DataOperationType = { ADD: 'ADD', RELOAD: 'RELOAD' }

const assert = require('node:assert/strict')
const { sandbox } = require('./native-test-runtime.cjs')
const { load } = sandbox()
const { NativeMessageList } = load('./NativeMessageList')

const message = (id) => ({ id, role: 'assistant', status: 'done', content: id })
const list = new NativeMessageList()
const operations = []
list.registerDataChangeListener({ onDatasetChange: (value) => operations.push(value) })

list.update([message('a'), message('b')], { start: 0, end: 2 })
const oldKeys = [list.getData(0).key, list.getData(1).key]
list.update([message('x'), message('a'), message('b')], { start: 0, end: 3 })

assert.deepEqual(operations[1], [{ type: 'ADD', index: 0, count: 1 }])
assert.deepEqual([list.getData(1).key, list.getData(2).key], oldKeys)
assert.deepEqual([list.getData(0).index, list.getData(1).index, list.getData(2).index], [0, 1, 2])
console.log('native-message-list-prepend-test: PASS')
