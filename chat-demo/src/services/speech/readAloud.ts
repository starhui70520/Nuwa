/**
 * @fileoverview 跨端回复语音朗读（TTS）状态仓库与流式 PCM / 原生语音合成播放控制器。
 *
 * 模块职责：
 * - 维护全局互斥的单消息朗读状态 `useReadAloud`（`idle` / `loading` / `playing`）；
 * - Web 与云端模式下流式拉取服务端 16-bit 小端裸 PCM 音频，通过 `AudioContext` 零间隙排程连续播放（首帧缓冲 100ms 即时出声），并在 Android 端按语速权重估算同步通知栏逐句歌词；
 * - Android / iOS 原生模式（通过 `createUtteranceGate` 对齐乱序状态广播）与 HarmonyOS 宿主模式下自动剥离 Markdown 标记并驱动系统级 TTS 朗读。
 *
 * 调用链与依赖：
 * - 上游：消息气泡朗读按钮、会话切换/发送/停止生成时的 `stopReadAloud` 调用；
 * - 下游：`./utterance.js`、`../api/speech.js`（`synthesize`）、`../nativeBridge.js`、`../settings.js`、`../api/errors.js`。
 *
 * 核心约束：
 * - 同一时刻全局只允许一条回复处于朗读态，新点击或会话变更必须先调用 `stopReadAloud()` 释放 `AudioContext`、中止网络流并清理 Android 媒体通知；
 * - `toggleReadAloud` 必须在用户点击手势的同步调用栈内触发，以满足浏览器 Autoplay Policy 对 `AudioContext` 创建的要求。
 */
import { createUtteranceGate } from './utterance.js'
import { create } from 'zustand'
import type { TranslationMessage } from '../../i18n/index.js'
import { ApiError } from '../api/client.js'
import { classifyApiError } from '../api/errors.js'
import { canUseCloudAsr, synthesize, TTS_SAMPLE_RATE } from '../api/speech.js'
import {
  createHarmonySpeechId,
  DeepSeekMigration,
  getHarmonySpeechBridge,
  isNativeAndroid,
  isNativeIos,
  type HarmonySpeechBridge,
  type HarmonyTtsEvent,
} from '../nativeBridge.js'
import { isDeepSeekOfficialHost } from '../api/openaiFiles.js'
import { getActiveSecret, useSettings } from '../settings.js'

/**
 * 朗读：同一时间只读一条回复。
 * 请求 TTS 的裸 PCM 流，边收边用 AudioContext 按顺序排程播放，首帧到达即出声。
 * 状态：loading（已请求、未出声）→ playing → 结束回到 idle。
 */
export type ReadAloudStatus = 'idle' | 'loading' | 'playing'

type ReadAloudState = {
  /** 正在朗读的回复 id */
  messageId: string | null
  status: ReadAloudStatus
}

/** 全局语音朗读状态 Zustand Store 实例。 */
export const useReadAloud = create<ReadAloudState>(() => ({ messageId: null, status: 'idle' }))

/** 首帧前多缓冲一点，减少网络抖动造成的断续 */
const START_DELAY = 0.1

let current: {
  controller: AbortController
  context: AudioContext
  lyricTimer?: number
  lyricStarted?: boolean
} | null = null
let nativeCurrent: { cleanup: () => void; stop: () => void } | null = null

const HARMONY_TTS_EVENT = 'nuwa:harmony-tts'

const NATIVE_TTS_START_TIMEOUT_MS = 20_000

const canUseCloudTts = (): boolean => {
  const state = useSettings.getState()
  return (
    state.authMode === 'api-key' &&
    canUseCloudAsr() &&
    (!state.apiBaseUrl.trim() || isDeepSeekOfficialHost(state.apiBaseUrl))
  )
}

/** 原生壳（Android/iOS）走设备朗读：speechEngine=native 强制原生；云端不可用（无 API Key）回落原生 */
const useNativeTts = (): boolean => {
  if (!isNativeAndroid() && !isNativeIos()) {
    return false
  }
  return useSettings.getState().speechEngine === 'native' || !canUseCloudTts()
}

