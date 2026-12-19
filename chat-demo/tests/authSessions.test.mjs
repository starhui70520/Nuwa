/**
 * 模块职责：RankChord / RankAI 账号会话原子存储、单飞（Single-Flight）令牌轮换刷新、跨标签页登出竞态隔离与平台压缩授权边界测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`，覆盖 `rankChordSession.ts`、`settings.ts`、`rankchordAccount.ts`、
 * `rankaiAccount.ts`、`balance.ts`、`client.ts` 与 `compactionConsent.ts`。
 * 核心约束：
 * 1. 旧版分散 `localStorage` 键仅做一次原子合并迁移，配额满（撕裂写风险）时回滚并保留旧对，已登出标记绝不从残留旧键死灰复燃；
 * 2. 令牌旋转刷新按登录代数（generation）单飞隔离：登出、切号或同账号重登均使旧在途刷新、资料、兑换、签到与余额响应失效（`account_changed`）；
 * 3. 未登录或凭证失活时，普通对话、文件上传与个人钱包绝不静默借用共享压缩通道或非当前模式的 BYOK 密钥；
 * 4. 外部/本地自定义接口调用平台压缩服务必须具备作用域显式授权（单次看门狗释放或全局开关关闭立即 abort 在途压缩请求）。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { setImmediate as turn } from 'node:timers/promises'
import './fixtures.mjs'

const { SESSION_KEY, SIGNED_OUT, createRankChordStorage } =
  await import('../src/services/rankChordSession.ts')
const {
  setRankChordAuth,
  clearRankChordAuth,
  setRankChordRankAIKey,
  getActiveSecret,
  hasActiveCredential,
  useSettings,
  syncStoredRankChordSession,
} = await import('../src/services/settings.ts')
const {
  refreshRankChordSession,
  exchangeRankAIManagedKey,
  runRankAIDailyCheckin,
  fetchRankChordMe,
  loginRankChordPassword,
} = await import('../src/services/api/rankchordAccount.ts')
const { fetchRankAIWallet, redeemRankAISubscription } =
  await import('../src/services/api/rankaiAccount.ts')
const { useBalance, refreshBalance } = await import('../src/services/api/balance.ts')
const { streamMessage, streamRankAICompaction, uploadFile, deleteFile } =
  await import('../src/services/api/client.ts')
const { watchCompactionConsent, mayAutoCompact, setPlatformCompactionEnabled, compactionScope } =
  await import('../src/services/chat/compactionConsent.ts')

const login = (id) =>
  setRankChordAuth({
    accessToken: 'access-' + id,
    refreshToken: 'refresh-' + id,
    user: { id },
    expiresIn: 900,
  })
const userId = () => useSettings.getState().rcUser?.id
const signedIn = () => Boolean(useSettings.getState().rcRefreshToken)
const json = (value, status = 200) => Response.json(value, { status })
const payload = (id) => ({
  user: { id },
  access_token: 'next-access',
  refresh_token: 'next-refresh',
})
/** 拦截全局 `fetch` 并返回可控挂起队列，用于精确编排并发网络响应到达顺序。 */
const mockPending = (t) => {
  const calls = []
  t.mock.method(
    globalThis,
    'fetch',
    async (url) =>
      new Promise((resolve) => {
        calls.push({ path: new URL(url).pathname, resolve })
      })
  )
  return calls
}
const active = () => {
  const { rcAccessToken, rcRefreshToken } = useSettings.getState()
  return [rcAccessToken === 'next-access', rcRefreshToken === 'next-refresh']
}
const signal = new AbortController().signal
const body = {
  model: 'sample',
  system: '',
  thinking: { type: 'disabled' },
  messages: [{ role: 'user', content: 'sample' }],
}
const changed = (error) => error.code === 'account_changed'
const unauthorized = (error) => error.status === 401

/** 验证旧版四键存储单次原子迁移、配额不足抗撕裂写保护、登出态持久化以及损坏记录下的安全重置。 */
test('legacy sessions migrate once, reject torn writes and preserve a signed-out restart', () => {
  const entries = new Map([
    ['chat-demo:rc-user', JSON.stringify({ id: 'legacy' })],
    ['chat-demo:rc-access-token', 'first'],
    ['chat-demo:rc-refresh-token', 'second'],
    ['chat-demo:rc-rankai-api-key', 'managed'],
  ])
  let full = true
  const storage = {
    getItem: (key) => entries.get(key) ?? null,
    setItem(key, value) {
      if (full) throw new Error('quota')
      entries.set(key, value)
    },
    removeItem: (key) => entries.delete(key),
  }
  const open = () => createRankChordStorage(storage)
  assert.equal(open().load().rcUser.id, 'legacy')
  assert.equal(entries.size, 4)
  full = false
  const first = open()
  const session = first.load()
  assert.equal(entries.size, 1)
  assert.equal(entries.has(SESSION_KEY), true)
  assert.equal(Boolean(session.rcRankaiApiKey), true)
  full = true
  assert.throws(
    () => first.save({ ...session, rcAccessToken: 'new', rcRefreshToken: 'new' }),
    /save/
  )
  const restored = open().load()
  assert.equal(restored.rcAccessToken === 'first' && restored.rcRefreshToken === 'second', true)
  first.save(SIGNED_OUT)
  assert.equal(open().load().rcUser, null)
  entries.set(SESSION_KEY, 'corrupt')
  entries.set('chat-demo:rc-user', JSON.stringify({ id: 'other' }))
  entries.set('chat-demo:rc-refresh-token', 'old')
  assert.equal(open().load().rcUser, null)
})

