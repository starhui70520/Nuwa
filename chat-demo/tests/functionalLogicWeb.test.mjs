/**
 * 模块职责：Web 功能逻辑审计缺陷（FL-03/07/13/16/17/26/28/29/50/51/53/54）离线回归测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs` 的内存 IndexedDB、离线网络沙盒与内存 localStorage，覆盖 `view.ts`、`reply.ts`、
 * `billing.ts`、`api/usage.ts`、`streamReply.ts`、`store.ts`、`attachments.ts`、`drafts.ts`、`shareSession.ts`、`db.ts`、
 * `compaction.ts`、`compactionCoordinator.ts`、`sessionStore.ts`、`useVoiceInput.ts`、`App.tsx` 与 `readAloud.ts`。
 * 核心约束：
 * 1. 全部用例纯离线、确定性执行，绝不发起真实网络请求或读写真实凭据；
 * 2. 每项断言均针对真实生产导出函数/状态流转，只有 FL-26 的 React 钩子副作用因 Node 无 DOM 渲染器采用源码顺序静态断言。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { setImmediate as turn } from 'node:timers/promises'
import { attachment, conversation, memory } from './fixtures.mjs'

globalThis.window = {
  setTimeout: () => 0,
  clearTimeout() {},
  addEventListener() {},
  removeEventListener() {},
}
globalThis.document = { visibilityState: 'hidden', addEventListener() {}, removeEventListener() {} }
globalThis.requestAnimationFrame = () => 0
globalThis.cancelAnimationFrame = () => {}

const { useSettings } = await import('../src/services/settings.ts')
const { buildReplyView } = await import('../src/services/chat/view.ts')
const { applyEvent } = await import('../src/services/chat/reply.ts')
const {
  calculateReplyBilling,
  isDeepSeekBillableModel,
  isReplyBillingSupported,
  resolveBillingTier,
} = await import('../src/services/chat/billing.ts')
const { accumulateContinuationUsage } = await import('../src/services/api/usage.ts')
const { uploadAttachment, useUploads } = await import('../src/services/attachments.ts')
const { useDrafts } = await import('../src/services/chat/drafts.ts')
const { buildSessionFromShare } = await import('../src/services/chat/history/shareSession.ts')
const {
  buildSessionHandoffText,
  cacheCompactionDocText,
  clearCompactionDocTextCache,
  estimateTextTokens,
  generateCompactionSpan,
  inspectContextStats,
  projectContextItems,
  selectBatchCompactionTargets,
} = await import('../src/services/chat/compaction.ts')
const { setPlatformCompactionEnabled } = await import('../src/services/chat/compactionConsent.ts')
const { useChatStore, continueReply, selectMessageVersion, selectSession, compactSession } =
  await import('../src/services/chat/store.ts')
const {
  deleteSession,
  saveSession,
  searchSessionIdsByContent,
} = await import('../src/services/chat/db.ts')
const { toSessionSummary } = await import('../src/services/chat/types.ts')
const { toggleReadAloud, stopReadAloud, useReadAloud } =
  await import('../src/services/speech/readAloud.ts')

/** 将 API Key 模式切到指定 OpenAI 兼容端点与密钥。 */
const activateOpenAI = (apiKey = 'fl-key-a', apiBaseUrl = 'https://offline.invalid/v1') =>
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'openai',
    apiBaseUrl,
    apiKey,
    apiModel: 'deepseek-flash',
  })

/** 轮询等待异步存储/流状态满足条件。 */
async function waitFor(predicate, label = 'condition', attempts = 300) {
  for (let i = 0; i < attempts; i++) {
    if (predicate()) {
      return
    }
    await turn()
  }
  assert.fail('timed out waiting for ' + label)
}

/** 构造 OpenAI 兼容 SSE 响应：正文帧 + 末帧 usage + [DONE]。 */
function openAISSE(text, usage) {
  const chunks = [
    { choices: [{ delta: { content: text }, finish_reason: 'stop' }] },
    ...(usage ? [{ choices: [], usage }] : []),
  ]
  return new Response(
    chunks.map((chunk) => 'data: ' + JSON.stringify(chunk) + '\n\n').join('') + 'data: [DONE]\n\n',
    { headers: { 'Content-Type': 'text/event-stream' } }
  )
}

