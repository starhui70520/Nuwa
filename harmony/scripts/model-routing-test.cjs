'use strict'

/**
 * 模块职责：多渠道模型路由、平台赞助压缩授权边界、语音端云通道隔离、Anthropic 官方/兼容代理协议头一致性及角色卡视觉导入（Vision）隐私确认测试套件。
 * 调用链与依赖：通过 `node:test` 运行，依赖 `./native-test-runtime.cjs` 与 `./native-test-stream.cjs` 联合测试 `NativeModelRoute`、`NativeChatClient`、`NativeChatAttachments`、`NativeApiCredential`、`NativeCharacterVision`、`HarmonySpeechOptions`、`HarmonySpeechRecognition` 与 `NativeChat`。
 * 核心约束：
 * 1. 普通聊天与角色记忆提取严格走当前选中渠道，而上下文压缩仅使用平台授权密钥且在 BYOK/本地/网页账号模式下必须获得绑定到当前端点的显式用户同意。
 * 2. 视觉导入角色卡在本地 JSON / PNG `tEXt` 元数据可用时零网络零弹窗直接解析；走大模型视觉识别前必须弹窗展示目标域名并重编码为剥离属性的缩放 JPEG，任何渠道切换或取消立即作废结果。
 * 3. Anthropic 三态：`*.deepseek.com` 与账号令牌走 `/anthropic/v1` 并保留 `safety_check`；仿官方域名与非 443 端口是标准代理，只走 `/v1/messages`，携带 `anthropic-version` 与 `x-api-key`，不注入 `/anthropic`。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { join } = require('node:path')
const { readFileSync } = require('node:fs')
const { sandbox, pageMethods, context, conversation, ets, transpile, util, componentMethods } = require('./native-test-runtime.cjs')
const { fakeResponses, event, finished, fragment } = require('./native-test-stream.cjs')

const remote = { authMode: 'api-key', protocol: 'openai', model: 'fixture', baseUrl: 'https://example.invalid/v1',
  apiKey: 'personal', search: true, thinking: true, attachmentBinding: 'first', autoCompactEnabled: true }
const local = { ...remote, apiKey: '', baseUrl: 'http://localhost:11434/v1' }
const managed = { ...remote, authMode: 'rankai-free' }
const account = { ...remote, authMode: 'deepseek-account' }

test('SYS-01 chat and memory use the active route while compaction uses only platform authorization', async () => {
  for (const settings of [remote, local, managed, account]) {
    const { api } = sandbox()
    const requests = []
    const page = pageMethods({ ...api, RANKAI_BASE_URL: 'https://managed.invalid', RANKAI_MODEL: 'free', RANKAI_API_KEY: 'platform',
      NativeChatClient: class {
        async send(config) { requests.push(config); throw new Error('unavailable') }
      } }, ['requestConfig', 'compactionRequestConfig', 'completedStudioHistory', 'extractCharacterMemoriesFromSession'])
    const chat = conversation(api, 1)
    const card = { id: 'role', name: 'Example', personality: '', persona: '', memories: [] }
    Object.assign(page, {
      settings, session: () => chat, history: { activeId: chat.id }, deletingSessionIds: new Set(),
      memoryExtractions: new Map(), characterById: () => card, toast() {}, label: zh => zh,
      isUsingRankAIFree: () => settings === managed, accountToken: () => 'account',
      activeRankAISecret: () => 'managed',
      bindingForSession: () => ({ mode: 'character_chat', characterId: 'role', sessionId: chat.id }),
    })
    const expected = page.requestConfig()
    assert.equal(expected.baseUrl, settings === account ? '' : settings === managed ? 'https://managed.invalid' : settings.baseUrl)
    assert.equal(expected.apiKey, settings === account ? '' : settings === managed ? 'managed' : settings.apiKey)
    assert.equal(expected.accountToken, settings === account ? 'account' : '')
    assert.equal(await page.extractCharacterMemoriesFromSession(card), 0)
    assert.equal(requests.length, 1)
    const compact = page.compactionRequestConfig()
    assert.equal(compact.apiKey, 'platform')
    assert.equal(compact.accountToken, '')
    assert.equal(compact.baseUrl, 'https://managed.invalid')
    assert.equal(compact.search, false)
    assert.equal(compact.thinking, false)
    for (const route of requests) {
      for (const key of ['baseUrl', 'apiKey', 'model', 'protocol', 'accountToken']) assert.equal(route[key], expected[key])
      assert.equal(route.search, false)
      assert.equal(route.thinking, false)
    }
    if (settings === managed) {
      page.activeRankAISecret = () => ''
      assert.equal(api.canRequestNativeModel(page.requestConfig()), false)
      assert.equal(await page.extractCharacterMemoriesFromSession(card), 0)
      assert.equal(requests.length, 1)
    }
  }
})

test('SYS-01 remote automatic work requires separate consent scoped to this provider binding', () => {
  const { api } = sandbox()
  const flags = s => [api.nativeAutomaticCompactionEnabled(s), api.nativeAutomaticMemoryEnabled(s)]
  assert.deepEqual(flags(remote), [false, false])
  const granted = { ...remote, automaticMemoryBinding: 'first', automaticCompactionBinding: 'first' }
  assert.deepEqual(flags(granted), [true, true])
  assert.deepEqual(flags({ ...granted, attachmentBinding: 'another' }), [false, false])
  assert.deepEqual(flags({ ...granted, signedOut: true }), [false, false])
  assert.deepEqual(flags({ ...granted, automaticMemoryBinding: '' }), [true, false])
  assert.deepEqual(flags(local), [false, true])
  assert.deepEqual(flags(managed), [true, true])
})

test('SYS-05 speech rejects a saved third-party endpoint while an official account is active', () => {
  const source = readFileSync(join(ets, 'speech/HarmonySpeechOptions.ets'), 'utf8')
  const speech = {}
  const { api, load } = sandbox()
  new Function('exports', 'require', transpile(source, 'HarmonySpeechOptions'))(speech, load)
  const page = pageMethods(api, ['speechOptions'])
  Object.assign(page, { settings: account, accountToken: () => 'account' })
  for (const synthesis of [true, false]) {
    assert.equal(speech.resolveHarmonySpeechRoute(page.speechOptions(), synthesis), undefined)
  }
  for (const settings of [managed, account, { ...remote, signedOut: true }, { ...remote, protocol: 'gemini' },
    { ...remote, protocol: 'anthropic' }]) {
    page.settings = { ...settings, speechEngine: 'auto', locale: 'en-US' }
    page.accountToken = () => settings === account ? 'account' : ''
    assert.equal(speech.resolveHarmonySpeechRoute(page.speechOptions(), false), undefined)
    assert.equal(speech.resolveHarmonySpeechRoute(page.speechOptions(), true), undefined)
    if (settings.authMode !== 'api-key' || settings.signedOut) assert.equal(page.speechOptions().apiKey, '')
  }
  page.settings = remote
  assert.equal(speech.resolveHarmonySpeechRoute(page.speechOptions(), false).baseUrl, 'https://example.invalid')
  page.settings = { ...remote, baseUrl: 'https://api.deepseek.com/v1' }
  page.accountToken = () => ''
  assert.equal(speech.resolveHarmonySpeechRoute(page.speechOptions(), true).baseUrl, 'https://api.deepseek.com')
})

test('HMY-03 a failed upload may be retried with any valid provider and preserves original reply options', () => {
  const { api } = sandbox()
  for (const route of [remote, local, { ...remote, protocol: 'gemini' }, { ...remote, protocol: 'anthropic' },
    { accountToken: 'account' }, { ...remote, apiKey: '' }, { ...local, baseUrl: 'http://public.invalid' }]) {
    const page = pageMethods(api, ['retryMessageUpload'])
    const chat = {}, failed = { search: true, thinking: false }
    const calls = []
    Object.assign(page, { session: () => chat, failedUploadReply: () => failed, canRetryMessageUpload: () => true,
      requestConfig: () => ({ ...route }), requestAccessRequired: () => calls.push('settings'),
      resumeReplyInPlace(s, m, cfg) {
        assert.equal(s, chat)
        assert.equal(m, failed)
        assert.equal(cfg.search, true)
        assert.equal(cfg.thinking, false)
        calls.push('retry')
      } })
    page.retryMessageUpload({ id: 'synthetic' }, {})
    assert.deepEqual(calls, [route.apiKey || route === local || route.accountToken ? 'retry' : 'settings'])
  }
})

test('HMY-10 live reply and a reply that starts inside the confirmation dialog both block manual compaction', async () => {
  const { api } = sandbox()
  let running = true, called = 0
  const page = pageMethods({ ...api,
    inspectNativeContextStats: () => ({ canManualCompact: true, disabledCompactions: [{}] }),
    selectBatchNativeCompactionTargets: () => [{}],
  }, ['startManualCompaction', 'executeManualCompaction'])
  const session = { id: 'chat' }
  Object.assign(page, {
    settings: managed, session: () => session, history: { activeId: 'chat' }, reply: () => running ? {} : undefined,
    compactionRunners: new Map(), label: zh => zh, toast() {}, host: context, executeCompaction: async () => { ++called },
    getUIContext: () => ({ getPromptAction: () => ({ showDialog: async () => { running = true; return { index: 1 } } }) }),
  })
  page.startManualCompaction()
  running = false
  page.startManualCompaction()
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(called, 0)
  running = false
  await page.executeManualCompaction('chat', false)
  assert.equal(called, 1)
})

test('SYS-01 BYOK and local manual compaction require a fresh approval before text or attachments leave the device', async () => {
  for (const settings of [remote, local, account]) {
    for (const outcome of ['cancel', 'switch', 'reply', 'allow']) {
      const { api } = sandbox()
      const session = { id: 'chat' }
      let called = 0, running = false, approved = false
      const page = pageMethods({ ...api, selectBatchNativeCompactionTargets: () => [{}] }, ['executeManualCompaction'])
      Object.assign(page, {
        session: () => session, history: { activeId: 'chat' }, settings: { ...settings },
        reply: () => running ? {} : undefined, compactionRunners: new Map(), label: zh => zh, host: context,
        executeCompaction: async (...args) => { ++called; assert.equal(args[5], settings.attachmentBinding) },
        getUIContext: () => ({ getPromptAction: () => ({ showDialog: async options => {
          assert.match(options.message, /RankAI/)
          assert.match(options.message, /附件文本/)
          assert.match(options.message, /平台承担/)
          approved = true
          if (outcome === 'switch') page.settings.attachmentBinding = 'changed'
          if (outcome === 'reply') running = true
          return { index: outcome === 'cancel' ? 0 : 1 }
        } }) }),
      })
      await page.executeManualCompaction(session.id, false)
      assert.equal(approved, true)
      assert.equal(called, outcome === 'allow' ? 1 : 0)
      assert.equal(page.settings.automaticCompactionBinding, undefined)
    }
  }
})

test('SYS-01 unsigned or unapproved automatic compaction does not access the platform key or read attachments', async () => {
  const { api } = sandbox()
  for (const settings of [local, remote, account, { ...managed, signedOut: true }]) {
    const page = pageMethods(api, ['executeCompaction'])
    Object.assign(page, { settings, compactionRequestConfig: () => assert.fail('must refuse before model setup') })
    await page.executeCompaction(context(), { id: 'synthetic' }, [{}], false, { attachmentBinding: 'first' })
  }
})

test('SYS-03 official model listing, messages and document upload agree on URL, version and key headers', async () => {
  for (const suffix of ['', '/', '/v1', '/v1/messages', '/anthropic/v1']) {
    const { load, api, http, fileIo } = sandbox()
    const config = { ...remote, protocol: 'anthropic', requestTitle: true, model: 'claude-test',
      baseUrl: 'https://api.anthropic.com' + suffix, system: 'persona' }
    const requests = []
    http.HttpDataType = { STRING: 'str' }
    http.RequestMethod.GET = 'GET'
    http.createHttp = () => {
      const handlers = {}
      return {
        on(name, fn) { handlers[name] = fn },
        destroy() {},
        async request(url, options) {
          requests.push({ url, ...options })
          return { responseCode: 200, result: JSON.stringify({ id: 'document' }) }
        },
        async requestInStream(url, options) {
          requests.push({ url, ...options })
          handlers.headersReceive({ 'Status-Line': 'HTTP/2 200', 'Content-Type': 'text/event-stream' })
          for (const event of [
            { type: 'message_start', message: { usage: { input_tokens: 145 } } },
            { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } },
            { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'hello' } },
            { type: 'content_block_stop', index: 0 },
            { type: 'message_delta', delta: { stop_reason: 'end_turn' }, usage: { output_tokens: 3 } },
            { type: 'message_stop' },
          ]) handlers.dataReceive(new TextEncoder().encode('data: ' + JSON.stringify(event) + '\n\n').buffer)
          return 200
        },
      }
    }
    await load('./NativeApiCredential').verifyNativeApiCredential(config)
    const doc = { id: '23e3acde-7cca-4b0a-a4b9-21fc1e63f6ca', name: 'sample.pdf', size: 8,
      mimeType: 'application/pdf', purpose: 'user_data', isImage: false, local: true, createdAt: 1 }
    fileIo.stat = async () => ({ size: 8 })
    const serverId = await new api.NativeChatAttachments().upload(context(), config, doc)
    let text = ''
    const outcome = await new api.NativeChatClient().send(config, [
      { role: 'user', content: 'one' },
      { role: 'assistant', content: 'two', readLinks: [{ id: 'tool', url: 'https://example.invalid', offset: 0 }] },
      { role: 'latest_reminder', content: 'private reminder' },
      { role: 'user', content: '', files: [{ serverId, isImage: false }] },
    ], value => { text += value })
    assert.equal(text, 'hello')
    assert.equal(outcome.stopReason, 'end_turn')
    assert.equal(outcome.usage.inputTokens, 145)
    assert.equal(outcome.usage.outputTokens, 3)
    assert.deepEqual(requests.map(item => item.url),
      ['models', 'files', 'messages'].map(path => 'https://api.anthropic.com/v1/' + path))
    for (const req of requests) {
      assert.equal(req.header['anthropic-version'], '2023-06-01')
      assert.equal(req.header['x-api-key'], 'personal')
      assert.equal(req.maxRedirects, 0)
    }
    assert.deepEqual(requests[1].multiFormDataList.map(field => field.name), ['file'])
    for (const req of requests.slice(1)) assert.equal(req.header['anthropic-beta'], 'files-api-2025-04-14')
    const body = JSON.parse(requests[2].extraData)
    assert.equal(body.system, 'persona')
    assert.equal(body.model, 'claude-test')
    assert.ok(body.max_tokens > 0)
    if (body.thinking?.type === 'enabled') assert.ok(body.thinking.budget_tokens < body.max_tokens)
    assert.doesNotMatch(requests[2].extraData, /deepseek_|safety_check|latest_reminder|private reminder|"title"/)
    assert.deepEqual(body.messages.map(item => item.role), ['user', 'assistant', 'user'])
    assert.equal(body.messages.at(-1).content[0].source.file_id, 'document')
  }
})

test('SYS-03 compatible proxy and DeepSeek account retain their original protocol', async () => {
  for (const target of ['https://api.deepseek.com', 'https://api.anthropic.com.example.invalid', 'https://api.anthropic.com:8443']) {
    for (const accountToken of ['', 'account']) {
      const { http, api } = sandbox()
      let call
      const handlers = {}
      http.createHttp = () => ({
        on(name, fn) { handlers[name] = fn },
        destroy() {},
        async requestInStream(url, options) {
          call = { url, ...options }
          handlers.headersReceive({ 'Status-Line': 'HTTP/2 200', 'Content-Type': 'text/event-stream' })
          const data = 'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}\n\ndata: {"type":"message_stop"}\n\n'
          handlers.dataReceive(new TextEncoder().encode(data).buffer)
          return 200
        },
      })
      await new api.NativeChatClient().send({ ...remote, baseUrl: target, protocol: 'anthropic', accountToken },
        [{ role: 'user', content: 'hi' }], () => {})
      const deepseekExt = accountToken !== '' || target === 'https://api.deepseek.com'
      const expected = accountToken
        ? 'https://api.deepseek.com/anthropic/v1/messages'
        : target + (deepseekExt ? '/anthropic/v1/messages' : '/v1/messages')
      assert.equal(call.url, expected)
      if (deepseekExt) assert.match(call.extraData, /safety_check/)
      else {
        const body = JSON.parse(call.extraData)
        assert.equal(body.safety_check, undefined)
        assert.equal(body.deepseek_web_search, undefined)
        assert.ok(body.max_tokens > 0)
        assert.equal(call.header['anthropic-version'], '2023-06-01')
        assert.equal(call.header['x-api-key'], 'personal')
      }
      if (accountToken) {
        assert.equal(call.header['x-dsh-auth-token'], 'account')
        assert.equal(call.header['x-api-key'], undefined)
      }
    }
  }
})

test('HMY-14 English dictation opens the local recorder when no selected speech channel exists', async () => {
  const { api, load } = sandbox()
  const options = {}
  const recorder = {}
  const read = name => transpile(readFileSync(join(ets, 'speech', name + '.ets'), 'utf8'), name)
  new Function('exports', 'require', read('HarmonySpeechOptions'))(options, load)
  const calls = []
  const kits = {
    '@kit.AbilityKit': { abilityAccessCtrl: {
      GrantStatus: { PERMISSION_GRANTED: 0 },
      createAtManager: () => ({ requestPermissionsFromUser: async () => ({ authResults: [0] }) })
    } },
    '@kit.AudioKit': {}, '@kit.CoreSpeechKit': {},
    './HarmonySpeechOptions': options, './HarmonySpeechWav': { HARMONY_ASR_MAX_SECONDS: 30 },
    './HarmonyCloudSpeech': {}, './HarmonyOfflineEnglish': { HarmonyOfflineEnglish: class {
      async open() { calls.push('local') }
      write() { calls.push('offline frame') }
    } }
  }
  new Function('exports', 'require', 'canIUse', read('HarmonySpeechRecognition'))(
    recorder, name => kits[name], name => name.endsWith('Audio.Capturer'))
  const page = pageMethods(api, ['speechOptions'])
  for (const settings of [managed, account, local, { ...remote, protocol:'gemini' }, { ...remote, protocol:'anthropic' }]) {
    page.settings = { ...settings, locale:'en-US', speechEngine:'auto' }
    page.accountToken = () => settings === account ? 'account' : ''
    const speech = new recorder.HarmonySpeechRecognition(() => assert.fail('unexpected recorder failure'))
    speech.openCloudRecorder = () => assert.fail('cloud route must remain closed')
    speech.openDevice = () => assert.fail('native recognizer is unavailable')
    speech.startCapturer = async (_, read) => read(new ArrayBuffer(4))
    calls.length = 0
    speech.start('test', context(), page.speechOptions())
    await speech.opening
    assert.deepEqual(calls, ['local', 'offline frame'])
  }
})

// Exercise the actual picker callbacks, prompt and serializers. Only the image codec and network are simulated.
const originalJpeg = Uint8Array.of(255, 216, 255, 225, 11, 12, 13, 14, 255, 217)
const scaledJpeg = Uint8Array.of(255, 216, 255, 224, 0, 2, 255, 217)
const visionCard = JSON.stringify({ name: '示例', persona: '合成角色' })

/** 构造注入了模拟图像解码/旋转/重打包器、弹窗确认队列与流式响应桩的角色卡导入测试上下文。 */
function cardImport(settings = remote, answers = [finished(visionCard)]) {
  const state = { decisions: [1], dialogs: [], targets: [], decoded: [], rotated: [], packed: [], released: [],
    bytes: originalJpeg, encode: () => scaledJpeg.buffer, orientation: '6' }
  const image = {
    PropertyKey: { ORIENTATION: 'orientation' },
    createImageSource() {
      return {
        getImageInfo: async () => ({ size: { width: 4000, height: 2000 } }),
        getImageProperty: async () => state.orientation,
        createPixelMap: async options => {
          state.decoded.push(options.desiredSize)
          return {
            getImageInfo: async () => ({ size: options.desiredSize }),
            rotate: async angle => state.rotated.push(angle),
            release: async () => state.released.push('pixels'),
          }
        },
        release: async () => state.released.push('source'),
      }
    },
    createImagePacker: () => ({
      packToData: async (_, options) => {
        state.packed.push(options)
        return state.encode()
      },
      release: async () => state.released.push('packer'),
    }),
  }
  const { api, http, load } = sandbox({ '@kit.ImageKit': { image } })
  state.requests = fakeResponses(http, answers)
  const factory = http.createHttp
  http.createHttp = () => {
    const req = factory()
    const send = req.requestInStream.bind(req)
    req.requestInStream = (address, options) => {
      state.targets.push(new URL(address).host)
      return send(address, options)
    }
    return req
  }
  const vision = load('./NativeCharacterVision')
  const page = pageMethods({ ...api, ...vision, util, RANKAI_BASE_URL: 'https://managed.invalid/v1',
    RANKAI_MODEL: 'managed-model' }, ['requestConfig', 'confirmCardVision', 'importCharacterCardFromUri'])
  Object.assign(page, {
    settings: { ...settings }, visible: true, characterStudioSheetVisible: true,
    isUsingRankAIFree: () => page.settings.authMode === 'rankai-free',
    label: zh => zh, accountToken: () => 'fixture-account', activeRankAISecret: () => 'fixture-managed',
    studioStorage: { readFileBytesFromUri: async () => state.bytes },
    getUIContext: () => ({ getPromptAction: () => ({
      showDialog: async value => {
        state.dialogs.push(value)
        if (state.afterPrompt) state.afterPrompt()
        return { index: state.decisions.shift() }
      },
    }) }),
  })
  state.page = page
  state.run = (file = 'private-name.jpg') => page.importCharacterCardFromUri('memory', file)
  return state
}