/** 验证 `localStorage` 配额耗尽时切换账号原子失败且内存与磁盘继续保持原账号令牌配对一致。 */
test('switching accounts fails atomically under quota pressure; reload retains the matching pair', (t) => {
  login('old')
  setRankChordRankAIKey('managed')
  t.mock.method(localStorage, 'setItem', () => {
    throw new Error('quota')
  })
  assert.throws(() => login('new'), /save/)
  assert.equal(userId(), 'old')
  const after = createRankChordStorage(localStorage).load()
  assert.equal(after.rcUser.id, 'old')
  assert.equal(after.rcRankaiApiKey === 'managed', true)
  clearRankChordAuth()
  assert.equal(signedIn(), false)
  assert.equal(createRankChordStorage(localStorage).load().rcUser, null)
})

/** 验证本标签页或兄弟标签页登出后，延迟返回的成功刷新响应无法恢复已退出的登录态。 */
test('logout invalidates delayed successful refresh, including a second tab before the storage event', async (t) => {
  const calls = mockPending(t)
  login('first')
  const old = refreshRankChordSession(true)
  clearRankChordAuth()
  calls[0].resolve(json(payload('first')))
  assert.equal(await old, null)
  assert.equal(signedIn(), false)
  login('first')
  const second = refreshRankChordSession(true)
  const sibling = createRankChordStorage(localStorage)
  sibling.load()
  sibling.save(SIGNED_OUT)
  calls[1].resolve(json(payload('first')))
  assert.equal(await second, null)
  syncStoredRankChordSession()
  assert.equal(signedIn(), false)
})

/** 验证同一登录会话共享单飞刷新请求，且上一账号的迟到 401 与 `finally` 清理不会污染新账号的在途刷新。 */
test('rotating refresh is single-flight per login; late 401 and old finally cannot affect a new flight', async (t) => {
  const calls = mockPending(t)
  login('first')
  const old = refreshRankChordSession(true)
  login('second')
  const next = refreshRankChordSession(true)
  calls[0].resolve(json({}, 401))
  assert.equal(await old, null)
  const same = refreshRankChordSession(true)
  assert.equal(calls.length, 2)
  calls[1].resolve(json(payload('second')))
  await Promise.all([same, next])
  assert.equal(userId(), 'second')
  assert.deepEqual(active(), [true, true])
  const saved = createRankChordStorage(localStorage).load()
  assert.equal(
    saved.rcAccessToken === 'next-access' && saved.rcRefreshToken === 'next-refresh',
    true
  )
})

/** 验证即使以相同用户 ID 退出并重新登录，前一次会话发出的资料查询、托管密钥换取与密码登录响应也全部作废。 */
test('re-login with the same user id still invalidates old profile, exchange and password responses', async (t) => {
  const calls = mockPending(t)
  login('same')
  const profile = fetchRankChordMe()
  const key = exchangeRankAIManagedKey({ force: true })
  const password = loginRankChordPassword('fixture', 'fixture')
  await turn()
  assert.equal(calls.length, 3)
  clearRankChordAuth()
  login('same')
  for (const call of calls) call.resolve(json({ ...payload('same'), api_key: 'obsolete' }))
  await Promise.all([assert.rejects(profile, changed), assert.rejects(password, changed)])
  assert.equal(await key, false)
  assert.equal(Boolean(getActiveSecret()), false)
  assert.deepEqual(active(), [false, false])
})

/** 验证切换账号后迟到的每日签到、钱包查询与订阅兑换响应均不会应用或触发新账号下的重试。 */
test('late checkin, wallet and redeem responses cannot apply or retry under the new account', async (t) => {
  const calls = mockPending(t)
  login('first')
  setRankChordRankAIKey('managed')
  const checkin = runRankAIDailyCheckin({ force: true })
  const wallet = fetchRankAIWallet()
  const redeem = redeemRankAISubscription('fixture')
  await turn()
  assert.equal(calls.length, 3)
  login('next')
  setRankChordRankAIKey('other')
  for (const call of calls) {
    call.resolve(
      json(
        { mode: 'strict_billing', granted: true, billing_mode: 'daily_grant' },
        call.path.endsWith('/redeem') ? 401 : 200
      )
    )
  }
  assert.equal(await checkin, null)
  await Promise.all([assert.rejects(wallet, changed), assert.rejects(redeem, changed)])
  assert.equal(useSettings.getState().rcDailyQuotaMode, 'unlimited')
  assert.equal(calls.length, 3)
})

