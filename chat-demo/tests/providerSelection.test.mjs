/**
 * 模块职责：多认证来源（RankAI 内置免费会话、DeepSeek 账号令牌、BYOK 自定义 API Key）的选择隔离、登出休眠、跨标签页 `storage` 同步取消与草稿端点原子校验测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`，覆盖 `settings.ts`、`rankChordSession.ts`、`client.ts`、`rankchordAccount.ts`、
 * `balance.ts`、`providerSession.ts`、`attachments.ts`、`speech.ts` 与 `settingsDialogState.ts`。
 * 核心约束：
 * 1. 多凭证共存但未明确选择激活源（或当前模式凭证失效/登出）时必须保持 `signed-out` 或未就绪休眠态，严禁自动滑落至另一已保存供应商发包计费；
 * 2. 兄弟标签页登出在 `storage` 事件派发前后均须立即阻断聊天、文件上传、压缩与余额拉取，并 abort 正在上传的附件流；
 * 3. 编辑自定义接口地址时，`verifyApiKey` 仅使用表单草稿凭证单点探测，绝不把旧 Key 发往新网关；`localStorage` 写入配额报错时保证新地址与旧 Key 绝不混绑。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { setImmediate as turn } from 'node:timers/promises'
import './fixtures.mjs'
import { SESSION_KEY, SIGNED_OUT, createRankChordStorage } from '../src/services/rankChordSession.ts'

const storage = {
  mode: 'chat-demo:auth-mode',
  key: 'chat-demo:api-key',
  base: 'chat-demo:api-base-url',
  dsh: 'chat-demo:dsh-token',
}
const provider = {
  apiProtocol: 'openai',
  apiBaseUrl: 'https://saved.invalid/v1',
  apiModel: 'fixture',
}
const account = {
  accessToken: 'test-access',
  refreshToken: 'test-refresh',
  user: { id: 'fixture' },
  expiresIn: 900,
}
const listeners = []
globalThis.window = {
  addEventListener(name, listener) {
    if (name === 'storage') listeners.push(listener)
  },
  setTimeout,
  clearTimeout,
}
const settings = await import('../src/services/settings.ts')
const storageEvent = listeners[0]
const { useSettings, getActiveSecret, hasActiveCredential, setAuthMode, clearRankChordAuth,
  saveVerifiedApiKey, setRankChordAuth, setRankChordRankAIKey, setDeepSeekAccountAuth,
  clearDeepSeekAccountAuth, enableRankAIFreeAuth } = settings
const { streamMessage, streamRankAICompaction, uploadFile, verifyApiKey } =
  await import('../src/services/api/client.ts')
const { refreshRankChordSession, runRankAIDailyCheckin } =
  await import('../src/services/api/rankchordAccount.ts')
const { refreshBalance } = await import('../src/services/api/balance.ts')
const { watchActiveProvider } = await import('../src/services/api/providerSession.ts')
const { uploadAttachment } = await import('../src/services/attachments.ts')
const { canUseCloudAsr } = await import('../src/services/api/speech.ts')
const { openSettings, useSettingsDialog } =
  await import('../src/components/settings/settingsDialogState.ts')
const signal = new AbortController().signal
const body = { model: 'sample', system: '', thinking: { type: 'disabled' }, messages: [] }
const file = new File(['fixture'], 'sample.txt')
const unauthorized = (error) => error.status === 401
/** 断言指定设置实例处于无有效激活凭证的阻断状态。 */
const blocked = (state = settings, mode = 'signed-out') => {
  assert.equal(state.useSettings.getState().authMode, mode)
  assert.equal(state.hasActiveCredential(), false)
  assert.equal(Boolean(state.getActiveSecret()), false)
}
/** 同时预置已验证 BYOK、DeepSeek 开放平台账号与 RankChord 个人登录态三套凭证并挂载请求记录钩子。 */
const setup = async (t) => {
  const calls = []
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    calls.push({ host: new URL(url).host, path: new URL(url).pathname,
      oldKey: init.headers?.Authorization === 'Bearer saved-key' })
    return Response.json({ balance_infos: [{ currency: 'CNY', total_balance: '2.00' }] })
  })
  saveVerifiedApiKey('saved-key', provider)
  setDeepSeekAccountAuth('saved-account', 'fixture')
  setRankChordAuth(account)
  setRankChordRankAIKey('personal')
  await turn()
  calls.length = 0
  return calls
}

