'use strict'

/**
 * 模块职责：HarmonyOS 原生硬件与系统资源生命周期回归测试套件（HMY-05/06/07/08），覆盖跨设备流转（Continuity）状态净化、远端下载中断句柄单次关闭、动图 AVIF 像素帧释放以及系统相机拍照回填与临时文件清理。
 * 调用链与依赖：通过 `node:test` 执行，依赖 `./native-test-runtime.cjs` 提取并验证 `NativeContinuity`、`NativeShareImport`/`NativeRemoteDownload`、`NativeAvifImage`、`NativeSystemCamera` 与 `NativeChat` 的组件方法。
 * 核心约束：
 * 1. 跨设备接续发送与接收必须将 `pending`/`streaming` 助手消息收敛为 `stopped` 并剥离瞬态 `serverId`/`serverBinding`，且不得污染发送端内存中的在途会话对象。
 * 2. 系统相机拍照确认后才导入，取消或各阶段抛错后释放暂存文件；下载中断后迟到的 `dataReceive` 分片严禁写入已关闭文件。
 */
const assert = require('node:assert/strict')
const { test } = require('node:test')
const { join } = require('node:path')
const { readFileSync } = require('node:fs')
const { componentMethods, pageMethods, gate, sandbox, context, conversation, native } = require('./native-test-runtime.cjs')

test('HMY-05 sender and receiver settle pending and streaming without altering the live branch', async () => {
  const { api, load } = sandbox({ '@kit.AbilityKit': {
    AbilityConstant: { OnContinueResult: { AGREE: 1, REJECT: -1 } },
    wantConstant: { Params: { SUPPORT_CONTINUE_PAGE_STACK_KEY: 'stack' } },
  } })
  const transfer = load('./NativeContinuity')
  const session = conversation(api, 3)
  session.messages[1].status = 'pending'
  session.messages[3].status = 'streaming'
  session.messages[5].status = 'error'
  session.messages[0].files = [{ id: 'local', local: true, serverId: 'ephemeral', serverBinding: 'hidden', excludeFromMemory: true }]
  transfer.updateNativeContinuationSnapshot(context(), { session, authenticated: true, draftText: '', thinking: true, search: false })
  const parameters = {}
  assert.equal(await transfer.prepareNativeContinuation(context(), parameters), 1)
  const sent = JSON.parse(parameters.nuwaContinueSessionJson)
  const statuses = item => item.messages.filter(m => m.role === 'assistant').map(m => m.status)
  assert.deepEqual(statuses(sent), ['stopped', 'stopped', 'error'])
  assert.deepEqual(statuses(session), ['pending', 'streaming', 'error'])
  assert.doesNotMatch(parameters.nuwaContinueSessionJson, /ephemeral|hidden/)
  const previous = global.AppStorage
  try {
    global.AppStorage = { setOrCreate() {} }
    parameters.nuwaContinueSessionJson = JSON.stringify(session)
    await transfer.restoreNativeContinuationFromWant(context(), { parameters })
    const received = transfer.takePendingNativeContinuation().session
    assert.deepEqual(statuses(received), ['stopped', 'stopped', 'error'])
    assert.equal(received.messages[0].files[0].excludeFromMemory, true)
    assert.equal(received.messages[0].files[0].local, false)
    assert.equal(transfer.takePendingNativeContinuation(), null)
  } finally { global.AppStorage = previous }
})

test('HMY-07 download abort closes each handle once, discards late bytes and keeps the local failure message', async () => {
  for (const fault of ['redirect', 'limit', 'write', 'fsync', 'close', 'network', 'ok']) {
    const { http, fileIo, load } = sandbox()
    const ctx = { cacheDir: '/synthetic' }
    fileIo.dirs.add(ctx.cacheDir)
    let closes = 0, destroys = 0, late = 0
    const write = fileIo.writeSync
    fileIo.writeSync = (fd, bytes) => {
      if (closes > 0) late++
      if (fault === 'write') return 0
      return write(fd, bytes)
    }
    fileIo.fsync = async () => { if (fault === 'fsync') throw new Error('unwritable') }
    fileIo.close = async () => {
      closes++
      if (fault === 'close') throw new Error('flush failed')
    }
    const events = {}
    http.createHttp = () => ({
      on(name, cb) { events[name] = cb },
      destroy() { ++destroys },
      async requestInStream() {
        if (fault === 'redirect') return 302
        if (fault === 'network') throw new Error('connection')
        if (fault === 'limit') events.dataReceive({ byteLength: 512 * 1024 * 1024 + 1 })
        else events.dataReceive(new Uint8Array([0x50, 0x4b, 3, 4]).buffer)
        if (fault === 'limit' || fault === 'write') throw new Error('request destroyed')
        return 200
      },
    })
    const job = load('./NativeShareImport').importNativeLink(ctx, 'https://fixture.invalid/archive.zip')
    if (fault === 'ok') {
      const result = await job
      assert.equal(result.kind, 'archive')
      assert.equal(fileIo.data.get(result.archivePath).length, 4)
      await fileIo.unlink(result.archivePath)
    } else {
      const expected = fault === 'redirect' ? /重定向/ : fault === 'limit' ? /过大/ :
        fault === 'network' ? /网络/ : /存储空间/
      await assert.rejects(job, expected, fault)
    }
    events.dataReceive?.(new ArrayBuffer(1))
    assert.equal(closes, fault === 'ok' ? 2 : 1, fault)
    assert.equal(destroys, 1, fault)
    assert.equal(late, 0, fault)
    assert.equal(fileIo.data.size, 0, fault)
  }
})