/** 验证即使前后两把密钥前缀相同，先发出后到达的旧余额响应也不会覆盖新密钥的配额模式与余额，且本地缓存不落盘明文密钥。 */
test('a late balance response cannot apply the old quota even if credentials have matching prefixes', async (t) => {
  const calls = mockPending(t)
  login('first')
  setRankChordRankAIKey('sample-A')
  const previous = globalThis.window
  globalThis.window = { setTimeout: () => 0, clearTimeout() {} }
  t.after(() => {
    globalThis.window = previous
  })
  const before = refreshBalance({ force: true })
  setRankChordRankAIKey('sample-B')
  assert.equal(calls.length, 2)
  const data = (mode, value) =>
    json({
      app_daily_quota_mode: mode,
      balance_infos: [{ currency: 'CNY', total_balance: value }],
    })
  calls[1].resolve(data('daily_grant', '2'))
  await turn()
  calls[0].resolve(data('strict_billing', '1'))
  await before
  assert.equal(useSettings.getState().rcDailyQuotaMode, 'daily_grant')
  assert.equal(useBalance.getState().balance.totalBalance, '2.00')
  assert.equal(localStorage.getItem('chat-demo:balance-cache').includes('sample-'), false)
})

/** 验证同一网关地址下切换 API 协议或修改密钥时立即清空旧余额展示缓存。 */
test('switching protocols clears the previous provider balance even at the same origin', () => {
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'openai',
    apiKey: 'fixture',
    apiBaseUrl: 'https://offline.invalid/v1',
  })
  useBalance.setState({ balance: { totalBalance: '99.00' } })
  useSettings.setState({ apiProtocol: 'gemini' })
  assert.equal(useBalance.getState().balance, null)
  useBalance.setState({ balance: { totalBalance: '88.00' } })
  useSettings.setState({ apiKey: 'fixtura' })
  assert.equal(useBalance.getState().balance, null)
})

/** 验证常规聊天、文件上传删除及个人钱包接口严格校验当前激活凭证，绝不回退借用后台压缩通道或闲置 BYOK。 */
test('ordinary chat, files and personal services never fall back to shared compression or leftover BYOK', async (t) => {
  const calls = []
  t.mock.method(globalThis, 'fetch', async (url) => {
    calls.push(new URL(url).pathname)
    return json({}, 404)
  })
  clearRankChordAuth()
  useSettings.setState({ authMode: 'rankai-free', apiKey: 'inactive' })
  assert.equal(hasActiveCredential(), false)
  assert.equal(Boolean(getActiveSecret()), false)
  await assert.rejects(streamMessage('', body, signal).next(), unauthorized)
  await assert.rejects(fetchRankAIWallet(), unauthorized)
  login('managed')
  await assert.rejects(streamMessage('inactive', body, signal).next(), unauthorized)
  await assert.rejects(uploadFile('', new File(['sample'], 'sample.txt'), null), unauthorized)
  await assert.rejects(deleteFile('', 'sample'), unauthorized)
  await assert.rejects(redeemRankAISubscription('fixture'), unauthorized)
  assert.deepEqual(calls, ['/v1/app/auth/exchange'])
})

/** 验证自定义/本地供应商启用平台压缩须经作用域显式同意、单次授权即用即焚、撤销开关立即中止在途请求且不泄露用户自有 Bearer Key。 */
test('external and local providers require scoped approval, manual permission expires and revocation stops work', async (t) => {
  login('personal')
  assert.equal(mayAutoCompact(), true)
  const requests = []
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    requests.push({
      path: new URL(url).pathname,
      usedOwn: init.headers.Authorization === 'Bearer synthetic',
    })
    return json({}, 503)
  })
  const send = (signal) => streamRankAICompaction(body, signal).next()
  const blocked = (error) => error.status === 403
  const allowed = (error) => error.status === 503
  await assert.rejects(send(signal), allowed)
  localStorage.setItem('chat-demo:auth-mode', 'api-key')
  useSettings.setState({
    authMode: 'api-key',
    apiKey: 'synthetic',
    apiBaseUrl: 'http://localhost:8080/v1',
  })
  setPlatformCompactionEnabled(false)
  await assert.rejects(send(signal), blocked)
  const once = new AbortController()
  const releaseOnce = watchCompactionConsent(once, compactionScope())
  await assert.rejects(send(once.signal), allowed)
  releaseOnce()
  await assert.rejects(send(once.signal), blocked)
  assert.equal(mayAutoCompact(), false)
  setPlatformCompactionEnabled(true)
  const automatic = new AbortController()
  const release = watchCompactionConsent(automatic)
  await assert.rejects(send(automatic.signal), allowed)
  setPlatformCompactionEnabled(false)
  assert.equal(automatic.signal.aborted, true)
  release()
  setPlatformCompactionEnabled(true)
  useSettings.setState({ apiBaseUrl: 'https://offline.invalid/v1' })
  await assert.rejects(send(signal), blocked)
  assert.equal(requests.length, 3)
  assert.ok(requests.every(({ path, usedOwn }) => path.endsWith('/chat/completions') && !usedOwn))
})