test('SYS-01 local card metadata needs neither a vision prompt nor account authorization', async () => {
  const state = cardImport({ ...remote, signedOut: true })
  state.bytes = new TextEncoder().encode(visionCard)
  assert.equal((await state.run('card.json')).name, '示例')
  const payload = Buffer.from('ccv3\0' + Buffer.from(visionCard).toString('base64'))
  const length = Buffer.alloc(4)
  length.writeUInt32BE(payload.length)
  state.bytes = Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), length, Buffer.from('tEXt'),
    payload, Buffer.alloc(4)])
  assert.equal((await state.run('card.png')).name, '示例')
  state.bytes = Uint8Array.of(2, 3, 4)
  await assert.rejects(state.run('filename-only.png'))
  state.bytes = originalJpeg
  await assert.rejects(state.run())
  assert.equal(state.dialogs.length + state.decoded.length + state.requests.length, 0)
})

test('SYS-01 each vision import requires an explicit choice and the selected channel throughout', async () => {
  const state = cardImport({ ...remote, baseUrl: 'https://example.invalid:9443/private-path' })
  state.decisions = [0, undefined, 1]
  assert.equal(await state.run(), undefined)
  assert.equal(await state.run(), undefined)
  assert.equal(state.requests.length + state.decoded.length, 0)
  state.afterPrompt = () => { state.page.settings.attachmentBinding = 'switched' }
  assert.equal(await state.run(), undefined)
  assert.equal(state.requests.length + state.decoded.length, 0)
  assert.equal(state.dialogs.length, 3)
  assert.match(state.dialogs[0].message, /example\.invalid:9443/)
  assert.match(state.dialogs[0].message, /费用/)
  assert.doesNotMatch(JSON.stringify(state.dialogs), /private-path|private-name|personal/)
  for (const field of ['model', 'apiKey', 'protocol']) {
    const changed = cardImport()
    changed.afterPrompt = () => { changed.page.settings[field] = 'updated' }
    assert.equal(await changed.run(), undefined)
    assert.equal(changed.requests.length + changed.decoded.length, 0)
  }
  const managedWithoutAccess = cardImport(managed)
  managedWithoutAccess.page.activeRankAISecret = () => ''
  await assert.rejects(managedWithoutAccess.run())
  assert.equal(managedWithoutAccess.requests.length + managedWithoutAccess.dialogs.length, 0)
})

