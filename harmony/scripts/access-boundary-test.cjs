'use strict'

/**
 * 模块职责：HarmonyOS 账号与模型凭据访问边界回归测试套件（SYS-01），覆盖 RankChord 托管会话、DeepSeek 网页账号、BYOK 双槽位密钥、本地无密钥模型及旧版 WebView 偏好迁移的隔离性。
 * 调用链与依赖：基于 `node:test` 运行，依赖 `./native-test-runtime.cjs` 在内存中即时转译并沙箱加载 `NativeSettings`、`NativeAccountStore`、`NativeRankChordSessionStore`、`NativeLegacyPreferences`、`NativeChannelAccess`、`NativeOnboarding` 与 `NativeChat` 页面方法。
 * 核心约束：
 * 1. 所有凭据、Preferences 与 Asset Store 均使用纯内存桩对象模拟，禁止发起真实网络请求或读写宿主机凭据。
 * 2. 任意未登录或已失效的托管/网页渠道绝不允许静默借用已保存的 BYOK 密钥或本地端点；双槽位密钥写入刷盘失败时必须保留原槽位可用且不采纳未验证迁移密钥。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { context, sandbox, pageMethods, componentMethods, util, gate } = require('./native-test-runtime.cjs')

const ctx = context()
const managed = 'rankai-free'
const deepseek = 'deepseek-account'
const byok = 'api-key'
const settingsName = 'nuwa_native_settings'
const rcName = 'nuwa_native_rankchord'
const api = { baseUrl: 'https://provider.invalid/api', protocol: 'openai', model: 'fixture', apiKey: 'synthetic' }
const account = { token: 'synthetic-token', label: 'offline' }
const notFound = () => Object.assign(new Error('not found'), { code: 24000002 })
const asText = value => Buffer.from(value).toString('utf8')
const legacy = values => Object.fromEntries(Object.entries(values).map(([k, v]) => ['chat-demo:' + k, v]))
const legacyKey = overrides => legacy({ 'api-key': 'old-synthetic', 'api-base-url': 'https://legacy.invalid/v1',
  'api-model': 'fixture', 'auth-mode': byok, ...overrides })

/** 构造隔离的内存设备环境，模拟 `Preferences` 缓存刷盘故障与 `AssetStoreKit` 双槽位安全存储。 */
function device() {
  const records = new Map()
  const assets = new Map()
  const faults = {}
  function stored(name = settingsName) {
    if (!records.has(name)) records.set(name, new Map())
    return records.get(name)
  }
  function boot() {
    const caches = new Map()
    const preferences = {
      async getPreferences(_ctx, name) {
        if (name === faults.unreadable) throw new Error('unavailable')
        if (!caches.has(name)) caches.set(name, new Map(stored(name)))
        const pending = caches.get(name)
        return {
          async get(k, fallback) { return pending.get(k) ?? fallback },
          async has(k) { return pending.has(k) },
          async put(k, value) { pending.set(k, value) },
          async flush() {
            if (faults.flush === name) throw new Error('no space')
            for (const [k, value] of pending) stored(name).set(k, value)
          },
        }
      },
      async removePreferencesFromCache(_ctx, name) { caches.delete(name) },
    }
    const alias = query => asText(query.get('alias'))
    const asset = {
      Tag: { ALIAS: 'alias', SECRET: 'secret', DATA_LABEL_NORMAL_1: 'binding', DATA_LABEL_CRITICAL_1: 'oldBinding',
        RETURN_TYPE: 'mode', ACCESSIBILITY: 'accessibility' }, ReturnType: { ALL: 0, ATTRIBUTES: 1 }, Accessibility: {},
      async query(q) {
        if (faults.read === alias(q)) throw new Error('credential unavailable')
        if (!assets.has(alias(q))) throw notFound()
        const result = new Map(assets.get(alias(q)))
        if (q.get('mode') === 1) result.delete('secret')
        return [result]
      },
      async update(q, attrs) {
        if (!assets.has(alias(q))) throw notFound()
        for (const [k, value] of attrs) assets.get(alias(q)).set(k, value)
      },
      async add(attrs) {
        if (assets.has(alias(attrs))) throw new Error('credential exists')
        assets.set(alias(attrs), new Map(attrs))
      },
      async remove(q) {
        if (faults.remove) throw new Error('cannot remove')
        if (!assets.delete(alias(q))) throw notFound()
      },
    }
    const env = sandbox({
      '@kit.ArkData': { preferences }, '@kit.AssetStoreKit': { asset },
      './NativeLocation': { defaultNativeLocale: () => 'zh-CN', restoreNativeLocation: () => null },
      './NativeDevicePerf': { isHarmonyLowPerfDevice: () => false, yieldNativeTurn: async () => {},
        onHarmonyLowMemory: () => () => {},
        normalizeHarmonyVisualEffectMode: () => 'auto', setHarmonyVisualEffectMode() {} },
    })
    const { load } = env
    const settings = new (load('./NativeSettings').NativeSettingsController)()
    const ds = load('./NativeAccountStore')
    const rc = load('./NativeRankChordSessionStore')
    const migrate = data => load('./NativeLegacyPreferences').migrateNativeLegacyPreferences(ctx, data, settings)
    const signIn = () => rc.commitRankChordLogin(ctx, { generation: 0, user: { id: 'fixture-user' },
      accessToken: 'fixture-access', refreshToken: 'fixture-refresh', accessExpiresAt: Date.now() + 600000,
      sessionId: 'fixture-session', rankaiApiKey: 'fixture-managed', rankaiKeyId: 'fixture-id',
      dailyQuotaMode: 'unlimited' }, rc.beginRankChordLogin())
    async function save(overrides = {}, verified = false) {
      const next = { ...await settings.load(ctx), ...overrides }
      await settings.save(ctx, next, undefined, verified)
      return next
    }
    return { ...env, settings, rc, ds, migrate, save, signIn }
  }
  return { stored, boot, assets, faults }
}

