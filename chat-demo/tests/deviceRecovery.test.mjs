/**
 * 模块职责：端侧音频重采样、录音器麦克风异常释放、原生 TTS 播报状态门控（Utterance Gate）、分支会话克隆隔离与拖拽 ZIP 路由判定测试套件。
 * 调用链与依赖：依赖 `fixtures.mjs`，测试 `speech/resample.ts`、`speech/recorder.ts`、`speech/utterance.ts`、`chat/branches.ts` 与 `chat/fileDrop.ts`。
 * 核心约束：
 * 1. 任意非整除分块长度（如 173 帧）的常见硬件采样率（8k/16k/44.1k/48k）流式重采样必须精确产出无漂移的 16kHz PCM；
 * 2. WebAudio 录音器使用设备原生时钟初始化（无参 `AudioContext`），编码 16kHz 16-bit 单声道 WAV，且在节点创建抛错时必须关闭音轨与 `AudioContext` 释放麦克风指示灯；
 * 3. 原生 TTS 事件可能在 Promise 返回 `utteranceId` 绑定前提前到达，`createUtteranceGate` 必须缓存早到状态、忽略旧 ID 干扰并确保终态只触发一次；
 * 4. 克隆会话分支需清空拒答块、封口未结束的 `streaming` 思考计时器并深拷贝图片排除列表，绝不原地污染源会话；`.docx` 等 Office ZIP 容器拖入时走输入框附件而非历史恢复。
 */
import test from 'node:test'
import assert from 'node:assert/strict'
import { conversation } from './fixtures.mjs'

const { createResampler } = await import('../src/services/speech/resample.ts')
const { startRecording } = await import('../src/services/speech/recorder.ts')
const { createUtteranceGate } = await import('../src/services/speech/utterance.ts')
const { cloneSessionAsBranch } = await import('../src/services/chat/branches.ts')
const { isArchiveDrag } = await import('../src/services/chat/fileDrop.ts')

/** 验证 173 采样点碎块输入在 4 种标准硬件采样率下累计输出精确 16,000 点恒幅信号，且拒绝 0 Hz 非法采样率。 */
test('fractional audio blocks at common hardware rates yield exactly one second of 16 kHz PCM', () => {
  for (const rate of [8000, 16000, 44100, 48000]) {
    const resample = createResampler(rate, 16000)
    const input = new Float32Array(rate).fill(0.4)
    const chunks = []
    for (let offset = 0; offset < input.length; offset += 173) {
      chunks.push(resample(input.subarray(offset, offset + 173)))
    }
    assert.equal(
      chunks.reduce((sum, chunk) => sum + chunk.length, 0),
      16000
    )
    for (const chunk of chunks)
      assert.equal(
        chunk.every((value) => Math.abs(value - 0.4) < 0.00001),
        true
      )
  }
  assert.throws(() => createResampler(0, 16000))
})

/** 验证录音器生成标准 44 字节头 + 32,000 字节 16kHz PCM WAV，并在停止或初始化失败时成对释放 MediaStreamTrack 与 AudioContext。 */
test('recorder uses the device clock, encodes WAV at 16 kHz and releases the microphone on setup error', async (t) => {
  const prior = Object.getOwnPropertyDescriptor(navigator, 'mediaDevices')
  const priorAudio = globalThis.AudioContext
  t.after(() => {
    if (prior) Object.defineProperty(navigator, 'mediaDevices', prior)
    else delete navigator.mediaDevices
    if (priorAudio) globalThis.AudioContext = priorAudio
    else delete globalThis.AudioContext
  })
  let stopped = 0
  let closed = 0
  let limit = 0
  const node = () => ({ connect() {}, disconnect() {} })
  const processor = node()
  Object.defineProperty(navigator, 'mediaDevices', {
    configurable: true,
    value: {
      getUserMedia: async () => ({
        getTracks: () => [
          {
            stop() {
              stopped++
            },
          },
        ],
      }),
    },
  })
  globalThis.AudioContext = class {
    constructor(...args) {
      assert.equal(args.length, 0)
      this.sampleRate = 48000
      this.state = 'running'
    }
    createMediaStreamSource = node
    createAnalyser = node
    createScriptProcessor() {
      return processor
    }
    async close() {
      closed++
    }
  }
  const recording = await startRecording(() => limit++)
  const input = new Float32Array(48000).fill(0.5)
  for (let offset = 0; offset < input.length; offset += 4096) {
    processor.onaudioprocess({
      inputBuffer: { getChannelData: () => input.subarray(offset, offset + 4096) },
    })
  }
  const audio = await recording.stop()
  recording.cancel()
  assert.equal(limit, 0)
  assert.equal(audio.type, 'audio/wav')
  assert.equal(audio.size, 32044)
  const wav = new DataView(await audio.arrayBuffer())
  assert.equal(wav.getUint32(24, true), 16000)
  assert.equal(wav.getUint32(40, true), 32000)
  assert.equal(wav.getInt16(44, true), 16383)
  assert.equal(closed, 1)
  assert.equal(stopped, 1)
  globalThis.AudioContext = class {
    sampleRate = 44100
    createMediaStreamSource() {
      throw new Error('device unavailable')
    }
    async close() {
      closed++
    }
  }
  await assert.rejects(
    startRecording(() => {}),
    /device unavailable/
  )
  assert.equal(stopped, 2)
  assert.equal(closed, 2)
})