/** 验证 FL-03：思考模式下续写产生的 [Thinking_1, Text_1, Thinking_2, Text_2] 不再把首段正文吞入折叠步骤。 */
test('FL-03 continuation text before a second thinking block stays in the answer while tool preamble stays folded', () => {
  const reply = {
    ...conversation('fl03', 1).messages[1],
    blocks: [
      { type: 'thinking', thinking: '第一段思考', startedAt: 1, endedAt: 2 },
      { type: 'text', text: '第一段正文。' },
      { type: 'thinking', thinking: '第二段思考', startedAt: 3, endedAt: 4 },
      { type: 'text', text: '第二段正文。' },
    ],
  }
  const view = buildReplyView(reply, false)
  assert.equal(view.answer?.text, '第一段正文。第二段正文。')
  assert.equal(
    view.steps.some((step) => step.type === 'text'),
    false,
    '已落定的续写前正文不得回退为 preamble'
  )
  assert.equal(view.steps.filter((step) => step.type === 'thinking').length, 2)

  const toolReplies = [
    {
      ...reply,
      blocks: [
        { type: 'thinking', thinking: '准备搜索', startedAt: 1, endedAt: 2 },
        { type: 'text', text: '工具调用前说明。' },
        {
          type: 'server_tool_use',
          id: 'srvtoolu_fl03',
          name: 'deepseek_web_search',
          input: { action: 'search', queries: ['测试'] },
          caller: { type: 'direct' },
          kind: 'search',
        },
        {
          type: 'web_search_tool_result',
          tool_use_id: 'srvtoolu_fl03',
          kind: 'search',
          content: [],
        },
        { type: 'thinking', thinking: '整理结果', startedAt: 5, endedAt: 6 },
        { type: 'text', text: '最终正文。' },
      ],
    },
  ]
  const toolView = buildReplyView(toolReplies[0], false)
  assert.equal(toolView.answer?.text, '最终正文。')
  assert.equal(
    toolView.steps.some((step) => step.type === 'text' && step.markdown === '工具调用前说明。'),
    true
  )
})

/** 验证 FL-54：第 2 段 0-based end_index 必须按前段已落定正文长度校正，不得错插进第 1 段。 */
test('FL-54 continuation annotations add the prior segment offset before splitting trailing text', () => {
  const first = { type: 'text', text: '第一段正文。' }
  let reply = {
    ...conversation('fl54', 1).messages[1],
    status: 'streaming',
    blocks: [first],
  }
  const priorTextBlocks = new Set(reply.blocks.filter((block) => block.type === 'text'))
  const indexes = new Map()
  reply = applyEvent(
    reply,
    { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } },
    10,
    indexes,
    { priorTextBlocks }
  )
  reply = applyEvent(
    reply,
    { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '第二段正文。' } },
    11,
    indexes,
    { priorTextBlocks }
  )
  reply = applyEvent(
    reply,
    {
      type: 'openai_text_annotations',
      annotations: [{ url: 'https://cite.invalid/a', title: '来源A', end_index: 2 }],
    },
    12,
    indexes,
    { priorTextBlocks }
  )
  const texts = reply.blocks.filter((block) => block.type === 'text')
  assert.deepEqual(
    texts.map((block) => block.text),
    ['第一段正文。第二', '段正文。']
  )
  assert.equal(texts[0].citations?.[0]?.url, 'https://cite.invalid/a')
  assert.equal(texts[1].citations?.length ?? 0, 0)

  // 第 2 段先思考再输出正文时，末尾连续文本块只有本段正文，偏移不应被前段长度污染。
  const prior2 = new Set([first])
  let second = { ...conversation('fl54b', 1).messages[1], status: 'streaming', blocks: [first] }
  const indexes2 = new Map()
  second = applyEvent(
    second,
    { type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: '' } },
    20,
    indexes2,
    { priorTextBlocks: prior2 }
  )
  second = applyEvent(
    second,
    { type: 'content_block_delta', index: 0, delta: { type: 'thinking_delta', thinking: '再想' } },
    21,
    indexes2,
    { priorTextBlocks: prior2 }
  )
  second = applyEvent(
    second,
    { type: 'content_block_start', index: 1, content_block: { type: 'text', text: '' } },
    22,
    indexes2,
    { priorTextBlocks: prior2 }
  )
  second = applyEvent(
    second,
    { type: 'content_block_delta', index: 1, delta: { type: 'text_delta', text: '新段正文。' } },
    23,
    indexes2,
    { priorTextBlocks: prior2 }
  )
  second = applyEvent(
    second,
    {
      type: 'openai_text_annotations',
      annotations: [{ url: 'https://cite.invalid/b', title: '来源B', end_index: 2 }],
    },
    24,
    indexes2,
    { priorTextBlocks: prior2 }
  )
  const texts2 = second.blocks.filter((block) => block.type === 'text')
  assert.deepEqual(
    texts2.map((block) => block.text),
    ['第一段正文。', '新段', '正文。']
  )
})

