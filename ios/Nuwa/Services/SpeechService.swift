import AVFoundation
import Foundation
import Speech

/// 模块职责：统一驱动 iOS 客户端的“按住说话（Hold-to-Talk）”双引擎语音输入（本地 `SFSpeechRecognizer` + 云端 `/v1/tools/asr` 及 OpenAI Whisper `/v1/audio/transcriptions` 自动回退）与消息朗读（本地 `AVSpeechSynthesizer` + 云端 24kHz PCM `/v1/tools/tts`）。
/// 调用链与依赖：上游由 `ChatView`、`ChatComposerView`、`HoldToTalkAuroraView`、`ChatTimeline` 及 `SettingsView` 调用；下游依赖系统 `AVFoundation` / `Speech` 框架、`SettingsStore`、`SpeechRoute`、`CloudAudioCaptureState`、`SpeechTranscription` 与 `AIClient`。
/// 核心约束：
/// 1. 高频渲染隔离：15Hz 麦克风音量电平与 1Hz 录音秒数独立发布在子对象 `SpeechMeterStore`（`meter`）上，避免高频变化触发顶栏、输入栏或消息列表整树重绘。
/// 2. 硬件总线与中断防护：调用 `inputNode.installTap` 前必须校验 `sampleRate > 0 && channelCount > 0`，防止电话/Siri/蓝牙切换期间 `0 Hz / 0 ch` 触发不可捕获的 Objective-C `NSException` 崩溃；监听音频中断与 `mediaServicesWereReset` 自动停机重建引擎。
/// 3. 首次授权防卡死：若本次按住触发了系统麦克风或语音识别权限弹窗，长按触摸序列已被系统打断，授权通过后必须终止本次录音并提示用户重新按住说话，绝不进入无法松手的粘滞录音态。

