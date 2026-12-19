/**
 * 模块职责：Web 单键原子 API 绑定迁移后的模型选择持久化回归。
 * 调用链与依赖：依赖 `fixtures.mjs` 内存 localStorage，测试 `settings.ts` 的 `setApiModel` 与 `saveVerifiedApiKey`。
 * 核心约束：模型切换必须写回单键 JSON 绑定，不能继续写已废弃且解码时不再读取的旧分散键，否则刷新页面后回退旧模型。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import './fixtures.mjs'

const { API_PROFILE_KEY, saveVerifiedApiKey, setApiModel, useSettings } =
  await import('../src/services/settings.ts')

/** 验证保存自定义 API 绑定后切换模型，落盘的单键 JSON 与内存状态都立即更新且刷新可恢复为新模型。 */
test('setApiModel persists through the atomic API profile binding', () => {
  saveVerifiedApiKey('synthetic-model-key', {
    apiProtocol: 'openai',
    apiBaseUrl: 'https://gateway.invalid/v1',
    apiModel: 'model-before',
  })
  setApiModel('model-after')
  const stored = JSON.parse(localStorage.getItem(API_PROFILE_KEY))
  assert.equal(stored.apiKey, 'synthetic-model-key')
  assert.equal(stored.apiBaseUrl, 'https://gateway.invalid/v1')
  assert.equal(stored.apiProtocol, 'openai')
  assert.equal(stored.apiModel, 'model-after')
  assert.equal(useSettings.getState().apiModel, 'model-after')
  assert.equal(localStorage.getItem('chat-demo:api-model'), null)
})