test('SYS-01 disconnected RankChord and DeepSeek never borrow a saved BYOK or local model', async () => {
  const env = device().boot()
  const calls = []
  const page = pageMethods({ ...env.api, ...env.rc, ...env.load('./NativeApiCredential'),
    RANKAI_BASE_URL: 'https://managed.invalid/v1', RANKAI_MODEL: 'fixture',
    NativeBalanceRequest: class { async fetch() { calls.push('lookup') } } },
  ['accountToken', 'isRankChordSignedIn', 'isUsingRankAIFree', 'activeRankAISecret', 'authenticated',
    'refreshBalance', 'resetBalance', 'requestConfig'])
  Object.assign(page, { account: null, rcSession: null, host: () => ctx, balanceRefreshEnabled: true,
    balanceStore: { load: async () => null, clear() {} } })
  const states = []
  for (const authMode of [managed, deepseek]) {
    for (const provider of [api, { ...api, baseUrl: 'http://localhost:1234/v1', apiKey: '' }]) {
      page.settings = { ...provider, authMode, attachmentBinding: 'scope' }
      states.push(page.authenticated(), env.api.canRequestNativeModel(page.requestConfig()))
      await page.refreshBalance(true)
    }
  }
  assert.deepEqual({ states, calls }, { states: Array(8).fill(false), calls: [] })
})

test('SYS-01 migration never pairs a legacy key with a different, missing or insecure address', async () => {
  const observed = []
  for (const [base, prior] of [['https://legacy.invalid/v1', api.baseUrl], [undefined], ['http://public.invalid'],
    ['https://other.invalid/v1#fragment'], ['https://invalid user@other.invalid'], [''], ['https://other.invalid\\v1']]) {
    const d = device()
    if (prior) d.stored().set('baseUrl', prior)
    const e = d.boot()
    await e.migrate(legacyKey({ 'api-base-url': base }))
    const saved = await d.boot().settings.load(ctx)
    observed.push(!!saved.apiKey || d.assets.size > 0)
  }
  assert.deepEqual(observed, Array(observed.length).fill(false))
})

test('SYS-01 migration protects existing RankChord records and an explicitly disconnected provider', async () => {
  const outcomes = []
  for (const existing of ['live', 'logged out', 'incomplete', 'deepseek', managed]) {
    const d = device()
    const e = d.boot()
    if (existing === 'live') await e.signIn()
    else if (existing === 'logged out') await e.rc.clearNativeRankChordSession(ctx)
    else if (existing === 'incomplete') d.stored(rcName).set('sessionV2', 'unreadable')
    else d.stored().set('authMode', existing === 'deepseek' ? deepseek : managed)
    const prior = d.assets.size
    await e.migrate(legacyKey({ 'theme-preference': 'dark' }))
    const settings = await d.boot().settings.load(ctx)
    assert.equal(settings.theme, 'dark')
    outcomes.push(!!settings.apiKey || prior !== d.assets.size)
  }
  assert.deepEqual(outcomes, Array(outcomes.length).fill(false))
})

test('SYS-01 a mismatched active alias and an inactive alias survive an unrelated save or migration', async () => {
  for (const inactive of [false, true]) {
    const d = device()
    await d.boot().save({ ...api, authMode: byok }, true)
    const slot = d.stored().get('apiKeySecondary')
    if (inactive) d.stored().set('apiKeySecondary', !slot)
    else d.stored().set('baseUrl', 'https://unrelated.invalid')
    const before = [...d.assets.keys()]
    const e = d.boot()
    assert.equal((await e.settings.load(ctx)).apiKey, '')
    await e.migrate(legacyKey())
    await e.save({ theme: 'dark' })
    assert.deepEqual([...d.assets.keys()], before)
    d.stored().set('apiKeySecondary', slot)
    d.stored().set('baseUrl', api.baseUrl)
    assert.equal((await d.boot().settings.load(ctx)).apiKey === api.apiKey, true)
  }
})

