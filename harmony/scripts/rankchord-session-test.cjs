'use strict'

/**
 * 模块职责：RankChord 账号会话与托管钱包状态机回归测试套件（HMY-01/02/09、SYS-10），覆盖钱包 401 令牌轮换与托管 Key 置换、并发控制器单次刷新合并、迟到请求跨代隔离、Asset Store 半截写入恢复及头像解码上传门控。
 * 调用链与依赖：通过 `node:test` 运行，依赖 `./native-test-runtime.cjs` 沙箱测试 `NativeRankChordAccount`、`NativeRankChordSessionStore`、`NativeRankAIBalance`、`NativeRankChordAvatar` 与 `NativeChat.pickAndUploadRankChordAvatar`。
 * 核心约束：
 * 1. 每次 `boot()` 均重新加载全新生产模块实例，仅保留模拟持久层（`Preferences` 与 `AssetStoreKit`）以复现真实冷重启恢复行为。
 * 2. 登出或切换新用户（如 A -> B）后，旧世代在途的刷新、资料拉取、托管密钥置换或 401 失效绝不允许篡改新用户的会话或配额模式。
 */
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { context, sandbox, gate, pageMethods } = require('./native-test-runtime.cjs')
const ctx = context()
const notFound = () => Object.assign(new Error('not found'), { code: 24000002 })
const id = map => Buffer.from(map.get('alias')).toString()
const response = data => ({ status: 200, body: JSON.stringify(data) })
const payload = (owner, v = '1') => ({ user: { id: owner }, session_id: owner,
  access_token: 'access-' + owner + v, refresh_token: 'refresh-' + owner + v, expires_in: 3600 })
const exchange = value => response({ api_key: 'managed-' + value, key_id: value })

/** 创建支持故障注入（`beforeFlush`、`flush`、`write`、`remove`、`preferences`）并可反复冷启动（`boot()`）的 RankChord 存储测试夹具。 */
function fixture() {
  const records = new Map()
  const assets = new Map()
  const faults = {}
  const boot = () => {
    const cache = new Map(records)
    const prefs = {
      async get(key, fallback) { return cache.get(key) ?? fallback },
      async put(key, value) { cache.set(key, value) },
      async flush() {
        if (faults.beforeFlush) await faults.beforeFlush()
        if (faults.flush) throw new Error('disk full')
        for (const [key, value] of cache) records.set(key, value)
      },
    }
    const asset = {
      Tag: { ALIAS: 'alias', SECRET: 'secret' }, ReturnType: {}, Accessibility: {},
      async query(query) {
        if (!assets.has(id(query))) throw notFound()
        return [new Map([['secret', assets.get(id(query))]])]
      },
      async remove(query) {
        if (faults.remove) throw new Error('remove failed')
        if (!assets.delete(id(query))) throw notFound()
      },
      async update(query, attrs) {
        if (!assets.has(id(query))) throw notFound()
        if (faults.write) await faults.write(id(query))
        assets.set(id(query), attrs.get('secret'))
      },
      async add(attrs) {
        if (faults.write) await faults.write(id(attrs))
        assets.set(id(attrs), attrs.get('secret'))
      },
    }
    const { load } = sandbox({
      '@kit.AssetStoreKit': { asset },
      '@kit.ArkData': { preferences: { async getPreferences() {
        if (faults.preferences) throw new Error('preferences offline')
        return prefs
      } } },
      '@kit.BasicServicesKit': { deviceInfo: { marketName: 'synthetic' } },
      '@kit.RemoteCommunicationKit': {}, '@kit.ShareKit': {}, './NativeImmersiveUI': {},
    })
    const api = load('./NativeRankChordAccount')
    const controller = () => new api.NativeRankChordController()
    const rc = controller()
    const balance = new (load('./NativeRankAIBalance').NativeRankAIBalanceClient)()
    const login = async (owner, version) => {
      rc.requestHttp = async () => response(payload(owner, version))
      return (await rc.loginPassword(ctx, 'synthetic', '', null)).session
    }
    return { api, controller, rc, balance, login, load: () => api.loadNativeRankChordSession(ctx) }
  }
  return { boot, records, assets, faults }
}

