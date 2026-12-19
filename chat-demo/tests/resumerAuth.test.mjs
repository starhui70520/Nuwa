/**
 * 模块职责：Web 接手回归 RG-05 / RG-06 —— RankChord 例行令牌轮换不误杀兄弟标签在途请求、排队刷新复用新 Token，
 * 以及 API Key 绑定单键原子 JSON 与跨标签更新/重登有效凭据时不误退登。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { setImmediate as turn } from 'node:timers/promises'
import './fixtures.mjs'
import { SESSION_KEY, SIGNED_OUT, createRankChordStorage } from '../src/services/rankChordSession.ts'

const listeners = []
globalThis.window = {
  addEventListener(name, listener) {
    if (name === 'storage') listeners.push(listener)
  },
  setTimeout,
  clearTimeout,
}
const settings = await import('../src/services/settings.ts')
const {
  useSettings,
  saveVerifiedApiKey,
  setAuthMode,
  setDeepSeekAccountAuth,
  setRankChordAuth,
  setRankChordRankAIKey,
  syncStoredRankChordSession,
  API_PROFILE_KEY,
  getActiveSecret,
  hasActiveCredential,
} = settings
const { refreshRankChordSession } = await import('../src/services/api/rankchordAccount.ts')
const { watchActiveProvider } = await import('../src/services/api/providerSession.ts')

const storageEvent = (key) => {
  for (const listener of listeners) listener({ key })
}

/** RG-06：保存密钥仅一次 setItem 写入完整 JSON；兄弟标签更新/重登有效凭据只同步凭据，不把本页踢为未登录。 */
test('RG-06 API key binding is one atomic JSON write; sibling recredential keeps this tab signed in', (t) => {
  const providerA = {
    apiProtocol: 'openai',
    apiBaseUrl: 'https://a.invalid/v1',
    apiModel: 'model-a',
  }
  saveVerifiedApiKey('old-key', providerA)
  setAuthMode('api-key')
  assert.equal(getActiveSecret() === 'old-key', true)
  assert.deepEqual(JSON.parse(localStorage.getItem(API_PROFILE_KEY)), {
    apiKey: 'old-key',
    ...providerA,
  })
  for (const legacyKey of [
    'chat-demo:api-protocol',
    'chat-demo:api-base-url',
    'chat-demo:api-model',
  ]) {
    assert.equal(localStorage.getItem(legacyKey), null)
  }

  const original = localStorage.setItem
  const writes = []
  t.mock.method(localStorage, 'setItem', (key, value) => {
    writes.push([key, value])
    original(key, value)
  })
  const providerB = {
    apiProtocol: 'anthropic',
    apiBaseUrl: 'https://b.invalid/v1',
    apiModel: 'model-b',
  }
  saveVerifiedApiKey('atomic-key', providerB)
  const profileWrites = writes.filter(([key]) => key === API_PROFILE_KEY)
  assert.equal(profileWrites.length, 1)
  assert.deepEqual(JSON.parse(profileWrites[0][1]), { apiKey: 'atomic-key', ...providerB })
  assert.equal(getActiveSecret() === 'atomic-key', true)

  // 兄弟标签页把整份绑定更新为另一端点的新有效凭据：本页只更新凭据，仍保持 api-key 登录态。
  const siblingProfile = {
    apiKey: 'new-key',
    apiProtocol: 'openai',
    apiBaseUrl: 'https://new.invalid/v1',
    apiModel: 'model-new',
  }
  localStorage.setItem(API_PROFILE_KEY, JSON.stringify(siblingProfile))
  storageEvent(API_PROFILE_KEY)
  assert.equal(useSettings.getState().authMode, 'api-key')
  assert.equal(useSettings.getState().apiKey, 'new-key')
  assert.equal(useSettings.getState().apiBaseUrl, siblingProfile.apiBaseUrl)
  assert.equal(hasActiveCredential(), true)
  assert.equal(getActiveSecret() === 'new-key', true)

  // DeepSeek 兄弟标签页以新有效令牌重登：只同步令牌与展示标签，不得降级成 signed-out。
  setDeepSeekAccountAuth('dsh-old', 'Old label')
  assert.equal(getActiveSecret() === 'dsh-old', true)
  localStorage.setItem('chat-demo:dsh-token', 'dsh-new')
  localStorage.setItem('chat-demo:dsh-account-label', 'New label')
  storageEvent('chat-demo:dsh-token')
  assert.equal(useSettings.getState().authMode, 'deepseek-account')
  assert.equal(useSettings.getState().dshToken, 'dsh-new')
  assert.equal(useSettings.getState().dshAccountLabel, 'New label')
  assert.equal(hasActiveCredential(), true)
  assert.equal(getActiveSecret() === 'dsh-new', true)

  // 只有真正退出（令牌被清除）才停用当前模式。
  localStorage.removeItem('chat-demo:dsh-token')
  storageEvent('chat-demo:dsh-token')
  assert.equal(useSettings.getState().authMode, 'signed-out')
  assert.equal(hasActiveCredential(), false)
})

