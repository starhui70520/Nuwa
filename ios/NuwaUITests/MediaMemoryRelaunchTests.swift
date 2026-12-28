#if !NUWA_STUDIO_LAB
import XCTest

/// Keep the pre-save observations in the UI runner while the entire app process is replaced.
final class MediaMemoryRelaunchTests: XCTestCase {
    @MainActor
    func testCompactedOriginalsSurviveRelaunch() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let run = UUID().uuidString
        defer { app.terminate() }

        var seeded = [String: String]()
        for phase in ["seed", "verify"] {
            app.launchArguments = ["-NUWA_UI_TEST_MEDIA_MEMORY", run, phase]
            app.launch()
            let result = app.staticTexts["nuwa.media.result"]
            guard result.waitForExistence(timeout: 45) else {
                return XCTFail("No \(phase) result, application state \(app.state.rawValue)")
            }
            let raw = result.label
            guard let report = try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8)) else {
                return XCTFail("Media memory \(phase) failed. \(raw)")
            }
            XCTAssertEqual(app.state, .runningForeground)
            XCTAssertEqual(report["run"], run)
            XCTAssertEqual(report["phase"], phase)
            XCTAssertNotNil(UUID(uuidString: report["process"] ?? ""))
            for mode in ["ordinary", "Archivist"] {
                XCTAssertEqual(report[mode + ".images"], "12", "\(mode) \(phase)")
                XCTAssertEqual(report[mode + ".selected"], "7", "\(mode) needs six originals and the fifth image")
                XCTAssertEqual(Data(base64Encoded: report[mode] ?? "")?.count, 32)
            }
            XCTAssertNotEqual(report["ordinary"], report["Archivist"])
            if phase == "seed" {
                seeded = report
                app.terminate()
                guard app.wait(for: .notRunning, timeout: 20) else { return XCTFail("Seed process still running") }
            } else {
                XCTAssertNotEqual(report["process"], seeded["process"], "The app did not cross a process boundary")
                for mode in ["ordinary", "Archivist"] {
                    XCTAssertEqual(report[mode], seeded[mode], "\(mode) projected IDs or bytes differ from the originals")
                }
            }
        }
    }
}
#endif