/** 验证 FL-07/FL-13：续写回灌 recalledMemory.blockText、累计两段 usage 并保留单次请求上下文口径；失败时保留首段消耗。 */
test('FL-07/FL-13 continuation replays recalled memory, accumulates usage and keeps base usage on failure', async () => {
  activateOpenAI('fl-continue-key')
  const session = conversation('fl13-ok', 1)
  const question = session.messages[0]
  const previous = session.messages[1]
  const recalledBlock = '<recalled_memory>第一段命中的历史原文</recalled_memory>'
  Object.assign(previous, {
    model: 'deepseek-v4.1-flash',
    status: 'stopped',
    stopReason: 'max_tokens',
    prefix: true,
    blocks: [{ type: 'text', text: '第一段正文。' }],
    usage: {
      input_tokens: 400_000,
      cache_creation_input_tokens: 0,
      cache_read_input_tokens: 100_000,
      output_tokens: 1000,
    },
    recalledMemory: { roundNumbers: [1], spanTitles: ['记忆'], blockText: recalledBlock },
  })
  question.content = '请继续写'
  useChatStore.setState({
    ready: true,
    activeId: session.id,
    sessions: [toSessionSummary(session)],
    sessionCache: { [session.id]: session },
  })
  const bodies = []
  const previousFetch = globalThis.fetch
  globalThis.fetch = async (url, init) => {
    assert.match(String(url), /\/chat\/completions$/)
    bodies.push(JSON.parse(init.body))
    return openAISSE('第二段正文。', {
      prompt_tokens: 500_000,
      completion_tokens: 500,
      prompt_tokens_details: { cached_tokens: 100_000 },
    })
  }
  try {
    continueReply(session.id, previous.id)
    await waitFor(() => {
      const current = useChatStore.getState().sessionCache[session.id]?.messages.at(-1)
      return current && current.status !== 'pending' && current.status !== 'streaming'
    }, 'continuation completion')
    const done = useChatStore.getState().sessionCache[session.id].messages.at(-1)
    assert.equal(done.status, 'done', JSON.stringify(done.error))
    assert.equal(
      done.blocks.filter((block) => block.type === 'text').map((block) => block.text).join(''),
      '第一段正文。第二段正文。'
    )
    assert.equal(done.recalledMemory?.blockText, recalledBlock)

    // 请求里的当前提问必须回灌首段 recalledMemory.blockText，保证续写不失忆且前缀字节一致。
    const lastUser = bodies[0].messages.filter((item) => item.role === 'user').at(-1)
    const userText =
      typeof lastUser.content === 'string'
        ? lastUser.content
        : lastUser.content.map((block) => block.text ?? '').join('')
    assert.equal(userText, `${recalledBlock}\n\n请继续写`)

    assert.deepEqual(done.usage, {
      input_tokens: 800_000,
      cache_creation_input_tokens: 0,
      cache_read_input_tokens: 200_000,
      output_tokens: 1500,
      lastRequest: {
        input_tokens: 400_000,
        cache_creation_input_tokens: 0,
        cache_read_input_tokens: 100_000,
        output_tokens: 500,
      },
    })
    const estimate = calculateReplyBilling({
      usage: done.usage,
      model: 'deepseek-v4.1-flash',
      timestampMs: Date.UTC(2026, 0, 5, 4, 0, 0),
      isFree: false,
    })
    // 费用按两段累计：cacheHit=200k、cacheMiss=800k、output=1500；上下文占比只看最后一段 500500 tokens。
    assert.equal(estimate.cacheHitTokens, 200_000)
    assert.equal(estimate.cacheMissTokens, 800_000)
    assert.equal(estimate.outputTokens, 1500)
    assert.equal(estimate.totalContextTokens, 500_500)
    assert.equal(estimate.contextPercent, 50)
    assert.ok(estimate.cacheHitCost + estimate.cacheMissCost + estimate.outputCost > 0)
  } finally {
    globalThis.fetch = previousFetch
  }

  // 第 2 段失败：首段 usage 与正文必须完整保留，绝不能被 usage: undefined 清零。
  const failedSession = conversation('fl13-fail', 1)
  const failedPrev = failedSession.messages[1]
  Object.assign(failedPrev, {
    model: 'deepseek-v4.1-flash',
    status: 'stopped',
    stopReason: 'max_tokens',
    prefix: true,
    blocks: [{ type: 'text', text: '首段已消耗。' }],
    usage: {
      input_tokens: 12_345,
      cache_creation_input_tokens: 0,
      cache_read_input_tokens: 678,
      output_tokens: 90,
    },
  })
  useChatStore.setState({
    ready: true,
    activeId: failedSession.id,
    sessions: [toSessionSummary(failedSession)],
    sessionCache: { [failedSession.id]: failedSession },
  })
  globalThis.fetch = async () =>
    Response.json({ error: { message: 'synthetic upstream failure' } }, { status: 500 })
  try {
    continueReply(failedSession.id, failedPrev.id)
    await waitFor(() => {
      const current = useChatStore.getState().sessionCache[failedSession.id]?.messages.at(-1)
      return current && current.status !== 'pending' && current.status !== 'streaming'
    }, 'failed continuation settlement')
    const failed = useChatStore.getState().sessionCache[failedSession.id].messages.at(-1)
    assert.equal(failed.status, 'error')
    assert.deepEqual(failed.usage, {
      input_tokens: 12_345,
      cache_creation_input_tokens: 0,
      cache_read_input_tokens: 678,
      output_tokens: 90,
    })
    assert.equal(
      failed.blocks.filter((block) => block.type === 'text').map((block) => block.text).join(''),
      '首段已消耗。'
    )
  } finally {
    globalThis.fetch = previousFetch
  }
})