test('HMY-01 wallet 401 rotates a token, exchanges a managed key and applies only the billing mode', async () => {
  const { boot } = fixture()
  const { login, rc, balance } = boot()
  const first = await login('A')
  rc.requestHttp = async () => exchange('old')
  const before = await rc.exchangeManagedRankAIKey(ctx, first, true)
  let walletCalls = 0, exchanges = 0
  balance.rcpFetch = async () => ++walletCalls === 1 ? { status: 401 } :
    { status: 200, text: JSON.stringify({ billing_mode: 'strict_billing' }) }
  balance.controller.requestHttp = async path => {
    if (path.endsWith('/refresh')) return response(payload('A', '2'))
    return ++exchanges === 1 ? { status: 401 } : exchange('new')
  }
  const updates = []
  await balance.fetchWallet(ctx, before, next => updates.push(next))
  assert.equal(walletCalls, 2)
  for (const session of [updates.at(-1), await boot().load()]) {
    assert.equal(session.refreshToken, 'refresh-A2')
    assert.equal(session.rankaiApiKey, 'managed-new')
    assert.equal(session.dailyQuotaMode, 'strict_billing')
  }
})

test('HMY-02 parallel controllers and a delayed 401 share a single refresh for one credential', async () => {
  const { login, controller } = fixture().boot()
  const session = await login('A')
  const clients = [controller(), controller(), controller()]
  let calls = 0
  const release = gate()
  for (const client of clients) client.requestHttp = async () => {
    ++calls
    await release.promise
    return response(payload('A', '2'))
  }
  const all = Promise.all(clients.map(item => item.refreshSession(ctx, session, true)))
  release.resolve()
  for (const next of await all) assert.equal(next.refreshToken, 'refresh-A2')
  assert.equal((await clients[0].refreshSession(ctx, session, true)).accessToken, 'access-A2')
  assert.equal(calls, 1)
})

test('SYS-10 late refresh, profile, managed authentication, wallet and 401 cannot change a later sign-in', async () => {
  for (const channel of ['refresh', 'profile', 'exchange', 'wallet', 'rejected', 'login']) {
    const { boot } = fixture()
    const { login, controller, balance, rc } = boot()
    const session = await login('A')
    const held = gate(), entered = gate()
    const slow = controller()
    const request = async () => {
      entered.resolve()
      await held.promise
      if (channel === 'rejected') return { status: 401 }
      if (channel === 'wallet') return { status: 200, text: JSON.stringify({ billing_mode: 'daily_grant' }) }
      if (channel === 'exchange') return exchange('stale')
      return response(payload('A', '2'))
    }
    slow.requestHttp = request
    balance.controller.requestHttp = async () => exchange('A')
    balance.rcpFetch = request
    const calls = {
      refresh: () => slow.refreshSession(ctx, session, true),
      profile: () => slow.fetchMe(ctx, session, true),
      exchange: () => slow.exchangeManagedRankAIKey(ctx, session, true),
      wallet: () => balance.fetchWallet(ctx, session, () => {}),
      rejected: () => slow.refreshSession(ctx, session, true),
      login: () => slow.loginPassword(ctx, 'synthetic', '', null),
    }
    const pending = calls[channel]().catch(() => null)
    await entered.promise
    await rc.logout(ctx, session)
    await login('B')
    held.resolve()
    const result = await pending
    const after = await boot().load()
    assert.equal(after?.user.id, 'B', channel)
    assert.equal(after?.dailyQuotaMode, '', channel)
    assert.equal(after?.rankaiApiKey, '', channel)
    assert.equal(result, null, channel)
  }
})