/** 组装注入了内存存储与可控生命周期桩的 `NativeChat` 渠道切换页面方法实例。 */
function channelPage(env, overrides = {}) {
  const counts = { requests: [], cancels: 0, uploads: 0, voices: 0, checkins: 0, dialogs: 0, toasts: 0 }
  const deps = {
    ...env.api, ...env.rc, ...env.ds, ...env.load('./NativeApiCredential'), ...env.load('./NativeChannelAccess'),
    ...env.load('./NativeCredentialBoundary'), personalNativeKey: env.load('./NativeSettings').personalNativeKey, util, clearDeepSeekWebSession: async () => true,
    RANKAI_BASE_URL: 'https://managed.invalid/v1', RANKAI_MODEL: 'fixture',
    setNativeHapticEnabled() {}, isRankAIDailyGrantMode: () => false,
    NativeBalanceRequest: class {
      cancel() {}
      async fetch(base, key, token) { counts.requests.push([base, !!key, !!token]); return null }
    },
    ...overrides,
  }
  const page = pageMethods(deps, [
    'accountToken', 'isRankChordSignedIn', 'isUsingRankAIFree', 'activeRankAISecret', 'authenticated',
    'refreshBalance', 'resetBalance', 'clearAccountBalances', 'refreshAccountBalances', 'fetchAccountBalance',
    'requestConfig', 'settingsSnapshot', 'saveSettings', 'stopChannelRequests', 'setQuotaFallback', 'quotaRoutes',
    'restoreChannelAccess', 'disconnectActiveChannel', 'activateSavedChannel', 'syncRankChordOnActive',
    'logoutRankChord', 'logoutAccount', 'disconnectDeepSeek', 'rankChordAccessExpired', 'reloadMigratedSettings',
    'enableApiKeyMode', 'enableAccount', 'enableRankAIFree', 'promptLegacyRankAIFreeUpgrade', 'editSettingsEndpoint',
    'settingsEndpointMatches', 'verifySettingsKey', 'connectKey', 'canVerifySettings', 'prepareCredentialSettings',
  ])
  Object.assign(page, {
    settings: { attachmentBinding: 'boot' }, account: null, rcSession: null, balanceRefreshEnabled: true,
    accountBalanceRequests: [], refreshDraftRetriesForChannelChange() {},
    settingsStore: env.settings, host: () => ctx, label: zh => zh, cancelAllReplies() { ++counts.cancels },
    stopVoice() { ++counts.voices }, setDrawer() {}, toast() { ++counts.toasts }, applyTheme() {},
    refreshVisualModifiers() {}, refreshSidebarHistory() {}, commitCredentialFields() {}, offerMigrationPrompt() {},
    balanceStore: { load: async () => null, clear() {}, save() {} },
    draftUploadAttempts: new Map([['file', 'attempt']]), attachments: { cancelUpload() { ++counts.uploads } },
    rcController: { logout: () => env.rc.clearNativeRankChordSession(ctx),
      async fetchMe(_ctx, session) { return session }, async runDailyCheckin() { ++counts.checkins; return null } },
    accountController: { async logout() {} },
    getUIContext: () => ({ getPromptAction: () => ({ async showDialog() { ++counts.dialogs; return { index: 0 } } }) }),
  })
  const unsubscribe = env.rc.onNativeRankChordSignOut(generation => {
    if (!page.signingOut) page.rankChordAccessExpired(generation)
  })
  return { page, counts, unsubscribe }
}

test('SYS-01 old anonymous option prompts once without selecting saved providers and survives cancellation', async () => {
  const d = device()
  const env = d.boot()
  await env.ds.saveNativeAccount(account)
  await env.save({ ...api, authMode: managed }, true)
  const { page, counts } = channelPage(env)
  await page.reloadMigratedSettings(ctx)
  assert.equal(page.settings.authMode, managed)
  assert.equal(page.authenticated(), false)
  assert.equal(counts.dialogs, 1)
  assert.equal(counts.requests.length, 0)
  const restart = channelPage(d.boot())
  await restart.page.reloadMigratedSettings(ctx)
  assert.equal(restart.counts.dialogs, 0)
  assert.equal(restart.page.authenticated(), false)
  assert.equal(restart.page.settings.authMode, managed)
  await restart.page.enableApiKeyMode()
  assert.equal(restart.page.authenticated(), true)
  assert.equal(restart.page.settings.authMode, byok)
  assert.deepEqual(restart.counts.requests, [[api.baseUrl, true, false]])
  await restart.page.enableAccount()
  assert.deepEqual(restart.counts.requests.at(-1), ['', false, true])
  assert.equal((await d.boot().settings.load(ctx)).authMode, deepseek)
})

