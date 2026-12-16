import Foundation

final class CloudAudioCaptureState: @unchecked Sendable {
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

/// Invalidate before cancelling. A provider or native audio callback may finish
/// even after cancellation, including while a different recording is active.
@MainActor
final class SpeechTranscription {
    private(set) var generation = UUID()
    private var task: Task<Void, Never>?

    func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
    }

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