test('SYS-10 slow profile and exchange merge into the latest token generation', async () => {
  const { boot } = fixture()
  const { controller, login } = boot()
  const session = await login('A')
  const rc = controller(), profile = controller()
  const entered = gate(), release = gate()
  profile.requestHttp = async () => {
    entered.resolve()
    await release.promise
    return response({ id: 'A', nickname: 'display' })
  }
  const pending = profile.fetchMe(ctx, session, true)
  await entered.promise
  rc.requestHttp = async () => response(payload('A', '2'))
  await rc.refreshSession(ctx, session, true)
  rc.requestHttp = async () => exchange('current')
  await rc.exchangeManagedRankAIKey(ctx, session, true)
  release.resolve()
  await pending
  const saved = await boot().load()
  assert.equal(saved.refreshToken, 'refresh-A2')
  assert.equal(saved.rankaiApiKey, 'managed-current')
  assert.equal(saved.user.nickname, 'display')
})

test('SYS-10 restart never combines two users after a short Asset Store update or preference publication failure', async () => {
  for (const point of [1, 2, 'flush']) {
    const { boot, faults, records } = fixture()
    const { login, rc } = boot()
    const old = await login('A')
    rc.requestHttp = async () => exchange('A')
    await rc.exchangeManagedRankAIKey(ctx, old, true)
    let count = 0
    faults.write = () => { if (++count === point) throw new Error('asset unavailable') }
    faults.flush = point === 'flush'
    await assert.rejects(login('B'))
    faults.flush = false
    const survived = await boot().load()
    assert.equal(survived.user.id, 'A')
    assert.equal(survived.refreshToken, 'refresh-A1')
    assert.equal(survived.rankaiApiKey, 'managed-A')
    assert.doesNotMatch(JSON.stringify([...records]), /access-A|refresh-A|managed-A/)
  }
})

test('SYS-10 legacy aliases remain readable while a failed cleanup after logout never restores a session', async () => {
  const { boot, faults, assets, records } = fixture()
  records.set('user', JSON.stringify({ id: 'old' }))
  assets.set('nuwa_rc_refresh_token', new TextEncoder().encode('legacy'))
  const { rc, load } = boot()
  const old = await load()
  assert.equal(old.refreshToken, 'legacy')
  rc.requestHttp = async () => response(payload('old', 'next'))
  const changed = await rc.refreshSession(ctx, old, true)
  assert.equal((await boot().load()).refreshToken, 'refresh-oldnext')
  faults.remove = true
  await rc.logout(ctx, changed)
  assert.equal(await boot().load(), null)
})

test('HMY-09 failed avatar decoder must rewind the same descriptor and reject short or missing originals', async () => {
  for (const createThrows of [true, false]) {
    let released = 0, closed = 0
    const image = { createImageSource() {
      if (createThrows) throw new Error('unsupported decoder')
      return { async getImageInfo() { throw new Error('no preview') }, async release() { ++released } }
    } }
    const { load, fileIo } = sandbox({ '@kit.ImageKit': { image } })
    const { readNativeRankChordAvatar: read } = load('./NativeRankChordAvatar')
    const path = 'preview.png'
    const raw = Buffer.from([1, 2, 3, 4, 5, 6, 7])
    fileIo.data.set(path, raw)
    fileIo.read = async (fd, bytes, opt) => fileIo.readSync(fd, bytes,
      { offset: opt?.offset ?? raw.length, length: 2 })
    fileIo.close = async () => { ++closed }
    const photo = await read(path)
    assert.deepEqual(Buffer.from(photo.bytes), raw)
    assert.equal(photo.mime, 'image/png')
    fileIo.read = async () => 0
    await assert.rejects(read(path), /读取不完整/)
    assert.equal(closed, 2)
    assert.equal(released, createThrows ? 0 : 2)
  }
})

test('HMY-09 closing the account or switching users during picker and decode never uploads an avatar', async () => {
  for (const phase of ['picker', 'decode']) {
    const { boot } = fixture()
    const { login, rc, api } = boot()
    const owner = await login('A')
    let reads = 0, uploads = 0
    const page = pageMethods({ ...api,
      photoAccessHelper: { PhotoSelectOptions: class {}, PhotoViewMIMETypes: {}, PhotoViewPicker: class {
        async select() {
          if (phase === 'picker') {
            await rc.logout(ctx, owner)
            page.rcSession = null
          }
          return { photoUris: ['synthetic'] }
        }
      } },
      async readNativeRankChordAvatar() {
        ++reads
        page.rcSession = await login('B')
        return { bytes: new ArrayBuffer(1), mime: 'image/png' }
      },
    }, ['pickAndUploadRankChordAvatar'])
    const notices = []
    Object.assign(page, { host: () => ctx, rcSession: owner, toast: msg => notices.push(msg),
      rcController: { uploadAvatar: async () => ++uploads } })
    await page.pickAndUploadRankChordAvatar()
    assert.equal(reads, phase === 'picker' ? 0 : 1)
    assert.equal(uploads, 0)
    assert.equal(page.rcProfileSaving, false)
    assert.deepEqual(notices, [])
  }
})