test('SYS-01 an explicit unavailable mode always wins, including a global sign-out or an unreadable session', async () => {
  for (const mode of [managed, byok, deepseek]) {
    const d = device()
    const env = d.boot()
    if (mode !== deepseek) await env.ds.saveNativeAccount(account)
    if (mode !== managed) await env.signIn()
    else d.stored(rcName).set('sessionV2', 'unreadable')
    await env.save({ authMode: mode })
    const { page, counts } = channelPage(d.boot())
    assert.equal(await page.restoreChannelAccess(ctx), false)
    assert.equal(page.settings.authMode, mode)
    assert.equal(page.authenticated(), false)
    await page.refreshBalance()
    assert.equal(counts.requests.length, 0)
    await env.settings.markSignedOut(ctx)
    const restart = d.boot()
    await restart.migrate(legacyKey())
    const result = channelPage(restart)
    assert.equal(await result.page.restoreChannelAccess(ctx), false)
    assert.equal(result.page.settings.signedOut, true)
    assert.equal(result.page.rcSession, null)
    assert.equal(result.page.account, null)
    assert.equal(result.page.authenticated(), false)
    assert.equal(result.page.settings.apiKey, '')
  }
})

test('SYS-01 only one usable channel and no saved choice allows a one-time legacy restoration', async () => {
  for (const options of [[managed], [deepseek], [byok], ['local'], [managed, byok], [deepseek, managed], []]) {
    const d = device()
    const e = d.boot()
    if (options.includes(managed)) await e.signIn()
    if (options.includes(deepseek)) await e.ds.saveNativeAccount(account)
    if (options.includes(byok)) await e.save(api, true)
    if (options.includes('local')) await e.save({ ...api, baseUrl: 'http://localhost:5555', apiKey: '' }, true)
    d.stored().delete('authMode')
    const { page, counts } = channelPage(d.boot())
    assert.equal(await page.restoreChannelAccess(ctx), false)
    const single = options.length === 1
    const mode = options.includes('local') ? byok : options[0]
    assert.equal(page.authenticated(), single)
    assert.equal(page.settings.authMode, single ? mode : 'unselected')
    if (single) assert.equal(d.stored().get('authMode'), mode)
    else {
      await page.refreshBalance()
      assert.equal(counts.requests.length, 0)
      assert.equal(e.api.canRequestNativeModel(page.requestConfig()), false)
    }
  }
})

test('SYS-01 logout immediately cancels current work, preserves other credentials and never switches on restart', async () => {
  for (const mode of [managed, deepseek]) {
    const d = device()
    const env = d.boot()
    await env.signIn()
    await env.ds.saveNativeAccount(account)
    await env.save({ ...api, authMode: mode }, true)
    const { page, counts } = channelPage(env)
    await page.restoreChannelAccess(ctx)
    const original = page.settings.attachmentBinding
    assert.equal(page.authenticated(), true)
    const pending = mode === managed ? page.logoutRankChord() : page.logoutAccount()
    assert.equal(page.authenticated(), false)
    assert.equal(env.api.canRequestNativeModel(page.requestConfig()), false)
    assert.deepEqual([counts.cancels, counts.uploads, counts.voices], [1, 1, 1])
    await pending
    assert.notEqual(page.settings.attachmentBinding, original)
    assert.equal(page.settings.authMode, mode)
    assert.deepEqual(counts.requests, [])
    const restart = channelPage(d.boot())
    assert.equal(await restart.page.restoreChannelAccess(ctx), false)
    assert.equal(restart.page.authenticated(), false)
    assert.equal(restart.page.settings.authMode, mode)
    assert.equal(!!restart.page.settings.apiKey, true)
    assert.equal(!!restart.page.account, mode === managed)
    assert.equal(!!restart.page.rcSession, mode === deepseek)
  }
})

test('SYS-01 logout of an inactive account leaves active requests and saved API credentials alone', async () => {
  const env = device().boot()
  await env.signIn()
  await env.ds.saveNativeAccount(account)
  await env.save({ ...api, authMode: byok }, true)
  const { page, counts } = channelPage(env)
  await page.restoreChannelAccess(ctx)
  const original = page.settings.attachmentBinding
  await page.syncRankChordOnActive()
  assert.equal(counts.checkins, 1)
  assert.equal(counts.requests.length, 0)
  await page.logoutRankChord()
  await page.logoutAccount()
  assert.deepEqual([counts.cancels, counts.uploads, counts.voices], [0, 0, 0])
  assert.equal(page.settings.attachmentBinding, original)
  assert.equal(page.settings.authMode, byok)
  assert.equal(page.authenticated(), true)
  assert.equal(counts.requests.length, 0)
})

test('SYS-01 session expiry in check-in or a separate profile controller cancels only that generation', async () => {
  for (const listener of [true, false]) {
    const d = device()
    const env = d.boot()
    await env.signIn()
    await env.ds.saveNativeAccount(account)
    await env.save({ ...api, authMode: managed }, true)
    const { page, counts, unsubscribe } = channelPage(env)
    if (!listener) unsubscribe()
    await page.restoreChannelAccess(ctx)
    const owner = page.rcSession
    page.rcController.runDailyCheckin = async () => { await env.rc.clearNativeRankChordSession(ctx); return null }
    if (listener) await env.rc.clearNativeRankChordSession(ctx)
    else await page.syncRankChordOnActive()
    assert.equal(page.rcSession, null)
    assert.equal(page.settings.authMode, managed)
    assert.equal(page.authenticated(), false)
    assert.equal(counts.cancels, 1)
    assert.deepEqual(counts.requests, [])
    page.rcSession = await env.signIn()
    page.rankChordAccessExpired(owner.generation)
    assert.equal(page.authenticated(), true)
    assert.equal(counts.cancels, 1)
  }
})