test('SYS-01 vision sends only a re-encoded JPEG to the displayed host on each supported protocol', async () => {
  const anthropicFrame = [
    event({ type: 'message_start', message: {} }),
    event({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } }),
    event({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: visionCard } }),
    event({ type: 'content_block_stop', index: 0 }),
    event({ type: 'message_delta', delta: { stop_reason: 'end_turn' } }),
    event({ type: 'message_stop' }),
  ]
  const geminiFrame = event({ candidates: [{ content: { parts: [{ text: visionCard }] }, finishReason: 'STOP' }] })
  for (const [settings, host, stream] of [
    [local, 'localhost:11434', finished(visionCard)], [managed, 'managed.invalid', finished(visionCard)],
    [remote, 'example.invalid', finished(visionCard)], [account, 'api.deepseek.com', anthropicFrame],
    [{ ...remote, protocol: 'anthropic', baseUrl: 'https://api.anthropic.com' }, 'api.anthropic.com', anthropicFrame],
    [{ ...remote, protocol: 'gemini' }, 'example.invalid', geminiFrame],
  ]) {
    const state = cardImport(settings, [stream])
    const draft = await state.run()
    assert.equal(draft.name, '示例')
    assert.equal(draft.avatarImageBytes, originalJpeg)
    assert.equal(state.dialogs.length, 1)
    assert.ok(state.dialogs[0].message.includes(host))
    assert.deepEqual(state.targets, [host])
    assert.deepEqual(state.decoded, [{ width: 1568, height: 784 }])
    assert.deepEqual(state.rotated, [90])
    assert.equal(state.packed[0].format, 'image/jpeg')
    assert.equal(state.packed[0].needsPackProperties, false)
    assert.deepEqual(state.released, ['packer', 'pixels', 'source'])
    const body = JSON.stringify(state.requests[0].body)
    assert.ok(body.includes(Buffer.from(scaledJpeg).toString('base64')))
    assert.ok(!body.includes(Buffer.from(originalJpeg).toString('base64')))
    assert.doesNotMatch(body, /private-name|latest_reminder|google_search|web_search/)
  }
})

