import XCTest
@testable import Nuwa

final class HistoryLoadSignalTests: XCTestCase {
    @MainActor
    func testCompletionReleasesCurrentAndFutureImports() async {
        let signal = HistoryLoadSignal()
        var completed = 0
        let first = Task { @MainActor in await signal.wait(); completed += 1 }
        let second = Task { @MainActor in await signal.wait(); completed += 1 }
        await Task.yield()
        XCTAssertEqual(completed, 0)
        signal.finish()
        signal.finish()
        await first.value
        await second.value
        await signal.wait()
        XCTAssertEqual(completed, 2)
    }

    @MainActor
    func testTimeoutAndCancellationDoNotCompleteOtherWaiters() async {
        let signal = HistoryLoadSignal()
        var released = false
        let other = Task { @MainActor in await signal.wait(); released = true }
        let cancelled = Task { @MainActor in await signal.wait() }
        await signal.wait(timeoutNanoseconds: 0)
        cancelled.cancel()
        await cancelled.value
        XCTAssertFalse(released)
        signal.finish()
        await other.value
        XCTAssertTrue(released)
    }
}
