package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.network.consumeCancellable
import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.SpeechEngine
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.platform.OemSpeechHelper
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.Locale
import java.util.concurrent.TimeUnit

/**
 * 模块职责：双模（云端 API 端点 + Android 原生 OEM 适配引擎）语音朗读（TTS）与语音输入（ASR，含按住说话上滑取消与自动续听）统一交互服务。
 * 调用链与依赖：由聊天页消息气泡朗读按钮与底部语音输入栏驱动；
 * 下游组合 [NativeSpeechSession]、[SpeechPlayback]、[RecognitionSession]、[PcmRecording]、[OemSpeechHelper] 与 [AiStreamClient]。
 * 核心约束与容错边界：
 * 1. 云端优先与无缝回退：当用户配置了自定义 API Key 且策略选中云端时，TTS 请求 `/v1/tools/tts` 获取 24kHz 16-bit PCM 流式播放（失败自动无缝回退系统 `TextToSpeech`），ASR 采集 16kHz 单声道 PCM 封装 WAV 上传 `/v1/tools/asr`（遇 404/405 自动回退标准 OpenAI `/v1/audio/transcriptions` `whisper-1`）。
 * 2. 国产 ROM 深度兼容与长按续听：系统 TTS 按文本 1800 字分片排队朗读并优选最佳中文发音人；系统 `SpeechRecognizer` 在按住说话（`holdToTalk`）期间若因静默或分段提前触发 `onResults` / `ERROR_SPEECH_TIMEOUT`，自动累积已识别片段并无缝重启监听直至松手或满 120 秒上限。
 * 3. 硬件独占互斥：麦克风采集由 `Mutex` 串行化保护，开启录音前必定先调用 [stopSpeaking] 停止任何正在播放的语音，[release] 统一销毁协程域、录音器与 TTS 引擎。
 */
data class SpeechUiState(
    val isRecording: Boolean = false,
    val isTranscribing: Boolean = false,
    val isHoldToTalk: Boolean = false,
    val isHoldCanceling: Boolean = false,
    val recordingSeconds: Int = 0,
    val audioLevel: Float = 0f,
    val speakingMessageId: String? = null,
)

/**
 * 托管应用内 TTS 消息朗读与 ASR 语音转写生命周期及响应式 [SpeechUiState] 的主线程协调服务。
 */
