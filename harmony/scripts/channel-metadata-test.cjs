'use strict'

/**
 * 模块职责：验证 OpenAI `stream_options.include_usage` 协议协商回退及当前渠道日期/地理位置上下文提醒（`latestReminder`）的作用域隔离。
 * 调用链与依赖：基于 `node:test` 运行，依赖 `./native-test-runtime.cjs` 与 `./native-test-stream.cjs` 测试 `NativeChatClient` 及 `NativeChat.buildPreparedMessages`。
 * 核心约束：
 * 1. `stream_options` 不被兼容网关识别（400/422 明确报该字段错误且尚未流出正文）时仅移除该字段重试一次，不得改动思考或工具参数，且绝不在 401/429/网络断开或已输出内容后重放。
 * 2. 日期与城市提醒严格绑定当前已授权的 `locationReminderBinding` 与本轮最新用户消息（续写 prefill 模式及历史轮次旧提醒一律不外发）。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { sandbox, conversation, pageMethods } = require('./native-test-runtime.cjs')
const { fakeResponses, finished, fragment, event, prompt } = require('./native-test-stream.cjs')

const config = { baseUrl: 'https://service.example/v1', protocol: 'openai', model: 'fixture', apiKey: 'simulated' }
const usage = event({ choices: [], usage: {
  prompt_tokens: 140, completion_tokens: 8, prompt_tokens_details: { cached_tokens: 22 }
} })
const response = [fragment('OK', 'stop'), usage, event('[DONE]')]

test('OpenAI asks for usage and accepts a separate usage-only frame after finish_reason', async () => {
  const { api, http } = sandbox()
  const requests = fakeResponses(http, [response])
  const result = await new api.NativeChatClient().send(config, prompt, () => {})
  assert.deepEqual(requests[0].body.stream_options, { include_usage: true })
  assert.deepEqual(result.usage, { inputTokens: 140, outputTokens: 8, cachedInputTokens: 22 })
})

test('unknown stream_options falls back exactly once without changing tools or thinking', async () => {
  const { api, http } = sandbox()
  const rejection = { status: 422, body: JSON.stringify({ error: { message: 'Unexpected field: stream_options' } }) }
  const requests = fakeResponses(http, [rejection, finished('yes')])
  const client = new api.NativeChatClient()
  await client.send({ ...config, openAIIncludeThinking: true, thinking: true, openAISearchMode: 'deepseek-tools' },
    prompt, () => {})
  assert.equal(requests.length, 2)
  const { stream_options, ...rest } = requests[0].body
  assert.deepEqual(stream_options, { include_usage: true })
  assert.deepEqual(requests[1].body, rest)
  const again = fakeResponses(http, [rejection, rejection])
  await assert.rejects(client.send(config, prompt, () => {}))
  assert.equal(again.length, 2)
})

test('usage hints cannot replay quota errors, content, network failures or unrelated 400s', async () => {
  for (const input of [
    { status: 429, body: '{"error":{"message":"unsupported stream_options"}}' },
    { status: 400, body: '{"error":{"message":"unknown model"}}' },
    { status: 401, body: '{"error":{"message":"unsupported stream_options"}}' },
    [fragment('already sent'), event({ error: { message: 'unsupported stream_options' } })],
    () => { throw new Error('offline') }
  ]) {
    const { api, http } = sandbox()
    const requests = fakeResponses(http, [input])
    await assert.rejects(new api.NativeChatClient().send(config, prompt, () => {}))
    assert.equal(requests.length, 1)
  }
})

test('selected date and location are scoped to the current channel and current user turn only', async () => {
  const { api, http } = sandbox()
  const row = conversation(api, 2)
  row.messages[1].latestReminder = 'PAST-LOCATION'
  row.messages[3].latestReminder = 'ARCHIVED-LOCATION'
  const page = pageMethods({ ...api, createNativeLatestReminder: (_, location) =>
    '2030-02-03,Sun,' + (location?.city ?? '') }, ['buildPreparedMessages'])
  const settings = { ...config, authMode: 'api-key', attachmentBinding: 'A', location: { city: 'NEW-CITY' } }
  const reply = { message: row.messages.at(-1), attachmentBinding: 'A' }
  Object.assign(page, { settings, label: zh => zh, session: () => row, studioActiveTurnPrefix: new Map(), bindingForSession: () => null })
  const prepare = route => page.buildPreparedMessages(row, route, reply, new Map(), new Set(), 6)
  for (const protocol of ['openai', 'gemini', 'anthropic']) {
    const route = { ...config, protocol }
    if (protocol === 'anthropic') route.baseUrl = 'https://api.anthropic.com'
    Object.assign(settings, route, { locationReminderBinding: '' })
    assert.doesNotMatch(JSON.stringify(prepare(route)), /2030|LOCATION|NEW-CITY/)
    settings.locationReminderBinding = 'A'
    const payload = prepare(route)
    assert.ok(payload.every(message => ['user', 'assistant'].includes(message.role)))
    assert.doesNotMatch(JSON.stringify(payload), /LOCATION/)
    assert.equal(JSON.stringify(payload).split('NEW-CITY').length, 2)
    assert.match(payload.at(-1).content, /NEW-CITY/)
    const requests = fakeResponses(http, [{ status: 400, body: '{}' }])
    await assert.rejects(new api.NativeChatClient().send(route, payload, () => {}))
    assert.equal(JSON.stringify(requests[0].body).split('NEW-CITY').length, 2)
    assert.doesNotMatch(JSON.stringify(prepare({ ...route, prefill: {} })), /NEW-CITY/)
    settings.locationReminderBinding = 'B'
    assert.doesNotMatch(JSON.stringify(prepare(route)), /NEW-CITY/)
  }
  const deepSeek = { protocol: 'anthropic', accountToken: 'simulated', baseUrl: '' }
  Object.assign(settings, deepSeek, { authMode: 'deepseek-account', locationReminderBinding: '' })
  const original = prepare(deepSeek)
  assert.equal(original.filter(message => message.role === 'latest_reminder').length, 1)
  assert.equal(original.at(-2).content, '2030-02-03,Sun,NEW-CITY')
  settings.locationReminderBinding = 'off'
  assert.doesNotMatch(JSON.stringify(prepare(deepSeek)), /LOCATION|NEW-CITY/)
})