/// 自动管理音频通知观察者生命周期的线程安全容器。
private final class AudioNotificationObserverBag: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []

    func store(_ newTokens: [NSObjectProtocol]) {
        lock.lock()
        tokens.append(contentsOf: newTokens)
        lock.unlock()
    }

    deinit {
        lock.lock()
        let current = tokens
        tokens.removeAll()
        lock.unlock()
        for token in current {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

/// 独立的高频录音计时与实时音量电平可观察状态源，仅由极光录音浮层订阅以隔离主聊天界面重绘。
@MainActor
final class SpeechMeterStore: ObservableObject {
    @Published var recordingSeconds: Int = 0
    @Published var audioLevel: Float = 0.0
}

/// 语音朗读（TTS）与按住说话（ASR）双引擎主线程服务。
@MainActor
final class SpeechService: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var isRecording = false
    @Published var isTranscribing = false
    @Published var isHoldToTalk = false
    @Published var isHoldCanceling = false
    @Published var isSpeaking = false
    @Published var speakingMessageId: UUID?
    @Published var errorMessage: String?

    /// Dedicated isolated audio meter store so 15Hz mic level & 1Hz timer updates
    /// NEVER re-render ChatHeaderView, ChatComposerView controls, or visible timeline cells!
    let meter = SpeechMeterStore()

    private let synthesizer = AVSpeechSynthesizer()
    private var audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var recordTimer: Timer?
    private var ttsTask: Task<Void, Never>?
    private var pcmEngine: AVAudioEngine?
    private var pcmPlayerNode: AVAudioPlayerNode?
    private var speechGeneration: UInt64 = 0
    private weak var activeUtterance: AVSpeechUtterance?
    private var isStartingRecording = false
    private var tapInstalled = false
    private var capturedSampleRate: Int = 16000
    private let audioObserverBag = AudioNotificationObserverBag()

    // For cloud ASR fallback (records mono PCM WAV off main thread)
    private var cloudCapture = CloudAudioCaptureState()
    private var usingCloudAsr = false
    private var onCloudTranscript: (@MainActor (String) -> Void)?
    private let transcription = SpeechTranscription()
    private var recordingGeneration: UUID { transcription.generation }
    private var cloudRoute: SpeechRoute?
    private var startTask: Task<Void, Never>?
    private var latestNativeHoldPartial: String = ""
    private var holdFingerDown = false
    private var holdFinalizeWorkItem: DispatchWorkItem?

    override init() {
        super.init()
        synthesizer.delegate = self
        registerAudioSessionObservers()
    }

    private func registerAudioSessionObservers() {
        let nc = NotificationCenter.default
        let interruptionToken = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self else { return }
                if rawType == AVAudioSession.InterruptionType.began.rawValue {
                    if self.isRecording || self.isStartingRecording {
                        self.cancelRecording()
                    }
                    if self.isSpeaking {
                        self.stopSpeaking()
                    }
                }
            }
        }
        let resetToken = nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stopSpeaking()
                self.cancelRecording()
                self.audioEngine = AVAudioEngine()
            }
        }
        audioObserverBag.store([interruptionToken, resetToken])
    }

    private func deactivateAudioSessionIfIdle() {
        guard !isSpeaking && !isRecording && !isStartingRecording else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Read Aloud (Native + Cloud DeepSeek TTS /v1/tools/tts)

    /// 切换指定消息的朗读状态：正在朗读同一条消息时立即停止，否则优先尝试云端 TTS 路由（失败自动无感回退本地系统朗读）。
    func toggleSpeak(messageId: UUID, text: String, settings: SettingsStore) {
        if isSpeaking && speakingMessageId == messageId {
            stopSpeaking()
            return
        }
        stopSpeaking()
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        if let route = settings.speechRoute {
            speakCloud(messageId: messageId, text: cleaned, settings: settings, route: route)
        } else {
            speakNative(messageId: messageId, text: cleaned, voiceOption: settings.ttsVoice)
        }
    }

    private func speakNative(messageId: UUID, text: String, voiceOption: TtsVoiceOption) {
        let spokenText = Self.stripMarkdownForTts(text)
        guard !spokenText.isEmpty else {
            stopSpeaking()
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try session.setActive(true)
        } catch {}

        let chunks = Self.chunkTextForTts(spokenText, maxLen: 1800)
        guard !chunks.isEmpty else {
            stopSpeaking()
            return
        }
        let hasChinese = spokenText.range(of: "\\p{Han}", options: .regularExpression) != nil
        let lang = hasChinese ? "zh-CN" : "en-US"
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix(hasChinese ? "zh" : "en") }
        let chosenVoice: AVSpeechSynthesisVoice? = {
            if voiceOption == .tide, let male = voices.first(where: { $0.gender == .male }) {
                return male
            } else if voiceOption == .stella, let female = voices.first(where: { $0.gender == .female }) {
                return female
            } else {
                return AVSpeechSynthesisVoice(language: lang)
            }
        }()

        let utterances: [AVSpeechUtterance] = chunks.map { piece in
            let u = AVSpeechUtterance(string: piece)
            u.voice = chosenVoice
            u.rate = AVSpeechUtteranceDefaultSpeechRate
            return u
        }
        speechGeneration &+= 1
        activeUtterance = utterances.last
        speakingMessageId = messageId
        isSpeaking = true
        for u in utterances {
            synthesizer.speak(u)
        }
    }

    private static func chunkTextForTts(_ text: String, maxLen: Int) -> [String] {
        guard text.count > maxLen else { return [text] }
        let separators: Set<Character> = ["。", "！", "？", "；", ".", "!", "?", "\n"]
        var result: [String] = []
        var remaining = Substring(text)
        while !remaining.isEmpty {
            if remaining.count <= maxLen {
                let tail = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { result.append(tail) }
                break
            }
            let windowEnd = remaining.index(remaining.startIndex, offsetBy: maxLen)
            let window = remaining[..<windowEnd]
            let splitIndex: Substring.Index
            if let lastPunct = window.lastIndex(where: { separators.contains($0) }),
               remaining.distance(from: remaining.startIndex, to: lastPunct) >= maxLen / 4 {
                splitIndex = remaining.index(after: lastPunct)
            } else {
                splitIndex = windowEnd
            }
            let chunk = remaining[..<splitIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty { result.append(chunk) }
            remaining = remaining[splitIndex...]
        }
        return result
    }

    private static let ttsCleanupRules: [(NSRegularExpression, String)] = [
        ("```[\\s\\S]*?```", " "),
        ("\\[citation:\\d+\\]", ""),
        ("!\\[([^\\]]*)\\]\\([^)]*\\)", "$1"),
        ("\\[([^\\]]+)\\]\\([^)]*\\)", "$1"),
        ("`([^`]*)`", "$1"),
        ("(?m)^\\s{0,3}#{1,6}\\s+", ""),
        ("(?m)^\\s{0,3}>\\s?", ""),
        ("(?m)^\\s*[-*+]\\s+", ""),
        ("(?m)^\\s*\\d+\\.\\s+", ""),
        ("[*_~]+", ""),
        ("\\s+", " "),
    ].compactMap { pattern, replacement in
        (try? NSRegularExpression(pattern: pattern)).map { ($0, replacement) }
    }

    /// 剥离 Markdown 代码块、引用角标、链接与标题排版符号，生成适合自然朗读的纯文本。
    static func stripMarkdownForTts(_ raw: String) -> String {
        var s = raw
        for (regex, replacement) in ttsCleanupRules {
            let range = NSRange(s.startIndex..., in: s)
            s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: replacement)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func speakCloud(messageId: UUID, text: String, settings: SettingsStore, route: SpeechRoute) {
        speechGeneration &+= 1
        let gen = speechGeneration
        speakingMessageId = messageId
        isSpeaking = true
        let key = route.secret
        let origin = AIClient.normalizeOrigin(route.baseURL)
        let voiceId = settings.ttsVoice.rawValue

        ttsTask = Task {
            guard !Task.isCancelled, settings.speechRoute == route else {
                guard speechGeneration == gen else { return }
                isSpeaking = false
                if speakingMessageId == messageId { speakingMessageId = nil }
                return
            }
            guard let url = URL(string: "\(origin)/v1/tools/tts") else {
                guard self.speechGeneration == gen else { return }
                speakNative(messageId: messageId, text: text, voiceOption: settings.ttsVoice)
                return
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 30
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: [
                "text": text,
                "voice_id": voiceId,
                "format": "pcm",
                "filter_markdown": true,
            ])

            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                try Task.checkCancellation()
                guard self.speechGeneration == gen else { return }
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
                    speakNative(messageId: messageId, text: text, voiceOption: settings.ttsVoice)
                    return
                }
                playPCM24kHz(data: data, generation: gen)
            } catch is CancellationError {
                if self.speechGeneration == gen {
                    stopSpeaking()
                }
            } catch {
                if self.speechGeneration == gen {
                    speakNative(messageId: messageId, text: text, voiceOption: settings.ttsVoice)
                }
            }
        }
    }

    private func playPCM24kHz(data: Data, generation: UInt64) {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try session.setActive(true)

            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            engine.attach(player)

            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true) else {
                stopSpeaking()
                return
            }
            engine.connect(player, to: engine.mainMixerNode, format: format)
            try engine.start()

            let frameCount = UInt32(data.count / 2)
            guard frameCount > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
                stopSpeaking()
                return
            }
            buffer.frameLength = frameCount
            data.withUnsafeBytes { raw in
                if let src = raw.bindMemory(to: Int16.self).baseAddress,
                   let dst = buffer.int16ChannelData?[0] {
                    dst.update(from: src, count: Int(frameCount))
                }
            }

            pcmEngine = engine
            pcmPlayerNode = player
            player.scheduleBuffer(buffer) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.speechGeneration == generation else { return }
                    self.stopSpeaking()
                }
            }
            player.play()
        } catch {
            if speechGeneration == generation {
                stopSpeaking()
            }
        }
    }

    /// 立即停止所有云端/本地朗读任务、释放 PCM 播放引擎并在录音亦空闲时归还系统 `AVAudioSession`。
    func stopSpeaking() {
        speechGeneration &+= 1
        activeUtterance = nil
        ttsTask?.cancel()
        ttsTask = nil
        pcmPlayerNode?.stop()
        pcmEngine?.stop()
        pcmPlayerNode = nil
        pcmEngine = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
        speakingMessageId = nil
        deactivateAudioSessionIfIdle()
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.activeUtterance === utterance else { return }
            self.activeUtterance = nil
            self.isSpeaking = false
            self.speakingMessageId = nil
            self.deactivateAudioSessionIfIdle()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.activeUtterance === utterance else { return }
            self.activeUtterance = nil
            self.isSpeaking = false
            self.speakingMessageId = nil
            self.deactivateAudioSessionIfIdle()
        }
    }

    // MARK: - Voice Recording (Hold-to-Talk: Native SFSpeechRecognizer + Cloud ASR + Live Metering)

    /// 按下“按住说话”时启动异步权限检查与音频采集流程，绑定当前录音代数与服务商凭据代数。
    func startHoldRecording(settings: SettingsStore, onFinalTranscript: @escaping @MainActor (String) -> Void) {
        guard !isRecording && !isStartingRecording && !isTranscribing else { return }
        cancelRecording()
        holdFingerDown = true
        isHoldToTalk = true
        isStartingRecording = true
        let generation = recordingGeneration
        let provider = settings.providerGeneration
        startTask = Task { [weak self] in
            guard let self, self.recordingGeneration == generation else { return }
            defer {
                if self.recordingGeneration == generation {
                    self.isStartingRecording = false
                    self.startTask = nil
                }
            }
            guard self.holdFingerDown, provider == settings.providerGeneration else {
                self.cancelRecording()
                return
            }
            await self.startRecording(settings: settings, onTranscript: onFinalTranscript)
        }
    }

    /// 更新手指上滑取消手势状态（用于在极光浮层实时反馈“松开取消”视觉提示）。
    func setHoldCanceling(_ canceling: Bool) {
        guard isHoldToTalk else { return }
        if isHoldCanceling != canceling {
            isHoldCanceling = canceling
        }
    }

    /// 手指松开“按住说话”时的结算入口：处于启动中或上滑取消态则直接放弃录音，已进入录音态则提交收尾转写。
    func releaseHoldRecording() {
        guard isHoldToTalk else { return }
        holdFingerDown = false
        if isStartingRecording || isHoldCanceling {
            cancelRecording()
            return
        }
        if isRecording {
            finishRecording()
        } else if !isTranscribing {
            isHoldToTalk = false
            isHoldCanceling = false
        }
    }

    private func startRecording(
        settings: SettingsStore,
        onTranscript: @escaping @MainActor (String) -> Void
    ) async {
        errorMessage = nil
        let requested = recordingGeneration
        let route = settings.speechRoute
        let canCloud = route != nil

        let speechWasAuthorized = canCloud || SFSpeechRecognizer.authorizationStatus() == .authorized
        let micWasAuthorized: Bool = {
            if #available(iOS 17.0, *) {
                return AVAudioApplication.shared.recordPermission == .granted
            } else {
                return AVAudioSession.sharedInstance().recordPermission == .granted
            }
        }()
        let neededPermissionPrompt = !speechWasAuthorized || !micWasAuthorized

        if !canCloud {
            let authStatus = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status)
                }
            }
            guard requested == recordingGeneration, holdFingerDown else { return }
            guard authStatus == .authorized else {
                holdFingerDown = false
                isHoldToTalk = false
                isHoldCanceling = false
                errorMessage = settings.locale == .enUS
                    ? "Please enable Speech Recognition in Settings."
                    : "请在系统设置中开启语音识别权限。"
                return
            }
        }

        let micGranted: Bool
        if #available(iOS 17.0, *) {
            micGranted = await AVAudioApplication.requestRecordPermission()
        } else {
            micGranted = await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { allowed in
                    continuation.resume(returning: allowed)
                }
            }
        }
        guard requested == recordingGeneration, holdFingerDown else { return }
        guard settings.speechRoute == route else {
            cancelRecording()
            return
        }
        guard micGranted else {
            holdFingerDown = false
            isHoldToTalk = false
            isHoldCanceling = false
            errorMessage = settings.locale == .enUS
                ? "Please enable Microphone permission in Settings."
                : "请在系统设置中开启麦克风权限。"
            return
        }

        // First-time system permission dialogs interrupt the long-press touch sequence —
        // never auto-start a stuck recording after permission is granted; ask user to hold again.
        if neededPermissionPrompt {
            holdFingerDown = false
            isHoldToTalk = false
            isHoldCanceling = false
            errorMessage = settings.locale == .enUS
                ? "Voice permission granted — hold again to speak"
                : "语音权限已开启，请重新按住说话"
            return
        }

        stopSpeaking()
        let generation = recordingGeneration

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            usingCloudAsr = canCloud
            cloudCapture = CloudAudioCaptureState()
            onCloudTranscript = onTranscript
            cloudRoute = route

            let inputNode = audioEngine.inputNode
            if tapInstalled {
                inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
            let recordingFormat = inputNode.outputFormat(forBus: 0)
            // Validate hardware bus format before `installTap` — `0 Hz / 0 ch` during call/Siri/Bluetooth
            // route transitions otherwise throws an uncatchable Objective-C `NSException` crash!
            guard recordingFormat.sampleRate > 0, recordingFormat.channelCount > 0 else {
                throw NSError(
                    domain: "NuwaSpeech",
                    code: -10,
                    userInfo: [NSLocalizedDescriptionKey: "音频输入设备暂不可用，请检查通话或蓝牙耳机状态后重试"]
                )
            }
            let rawRate = Int(recordingFormat.sampleRate)
            let decimation = rawRate >= 44100 ? 3 : (rawRate >= 32000 ? 2 : 1)
            capturedSampleRate = max(8000, rawRate / decimation)
            let capture = cloudCapture

            if canCloud {
                inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
                    let samples = Self.extractInt16Samples(buffer, strideStep: decimation)
                    let now = ProcessInfo.processInfo.systemUptime
                    guard capture.append(samples, now: now) else { return }
                    let level = Self.computeRMS(buffer)
                    Task { @MainActor [weak self] in
                        guard let self, self.recordingGeneration == generation, self.isRecording,
                              abs(self.meter.audioLevel - level) >= 0.02 else { return }
                        self.meter.audioLevel = level
                    }
                }
                tapInstalled = true
            } else {
                let request = SFSpeechAudioBufferRecognitionRequest()
                request.shouldReportPartialResults = true
                recognitionRequest = request

                inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
                    request.append(buffer)
                    let now = ProcessInfo.processInfo.systemUptime
                    guard capture.shouldPublishMeter(now: now) else { return }
                    let level = Self.computeRMS(buffer)
                    Task { @MainActor [weak self] in
                        guard let self, self.recordingGeneration == generation, self.isRecording,
                              abs(self.meter.audioLevel - level) >= 0.02 else { return }
                        self.meter.audioLevel = level
                    }
                }
                tapInstalled = true

                let recognizerLocale = settings.locale == .enUS ? Locale(identifier: "en-US") : Locale(identifier: "zh-CN")
                speechRecognizer = SFSpeechRecognizer(locale: recognizerLocale)
                recognitionTask = speechRecognizer?.recognitionTask(with: request) { [weak self] result, error in
                    if let result {
                        let transcript = result.bestTranscription.formattedString
                        let isFinal = result.isFinal
                        Task { @MainActor [weak self] in
                            guard let self, self.recordingGeneration == generation else { return }
                            self.latestNativeHoldPartial = transcript
                            if isFinal && !self.holdFingerDown && self.isTranscribing {
                                self.completeNativeHoldTranscription(callback: onTranscript)
                            }
                        }
                    }
                    if error != nil || (result?.isFinal ?? false) {
                        Task { @MainActor [weak self] in
                            guard let self, self.recordingGeneration == generation else { return }
                            if !self.holdFingerDown && self.isTranscribing {
                                self.completeNativeHoldTranscription(callback: onTranscript)
                            } else if !self.holdFingerDown {
                                self.cleanupAudioEngine()
                                self.isHoldToTalk = false
                                self.isHoldCanceling = false
                            }
                        }
                    }
                }
            }

            audioEngine.prepare()
            try audioEngine.start()
            meter.recordingSeconds = 0
            isRecording = true
            recordTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    guard self.recordingGeneration == generation else { return }
                    self.meter.recordingSeconds += 1
                    if self.meter.recordingSeconds >= 120 {
                        self.finishRecording()
                    }
                }
            }
        } catch {
            errorMessage = "无法启动语音输入：\(error.localizedDescription)"
            cancelRecording()
        }
    }

    /// 结束当前录音并提交识别：本地模式等待最多 0.65s 冲刷尾词，云端模式将采集的 PCM 封装为 16-bit WAV 上传转写。
    func finishRecording() {
        guard isRecording else { return }
        guard !isHoldCanceling else { cancelRecording(); return }
        holdFingerDown = false
        let generation = recordingGeneration
        let wasCloud = usingCloudAsr
        let wasHold = isHoldToTalk
        let samples = cloudCapture.drainSamples()
        let sampleRate = capturedSampleRate
        let callback = onCloudTranscript

        if wasHold && !wasCloud {
            // Stop mic capture and transition to "识别中" briefly while SFSpeechRecognizer flushes final tokens
            recordTimer?.invalidate()
            recordTimer = nil
            if audioEngine.isRunning {
                audioEngine.stop()
            }
            if tapInstalled {
                audioEngine.inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
            recognitionRequest?.endAudio()
            isRecording = false
            meter.audioLevel = 0
            isTranscribing = true

            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.recordingGeneration == generation, self.isTranscribing else { return }
                    self.completeNativeHoldTranscription(callback: callback)
                }
            }
            holdFinalizeWorkItem?.cancel()
            holdFinalizeWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
            return
        }

        cleanupAudioEngine()

        if wasCloud, let route = cloudRoute, !samples.isEmpty {
            cloudRoute = nil
            let wav = Self.encodeWav(samples: samples, sampleRate: max(sampleRate, 8000))
            isTranscribing = true
            transcription.start(perform: { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.uploadCloudASR(wavData: wav, route: route)
            }, deliver: { [weak self] result in
                guard let self else { return }
                self.isTranscribing = false
                self.isHoldToTalk = false
                self.isHoldCanceling = false
                self.onCloudTranscript = nil
                switch result {
                case .success(let text):
                    if !text.isEmpty {
                        callback?(text)
                    } else if wasHold {
                        self.errorMessage = "未检测到清晰语音"
                    }
                case .failure(let error):
                    self.errorMessage = "语音识别失败：\(error.localizedDescription)"
                }
            })
        } else if wasHold {
            isHoldToTalk = false
            isHoldCanceling = false
        }
    }

    private func completeNativeHoldTranscription(callback: (@MainActor (String) -> Void)?) {
        holdFinalizeWorkItem?.cancel()
        holdFinalizeWorkItem = nil
        let finalText = latestNativeHoldPartial.trimmingCharacters(in: .whitespacesAndNewlines)
        latestNativeHoldPartial = ""
        recognitionTask?.cancel()
        cleanupAudioEngine()
        isTranscribing = false
        isHoldToTalk = false
        isHoldCanceling = false
        if !finalText.isEmpty {
            callback?(finalText)
        } else {
            errorMessage = "未检测到清晰语音"
        }
    }

    /// 取消在途启动、录音或云端转写任务，清理音频 Tap 与缓冲区并复位全部按住说话 UI 状态。
    func cancelRecording() {
        transcription.cancel()
        startTask?.cancel()
        startTask = nil
        isStartingRecording = false
        cloudRoute = nil
        onCloudTranscript = nil
        holdFinalizeWorkItem?.cancel()
        holdFinalizeWorkItem = nil
        holdFingerDown = false
        latestNativeHoldPartial = ""
        recognitionTask?.cancel()
        cleanupAudioEngine()
        cloudCapture.reset()
        isTranscribing = false
        isHoldToTalk = false
        isHoldCanceling = false
    }

    private func cleanupAudioEngine() {
        recordTimer?.invalidate()
        recordTimer = nil
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        // Always remove tap even if iOS externally stopped `audioEngine` during an interruption!
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask = nil
        isRecording = false
        meter.audioLevel = 0
        deactivateAudioSessionIfIdle()
    }

    private func uploadCloudASR(wavData: Data, route: SpeechRoute) async throws -> String {
        let origin = AIClient.normalizeOrigin(route.baseURL)
        guard let primaryURL = URL(string: "\(origin)/v1/tools/asr") else {
            throw AIClientError.invalidURL
        }
        let (data, statusCode) = try await postMultipartASR(url: primaryURL, wavData: wavData, model: nil, secret: route.secret)
        if (200...299).contains(statusCode) {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let text = obj["text"] as? String {
                return text
            }
            throw AIClientError.decodingError
        }
        // Fallback to standard OpenAI Whisper `/v1/audio/transcriptions` when gateway returns 404/405 (1:1 Android parity)
        if statusCode == 404 || statusCode == 405 {
            let trimmedBase = route.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let whisperPath = trimmedBase.lowercased().hasSuffix("/v1")
                ? "\(trimmedBase)/audio/transcriptions"
                : "\(origin)/v1/audio/transcriptions"
            if let whisperURL = URL(string: whisperPath) {
                let (wData, wStatus) = try await postMultipartASR(url: whisperURL, wavData: wavData, model: "whisper-1", secret: route.secret)
                guard (200...299).contains(wStatus) else {
                    throw AIClientError.httpError(wStatus, "云端识别不可用")
                }
                if let obj = try? JSONSerialization.jsonObject(with: wData) as? [String: Any],
                   let text = obj["text"] as? String {
                    return text
                }
                throw AIClientError.decodingError
            }
        }
        throw AIClientError.httpError(statusCode, "云端识别不可用")
    }

    private func postMultipartASR(url: URL, wavData: Data, model: String?, secret: String) async throws -> (Data, Int) {
        try Task.checkCancellation()
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        if let model {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"model\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(model)\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"recording.wav\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wavData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }

    private static func computeRMS(_ buffer: AVAudioPCMBuffer) -> Float {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0 }
        if let data = buffer.floatChannelData?[0] {
            var sum: Float = 0
            for i in 0..<frameCount {
                let v = data[i]
                sum += v * v
            }
            let rms = sqrt(sum / Float(frameCount))
            return min(1.0, max(0.0, rms * 6.0))
        }
        if let int16Data = buffer.int16ChannelData?[0] {
            var sum: Float = 0
            let scale = 1.0 / Float(Int16.max)
            for i in 0..<frameCount {
                let v = Float(int16Data[i]) * scale
                sum += v * v
            }
            let rms = sqrt(sum / Float(frameCount))
            return min(1.0, max(0.0, rms * 6.0))
        }
        return 0
    }

    private static func extractInt16Samples(_ buffer: AVAudioPCMBuffer, strideStep: Int = 1) -> [Int16] {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return [] }
        let step = max(1, strideStep)
        var out = [Int16]()
        out.reserveCapacity((count + step - 1) / step)
        if let data = buffer.floatChannelData?[0] {
            for i in stride(from: 0, to: count, by: step) {
                let clamped = max(-1.0, min(1.0, data[i]))
                out.append(Int16(clamped * Float(Int16.max)))
            }
            return out
        }
        if let int16Data = buffer.int16ChannelData?[0] {
            for i in stride(from: 0, to: count, by: step) {
                out.append(int16Data[i])
            }
            return out
        }
        return []
    }

    private static func encodeWav(samples: [Int16], sampleRate: Int) -> Data {
        var data = Data()
        let pcmByteCount = UInt32(samples.count * 2)
        let chunkSize = 36 + pcmByteCount
        let byteRate = UInt32(sampleRate * 2)
        data.append("RIFF".data(using: .ascii)!)
        appendLE(&data, chunkSize)
        data.append("WAVEfmt ".data(using: .ascii)!)
        appendLE(&data, UInt32(16))
        appendLE(&data, UInt16(1))
        appendLE(&data, UInt16(1))
        appendLE(&data, UInt32(sampleRate))
        appendLE(&data, byteRate)
        appendLE(&data, UInt16(2))
        appendLE(&data, UInt16(16))
        data.append("data".data(using: .ascii)!)
        appendLE(&data, pcmByteCount)
        samples.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                data.append(UnsafeBufferPointer(start: base, count: ptr.count))
            }
        }
        return data
    }

    private static func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ val: T) {
        var le = val.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