test('SYS-01 settings and onboarding discard newly typed credentials on address or protocol edits', async () => {
  const env = device().boot()
  const { page } = channelPage(env)
  const form = componentMethods(env.load('./NativeCredentialBoundary'), 'NativeOnboarding', 'NativeOnboarding',
    ['editEndpoint'])
  for (const [base, protocol, retain] of [
    [' ' + api.baseUrl, api.protocol, true], [api.baseUrl, 'anthropic', false],
    [api.baseUrl + '/another', api.protocol, false], ['https://other.invalid', api.protocol, false],
    ['http://localhost:11434', api.protocol, false],
  ]) {
    Object.assign(page, { settingsBase: api.baseUrl, settingsProtocol: api.protocol,
      settingsKey: api.apiKey, settingsKeyEditing: true, showSettingsKeyPlain: true })
    Object.assign(form, api)
    page.editSettingsEndpoint(base, protocol)
    form.editEndpoint(base, protocol)
    assert.deepEqual([!!page.settingsKey, !!form.apiKey, page.showSettingsKeyPlain], [retain, retain, retain])
    page.editSettingsEndpoint(api.baseUrl, api.protocol)
    form.editEndpoint(api.baseUrl, api.protocol)
    assert.equal(!!page.settingsKey, retain)
    assert.equal(!!form.apiKey, retain)
  }
})

test('SYS-01 provider verification cannot commit after a logout or a stale onboarding view', async () => {
  const env = device().boot()
  const wait = gate()
  const verifyNativeApiCredential = async () => wait.promise
  const { page } = channelPage(env, { verifyNativeApiCredential })
  const form = componentMethods({ ...env.load('./NativeCredentialBoundary'), ...env.load('./NativeApiCredential'),
    verifyNativeApiCredential, personalNativeKey: env.load('./NativeSettings').personalNativeKey }, 'NativeOnboarding', 'NativeOnboarding', ['connect'])
  let accepted = 0
  Object.assign(page, { settingsBase: api.baseUrl, settingsProtocol: api.protocol, settingsKey: api.apiKey,
    settingsModel: api.model, connectKey: async () => ++accepted })
  Object.assign(form, { ...api, view: 'third-party', onConnect: async () => ++accepted })
  const first = page.verifySettingsKey(), second = form.connect()
  page.settings.attachmentBinding = 'expired'
  form.view = 'home'
  wait.resolve()
  await Promise.all([first, second])
  assert.equal(accepted, 0)
})

test('SYS-01 valid WebView settings keep an explicit origin and protocol through reload, lookup and restart', async () => {
  const d = device()
  d.stored().set('theme', 'light')
  const env = d.boot()
  const { page, counts } = channelPage(env)
  await page.restoreChannelAccess(ctx)
  const previous = page.settings.attachmentBinding
  await env.migrate(legacyKey({ 'api-model': '', 'theme-preference': 'dark', 'tts-muted': 'false',
    'speech-engine': 'native', 'locale': 'en-US', 'thinking': 'true', 'dsh-token': 'secondary' }))
  await page.reloadMigratedSettings(ctx)
  assert.notEqual(page.settings.attachmentBinding, previous)
  assert.deepEqual(counts.requests, [['https://legacy.invalid/v1', true, false]])
  const next = d.boot()
  await next.migrate(legacyKey({ 'api-base-url': 'https://other.invalid' }))
  const saved = await next.settings.load(ctx)
  assert.equal(saved.baseUrl, 'https://legacy.invalid/v1')
  assert.equal(saved.apiKey === 'old-synthetic', true)
  assert.equal(saved.model, 'deepseek-chat')
  assert.equal(saved.protocol, 'openai')
  assert.equal(saved.authMode, byok)
  assert.equal(await next.ds.loadNativeAccount(), null)
  assert.deepEqual([saved.theme, saved.ttsMuted, saved.speechEngine, saved.locale, saved.thinking],
    ['light', false, 'native', 'en-US', true])
  assert.equal([...d.stored().values()].some(value => String(value).includes('old-synthetic')), false)
})

