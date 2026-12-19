/// 模块职责：Nuwa iOS 端核心 Capacitor 原生桥插件（JS 名称 `"DeepSeekMigration"`），
/// 对齐 Android 端同名插件提供 DeepSeek 开放平台 PKCE 登录、官方历史一键导出与持久化待导入队列消费、
/// 原生语音识别（`SFSpeechRecognizer` + `AVAudioEngine`）、原生语音朗读（`AVSpeechSynthesizer`）、
/// 后台流式回复短时保活（`UIBackgroundTask`）、本地文件导出/系统分享、iCloud Drive 自动备份、
/// 公开分享链接拉取与远程归档下载、以及系统相册最近照片缩略图与原图（含 HEIC 转 JPEG）读取能力。
/// 调用链与依赖：上游由 `SceneDelegate` 注册至 `CapacitorBridge` 并响应前端 `Capacitor.Plugins.DeepSeekMigration` 调用；
/// 下游协调 `PlatformAuthViewController`、`MigrationWebViewController`、`PendingMigrationExports`，并依赖
/// Speech、AVFoundation、Photos、UIKit 与 FileManager ubiquity container。
/// 核心约束：
/// 1. UI 模态弹出、`PendingMigrationExports` 队列读写、`AVSpeechSynthesizer` 与 `WKWebView.evaluateJavaScript` 均在主线程串行执行；
/// 2. 语音识别在模拟器等无有效音频输入硬件（`sampleRate == 0 || channelCount == 0`）时跳过 `installTap`，避免 `AVAudioEngine` 崩溃；
/// 3. 相册原图若为 HEIC/HEIF 格式统一转码为 0.88 质量 JPEG 再回传前端，保证多模型视觉接口兼容；
/// 4. `setStreamKeepAlive` 申请的 `UIBackgroundTask` 必须在到期回调（expirationHandler）与任务结束时成对调用 `endBackgroundTask` 置回 `.invalid`，防止后台超时被系统强杀。
import AVFAudio
import AVFoundation
import Capacitor
import Foundation
import Photos
import Speech
import UIKit