/** 验证旧版免费模式缺失登录会话时保持休眠并弹出一次性迁移提示，关闭提示或刷新后绝不自动启用旁路已存的 BYOK 或 DeepSeek 账号。 */
test('missing legacy free session stays inactive across dismissal and reload with both alternate providers saved', async () => {
  localStorage.setItem(storage.mode, 'rankai-free')
  localStorage.setItem(storage.key, 'saved-key')
  localStorage.setItem(storage.dsh, 'saved-account')
  const first = await import('../src/services/settings.ts?legacy')
  blocked(first, 'rankai-free')
  assert.equal(first.useSettings.getState().legacyRankAIFreeNotice, true)
  first.dismissLegacyRankAIFreeNotice()
  const next = await import('../src/services/settings.ts?dismissed')
  blocked(next)
  assert.equal(next.useSettings.getState().legacyRankAIFreeNotice, false)
  assert.ok(next.useSettings.getState().apiKey && next.useSettings.getState().dshToken)
  localStorage.setItem(storage.mode, 'rankai-free')
  localStorage.setItem(SESSION_KEY, JSON.stringify(SIGNED_OUT))
  const signedOut = await import('../src/services/settings.ts?expired')
  blocked(signedOut, 'rankai-free')
  assert.equal(signedOut.useSettings.getState().legacyRankAIFreeNotice, false)
  localStorage.setItem(storage.mode, 'deepseek-account')
  localStorage.removeItem(storage.dsh)
  const missingDsh = await import('../src/services/settings.ts?missing-deepseek')
  blocked(missingDsh, 'deepseek-account')
  assert.equal(missingDsh.useSettings.getState().legacyRankAIFreeNotice, false)
  for (const key of [...Object.values(storage), SESSION_KEY]) localStorage.removeItem(key)
})

/** 验证旧版本升级时若仅存单一凭证可自动续接，但同时存在多个候选供应商时必须停留在待用户选择态。 */
test('pre-selection versions resume one saved account but never pick between multiple providers', async () => {
  localStorage.setItem(storage.key, 'saved-key')
  const single = await import('../src/services/settings.ts?one-legacy-source')
  assert.equal(single.getActiveSecret() === 'saved-key', true)
  localStorage.setItem(storage.dsh, 'saved-account')
  blocked(await import('../src/services/settings.ts?two-legacy-sources'))
  localStorage.removeItem(storage.key)
  const singleAccount = await import('../src/services/settings.ts?single-legacy-account')
  assert.equal(singleAccount.getActiveSecret() === 'saved-account', true)
  localStorage.setItem(storage.mode, 'api-key')
  blocked(await import('../src/services/settings.ts?missing-api-key'), 'api-key')
  localStorage.removeItem(storage.mode)
  localStorage.removeItem(storage.dsh)
})

/** 验证退出 RankChord 账号后其余已存的 DeepSeek 账号与 BYOK 保持休眠零请求，直至用户显式切换至对应模式。 */
test('RankChord logout keeps alternate credentials dormant until the user selects each one', async (t) => {
  const calls = await setup(t)
  clearRankChordAuth()
  blocked()
  blocked(await import('../src/services/settings.ts?logged-out'))
  assert.equal(canUseCloudAsr(), false)
  await assert.rejects(streamMessage('personal', body, signal).next(), unauthorized)
  await assert.rejects(uploadFile('saved-key', file, null), unauthorized)
  await refreshBalance({ force: true })
  assert.deepEqual(calls, [])
  setAuthMode('deepseek-account')
  assert.equal(getActiveSecret() === 'saved-account', true)
  setAuthMode('api-key')
  assert.equal(getActiveSecret() === 'saved-key', true)
  clearDeepSeekAccountAuth()
  assert.equal(getActiveSecret() === 'saved-key', true)
})