test('SYS-01 WebView import protects either asset slot, malformed account records and local selections', async () => {
  for (const kind of ['primary', 'secondary', 'orphan', 'account', 'draft', 'local', 'protocol']) {
    const d = device()
    const aliases = { primary: 'nuwa_native_api_key', secondary: 'nuwa_native_api_key_secondary',
      orphan: 'nuwa_rc_rankai_key_b', account: 'nuwa_native_deepseek_account' }
    if (aliases[kind]) d.assets.set(aliases[kind], new Map())
    if (kind === 'draft') d.stored().set('credentialDraft', JSON.stringify({ ...api, apiKey: undefined }))
    if (kind === 'local') {
      d.stored().set('baseUrl', 'http://localhost:1234')
      d.stored().set('protocol', 'openai')
    }
    if (kind === 'protocol') d.stored().set('protocol', 'anthropic')
    const env = d.boot()
    const before = [...d.assets.keys()]
    await env.migrate(legacyKey())
    assert.equal((await env.settings.load(ctx)).apiKey, '')
    assert.deepEqual([...d.assets.keys()], before)
    if (aliases[kind]) assert.equal(d.assets.get(aliases[kind]).size, 0)
  }
})

test('SYS-01 WebView mode is preserved for DeepSeek, old free accounts and local keyless providers', async () => {
  const local = { 'api-base-url': 'http://localhost:11434', 'api-key': '' }
  for (const [data, mode, ready] of [
    [legacyKey({ 'auth-mode': managed }), managed, false],
    [legacyKey({ 'auth-mode': deepseek, 'dsh-token': 'example' }), deepseek, true],
    [legacyKey({ 'auth-mode': deepseek, 'dsh-token': '' }), deepseek, false],
    [legacyKey(local), byok, true],
    [legacyKey({ ...local, 'api-key': 'example' }), byok, false],
    [legacyKey({ 'auth-mode': undefined, 'dsh-token': 'example' }), 'unselected', false],
    [legacyKey({ 'api-protocol': 'unsupported' }), byok, false],
    [legacyKey({ 'api-key': 'bad\nformat' }), byok, false],
  ]) {
    const d = device()
    await d.boot().migrate(data)
    const { page, counts } = channelPage(d.boot())
    await page.reloadMigratedSettings(ctx)
    assert.equal(page.settings.authMode, mode)
    assert.equal(page.authenticated(), ready)
    assert.equal(counts.dialogs, mode === managed ? 1 : 0)
    assert.equal(counts.requests.length, mode === deepseek && ready ? 1 : 0)
    assert.equal(!!page.settings.apiKey, false)
  }
})

test('SYS-01 failed writes leave the previous binding active and never adopt an unpublished migration key', async () => {
  for (const fresh of [false, true]) {
    const d = device()
    const env = d.boot()
    if (!fresh) await env.save({ ...api, authMode: byok }, true)
    d.faults.flush = settingsName
    const change = fresh ? env.migrate(legacyKey()) :
      env.save({ ...api, apiKey: 'replacement', baseUrl: 'https://new.invalid' }, true)
    await assert.rejects(change)
    delete d.faults.flush
    const next = d.boot()
    if (fresh) await next.migrate(legacyKey({ 'api-base-url': 'https://other.invalid' }))
    const settings = await next.settings.load(ctx)
    assert.equal(settings.apiKey === (fresh ? '' : api.apiKey), true)
    if (!fresh) assert.equal(settings.baseUrl, api.baseUrl)
    else assert.notEqual(settings.baseUrl, 'https://other.invalid')
  }
})

test('SYS-01 DeepSeek balance 401 clears only its owner, even when secure removal fails', async () => {
  const d = device()
  const env = d.boot()
  await env.ds.saveNativeAccount(account)
  await env.save({ ...api, authMode: deepseek }, true)
  const touched = []
  env.http.RequestMethod.GET = 'GET'
  env.http.HttpDataType = { STRING: 1 }
  env.http.createHttp = () => ({
    async request(target, options) {
      touched.push([new URL(target).host, !!options.header['x-dsh-auth-token'], !!options.header.Authorization])
      return { responseCode: 401 }
    }, destroy() {},
  })
  const state = channelPage(env, env.load('./NativeProviderBalance'))
  const { page, counts } = state
  await page.restoreChannelAccess(ctx)
  d.faults.remove = true
  await page.refreshBalance()
  assert.equal(page.authenticated(), false)
  assert.equal(page.settings.authMode, deepseek)
  assert.deepEqual(touched, [['api.deepseek.com', true, false]])
  assert.equal(counts.cancels, 1)
  await env.settings.load(ctx) // wait for the serialized sign-out marker
  const restart = channelPage(d.boot())
  await restart.page.restoreChannelAccess(ctx)
  assert.equal(restart.page.account, null)
  assert.equal(restart.page.authenticated(), false)
  assert.equal(!!restart.page.settings.apiKey, true)
})

