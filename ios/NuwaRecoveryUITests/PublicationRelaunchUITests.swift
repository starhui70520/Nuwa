#if DEBUG && targetEnvironment(simulator)
import XCTest

/// The test runner is a different process from the application. Each case
/// interrupts a live publication and cold launches twice in its own workspace.
final class PublicationRelaunchUITests: XCTestCase {
    @MainActor
    func testRecordedBeforeFirstMove() throws { try interrupt("recorded") }

    @MainActor
    func testFirstFileMoved() throws { try interrupt("first") }

    @MainActor
    func testAllFilesMovedBeforeCommit() throws { try interrupt("all") }

    @MainActor
    func testDatabaseCommittedBeforeAcknowledgement() throws { try interrupt("committed") }

    @MainActor
    private func interrupt(_ phase: String) throws {
        let run = UUID().uuidString
        let app = XCUIApplication()
        defer { app.terminate() }

        for (launch, expected) in [
            ("interrupt", "ready-" + phase), ("recover", "recovered"), ("verify", "verified")
        ] {
            app.launchArguments = ["-NUWA_PUBLICATION_RECOVERY", run, phase, launch]
            app.launch()
            let marker = app.staticTexts["nuwa.publication.status"]
            guard marker.waitForExistence(timeout: 30) else {
                return XCTFail("Missing offline publication scene for \(phase), \(launch)")
            }
            let finished = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label == %@ OR label BEGINSWITH %@", expected, "failed-"),
                object: marker
            )
            guard XCTWaiter.wait(for: [finished], timeout: 45) == .completed, marker.label == expected else {
                return XCTFail("Unexpected result for \(phase), \(launch): \(marker.label)")
            }
            app.terminate()
            guard app.wait(for: .notRunning, timeout: 20) else {
                return XCTFail("Application did not terminate for \(phase), \(launch)")
            }
        }
    }
}
#endif