test('SYS-01 oversize vision encodings shrink locally, failed or cancelled encoding never sends originals', async () => {
  for (const fault of ['oversize', 'error', 'cancelled', 'recover']) {
    const state = cardImport()
    state.encode = () => {
      if (fault === 'error') throw new Error('private-error')
      if (fault === 'cancelled') state.page.characterStudioSheetVisible = false
      if (fault === 'oversize' || (fault === 'recover' && state.packed.length === 1)) {
        return new ArrayBuffer(4 * 1024 * 1024 + 1)
      }
      return scaledJpeg.buffer
    }
    if (fault === 'recover') {
      assert.equal((await state.run()).name, '示例')
      assert.deepEqual(state.decoded.map(dim => dim.width), [1568, 1176])
      assert.equal(state.requests.length, 1)
    } else {
      if (fault === 'cancelled') assert.equal(await state.run(), undefined)
      else await assert.rejects(state.run(), err => !/private-error/.test(err.message))
      assert.equal(state.requests.length, 0)
    }
    assert.equal(state.released.length, 2 * state.packed.length + 1)
    assert.equal(state.page.cardVision, undefined)
  }
})

test('SYS-01 late, cancelled, rejected and incomplete vision replies cannot fill an editor or switch routes', async () => {
  for (const fault of ['cancelled', 'stale', 'rejected', 'truncated']) {
    const response = fault === 'rejected' ? { status: 400, body: '{"error":{"message":"private-image"}}' }
      : fault === 'truncated' ? fragment(visionCard, 'length') : () => {
        if (fault === 'stale') state.page.settings.model = 'another'
        if (fault === 'cancelled') {
          const editor = componentMethods({ CHARACTER_AVATAR_PRESETS: [{ key: 'avatar' }] },
            'NativeCharacterStudioSheets', 'NativeCharacterStudioSheet', ['resetEditor'])
          Object.assign(editor, { importingBusy: true, editorGeneration: 1, avatarGeneration: 1, resetMemoryDraft() {},
            onCancelCardImport: () => { state.page.cardVision.cancel(); state.page.cardVision = undefined } })
          editor.resetEditor()
        }
        return finished(visionCard)
      }
    const state = cardImport(remote, [response])
    if (fault === 'stale' || fault === 'cancelled') assert.equal(await state.run(), undefined)
    else await assert.rejects(state.run(), err => !/private-image/.test(err.message))
    assert.deepEqual(state.targets, ['example.invalid'])
    assert.equal(state.page.cardVision, undefined)
  }
})