/** 验证 FL-16：仅 DeepSeek/RankAI 白名单模型与明确来源可展示人民币账单，第三方历史消息与 *-pro 不再误计费。 */
test('FL-16 billing whitelist rejects third-party legacy messages and no longer treats any *pro* model as DeepSeek pro', () => {
  activateOpenAI('fl-bill-key', 'https://api.deepseek.com/v1')
  for (const thirdParty of ['gemini-2.5-pro', 'o3-pro', 'claude-3-5-sonnet', 'gpt-4o-pro', 'local/deepseek-r1:8b']) {
    assert.equal(isDeepSeekBillableModel(thirdParty), false, thirdParty)
    assert.equal(resolveBillingTier(thirdParty), 'flash', thirdParty)
    assert.equal(
      isReplyBillingSupported({ model: thirdParty, usage: { input_tokens: 1, output_tokens: 1 } }),
      false,
      'legacy third-party must stay hidden even when current settings are DeepSeek: ' + thirdParty
    )
  }
  for (const billable of ['deepseek-flash', 'deepseek-chat', 'deepseek-reasoner', 'deepseek-v4.1-flash', 'deepseek-v4-pro']) {
    assert.equal(isDeepSeekBillableModel(billable), true, billable)
    assert.equal(
      isReplyBillingSupported({ model: billable, usage: { input_tokens: 1, output_tokens: 1 } }),
      true,
      billable
    )
  }
  assert.equal(resolveBillingTier('deepseek-v4-pro'), 'pro')
  assert.equal(resolveBillingTier('deepseek-v4.1-pro'), 'pro')
  assert.equal(resolveBillingTier('deepseek-v4.1-flash'), 'flash')
  assert.equal(resolveBillingTier('deepseek-flash'), 'flash')
  assert.equal(isReplyBillingSupported({ model: 'gpt-4o', usage: undefined }), false)
  // 明确来源标记优先于模型名（例如第三方网关透传的旧消息带明确 deepseek 来源）。
  assert.equal(
    isReplyBillingSupported({
      model: 'some-gateway-alias',
      billingSource: 'deepseek',
      usage: { input_tokens: 1 },
    }),
    true
  )
  assert.equal(
    isReplyBillingSupported({
      model: 'some-gateway-alias',
      billingSource: 'rankai',
      usage: { input_tokens: 1 },
    }),
    true
  )
})

/** 验证 FL-17：切渠道中止上传必须写入可重试错误而非永久上传中；旧渠道 retryable:false 在换渠道后解除锁死。 */
test('FL-17 channel switch abort yields retryable error and old non-retryable draft failures unlock on provider change', async () => {
  activateOpenAI('fl17-key-a')
  const previousFetch = globalThis.fetch
  let uploadStarted = false
  globalThis.fetch = async (url, init) => {
    if (String(url).includes('/user/balance')) {
      return Response.json({ error: { message: 'offline' } }, { status: 404 })
    }
    uploadStarted = true
    return new Promise((_resolve, reject) => {
      init.signal.addEventListener('abort', () => reject(new DOMException('Aborted', 'AbortError')), {
        once: true,
      })
    })
  }
  try {
    const pending = uploadAttachment('fl17-key-a', 'fl17-abort-task', new Blob(['abc']), 'doc.pdf', false)
    pending.catch(() => {})
    await waitFor(() => uploadStarted, 'upload fetch start')
    activateOpenAI('fl17-key-b')
    await assert.rejects(pending, (error) => error?.name === 'AbortError')
    const abortedTask = useUploads.getState().tasks['fl17-abort-task']
    assert.equal(abortedTask?.status, 'error')
    assert.equal(abortedTask.retryable, true)
    assert.equal(abortedTask.error?.key, 'attachmentScopeChanged')
  } finally {
    globalThis.fetch = previousFetch
  }

  // 草稿箱中旧中转不支持 /files 的不可重试失败：切到新渠道后应重置为可重试，不能再永久锁死。
  activateOpenAI('fl17-draft-key-a')
  const oldAttachment = {
    id: 'fl17-old-failed-attachment',
    file: new File(['old'], 'old.pdf', { type: 'application/pdf' }),
    isImage: false,
    previewUrl: null,
  }
  useDrafts.setState({
    drafts: new Map([[null, { text: '保留草稿', attachments: [oldAttachment] }]]),
  })
  useUploads.setState({
    tasks: {
      [oldAttachment.id]: {
        status: 'error',
        error: { key: 'uploadOpenAIFilesUnsupported' },
        retryable: false,
      },
    },
  })
  activateOpenAI('fl17-draft-key-b')
  const resetTask = useUploads.getState().tasks[oldAttachment.id]
  assert.equal(resetTask?.status, 'error')
  assert.equal(resetTask.retryable, true)
  assert.equal(resetTask.error?.key, 'uploadOpenAIFilesUnsupported')
  assert.equal(useDrafts.getState().drafts.get(null)?.attachments[0]?.id, oldAttachment.id)
  useUploads.setState({ tasks: {} })
  useDrafts.setState({ drafts: new Map() })
})

