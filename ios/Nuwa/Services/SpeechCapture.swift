import Foundation

/// 模块职责：提供跨实时音频渲染线程与主线程的云端语音 PCM 采样缓冲区/电平节流器（`CloudAudioCaptureState`），以及带代数失效保护的异步语音转写任务控制器（`SpeechTranscription`）。
/// 调用链与依赖：由 `SpeechService` 独占持有并在 `AVAudioEngine` 输入总线 Tap 回调与松手转写阶段调用。
/// 核心约束：
/// 1. 实时音频回调安全：`AVAudioNodeTapBlock` 运行在底层实时音频队列，通过 `CloudAudioCaptureState` 内部短临界区 `NSLock` 追加 `Int16` 采样并以 65ms（约 15Hz）节流电平发布，严禁在锁内派发主线程任务。
/// 2. 先失效后取消（Invalidate-Before-Cancel）：`SpeechTranscription.cancel()` 必须先推进 `generation` 再取消 `Task`，确保底层音频或网络在取消后迟到完成的回调绝不会串入下一轮录音。

/// 线程安全的云端 ASR 单声道 `Int16` PCM 采样累积与 15Hz 音量电平节流状态容器。
final class CloudAudioCaptureState: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Int16] = []
    private var lastMeterUptime: TimeInterval = 0

    /// 追加一段降采样后的 `Int16` 音频帧，并返回距离上次发布电平是否已达到 65ms 节流间隔。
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

    /// 仅检查并推进 65ms 电平发布节流计时（供不缓存 PCM 的本地 `SFSpeechRecognizer` 路径复用）。
    func shouldPublishMeter(now: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if now - lastMeterUptime >= 0.065 {
            lastMeterUptime = now
            return true
        }
        return false
    }

    /// 原子取出当前累积的全部 PCM 采样并释放底层数组内存、重置电平时间戳。
    func drainSamples() -> [Int16] {
        lock.lock()
        defer { lock.unlock() }
        let out = samples
        samples.removeAll(keepingCapacity: false)
        lastMeterUptime = 0
        return out
    }

    /// 清空全部已采集采样并重置电平计时器。
    func reset() {
        lock.lock()
        samples.removeAll(keepingCapacity: false)
        lastMeterUptime = 0
        lock.unlock()
    }
}

/// 主线程隔离的语音转写单飞任务管理器：通过 `generation` UUID 丢弃已被取消或被新一轮录音覆盖的迟到转写结果。
@MainActor
final class SpeechTranscription {
    private(set) var generation = UUID()
    private var task: Task<Void, Never>?

    /// 立即递增转写代数并取消当前在途转写任务。
    func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
    }

    /// 取消旧任务并在当前代数下启动新的异步转写闭包，仅当代数未变且未取消时向 `deliver` 投递结果。
    @discardableResult
    func start(
        perform: @escaping @MainActor () async throws -> String,
        deliver: @escaping @MainActor (Result<String, Error>) -> Void
    ) -> Task<Void, Never> {
        task?.cancel()
        let expected = generation
        let request = Task { @MainActor [weak self] in
            let result: Result<String, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await perform())
            } catch {
                result = .failure(error)
            }
            guard let self, self.generation == expected, !Task.isCancelled else { return }
            self.task = nil
            deliver(result)
        }
        task = request
        return request
    }
}