test('NW-B8DTRZ auto-title default policy, sanitization, and non-DeepSeek async generation', async () => {
  const { api } = sandbox()
  // Default ON across all channels when unset / 'auto', strictly off when explicitly disabled
  assert.equal(api.nativeAutoGenerateTitleEnabled({ ...account, autoGenerateTitleMode: 'auto' }), true)
  assert.equal(api.nativeAutoGenerateTitleEnabled({ ...remote, autoGenerateTitleMode: 'auto' }), true)
  assert.equal(api.nativeAutoGenerateTitleEnabled({ ...managed, autoGenerateTitleMode: 'auto' }), true)
  assert.equal(api.nativeAutoGenerateTitleEnabled({ ...remote, autoGenerateTitleMode: 'on' }), true)
  assert.equal(api.nativeAutoGenerateTitleEnabled({ ...account, autoGenerateTitleMode: 'off' }), false)
  assert.equal(api.nativeAutoGenerateTitleEnabled({ ...managed, autoGenerateTitleMode: 'off' }), false)

  // Sanitization strips <think> (closed & unclosed), prefixes, markdown headings, quotes, trailing punctuation, placeholders, clamps to 32 chars
  assert.equal(
    api.sanitizeNativeGeneratedTitle('<think>先思考</think>\n### 标题：《Markdown 导出方案》。'),
    'Markdown 导出方案'
  )
  assert.equal(api.sanitizeNativeGeneratedTitle('小说标题：《月球上的园丁》'), '月球上的园丁')
  assert.equal(api.sanitizeNativeGeneratedTitle('<think>被截断未闭合思考'), '')
  assert.equal(api.sanitizeNativeGeneratedTitle('新对话'), '')
  assert.equal(api.sanitizeNativeGeneratedTitle('  "Hello World!"  '), 'Hello World')
  assert.equal(Array.from(api.sanitizeNativeGeneratedTitle('一'.repeat(45))).length, 32)
  const titlePrompt = api.buildNativeChatTitleUserPrompt('a'.repeat(1000))
  assert.ok(titlePrompt.includes('User request:\n'))
  assert.ok(!titlePrompt.includes('Assistant:'))
  assert.ok(titlePrompt.includes('Concise title:'))
  assert.ok(titlePrompt.length < 900)

  // Async background title generation applies title on OpenAI when enabled, respects rename & binding switch
  const sentConfigs = []
  let replyPayload = '<think>hmm</think>\n「如何排查内存泄漏」'
  const page = pageMethods({
    ...api,
    RANKAI_BASE_URL: 'https://managed.invalid',
    RANKAI_MODEL: 'free',
    NativeChatClient: class {
      cancel() {}
      async send(config, _messages, onDelta) {
        sentConfigs.push(config)
        onDelta(replyPayload)
        return { stopReason: 'end_turn' }
      }
    },
  }, ['requestConfig', 'generateAsyncSessionTitle'])
  const chat = { id: 's1', title: '', messages: [], rootMessageId: null, updatedAt: 100 }
  let savedCount = 0
  Object.assign(page, {
    settings: { ...remote, autoGenerateTitleMode: 'on' },
    history: { sessions: [chat], activeId: 's1' },
    deletingSessionIds: new Set(),
    titleJobs: new Map(),
    bindingForSession: () => undefined,
    session: (id) => page.history.sessions.find(s => s.id === id),
    isUsingRankAIFree: () => false,
    accountToken: () => '',
    activeRankAISecret: () => '',
    save: async () => { savedCount += 1 },
  })
  await page.generateAsyncSessionTitle(context(), 's1', '怎么查 OOM？', 'first')
  assert.equal(sentConfigs.length, 1)
  assert.equal(sentConfigs[0].thinking, false)
  assert.equal(sentConfigs[0].search, false)
  assert.equal(sentConfigs[0].omitExtended, true)
  assert.equal(page.session('s1').title, '如何排查内存泄漏')
  assert.equal(savedCount, 1)

  // Already-titled session must NOT trigger another title request
  await page.generateAsyncSessionTitle(context(), 's1', 'q2', 'first')
  assert.equal(sentConfigs.length, 1)

  // Channel binding rotation discards late title result
  const chat2 = { id: 's2', title: '', messages: [], rootMessageId: null, updatedAt: 200 }
  page.history = { sessions: [chat2], activeId: 's2' }
  const pageSwitched = pageMethods({
    ...api,
    RANKAI_BASE_URL: 'https://managed.invalid',
    RANKAI_MODEL: 'free',
    NativeChatClient: class {
      cancel() {}
      async send(_config, _messages, onDelta) {
        pageSwitched.settings.attachmentBinding = 'rotated'
        onDelta('不应写入的旧标题')
        return { stopReason: 'end_turn' }
      }
    },
  }, ['requestConfig', 'generateAsyncSessionTitle'])
  Object.assign(pageSwitched, {
    settings: { ...remote, autoGenerateTitleMode: 'on', attachmentBinding: 'orig' },
    history: { sessions: [chat2], activeId: 's2' },
    deletingSessionIds: new Set(),
    titleJobs: new Map(),
    bindingForSession: () => undefined,
    session: (id) => pageSwitched.history.sessions.find(s => s.id === id),
    isUsingRankAIFree: () => false,
    accountToken: () => '',
    activeRankAISecret: () => '',
    save: async () => {},
  })
  await pageSwitched.generateAsyncSessionTitle(context(), 's2', 'q', 'orig')
  assert.equal(pageSwitched.session('s2').title, '')
})

