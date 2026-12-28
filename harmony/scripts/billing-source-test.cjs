'use strict'

/**
 * 模块职责：验证回复消息计费来源归因（`billingSource`）与费用估算规则（`NativeReplyBilling`），覆盖历史消息渠道锁定、无限额托管免费标记及断点续传混合计费（`'mixed'`）。
 * 调用链与依赖：通过 `node:test` 运行，依赖 `./native-test-runtime.cjs` 加载 `NativeReplyBilling` 与 `NativeChat` 页面续传方法（`resumeReplyInPlace`、`streamMessage`）。
 * 核心约束：
 * 1. 仅 `dailyQuotaMode === 'unlimited'` 的活跃托管会话可携带免费标记，严格计费/每日额度/BYOK 均按模型费率估算。
 * 2. 已有历史 Token 用量的失败回复在切换渠道后原地重试时，必须将计费来源改标为 `'mixed'`，禁止继续沿用 `'rankai-free'` 或按单一费率误算。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { sandbox, conversation, pageMethods } = require('./native-test-runtime.cjs')

const model = 'deepseek-v4.1-flash'
const baseUrl = 'https://api.rankai.rankchord.com/v1'
const settings = { model, baseUrl, protocol: 'openai' }
const usage = { inputTokens: 350, outputTokens: 120 }
/** 构建注入了托管端点常量的计费测试沙箱 API。 */
function billing() {
  const { api, load } = sandbox({ './NativeSettings': { RANKAI_BASE_URL: baseUrl, RANKAI_MODEL: model } })
  return { ...api, ...load('./NativeReplyBilling') }
}

test('historical billing is determined by original source and supported model only', () => {
  const api = billing()
  for (const name of ['gemini-2.5-pro', 'gpt-4o', 'claude-3', 'other-pro', model]) {
    assert.equal(api.estimateNativeReplyBilling({ model: name, usage }, settings, true, false), null)
  }
  assert.equal(api.estimateNativeReplyBilling({ model: 'gemini-2.5-pro', billingSource: 'deepseek', usage },
    settings, true, false), null)
  const old = { model, usage, billingSource: 'rankai', createdAt: 1700000000000 }
  assert.equal(api.estimateNativeReplyBilling(old, settings, true, false).isFree, false)
  assert.equal(api.estimateNativeReplyBilling({ ...old, model: 'deepseek-v4-pro' }, settings, false, true).tier, 'pro')
})

test('only unlimited managed sessions carry a free marker, BYOK and grant balances remain estimates', () => {
  const api = billing()
  const estimate = (managed, mode) => {
    const billingSource = api.resolveNativeBillingSource(settings, managed, false, mode)
    const message = { billingSource, model, usage, createdAt: 1700000000000 }
    return api.estimateNativeReplyBilling(message, settings, false, false)
  }
  assert.equal(estimate(true, 'unlimited').isFree, true)
  for (const mode of ['strict_billing', 'daily_grant', 'daily_random', undefined]) {
    assert.equal(estimate(true, mode).isFree, false)
  }
  assert.equal(estimate(false, 'unlimited').isFree, false)
  assert.ok(estimate(false, undefined).totalCost > 0)
  for (const baseUrl of ['', 'https://model.deepseek.com.example', 'https://example.com/deepseek.com']) {
    assert.equal(api.resolveNativeBillingSource({ ...settings, baseUrl }, false, false), undefined)
  }
  assert.equal(api.resolveNativeBillingSource({ ...settings, baseUrl: 'https://api.deepseek.com/v1' }, false, false),
    'deepseek')
})

test('resuming a failed upload rebinds billing, mixed continuation usage is retained without a single tariff', () => {
  const api = billing()
  const page = pageMethods(api, ['resumeReplyInPlace', 'streamMessage'])
  Object.assign(page, {
    settings, isUsingRankAIFree: () => false, stopVoice() {}, syncReplyKeepAlive() {}, jumpToNewestMessages() {},
    host() {}, receive() {}, replies: []
  })
  for (const previousUsage of [undefined, usage]) {
    const session = conversation(api, 1)
    page.history = { sessions: [session], activeId: session.id }
    const message = Object.assign(session.messages.at(-1), {
      billingSource: 'rankai-free', usage: previousUsage, model: 'deepseek-pro'
    })
    page.resumeReplyInPlace(session, message, settings)
    const reply = page.replies.at(-1)
    const patch = page.streamMessage(reply, 'done')
    assert.equal(patch.model, model)
    assert.equal(patch.billingSource, previousUsage ? 'mixed' : api.resolveNativeBillingSource(settings, false, false))
    assert.ok(patch.billingSource !== 'rankai-free')
    assert.deepEqual(patch.usage, previousUsage)
    assert.equal(api.updateConversationMessage(session, patch).messages.at(-1).billingSource, patch.billingSource)
  }
})

test('H-09 Beijing peak hours, holidays and make-up weekends use one calendar policy', () => {
  const api = billing()
  const period = (day, time) => api.getNativeBillingPeriod(Date.parse(day + 'T' + time + ':00+08:00'))
  const friday = '2026-12-25', saturday = '2026-12-26'
  for (const [at, expected] of [
    ['08:59', 'off_peak'], ['09:00', 'peak'], ['11:59', 'peak'], ['12:00', 'off_peak'],
    ['13:59', 'off_peak'], ['14:00', 'peak'], ['17:59', 'peak'], ['18:00', 'off_peak'],
  ]) assert.equal(period(friday, at), expected, at)
  assert.equal(period(saturday, '10:00'), 'off_peak')
  try {
    api.setNativeChinaCalendarResolver(key => key === friday ? 'holiday' : key === saturday ? 'workday' : null)
    assert.equal(period(friday, '10:00'), 'off_peak')
    assert.equal(period(saturday, '14:00'), 'peak')
    assert.equal(period(saturday, '18:00'), 'off_peak')
    assert.equal(period('2026-12-27', '10:00'), 'off_peak')
  } finally {
    api.setNativeChinaCalendarResolver(null)
  }
  assert.equal(period(friday, '10:00'), 'peak')
  assert.equal(period(saturday, '14:00'), 'off_peak')
})