/** 验证 FL-26：录音 toggle 在进入 recording 之前停止 TTS，App 的停播副作用依赖同时覆盖登录态变化。 */
test('FL-26 voice toggle stops TTS before recording and App stops playback on logout', () => {
  const voiceSource = readFileSync(
    new URL('../src/components/chatInput/useVoiceInput.ts', import.meta.url),
    'utf8'
  )
  const toggleStart = voiceSource.indexOf('const toggle = useCallback')
  const stopCall = voiceSource.indexOf('stopReadAloud()', toggleStart)
  const recordingStart = voiceSource.indexOf("setStatus('recording')", toggleStart)
  assert.ok(toggleStart >= 0 && stopCall > toggleStart && recordingStart > stopCall)
  assert.match(voiceSource, /import \{ stopReadAloud \} from '\.\.\/\.\.\/services\/speech\/readAloud\.js'/)

  const appSource = readFileSync(new URL('../src/app/App.tsx', import.meta.url), 'utf8')
  assert.match(appSource, /useEffect\(stopReadAloud, \[activeId, authenticated\]\)/)
})

/** 验证 FL-50：切换兄弟分支版本时必须停止当前 TTS 朗读并释放音频上下文。 */
test('FL-50 selecting a sibling branch stops the active read-aloud playback', async (t) => {
  activateOpenAI('fl50-key')
  const session = conversation('fl50', 1)
  const alt = {
    id: 'fl50-alt-reply',
    parentId: 'uuid-1',
    role: 'assistant',
    model: null,
    status: 'done',
    prefix: false,
    createdAt: 9,
    blocks: [{ type: 'text', text: '另一版本回答' }],
  }
  session.messages.push(alt)
  session.updatedAt = 10
  useChatStore.setState({
    ready: true,
    activeId: session.id,
    sessions: [toSessionSummary(session)],
    sessionCache: { [session.id]: session },
  })
  let writes
  let closed = 0
  const sources = []
  const stream = new ReadableStream({
    start(controller) {
      writes = controller
    },
  })
  const previousFetch = globalThis.fetch
  globalThis.fetch = async (url) => {
    // 仅 TTS 请求返回音频流；设置变更触发的余额刷新等旁路请求不得复用同一流对象。
    if (String(url).endsWith('/tools/tts')) {
      return new Response(stream)
    }
    return Response.json({ error: { message: 'offline' } }, { status: 404 })
  }
  const previousAudio = globalThis.AudioContext
  globalThis.AudioContext = class {
    currentTime = 0
    createBuffer() {
      return { duration: 1, copyToChannel() {} }
    }
    createBufferSource() {
      return {
        connect() {},
        start() {
          sources.push(this)
        },
      }
    }
    async close() {
      closed++
    }
  }
  t.after(() => {
    stopReadAloud()
    globalThis.AudioContext = previousAudio
    globalThis.fetch = previousFetch
  })
  let readError
  toggleReadAloud('fl50-msg', 'hello', (error) => {
    readError = error
  })
  writes.enqueue(new Uint8Array([0, 1, 2]))
  writes.enqueue(new Uint8Array([3, 4]))
  await waitFor(
    () => useReadAloud.getState().status === 'playing' || Boolean(readError),
    'read-aloud playback start'
  )
  assert.equal(readError, undefined, String(readError?.message ?? readError))
  assert.equal(useReadAloud.getState().status, 'playing')
  assert.equal(sources.length, 2)
  selectMessageVersion(session.id, alt.id)
  assert.equal(useReadAloud.getState().status, 'idle')
  assert.equal(useReadAloud.getState().messageId, null)
  assert.equal(closed, 1)
  assert.equal(useChatStore.getState().sessionCache[session.id].messages.at(-1).id, alt.id)
})