test('NW-SWLCNR formatNativeSessionAsMarkdown & multi-session export formatting', () => {
  const { api } = sandbox()
  const s1 = {
    id: 'm1',
    title: '架构评审',
    updatedAt: 1000,
    rootMessageId: 'u1',
    messages: [
      {
        id: 'u1', role: 'user', content: '请检查导出方案', reasoning: '', createdAt: 100,
        parentId: null, selectedChildId: 'a1',
        files: [{ id: 'f1', name: 'spec.pdf', size: 120, isImage: false }],
      },
      {
        id: 'a1', role: 'assistant', content: '建议流式写出 Markdown。', reasoning: '先分析内存开销',
        createdAt: 200, parentId: 'u1', status: 'done', stopReason: 'end_turn',
      },
    ],
  }
  const s2 = {
    id: 'm2',
    title: '',
    updatedAt: 2000,
    rootMessageId: 'u2',
    messages: [
      { id: 'u2', role: 'user', content: 'Second chat', reasoning: '', createdAt: 300, parentId: null, selectedChildId: 'a2' },
      { id: 'a2', role: 'assistant', content: 'Reply 2', reasoning: '', createdAt: 400, parentId: 'u2', status: 'done', stopReason: 'end_turn' },
    ],
  }
  const mdZh = api.formatNativeSessionAsMarkdown(s1, 'zh-CN')
  assert.ok(mdZh.includes('# 架构评审'))
  assert.ok(mdZh.includes('## 第 1 轮'))
  assert.ok(mdZh.includes('> 附件：spec.pdf'))
  assert.ok(mdZh.includes('<summary>深度思考</summary>'))
  assert.ok(mdZh.includes('先分析内存开销'))
  assert.ok(mdZh.includes('建议流式写出 Markdown。'))

  const multiEn = api.formatNativeSessionsAsMarkdown([s1, s2], 'en-US')
  assert.ok(multiEn.includes('# 架构评审'))
  assert.ok(multiEn.includes('\n\n---\n\n'))
  assert.ok(multiEn.includes('# Untitled Chat'))
  assert.ok(multiEn.includes('## Round 1'))
})

