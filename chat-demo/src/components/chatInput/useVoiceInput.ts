/**
 * @file useVoiceInput.ts
 * @description 多端统一语音输入状态机钩子（模块职责：统一编排 HarmonyOS 原生语音桥接、Android/iOS Capacitor 原生语音识别与 Web `MediaRecorder` + 云端 ASR 转写三条录音识别链路）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`ChatInput.tsx`（绑定语音按钮开关、频谱数据源及光标处转写文本插入回调）。
 * - 下游依赖：`nativeBridge.ts`（HarmonyOS / Capacitor 语音桥接）、`recorder.ts`（Web 麦克风采集）、`api/speech.ts`（云端 ASR 转写）、`settings.ts` 与 `showToast`。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 状态流转：`idle` -> `recording` -> `transcribing` -> `idle`；通过单调递增的 `operationRef` 令牌隔离并发或已取消的异步回调，杜绝过期识别结果串入当前草稿。
 * - 安全边界：非安全上下文（非 HTTPS / localhost）且无 Harmony 桥接时静态禁用；录音或转写途中一旦检测到鉴权模式、API Key 或服务端点变更，立即自动中止当前会话，防止音频跨账号投递。
 * - 时长兜底：Web 与原生录音满 `MAX_SECONDS`（120 秒）自动截断并提交转写，Harmony 短语音设置 65 秒完成超时与 8 秒停止收尾超时保护。
 */
import { useCallback, useEffect, useRef, useState } from 'react'
import type { TranslationMessage } from '../../i18n/index.js'
import { canUseCloudAsr, transcribe } from '../../services/api/speech.js'
import {
  createHarmonySpeechId,
  DeepSeekMigration,
  getHarmonySpeechBridge,
  isNativeAndroid,
  isNativeIos,
  type HarmonyAsrError,
  type HarmonyAsrEvent,
} from '../../services/nativeBridge.js'
import { MAX_SECONDS, startRecording, type Recording } from '../../services/speech/recorder.js'
import { stopReadAloud } from '../../services/speech/readAloud.js'
import { getActiveSecret, useSettings } from '../../services/settings.js'
import { showToast } from '../base/toastState.js'

/** 语音输入三态枚举：空闲 `idle`、采集中 `recording`、云端/本地收尾转写中 `transcribing` */
export type VoiceInputStatus = 'idle' | 'recording' | 'transcribing'

/**
 * 录音依赖 getUserMedia 或原生语音识别，只在安全上下文可用（HTTPS、localhost、file://）。
 * 普通 HTTP 页面上直接禁用入口，避免点击后必然失败。
 */
const AVAILABLE = typeof window === 'undefined' || window.isSecureContext
const HARMONY_ASR_EVENT = 'nuwa:harmony-asr'
// 系统短语音最多录制 60 秒。预留时间接收结束事件，并在事件丢失时收尾。
const HARMONY_ASR_COMPLETION_TIMEOUT = 65_000

/** 原生壳（Android/iOS）走设备语音识别：speechEngine=native 强制原生；无 API Key 时云端不可用回落原生 */
const useNativeAsr = (): boolean => {
  if (!isNativeAndroid() && !isNativeIos()) {
    return false
  }
  const engine = useSettings.getState().speechEngine
  return engine === 'native' || !canUseCloudAsr()
}

/** 将浏览器 `DOMException` 或原生桥接错误对象映射为对应的多语言 Toast 错误键 */
const describeRecordingError = (error: unknown): TranslationMessage => {
  if (error instanceof DOMException) {
    if (error.name === 'NotAllowedError' || error.name === 'SecurityError') {
      return {
        key:
          isNativeAndroid() || isNativeIos()
            ? 'voiceInputPermissionDeniedAndroid'
            : 'voiceInputPermissionDenied',
      }
    }
    if (error.name === 'NotFoundError') {
      return { key: 'voiceInputNoDevice' }
    }
  }
  if (error instanceof Error && error.message.includes('PERMISSION_DENIED')) {
    return {
      key:
        isNativeAndroid() || isNativeIos()
          ? 'voiceInputPermissionDeniedAndroid'
          : 'voiceInputPermissionDenied',
    }
  }
  if (error instanceof Error && error.message.includes('UNAVAILABLE')) {
    return { key: 'voiceInputSystemUnavailable' }
  }
  return { key: 'voiceInputFailed' }
}