/** 验证 FL-51：分享链接导入保留用户 FILE 附件占位与全部搜索/打开/页内查找/阅读链接工具片段，并能在视图中还原。 */
test('FL-51 share import keeps FILE attachment placeholders and search/read-link tool fragments', () => {
  const session = buildSessionFromShare('分享工具与附件', [
    {
      id: 1,
      parent_id: null,
      role: 'USER',
      fragments: [
        {
          type: 'FILE',
          files: [
            {
              id: 'external-must-not-be-reused',
              file_name: 'rules.md',
              file_size: 1234,
              is_image: false,
              nuwa_exclude_from_memory: true,
            },
            { id: 'img-1', file_name: 'photo.png', file_size: 99, is_image: true },
          ],
        },
        { type: 'REQUEST', content: '请阅读附件并搜索' },
      ],
    },
    {
      id: 2,
      parent_id: 1,
      role: 'ASSISTANT',
      status: 'FINISHED',
      thinking_enabled: true,
      search_enabled: true,
      fragments: [
        { type: 'THINK', content: '先检索再回答', elapsed_secs: 1.5 },
        {
          type: 'TOOL_SEARCH',
          status: 'FINISHED',
          queries: ['测试检索词'],
          results: [
            {
              url: 'https://search.example/a',
              title: '结果A',
              snippet: '摘要A',
              published_at: '2026-01-01',
              site_name: '示例站点',
              site_icon: null,
            },
          ],
        },
        {
          type: 'TOOL_OPEN',
          status: 'FINISHED',
          url: 'https://open.example/page',
          title: '打开的页面',
          published_at: '2026-01-02',
        },
        { type: 'TOOL_FIND', status: 'FAILED', pattern: '关键词' },
        {
          type: 'READ_LINK',
          results: [
            {
              url: 'https://read.example/doc',
              title: '阅读页',
              signature: 'sig-fl51',
              published_at: '2026-01-03',
            },
          ],
        },
        { type: 'RESPONSE', content: '最终回答' },
      ],
    },
  ])
  const [user, assistant] = session.messages
  assert.equal(user.role, 'user')
  assert.equal(user.files.length, 2)
  assert.equal(user.files[0].name, 'rules.md')
  assert.equal(user.files[0].size, 1234)
  assert.equal(user.files[0].isImage, false)
  assert.equal(user.files[0].excludeFromMemory, true)
  assert.equal(user.files[0].serverId, null)
  assert.notEqual(user.files[0].id, 'external-must-not-be-reused')
  assert.equal(user.files[1].name, 'photo.png')
  assert.equal(user.files[1].isImage, true)

  assert.equal(assistant.role, 'assistant')
  const kinds = assistant.blocks.map((block) => `${block.type}:${block.kind ?? ''}`)
  assert.deepEqual(kinds, [
    'thinking:',
    'server_tool_use:deep_search',
    'web_search_tool_result:deep_search',
    'server_tool_use:deep_search',
    'web_fetch_tool_result:deep_search',
    'server_tool_use:deep_search',
    'web_fetch_tool_result:deep_search',
    'server_tool_use:read_link',
    'web_fetch_tool_result:read_link',
    'text:',
  ])
  const searchUse = assistant.blocks[1]
  assert.deepEqual(searchUse.input, { action: 'search', queries: ['测试检索词'] })
  const searchResult = assistant.blocks[2]
  assert.equal(searchResult.content[0].url, 'https://search.example/a')
  assert.equal(searchResult.content[0].title, '结果A')
  assert.equal(searchResult.content[0].page_age, '2026-01-01')
  const openResult = assistant.blocks[4]
  assert.equal(openResult.content.type, 'web_fetch_result')
  assert.equal(openResult.content.url, 'https://open.example/page')
  const findUse = assistant.blocks[5]
  assert.deepEqual(findUse.input, { action: 'find_in_page', url: '', pattern: '关键词' })
  const findResult = assistant.blocks[6]
  assert.equal(findResult.content.type, 'web_fetch_tool_result_error')
  const readResult = assistant.blocks[8]
  assert.equal(readResult.signature, 'sig-fl51')
  assert.equal(readResult.content.url, 'https://read.example/doc')

  const view = buildReplyView(assistant, false)
  assert.equal(view.answer?.text, '最终回答')
  const searchStep = view.steps.find((step) => step.type === 'search')
  assert.ok(searchStep)
  assert.deepEqual(searchStep.queries, ['测试检索词'])
  assert.equal(searchStep.results[0].url, 'https://search.example/a')
  assert.ok(view.steps.some((step) => step.type === 'open' && step.pages[0].url === 'https://open.example/page'))
  assert.ok(view.steps.some((step) => step.type === 'find' && step.patterns[0].pattern === '关键词'))
  assert.ok(view.steps.some((step) => step.type === 'thinking'))
})

/** 验证 FL-53：侧边栏关键词搜索只匹配当前可见分支，隐藏分支中的命中不得造成“搜得到却找不到”。 */
test('FL-53 sidebar keyword search scans only the visible branch and ignores hidden siblings', async () => {
  const session = conversation('fl53-branch', 1)
  session.title = '分支搜索测试'
  session.messages.push(
    {
      id: 'fl53-hidden-user',
      parentId: 'uuid-2',
      role: 'user',
      content: 'hiddenbranchtoken',
      files: [],
      createdAt: 2,
    },
    {
      id: 'fl53-hidden-reply',
      parentId: 'fl53-hidden-user',
      role: 'assistant',
      model: null,
      status: 'done',
      prefix: false,
      createdAt: 2,
      blocks: [{ type: 'text', text: 'hiddenbranchreply' }],
    },
    {
      id: 'fl53-visible-user',
      parentId: 'uuid-2',
      role: 'user',
      content: '可见问题',
      files: [],
      createdAt: 3,
    },
    {
      id: 'fl53-visible-reply',
      parentId: 'fl53-visible-user',
      role: 'assistant',
      model: null,
      status: 'done',
      prefix: false,
      createdAt: 3,
      blocks: [{ type: 'text', text: 'visiblebranchtoken' }],
    }
  )
  session.messages.find((item) => item.id === 'uuid-2').selectedChildId = 'fl53-visible-user'
  session.messages.find((item) => item.id === 'fl53-visible-user').selectedChildId =
    'fl53-visible-reply'
  await saveSession(session)
  try {
    const hidden = await searchSessionIdsByContent('hiddenbranchtoken')
    assert.equal(hidden.has(session.id), false)
    const hiddenReply = await searchSessionIdsByContent('hiddenbranchreply')
    assert.equal(hiddenReply.has(session.id), false)
    const visible = await searchSessionIdsByContent('visiblebranchtoken')
    assert.equal(visible.has(session.id), true)
    const visibleQuestion = await searchSessionIdsByContent('可见问题')
    assert.equal(visibleQuestion.has(session.id), true)
  } finally {
    await deleteSession(session.id).catch(() => {})
  }
})

