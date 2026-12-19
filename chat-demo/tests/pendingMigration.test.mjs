/**
 * 模块职责：Capacitor 原生待导入历史归档协调器（PendingMigration）并发去重、失败暂缓（Deferred）、提交后清理重试、旧壳固定路径兼容，以及原生最近相册异步读图期间的草稿发送锁测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs` 与 `@capacitor/core`，覆盖 `pendingMigration.ts`、`migrationBridge.ts`、
 * `exportArchive.ts`、`db.ts`、`store.ts`、`settings.ts`、`drafts.ts` 与 `attachments.ts`。
 * 核心约束：
 * 1. iOS 模态页返回回调、应用恢复前台与窗口聚焦并发触发时必须共享单次 ZIP 读取与合并事务，且仅在 IndexedDB 已提交会话后才调用 `clearPendingExport`；
 * 2. 每个完成任务仅凭自身不可变 `{ exportId, filePath }` 精确确认清理，绝不误删导入途中新入队的后续导出包；
 * 3. 损坏归档自动记入暂缓集以免阻塞队列中更早的有效归档或形成重启死循环；落库成功但原生删除失败时仅重试删除，绝不重复导入；
 * 4. 原生相册大图读取（`readDraftPhoto`）在途期间立即锁死回车与程序化发送，且草稿仅归属原目标会话，清空草稿或切换账号后迟到的图片结果一律作废。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { Capacitor } from '@capacitor/core'
import { native, conversation } from './fixtures.mjs'

Capacitor.PluginHeaders[0].methods.push(
  ...['consumePendingExport', 'clearPendingExport', 'openExportBrowser'].map((name) => ({
    name,
    rtype: 'promise',
  }))
)
const { PendingMigration } = await import('../src/services/chat/pendingMigration.ts')
const { BackupError } = await import('../src/services/chat/history/errors.ts')
const { launchIosMigrationBrowser, checkPendingAndroidMigration } =
  await import('../src/services/chat/migrationBridge.ts')
const { exportArchive } = await import('../src/services/chat/history/exportArchive.ts')
const { loadSession } = await import('../src/services/chat/db.ts')
const { useChatStore, sendMessage } = await import('../src/services/chat/store.ts')
const { useSettings } = await import('../src/services/settings.ts')
const { getDraft, setDraftText, readDraftPhoto, prepareDraftMessage, clearDraft, clearAllDrafts } =
  await import('../src/services/chat/drafts.ts')
const { useUploads } = await import('../src/services/attachments.ts')

globalThis.window = { setTimeout: () => 0, clearTimeout() {} }
const packet = (id) => ({
  hasPending: true,
  filePath: '/private/' + id + '.zip',
  fileName: 'export.zip',
  exportId: id,
})
const bytes = (id) => new TextEncoder().encode(id).buffer
const decode = (data) => new TextDecoder().decode(data)
const photo = () => new File(['image'], 'test.png', { type: 'image/png' })

/** 验证 iOS 直接回调与多次 `checkPendingAndroidMigration` 恢复事件共享唯一一次归档读取和确认清理。 */
test('iOS callback, resume and focus share one real ZIP import. Cleanup observes the committed IndexedDB session', async (t) => {
  const key = 'ios-one-import'
  const archive = await exportArchive([conversation(key, 2)])
  const original = {
    fetch: globalThis.fetch,
    nativePromise: Capacitor.nativePromise,
    platform: Capacitor.getPlatform,
  }
  native.enabled = true
  Capacitor.getPlatform = () => 'ios'
  useChatStore.setState({ ready: true })
  let pending = packet('ios-real')
  const started = Promise.withResolvers()
  const resume = Promise.withResolvers()
  let reads = 0
  let clears = 0
  t.after(() => {
    globalThis.fetch = original.fetch
    Capacitor.nativePromise = original.nativePromise
    Capacitor.getPlatform = original.platform
    native.enabled = false
  })
  globalThis.fetch = async () => {
    reads++
    started.resolve()
    await resume.promise
    return new Response(archive)
  }
  Capacitor.nativePromise = async (_, method, options) => {
    if (method === 'openExportBrowser') return packet('ios-real')
    if (method === 'consumePendingExport') return pending
    if (method === 'clearPendingExport') {
      assert.deepEqual(options, { exportId: 'ios-real', filePath: pending.filePath })
      assert.equal((await loadSession(key)).messages.length, 4)
      clears++
      pending = { hasPending: false }
      return { cleared: true, hasPending: false }
    }
    return original.nativePromise(_, method, options)
  }
  const direct = launchIosMigrationBrowser()
  await started.promise
  const focus = checkPendingAndroidMigration()
  const foreground = checkPendingAndroidMigration()
  assert.equal(clears, 0)
  resume.resolve()
  await Promise.all([direct, focus, foreground])
  await launchIosMigrationBrowser()
  assert.deepEqual([reads, clears], [1, 1])
})