const stripMarkdownForTts = (raw: string): string =>
  raw
    .replace(/```[\s\S]*?```/g, ' ')
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/`([^`]*)`/g, '$1')
    .replace(/^\s{0,3}#{1,6}\s+/gm, '')
    .replace(/^\s{0,3}>\s?/gm, '')
    .replace(/^\s*[-*+]\s+/gm, '')
    .replace(/^\s*\d+\.\s+/gm, '')
    .replace(/[*_~]+/g, '')
    .replace(/\s+/g, ' ')
    .trim()

const appendClausePieces = (out: string[], sentence: string) => {
  if (!sentence) {
    return
  }
  const clauseLimit = 52
  if (sentence.length <= clauseLimit) {
    out.push(sentence)
    return
  }
  let start = 0
  for (let i = 0; i < sentence.length; i++) {
    const ch = sentence[i]
    const next = i + 1 < sentence.length ? sentence[i + 1] : ''
    const clauseBreak =
      ch === '，' ||
      ch === '、' ||
      ch === '：' ||
      ((ch === ',' || ch === ':') && (!next || /\s/.test(next)))
    if (clauseBreak && i + 1 - start >= 16) {
      addBoundedSentenceChunks(out, sentence.slice(start, i + 1).trim(), clauseLimit)
      start = i + 1
    }
  }
  if (start < sentence.length) {
    addBoundedSentenceChunks(out, sentence.slice(start).trim(), clauseLimit)
  }
}

const addBoundedSentenceChunks = (out: string[], text: string, maxLen: number) => {
  if (!text) {
    return
  }
  if (text.length <= maxLen) {
    out.push(text)
    return
  }
  let start = 0
  while (start < text.length) {
    let end = Math.min(text.length, start + maxLen)
    if (end < text.length) {
      const minBreak = start + Math.floor(maxLen / 2)
      let breakAt = -1
      for (let i = end - 1; i >= minBreak; i--) {
        if (/\s/.test(text[i])) {
          breakAt = i + 1
          break
        }
      }
      if (breakAt > start) {
        end = breakAt
      }
    }
    const part = text.slice(start, end).trim()
    if (part) {
      out.push(part)
    }
    start = end
  }
}

const joinSentenceFragment = (prev: string, next: string): string => {
  const cjkOrPunct = prev.charCodeAt(prev.length - 1) > 127 || next.charCodeAt(0) > 127
  return cjkOrPunct ? `${prev}${next}` : `${prev} ${next}`
}

const splitLyricSentences = (cleaned: string): string[] => {
  if (!cleaned) {
    return []
  }
  const raw: string[] = []
  let start = 0
  for (let i = 0; i < cleaned.length; i++) {
    const ch = cleaned[i]
    const next = i + 1 < cleaned.length ? cleaned[i + 1] : ''
    const strongBreak = ch === '。' || ch === '！' || ch === '？' || ch === '；' || ch === '\n'
    const asciiBreak =
      (ch === '.' || ch === '!' || ch === '?' || ch === ';') && (!next || /\s/.test(next))
    if (strongBreak || asciiBreak) {
      appendClausePieces(raw, cleaned.slice(start, i + 1).trim())
      start = i + 1
    }
  }
  if (start < cleaned.length) {
    appendClausePieces(raw, cleaned.slice(start).trim())
  }

  const merged: string[] = []
  for (const piece of raw) {
    if (!piece) {
      continue
    }
    if (merged.length > 0) {
      const prev = merged[merged.length - 1]
      if ((prev.length < 8 || piece.length < 8) && prev.length + piece.length + 1 <= 56) {
        merged[merged.length - 1] = joinSentenceFragment(prev, piece)
        continue
      }
    }
    merged.push(piece)
  }
  return merged.length > 0 ? merged : [cleaned]
}

const estimateSpeechUnits = (sentence: string): number => {
  let units = 0
  for (let i = 0; i < sentence.length; i++) {
    const ch = sentence[i]
    if (sentence.charCodeAt(i) > 127) {
      units += /[\u3000-\u303f\uff00-\uffef]/.test(ch) ? 0.4 : 1
    } else if (!/\s/.test(ch)) {
      units += /[.,!?;:]/.test(ch) ? 0.35 : 0.45
    }
  }
  return Math.max(1, units)
}

const finish = (controller: AbortController) => {
  if (current?.controller !== controller) {
    return
  }
  if (current.lyricTimer !== undefined) {
    window.clearInterval(current.lyricTimer)
  }
  const hadLyrics = Boolean(current.lyricStarted)
  void current.context.close().catch(() => {})
  current = null
  useReadAloud.setState({ messageId: null, status: 'idle' })
  if (hadLyrics && isNativeAndroid()) {
    void DeepSeekMigration.clearReadAloudNotification().catch(() => {})
  }
}

/** 停止当前朗读（发送、停止生成、切换会话等场景调用） */
export const stopReadAloud = () => {
  if (nativeCurrent) {
    const reading = nativeCurrent
    nativeCurrent = null
    reading.cleanup()
    useReadAloud.setState({ messageId: null, status: 'idle' })
    reading.stop()
  }
  if (current) {
    const { controller } = current
    controller.abort()
    finish(controller)
  }
}

if (typeof window !== 'undefined' && isNativeAndroid()) {
  window.addEventListener('dsapp:media-stop', () => {
    stopReadAloud()
  })
}

/** 16-bit 小端 PCM 转成 Float32；奇数字节留到下一段 */
const toFloat32 = (bytes: Uint8Array) => {
  const samples = new Float32Array(bytes.length >> 1)
  const view = new DataView(bytes.buffer, bytes.byteOffset, samples.length * 2)
  for (let i = 0; i < samples.length; i++) {
    samples[i] = view.getInt16(i * 2, true) / 0x8000
  }
  return samples
}

/** 将朗读链路捕获的异常映射为前端 Toast 可直接展示的多语言消息对象或文本。 */
export const describeReadAloudError = (error: unknown): TranslationMessage | string => {
  if (error instanceof ApiError && error.kind === 'protocol') {
    return error.message
  }
  // 400 表示这段正文服务端无法合成，与其余失败区分开
  if (error instanceof ApiError && error.status === 400) {
    return { key: 'ttsUnavailable' }
  }
  switch (classifyApiError(error)) {
    case 'unauthorized':
      return { key: 'apiKeyInvalidRetry' }
    case 'insufficientBalance':
      return { key: 'insufficientBalance' }
    case 'rateLimited':
      return { key: 'rateLimited' }
    default:
      return { key: 'ttsFailed' }
  }
}

const startHarmonyReadAloud = (
  bridge: HarmonySpeechBridge,
  messageId: string,
  text: string,
  onError: (error: unknown) => void
) => {
  if (!bridge.speakText || !bridge.stopSpeaking) {
    onError(new Error('TTS_UNAVAILABLE'))
    return
  }

  const id = createHarmonySpeechId()
  let startTimer: number | undefined
  const cleanup = () => {
    window.clearTimeout(startTimer)
    window.removeEventListener(HARMONY_TTS_EVENT, onState)
  }
  const finish = () => {
    if (nativeCurrent?.cleanup !== cleanup) {
      return false
    }
    cleanup()
    nativeCurrent = null
    useReadAloud.setState({ messageId: null, status: 'idle' })
    return true
  }
  const stop = () => {
    try {
      bridge.stopSpeaking?.(id)
    } catch {
      // 页面关闭后桥接可能已销毁。
    }
  }
  const fail = () => {
    if (finish()) {
      stop()
      onError(new Error('TTS_FAILED'))
    }
  }
  const onState = (event: Event) => {
    const detail = (event as CustomEvent<HarmonyTtsEvent>).detail
    if (detail?.id !== id || nativeCurrent?.cleanup !== cleanup) {
      return
    }
    if (detail.state === 'playing') {
      window.clearTimeout(startTimer)
      useReadAloud.setState({ status: 'playing' })
    } else if (detail.state === 'done') {
      finish()
    } else if (detail.state === 'error') {
      fail()
    }
  }

  window.addEventListener(HARMONY_TTS_EVENT, onState)
  nativeCurrent = { cleanup, stop }
  useReadAloud.setState({ messageId, status: 'loading' })
  startTimer = window.setTimeout(fail, 20_000)
  try {
    bridge.speakText(id, text, useSettings.getState().locale)
  } catch {
    fail()
  }
}

/**
 * 开始朗读一条回复的正文；同一条正在朗读时调用等于停止。
 * 必须在点击事件中同步调用：AudioContext 需要用户手势才能出声。
 */
export const toggleReadAloud = (
  messageId: string,
  text: string,
  onError: (error: unknown) => void
) => {
  const reading = useReadAloud.getState().messageId
  stopReadAloud()
  if (reading === messageId) {
    return
  }

  const harmonyBridge = getHarmonySpeechBridge()
  if (harmonyBridge || useNativeTts()) {
    const cleaned = stripMarkdownForTts(text)
    if (!cleaned) {
      onError(new ApiError('http', 'empty', 400))
      return
    }
    if (harmonyBridge) {
      startHarmonyReadAloud(harmonyBridge, messageId, cleaned, onError)
      return
    }
    let cancelled = false
    let startTimer: ReturnType<typeof setTimeout> | undefined
    const clearStartTimer = () => {
      if (startTimer !== undefined) {
        clearTimeout(startTimer)
        startTimer = undefined
      }
    }
    const cleanup = () => {
      cancelled = true
      clearStartTimer()
      window.removeEventListener('dsapp:tts-state', onState)
    }
    const failNativeStartup = (error: unknown) => {
      if (cancelled || nativeCurrent?.cleanup !== cleanup) {
        return
      }
      cleanup()
      nativeCurrent = null
      useReadAloud.setState({ messageId: null, status: 'idle' })
      void DeepSeekMigration.stopSpeaking().catch(() => {})
      onError(error)
    }
    const gate = createUtteranceGate((state) => {
      if (cancelled) {
        return
      }
      if (state === 'playing') {
        clearStartTimer()
        useReadAloud.setState({ status: 'playing' })
      } else if (state === 'done') {
        cleanup()
        if (nativeCurrent?.cleanup === cleanup) {
          nativeCurrent = null
        }
        useReadAloud.setState({ messageId: null, status: 'idle' })
      } else if (state === 'error') {
        cleanup()
        if (nativeCurrent?.cleanup === cleanup) {
          nativeCurrent = null
        }
        useReadAloud.setState({ messageId: null, status: 'idle' })
        onError(new Error('TTS_FAILED'))
      }
    })
    const onState = (event: Event) => {
      if (!cancelled) {
        gate.receive((event as CustomEvent<{ id?: string; state?: string }>).detail)
      }
    }

    window.addEventListener('dsapp:tts-state', onState)
    nativeCurrent = {
      cleanup,
      stop: () => void DeepSeekMigration.stopSpeaking().catch(() => {}),
    }
    useReadAloud.setState({ messageId, status: 'loading' })
    startTimer = setTimeout(() => {
      failNativeStartup(new Error('TTS_TIMEOUT'))
    }, NATIVE_TTS_START_TIMEOUT_MS)

    const { locale, ttsVoice } = useSettings.getState()
    void DeepSeekMigration.speakText({ text: cleaned, locale, voice: ttsVoice })
      .then(({ utteranceId }) => {
        if (!cancelled) {
          gate.bind(utteranceId)
        }
      })
      .catch((error) => {
        failNativeStartup(error)
      })
    return
  }

  if (!canUseCloudAsr()) {
    onError(new ApiError('http', 'No active speech provider', 400))
    return
  }
  const cleanedText = stripMarkdownForTts(text)
  if (!cleanedText) {
    onError(new ApiError('http', 'empty', 400))
    return
  }
  const controller = new AbortController()
  const context = new AudioContext({ sampleRate: TTS_SAMPLE_RATE })
  if (typeof context.resume === 'function' && context.state !== 'running') {
    void Promise.resolve(context.resume()).catch(() => {})
  }
  current = { controller, context }
  useReadAloud.setState({ messageId, status: 'loading' })
  // 音色在开始朗读时读取，设置中切换后下一次朗读生效
  const { ttsVoice } = useSettings.getState()
  const secret = getActiveSecret()
  const useAndroidLyrics = isNativeAndroid()
  const lyricSentences = useAndroidLyrics ? splitLyricSentences(cleanedText) : []
  const sentenceThresholds: number[] = []
  let totalSpeechUnits = 0
  if (lyricSentences.length > 0) {
    const unitCounts = lyricSentences.map(estimateSpeechUnits)
    totalSpeechUnits = unitCounts.reduce((acc, u) => acc + u, 0)
    let acc = 0
    for (const u of unitCounts) {
      sentenceThresholds.push(totalSpeechUnits > 0 ? acc / totalSpeechUnits : 0)
      acc += u
    }
  }

  void (async () => {
    let nextTime = 0
    let firstStartTime = 0
    let streamEnded = false
    let lastSentLyricIdx = -1
    let scheduled = false
    let pending = 0
    const finishIfDrained = () => {
      if (streamEnded && pending === 0) {
        finish(controller)
      }
    }
    let rest = new Uint8Array(0)
    try {
      const stream = await synthesize(secret, cleanedText, ttsVoice, controller.signal)
      if (controller.signal.aborted) {
        await stream.cancel().catch(() => {})
        return
      }
      const reader = stream.getReader()
      controller.signal.addEventListener('abort', () => void reader.cancel().catch(() => {}))
      for (;;) {
        const { done, value } = await reader.read()
        if (controller.signal.aborted) {
          return
        }
        if (done) {
          break
        }
        const bytes = new Uint8Array(rest.length + value.length)
        bytes.set(rest)
        bytes.set(value, rest.length)
        const samples = toFloat32(bytes)
        rest = bytes.slice(samples.length * 2)
        if (samples.length === 0) {
          continue
        }
        const buffer = context.createBuffer(1, samples.length, TTS_SAMPLE_RATE)
        buffer.copyToChannel(samples, 0)
        const source = context.createBufferSource()
        source.buffer = buffer
        source.connect(context.destination)
        // 网络慢于播放时从当前时间续上，不补播过去的时间
        nextTime = Math.max(nextTime, context.currentTime + (scheduled ? 0 : START_DELAY))
        if (!scheduled) {
          firstStartTime = nextTime
        }
        // EOF 可能晚于最后一帧播放结束。先订阅每一帧，再排程播放。
        scheduled = true
        pending++
        source.onended = () => {
          source.onended = null
          pending--
          finishIfDrained()
        }
        source.start(nextTime)
        nextTime += buffer.duration
        if (useReadAloud.getState().status === 'loading') {
          useReadAloud.setState({ status: 'playing' })
          if (useAndroidLyrics && lyricSentences.length > 0 && current?.controller === controller) {
            lastSentLyricIdx = 0
            current.lyricStarted = true
            void DeepSeekMigration.updateReadAloudNotification({ line: lyricSentences[0] }).catch(
              () => {}
            )
            if (lyricSentences.length > 1) {
              const estFromText = Math.max(1.2, totalSpeechUnits * 0.24)
              current.lyricTimer = window.setInterval(() => {
                if (current?.controller !== controller) {
                  return
                }
                const elapsed = Math.max(0, context.currentTime - firstStartTime)
                const bufferedDuration = Math.max(0, nextTime - firstStartTime)
                const estTotal = streamEnded
                  ? Math.max(0.5, bufferedDuration)
                  : Math.max(estFromText, bufferedDuration + 0.8)
                const ratio = Math.min(0.999, Math.max(0, elapsed / estTotal))
                let nextIdx = lastSentLyricIdx
                for (
                  let i = Math.max(0, lastSentLyricIdx + 1);
                  i < sentenceThresholds.length;
                  i++
                ) {
                  if (sentenceThresholds[i] <= ratio) {
                    nextIdx = i
                  } else {
                    break
                  }
                }
                if (nextIdx > lastSentLyricIdx) {
                  lastSentLyricIdx = nextIdx
                  void DeepSeekMigration.updateReadAloudNotification({
                    line: lyricSentences[nextIdx],
                  }).catch(() => {})
                }
              }, 450)
            }
          }
        }
      }
      streamEnded = true
      finishIfDrained()
    } catch (error) {
      if (!controller.signal.aborted) {
        finish(controller)
        onError(error)
      }
    }
  })()
}
