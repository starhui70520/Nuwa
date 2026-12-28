import Foundation

/// One initial load per store. Wake every waiting import on success or failure.
/// A timeout or cancellation only releases that import, never other waiters.
@MainActor
final class HistoryLoadSignal {
    private var finished = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func finish() {
        finished = true
        let pending = waiters.values
        waiters.removeAll()
        for continuation in pending { continuation.resume() }
    }

    func wait(timeoutNanoseconds: UInt64 = 4_000_000_000) async {
        guard !finished, !Task.isCancelled else { return }
        let id = UUID()
        let timer = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: timeoutNanoseconds) }
            catch { return }
            self?.resume(id)
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if finished || Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resume(id) }
        }
    }

    private func resume(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume()
    }
}