test('SYS-01 a delayed balance result and stale DeepSeek 401 cannot mutate a newer selection', async () => {
  const env = device().boot()
  await env.ds.saveNativeAccount(account)
  await env.save({ ...api, authMode: deepseek }, true)
  const started = gate(), held = gate()
  const { page } = channelPage(env, {
    NativeBalanceRequest: class {
      cancel() {}
      async fetch(_base, _key, token) {
        if (!token) return null
        started.resolve()
        await held.promise
        this.accountUnauthorized = true
        return { formatted: 'stale' }
      }
    },
  })
  await page.restoreChannelAccess(ctx)
  const original = page.settings.attachmentBinding
  const late = page.refreshBalance()
  await started.promise
  await page.enableApiKeyMode()
  held.resolve()
  await late
  await page.disconnectDeepSeek(account.token, original, false)
  assert.equal(page.balance, null)
  assert.equal(page.settings.authMode, byok)
  assert.equal(page.authenticated(), true)
  assert.equal(!!page.account, true)
})

test('SYS-01 non-refreshable expired RankChord access is never restored or treated as an anonymous upgrade', async () => {
  const d = device()
  const env = d.boot()
  await env.save({ ...api, authMode: managed }, true)
  const session = await env.signIn()
  await env.rc.updateRankChordSession(ctx, session, next => {
    next.refreshToken = ''
    next.accessExpiresAt = Date.now() - 1000
  })
  const { page, counts } = channelPage(d.boot())
  await page.reloadMigratedSettings(ctx)
  await page.syncRankChordOnActive()
  assert.equal(page.settings.authMode, managed)
  assert.equal(page.authenticated(), false)
  assert.equal(counts.dialogs + counts.checkins + counts.requests.length, 0)
})

test('SYS-01 explicit selections stay isolated when an unrelated secure account becomes unreadable', async () => {
  const d = device()
  const env = d.boot()
  await env.ds.saveNativeAccount(account)
  await env.save({ ...api, authMode: byok }, true)
  d.faults.read = 'nuwa_native_deepseek_account'
  const current = channelPage(d.boot())
  await current.page.restoreChannelAccess(ctx)
  assert.equal(current.page.authenticated(), true)
  d.stored().delete('authMode')
  const missing = channelPage(d.boot())
  await missing.page.restoreChannelAccess(ctx)
  assert.equal(missing.page.authenticated(), false)
  assert.equal(missing.page.settings.authMode, 'unselected')
})

test('SYS-01 an unverified endpoint edit cannot rebind a stored API key or silently become keyless', async () => {
  const d = device()
  const env = d.boot()
  await env.save({ ...api, authMode: byok }, true)
  await assert.rejects(env.save({ baseUrl: 'https://other.invalid' }))
  assert.equal((await d.boot().settings.load(ctx)).baseUrl, api.baseUrl)
  d.stored().set('baseUrl', 'http://localhost:11434')
  const { page, counts } = channelPage(d.boot())
  await page.reloadMigratedSettings(ctx)
  assert.equal(page.authenticated(), false)
  assert.equal(env.api.canRequestNativeModel(page.requestConfig()), false)
  assert.equal(counts.requests.length, 0)
  await page.connectKey({ ...api, baseUrl: 'http://localhost:11434', apiKey: '' })
  assert.equal(page.authenticated(), true)
  assert.equal(page.settings.apiBindingMismatch, false)
  assert.equal(counts.requests.length, 0)
})

test('SYS-01 user verification rejects a disallowed credential before the mock HTTP transport', async () => {
  const env = device().boot()
  let calls = 0
  env.http.createHttp = () => { calls++; throw new Error('unexpected network request') }
  const verify = env.load('./NativeApiCredential').verifyNativeApiCredential
  await assert.rejects(verify(api, () => false), /API Key/)
  assert.equal(calls, 0)
})

test('SYS-01 a DeepSeek logout marker survives loss of access to both asset records', async () => {
  const d = device()
  const env = d.boot()
  await env.ds.saveNativeAccount(account)
  await env.save({ ...api, authMode: deepseek }, true)
  const { page } = channelPage(env)
  await page.restoreChannelAccess(ctx)
  d.faults.read = 'nuwa_native_api_key_secondary'
  d.faults.remove = true
  await page.logoutAccount()
  assert.equal(d.stored().get('deepSeekSignedOut'), true)
  delete d.faults.read
  const restart = channelPage(d.boot())
  await restart.page.restoreChannelAccess(ctx)
  assert.equal(restart.page.authenticated(), false)
  assert.equal(restart.page.account, null)
  assert.equal(!!restart.page.settings.apiKey, true)
  await restart.page.enableApiKeyMode()
  assert.equal(restart.page.authenticated(), true)
})