/** 验证原生朗读门控器过滤旧朗读任务迟到事件，并正确重放早于 `bind(id)` 到达的 `playing` / `done` 事件且终态幂等。 */
test('only the bound native utterance can finish playback, even when events precede binding', () => {
  const observed = []
  const gate = createUtteranceGate((state) => observed.push(state))
  gate.receive({ id: 'old', state: 'done' })
  gate.receive({ id: 'old', state: 'error' })
  gate.receive({ id: 'current', state: 'playing' })
  assert.deepEqual(observed, [])
  gate.bind('current')
  gate.receive({ id: 'old', state: 'error' })
  assert.deepEqual(observed, ['playing'])
  gate.receive({ id: 'current', state: 'done' })
  gate.receive({ id: 'current', state: 'error' })
  assert.deepEqual(observed, ['playing', 'done'])
  const fast = createUtteranceGate((state) => observed.push(state))
  fast.receive({ id: 'quick', state: 'done' })
  fast.bind('quick')
  assert.deepEqual(observed, ['playing', 'done', 'done'])
})

/** 验证分支克隆剥离拒答内容、将未完流式消息收口为 `stopped` 并补齐 `endedAt`，同时深拷贝状态不修改源对象。 */
test('branches close thinking timers and preserve image exclusions without mutating the source', () => {
  const source = conversation('draft', 2)
  source.messages[1].stopReason = 'refusal'
  source.messages[3].status = 'streaming'
  source.messages[3].blocks.push({ type: 'thinking', thinking: 'pending', startedAt: 100 })
  source.excludedHistoryImages = [{ scope: 'provider-a', serverId: 'upload-1' }]
  source.autoCompact = true
  source.autoCompactNeedsConsent = true
  const next = cloneSessionAsBranch(source, new Set(), {
    untitledFallback: 'draft',
    branchSuffix: 'branch',
    now: 900,
  })
  assert.deepEqual(next.messages[1].blocks, [])
  assert.equal(next.messages[3].status, 'stopped')
  assert.equal(next.messages[3].blocks[1].endedAt, 900)
  assert.equal(next.autoCompactNeedsConsent, true)
  assert.deepEqual(next.excludedHistoryImages, source.excludedHistoryImages)
  assert.notEqual(next.excludedHistoryImages[0], source.excludedHistoryImages[0])
  assert.equal(source.messages[3].blocks[1].endedAt, undefined)
  assert.equal(source.messages[1].blocks.length, 1)
})

/** 验证拖拽文件类型识别仅在真 `.zip` 归档时路由至历史导入，含 `.docx` 等压缩格式办公文档仍归入普通附件。 */
test('ZIP drops go to history only while ordinary attachments still use the composer', () => {
  assert.equal(
    isArchiveDrag({ items: [{ kind: 'file', type: 'application/x-zip-compressed' }] }),
    true
  )
  assert.equal(isArchiveDrag({ files: [{ name: 'notes.txt' }, { name: 'archive.ZIP' }] }), true)
  assert.equal(
    isArchiveDrag({
      files: [{ name: 'file.docx' }],
      items: [{ kind: 'file', type: 'application/zip' }],
    }),
    false
  )
  assert.equal(isArchiveDrag({ items: [{ kind: 'string', type: 'application/zip' }] }), false)
  assert.equal(isArchiveDrag(null), false)
})
