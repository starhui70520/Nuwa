/**
 * 模块职责：Anthropic 三态路由（官方直连 `official`、DeepSeek 扩展网关 `deepseek_ext`、第三方标准代理 `standard_proxy`）协议契约单元测试套件。
 * 调用链与依赖：导入 `fixtures.mjs` 离线沙盒，测试 `services/api/anthropic.ts`、`client.ts`、`settings.ts`、`speech.ts` 与 `balance.ts`。
 * 核心约束：
 * 1. 仅精确匹配 `https://api.anthropic.com`（支持首尾空白裁剪及 `/v1`、`/v1/messages` 路径，无非标端口或查询串）才启用官方直连头（含 `anthropic-dangerous-direct-browser-access`）；
 * 2. `official` 与 `standard_proxy` 均使用标准 `/v1/{messages,models,files}`、注入 `max_tokens: 8192`、携带 `anthropic-version: 2023-06-01` 并剥离 DeepSeek 私有字段，但 `standard_proxy` 严禁发送危险浏览器直连头且豁免 `/models` 404/405；
 * 3. `deepseek_ext`（`*.deepseek.com`、`*.rankchord.com` 或显式 `/anthropic` 路径）保持 `/anthropic/v1/{messages,files}` 与 DeepSeek 扩展字段；所有请求强制 `redirect: 'error'`。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import './fixtures.mjs'

const { verifyApiKey, uploadFile, deleteFile, streamMessage } =
  await import('../src/services/api/client.ts')
const { useSettings } = await import('../src/services/settings.ts')
const {
  buildAnthropicBody,
  isOfficialAnthropic,
  resolveAnthropicRoutingMode,
} = await import('../src/services/api/anthropic.ts')
const { canUseCloudAsr } = await import('../src/services/api/speech.ts')
const { refreshBalance } = await import('../src/services/api/balance.ts')

const root = 'https://api.anthropic.com'
const sample = {
  model: 'fixture',
  system: '',
  messages: [
    { role: 'latest_reminder', content: 'context' },
    { role: 'user', content: [{ type: 'document', source: { type: 'file', file_id: 'file' } }] },
    {
      role: 'assistant',
      content: [
        { type: 'thinking', thinking: 'hidden', signature: 'sample' },
        { type: 'text', text: 'partial' },
      ],
    },
  ],
  thinking: { type: 'disabled' },
  title: { enabled: true },
  safety_check: { level: 'high' },
  tools: [{ type: 'deepseek_read_url' }],
}

/** 验证官方域名严格判定规则（含首尾空白与 `/v1/messages` 兼容）、三态路由分类与 `buildAnthropicBody` 清洗逻辑。 */
test('Anthropic official modes keep the exact HTTPS origin and recognized root paths', () => {
  for (const address of [
    root,
    root + '/',
    root + '/v1',
    root + '/v1/',
    root + '/v1/messages',
    '  ' + root + '/v1/messages/  ',
  ]) {
    assert.equal(isOfficialAnthropic(address), true)
    assert.equal(resolveAnthropicRoutingMode(address, 'api-key'), 'official')
  }
  for (const address of [
    root + '.invalid',
    root + ':123',
    root + '/proxy',
    'http://api.anthropic.com',
    'https://gateway.invalid',
  ]) {
    assert.equal(isOfficialAnthropic(address), false)
  }
  assert.equal(resolveAnthropicRoutingMode('https://api.deepseek.com', 'api-key'), 'deepseek_ext')
  assert.equal(
    resolveAnthropicRoutingMode('https://gateway.invalid/anthropic/v1', 'api-key'),
    'deepseek_ext'
  )
  assert.equal(
    resolveAnthropicRoutingMode('https://gateway.invalid/v1', 'api-key'),
    'standard_proxy'
  )
  const body = buildAnthropicBody(sample)
  assert.equal(body.stream, true)
  assert.equal(body.max_tokens, 8192)
  assert.deepEqual(
    body.messages.map((m) => m.role),
    ['user', 'assistant', 'user']
  )
  assert.equal(body.messages[0].content.length, 2)
  assert.deepEqual(body.messages[1].content, [{ type: 'text', text: 'partial' }])
  for (const key of ['tools', 'title', 'system', 'safety_check', 'thinking'])
    assert.equal(key in body, false)
})

/** 对比验证 `official`、`deepseek_ext` 与 `standard_proxy` 三态在密钥校验、文件上传/删除、SSE 流式消息及云端 ASR 可用性上的完整协议契约。 */
for (const mode of ['official', 'deepseek_ext', 'standard_proxy']) {
  test('verification, files, stream and deletion use the ' + mode + ' protocol', async (t) => {
    const isOfficial = mode === 'official'
    const isStandard = mode === 'standard_proxy'
    const isAnthropicWire = isOfficial || isStandard
    const originHost = isOfficial ? root : 'https://gateway.invalid'
    const configuredBase =
      mode === 'deepseek_ext' ? originHost + '/anthropic/v1/' : originHost + '/v1/'
    const prefix = mode === 'deepseek_ext' ? '/anthropic/v1' : '/v1'
    useSettings.setState({
      authMode: 'api-key',
      apiProtocol: 'anthropic',
      apiBaseUrl: configuredBase,
      apiKey: 'fixture',
    })
    const paths = []
    t.mock.method(globalThis, 'fetch', async (url, init) => {
      const { origin, pathname } = new URL(url)
      assert.equal(origin, originHost)
      assert.equal(init.redirect, 'error')
      paths.push(init.method + ' ' + pathname)
      const headers = new Headers(init.headers)
      assert.equal(headers.has('anthropic-version'), isAnthropicWire)
      assert.equal(headers.has('anthropic-dangerous-direct-browser-access'), isOfficial)
      assert.equal(headers.has('x-api-key'), isAnthropicWire || !pathname.endsWith('/models'))
      if (pathname.endsWith('/models')) {
        return isStandard ? new Response('', { status: 404 }) : Response.json({ data: [] })
      }
      assert.equal(headers.has('anthropic-beta'), true)
      if (pathname.endsWith('/files')) {
        assert.equal(init.body.has('purpose'), !isAnthropicWire)
        return Response.json({ id: 'file' })
      }
      if (pathname.endsWith('/messages')) {
        const body = JSON.parse(init.body)
        assert.equal(body.max_tokens, isAnthropicWire ? 8192 : undefined)
        assert.equal(Boolean(body.title), !isAnthropicWire)
        return new Response('event: message_stop\ndata: {"type":"message_stop"}\n\n', {
          headers: { 'Content-Type': 'text/event-stream' },
        })
      }
      return Response.json({})
    })
    if (isOfficial) {
      assert.equal(canUseCloudAsr(), false)
      await refreshBalance({ force: true })
    }
    await verifyApiKey('fixture')
    const uploaded = await uploadFile('fixture', new File(['sample'], 'sample.txt'), 'user_data')
    const events = []
    for await (const event of streamMessage('fixture', sample, new AbortController().signal))
      events.push(event.type)
    assert.deepEqual(events, ['message_stop'])
    await deleteFile('fixture', uploaded.id)
    assert.deepEqual(paths, [
      isAnthropicWire ? 'GET /v1/models' : 'GET /models',
      'POST ' + prefix + '/files',
      'POST ' + prefix + '/messages',
      'DELETE ' + prefix + '/files/file',
    ])
  })
}
