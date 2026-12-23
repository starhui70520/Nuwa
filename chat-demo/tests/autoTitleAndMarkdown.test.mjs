import test from 'node:test'
import assert from 'node:assert/strict'

const memoryStorage = () => {
  const store = new Map()
  return {
    getItem: (key) => (store.has(key) ? store.get(key) : null),
    setItem: (key, value) => { store.set(key, String(value)) },
    removeItem: (key) => { store.delete(key) },
    clear: () => { store.clear() },
  }
}

if (typeof globalThis.localStorage === 'undefined') {
  Object.defineProperty(globalThis, 'localStorage', { value: memoryStorage(), configurable: true })
}
if (typeof globalThis.__API_ORIGIN__ === 'undefined') {
  globalThis.__API_ORIGIN__ = 'https://api.deepseek.com'
}
if (typeof globalThis.__APP_VERSION__ === 'undefined') {
  globalThis.__APP_VERSION__ = '0.4.2'
}

const { effectiveAutoGenerateTitle, RANKAI_BASE_URL, RANKAI_MODEL, setAutoGenerateTitle, useSettings } = await import('../src/services/settings.ts')
const { ApiError } = await import('../src/services/api/client.ts')
const {
  buildAutoTitlePrompt,
  generateSessionTitleNow,
  isAutoTitleModelUnavailableError,
  resolveAutoTitleModels,
  sanitizeGeneratedTitle,
} = await import('../src/services/chat/autoTitle.ts')
const { formatSessionAsMarkdown, formatSessionsAsMarkdown } = await import('../src/services/chat/backup.ts')

test('NW-B8DTRZ Web auto-generate title defaults on across all channels and honors explicit off', () => {
  localStorage.clear()
  useSettings.setState({ authMode: 'deepseek-account', autoGenerateTitle: null })
  assert.equal(effectiveAutoGenerateTitle(), true)

  useSettings.setState({ authMode: 'api-key', autoGenerateTitle: null })
  assert.equal(effectiveAutoGenerateTitle(), true)

  useSettings.setState({ authMode: 'rankai-free', autoGenerateTitle: null })
  assert.equal(effectiveAutoGenerateTitle(), true)

  setAutoGenerateTitle(false)
  assert.equal(effectiveAutoGenerateTitle(), false)
  assert.equal(localStorage.getItem('chat-demo:auto-generate-title'), 'false')

  useSettings.setState({ authMode: 'deepseek-account' })
  assert.equal(effectiveAutoGenerateTitle(), false)

  setAutoGenerateTitle(true)
  assert.equal(effectiveAutoGenerateTitle(), true)
  assert.equal(localStorage.getItem('chat-demo:auto-generate-title'), 'true')
})

test('NW-B8DTRZ Web title sanitization strips think tags, prefixes, quotes/brackets, placeholders, punctuation and clamps length', () => {
  assert.equal(
    sanitizeGeneratedTitle('<think>先思考</think>\n### 标题：《Markdown 导出方案》。'),
    'Markdown 导出方案'
  )
  assert.equal(sanitizeGeneratedTitle('小说标题：《月球上的园丁》'), '月球上的园丁')
  assert.equal(sanitizeGeneratedTitle('  "Hello World!"  '), 'Hello World')
  assert.equal(Array.from(sanitizeGeneratedTitle('一'.repeat(45))).length, 32)
  assert.equal(sanitizeGeneratedTitle('<think>only thinking</think>'), '')
  assert.equal(sanitizeGeneratedTitle('<think>unclosed thinking'), '')
  assert.equal(sanitizeGeneratedTitle('新对话'), '')

  const prompt = buildAutoTitlePrompt('q'.repeat(1000))
  assert.ok(prompt.includes('User request:\n'))
  assert.ok(!prompt.includes('Assistant:'))
  assert.ok(prompt.includes('Concise title:'))
  assert.ok(prompt.length < 900)
})

