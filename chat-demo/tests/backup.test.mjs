/**
 * 模块职责：iCloud 自动备份安全门控、Web Locks 异常自愈、IndexedDB 文件配额失败时的内存挂起原件兜底及 Android 流式原生 ZIP 中止保护测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`、`@capacitor/core` 与 `fflate`，覆盖 `backup.ts`、`exportArchive.ts`、`db.ts`、`store.ts`、`drafts.ts` 与 `attachments.ts`。
 * 核心约束：
 * 1. iCloud 自动备份在冷启动未就绪、初始化读库报错、会话列表为空/残缺、历史导入进行中或状态查询期间被用户关闭时绝不写出，防止残缺快照覆盖云端完好备份；
 * 2. `navigator.locks.request` 抛错不能永久卡死后续导入迁移任务；
 * 3. 当 `files` 表因 `QuotaExceededError` 写盘失败时，内存中挂起的附件原件仍可支撑预览、Web/iOS/Android 全变体 ZIP 导出与跨锁延迟删除；
 * 4. 导出途中若已编入索引的图片在写流前消失，Web 与 Android 原生流式导出均须立即抛错并在 Android 侧调用 `exportZipAbort`（绝不调用 `exportZipFinish`）。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { Capacitor } from '@capacitor/core'
import { unzipSync } from 'fflate'
import { attachment, conversation, native } from './fixtures.mjs'

Capacitor.PluginHeaders[0].methods.push(
  ...[
    'icloudStatus',
    'icloudBackupNow',
    'saveFileToDocuments',
    'exportZipBegin',
    'exportZipOpenEntry',
    'exportZipWriteChunk',
    'exportZipCloseEntry',
    'exportZipFinish',
    'exportZipAbort',
  ].map((name) => ({ name, rtype: 'promise' }))
)
const db = await import('../src/services/chat/db.ts')
const store = await import('../src/services/chat/store.ts')
const backup = await import('../src/services/chat/backup.ts')
const { exportArchive, exportArchiveToNativeAndroid } =
  await import('../src/services/chat/history/exportArchive.ts')
const { INDEX_PATH, imagePath, sessionPath } = await import('../src/services/chat/history/paths.ts')
const { useDrafts } = await import('../src/services/chat/drafts.ts')
const { useSettings } = await import('../src/services/settings.ts')
const { useUploads } = await import('../src/services/attachments.ts')
const { getActiveFileProviderScope, setOpenAIFileCapability } =
  await import('../src/services/api/openaiFiles.ts')

globalThis.window = { setTimeout: () => 0, clearTimeout() {} }
globalThis.document = { visibilityState: 'hidden' }
const png = Buffer.from(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
  'base64'
)
const unpack = async (blob) => unzipSync(new Uint8Array(await blob.arrayBuffer()))
const json = (bytes) => JSON.parse(new TextDecoder().decode(bytes))
const tick = () => new Promise((resolve) => setImmediate(resolve))

/** 临时接管 Capacitor 平台标识与 `nativePromise` 调用，测试结束后自动还原全局桥状态。 */
function bridge(t, platform, handler) {
  const original = { platform: Capacitor.getPlatform, invoke: Capacitor.nativePromise }
  native.enabled = true
  Capacitor.getPlatform = () => platform
  Capacitor.nativePromise = async (name, method, options) =>
    handler(method, options) ?? original.invoke(name, method, options)
  t.after(() => {
    Capacitor.getPlatform = original.platform
    Capacitor.nativePromise = original.invoke
    native.enabled = false
  })
}