/** 验证导入期间若有更新的导出包入队，前序任务仅精确清理自身文件并继续顺序消费新包。 */
test('a previous completion can only acknowledge its own immutable file, including when a newer export arrives first', async () => {
  const first = packet('A')
  const second = packet('B')
  const queue = [first]
  const commits = []
  const clears = []
  const ready = Promise.withResolvers()
  const go = Promise.withResolvers()
  const runner = new PendingMigration(
    {
      async consumePendingExport() {
        return queue.at(-1) ?? { hasPending: false }
      },
      async clearPendingExport({ exportId, filePath }) {
        assert.ok(commits.includes(exportId))
        const index = queue.findIndex(
          (item) => item.exportId === exportId && item.filePath === filePath
        )
        assert.notEqual(index, -1)
        queue.splice(index, 1)
        clears.push(exportId)
        if (exportId === 'A') assert.deepEqual(queue, [second])
        return { cleared: true, hasPending: queue.length > 0 }
      },
    },
    async (path) => bytes(path === first.filePath ? 'A' : 'B'),
    async (data) => {
      const id = decode(data)
      if (id === 'A') {
        ready.resolve()
        await go.promise
      }
      commits.push(id)
      return 0
    },
    assert.fail
  )
  const running = runner.check()
  await ready.promise
  queue.push(second)
  const next = runner.check()
  assert.equal(next, running)
  go.resolve()
  await running
  assert.deepEqual(commits, ['A', 'B'])
  assert.deepEqual(clears, commits)
})

/** 验证文件读取、格式校验或数据库事务失败时保留原生待导入文件供后续重试。 */
test('read, validation and transaction failures keep the export available for a later retry', async () => {
  for (const issue of ['read', 'invalid', 'quota']) {
    const current = packet('failure-' + issue)
    let failed = true
    let clears = 0
    const runner = new PendingMigration(
      {
        async consumePendingExport() {
          return current
        },
        async clearPendingExport() {
          clears++
          return { cleared: true }
        },
      },
      async () => {
        if (failed && issue === 'read') throw new Error('read failed')
        return bytes('zip')
      },
      async () => {
        if (failed) throw new Error(issue)
        return 0
      },
      () => {}
    )
    await assert.rejects(runner.check())
    assert.equal(clears, 0)
    failed = false
    await runner.check()
    assert.equal(clears, 1)
  }
})