const account = (id = 'same') => ({
  accessToken: 'access-' + id,
  refreshToken: 'refresh-' + id,
  user: { id },
  expiresIn: 900,
})
const expireFresh = () => Date.now() + 900_000

/** RG-05：同账号同密钥的例行轮换只同步新令牌、不递增世代；重登同账号、密钥变更或退出才递增并中止在途请求。 */
test('RG-05 routine token rotation preserves generation and in-flight streams; re-login or logout invalidates them', () => {
  setRankChordAuth(account())
  setRankChordRankAIKey('managed-key')
  const initial = useSettings.getState()
  const sibling = createRankChordStorage(localStorage)
  const snapshot = sibling.load()
  assert.equal(snapshot.rcUser.id, 'same')
  sibling.save({
    ...snapshot,
    rcAccessToken: 'rotated-access',
    rcRefreshToken: 'rotated-refresh',
    rcAccessExpiresAt: expireFresh(),
  })
  const controller = new AbortController()
  const release = watchActiveProvider(controller)
  syncStoredRankChordSession()
  assert.equal(useSettings.getState().rcGeneration, initial.rcGeneration)
  assert.equal(useSettings.getState().rcAccessToken, 'rotated-access')
  assert.equal(useSettings.getState().rcRankaiApiKey, 'managed-key')
  assert.equal(controller.signal.aborted, false)
  assert.equal(release(), true)

  // 同账号重新登录（新登录世代、旧托管密钥被清空）仍必须递增世代使旧请求失效。
  const beforeRelogin = useSettings.getState()
  const relogin = createRankChordStorage(localStorage)
  const current = relogin.load()
  relogin.save({
    ...current,
    rcAccessToken: 'relogin-access',
    rcRefreshToken: 'relogin-refresh',
    rcAccessExpiresAt: expireFresh(),
    rcLoginId: 'new-login-generation',
    rcRankaiApiKey: null,
    rcRankaiKeyId: null,
  })
  syncStoredRankChordSession()
  assert.equal(useSettings.getState().rcGeneration, beforeRelogin.rcGeneration + 1)
  assert.equal(useSettings.getState().rcAccessToken, 'relogin-access')

  // 兄弟标签登出：递增世代并使旧的 RankAI 托管凭据失效。
  const beforeLogout = useSettings.getState()
  const logout = createRankChordStorage(localStorage)
  logout.load()
  logout.save(SIGNED_OUT)
  syncStoredRankChordSession()
  assert.equal(useSettings.getState().rcGeneration, beforeLogout.rcGeneration + 1)
  assert.equal(useSettings.getState().rcUser, null)
  assert.equal(useSettings.getState().authMode, 'signed-out')
  assert.equal(localStorage.getItem(SESSION_KEY), JSON.stringify(SIGNED_OUT))
})

/** RG-05：后进入跨标签刷新锁的标签页先同步兄弟刚刚写入的新令牌，直接复用新鲜 Access Token，绝不拿已作废 Refresh Token 重放。 */
test('RG-05 queued refresh reuses a sibling tab fresh token without a second refresh request', async () => {
  setRankChordAuth(account('queued'))
  setRankChordRankAIKey('managed-queued')
  const generation = useSettings.getState().rcGeneration
  const controller = new AbortController()
  const releaseWatcher = watchActiveProvider(controller)
  const originalFetch = globalThis.fetch
  let fetchCalls = 0
  globalThis.fetch = async (url) => {
    if (String(url).includes('/auth/refresh')) fetchCalls++
    throw new Error('refresh must not replay the rotated refresh token')
  }
  const navigatorDescriptor = Object.getOwnPropertyDescriptor(globalThis, 'navigator')
  let runQueued
  Object.defineProperty(globalThis, 'navigator', {
    configurable: true,
    value: {
      locks: {
        request(_name, callback) {
          return new Promise((resolve, reject) => {
            runQueued = () => Promise.resolve().then(callback).then(resolve, reject)
          })
        },
      },
    },
  })
  try {
    const pending = refreshRankChordSession(true)
    await turn()
    assert.equal(typeof runQueued, 'function', 'refresh should be queued behind the cross-tab lock')
    const sibling = createRankChordStorage(localStorage)
    const snapshot = sibling.load()
    sibling.save({
      ...snapshot,
      rcAccessToken: 'sibling-fresh-access',
      rcRefreshToken: 'sibling-fresh-refresh',
      rcAccessExpiresAt: expireFresh(),
    })
    runQueued()
    assert.equal(await pending, 'sibling-fresh-access')
    assert.equal(fetchCalls, 0)
    assert.equal(useSettings.getState().rcGeneration, generation)
    assert.equal(useSettings.getState().rcAccessToken, 'sibling-fresh-access')
    assert.equal(useSettings.getState().rcRefreshToken, 'sibling-fresh-refresh')
    assert.equal(controller.signal.aborted, false)
    assert.equal(releaseWatcher(), true)
  } finally {
    globalThis.fetch = originalFetch
    if (navigatorDescriptor) {
      Object.defineProperty(globalThis, 'navigator', navigatorDescriptor)
    } else {
      delete globalThis.navigator
    }
    settings.clearRankChordAuth()
  }
})
