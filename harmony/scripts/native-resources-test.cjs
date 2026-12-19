'use strict'

/**
 * 模块职责：HarmonyOS 原生硬件与系统资源生命周期回归测试套件（HMY-05/06/07/08），覆盖跨设备流转（Continuity）状态净化、远端下载中断句柄单次关闭、动图 AVIF 像素帧释放以及内联相机全链路故障清理。
 * 调用链与依赖：通过 `node:test` 执行，依赖 `./native-test-runtime.cjs` 提取并验证 `NativeContinuity`、`NativeShareImport`/`NativeRemoteDownload`、`NativeAvifImage`、`NativeCameraCapture` 与 `NativeInlineCamera` 的组件方法。
 * 核心约束：
 * 1. 跨设备接续发送与接收必须将 `pending`/`streaming` 助手消息收敛为 `stopped` 并剥离瞬态 `serverId`/`serverBinding`，且不得污染发送端内存中的在途会话对象。
 * 2. 相机启动在任一步骤失败或底层驱动 `release()`/`close()` 抛错时，必须确保所有已获取硬件句柄全部尝试释放且重入安全；下载中断后迟到的 `dataReceive` 分片严禁写入已关闭文件。
 */
const assert = require('node:assert/strict')
const { test } = require('node:test')
const { join } = require('node:path')
const { readFileSync } = require('node:fs')
const { componentMethods, sandbox, context, conversation, gate, native } = require('./native-test-runtime.cjs')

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

/** 构造注入了模拟 `@kit.CameraKit` 与 `@kit.ImageKit` 常量的内联相机测试运行时。 */
function cameraRuntime() {
  const camera = { SceneMode: { NORMAL_PHOTO: 1 }, CameraPosition: { CAMERA_POSITION_FRONT: 'front' } }
  const image = { ComponentType: { JPEG: 1 } }
  const { load, fileIo } = sandbox({ '@kit.CameraKit': { camera }, '@kit.ImageKit': { image } })
  const api = load('./NativeCameraCapture')
  return { camera, image, api, fileIo }
}

test('HMY-06 every camera startup failure releases all acquired hardware even when a previous release throws', async () => {
  const { camera, api } = cameraRuntime()
  const methods = ['startCameraSession', 'openCameraSession', 'closeActiveCamera', 'releaseCameraSession']
  const card = componentMethods({ ...api, camera }, 'NativeInlineCamera', 'NativeInlineCameraCard', methods)
  for (const failure of ['open', 'preview', 'photo', 'listen', 'session', 'begin', 'input', 'output', 'commit', 'start', 'ok']) {
    const acquired = [], released = []
    const step = name => { if (failure === name) throw new Error('fault ' + name) }
    const manager = {
      getSupportedOutputCapability: () => ({}),
      createCameraInput() {
        acquired.push('input')
        return { async open() { step('open') }, async close() { released.push('input'); throw new Error('driver') } }
      },
      createPreviewOutput() {
        step('preview')
        acquired.push('preview')
        return { release() { released.push('preview'); throw new Error('driver') } }
      },
      createPhotoOutput() {
        step('photo')
        acquired.push('photo')
        return { on() { step('listen') }, off() { throw new Error('driver') }, async release() { released.push('photo') } }
      },
      createSession() {
        step('session')
        acquired.push('session')
        return { beginConfig: () => step('begin'), addInput: () => step('input'), addOutput: () => step('output'),
          commitConfig: async () => step('commit'), start: async () => step('start'), stop() { throw new Error('driver') },
          async release() { released.push('session') } }
      },
    }
    camera.getCameraManager = () => manager
    Object.assign(card, {
      permissionState: 'authorized', capturedPhoto: null, mounted: true, pageVisible: true, surfaceId: 'fixture',
      lifecycleToken: 0, cameraTransition: Promise.resolve(), hostContext: context,
      selectCameraDevice: () => ({}), selectPreviewProfile: () => ({ size: { width: 640, height: 480 } }),
      selectPhotoProfile: () => ({}), configureFocusAndFlash() {},
    })
    await card.startCameraSession()
    assert.ok(acquired.length)
    if (failure !== 'ok') assert.equal(card.permissionState, 'unavailable')
    else assert.equal(released.length, 0)
    await Promise.all([card.releaseCameraSession(), card.releaseCameraSession()])
    assert.deepEqual(released.sort(), acquired.sort(), failure)
  }
})

test('HMY-06 disk faults unblock the shutter, cancellation during save removes the staged original', async () => {
  const { api, fileIo } = cameraRuntime()
  const ctx = { cacheDir: '/synthetic' }
  fileIo.dirs.add(ctx.cacheDir)
  fileIo.write = async () => 0
  await assert.rejects(api.saveAndDownscaleCapturedJpeg(ctx, new ArrayBuffer(12)), /Incomplete/)
  assert.equal(fileIo.data.size, 0)
  for (const phase of ['cancel', 'failure', 'success', 'decode']) {
    const entered = gate(), release = gate()
    const photo = { main: {
      async getComponent() {
        if (phase === 'decode') throw new Error('decoder')
        return { byteBuffer: new ArrayBuffer(2) }
      },
      async release() { ++this.released }, released: 0,
    }, async release() { ++this.released }, released: 0 }
    const removed = []
    const card = componentMethods({ ...api, nativeSpringCurve() {},
      async saveAndDownscaleCapturedJpeg() {
        entered.resolve()
        await release.promise
        if (phase === 'failure') throw new Error('storage full')
        return { id: 'saved', filePath: 'camera.jpg' }
      },
      cleanupCapturedCameraPhoto: async saved => removed.push(saved.id),
    }, 'NativeInlineCamera', 'NativeInlineCameraCard', ['receiveCapture', 'releaseCameraSession', 'closeActiveCamera'])
    const notices = []
    Object.assign(card, {
      cameraTransition: Promise.resolve(), lifecycleToken: 4, isCapturing: true, pageVisible: true, mounted: true,
      capturedPhoto: null, hostContext: () => ctx, text: zh => zh,
      getUIContext: () => ({ animateTo(opt, run) { run() }, getPromptAction: () => ({ showToast(msg) { notices.push(msg) } }) }),
    })
    const pending = card.receiveCapture(4, null, photo)
    if (phase !== 'decode') await entered.promise
    if (phase === 'cancel') {
      card.mounted = false
      await card.releaseCameraSession()
    }
    release.resolve()
    await pending
    assert.equal(photo.released, 1)
    assert.equal(photo.main.released, 1)
    assert.equal(card.isCapturing, false)
    assert.equal(card.capturedPhoto?.id, phase === 'success' ? 'saved' : undefined)
    assert.deepEqual(removed, phase === 'cancel' ? ['saved'] : [])
    assert.equal(notices.length, ['failure', 'decode'].includes(phase) ? 1 : 0)
  }
})