test('0.6.0 old settings keep the manual channel until opt-in, including restart and independent logouts', async () => {
  const d=device()
  const before=d.boot()
  await before.signIn()
  await before.ds.saveNativeAccount({...account,email:'fixture@example.invalid'})
  await before.save({...api,authMode:byok},true)
  d.stored().delete('autoUseOtherQuotas')
  d.stored().delete('imageDescriptionScope')
  const seeded=channelPage(d.boot())
  await seeded.page.restoreChannelAccess(ctx)
  const initial=seeded.page.settings.attachmentBinding
  assert.equal(seeded.page.settings.authMode,byok)
  assert.equal(seeded.page.settings.autoUseOtherQuotas,false)
  assert.deepEqual(seeded.page.quotaRoutes(),[])
  assert.equal(seeded.page.account.email,'fixture@example.invalid')
  seeded.page.settings.imageDescriptionScope='old-scope'
  await seeded.page.setQuotaFallback(true)
  assert.equal(seeded.page.settings.authMode,managed)
  assert.equal(seeded.page.settings.imageDescriptionScope,'')
  assert.notEqual(seeded.page.settings.attachmentBinding,initial)
  assert.deepEqual(seeded.page.quotaRoutes().map(r=>r.mode),[managed,deepseek,byok])
  await seeded.page.enableApiKeyMode()
  assert.equal(seeded.page.settings.authMode,managed)
  const restarted=channelPage(d.boot())
  await restarted.page.restoreChannelAccess(ctx)
  assert.deepEqual(restarted.page.quotaRoutes().map(r=>r.mode),[managed,deepseek,byok])
  const active=restarted.page.settings.attachmentBinding
  await restarted.page.logoutRankChord()
  assert.equal(restarted.page.settings.authMode,deepseek)
  assert.notEqual(restarted.page.settings.attachmentBinding,active)
  assert.equal(restarted.page.settings.apiKey,api.apiKey)
  assert.equal(restarted.page.account.token,account.token)
  const afterRank=channelPage(d.boot())
  await afterRank.page.restoreChannelAccess(ctx)
  assert.deepEqual(afterRank.page.quotaRoutes().map(r=>r.mode),[deepseek,byok])
  await afterRank.page.logoutAccount()
  assert.equal(afterRank.page.settings.authMode,byok)
  assert.equal(afterRank.page.requestConfig().apiKey,api.apiKey)
  const afterDeep=channelPage(d.boot())
  await afterDeep.page.restoreChannelAccess(ctx)
  assert.equal(afterDeep.page.settings.authMode,byok)
  assert.deepEqual(afterDeep.page.quotaRoutes().map(r=>r.mode),[byok])
  assert.equal(afterDeep.page.settings.deepSeekSignedOut,true)
  await afterDeep.page.setQuotaFallback(false)
  const manual=channelPage(d.boot())
  await manual.page.restoreChannelAccess(ctx)
  assert.equal(manual.page.settings.autoUseOtherQuotas,false)
  assert.equal(manual.page.settings.authMode,byok)
})

test('0.6.0 automatic priority changes never silently rebind saved API credentials; failed consent is not persisted', async () => {
  const d=device()
  const first=d.boot()
  await first.signIn()
  await first.ds.saveNativeAccount(account)
  await first.save({...api,authMode:deepseek,autoUseOtherQuotas:true,imageDescriptionScope:'old-model'},true)
  const {page}=channelPage(d.boot())
  await page.restoreChannelAccess(ctx)
  assert.equal(page.settings.authMode,managed)
  assert.equal(page.settings.imageDescriptionScope,'')
  await page.setQuotaFallback(false)
  await page.enableAccount()
  const snapshot=page.settings.attachmentBinding
  assert.equal(page.settings.authMode,deepseek)
  const restart=channelPage(d.boot())
  await restart.page.restoreChannelAccess(ctx)
  assert.equal(restart.page.settings.authMode,deepseek)
  assert.equal(restart.page.settings.attachmentBinding,snapshot)
  assert.equal(restart.page.settings.apiKey,api.apiKey)
  d.faults.flush=settingsName
  await restart.page.setQuotaFallback(true)
  assert.equal(restart.page.settings.autoUseOtherQuotas,false)
  assert.equal(restart.page.settings.authMode,deepseek)
  d.faults.flush=''
  const last=channelPage(d.boot())
  await last.page.restoreChannelAccess(ctx)
  assert.equal(last.page.settings.autoUseOtherQuotas,false)
  assert.equal(last.page.settings.authMode,deepseek)
})

test('0.6.0 a late balance preview cannot cross an account change or contaminate the active cache', async () => {
  const d=device()
  const e=d.boot()
  await e.signIn()
  await e.ds.saveNativeAccount(account)
  await e.save({...api,authMode:managed},true)
  let settle
  const waits=new Promise(resolve=>{settle=resolve})
  const seen=[]
  const {page}=channelPage(e,{NativeBalanceRequest:class {
    cancel(){}
    async fetch(base,key,token){seen.push([base,key,token]); return waits}
  }})
  await page.restoreChannelAccess(ctx)
  page.settingsVisible=true
  page.balance={formatted:'managed'}
  const deep=page.fetchAccountBalance(deepseek)
  const key=page.fetchAccountBalance(byok)
  assert.deepEqual(seen,[['','',account.token],[api.baseUrl,api.apiKey,'']])
  page.clearAccountBalances()
  page.account={...account,token:'replacement'}
  settle({formatted:'old-balance'})
  await Promise.all([deep,key])
  assert.equal(page.apiBalanceText,'')
  assert.equal(page.deepBalanceText,'')
  assert.equal(page.balance.formatted,'managed')
})