/** 将 HarmonyOS 原生语音识别错误码映射为多语言 Toast 错误键 */
const describeHarmonyAsrError = (code?: HarmonyAsrError): TranslationMessage => {
  if (code === 'permission-denied') {
    return { key: 'voiceInputPermissionDeniedAndroid' }
  }
  if (code === 'unavailable') {
    return { key: 'voiceInputSystemUnavailable' }
  }
  return { key: 'voiceInputFailed' }
}

/**
 * 语音输入（oneshot）：点击开始录音，再次点击结束并转写，结果交给 onText 填入输入框。
 * 转写中再次点击取消。录满 120 秒自动结束。
 */
export const useVoiceInput = (onText: (text: string) => void) => {
  const [status, setStatusState] = useState<VoiceInputStatus>('idle')
  const statusRef = useRef<VoiceInputStatus>('idle')
  const setStatus = useCallback((next: VoiceInputStatus) => {
    statusRef.current = next
    setStatusState(next)
  }, [])
  /** 本次录音已录秒数，只在录音中递增 */
  const [seconds, setSeconds] = useState(0)
  const recordingRef = useRef<Recording | null>(null)
  const harmonyRecognitionRef = useRef<{ stop: () => void; cancel: () => void } | null>(null)
  const nativeActiveRef = useRef(false)
  const cleanupNativeRef = useRef<(() => void) | null>(null)
  const levelRef = useRef(0)
  const controllerRef = useRef<AbortController | null>(null)
  const operationRef = useRef(0)
  const onTextRef = useRef(onText)
  onTextRef.current = onText

  const cancelOperation = useCallback(() => {
    operationRef.current++
    harmonyRecognitionRef.current?.cancel()
    cleanupNativeRef.current?.()
    cleanupNativeRef.current = null
    levelRef.current = 0
    if (nativeActiveRef.current) {
      nativeActiveRef.current = false
      void DeepSeekMigration.cancelSpeechRecognition().catch(() => {})
    }
    recordingRef.current?.cancel()
    recordingRef.current = null
    controllerRef.current?.abort()
    controllerRef.current = null
  }, [])

  const cancel = useCallback(() => {
    cancelOperation()
    setStatus('idle')
  }, [cancelOperation, setStatus])

  const finish = useCallback(async () => {
    if (harmonyRecognitionRef.current) {
      harmonyRecognitionRef.current.stop()
      return
    }
    if (nativeActiveRef.current) {
      const operation = operationRef.current
      cleanupNativeRef.current?.()
      cleanupNativeRef.current = null
      nativeActiveRef.current = false
      levelRef.current = 0
      setStatus('transcribing')
      try {
        const result = await DeepSeekMigration.stopSpeechRecognition()
        if (operationRef.current !== operation) {
          return
        }
        if (result.text.trim()) {
          onTextRef.current(result.text.trim())
        } else {
          showToast({ key: 'voiceInputEmpty' })
        }
      } catch {
        if (operationRef.current === operation) {
          showToast({ key: 'voiceInputFailed' })
        }
      } finally {
        if (operationRef.current === operation) {
          setStatus('idle')
        }
      }
      return
    }

    const recording = recordingRef.current
    if (!recording) {
      // 仍在等待麦克风授权时也允许取消；迟到的录音对象会立即释放。
      cancel()
      return
    }
    const operation = operationRef.current
    recordingRef.current = null
    let controller: AbortController | null = null
    try {
      let audio: Blob | null
      try {
        audio = await recording.stop()
      } finally {
        recording.cancel()
      }
      if (operationRef.current !== operation || !audio) {
        return
      }
      controller = new AbortController()
      controllerRef.current = controller
      setStatus('transcribing')
      const text = await transcribe(getActiveSecret(), audio, controller.signal)
      if (controller.signal.aborted || operationRef.current !== operation) {
        return
      }
      if (text.trim()) {
        onTextRef.current(text.trim())
      } else {
        showToast({ key: 'voiceInputEmpty' })
      }
    } catch {
      if (operationRef.current === operation && !controller?.signal.aborted) {
        showToast({ key: 'voiceInputFailed' })
      }
    } finally {
      if (operationRef.current === operation) {
        controllerRef.current = null
        setStatus('idle')
      }
    }
  }, [cancel, setStatus])

  const toggle = useCallback(async () => {
    const harmonyBridge = getHarmonySpeechBridge()
    if (!harmonyBridge && !AVAILABLE) {
      return
    }
    const currentStatus = statusRef.current
    if (currentStatus === 'recording') {
      await finish()
      return
    }
    if (currentStatus === 'transcribing') {
      cancel()
      return
    }
    // 开始录音前必须先停止 TTS 朗读，避免麦克风把正在播放的朗读音频回录进语音输入（FL-26）。
    stopReadAloud()
    const operation = ++operationRef.current
    setStatus('recording')
    levelRef.current = 0

    if (harmonyBridge) {
      if (
        !harmonyBridge.startSpeechRecognition ||
        !harmonyBridge.stopSpeechRecognition ||
        !harmonyBridge.cancelSpeechRecognition
      ) {
        setStatus('idle')
        showToast(describeHarmonyAsrError('unavailable'))
        return
      }

      const id = createHarmonySpeechId()
      let started = false
      let stopping = false
      let timer: number | undefined
      const close = () => {
        window.clearTimeout(timer)
        window.removeEventListener(HARMONY_ASR_EVENT, onState)
        harmonyRecognitionRef.current = null
      }
      const cancelHarmonyRecognition = () => {
        close()
        try {
          harmonyBridge.cancelSpeechRecognition?.(id)
        } catch {
          // 页面关闭后桥接可能已销毁。
        }
      }
      const fail = () => {
        cancelHarmonyRecognition()
        setStatus('idle')
        showToast(describeHarmonyAsrError())
      }
      const stop = () => {
        if (!started) {
          cancelHarmonyRecognition()
          setStatus('idle')
          return
        }
        if (stopping) {
          return
        }
        stopping = true
        setStatus('transcribing')
        window.clearTimeout(timer)
        timer = window.setTimeout(fail, 8_000)
        try {
          harmonyBridge.stopSpeechRecognition?.(id)
        } catch {
          fail()
        }
      }
      const onState = (event: Event) => {
        const detail = (event as CustomEvent<HarmonyAsrEvent>).detail
        if (detail?.id !== id || operationRef.current !== operation) {
          return
        }
        if (detail.state === 'started' && !started) {
          started = true
          window.clearTimeout(timer)
          timer = window.setTimeout(stop, HARMONY_ASR_COMPLETION_TIMEOUT)
        } else if (detail.state === 'done' || detail.state === 'error') {
          close()
          setStatus('idle')
          if (detail.state === 'error') {
            showToast(describeHarmonyAsrError(detail.code))
            return
          }
          const text = detail.text?.trim()
          if (text) {
            onTextRef.current(text)
          } else {
            showToast({ key: 'voiceInputEmpty' })
          }
        }
      }
      harmonyRecognitionRef.current = { stop, cancel: cancelHarmonyRecognition }
      window.addEventListener(HARMONY_ASR_EVENT, onState)
      timer = window.setTimeout(fail, HARMONY_ASR_COMPLETION_TIMEOUT)
      try {
        harmonyBridge.startSpeechRecognition(id, useSettings.getState().locale)
      } catch {
        fail()
      }
      return
    }

    if (useNativeAsr()) {
      try {
        const permission = await DeepSeekMigration.ensureMicrophonePermission()
        if (operationRef.current !== operation) {
          return
        }
        if (!permission.granted) {
          throw new DOMException('Microphone permission denied', 'NotAllowedError')
        }

        const onRms = (event: Event) => {
          const detail = (event as CustomEvent<unknown>).detail
          if (typeof detail === 'number' && Number.isFinite(detail)) {
            levelRef.current = detail
          }
        }
        const onNativeError = (event: Event) => {
          if (operationRef.current !== operation) {
            return
          }
          cleanupNativeRef.current?.()
          cleanupNativeRef.current = null
          nativeActiveRef.current = false
          levelRef.current = 0
          setStatus('idle')
          const detail = (event as CustomEvent<unknown>).detail
          showToast({
            key:
              detail === 'PERMISSION_DENIED'
                ? 'voiceInputPermissionDeniedAndroid'
                : detail === 'UNAVAILABLE'
                  ? 'voiceInputSystemUnavailable'
                  : 'voiceInputFailed',
          })
        }
        const limitTimer = window.setTimeout(() => {
          if (operationRef.current === operation && nativeActiveRef.current) {
            showToast({ key: 'voiceInputLimitReached' })
            void finish()
          }
        }, MAX_SECONDS * 1000)

        window.addEventListener('dsapp:speech-rms', onRms)
        window.addEventListener('dsapp:speech-error', onNativeError)
        cleanupNativeRef.current = () => {
          window.clearTimeout(limitTimer)
          window.removeEventListener('dsapp:speech-rms', onRms)
          window.removeEventListener('dsapp:speech-error', onNativeError)
        }

        await DeepSeekMigration.startSpeechRecognition({ locale: useSettings.getState().locale })
        if (operationRef.current !== operation) {
          cleanupNativeRef.current?.()
          cleanupNativeRef.current = null
          void DeepSeekMigration.cancelSpeechRecognition().catch(() => {})
          return
        }
        nativeActiveRef.current = true
      } catch (error) {
        cleanupNativeRef.current?.()
        cleanupNativeRef.current = null
        nativeActiveRef.current = false
        levelRef.current = 0
        if (operationRef.current === operation) {
          setStatus('idle')
          showToast(describeRecordingError(error))
        }
      }
      return
    }

    if (!canUseCloudAsr()) {
      setStatus('idle')
      showToast({ key: 'voiceInputSystemUnavailable' })
      return
    }
    try {
      const recording = await startRecording(() => {
        if (operationRef.current === operation) {
          showToast({ key: 'voiceInputLimitReached' })
          void finish()
        }
      })
      if (operationRef.current !== operation) {
        recording.cancel()
        return
      }
      recordingRef.current = recording
    } catch (error) {
      if (operationRef.current === operation) {
        setStatus('idle')
        showToast(describeRecordingError(error))
      }
    }
  }, [finish, cancel, setStatus])

  useEffect(() => {
    if (status !== 'recording') {
      return
    }
    const startedAt = Date.now()
    setSeconds(0)
    // 半秒刷新一次，让显示的秒数与实际录音时长保持一致
    const timer = setInterval(() => {
      setSeconds(Math.floor((Date.now() - startedAt) / 1000))
    }, 500)
    return () => clearInterval(timer)
  }, [status])

  useEffect(() => cancelOperation, [cancelOperation])

  // 录音或识别期间切换账号/服务时，不把已录音频投递给新服务。
  useEffect(() => useSettings.subscribe((state, previous) => {
    if (
      state.authMode !== previous.authMode || state.apiKey !== previous.apiKey ||
      state.apiBaseUrl !== previous.apiBaseUrl || state.apiProtocol !== previous.apiProtocol
    ) {
      cancel()
    }
  }), [cancel])

  /** 当前录音的频谱分析节点，未录音时为 null */
  const getAnalyser = useCallback(() => recordingRef.current?.analyser ?? null, [])
  /** 原生安卓语音识别时的归一化音量信号，供频谱柱渲染 */
  const getLevel = useCallback(() => levelRef.current, [])

  return {
    status,
    seconds,
    getAnalyser,
    getLevel,
    toggle,
    cancel,
    available: AVAILABLE || Boolean(getHarmonySpeechBridge()),
  }
}