class SpeechService(private val appContext: Context) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val client by lazy {
        OkHttpClient.Builder()
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(30, TimeUnit.SECONDS)
            .writeTimeout(30, TimeUnit.SECONDS)
            .build()
    }

    private val _state = MutableStateFlow(SpeechUiState())
    val state: StateFlow<SpeechUiState> = _state.asStateFlow()

    // TTS state
    private val nativeSpeech = NativeSpeechSession<TextToSpeech>(
        stopEngine = { engine ->
            runCatching { engine.setOnUtteranceProgressListener(null) }
            engine.stop()
        },
        releaseEngine = { it.shutdown() },
    )
    private var cloudTtsJob: Job? = null
    private val playback = SpeechPlayback<AudioTrack> { it.stop() }

    // ASR state
    private val recognition = RecognitionSession<SpeechRecognizer>()
    private val blacklistedAsrKeys: MutableSet<String> = java.util.Collections.synchronizedSet(HashSet())
    private val microphone = Mutex()
    private var capture: PcmRecording? = null
    private var recordJob: Job? = null
    private var timerJob: Job? = null
    private var recordingCloudMode = false
    private var latestPartialText = ""
    private var accumulatedHoldText = ""
    private var holdFingerDown = false
    private var activeOnTranscript: ((String) -> Unit)? = null
    private var activeOnError: ((String) -> Unit)? = null

    /** 检测并返回当前设备首选系统 TTS 引擎与 ROM 系统的可读展示标签（供语音设置页展示）。 */
    fun detectSystemSpeechEngineLabel(): String {
        val os = OemSpeechHelper.getOsLabel()
        val ttsEngines = OemSpeechHelper.getRankedTtsEngines(appContext, "zh-CN")
        val firstPkg = ttsEngines.firstOrNull { !it.isNullOrBlank() }
        return if (firstPkg != null) {
            "${OemSpeechHelper.describeEnginePackage(appContext, firstPkg)} · $os"
        } else {
            "未检测到可用引擎（点击前往设置）"
        }
    }

    private fun preferCloud(settings: AppSettings): Boolean {
        // 统一路由：CLOUD 档同样排除无语音端点的 Gemini 与非 DeepSeek 主机的 Anthropic（FL-23）。
        return SpeechRouting.shouldUseCloud(settings)
    }

    // MARK: - TTS Read Aloud

    /** 切换指定消息 [messageId] 的朗读状态：若该消息正在朗读则停止，否则清洗 Markdown 语法后按配置启动云端或系统原生朗读。 */
    fun toggleSpeak(messageId: String, rawMarkdown: String, settings: AppSettings, onError: (String) -> Unit) {
        if (!scope.isActive) return
        if (_state.value.speakingMessageId == messageId) {
            stopSpeaking()
            return
        }
        stopSpeaking()
        val clean = stripMarkdownForTts(rawMarkdown)
        if (clean.isBlank()) return
        _state.value = _state.value.copy(speakingMessageId = messageId)
        if (SpeechRouting.shouldUseCloudTts(settings, rawMarkdown)) {
            speakCloud(messageId, rawMarkdown, clean, settings, onError)
        } else {
            // 云端渠道但原文超过 4000 字符：转端侧 1800 字分段队列完整播报，绝不静默截断后半篇（FL-23）。
            speakNative(messageId, clean, settings, onError)
        }
    }

    /** 立即停止当前云端 PCM 播放或系统原生 TTS 队列，并清空 `speakingMessageId`。 */
    fun stopSpeaking() {
        cloudTtsJob?.cancel()
        cloudTtsJob = null
        playback.stop()
        nativeSpeech.stop()
        if (_state.value.speakingMessageId != null) {
            _state.value = _state.value.copy(speakingMessageId = null)
        }
    }

    private fun speakCloud(
        messageId: String,
        rawText: String,
        fallbackClean: String,
        settings: AppSettings,
        onError: (String) -> Unit,
    ) {
        cloudTtsJob = scope.launch(Dispatchers.IO) {
            try {
                val origin = AiStreamClient.normalizeOrigin(settings.effectiveBaseUrl)
                val body = JSONObject()
                    // 路由层已保证只有 ≤4000 字符的文本进入云端；此处不再二次截断。
                    .put("text", rawText)
                    .put("voice_id", settings.ttsVoice.key)
                    .put("format", "pcm")
                    .put("filter_markdown", true)
                val req = Request.Builder()
                    .url("$origin/v1/tools/tts")
                    .header("Authorization", "Bearer ${settings.apiKey.trim()}")
                    .header("Content-Type", "application/json")
                    .post(body.toString().toRequestBody("application/json; charset=utf-8".toMediaType()))
                    .build()
                val pcmBytes = client.newCall(req).consumeCancellable { res ->
                    if (!res.isSuccessful) throw IllegalStateException("HTTP ${res.code}")
                    res.body?.bytes() ?: throw IllegalStateException("Empty PCM")
                }
                if (pcmBytes.isEmpty()) throw IllegalStateException("Empty PCM")
                playPcm24k(pcmBytes)
                withContext(Dispatchers.Main) {
                    if (_state.value.speakingMessageId == messageId) {
                        _state.value = _state.value.copy(speakingMessageId = null)
                    }
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                withContext(Dispatchers.Main) {
                    if (_state.value.speakingMessageId == messageId) {
                        speakNative(messageId, fallbackClean, settings, onError)
                    }
                }
            }
        }
    }

    private suspend fun playPcm24k(pcmBytes: ByteArray) {
        val owner = currentCoroutineContext().job
        owner.ensureActive()
        val sampleRate = 24_000
        val minBuf = AudioTrack.getMinBufferSize(sampleRate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val track = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(sampleRate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build()
            )
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(maxOf(minBuf, 8192))
            .build()
        try {
            playback.start(owner, track) { it.play() }
            var offset = 0
            while (offset < pcmBytes.size && owner.isActive) {
                val chunk = minOf(4096, pcmBytes.size - offset)
                val written = track.write(pcmBytes, offset, chunk)
                if (written <= 0) break
                offset += written
            }
            if (offset >= pcmBytes.size && owner.isActive && playback.isActive(track)) {
                val totalFrames = pcmBytes.size / 2
                val drainDeadlineMs = android.os.SystemClock.uptimeMillis() + 600L
                while (owner.isActive && playback.isActive(track)) {
                    val nowMs = android.os.SystemClock.uptimeMillis()
                    if (nowMs >= drainDeadlineMs) break
                    val head = runCatching { track.playbackHeadPosition }.getOrDefault(totalFrames).coerceAtLeast(0)
                    val remainingFrames = totalFrames - head
                    if (remainingFrames <= 0) break
                    val waitMs = ((remainingFrames.toLong() * 1000L) / sampleRate)
                        .coerceIn(12L, (drainDeadlineMs - nowMs).coerceAtLeast(1L))
                    delay(minOf(waitMs, 40L))
                }
            }
        } finally {
            playback.finish(track)
            // Only the writer releases its track, including cancellation during construction.
            runCatching { track.release() }
        }
    }

    private fun speakNative(messageId: String, text: String, settings: AppSettings, onError: (String) -> Unit) {
        val targetLocale = if (settings.locale == AppLocale.EN_US) Locale.US else Locale.SIMPLIFIED_CHINESE
        val engines = OemSpeechHelper.getRankedTtsEngines(appContext, settings.locale.key)
        val preferredEngine = engines.firstOrNull { !it.isNullOrBlank() }

        val queue = nativeSpeech.begin(text)

        fun fail(reason: String = "系统朗读失败，请重试") {
            if (nativeSpeech.current !== queue) return
            nativeSpeech.shutdown()
            _state.value = _state.value.copy(speakingMessageId = null)
            onError(reason)
        }

        fun enqueue(tts: TextToSpeech) {
            try {
                tts.language = targetLocale
                OemSpeechHelper.selectBestVoice(tts, targetLocale, settings.ttsVoice.key)
                val listener = object : UtteranceProgressListener() {
                    override fun onStart(utteranceId: String?) = Unit
                    override fun onDone(utteranceId: String?) {
                        mainHandler.post {
                            if (nativeSpeech.completed(queue, utteranceId) && _state.value.speakingMessageId == messageId) {
                                runCatching { tts.setOnUtteranceProgressListener(null) }
                                _state.value = _state.value.copy(speakingMessageId = null)
                            }
                        }
                    }

                    @Deprecated("Deprecated in Java")
                    override fun onError(utteranceId: String?) {
                        if (queue.contains(utteranceId)) mainHandler.post { fail() }
                    }

                    override fun onStop(utteranceId: String?, interrupted: Boolean) {
                        if (!queue.contains(utteranceId)) return
                        mainHandler.post {
                            if (nativeSpeech.current === queue) stopSpeaking()
                        }
                    }
                }
                check(tts.setOnUtteranceProgressListener(listener) == TextToSpeech.SUCCESS)
                queue.chunks.forEachIndexed { index, chunk ->
                    val mode = if (index == 0) TextToSpeech.QUEUE_FLUSH else TextToSpeech.QUEUE_ADD
                    check(tts.speak(chunk, mode, null, queue.id(index)) == TextToSpeech.SUCCESS)
                }
            } catch (_: Exception) {
                fail()
            }
        }

        nativeSpeech.ready?.let {
            enqueue(it)
            return
        }
        val listener = TextToSpeech.OnInitListener { status ->
            // Some OEM engines complete during construction. Defer until the engine is registered.
            mainHandler.post {
                if (!scope.isActive || nativeSpeech.current !== queue) return@post
                val tts = if (status == TextToSpeech.SUCCESS) nativeSpeech.initialized(queue) else null
                if (tts == null) fail("未找到可用的系统朗读引擎，请在系统语音设置中启用") else enqueue(tts)
            }
        }
        try {
            nativeSpeech.installing(
                if (preferredEngine != null) TextToSpeech(appContext, listener, preferredEngine)
                else TextToSpeech(appContext, listener),
            )
        } catch (_: Exception) {
            fail()
        }
    }

    // MARK: - ASR Voice Input

    /** 启动麦克风语音输入（支持按住说话 `holdToTalk` 模式与点击录音模式，单次最长 120 秒）。 */
    fun startRecording(
        settings: AppSettings,
        onTranscript: (String) -> Unit,
        onError: (String) -> Unit,
        holdToTalk: Boolean = true,
    ): Boolean {
        if (!scope.isActive || _state.value.isRecording || _state.value.isTranscribing) return false
        stopSpeaking()
        activeOnTranscript = onTranscript
        activeOnError = onError
        latestPartialText = ""
        accumulatedHoldText = ""
        holdFingerDown = holdToTalk
        recordingCloudMode = preferCloud(settings)

        _state.value = _state.value.copy(
            isRecording = true,
            isTranscribing = false,
            isHoldToTalk = holdToTalk,
            isHoldCanceling = false,
            recordingSeconds = 0,
            audioLevel = 0.12f,
        )
        startTimer()

        if (recordingCloudMode) {
            startCloudPcmRecord(settings, onTranscript, onError)
        } else {
            startNativeRecognizer(settings, onTranscript, onError)
        }
        return true
    }

    /** 更新按住说话期间手指上滑进入/离开“松开取消”热区的 UI 状态。 */
    fun setHoldCanceling(canceling: Boolean) {
        if (!_state.value.isHoldToTalk || !_state.value.isRecording) return
        if (_state.value.isHoldCanceling != canceling) {
            _state.value = _state.value.copy(isHoldCanceling = canceling)
        }
    }

    /** 处理按住说话手势松开事件：处于取消热区时丢弃录音，否则进入结束转写流程。 */
    fun releaseHoldRecording() {
        if (!_state.value.isHoldToTalk) return
        val shouldCancel = _state.value.isHoldCanceling
        holdFingerDown = false
        if (shouldCancel) {
            cancelRecording()
            return
        }
        if (_state.value.isRecording) {
            finishRecording()
        }
    }

    /** 结束录音采样并触发最终识别文本交付（云端模式停止 PCM 循环上传 WAV，原生模式停止监听并等待结果回调或超时兜底）。 */
    fun finishRecording() {
        holdFingerDown = false
        if (!_state.value.isRecording) return
        timerJob?.cancel()
        _state.value = _state.value.copy(isRecording = false, isTranscribing = true, audioLevel = 0f)
        if (recordingCloudMode) {
            capture?.finish()
            return
        }
        val recognizer = recognition.current
        if (recognizer == null) {
            finishWithPartialTranscript()
            return
        }
        recognition.waitForResults(scope) { finishWithPartialTranscript() }
        runCatching { recognizer.stopListening() }
    }

    private fun finishWithPartialTranscript() {
        val combined = combineHoldTranscript(latestPartialText)
        val onTranscript = activeOnTranscript
        val onError = activeOnError
        cleanupRecognizer()
        _state.value = _state.value.copy(isTranscribing = false, isHoldToTalk = false, isHoldCanceling = false)
        if (combined.isNotEmpty()) onTranscript?.invoke(combined)
        else onError?.invoke("未检测到清晰语音")
    }

    /** 立即放弃当前录音或转写任务，释放识别器并重置全部录音 UI 状态。 */
    fun cancelRecording() {
        holdFingerDown = false
        accumulatedHoldText = ""
        latestPartialText = ""
        timerJob?.cancel()
        capture = null
        recordJob?.cancel()
        recordJob = null
        cleanupRecognizer()
        activeOnTranscript = null
        activeOnError = null
        _state.value = _state.value.copy(
            isRecording = false,
            isTranscribing = false,
            isHoldToTalk = false,
            isHoldCanceling = false,
            recordingSeconds = 0,
            audioLevel = 0f,
        )
    }

    private fun combineHoldTranscript(tail: String): String {
        val a = accumulatedHoldText.trim()
        val b = tail.trim()
        return when {
            a.isEmpty() -> b
            b.isEmpty() -> a
            else -> "$a$b"
        }
    }

    private fun startTimer() {
        timerJob?.cancel()
        timerJob = scope.launch {
            var sec = 0
            while (isActive && _state.value.isRecording) {
                delay(1000)
                sec += 1
                _state.value = _state.value.copy(recordingSeconds = sec)
                if (sec >= 120) {
                    finishRecording()
                    break
                }
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun openMicrophone(): PcmSource {
        val sampleRate = 16_000
        val minBuf = AudioRecord.getMinBufferSize(sampleRate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        check(minBuf > 0)
        val recorder = AudioRecord(
            MediaRecorder.AudioSource.MIC,
            sampleRate,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
            maxOf(minBuf * 2, 4096),
        )
        return object : PcmSource {
            override fun start() {
                check(recorder.state == AudioRecord.STATE_INITIALIZED)
                recorder.startRecording()
                check(recorder.recordingState == AudioRecord.RECORDSTATE_RECORDING)
            }
            override fun read(samples: ShortArray) =
                recorder.read(samples, 0, samples.size, AudioRecord.READ_NON_BLOCKING)
            override fun stop() = recorder.stop()
            override fun release() = recorder.release()
        }
    }

    private fun startCloudPcmRecord(
        settings: AppSettings,
        onTranscript: (String) -> Unit,
        onError: (String) -> Unit,
    ) {
        val session = PcmRecording()
        capture = session
        recordJob = scope.launch(Dispatchers.IO) {
            var transcribing = false
            try {
                val pcm = session.capture(microphone, ::openMicrophone) { level ->
                    withContext(Dispatchers.Main) {
                        if (capture === session && _state.value.isRecording) {
                            _state.value = _state.value.copy(audioLevel = level)
                        }
                    }
                }
                currentCoroutineContext().ensureActive()
                transcribing = true
                val text = if (pcm.size >= 1600) uploadAsrWav(buildWav(pcm, 16_000), settings) else null
                withContext(Dispatchers.Main) {
                    if (capture !== session) return@withContext
                    finishCloudRecording()
                    if (text != null) {
                        if (text.isNotBlank()) onTranscript(text) else onError("未识别到语音内容")
                    } else {
                        onError("未检测到清晰语音")
                    }
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                withContext(Dispatchers.Main) {
                    if (capture !== session) return@withContext
                    finishCloudRecording()
                    onError(
                        if (transcribing) error.message ?: "云端语音识别失败"
                        else "无法启动麦克风录音，请确认已授予录音权限",
                    )
                }
            }
        }
    }

    private fun finishCloudRecording() {
        timerJob?.cancel()
        capture = null
        recordJob = null
        holdFingerDown = false
        activeOnTranscript = null
        activeOnError = null
        _state.value = _state.value.copy(
            isRecording = false,
            isTranscribing = false,
            isHoldToTalk = false,
            isHoldCanceling = false,
            audioLevel = 0f,
        )
    }

    private suspend fun uploadAsrWav(wavBytes: ByteArray, settings: AppSettings): String {
        val origin = AiStreamClient.normalizeOrigin(settings.effectiveBaseUrl)
        val apiKey = settings.apiKey.trim()
        val wavMedia = "audio/wav".toMediaType()

        suspend fun postAsr(url: String, withWhisperModel: Boolean): Pair<Int, String> {
            val mp = MultipartBody.Builder().setType(MultipartBody.FORM)
                .addFormDataPart("file", "recording.wav", wavBytes.toRequestBody(wavMedia))
                .apply { if (withWhisperModel) addFormDataPart("model", "whisper-1") }
                .build()
            val req = Request.Builder()
                .url(url)
                .header("Authorization", "Bearer $apiKey")
                .post(mp)
                .build()
            return client.newCall(req).consumeCancellable { res ->
                res.code to res.body?.string().orEmpty()
            }
        }

        var (code, raw) = postAsr("$origin/v1/tools/asr", false)
        if (code == 404 || code == 405) {
            val fallback = postAsr("$origin/v1/audio/transcriptions", true)
            code = fallback.first
            raw = fallback.second
        }
        if (code !in 200..299) throw IllegalStateException("语音识别失败（HTTP $code）")
        return JSONObject(raw).textOr("text", "").trim()
    }

    private fun startNativeRecognizer(
        settings: AppSettings,
        onTranscript: (String) -> Unit,
        onError: (String) -> Unit,
        fallbackDepth: Int = 0,
    ) {
        var candidates = OemSpeechHelper.getRankedAsrCandidates(appContext, settings.locale.key, blacklistedAsrKeys)
        if (candidates.isEmpty() && blacklistedAsrKeys.isNotEmpty() && fallbackDepth == 0) {
            blacklistedAsrKeys.clear()
            candidates = OemSpeechHelper.getRankedAsrCandidates(appContext, settings.locale.key, blacklistedAsrKeys)
        }
        if (candidates.isEmpty()) {
            cancelRecording()
            onError("当前设备未检测到可用的系统语音识别服务")
            return
        }

        val brand = OemSpeechHelper.detectBrand()
        var chosenRecognizer: SpeechRecognizer? = null
        var chosenKey = "__default__"
        var lastInitError: String? = null

        for (candidate in candidates) {
            val candidateKey = candidate?.flattenToString() ?: "__default__"
            val created = try {
                if (candidate != null) SpeechRecognizer.createSpeechRecognizer(appContext, candidate)
                else SpeechRecognizer.createSpeechRecognizer(appContext)
            } catch (e: Exception) {
                blacklistedAsrKeys.add(candidateKey)
                lastInitError = e.message
                continue
            }
            chosenRecognizer = created
            chosenKey = candidateKey
            break
        }

        val recognizer = chosenRecognizer
        if (recognizer == null) {
            cancelRecording()
            onError(if (!lastInitError.isNullOrBlank()) "语音识别初始化失败：$lastInitError" else "当前设备未检测到可用的系统语音识别服务")
            return
        }
        val activeCandidateKey = chosenKey
        recognition.attach(recognizer)
        fun restart(partial: String): Boolean {
            val started = runCatching {
                val intent = OemSpeechHelper.buildRecognizerIntent(appContext, settings.locale.key, brand)
                recognizer.startListening(intent)
            }.isSuccess
            if (started && partial.isNotEmpty()) accumulatedHoldText = combineHoldTranscript(partial)
            return started
        }
        val listener = object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) = Unit
            override fun onBeginningOfSpeech() = Unit
            override fun onRmsChanged(rmsdB: Float) {
                if (recognition.current !== recognizer || !_state.value.isRecording) return
                val norm = ((rmsdB + 2f) / 12f).coerceIn(0.1f, 1.0f)
                _state.value = _state.value.copy(audioLevel = norm)
            }
            override fun onBufferReceived(buffer: ByteArray?) = Unit
            override fun onEndOfSpeech() = Unit
            override fun onError(error: Int) {
                if (recognition.current !== recognizer) return
                val partial = latestPartialText.trim()
                latestPartialText = ""
                if (holdFingerDown && _state.value.isHoldToTalk &&
                    (error == SpeechRecognizer.ERROR_NO_MATCH || error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT)
                ) {
                    if (restart(partial)) return
                }
                val isServiceBroken = error == SpeechRecognizer.ERROR_SERVER ||
                    error == SpeechRecognizer.ERROR_RECOGNIZER_BUSY ||
                    error == 11 || // ERROR_SERVER_DISCONNECTED
                    error == 12 || // ERROR_LANGUAGE_NOT_SUPPORTED
                    error == 13    // ERROR_LANGUAGE_UNAVAILABLE
                if (isServiceBroken) {
                    blacklistedAsrKeys.add(activeCandidateKey)
                    if (partial.isNotEmpty()) {
                        accumulatedHoldText = combineHoldTranscript(partial)
                    }
                    val canFallback = fallbackDepth < 2 &&
                        (!_state.value.isHoldToTalk || holdFingerDown) &&
                        OemSpeechHelper.getRankedAsrCandidates(appContext, settings.locale.key, blacklistedAsrKeys).isNotEmpty()
                    if (canFallback) {
                        val old = recognition.detach()
                        runCatching { old?.cancel() }
                        runCatching { old?.destroy() }
                        startNativeRecognizer(settings, onTranscript, onError, fallbackDepth = fallbackDepth + 1)
                        return
                    }
                }
                val combined = combineHoldTranscript(partial)
                timerJob?.cancel()
                cleanupRecognizer()
                _state.value = _state.value.copy(
                    isRecording = false,
                    isTranscribing = false,
                    isHoldToTalk = false,
                    isHoldCanceling = false,
                    audioLevel = 0f,
                )
                if (combined.isNotEmpty()) {
                    onTranscript(combined)
                } else if (error != SpeechRecognizer.ERROR_CLIENT) {
                    val hint = when (error) {
                        SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "缺少麦克风录音权限"
                        SpeechRecognizer.ERROR_NO_MATCH, SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "未检测到清晰语音"
                        SpeechRecognizer.ERROR_NETWORK, SpeechRecognizer.ERROR_NETWORK_TIMEOUT -> "语音识别网络超时"
                        else -> "语音识别暂不可用（错误码 $error）"
                    }
                    onError(hint)
                }
            }
            override fun onResults(results: Bundle?) {
                if (recognition.current !== recognizer) return
                val best = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()?.trim()
                    ?: latestPartialText.trim()
                latestPartialText = ""
                if (holdFingerDown && _state.value.isHoldToTalk && restart(best)) return
                val combined = combineHoldTranscript(best)
                timerJob?.cancel()
                cleanupRecognizer()
                _state.value = _state.value.copy(
                    isRecording = false,
                    isTranscribing = false,
                    isHoldToTalk = false,
                    isHoldCanceling = false,
                    audioLevel = 0f,
                )
                if (combined.isNotEmpty()) onTranscript(combined)
                else onError("未检测到清晰语音")
            }
            override fun onPartialResults(partialResults: Bundle?) {
                if (recognition.current !== recognizer) return
                val p = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()?.trim()
                if (!p.isNullOrEmpty()) latestPartialText = p
            }
            override fun onEvent(eventType: Int, params: Bundle?) = Unit
        }
        try {
            recognizer.setRecognitionListener(listener)
            val intent = OemSpeechHelper.buildRecognizerIntent(appContext, settings.locale.key, brand)
            recognizer.startListening(intent)
        } catch (_: Exception) {
            if (recognition.current !== recognizer) return
            blacklistedAsrKeys.add(activeCandidateKey)
            val old = recognition.detach()
            runCatching { old?.cancel() }
            runCatching { old?.destroy() }
            if (fallbackDepth < 2 &&
                OemSpeechHelper.getRankedAsrCandidates(appContext, settings.locale.key, blacklistedAsrKeys).isNotEmpty()
            ) {
                startNativeRecognizer(settings, onTranscript, onError, fallbackDepth = fallbackDepth + 1)
                return
            }
            cancelRecording()
            onError("语音识别初始化失败")
        }
    }

    private fun cleanupRecognizer() {
        activeOnTranscript = null
        activeOnError = null
        val owner = recognition.detach() ?: return
        runCatching { owner.cancel() }
        runCatching { owner.destroy() }
    }

    /** 销毁服务持有的协程作用域、停止所有正在进行的录音与朗读并关闭底层系统 TTS 引擎。 */
    fun release() {
        scope.cancel()
        cancelRecording()
        stopSpeaking()
        nativeSpeech.shutdown()
    }

    companion object {
        /** 剥离代码块、引用角标、链接 URL、标题井号与强调符号，生成适合自然语音朗读的纯净文本。 */
        fun stripMarkdownForTts(raw: String): String = raw
            .replace(Regex("""```[\s\S]*?```"""), " ")
            .replace(Regex("""\[citation:\d+\]"""), "")
            .replace(Regex("""!\[([^\]]*)\]\([^)]*\)"""), "$1")
            .replace(Regex("""\[([^\]]+)\]\([^)]*\)"""), "$1")
            .replace(Regex("""`([^`]*)`"""), "$1")
            .replace(Regex("""(?m)^\s{0,3}#{1,6}\s+"""), "")
            .replace(Regex("""(?m)^\s*>\s?"""), "")
            .replace(Regex("""(?m)^\s*(?:[-*+•]|\d+\.)\s+"""), "")
            .replace(Regex("""[*_~]+"""), "")
            .replace(Regex("""\s+"""), " ")
            .trim()

        /** 为 16-bit 单声道小端原始 PCM 字节流前置标准 44 字节 RIFF/WAVE 文件头。 */
        private fun buildWav(pcm: ByteArray, sampleRate: Int): ByteArray {
            val totalDataLen = pcm.size + 36
            val byteRate = sampleRate * 2
            val out = ByteArrayOutputStream(pcm.size + 44)
            fun leInt(v: Int) {
                out.write(v and 0xFF); out.write((v shr 8) and 0xFF); out.write((v shr 16) and 0xFF); out.write((v shr 24) and 0xFF)
            }
            fun leShort(v: Int) {
                out.write(v and 0xFF); out.write((v shr 8) and 0xFF)
            }
            out.write("RIFF".toByteArray(Charsets.US_ASCII))
            leInt(totalDataLen)
            out.write("WAVEfmt ".toByteArray(Charsets.US_ASCII))
            leInt(16)
            leShort(1) // PCM
            leShort(1) // Mono
            leInt(sampleRate)
            leInt(byteRate)
            leShort(2) // Block align
            leShort(16) // Bits per sample
            out.write("data".toByteArray(Charsets.US_ASCII))
            leInt(pcm.size)
            out.write(pcm)
            return out.toByteArray()
        }
    }
}