/** 验证退出 DeepSeek 账号后不会自动激活并存的 RankChord 托管密钥或 BYOK 发起余额或对话请求。 */
test('DeepSeek logout with a personal RankChord key and BYOK does not start balance or chat on either', async (t) => {
  const calls = await setup(t)
  setAuthMode('deepseek-account')
  await turn()
  calls.length = 0
  clearDeepSeekAccountAuth()
  blocked()
  blocked(await import('../src/services/settings.ts?deepseek-out'))
  await refreshBalance({ force: true })
  assert.deepEqual(calls, [])
  assert.ok(enableRankAIFreeAuth())
  assert.equal(getActiveSecret() === 'personal', true)
  clearDeepSeekAccountAuth()
  assert.equal(getActiveSecret() === 'personal', true)
})

/** 验证刷新令牌返回 401 时静默停用当前 RankChord 会话并取消关联看门狗流，不误弹旧版提示或激活次要供应商。 */
test('current refresh 401 deactivates RankChord without a legacy prompt, secondary balance or revived stream', async (t) => {
  const calls = await setup(t)
  const controller = new AbortController()
  const release = watchActiveProvider(controller)
  globalThis.fetch.mock.mockImplementation(async (url) => {
    calls.push(new URL(url).pathname)
    return Response.json({}, { status: 401 })
  })
  assert.equal(await refreshRankChordSession(true), null)
  blocked()
  assert.equal(controller.signal.aborted, true)
  assert.equal(release(), false)
  assert.equal(useSettings.getState().legacyRankAIFreeNotice, false)
  assert.deepEqual(calls, ['/api/v1/auth/refresh'])
})

/** 遍历三种认证模式，验证兄弟标签页登出后立即拦截后续 API 请求并在收到 `storage` 事件时中止挂起的附件上传。 */
for (const mode of ['rankai-free', 'deepseek-account', 'api-key']) {
  test(mode + ' sibling logout blocks requests before notification, then cancels the pending upload', async (t) => {
    const calls = await setup(t)
    setAuthMode(mode)
    await turn()
    calls.length = 0
    const secret = getActiveSecret()
    let uploadSignal
    globalThis.fetch.mock.mockImplementation(async (url, init) => {
      calls.push(new URL(url).pathname)
      if (!String(url).endsWith('/files')) return Response.json({}, { status: 401 })
      uploadSignal = init.signal
      return new Promise((_, reject) => {
        init.signal.addEventListener('abort', () => reject(init.signal.reason), { once: true })
      })
    })
    const incoming = uploadAttachment(secret, 'test-upload', file, file.name, false)
    await turn()
    assert.equal(uploadSignal?.aborted, false)
    const key = mode === 'rankai-free' ? SESSION_KEY : mode === 'deepseek-account' ? storage.dsh : storage.key
    if (key === SESSION_KEY) {
      const sibling = createRankChordStorage(localStorage)
      sibling.load()
      sibling.save(SIGNED_OUT)
      assert.equal(await runRankAIDailyCheckin({ force: true }), null)
      assert.equal(await refreshRankChordSession(), null)
    } else {
      localStorage.removeItem(key)
    }
    await assert.rejects(streamMessage(secret, body, signal).next(), unauthorized)
    await assert.rejects(uploadFile(secret, file, null), unauthorized)
    await assert.rejects(streamRankAICompaction(body, signal).next(), (error) => error.status === 403)
    await refreshBalance({ force: true })
    storageEvent({ key })
    await assert.rejects(incoming)
    assert.ok(uploadSignal.aborted)
    blocked()
    assert.equal(calls.length, 1)
  })
}

/** 验证编辑新网关端点时仅对草稿发起验证而不污染当前已保存配置，保存成功后单次原子广播通知并全量使用新凭证。 */
test('editing a new endpoint verifies the draft alone and changes the saved profile in one notification', async (t) => {
  const calls = await setup(t)
  setAuthMode('api-key')
  await turn()
  calls.length = 0
  const draft = { ...provider, apiBaseUrl: 'https://next.invalid/v1' }
  await assert.rejects(verifyApiKey('draft', signal, { ...draft, apiBaseUrl: '' }))
  assert.deepEqual(calls, [])
  await verifyApiKey('draft', signal, draft)
  assert.equal(useSettings.getState().apiBaseUrl, provider.apiBaseUrl)
  assert.equal(getActiveSecret() === 'saved-key', true)
  assert.deepEqual(calls, [{ host: 'next.invalid', path: '/v1/models', oldKey: false }])
  const profiles = []
  const unsubscribe = useSettings.subscribe((state) => {
    profiles.push([state.apiBaseUrl, state.apiKey === 'draft'])
  })
  saveVerifiedApiKey('draft', draft)
  unsubscribe()
  await turn()
  assert.deepEqual(profiles, [[draft.apiBaseUrl, true]])
  assert.ok(calls.length > 1 && calls.every((call) => call.host === 'next.invalid' && !call.oldKey))
  const reloaded = await import('../src/services/settings.ts?verified')
  assert.equal(reloaded.useSettings.getState().apiBaseUrl, draft.apiBaseUrl)
  assert.equal(reloaded.getActiveSecret() === 'draft', true)
})