test('NW-SWLCNR Web formatSessionAsMarkdown & formatSessionsAsMarkdown preserve rounds, attachments, and thinking', () => {
  const s1 = {
    id: 's1',
    title: '架构评审',
    createdAt: 1000,
    updatedAt: 2000,
    rootMessageId: 'u1',
    messages: [
      {
        id: 'u1',
        role: 'user',
        content: '请评审流式导出设计',
        files: [{ id: 'f1', serverId: null, name: 'spec.pdf', mimeType: 'application/pdf', size: 128, isImage: false }],
        createdAt: 1000,
        parentId: null,
        selectedChildId: 'a1',
      },
      {
        id: 'a1',
        role: 'assistant',
        model: 'gpt-4o',
        prefix: false,
        status: 'done',
        stopReason: 'end_turn',
        blocks: [
          { type: 'thinking', thinking: '先评估大历史内存占用' },
          { type: 'text', text: '建议逐条流式写入 Markdown 文档。', citations: [] },
        ],
        createdAt: 1500,
        parentId: 'u1',
      },
    ],
  }
  const s2 = {
    id: 's2',
    title: '',
    createdAt: 3000,
    updatedAt: 4000,
    rootMessageId: 'u2',
    messages: [
      {
        id: 'u2',
        role: 'user',
        content: '第二段对话',
        files: [],
        createdAt: 3000,
        parentId: null,
        selectedChildId: 'a2',
      },
      {
        id: 'a2',
        role: 'assistant',
        model: 'gpt-4o',
        prefix: false,
        status: 'done',
        stopReason: 'end_turn',
        blocks: [{ type: 'text', text: '收到。', citations: [] }],
        createdAt: 3500,
        parentId: 'u2',
      },
    ],
  }

  const single = formatSessionAsMarkdown(s1)
  assert.ok(single.includes('# 架构评审'))
  assert.ok(single.includes('## 第 1 轮'))
  assert.ok(single.includes('*附件：spec.pdf*'))
  assert.ok(single.includes('<summary>深度思考</summary>'))
  assert.ok(single.includes('先评估大历史内存占用'))
  assert.ok(single.includes('建议逐条流式写入 Markdown 文档。'))

  const multi = formatSessionsAsMarkdown([s1, s2])
  assert.ok(multi.includes('# 架构评审'))
  assert.ok(multi.includes('\n\n---\n\n'))
  assert.ok(multi.includes('# 未命名对话'))
  assert.ok(multi.includes('收到。'))
})

test('RankAI title generation prefers MiniCPM-V-4.7-35B-A3B and falls back to active model on 404 model_not_available', async () => {
  localStorage.clear()
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'openai',
    apiBaseUrl: RANKAI_BASE_URL,
    apiModel: RANKAI_MODEL,
    apiKey: 'sk-rankai-title',
    autoGenerateTitle: true,
  })
  assert.deepEqual(resolveAutoTitleModels(RANKAI_MODEL), {
    primary: 'MiniCPM-V-4.7-35B-A3B',
    fallback: RANKAI_MODEL,
  })
  assert.deepEqual(
    resolveAutoTitleModels('gpt-4o-mini', {
      ...useSettings.getState(),
      apiBaseUrl: 'https://api.openai.com/v1',
      apiModel: 'gpt-4o-mini',
    }),
    { primary: 'gpt-4o-mini', fallback: null }
  )
  assert.equal(
    isAutoTitleModelUnavailableError(
      new ApiError('http', 'The model is not included in an active package.', 404, 'model_not_available')
    ),
    true
  )
  assert.equal(isAutoTitleModelUnavailableError(new ApiError('http', 'Unauthorized', 401)), false)

  // Verify rankai-free honors MiniCPM-V-4.7-35B-A3B without client.ts overwriting it, and falls back immediately on 404
  useSettings.setState({
    authMode: 'rankai-free',
    rcAccessToken: 'tok',
    rcUser: { id: 'u1', username: 'u1', nickname: 'u1', avatar_url: null, primary_email: 'u1@example.com' },
    rcRankaiApiKey: 'sk-rankai-managed',
    autoGenerateTitle: true,
  })
  const sentModels = []
  const session = { id: 's-title', title: '', createdAt: 1, updatedAt: 1, messages: [] }
  const originalFetch = globalThis.fetch
  globalThis.fetch = async (_url, init) => {
    const body = JSON.parse(String(init.body))
    sentModels.push(body.model)
    if (body.model === 'MiniCPM-V-4.7-35B-A3B') {
      return new Response(
        JSON.stringify({
          error: { code: 'model_not_available', message: 'The model is not included in an active package.' },
        }),
        { status: 404, headers: { 'content-type': 'application/json' } }
      )
    }
    const sse = 'data: {"choices":[{"delta":{"content":"月球上的花"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n'
    return new Response(sse, { status: 200, headers: { 'content-type': 'text/event-stream' } })
  }
  try {
    const title = await generateSessionTitleNow({
      sessionId: session.id,
      question: '写一篇关于月球上机器人的短篇小说',
      model: RANKAI_MODEL,
      getSession: () => session,
      updateSession: (_id, update) => Object.assign(session, update(session)),
      persist: () => {},
      isImporting: () => false,
      isDeleted: () => false,
    })
    assert.equal(title, '月球上的花')
    assert.equal(session.title, '月球上的花')
    assert.deepEqual(sentModels, ['MiniCPM-V-4.7-35B-A3B', RANKAI_MODEL])
  } finally {
    globalThis.fetch = originalFetch
  }
})