/** 验证损坏归档跨重启自动暂缓并让路给队列中较早的正常归档，仅在用户显式 `retryDeferred` 时重新尝试。 */
test('invalid archives pause across restarts, older valid jobs drain and only an explicit retry reopens them', async () => {
  const queue = [packet('older'), packet('broken'), packet('broken-again')]
  const attempts = []
  let repaired = false
  const make = () => new PendingMigration(
    {
      async consumePendingExport({ excludeExportIds = [] } = {}) {
        return queue.findLast((item) => !excludeExportIds.includes(item.exportId)) ?? { hasPending: false }
      },
      async clearPendingExport({ exportId }) {
        assert.ok(repaired || exportId === 'older')
        queue.splice(queue.findIndex((item) => item.exportId === exportId), 1)
        return { cleared: true, hasPending: queue.length > 0 }
      },
    },
    async (path) => bytes(queue.find((item) => item.filePath === path).exportId),
    async (data) => {
      const id = decode(data)
      attempts.push(id)
      if (!repaired && id !== 'older') throw new BackupError('backupIncomplete')
      return 1
    },
    assert.fail
  )
  const first = make()
  await assert.rejects(first.check(), BackupError)
  assert.deepEqual(attempts, ['broken-again', 'broken', 'older'])
  assert.deepEqual(queue.map((item) => item.exportId), ['broken', 'broken-again'])
  const afterRestart = make()
  await afterRestart.check()
  await afterRestart.check()
  assert.equal(attempts.length, 3)
  assert.equal(afterRestart.hasDeferred(), true)
  repaired = true
  await afterRestart.retryDeferred()
  assert.deepEqual(attempts, ['broken-again', 'broken', 'older', 'broken-again', 'broken'])
  assert.equal(afterRestart.hasDeferred(), false)
  assert.equal(queue.length, 0)
})

/** 验证忽略 `excludeExportIds` 参数的旧版原生壳不会在损坏归档上无限循环重试，也不会静默丢弃文件。 */
test('older shells ignoring exclusions cannot loop on a broken archive or discard it', async () => {
  const item = packet('old-bridge')
  let attempts = 0
  let cleared = false
  const runner = new PendingMigration(
    {
      async consumePendingExport() { return cleared ? { hasPending: false } : item },
      async clearPendingExport() {
        cleared = true
        return { cleared: true }
      },
    },
    async () => bytes('invalid'),
    async () => {
      if (++attempts === 1) throw new BackupError('backupInvalidJson')
      return 0
    },
    assert.fail
  )
  await assert.rejects(runner.check(), BackupError)
  await runner.check()
  assert.equal(attempts, 1)
  assert.equal(cleared, false)
  await runner.retryDeferred()
  assert.equal(attempts, 2)
  assert.equal(cleared, true)
})

/** 验证 IndexedDB 已提交但原生 `clearPendingExport` 失败时，后续检查（含新建协调器实例）仅重试清理而不重复读取或导入。 */
test('native cleanup failure after commit retries cleanup only, including with a fresh coordinator', async () => {
  const current = packet('ack-failed')
  let clearAttempts = 0
  let reads = 0
  let commits = 0
  const warnings = []
  const make = () =>
    new PendingMigration(
      {
        async consumePendingExport() {
          return current
        },
        async clearPendingExport() {
          clearAttempts++
          if (clearAttempts === 1) throw new Error('native cleanup failed')
          return { cleared: clearAttempts > 2 }
        },
      },
      async () => {
        reads++
        return bytes('zip')
      },
      async () => {
        commits++
        return 1
      },
      (warning) => warnings.push(warning)
    )
  const runner = make()
  await assert.rejects(runner.check())
  await assert.rejects(runner.check())
  await make().check()
  assert.deepEqual([reads, commits, clearAttempts], [1, 1, 3])
  assert.deepEqual(warnings, ['cleanup', 'cleanup'])
})

/** 验证无 `exportId` 的旧版固定路径壳在清理前复检文件内容是否已被新导出覆盖，确保新内容先导入再清理。 */
test('old fixed-path shell checks for changed bytes before calling its unconditional clear', async () => {
  const path = '/private/pending_migration.zip'
  let content = 'A'
  const commits = []
  const cleared = []
  const runner = new PendingMigration(
    {
      async consumePendingExport() {
        return { hasPending: true, filePath: path, fileName: 'archive.zip' }
      },
      async clearPendingExport() {
        assert.ok(commits.includes(content))
        cleared.push(content)
      },
    },
    async () => bytes(content),
    async (buffer) => {
      commits.push(decode(buffer))
      if (content === 'A') content = 'B'
      return 1
    },
    assert.fail
  )
  await runner.check()
  assert.deepEqual(commits, ['A', 'B'])
  assert.deepEqual(cleared, ['B'])
})