test('HMY-08 poster and animated frames retain one visibility observer and release the last frame once', () => {
  const source = readFileSync(join(native, 'NativeAvifImage.ets'), 'utf8')
  const build = source.slice(source.indexOf('  build()'))
  assert.doesNotMatch(build, /if\s*\([^)]*this\.pixels/)
  let releases = 0, starts = 0
  const card = componentMethods({ releasePixels: item => { if (item) ++releases } }, 'NativeAvifImage',
    'NativeAvifImage', ['syncPlayback', 'stopPlayback', 'showFrame', 'aboutToAppear', 'aboutToDisappear'])
  Object.assign(card, { active: true, mounted: true, visible: true, originalPath: 'file', playbackPath: '',
    generation: 0, closeAnimation() {}, play() { ++starts } })
  card.syncPlayback()
  card.showFrame({})
  card.syncPlayback()
  assert.equal(starts, 1)
  card.aboutToDisappear()
  card.aboutToAppear()
  card.visible = true
  card.syncPlayback()
  assert.equal(releases, 1)
})

/** 模拟系统相机的确认、取消、文件访问及异步返回。 */
function cameraRuntime(stage, waitForPicker) {
  const events = []
  const context = { cacheDir: '/private' }
  const file = {}
  let path
  const fileIo = {
    OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
    async open(target) {
      path = target
      assert.match(path, /^\/private\/camera_[a-zA-Z0-9-]+\.jpg$/)
      events.push('open')
      if (stage === 'open') throw new Error(stage)
      return file
    },
    async close(target) {
      assert.equal(target, file)
      events.push('close')
      if (stage === 'close') throw new Error(stage)
    },
    async unlink(target) {
      assert.equal(target, path)
      events.push('unlink')
    },
  }
  const cameraPicker = {
    PickerMediaType: { PHOTO: 1 },
    async pick(ctx, types, profile) {
      assert.equal(ctx, context)
      assert.deepEqual(types, [1])
      assert.deepEqual(profile, { cameraPosition: 2, saveUri: 'file://' + path })
      events.push('picker')
      if (waitForPicker) await waitForPicker()
      if (stage === 'picker') throw new Error(stage)
      if (stage === 'unavailable') return { resultCode: 2097152, resultUri: '' }
      return { resultCode: stage === 'cancel' ? -1 : 0, resultUri: stage === 'fallback' ? '' : 'file://confirmed.jpg' }
    },
  }
  const fileUri = { getUriFromPath(p) { if (stage === 'uri') throw new Error(stage); return 'file://' + p } }
  const camera = { CameraPosition: { CAMERA_POSITION_BACK: 2 } }
  const env = sandbox({ '@kit.CameraKit': { camera, cameraPicker }, '@kit.CoreFileKit': { fileIo, fileUri } })
  const { importSystemCameraPhoto } = env.load('./NativeSystemCamera')
  return {
    events, api: env.api, context, pick: importSystemCameraPhoto,
    start: () => importSystemCameraPhoto(context, async uri => {
      assert.equal(uri, stage === 'fallback' ? 'file://' + path : 'file://confirmed.jpg')
      events.push('import')
      await Promise.resolve()
      assert.equal(events.includes('unlink'), false)
      if (stage === 'import') throw new Error(stage)
      return [{ id: 'draft' }]
    }),
  }
}

test('HMY-06 system camera keeps its temporary JPEG until the confirmed draft has been imported', async () => {
  for (const stage of ['success', 'fallback']) {
    const test = cameraRuntime(stage)
    assert.deepEqual(await test.start(), [{ id: 'draft' }])
    assert.deepEqual(test.events, ['open', 'close', 'picker', 'import', 'unlink'])
  }
})

test('HMY-06 cancelling the camera removes the JPEG without importing any photo', async () => {
  const test = cameraRuntime('cancel')
  assert.deepEqual(await test.start(), [])
  assert.deepEqual(test.events, ['open', 'close', 'picker', 'unlink'])
})