/** 验证同一用户重新登录获得新 AccessToken 时立即清空旧托管 RankAI Key，防止复用失效旧密钥。 */
test('a fresh RankChord login for the same user does not reuse the old managed key', async (t) => {
  await setup(t)
  setRankChordAuth({ ...account, accessToken: 'different' })
  assert.equal(hasActiveCredential(), true)
  assert.equal(Boolean(getActiveSecret()), false)
  await assert.rejects(streamMessage('personal', body, signal).next(), unauthorized)
})

/** 验证保存新网关与新密钥中途遭遇存储配额溢出时单键原子写入失败、旧绑定原样保留，重载后仍只向旧网关发送旧密钥。 */
test('a quota error cannot join an old API key to a new endpoint, including a reload mid-write', async (t) => {
  const calls = await setup(t)
  setAuthMode('api-key')
  await turn()
  calls.length = 0
  const original = localStorage.setItem
  let atomicWriteAttempted = false
  t.mock.method(localStorage, 'setItem', (key, value) => {
    if (key === storage.key && typeof value === 'string' && value.includes('replacement')) {
      // 新协议：密钥、网关、协议与模型在同一份 JSON 的一次 setItem 中提交，绝无空密钥/旧密钥混绑中间态。
      atomicWriteAttempted = true
      const attempted = JSON.parse(value)
      assert.equal(attempted.apiKey, 'replacement')
      assert.equal(attempted.apiBaseUrl, draft.apiBaseUrl)
      assert.equal(attempted.apiProtocol, draft.apiProtocol)
      assert.equal(localStorage.getItem(storage.key).includes('saved-key'), true)
      throw new Error('quota')
    }
    original(key, value)
  })
  const draft = { ...provider, apiBaseUrl: 'https://other.invalid/v1' }
  assert.throws(() => saveVerifiedApiKey('replacement', draft), /quota/)
  assert.ok(atomicWriteAttempted)
  const restored = await import('../src/services/settings.ts?quota')
  assert.equal(restored.useSettings.getState().apiBaseUrl, provider.apiBaseUrl)
  assert.equal(restored.getActiveSecret() === 'saved-key', true)
  assert.deepEqual(calls, [])
})

/** 验证当 `api-base-url` 为空字符串时阻断 `api-key` 模式发包，绝不回退把用户自定义密钥发给默认官方网关。 */
test('a saved but empty API address never forwards a key to the default provider', async () => {
  localStorage.setItem(storage.mode, 'api-key')
  localStorage.setItem(
    storage.key,
    JSON.stringify({ apiKey: 'saved-key', apiProtocol: 'openai', apiBaseUrl: '', apiModel: 'fixture' })
  )
  const restored = await import('../src/services/settings.ts?empty-address')
  blocked(restored, 'api-key')
  localStorage.setItem(storage.key, JSON.stringify({ apiKey: 'saved-key', ...provider }))
})

/** 验证当前激活账号失效且切换到其他供应商前自动关闭原账号专属的「用量与余额」设置弹窗。 */
test('losing the current account closes its dialog before a different provider is chosen', async (t) => {
  await setup(t)
  openSettings('balance')
  clearDeepSeekAccountAuth()
  assert.equal(useSettingsDialog.getState().open, true)
  const requestId = useSettingsDialog.getState().requestId
  clearRankChordAuth()
  setAuthMode('api-key')
  const closed = useSettingsDialog.getState()
  assert.equal(closed.open, false)
  assert.equal(closed.section, 'general')
  // 登出只复位开关和分栏。requestId 是打开次数，留着才能让同一分栏再次打开时通知到订阅方。
  assert.equal(closed.requestId, requestId)
})