const ready = () => {
  native.enabled = false
  clearAllDrafts()
  useSettings.setState({
    authMode: 'api-key',
    apiProtocol: 'gemini',
    apiBaseUrl: 'https://offline.invalid',
    apiKey: 'synthetic',
  })
  useChatStore.setState({ ready: true, activeId: null })
}
const prepare = (id) => prepareDraftMessage(getDraft(id), useUploads.getState().tasks)

/** 验证在途原生照片读取立即阻断发送、对同一照片去重，且允许在等待读图期间继续编辑草稿文字。 */
test('a pending native photo immediately blocks keyboard and programmatic sends, including a new chat', async () => {
  ready()
  setDraftText(null, 'new draft')
  const next = Promise.withResolvers()
  const read = readDraftPhoto(
    null,
    'photo',
    () => next.promise,
    () => true
  )
  assert.equal(prepare(null), null)
  assert.equal(sendMessage(null), false)
  assert.deepEqual(await readDraftPhoto(null, 'photo', assert.fail, () => true), {})
  assert.equal(getDraft(null).text, 'new draft')
  setDraftText(null, 'edited while reading')
  next.resolve(photo())
  await read
  const prepared = prepare(null)
  assert.equal(prepared.files.length, 1)
  assert.equal(prepared.text, 'edited while reading')
})

/** 验证切换活跃会话不影响原草稿归属，且清空原草稿并重新输入后，旧异步读图回调不会注入过期照片。 */
test('overlapping reads finish only into their original draft and clearing invalidates old callbacks', async () => {
  ready()
  const a = Promise.withResolvers()
  const b = Promise.withResolvers()
  const one = readDraftPhoto(
    'first',
    'a',
    () => a.promise,
    () => true
  )
  const two = readDraftPhoto(
    'first',
    'b',
    () => b.promise,
    () => true
  )
  useChatStore.setState({ activeId: 'second' })
  setDraftText('second', 'other draft')
  b.resolve(photo())
  await two
  assert.equal(prepare('first'), null)
  assert.equal(prepare('second').text, 'other draft')
  assert.equal(prepare('second').files.length, 0)
  clearDraft('first')
  setDraftText('first', 'replacement')
  a.resolve(photo())
  await one
  assert.equal(prepare('first').text, 'replacement')
  assert.equal(prepare('first').files.length, 0)
  assert.equal(prepare('second').files.length, 0)
})

/** 验证读图抛错、全局清空草稿以及读图期间切换 API 密钥作用域时，均不会把过期照片挂载或上传至新会话。 */
test('failed picks, cancelled history and changed accounts never attach or upload a stale selection', async () => {
  ready()
  setDraftText('a', 'draft')
  const failure = await readDraftPhoto(
    'a',
    'photo',
    async () => {
      throw new Error('read failed')
    },
    () => true
  )
  assert.equal(failure.error.key, 'draftPhotoReadFailed')
  assert.equal(prepare('a').text, 'draft')
  const next = Promise.withResolvers()
  const cancelled = readDraftPhoto(
    'a',
    'photo',
    () => next.promise,
    () => true
  )
  clearAllDrafts()
  next.resolve(photo())
  await cancelled
  assert.equal(prepare('a'), null)
  const changed = readDraftPhoto(
    'a',
    'photo',
    async () => photo(),
    () => true
  )
  useSettings.setState({ apiKey: 'other' })
  assert.equal((await changed).error.key, 'attachmentScopeChanged')
  assert.equal(prepare('a'), null)
})