test('SYS-10 invalidation during an unfinished asset write wins on disk and in memory', async () => {
  const { boot, faults } = fixture()
  const { login, rc, api } = boot()
  const owner = await login('A')
  const entered = gate(), released = gate()
  faults.write = async () => { entered.resolve(); await released.promise }
  rc.requestHttp = async () => response(payload('A', '2'))
  const rotating = rc.refreshSession(ctx, owner, true)
  await entered.promise
  const clearing = rc.logout(ctx, owner)
  assert.equal(api.currentRankChordSession(owner), null)
  released.resolve()
  assert.equal(await rotating, null)
  await clearing
  assert.equal(await boot().load(), null)
})

test('SYS-10 in-memory rotation survives a failed secret write and is retried without replay', async () => {
  const { boot, faults } = fixture()
  const { login, rc, api } = boot()
  const owner = await login('A')
  rc.requestHttp = async () => response(payload('A', '2'))
  faults.write = async () => { throw new Error('asset unavailable') }
  const rotated = await rc.refreshSession(ctx, owner, true)
  assert.equal(rotated.refreshToken, 'refresh-A2')
  faults.write = undefined
  rc.requestHttp = () => assert.fail('must not replay the old refresh token')
  assert.equal((await rc.refreshSession(ctx, owner, true)).refreshToken, 'refresh-A2')
  await api.setRankChordQuotaMode(ctx, owner, 'daily_random')
  assert.equal((await boot().load()).refreshToken, 'refresh-A2')
})

test('a cancelled account switch during publication preserves the previous durable identity', async () => {
  const { boot, faults } = fixture()
  const { login, rc, load } = boot()
  await login('A')
  const entered = gate(), released = gate()
  faults.beforeFlush = async () => {
    faults.beforeFlush = undefined
    entered.resolve()
    await released.promise
  }
  const switching = login('B')
  await entered.promise
  rc.requestHttp = async () => { throw new Error('cancelled') }
  await assert.rejects(rc.loginPassword(ctx, 'synthetic', '', null))
  released.resolve()
  await assert.rejects(switching)
  assert.equal((await load()).user.id,'A')
  assert.equal((await boot().load()).user.id,'A')
})

test('logout still erases credentials when the metadata store cannot be opened', async () => {
  const { boot, faults } = fixture()
  const { login, rc, load } = boot()
  const owner = await login('A')
  faults.preferences = true
  await assert.rejects(rc.logout(ctx, owner))
  faults.preferences = false
  assert.equal(await load(),null)
  assert.equal(await boot().load(),null)
  const next = await login('B')
  assert.equal((await load()).user.id,next.user.id)
})

test('new logins do not imply an unlimited quota until confirmed', async () => {
  const { boot } = fixture()
  const { login } = boot()
  assert.notEqual((await login('A')).dailyQuotaMode, 'unlimited')
  assert.notEqual((await boot().load()).dailyQuotaMode, 'unlimited')
})

test('a wallet response without a quota mode never downgrades a confirmed paid session to free', async () => {
  const { boot } = fixture()
  const { login, api, balance } = boot()
  const owner = await login('A')
  await api.setRankChordQuotaMode(ctx, owner, 'strict_billing')
  balance.controller.requestHttp = async () => exchange('A')
  balance.rcpFetch = async () => ({ status: 200, text: '{}' })
  const wallet = await balance.fetchWallet(ctx, owner, () => {})
  assert.equal(wallet.billingMode, 'strict_billing')
  assert.equal((await boot().load()).dailyQuotaMode, 'strict_billing')
})