/** 验证 iCloud 自动备份在启动失败、空表、列表不完整、导入中与并发防重入下的防覆盖门控机制。 */
test('iCloud never replaces a good backup during cold start, failed reads, empty or incomplete lists', async (t) => {
  const first = conversation('cloud-one', 1)
  const second = conversation('cloud-two', 2)
  await db.saveSession(first)
  await db.saveSession(second)
  const { maybeAutoBackupToIcloud: run } = backup
  const writes = []
  let checks = 0
  let disable = false
  let fail = true
  bridge(t, 'ios', (method, options) => {
    if (method === 'icloudStatus') {
      checks++
      if (disable) useSettings.setState({ icloudAutoBackup: false })
      return { available: true }
    }
    if (method === 'icloudBackupNow') {
      writes.push(options)
      if (fail) throw new Error('simulated iCloud write failure')
      return {}
    }
  })
  useSettings.setState({ icloudAutoBackup: true })
  const original = IDBObjectStore.prototype.getAll
  IDBObjectStore.prototype.getAll = function (...args) {
    if (this.name === 'sessionSummaries') throw new Error('simulated startup read failure')
    return original.apply(this, args)
  }
  try {
    const init = store.initChat()
    await run()
    await init
    assert.equal(store.useChatStore.getState().initError, true)
    await run()
    assert.equal(checks, 0)
  } finally {
    IDBObjectStore.prototype.getAll = original
  }
  await store.initChat()
  const { sessions } = store.useChatStore.getState()
  assert.equal(sessions.length, 2)
  store.useChatStore.setState({ sessions: [] })
  await run()
  store.useChatStore.setState({ sessions: sessions.slice(0, 1) })
  await run()
  store.useChatStore.setState({ sessions, importingHistory: true })
  await run()
  store.useChatStore.setState({ importingHistory: false })
  disable = true
  await run()
  assert.equal(writes.length, 0)
  disable = false
  useSettings.setState({ icloudAutoBackup: true })
  await run()
  assert.equal(writes.length, 1)
  fail = false
  await Promise.all([run(), run(), run()])
  await run()
  assert.equal(writes.length, 2)
  assert.equal(writes[1].name, 'deepseek_data-latest.zip')
  const zip = unzipSync(Buffer.from(writes[1].data, 'base64'))
  assert.deepEqual(
    json(zip[INDEX_PATH])
      .map((item) => item.id)
      .sort(),
    [first.id, second.id]
  )
  assert.equal(json(zip[sessionPath(second.id)]).messages.length, 4)
  await backup.clearHistory()
})

/** 验证单次 Web Lock 请求拒绝后队列锁正确释放，不会阻塞下一次历史归档导入。 */
test('a rejected Web Lock does not permanently block the next migration', async () => {
  const zip = new File([await exportArchive([conversation('after-lock', 1)])], 'data.zip')
  Object.defineProperty(navigator, 'locks', {
    value: {
      request: async () => {
        throw new Error('lock failed')
      },
    },
    configurable: true,
  })
  try {
    await assert.rejects(backup.importHistory(zip), /lock failed/)
  } finally {
    delete navigator.locks
  }
  assert.equal(await backup.importHistory(zip), 1)
  assert.equal((await db.loadSession('after-lock')).messages.length, 2)
  await backup.clearHistory()
})

