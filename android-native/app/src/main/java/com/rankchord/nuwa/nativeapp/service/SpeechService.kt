package com.rankchord.nuwa.nativeapp.service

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
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlin.math.sqrt

data class SpeechUiState(
    val isRecording: Boolean = false,
    val isTranscribing: Boolean = false,
    val isHoldToTalk: Boolean = false,
    val isHoldCanceling: Boolean = false,
    val recordingSeconds: Int = 0,
    val audioLevel: Float = 0f,
    val speakingMessageId: String? = null,
)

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
    private var nativeTts: TextToSpeech? = null
    private var cloudTtsJob: Job? = null
    private val playback = SpeechPlayback<AudioTrack> { it.stop() }

    // ASR state
    private var speechRecognizer: SpeechRecognizer? = null
    private var audioRecord: AudioRecord? = null
    private var pcmBuffer = ByteArrayOutputStream()
    private var recordJob: Job? = null
    private var timerJob: Job? = null
    private var recordingCloudMode = false
    private var latestPartialText = ""
    private var accumulatedHoldText = ""
    private var holdFingerDown = false
    private var activeOnTranscript: ((String) -> Unit)? = null
    private var activeOnError: ((String) -> Unit)? = null
    private var activeSettings: AppSettings? = null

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
        val manualKey = settings.apiKey.trim()
        if (manualKey.isEmpty() || settings.authMode != com.rankchord.nuwa.nativeapp.model.AuthMode.API_KEY) return false
        return when (settings.speechEngine) {
            SpeechEngine.CLOUD -> true
            SpeechEngine.NATIVE -> false
            SpeechEngine.AUTO -> AiStreamClient.isDeepSeekHost(settings.effectiveBaseUrl)
        }
    }

    // MARK: - TTS Read Aloud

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
        if (preferCloud(settings)) {
            speakCloud(messageId, rawMarkdown, clean, settings, onError)
        } else {
            speakNative(messageId, clean, settings, onError)
        }
    }

    fun stopSpeaking() {
        cloudTtsJob?.cancel()
        cloudTtsJob = null
        playback.stop()
        runCatching { nativeTts?.stop() }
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
                    .put("text", rawText.take(4000))
                    .put("voice_id", settings.ttsVoice.key)
                    .put("format", "pcm")
                    .put("filter_markdown", true)
                val req = Request.Builder()
                    .url("$origin/v1/tools/tts")
                    .header("Authorization", "Bearer ${settings.apiKey.trim()}")
                    .header("Content-Type", "application/json")
                    .post(body.toString().toRequestBody("application/json; charset=utf-8".toMediaType()))
                    .build()
                val pcmBytes = client.newCall(req).readSpeechResponse { res ->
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

        fun enqueueUtterance(tts: TextToSpeech) {
            tts.language = targetLocale
            OemSpeechHelper.selectBestVoice(tts, targetLocale, settings.ttsVoice.key)
            tts.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                override fun onStart(utteranceId: String?) = Unit
                override fun onDone(utteranceId: String?) {
                    mainHandler.post {
                        if (_state.value.speakingMessageId == messageId) {
                            _state.value = _state.value.copy(speakingMessageId = null)
                        }
                    }
                }
                @Deprecated("Deprecated in Java")
                override fun onError(utteranceId: String?) {
                    mainHandler.post {
                        if (_state.value.speakingMessageId == messageId) {
                            _state.value = _state.value.copy(speakingMessageId = null)
                        }
                    }
                }
            })
            val chunks = text.chunked(1800)
            chunks.forEachIndexed { idx, chunk ->
                val mode = if (idx == 0) TextToSpeech.QUEUE_FLUSH else TextToSpeech.QUEUE_ADD
                val uid = if (idx == chunks.lastIndex) messageId else "${messageId}_$idx"
                tts.speak(chunk, mode, null, uid)
            }
        }

        val existing = nativeTts
        if (existing != null) {
            enqueueUtterance(existing)
            return
        }
        val listener = TextToSpeech.OnInitListener { status ->
            if (!scope.isActive || _state.value.speakingMessageId != messageId) return@OnInitListener
            val tts = nativeTts
            if (status == TextToSpeech.SUCCESS && tts != null) {
                enqueueUtterance(tts)
            } else {
                _state.value = _state.value.copy(speakingMessageId = null)
                onError("未找到可用的系统朗读引擎，请在系统语音设置中启用")
            }
        }
        nativeTts = if (preferredEngine != null) {
            TextToSpeech(appContext, listener, preferredEngine)
        } else {
            TextToSpeech(appContext, listener)
        }
    }

    // MARK: - ASR Voice Input

    fun startRecording(
        settings: AppSettings,
        onTranscript: (String) -> Unit,
        onError: (String) -> Unit,
        holdToTalk: Boolean = true,
    ) {
        if (!scope.isActive || _state.value.isRecording || _state.value.isTranscribing) return
        stopSpeaking()
        activeSettings = settings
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
            startCloudPcmRecord(onError)
        } else {
            startNativeRecognizer(settings, onTranscript, onError)
        }
    }

    fun setHoldCanceling(canceling: Boolean) {
        if (!_state.value.isHoldToTalk || !_state.value.isRecording) return
        if (_state.value.isHoldCanceling != canceling) {
            _state.value = _state.value.copy(isHoldCanceling = canceling)
        }
    }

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

    fun finishRecording() {
        holdFingerDown = false
        if (!_state.value.isRecording) return
        timerJob?.cancel()
        if (recordingCloudMode) {
            stopCloudRecordAndTranscribe()
        } else {
            _state.value = _state.value.copy(isRecording = false, isTranscribing = true, audioLevel = 0f)
            if (speechRecognizer == null) {
                val combined = combineHoldTranscript(latestPartialText)
                _state.value = _state.value.copy(isTranscribing = false, isHoldToTalk = false, isHoldCanceling = false)
                if (combined.isNotEmpty()) activeOnTranscript?.invoke(combined)
                else activeOnError?.invoke("未检测到清晰语音")
                return
            }
            runCatching { speechRecognizer?.stopListening() }
            // Safety timeout in case recognizer never fires onResults
            scope.launch {
                delay(2200)
                if (_state.value.isTranscribing) {
                    val combined = combineHoldTranscript(latestPartialText)
                    cleanupRecognizer()
                    _state.value = _state.value.copy(isTranscribing = false, isHoldToTalk = false, isHoldCanceling = false)
                    if (combined.isNotEmpty()) activeOnTranscript?.invoke(combined)
                    else activeOnError?.invoke("未检测到清晰语音")
                }
            }
        }
    }

    fun cancelRecording() {
        holdFingerDown = false
        accumulatedHoldText = ""
        latestPartialText = ""
        timerJob?.cancel()
        recordJob?.cancel()
        runCatching {
            audioRecord?.stop()
            audioRecord?.release()
        }
        audioRecord = null
        pcmBuffer.reset()
        cleanupRecognizer()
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
    private fun startCloudPcmRecord(onError: (String) -> Unit) {
        val sampleRate = 16_000
        val minBuf = AudioRecord.getMinBufferSize(sampleRate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val rec = runCatching {
            AudioRecord(
                MediaRecorder.AudioSource.MIC,
                sampleRate,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                maxOf(minBuf * 2, 4096),
            )
        }.getOrNull()
        if (rec == null || rec.state != AudioRecord.STATE_INITIALIZED) {
            rec?.release()
            cancelRecording()
            onError("无法启动麦克风录音，请确认已授予录音权限")
            return
        }
        audioRecord = rec
        pcmBuffer = ByteArrayOutputStream()
        rec.startRecording()
        recordJob = scope.launch(Dispatchers.IO) {
            val shortBuf = ShortArray(1024)
            while (isActive && _state.value.isRecording) {
                val read = rec.read(shortBuf, 0, shortBuf.size)
                if (read > 0) {
                    var sumSq = 0.0
                    val bb = ByteBuffer.allocate(read * 2).order(ByteOrder.LITTLE_ENDIAN)
                    for (i in 0 until read) {
                        val s = shortBuf[i]
                        bb.putShort(s)
                        sumSq += s.toDouble() * s.toDouble()
                    }
                    if (pcmBuffer.size() < 7_800_000) {
                        pcmBuffer.write(bb.array())
                    }
                    val rms = sqrt(sumSq / read) / 16000.0
                    val level = rms.toFloat().coerceIn(0.08f, 1.0f)
                    _state.value = _state.value.copy(audioLevel = level)
                }
            }
        }
    }

    private fun stopCloudRecordAndTranscribe() {
        recordJob?.cancel()
        runCatching {
            audioRecord?.stop()
            audioRecord?.release()
        }
        audioRecord = null
        val pcm = pcmBuffer.toByteArray()
        pcmBuffer.reset()
        if (pcm.size < 1600) {
            _state.value = _state.value.copy(isRecording = false, isTranscribing = false, isHoldToTalk = false, isHoldCanceling = false, audioLevel = 0f)
            return
        }
        val settings = activeSettings ?: return
        _state.value = _state.value.copy(isRecording = false, isTranscribing = true, audioLevel = 0f)
        // Cancellation of this recording also owns its upload and any ASR fallback.
        recordJob = scope.launch(Dispatchers.IO) {
            try {
                val wav = buildWav(pcm, 16_000)
                val text = uploadAsrWav(wav, settings)
                withContext(Dispatchers.Main) {
                    _state.value = _state.value.copy(isTranscribing = false, isHoldToTalk = false, isHoldCanceling = false)
                    if (text.isNotBlank()) activeOnTranscript?.invoke(text) else activeOnError?.invoke("未识别到语音内容")
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (e: Exception) {
                withContext(Dispatchers.Main) {
                    _state.value = _state.value.copy(isTranscribing = false, isHoldToTalk = false, isHoldCanceling = false)
                    activeOnError?.invoke(e.message ?: "云端语音识别失败")
                }
            }
        }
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
            return client.newCall(req).readSpeechResponse { res ->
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
        return JSONObject(raw).optString("text", "").trim()
    }

    private fun startNativeRecognizer(
        settings: AppSettings,
        onTranscript: (String) -> Unit,
        onError: (String) -> Unit,
    ) {
        val candidates = OemSpeechHelper.getRankedAsrCandidates(appContext, settings.locale.key, emptySet())
        if (candidates.isEmpty()) {
            cancelRecording()
            onError("当前设备未检测到可用的系统语音识别服务")
            return
        }
        val first = candidates.first()
        val recognizer = try {
            if (first != null) SpeechRecognizer.createSpeechRecognizer(appContext, first)
            else SpeechRecognizer.createSpeechRecognizer(appContext)
        } catch (e: Exception) {
            cancelRecording()
            onError("语音识别初始化失败：${e.message}")
            return
        }
        speechRecognizer = recognizer
        recognizer.setRecognitionListener(object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) = Unit
            override fun onBeginningOfSpeech() = Unit
            override fun onRmsChanged(rmsdB: Float) {
                val norm = ((rmsdB + 2f) / 12f).coerceIn(0.1f, 1.0f)
                _state.value = _state.value.copy(audioLevel = norm)
            }
            override fun onBufferReceived(buffer: ByteArray?) = Unit
            override fun onEndOfSpeech() = Unit
            override fun onError(error: Int) {
                val partial = latestPartialText.trim()
                latestPartialText = ""
                if (holdFingerDown && _state.value.isHoldToTalk &&
                    (error == SpeechRecognizer.ERROR_NO_MATCH || error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT)
                ) {
                    if (partial.isNotEmpty()) {
                        accumulatedHoldText = combineHoldTranscript(partial)
                    }
                    val restartIntent = OemSpeechHelper.buildRecognizerIntent(appContext, settings.locale.key, OemSpeechHelper.detectBrand())
                    runCatching { speechRecognizer?.startListening(restartIntent) }
                    return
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
                val best = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()?.trim()
                    ?: latestPartialText.trim()
                latestPartialText = ""
                if (holdFingerDown && _state.value.isHoldToTalk) {
                    if (best.isNotEmpty()) {
                        accumulatedHoldText = combineHoldTranscript(best)
                    }
                    val restartIntent = OemSpeechHelper.buildRecognizerIntent(appContext, settings.locale.key, OemSpeechHelper.detectBrand())
                    runCatching { speechRecognizer?.startListening(restartIntent) }.onFailure {
                        cleanupRecognizer()
                    }
                    return
                }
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
                val p = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull()?.trim()
                if (!p.isNullOrEmpty()) latestPartialText = p
            }
            override fun onEvent(eventType: Int, params: Bundle?) = Unit
        })
        val intent = OemSpeechHelper.buildRecognizerIntent(appContext, settings.locale.key, OemSpeechHelper.detectBrand())
        recognizer.startListening(intent)
    }

    private fun cleanupRecognizer() {
        runCatching {
            speechRecognizer?.cancel()
            speechRecognizer?.destroy()
        }
        speechRecognizer = null
    }

    fun release() {
        scope.cancel()
        cancelRecording()
        stopSpeaking()
        runCatching { nativeTts?.shutdown() }
        nativeTts = null
    }

    companion object {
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