test('RankAI title generation prefers MiniCPM-V-4.7-35B-A3B and falls back to active model on 404 model_not_available', async () => {
  const { api } = sandbox()
  const rankAiActive = {
    baseUrl: 'https://api.rankai.rankchord.com/v1',
    apiKey: 'sk-rankai',
    model: 'deepseek-v4.1-flash',
    protocol: 'openai',
    accountToken: '',
  }
  const rankCandidates = api.nativeTitleRouteCandidates(rankAiActive, api.NATIVE_CHAT_TITLE_SYSTEM_PROMPT)
  assert.equal(rankCandidates.length, 2)
  assert.equal(rankCandidates[0].model, 'MiniCPM-V-4.7-35B-A3B')
  assert.equal(rankCandidates[1].model, 'deepseek-v4.1-flash')
  assert.equal(rankCandidates[0].openAIIncludeThinking, false)

  const byokActive = {
    baseUrl: 'https://api.openai.com/v1',
    apiKey: 'sk-openai',
    model: 'gpt-4o-mini',
    protocol: 'openai',
    accountToken: '',
  }
  const byokCandidates = api.nativeTitleRouteCandidates(byokActive, api.NATIVE_CHAT_TITLE_SYSTEM_PROMPT)
  assert.equal(byokCandidates.length, 1)
  assert.equal(byokCandidates[0].model, 'gpt-4o-mini')

  const dsAccount = {
    baseUrl: '',
    apiKey: '',
    model: 'deepseek-flash',
    protocol: 'anthropic',
    accountToken: 'tok-ds',
  }
  assert.equal(api.nativeTitleRouteCandidates(dsAccount).length, 1)
  assert.equal(api.nativeTitleRouteCandidates(dsAccount)[0].model, 'deepseek-flash')

  const err404 = new api.NativeModelError('The model is not included in an active package.', 404, false, 'sk', '')
  assert.equal(api.isNativeTitleModelUnavailableError(err404), true)
  const err401 = new api.NativeModelError('Unauthorized', 401, false, 'sk', '')
  assert.equal(api.isNativeTitleModelUnavailableError(err401), false)

  // End-to-end fallback inside NativeChat.generateAsyncSessionTitle
  const sentModels = []
  const chat = api.createConversation(1700000000000)
  const page = pageMethods({
    ...api,
    NativeChatClient: class {
      async send(config, _messages, onDelta) {
        sentModels.push(config.model)
        if (config.model === 'MiniCPM-V-4.7-35B-A3B') {
          throw new api.NativeModelError('The model is not included in an active package.', 404, false, 'sk', '')
        }
        onDelta('《月球上的花》')
      }
      cancel() {}
    },
  }, ['generateAsyncSessionTitle'])
  Object.assign(page, {
    settings: { ...managed, autoGenerateTitleMode: 'auto' },
    history: { activeId: chat.id, sessions: [chat] },
    deletingSessionIds: new Set(),
    titleJobs: new Map(),
    bindingForSession: () => undefined,
    session: (id) => page.history.sessions.find(s => s.id === id),
    requestConfig: () => rankAiActive,
    save: async () => {},
  })
  await page.generateAsyncSessionTitle(context(), chat.id, '写一篇月球机器人的短篇小说', managed.attachmentBinding)
  assert.deepEqual(sentModels, ['MiniCPM-V-4.7-35B-A3B', 'deepseek-v4.1-flash'])
  assert.equal(page.history.sessions[0].title, '月球上的花')
})