/** 验证 IndexedDB `files` 表写入配额满时，挂起在内存中的附件原件仍可完成预览、iOS/Android/Web 导出、分支克隆回滚及跨锁安全删除。 */
test('pending originals survive preview, ZIP variants, failed branching and deletion of the source', async (t) => {
  const session = conversation('pending-source', 1)
  await db.saveSession(session)
  store.useChatStore.setState({
    ready: true,
    sessions: await db.loadSessionSummaries(),
    activeId: session.id,
    sessionCache: { [session.id]: session },
  })
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'openai',
    apiKey: 'synthetic',
    apiBaseUrl: 'https://offline.invalid/v1',
  })
  setOpenAIFileCapability('deepseek-flat')
  const picture = new File([png], 'test.png', { type: 'image/png' })
  const doc = new File(['document'], 'test.txt', { type: 'text/plain' })
  const attachments = [picture, doc].map((file, i) => ({
    id: 'pending-file-' + i,
    file,
    isImage: i === 0,
    previewUrl: null,
  }))
  const [image, documentFile] = attachments
  useDrafts.setState({ drafts: new Map([[session.id, { text: 'new question', attachments }]]) })
  useUploads.setState({
    tasks: Object.fromEntries(
      attachments.map(({ id }) => [
        id,
        {
          status: 'done',
          serverId: 'file-rk-' + id,
          serverIdScope: getActiveFileProviderScope(),
        },
      ])
    ),
  })
  const previousFetch = globalThis.fetch
  globalThis.fetch = async () =>
    new Response(
      'data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n',
      { headers: { 'Content-Type': 'text/event-stream' } }
    )
  const original = IDBObjectStore.prototype.put
  let failFiles = true
  IDBObjectStore.prototype.put = function (...args) {
    if (this.name === 'files' && failFiles) throw new DOMException('full', 'QuotaExceededError')
    return original.apply(this, args)
  }
  t.after(async () => {
    IDBObjectStore.prototype.put = original
    globalThis.fetch = previousFetch
    await backup.clearHistory()
  })
  assert.equal(store.sendMessage(session.id), true)
  while (store.useChatStore.getState().streaming[session.id]) await tick()
  await tick()
  assert.equal(
    store.useChatStore.getState().sessionCache[session.id].messages.at(-1).status,
    'done'
  )
  assert.equal(await db.hasFile(image.id), false)
  assert.deepEqual(Buffer.from(await (await store.loadMessageFile(image.id)).arrayBuffer()), png)
  assert.equal(await (await store.loadMessageFile(documentFile.id)).text(), 'document')
  const path = imagePath(session.id, image.id, picture.name)
  for (const result of [await backup.exportSession(session.id), await backup.exportHistory()]) {
    const zip = await unpack(result.blob)
    assert.deepEqual(Buffer.from(zip[path]), png)
    assert.equal(json(zip[sessionPath(session.id)]).messages.length, 4)
  }
  let iosZip
  const chunks = []
  let entryName
  bridge(t, 'ios', (method, options) => {
    if (method === 'saveFileToDocuments') {
      iosZip = unzipSync(Buffer.from(options.data, 'base64'))
      return {}
    }
    if (method === 'exportZipBegin') return { exportId: 'test' }
    if (method === 'exportZipOpenEntry') entryName = options.entryName
    if (method === 'exportZipWriteChunk' && entryName === path) {
      chunks.push(Buffer.from(options.dataBase64, 'base64'))
    }
    if (method.startsWith('exportZip')) return {}
  })
  await backup.exportAndSaveSelectedRounds(session.id, new Set([1]), 'zip')
  const selectedId = json(iosZip[INDEX_PATH])[0].id
  assert.notEqual(selectedId, session.id)
  assert.deepEqual(Buffer.from(iosZip[imagePath(selectedId, image.id, picture.name)]), png)
  await backup.exportAndSaveSession(session.id)
  assert.deepEqual(Buffer.from(iosZip[path]), png)
  await assert.rejects(
    backup.exportAndSaveSessions([session.id, 'missing-from-selection']),
    /Selected session disappeared/
  )
  Capacitor.getPlatform = () => 'android'
  await backup.exportAndSaveHistory()
  assert.deepEqual(Buffer.concat(chunks), png)
  native.enabled = false
  await assert.rejects(store.branchSession(session.id), { name: 'QuotaExceededError' })
  assert.equal((await db.loadSessionSummaries()).length, 1)
  assert.equal(await db.hasFile(image.id), false)
  store.useChatStore.setState({ sessionCache: {} })
  failFiles = false
  const branch = await store.branchSession(session.id)
  assert.ok(branch)
  // Hold a cross-tab lock. Later deletes must not remove originals until the export completes.
  const release = Promise.withResolvers()
  Object.defineProperty(navigator, 'locks', {
    value: {
      request: async (_, run) => {
        await release.promise
        return run()
      },
    },
    configurable: true,
  })
  const queued = backup.exportSession(session.id)
  const deletion = store.removeSession(session.id)
  try {
    await new Promise((resolve) => setImmediate(resolve))
    assert.equal(await db.hasFile(image.id), true)
    release.resolve()
    const zip = await unpack((await queued).blob)
    assert.deepEqual(Buffer.from(zip[path]), png)
    assert.equal(json(zip[sessionPath(session.id)]).messages.length, 4)
    assert.equal(await deletion, true)
    assert.equal(store.pendingSessionSnapshot(session.id), undefined)
    assert.deepEqual(Buffer.from(await (await db.loadFile(image.id)).arrayBuffer()), png)
    assert.equal(await (await db.loadFile(documentFile.id)).text(), 'document')
    assert.equal((await db.loadSession(branch.id)).messages.length, 4)
    assert.equal(await store.removeSession(branch.id), true)
    assert.equal(await db.hasFile(image.id), false)
    assert.equal(await db.hasFile(documentFile.id), false)
  } finally {
    release.resolve()
    delete navigator.locks
  }
})

/** 验证已记录进清单的图片在读取阶段消失时，内存与 Android 原生流式导出器均报错并在原生端触发 `exportZipAbort` 清理残片。 */
test('if an indexed image disappears before writing, both exporters fail and Android aborts the ZIP', async (t) => {
  const file = attachment('vanishing', png.length)
  const session = conversation('vanishing-session', 1, { file })
  async function* read() {
    await db.saveSession(session, [{ id: file.id, blob: new Blob([png]) }])
    yield session
    await db.deleteSession(session.id)
  }
  await assert.rejects(exportArchive(read()), /Image disappeared/)
  const calls = []
  bridge(t, 'android', (method) => {
    calls.push(method)
    if (method === 'exportZipBegin') return { exportId: 'vanishing-export' }
    if (method.startsWith('exportZip')) return {}
  })
  await assert.rejects(
    exportArchiveToNativeAndroid(read(), 'test.zip', 'save'),
    /Image disappeared/
  )
  assert.equal(calls.includes('exportZipFinish'), false)
  assert.equal(calls.at(-1), 'exportZipAbort')
})