/// iOS 端 DeepSeekMigration 插件：对齐 Android 同名插件的账号授权登录接口。
/// startPlatformAuth 打开内嵌 WKWebView 授权页并直接把 token 作为结果返回；
/// consumePendingPlatformAuth / logoutPlatformAuth 为接口对齐保留。
@objc(DeepSeekMigration)
public class DeepSeekMigrationPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "DeepSeekMigrationPlugin"
    public let jsName = "DeepSeekMigration"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "startPlatformAuth", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "consumePendingPlatformAuth", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "logoutPlatformAuth", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openExportBrowser", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "consumePendingExport", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "clearPendingExport", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "ensureMicrophonePermission", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "startSpeechRecognition", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stopSpeechRecognition", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cancelSpeechRecognition", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "speakText", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "stopSpeaking", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "saveFileToDocuments", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "icloudStatus", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "icloudBackupNow", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "fetchShareContent", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "downloadRemoteFile", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cleanupRemoteFile", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getRecentPhotos", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "readRecentPhoto", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setStreamKeepAlive", returnType: CAPPluginReturnPromise),
    ]

    private var pendingAuthCall: CAPPluginCall?

    // MARK: 原生语音识别（SFSpeechRecognizer + AVAudioEngine，对齐 Android SpeechRecognizer）
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioEngine: AVAudioEngine?
    private var speechCommitted = ""
    private var speechPartial = ""
    private var speechActive = false
    private var pendingStopCall: CAPPluginCall?
    private var lastRmsEmitMs: UInt64 = 0

    // MARK: 原生朗读（AVSpeechSynthesizer，对齐 Android TextToSpeech）
    private var speechSynthesizer: AVSpeechSynthesizer?
    private var activeUtteranceId: String?
    private var utteranceOwners: [ObjectIdentifier: String] = [:]
    private var utteranceChunkCounts: [String: Int] = [:]
    private var streamBackgroundTaskId: UIBackgroundTaskIdentifier = .invalid

    /// 开启或关闭 AI 流式回复期间的防息屏（`isIdleTimerDisabled`）与后台短时延寿任务（`beginBackgroundTask`）。
    @objc func setStreamKeepAlive(_ call: CAPPluginCall) {
        let active = call.getBool("active") ?? false
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                call.resolve()
                return
            }
            UIApplication.shared.isIdleTimerDisabled = active
            if active {
                if self.streamBackgroundTaskId == .invalid {
                    self.streamBackgroundTaskId = UIApplication.shared.beginBackgroundTask(
                        withName: "NuwaStreamReply"
                    ) { [weak self] in
                        DispatchQueue.main.async {
                            guard let self, self.streamBackgroundTaskId != .invalid else { return }
                            let taskId = self.streamBackgroundTaskId
                            self.streamBackgroundTaskId = .invalid
                            UIApplication.shared.endBackgroundTask(taskId)
                        }
                    }
                }
            } else if self.streamBackgroundTaskId != .invalid {
                let taskId = self.streamBackgroundTaskId
                self.streamBackgroundTaskId = .invalid
                UIApplication.shared.endBackgroundTask(taskId)
            }
            call.resolve()
        }
    }

    /// 以全屏模态弹出 `PlatformAuthViewController` 执行 PKCE 授权，直接将换取的 `{ token, accountLabel }` 通过 Promise 返回前端。
    @objc func startPlatformAuth(_ call: CAPPluginCall) {
        if pendingAuthCall != nil {
            call.reject("AUTH_IN_PROGRESS")
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let presenter = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow }?.rootViewController
            guard let presenter else {
                call.reject("NO_PRESENTER")
                return
            }
            let authVC = PlatformAuthViewController()
            authVC.modalPresentationStyle = .fullScreen
            authVC.onResult = { token, label, error in
                self.pendingAuthCall = nil
                if let token, !token.isEmpty {
                    call.resolve(["token": token, "accountLabel": label ?? "DeepSeek API 账号"])
                } else if let error {
                    call.reject(error)
                } else {
                    call.resolve()
                }
            }
            self.pendingAuthCall = call
            presenter.present(authVC, animated: true)
        }
    }

    /// iOS 通过 promise 直接返回 token，无 pending 态可消费。
    @objc func consumePendingPlatformAuth(_ call: CAPPluginCall) {
        call.resolve(["hasPending": false])
    }

    /// 拉取 DeepSeek 公开分享链接的会话 JSON（绕过 WebView 跨域限制）。
    @objc func fetchShareContent(_ call: CAPPluginCall) {
        let shareId = (call.getString("shareId") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        guard shareId.count >= 4, shareId.count <= 64, shareId.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              let url = URL(string: "https://chat.deepseek.com/api/v0/share/content?share_id=\(shareId)") else {
            call.reject("INVALID_SHARE_ID")
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                call.reject("FETCH_SHARE_FAILED: \(error.localizedDescription)")
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            call.resolve(["status": status, "body": body])
        }.resume()
    }

    /// 下载远程导出 ZIP 或追踪重定向链接到本地临时文件，返回 {status, filePath, fileName, contentType, finalUrl}。
    @objc func downloadRemoteFile(_ call: CAPPluginCall) {
        let rawUrl = (call.getString("url") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard (rawUrl.hasPrefix("https://") || rawUrl.hasPrefix("http://")),
              let url = URL(string: rawUrl) else {
            call.reject("INVALID_URL")
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        URLSession.shared.downloadTask(with: request) { tempUrl, response, error in
            if let error {
                call.reject("DOWNLOAD_REMOTE_FAILED: \(error.localizedDescription)")
                return
            }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            let finalUrl = response?.url?.absoluteString ?? rawUrl
            let contentType = http?.value(forHTTPHeaderField: "Content-Type") ?? ""
            let fileName = response?.suggestedFilename ?? "deepseek_export.zip"
            let destUrl = FileManager.default.temporaryDirectory.appendingPathComponent(
                "link_import_\(UUID().uuidString).zip"
            )
            try? FileManager.default.removeItem(at: destUrl)
            if let tempUrl {
                do {
                    try FileManager.default.moveItem(at: tempUrl, to: destUrl)
                } catch {
                    call.reject("DOWNLOAD_SAVE_FAILED: \(error.localizedDescription)")
                    return
                }
            }
            call.resolve([
                "status": status,
                "filePath": destUrl.path,
                "fileName": fileName,
                "contentType": contentType,
                "finalUrl": finalUrl,
            ])
        }.resume()
    }

    /// 清理 `downloadRemoteFile` 在系统临时目录下生成的 `link_import_<UUID>.zip` 文件。
    @objc func cleanupRemoteFile(_ call: CAPPluginCall) {
        let rawPath = (call.getString("filePath") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawPath.isEmpty {
            let tempDir = FileManager.default.temporaryDirectory.standardizedFileURL
            let target = URL(fileURLWithPath: rawPath).standardizedFileURL
            let name = target.lastPathComponent
            if target.deletingLastPathComponent() == tempDir,
               name.hasPrefix("link_import_"),
               name.hasSuffix(".zip"),
               UUID(uuidString: String(name.dropFirst("link_import_".count).dropLast(4))) != nil {
                try? FileManager.default.removeItem(at: target)
            }
        }
        call.resolve()
    }

    /// 打开内嵌迁移浏览器；导出包落盘后 resolve {filePath, fileName}，取消则 resolve 空对象。
    @objc func openExportBrowser(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            let presenter = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow }?.rootViewController
            guard let presenter else {
                call.reject("NO_PRESENTER")
                return
            }
            let vc = MigrationWebViewController()
            vc.modalPresentationStyle = .fullScreen
            vc.onResult = { filePath, fileName in
                if let filePath {
                    call.resolve(["filePath": filePath, "fileName": fileName ?? "deepseek_data.zip",
                                  "exportId": URL(fileURLWithPath: filePath).lastPathComponent])
                } else {
                    call.resolve()
                }
            }
            presenter.present(vc, animated: true)
        }
    }

    /// 查询和清理均在主线程执行，原生回调与 focus 不会跨任务误删。
    @objc func consumePendingExport(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            do {
                let excluded = Set(call.getArray("excludeExportIds", String.self) ?? [])
                guard let file = try PendingMigrationExports.latest(excluding: excluded) else {
                    call.resolve(["hasPending": false])
                    return
                }
                call.resolve(["hasPending": true, "filePath": file.path,
                              "fileName": PendingMigrationExports.displayName(file),
                              "exportId": file.lastPathComponent])
            } catch {
                call.reject("PENDING_EXPORT_READ_FAILED")
            }
        }
    }

    /// 在前端成功落库后按 `exportId` 与 `filePath` 校验并清理已消费的待导入 ZIP 文件。
    @objc func clearPendingExport(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            do {
                let cleared = try PendingMigrationExports.clear(
                    id: call.getString("exportId"), expectedPath: call.getString("filePath"))
                let hasPending = try PendingMigrationExports.latest() != nil
                call.resolve(["cleared": cleared, "hasPending": hasPending])
            } catch {
                call.reject("PENDING_EXPORT_CLEANUP_FAILED")
            }
        }
    }

    /// 异步请求开放平台登出接口注销指定 `x-dsh-auth-token`，无论网络成败均 resolve 不阻塞前端退出。
    @objc func logoutPlatformAuth(_ call: CAPPluginCall) {
        guard let token = call.getString("token"), !token.isEmpty else {
            call.resolve()
            return
        }
        var request = URLRequest(url: URL(string: "https://platform.deepseek.com/auth-api/v0/users/logout")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        let offsetSeconds = TimeZone.current.secondsFromGMT()
        let lang = Locale.current.languageCode ?? "zh"
        request.setValue("", forHTTPHeaderField: "x-client-bundle-id")
        request.setValue("web", forHTTPHeaderField: "x-client-platform")
        request.setValue("0.2.2", forHTTPHeaderField: "x-client-version")
        request.setValue(lang.lowercased().hasPrefix("zh") ? "zh_CN" : "en_US", forHTTPHeaderField: "x-client-locale")
        request.setValue(String(offsetSeconds), forHTTPHeaderField: "x-client-timezone-offset")
        request.setValue(token, forHTTPHeaderField: "x-dsh-auth-token")
        URLSession.shared.dataTask(with: request) { _, _, _ in call.resolve() }.resume()
    }

    /// 在 WKWebView 里派发 CustomEvent（对齐 Android emitWebEvent）。
    private func emitWebEvent(_ js: String) {
        DispatchQueue.main.async {
            self.bridge?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func emitRmsLevel(_ level: Float) {
        emitWebEvent("window.dispatchEvent(new CustomEvent('dsapp:speech-rms',{detail:\(level)}))")
    }

    private func emitSpeechError(_ detail: String) {
        emitWebEvent("window.dispatchEvent(new CustomEvent('dsapp:speech-error',{detail:'\(detail)'}))")
    }

    private func emitTtsState(_ id: String, _ state: String) {
        emitWebEvent("window.dispatchEvent(new CustomEvent('dsapp:tts-state',{detail:{id:'\(id)',state:'\(state)'}}));")
    }

    // MARK: 麦克风权限

    /// 检查或请求 `AVAudioSession` 麦克风录音权限，返回 `{ granted: Bool }`。
    @objc func ensureMicrophonePermission(_ call: CAPPluginCall) {
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted:
            call.resolve(["granted": true])
        case .denied:
            call.resolve(["granted": false])
        default:
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                call.resolve(["granted": granted])
            }
        }
    }

    // MARK: 语音识别

    private func restorePlaybackAudioSession() {
        let session = AVAudioSession.sharedInstance()
        if !(speechSynthesizer?.isSpeaking ?? false) {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
        try? session.setCategory(.playback, mode: .default, options: [.duckOthers])
    }

    private func destroySpeechRecognizerInternal() {
        let hadActiveAudio = audioEngine != nil || recognitionTask != nil || recognitionRequest != nil
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        if let engine = audioEngine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
        speechRecognizer = nil
        if hadActiveAudio || AVAudioSession.sharedInstance().category == .record {
            restorePlaybackAudioSession()
        }
    }

    private func combinedSpeechText() -> String {
        (speechCommitted + speechPartial).trimmingCharacters(in: .whitespaces)
    }

    private func finishPendingStop() {
        guard let stopCall = pendingStopCall else { return }
        pendingStopCall = nil
        let text = combinedSpeechText()
        speechCommitted = ""
        speechPartial = ""
        speechActive = false
        destroySpeechRecognizerInternal()
        stopCall.resolve(["text": text])
    }

    /// 启动基于 `SFSpeechRecognizer` 与 `AVAudioEngine` 的原生实时语音识别，40ms 节流推送 `dsapp:speech-rms` 音量事件。
    @objc func startSpeechRecognition(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            if AVAudioSession.sharedInstance().recordPermission != .granted {
                call.reject("PERMISSION_DENIED")
                return
            }
            let localeRaw = (call.getString("locale") ?? "").trimmingCharacters(in: .whitespaces)
            let speechLocale = Locale(identifier: localeRaw.isEmpty ? "zh-CN" : localeRaw)
            guard let recognizer = SFSpeechRecognizer(locale: speechLocale) else {
                call.reject("UNAVAILABLE")
                return
            }
            guard SFSpeechRecognizer.authorizationStatus() != .denied, SFSpeechRecognizer.authorizationStatus() != .restricted else {
                call.reject("PERMISSION_DENIED")
                return
            }
            if SFSpeechRecognizer.authorizationStatus() != .authorized {
                SFSpeechRecognizer.requestAuthorization { status in
                    DispatchQueue.main.async {
                        if status == .authorized {
                            self.startSpeechRecognition(call)
                        } else {
                            call.reject("PERMISSION_DENIED")
                        }
                    }
                }
                return
            }
            guard recognizer.isAvailable else {
                call.reject("UNAVAILABLE")
                return
            }

            self.destroySpeechRecognizerInternal()
            self.speechCommitted = ""
            self.speechPartial = ""
            self.speechActive = true
            self.pendingStopCall = nil
            self.speechRecognizer = recognizer

            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
                try session.setActive(true, options: .notifyOthersOnDeactivation)
            } catch {
                self.speechActive = false
                call.reject("START_FAILED: \(error.localizedDescription)")
                return
            }

            let engine = AVAudioEngine()
            self.audioEngine = engine
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            self.recognitionRequest = request

            let inputNode = engine.inputNode
            let hwFormat = inputNode.outputFormat(forBus: 0)
            // 模拟器等无输入硬件时 hwFormat 无效：跳过 tap，仅跑识别任务（返回空文本而不崩溃）
            if hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 {
                inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
                guard let self = self else { return }
                request.append(buffer)
                let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
                if now - self.lastRmsEmitMs < 40 {
                    return
                }
                self.lastRmsEmitMs = now
                // 按 Android 的归一化近似：float PCM 转 RMS 再映射到 0-1
                guard let channelData = buffer.floatChannelData else { return }
                let count = Int(buffer.frameLength)
                if count == 0 { return }
                var sum: Float = 0
                for i in 0..<count {
                    let s = channelData[0][i]
                    sum += s * s
                }
                let rms = sqrt(sum / Float(count))
                let rmsdB = 20 * log10(max(rms, 1e-6))
                let level = max(0, min(1, (rmsdB + 2) / 12 + 0.3))
                self.emitRmsLevel(level)
                }
            }

            self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                guard let self = self else { return }
                if let result = result {
                    let text = result.bestTranscription.formattedString
                    if result.isFinal {
                        self.speechCommitted += text
                        self.speechPartial = ""
                        if self.pendingStopCall != nil {
                            self.finishPendingStop()
                        }
                    } else {
                        self.speechPartial = text
                    }
                }
                if let error = error {
                    if self.pendingStopCall != nil {
                        self.finishPendingStop()
                        return
                    }
                    guard self.speechActive else { return }
                    self.speechActive = false
                    self.destroySpeechRecognizerInternal()
                    let nsError = error as NSError
                    if nsError.domain == "kAFAssistantErrorDomain" && nsError.code == 1101 {
                        self.emitSpeechError("PERMISSION_DENIED")
                    } else if self.combinedSpeechText().isEmpty {
                        self.emitSpeechError("FAILED")
                    }
                }
            }

            do {
                if hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 {
                    try engine.start()
                }
                call.resolve()
            } catch {
                self.speechActive = false
                self.destroySpeechRecognizerInternal()
                call.reject("START_FAILED: \(error.localizedDescription)")
            }
        }
    }

    /// 结束音频采集并等待识别引擎输出最终片段（最长 0.9s 超时兜底），返回完整识别文本。
    @objc func stopSpeechRecognition(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            self.speechActive = false
            guard self.recognitionTask != nil else {
                let text = self.combinedSpeechText()
                self.speechCommitted = ""
                self.speechPartial = ""
                call.resolve(["text": text])
                return
            }
            if let prev = self.pendingStopCall {
                prev.resolve(["text": ""])
            }
            self.pendingStopCall = call
            // 结束音频输入后等待最终结果回调
            self.recognitionRequest?.endAudio()
            self.audioEngine?.inputNode.removeTap(onBus: 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                self.finishPendingStop()
            }
        }
    }

    /// 立即取消语音识别任务、移除音频 Tap 并清空累积文本。
    @objc func cancelSpeechRecognition(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            self.speechActive = false
            if let prev = self.pendingStopCall {
                self.pendingStopCall = nil
                prev.resolve(["text": ""])
            }
            self.speechCommitted = ""
            self.speechPartial = ""
            self.destroySpeechRecognizerInternal()
            call.resolve()
        }
    }

    // MARK: 朗读

    private func ensureSynthesizer() -> AVSpeechSynthesizer {
        if let existing = speechSynthesizer {
            return existing
        }
        let synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
        speechSynthesizer = synthesizer
        return synthesizer
    }

    private func splitTtsChunks(_ text: String, maxLen: Int) -> [String] {
        var chunks: [String] = []
        var start = text.startIndex
        while start < text.endIndex {
            let end = text.index(start, offsetBy: maxLen, limitedBy: text.endIndex) ?? text.endIndex
            chunks.append(String(text[start..<end]))
            start = end
        }
        return chunks
    }

    /// 按 3800 字符上限切分长文本并交由 `AVSpeechSynthesizer` 队列朗读，返回生成的 `utteranceId`。
    @objc func speakText(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            let text = (call.getString("text") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                call.reject("EMPTY_TEXT")
                return
            }
            let locale = (call.getString("locale") ?? "zh-CN").lowercased()
            let language = locale.hasPrefix("en") ? "en-US" : "zh-CN"
            let synthesizer = self.ensureSynthesizer()
            let utteranceId = UUID().uuidString
            self.activeUtteranceId = utteranceId
            if synthesizer.isSpeaking || synthesizer.isPaused {
                synthesizer.stopSpeaking(at: .immediate)
            }
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default, options: [.duckOthers])
            try? session.setActive(true)

            let chunks = self.splitTtsChunks(text, maxLen: 3800)
            self.utteranceChunkCounts[utteranceId] = chunks.count
            for chunk in chunks {
                let utterance = AVSpeechUtterance(string: chunk)
                utterance.voice = AVSpeechSynthesisVoice(language: language)
                self.utteranceOwners[ObjectIdentifier(utterance)] = utteranceId
                synthesizer.speak(utterance)
            }
            call.resolve(["utteranceId": utteranceId])
        }
    }

    /// 立即终止当前正在播报的 `AVSpeechSynthesizer` 语音队列。
    @objc func stopSpeaking(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            self.activeUtteranceId = nil
            self.speechSynthesizer?.stopSpeaking(at: .immediate)
            if !self.speechActive {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
            call.resolve()
        }
    }

    // MARK: 导出文件（iCloud Drive / 本地存储，系统文件面板，无需开发者账号）

    /// 净化导出或备份文件名，剥离路径分隔符与 `..` 目录穿越段。
    private static func sanitizeSingleFileName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return nil
        }
        var cleaned = trimmed
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        while cleaned.contains("..") {
            cleaned = cleaned.replacingOccurrences(of: "..", with: "_")
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return nil
        }
        return cleaned
    }

    /// 将 Base64 数据写入临时目录并根据 `mode` 拉起系统分享面板（`UIActivityViewController`）或文件导出选择器（`UIDocumentPickerViewController`）。
    @objc func saveFileToDocuments(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            let rawName = call.getString("name") ?? ""
            let base64 = call.getString("data") ?? ""
            let mode = call.getString("mode") ?? "save"
            guard let safeName = Self.sanitizeSingleFileName(rawName),
                  let data = Data(base64Encoded: base64) else {
                call.reject("INVALID_DATA")
                return
            }
            let baseDir = FileManager.default.temporaryDirectory.standardizedFileURL
            let url = baseDir.appendingPathComponent(safeName).standardizedFileURL
            guard url.deletingLastPathComponent() == baseDir else {
                call.reject("INVALID_DATA")
                return
            }
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                call.reject("WRITE_FAILED: \(error.localizedDescription)")
                return
            }
            guard let root = self.bridge?.viewController else {
                call.reject("NO_VIEW")
                return
            }
            var presenter = root
            while let presented = presenter.presentedViewController {
                presenter = presented
            }
            if mode == "share" {
                let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                if let popover = activity.popoverPresentationController {
                    popover.sourceView = presenter.view
                    popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
                    popover.permittedArrowDirections = []
                }
                presenter.present(activity, animated: true) {
                    call.resolve(["presented": true])
                }
            } else {
                let picker = UIDocumentPickerViewController(forExporting: [url])
                presenter.present(picker, animated: true) {
                    call.resolve(["presented": true])
                }
            }
        }
    }

    // MARK: iCloud 自动备份（ubiquity container，需开通 Apple Developer 并启用 iCloud Documents entitlement）
    //
    // 启用方式（开通开发者账号后）：
    // 1. 新建 App/App.entitlements，加入 com.apple.developer.ubiquity-container-identifiers
    //    （值 iCloud.<bundle id>）并在 Signing & Capabilities 打开 iCloud Documents。
    // 2. 本插件自动生效；未启用时 url(forUbiquityContainerIdentifier:) 返回 nil → ICLOUD_UNAVAILABLE。

    private var icloudContainer: URL? {
        FileManager.default.url(forUbiquityContainerIdentifier: nil)?.appendingPathComponent("Documents")
    }

    /// 检测当前应用签名与系统账户是否已具备可用的 iCloud Documents Ubiquity Container。
    @objc func icloudStatus(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            call.resolve(["available": self.icloudContainer != nil])
        }
    }

    /// 在后台队列将最新备份快照原子覆盖写入 iCloud Ubiquity Container 的 `Documents` 目录。
    @objc func icloudBackupNow(_ call: CAPPluginCall) {
        let rawName = call.getString("name") ?? ""
        let base64 = call.getString("data") ?? ""
        guard let safeName = Self.sanitizeSingleFileName(rawName),
              let data = Data(base64Encoded: base64) else {
            call.reject("INVALID_DATA")
            return
        }
        guard let container = self.icloudContainer else {
            call.reject("ICLOUD_UNAVAILABLE")
            return
        }
        let baseDir = container.standardizedFileURL
        let targetUrl = baseDir.appendingPathComponent(safeName).standardizedFileURL
        guard targetUrl.deletingLastPathComponent() == baseDir else {
            call.reject("INVALID_DATA")
            return
        }
        DispatchQueue.global(qos: .utility).async {
            do {
                try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
                // 固定文件名：每次自动备份覆盖同一份，云端只保留最新快照
                try data.write(to: targetUrl, options: .atomic)
                call.resolve(["path": safeName])
            } catch {
                call.reject("WRITE_FAILED: \(error.localizedDescription)")
            }
        }
    }

    // MARK: 最近相册照片（对齐 Android MediaStore，用于底部附件面板横向缩略图条）

    /// 读取或申请系统相册访问权限后，按创建时间倒序抓取最近最多 30 张图片的 220x220 JPEG Base64 缩略图。
    @objc func getRecentPhotos(_ call: CAPPluginCall) {
        let limit = max(1, min(30, call.getInt("limit") ?? 16))
        let requestPermission = call.getBool("requestPermission") ?? true

        let loadPhotos: () -> Void = {
            DispatchQueue.global(qos: .userInitiated).async {
                let fetchOptions = PHFetchOptions()
                fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                fetchOptions.fetchLimit = limit
                let assets = PHAsset.fetchAssets(with: .image, options: fetchOptions)

                let manager = PHImageManager.default()
                let imgOpts = PHImageRequestOptions()
                imgOpts.isSynchronous = true
                imgOpts.deliveryMode = .highQualityFormat
                imgOpts.resizeMode = .fast
                imgOpts.isNetworkAccessAllowed = true

                var items: [[String: Any]] = []
                assets.enumerateObjects { asset, _, _ in
                    var thumbData: Data?
                    manager.requestImage(
                        for: asset,
                        targetSize: CGSize(width: 220, height: 220),
                        contentMode: .aspectFill,
                        options: imgOpts
                    ) { image, _ in
                        if let image {
                            thumbData = image.jpegData(compressionQuality: 0.72)
                        }
                    }
                    guard let data = thumbData else { return }
                    let filename = PHAssetResource.assetResources(for: asset).first?.originalFilename
                        ?? "photo_\(items.count + 1).jpg"
                    items.append([
                        "id": asset.localIdentifier,
                        "name": filename,
                        "mimeType": "image/jpeg",
                        "thumbnail": "data:image/jpeg;base64,\(data.base64EncodedString())",
                    ])
                }
                DispatchQueue.main.async {
                    call.resolve(["permission": "granted", "items": items])
                }
            }
        }

        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .authorized || status == .limited {
            loadPhotos()
            return
        }
        if !requestPermission || status == .denied || status == .restricted {
            call.resolve(["permission": "denied", "items": []])
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { newStatus in
            if newStatus == .authorized || newStatus == .limited {
                loadPhotos()
            } else {
                DispatchQueue.main.async {
                    call.resolve(["permission": "denied", "items": []])
                }
            }
        }
    }

    /// 按 `PHAsset.localIdentifier` 读取相册原图数据（HEIC/HEIF 自动转码为通用 JPEG）并返回 Base64 编码内容。
    @objc func readRecentPhoto(_ call: CAPPluginCall) {
        let id = (call.getString("id") ?? "").trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty else {
            call.reject("INVALID_ID")
            return
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            call.reject("PERMISSION_DENIED")
            return
        }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
        guard let asset = assets.firstObject else {
            call.reject("NOT_FOUND")
            return
        }
        let opts = PHImageRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .highQualityFormat
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: opts) { data, uti, _, _ in
            guard let rawData = data else {
                DispatchQueue.main.async { call.reject("READ_PHOTO_FAILED") }
                return
            }
            var finalData = rawData
            var mime = "image/jpeg"
            var name = PHAssetResource.assetResources(for: asset).first?.originalFilename ?? "photo.jpg"
            let lowerUti = (uti ?? "").lowercased()
            if lowerUti.contains("png") {
                mime = "image/png"
            } else if lowerUti.contains("webp") {
                mime = "image/webp"
            } else if lowerUti.contains("heic") || lowerUti.contains("heif") {
                // 转成通用 JPEG，确保所有模型接口都支持
                if let uiImage = UIImage(data: rawData), let jpg = uiImage.jpegData(compressionQuality: 0.88) {
                    finalData = jpg
                    mime = "image/jpeg"
                    name = (name as NSString).deletingPathExtension + ".jpg"
                }
            }
            let b64 = finalData.base64EncodedString()
            DispatchQueue.main.async {
                call.resolve([
                    "name": name,
                    "mimeType": mime,
                    "data": b64,
                ])
            }
        }
    }
}

/// `AVSpeechSynthesizerDelegate` 代理扩展：按每个 `utteranceId` 独立追踪分块朗读生命周期并向 Web 层派发 `dsapp:tts-state` 状态变更。
extension DeepSeekMigrationPlugin: AVSpeechSynthesizerDelegate {
    private func handleUtteranceChunkFinished(_ utterance: AVSpeechUtterance) {
        guard let ownerId = utteranceOwners.removeValue(forKey: ObjectIdentifier(utterance)) else { return }
        let remaining = max(0, (utteranceChunkCounts[ownerId] ?? 1) - 1)
        if remaining > 0 {
            utteranceChunkCounts[ownerId] = remaining
            return
        }
        utteranceChunkCounts.removeValue(forKey: ownerId)
        guard ownerId == activeUtteranceId else { return }
        activeUtteranceId = nil
        if !speechActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        emitTtsState(ownerId, "done")
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        if let ownerId = utteranceOwners[ObjectIdentifier(utterance)], ownerId == activeUtteranceId {
            emitTtsState(ownerId, "playing")
        }
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        handleUtteranceChunkFinished(utterance)
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        handleUtteranceChunkFinished(utterance)
    }
}