/** 验证 FL-28：交接文本优先注入活跃规则文档原文，并对跨块重复的 `### 0.` 口头规则去重。 */
test('FL-28 handoff text injects anchored rule originals first and deduplicates repeated oral rule sections', () => {
  clearCompactionDocTextCache()
  const ruleText = '全局规则原文独一无二：必须严格逐条遵循。'.repeat(20)
  const ruleFile = {
    ...attachment('fl28-rule-file', 5000),
    name: 'rules.md',
    isImage: false,
    mimeType: 'text/markdown',
  }
  const session = conversation('fl28-handoff', 6, { file: ruleFile })
  session.messages[0].files = [ruleFile]
  const oralRule = '### 0. 硬性格式\n- 每次回复只输出正文\n- 禁止使用括号'
  const spans = [
    { ...memory(1, 2, oralRule), docTypes: { [ruleFile.id]: 'rule_or_persona' } },
    { ...memory(3, 4, oralRule), docTypes: { [ruleFile.id]: 'rule_or_persona' } },
  ]
  cacheCompactionDocText(ruleFile.id, ruleText)
  try {
    const text = buildSessionHandoffText(session.messages, spans)
    assert.match(text, /## 全局规则与设定原文/)
    assert.match(text, /全局规则原文独一无二/)
    assert.match(text, /rules\.md/)
    assert.equal(text.split('每次回复只输出正文').length - 1, 1)
    assert.equal(text.split('禁止使用括号').length - 1, 1)
    assert.ok(text.length <= 36_000 + 100)
    // 去重后的口头规则不得因副本移除而把已覆盖轮次重新展开成原文。
    const projected = projectContextItems(session.messages, spans)
    assert.equal(projected.filter((item) => item.type === 'round').length, 2)
  } finally {
    clearCompactionDocTextCache()
  }
})

/** 验证 FL-29：冷启动/手动压缩前预热规则原文缓存，生成失败不污染全局缓存，净收益对称计入锚定成本。 */
test('FL-29 cold start and manual compaction count anchor tokens before compression; failed generation never caches rule originals', async () => {
  activateOpenAI('fl29-key')
  setPlatformCompactionEnabled(true)
  clearCompactionDocTextCache()
  const ruleText = '这是全程生效的规则原文：每次必须遵守格式。'.repeat(24)
  const ruleFile = {
    ...attachment('fl29-rule-file', ruleText.length),
    name: 'rules.md',
    isImage: false,
    mimeType: 'text/markdown',
  }
  const session = conversation('fl29-cold', 20)
  session.messages[0].files = [ruleFile]
  const compactions = [
    { ...memory(1, 3, '阶段摘要'), docTypes: { [ruleFile.id]: 'rule_or_persona' } },
  ]
  session.compactions = compactions
  await saveSession(session, [{ id: ruleFile.id, blob: new Blob([ruleText], { type: 'text/markdown' }) }])
  useChatStore.setState({
    ready: true,
    activeId: null,
    sessions: [toSessionSummary(session)],
    sessionCache: {},
    sessionLoadErrors: {},
  })
  try {
    // 1) 冷启动：ensureSessionLoaded 必须预热规则原文，状态栏统计直接包含 anchorTokens。
    selectSession(session.id)
    await waitFor(() => Boolean(useChatStore.getState().sessionCache[session.id]), 'cold session load')
    const loaded = useChatStore.getState().sessionCache[session.id]
    const visible = loaded.messages
    const coldStats = inspectContextStats(visible, compactions)
    const projected = projectContextItems(visible, compactions)
    const anchor = projected.find((item) => item.span?.title === '全局规则与设定原文锚定')
    assert.ok(anchor, 'anchored rule original expected in projected context')
    assert.match(anchor.span.summary, /规则原文/)
    assert.equal(
      coldStats.estimatedProjectedTokens,
      coldStats.uncompactedTokens + estimateTextTokens('阶段摘要') + estimateTextTokens(anchor.span.summary)
    )

    // 2) 手动压缩：缓存被清空后仍必须在 before 统计前预热锚定缓存，before 与预热后的口径一致。
    clearCompactionDocTextCache()
    const previousFetch = globalThis.fetch
    const calls = []
    globalThis.fetch = async (url, init) => {
      assert.match(String(url), /\/chat\/completions$/)
      calls.push(JSON.parse(init.body))
      return openAISSE('手动整理后的短摘要')
    }
    try {
      const outcome = await compactSession(session.id, 'manual')
      assert.ok(outcome.status === 'success' || outcome.status === 'partial', JSON.stringify(outcome))
      const after = useChatStore.getState().sessionCache[session.id]
      const report = after.compactionReport
      assert.ok(report && calls.length > 0)
      clearCompactionDocTextCache()
      cacheCompactionDocText(ruleFile.id, ruleText)
      const warmBefore = inspectContextStats(visible, compactions)
      assert.equal(report.before, warmBefore.estimatedProjectedTokens)
    } finally {
      globalThis.fetch = previousFetch
    }
  } finally {
    clearCompactionDocTextCache()
    await deleteSession(session.id).catch(() => {})
  }

  // 3) 生成响应验收前不得写入全局规则缓存：失败请求读取了规则文档也不得污染统计/投影。
  clearCompactionDocTextCache()
  const deferFile = {
    ...attachment('fl29-defer-file', 2000),
    name: 'rules.md',
    isImage: false,
    mimeType: 'text/markdown',
  }
  const deferSession = conversation('fl29-defer', 16, { file: deferFile })
  deferSession.messages[0].files = [deferFile]
  const deferTarget = selectBatchCompactionTargets(deferSession.messages)[0]
  const previousFetch = globalThis.fetch
  globalThis.fetch = async () =>
    new Response(
      'data: {"choices":[{"delta":{"content":"半句"},"finish_reason":"length"}]}\n\ndata: [DONE]\n\n',
      { headers: { 'Content-Type': 'text/event-stream' } }
    )
  try {
    await assert.rejects(
      generateCompactionSpan(deferTarget, 'manual', new AbortController().signal, () => ({
        text: ruleText,
        complete: true,
      }))
    )
    const probeSpan = {
      ...memory(1, deferTarget.rounds.length, '摘要'),
      docTypes: { [deferFile.id]: 'rule_or_persona' },
    }
    const probe = projectContextItems(deferSession.messages, [probeSpan])
    assert.equal(
      probe.some((item) => item.span?.title === '全局规则与设定原文锚定'),
      false,
      'rejected compaction must not pollute the global rule cache'
    )
  } finally {
    globalThis.fetch = previousFetch
  }

  // 4) 净收益校验对称计入锚定：新规则文档挤掉一份旧的大型锚定文档时，旧锚定省下的 Token 应计入真实收益。
  clearCompactionDocTextCache()
  const gainSession = conversation('fl29-gain', 20)
  const oldDocs = [1, 2, 3].map((index) => ({
    ...attachment(`fl29-gain-old-${index}`, 5000),
    name: `old-rule-${index}.md`,
    isImage: false,
    mimeType: 'text/markdown',
  }))
  const newDoc = {
    ...attachment('fl29-gain-new', 500),
    name: 'new-rule.md',
    isImage: false,
    mimeType: 'text/markdown',
  }
  gainSession.messages[0].files = oldDocs
  gainSession.messages[4].files = [newDoc]
  const oldSpan = {
    ...memory(1, 2, '旧阶段摘要'),
    docTypes: Object.fromEntries(oldDocs.map((file) => [file.id, 'rule_or_persona'])),
  }
  cacheCompactionDocText(oldDocs[0].id, '旧一号规则正文。'.repeat(500))
  cacheCompactionDocText(oldDocs[1].id, '旧二号规则正文。'.repeat(20))
  cacheCompactionDocText(oldDocs[2].id, '旧三号规则正文。'.repeat(20))
  const gainComps = [oldSpan]
  gainSession.compactions = gainComps
  const gainTarget = selectBatchCompactionTargets(gainSession.messages, gainComps)[0]
  assert.ok(gainTarget)
  globalThis.fetch = async () =>
    openAISSE('{"doc_types":{"fl29-gain-new":"rule_or_persona"}}\n' + '摘要'.repeat(500))
  try {
    // 旧校验只比较摘要与目标原文，会因摘要 650 tokens > 原文约 180 tokens 而错误拒收；
    // 对称计入被淘汰的旧大型锚定文档后，压缩净节省为正，必须被接纳。
    const gainSpan = await generateCompactionSpan(
      gainTarget,
      'manual',
      new AbortController().signal,
      (file) =>
        file.id === newDoc.id
          ? { text: '新规则正文。'.repeat(20), complete: true }
          : null
    )
    assert.equal(
      Object.values(gainSpan.docTypes ?? {}).includes('rule_or_persona'),
      true
    )
    assert.ok(gainSpan.summary.startsWith('摘要'))
  } finally {
    globalThis.fetch = previousFetch
    clearCompactionDocTextCache()
  }
})

/** 验证续写用量合并纯函数的边界：任一段缺失时保留基线、lastRequest 只保留最后一段、工具调用计数累加。 */
test('accumulateContinuationUsage keeps base on empty segments and sums tool counters', () => {
  const base = {
    input_tokens: 10,
    cache_creation_input_tokens: 2,
    cache_read_input_tokens: 3,
    output_tokens: 4,
    server_tool_use: { web_search_requests: 1, tool_search: 0 },
  }
  assert.equal(accumulateContinuationUsage(base, undefined), base)
  assert.equal(accumulateContinuationUsage(undefined, base), base)
  const merged = accumulateContinuationUsage(base, {
    input_tokens: 5,
    cache_creation_input_tokens: 1,
    cache_read_input_tokens: 7,
    output_tokens: 8,
    server_tool_use: { web_search_requests: 2, tool_search: 1 },
  })
  assert.deepEqual(merged, {
    input_tokens: 15,
    cache_creation_input_tokens: 3,
    cache_read_input_tokens: 10,
    output_tokens: 12,
    server_tool_use: { web_search_requests: 3, tool_search: 1 },
    lastRequest: {
      input_tokens: 5,
      cache_creation_input_tokens: 1,
      cache_read_input_tokens: 7,
      output_tokens: 8,
    },
  })
})
