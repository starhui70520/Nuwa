import AVFoundation
import Foundation
import Speech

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

@MainActor
final class SpeechMeterStore: ObservableObject {
    @Published var recordingSeconds: Int = 0
    @Published var audioLevel: Float = 0.0
}

private final class CloudAudioCaptureState: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Int16] = []
    private var lastMeterUptime: TimeInterval = 0

    func append(_ chunk: [Int16], now: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        samples.append(contentsOf: chunk)
        if now - lastMeterUptime >= 0.065 {
            lastMeterUptime = now
            return true
        }
        return false
    }

    func shouldPublishMeter(now: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if now - lastMeterUptime >= 0.065 {
            lastMeterUptime = now
            return true
        }
        return false
    }

    func drainSamples() -> [Int16] {
        lock.lock()
        defer { lock.unlock() }
        let out = samples
        samples.removeAll(keepingCapacity: false)
        lastMeterUptime = 0
        return out
    }

    func reset() {
        lock.lock()
        samples.removeAll(keepingCapacity: false)
        lastMeterUptime = 0
        lock.unlock()
    }
}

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
    private let cloudCapture = CloudAudioCaptureState()
    private var usingCloudAsr = false
    private var onCloudTranscript: (@MainActor (String) -> Void)?
    private var cloudSecret: String = ""
    private var cloudBaseUrl: String = ""
    private var latestNativeHoldPartial: String = ""
    private var holdFingerDown = false
    private var holdReleasedEarly = false
    private var holdCancelEarly = false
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
                    if self.isRecording {
                        self.finishRecording()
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

    func toggleSpeak(messageId: UUID, text: String, settings: SettingsStore) {
        if isSpeaking && speakingMessageId == messageId {
            stopSpeaking()
            return
        }
        stopSpeaking()
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        let preferCloud = settings.speechEngine == .cloud
            || (settings.speechEngine == .auto && !settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && settings.isDeepSeekOfficial)

        if preferCloud && !settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            speakCloud(messageId: messageId, text: cleaned, settings: settings)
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

    static func stripMarkdownForTts(_ raw: String) -> String {
        var s = raw
        for (regex, replacement) in ttsCleanupRules {
            let range = NSRange(s.startIndex..., in: s)
            s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: replacement)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func speakCloud(messageId: UUID, text: String, settings: SettingsStore) {
        speechGeneration &+= 1
        let gen = speechGeneration
        speakingMessageId = messageId
        isSpeaking = true
        let key = settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = AIClient.normalizeOrigin(settings.isUsingRankAIFree ? settings.apiBaseUrl : settings.effectiveBaseUrl)
        let voiceId = settings.ttsVoice.rawValue

        ttsTask = Task {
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

    func startHoldRecording(settings: SettingsStore, onFinalTranscript: @escaping @MainActor (String) -> Void) {
        guard !isRecording && !isStartingRecording && !isTranscribing else { return }
        holdFinalizeWorkItem?.cancel()
        holdFinalizeWorkItem = nil
        latestNativeHoldPartial = ""
        holdFingerDown = true
        holdReleasedEarly = false
        holdCancelEarly = false
        isHoldToTalk = true
        isHoldCanceling = false
        Task {
            await startRecording(settings: settings, onTranscript: onFinalTranscript)
        }
    }

    func setHoldCanceling(_ canceling: Bool) {
        guard isHoldToTalk else { return }
        if isStartingRecording {
            holdCancelEarly = canceling
        }
        if isHoldCanceling != canceling {
            isHoldCanceling = canceling
        }
    }

    func releaseHoldRecording() {
        guard isHoldToTalk else { return }
        holdFingerDown = false
        if isStartingRecording {
            holdReleasedEarly = true
            return
        }
        if isHoldCanceling {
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
        guard !isStartingRecording && !isRecording else { return }
        isStartingRecording = true
        defer { isStartingRecording = false }
        errorMessage = nil
        let hasDeepSeekKey = !settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && settings.isDeepSeekOfficial
        let canCloud = settings.speechEngine == .cloud && !settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (settings.speechEngine == .auto && hasDeepSeekKey)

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
            guard authStatus == .authorized else {
                holdFingerDown = false
                holdReleasedEarly = false
                holdCancelEarly = false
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
        guard micGranted else {
            holdFingerDown = false
            holdReleasedEarly = false
            holdCancelEarly = false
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
            holdReleasedEarly = false
            holdCancelEarly = false
            isHoldToTalk = false
            isHoldCanceling = false
            errorMessage = settings.locale == .enUS
                ? "Voice permission granted — hold again to speak"
                : "语音权限已开启，请重新按住说话"
            return
        }

        if holdReleasedEarly {
            holdFingerDown = false
            holdReleasedEarly = false
            holdCancelEarly = false
            isHoldToTalk = false
            isHoldCanceling = false
            return
        }

        stopSpeaking()
        let savedHoldCancel = holdCancelEarly
        cancelRecording()
        isHoldToTalk = true
        isHoldCanceling = savedHoldCancel
        holdFingerDown = true

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            usingCloudAsr = canCloud
            cloudCapture.reset()
            onCloudTranscript = onTranscript
            cloudSecret = settings.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            cloudBaseUrl = settings.isUsingRankAIFree ? settings.apiBaseUrl : settings.effectiveBaseUrl

            let inputNode = audioEngine.inputNode
            if tapInstalled {
                inputNode.removeTap(onBus: 0)
                tapInstalled = false
            } else {
                inputNode.removeTap(onBus: 0)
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
                        guard let self, abs(self.meter.audioLevel - level) >= 0.02 else { return }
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
                        guard let self, abs(self.meter.audioLevel - level) >= 0.02 else { return }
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
                            guard let self else { return }
                            self.latestNativeHoldPartial = transcript
                            if isFinal && !self.holdFingerDown && self.isTranscribing {
                                self.completeNativeHoldTranscription(callback: onTranscript)
                            }
                        }
                    }
                    if error != nil || (result?.isFinal ?? false) {
                        Task { @MainActor [weak self] in
                            guard let self else { return }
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
            isRecording = true
            if holdReleasedEarly {
                holdReleasedEarly = false
                if holdCancelEarly {
                    cancelRecording()
                } else {
                    finishRecording()
                }
                return
            }
            meter.recordingSeconds = 0
            recordTimer?.invalidate()
            recordTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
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

    func finishRecording() {
        holdFingerDown = false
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
                    guard let self, self.isTranscribing else { return }
                    self.completeNativeHoldTranscription(callback: callback)
                }
            }
            holdFinalizeWorkItem?.cancel()
            holdFinalizeWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
            return
        }

        cleanupAudioEngine()

        if wasCloud && !samples.isEmpty {
            let wav = Self.encodeWav(samples: samples, sampleRate: max(sampleRate, 8000))
            isTranscribing = true
            Task {
                defer {
                    isTranscribing = false
                    isHoldToTalk = false
                    isHoldCanceling = false
                }
                do {
                    let text = try await uploadCloudASR(wavData: wav)
                    if !text.isEmpty {
                        callback?(text)
                    } else if wasHold {
                        errorMessage = "未检测到清晰语音"
                    }
                } catch {
                    errorMessage = "语音识别失败：\(error.localizedDescription)"
                }
            }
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

    func cancelRecording() {
        holdFinalizeWorkItem?.cancel()
        holdFinalizeWorkItem = nil
        holdFingerDown = false
        holdReleasedEarly = false
        holdCancelEarly = false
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

    private func uploadCloudASR(wavData: Data) async throws -> String {
        let origin = AIClient.normalizeOrigin(cloudBaseUrl)
        guard let primaryURL = URL(string: "\(origin)/v1/tools/asr") else {
            throw AIClientError.invalidURL
        }
        let (data, statusCode) = try await postMultipartASR(url: primaryURL, wavData: wavData, model: nil)
        if (200...299).contains(statusCode) {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let text = obj["text"] as? String {
                return text
            }
            throw AIClientError.decodingError
        }
        // Fallback to standard OpenAI Whisper `/v1/audio/transcriptions` when gateway returns 404/405 (1:1 Android parity)
        if statusCode == 404 || statusCode == 405 {
            let trimmedBase = cloudBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let whisperPath = trimmedBase.lowercased().hasSuffix("/v1")
                ? "\(trimmedBase)/audio/transcriptions"
                : "\(origin)/v1/audio/transcriptions"
            if let whisperURL = URL(string: whisperPath) {
                let (wData, wStatus) = try await postMultipartASR(url: whisperURL, wavData: wavData, model: "whisper-1")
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

    private func postMultipartASR(url: URL, wavData: Data, model: String?) async throws -> (Data, Int) {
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
        request.setValue("Bearer \(cloudSecret)", forHTTPHeaderField: "Authorization")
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