test('HMY-06 file, picker and import errors release every staged photo exactly once', async () => {
  for (const stage of ['open', 'close', 'uri', 'picker', 'unavailable', 'import']) {
    const test = cameraRuntime(stage)
    await assert.rejects(test.start(), new RegExp(stage))
    assert.equal(test.events.filter(x => x === 'unlink').length, stage === 'open' ? 0 : 1)
    assert.equal(test.events.filter(x => x === 'import').length, stage === 'import' ? 1 : 0)
  }
})

// Exercise the real page intake and sandbox copy lifetime with a controllable system picker.
function cameraPage(stage = 'success', duringCopy = false) {
  const entered = gate()
  const resume = gate()
  const photo = cameraRuntime(stage, duringCopy ? undefined : async () => {
    entered.resolve()
    await resume.promise
  })
  const page = pageMethods({ ...photo.api, importSystemCameraPhoto: photo.pick }, [
    'acceptDraftFiles', 'draftItems', 'updateDraftItems', 'rememberCurrentDraft', 'restoreDraft', 'clearAllDrafts'
  ])
  const original = { item: { id: 'kept', local: true }, state: 'ready', error: '' }
  const session = { id: 'session' }
  const actions = []
  Object.assign(page, {
    cameraEpoch: 1, attachmentIntakeDraftId: null, history: { activeId: session.id },
    settings: { attachmentBinding: 'original' }, host: () => photo.context,
    authenticated: () => true, canModifyHistory: () => true, session: () => session,
    requestConfig: () => ({ protocol: 'gemini', baseUrl: 'https://example.invalid' }),
    draft: '保留这段草稿', draftFiles: [original], drafts: new Map(), newDraftFiles: new Set(),
    draftSaveTimer: -1, draftHistoryWrites: new Map(), draftUploadAttempts: new Map(),
    removedDraftFiles: new Map(), draftStorage: { async save() {} }, stopVoice() {},
    async removeDraftOriginals() {}, scheduleDraftSave() { actions.push('save') },
    async uploadDraftFile() { actions.push('upload') }, label: zh => zh,
    toast(text) { actions.push('toast ' + text) },
    attachments: {
      async importUris(ctx, uris, count) {
        assert.equal(ctx, photo.context)
        assert.deepEqual(uris, ['file://confirmed.jpg'])
        assert.equal(count, 1)
        actions.push('copy')
        if (duringCopy) {
          entered.resolve()
          await resume.promise
        }
        assert.equal(photo.events.includes('unlink'), false)
        return [{ id: 'fresh', isImage: true, local: true }]
      },
      async remove(ctx, file) { actions.push('remove ' + file.id) }
    },
  })
  const start = () => page.acceptDraftFiles(undefined, undefined, 'camera')
  return { page, actions, original, start, entered, resume, events: photo.events }
}

test('HMY-06 only a confirmed photo appends to the original draft and a second tap cannot open a second picker', async () => {
  for (const stage of ['success', 'cancel']) {
    const { page, actions, original, start, entered, resume, events } = cameraPage(stage)
    const first = start()
    await entered.promise
    await start()
    assert.deepEqual(page.draftFiles, [original])
    assert.deepEqual(actions, [])
    resume.resolve()
    await first
    assert.deepEqual(events, ['open', 'close', 'picker', 'unlink'])
    assert.equal(page.attachmentIntakeDraftId, null)
    assert.equal(page.draft, '保留这段草稿')
    assert.equal(page.draftFiles[0], original)
    assert.deepEqual(page.draftFiles.map(file => file.item.id), stage === 'cancel' ? ['kept'] : ['kept', 'fresh'])
    assert.deepEqual(actions, stage === 'cancel' ? [] : ['copy', 'save'])
  }
})

test('HMY-06 switching chats, replacing credentials or clearing a new draft invalidates an outstanding camera result', async () => {
  for (const change of ['chat', 'credentials', 'clear']) {
    for (const duringCopy of [false, true]) {
      const { page, actions, start, entered, resume, events } = cameraPage('success', duringCopy)
      if (change === 'clear') page.history.activeId = undefined
      const result = start()
      await entered.promise
      if (change === 'chat') page.history.activeId = 'other'
      if (change === 'credentials') page.settings.attachmentBinding = 'replacement'
      if (change === 'clear') await page.clearAllDrafts(page.host())
      resume.resolve()
      await result
      assert.deepEqual(events, ['open', 'close', 'picker', 'unlink'])
      assert.equal(page.attachmentIntakeDraftId, null)
      assert.deepEqual(page.draftFiles.map(file => file.item.id), change === 'clear' ? [] : ['kept'], change)
      assert.deepEqual(actions, duringCopy ? ['copy', 'remove fresh'] : [], change)
      assert.equal(page.newDraftFiles.size, 0)
    }
  }
})
