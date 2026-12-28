import Foundation
import XCTest
@testable import Nuwa

final class SessionTitleTasksTests: XCTestCase {
    /// Simulate a network operation that ignores cancellation until its callback arrives.
    @MainActor
    private final class Response {
        private var reply: CheckedContinuation<String, Never>?
        private var started: CheckedContinuation<Void, Never>?

        func waitForRequest() async {
            if reply == nil { await withCheckedContinuation { started = $0 } }
        }

        func generate() async -> String {
            await withCheckedContinuation {
                reply = $0
                started?.resume()
                started = nil
            }
        }

        func finish(_ value: String) {
            reply?.resume(returning: value)
            reply = nil
        }
    }

    @MainActor
    func testLateAutomaticCompletionCannotUnregisterManualRequestBeforeRename() async {
        let jobs = SessionTitleTasks()
        let id = UUID()
        let auto = Response()
        let manual = Response()
        var title = "initial"
        let old = jobs.replace(for: id, generate: { await auto.generate() }, apply: { title = $0 })
        await auto.waitForRequest()
        let newer = jobs.replace(for: id, generate: { await manual.generate() }, apply: { title = $0 })
        await manual.waitForRequest()
        auto.finish("obsolete")
        await old.value
        XCTAssertEqual(title, "initial")

        jobs.cancel(for: id)
        title = "typed by user"
        XCTAssertTrue(newer.isCancelled)
        manual.finish("late")
        await newer.value
        XCTAssertEqual(title, "typed by user")

        await jobs.replace(for: id, generate: { "explicit" }, apply: { title = $0 }).value
        XCTAssertEqual(title, "explicit")
    }

    @MainActor
    func testNewestWinsEvenWhenPreviousResponseArrivesLast() async {
        let jobs = SessionTitleTasks()
        let id = UUID()
        let previous = Response()
        var applied: [String] = []
        let old = jobs.replace(for: id, generate: { await previous.generate() }, apply: { applied.append($0) })
        await previous.waitForRequest()
        await jobs.replace(for: id, generate: { "current" }, apply: { applied.append($0) }).value
        previous.finish("obsolete")
        await old.value
        XCTAssertEqual(applied, ["current"])
    }

    @MainActor
    func testDeletionAndClearInvalidateOnlyPendingRequests() async {
        let jobs = SessionTitleTasks()
        let a = UUID()
        let b = UUID()
        var titles: [String] = []
        let deleted = jobs.replace(for: a, generate: { "deleted" }, apply: { titles.append($0) })
        let retained = jobs.replace(for: b, generate: { "retained" }, apply: { titles.append($0) })
        jobs.cancel(for: a)
        await deleted.value
        await retained.value
        let pending = Response()
        let inFlight = jobs.replace(for: b, generate: { await pending.generate() }, apply: { titles.append($0) })
        await pending.waitForRequest()
        jobs.cancelAll()
        pending.finish("discarded")
        await inFlight.value
        XCTAssertEqual(titles, ["retained"])
        XCTAssertFalse(retained.isCancelled)
    }
}
