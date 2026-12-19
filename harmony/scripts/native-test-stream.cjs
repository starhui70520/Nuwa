'use strict'

/**
 * 模块职责：为流式模型客户端与页面回合测试提供内存级 SSE 帧构造器（`event`/`fragment`/`finished`）及模拟 NetStack `requestInStream` 分片传输的 `fakeResponses` 桩工具。
 * 调用链与依赖：被 `governance-test.cjs`、`compaction-recovery-test.cjs`、`director-flow-test.cjs`、`model-routing-test.cjs`、`channel-metadata-test.cjs`、`stream-lifecycle-test.cjs` 与 `wire-image-test.cjs` 导入；依赖 `./native-test-runtime.cjs`。
 * 核心约束：
 * 1. `fakeResponses` 会故意将字符串 SSE 响应切分为 `[0..11)`、`[11..-1)`、`[-1..)` 三段非对齐 `ArrayBuffer` 分次触发 `dataReceive`，以覆盖生产流解析器的跨分片边界拼接逻辑。
 * 2. 若实际发出的请求数超出预设响应队列长度，立即通过 `assert.ok` 报错拦截意外重试。
 */
const assert = require('node:assert/strict')
const { buffer } = require('./native-test-runtime.cjs')

const event = value => 'data: ' + (typeof value === 'string' ? value : JSON.stringify(value)) + '\r\n\r\n'
const fragment = (text, finish, input = 0) => event({ choices: [{ delta: { content: text }, finish_reason: finish }],
  usage: input ? { prompt_tokens: input, completion_tokens: 5, prompt_cache_hit_tokens: 3 } : undefined })
const finished = (text, input = 0) => fragment(text, 'stop', input) + event('[DONE]')
const later = () => new Promise(resolve => setImmediate(resolve))
const prompt = [{ role: 'user', content: 'fixture' }]

/** 为沙箱 `http` 注入按队列消费的内存流式响应处理器，并返回已捕获请求实例列表（含解析后的请求 `body` 与 `destroyed` 状态）。 */
function fakeResponses(http, responses) {
  const requests = []
  http.createHttp = () => {
    const callbacks = {}
    return {
      on(key, callback) { callbacks[key] = callback },
      destroy() { this.destroyed = true },
      async requestInStream(url, options) {
        this.body = JSON.parse(options.extraData)
        requests.push(this)
        assert.ok(responses.length, 'Unexpected replay')
        const response = responses.shift()
        const status = response?.status ?? 200
        callbacks.headersReceive({ 'Status-Line': 'HTTP/2 ' + status, 'Content-Type': 'text/event-stream; charset=UTF-8' })
        for (const chunk of (Array.isArray(response) ? response : [response])) {
          const bytes = typeof chunk === 'function' ? await chunk(this) : chunk
          if (typeof bytes === 'string') {
            const encoded = buffer(bytes)
            callbacks.dataReceive(encoded.slice(0, 11))
            callbacks.dataReceive(encoded.slice(11, -1))
            callbacks.dataReceive(encoded.slice(-1))
          } else if (bytes?.body) callbacks.dataReceive(buffer(bytes.body))
        }
        return status
      },
    }
  }
  return requests
}

module.exports = { event, fragment, finished, later, prompt, fakeResponses }
