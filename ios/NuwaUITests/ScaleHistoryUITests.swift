import XCTest

/// Exercises the production catalog, FTS reader and lazy detail loader in a dedicated
/// sandbox. A cold reopen is required to use the first process's files without reseeding.
final class ScaleHistoryUITests: XCTestCase {
    func testDiskSearchAndColdReopen300kSessions300kMessages() {
        continueAfterFailure = false
        let run = UUID().uuidString
        let app = XCUIApplication()
        defer { app.terminate() }

        for reopening in [false, true] {
            app.launchArguments = ["-NUWA_UI_TEST_STRESS", "-NUWA_SCALE_RUN", run]
            if reopening { app.launchArguments.append("-NUWA_SCALE_REOPEN") }
            let start = ProcessInfo.processInfo.systemUptime
            app.launch()
            let launched = ProcessInfo.processInfo.systemUptime
            let welcome = app.otherElements["nuwa.welcome.container"]
            XCTAssertTrue(welcome.waitForExistence(timeout: reopening ? 90 : 480),
                          "History must finish seeding or cold loading all 300,000 rows")
            let ready = ProcessInfo.processInfo.systemUptime
            let timing = app.staticTexts["nuwa.scale.startup"]
            XCTAssertTrue(timing.waitForExistence(timeout: 5), "Missing app-side startup measurements")
            let values = timing.label.split(separator: " ")
            guard values.count > 2, let queuedAt = Int(values[0]), let publishedAt = Int(values[1]) else {
                return XCTFail("Invalid scale startup measurements")
            }
            let phases = values.dropFirst(2).joined(separator: " ")
            // Launch and UI waiting partition the same window as the in-app phases.
            // Never add the two breakdowns together.
            let runner = "launch_ms=\(Int((launched - start) * 1000)) welcome_wait_ms=\(Int((ready - launched) * 1000))"
            let appPhases = "before_queue_ms=\(queuedAt - Int(start * 1000)) \(phases) " +
                "after_publish_ms=\(Int(ready * 1000) - publishedAt)"

            let drawer = app.buttons["nuwa.header.drawerButton"]
            XCTAssertTrue(drawer.waitForExistence(timeout: 10))
            drawer.tap()
            let field = app.textFields["nuwa.drawer.searchField"]
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            let rows = app.buttons.matching(identifier: "nuwa.drawer.sessionRow")
            field.typeText("Atlas")
            let titleTyped = ProcessInfo.processInfo.systemUptime
            let allTitles = app.descendants(matching: .any).matching(identifier: "nuwa.drawer.searchCount")
                .matching(NSPredicate(format: "label ENDSWITH %@", "300000")).firstMatch
            XCTAssertTrue(allTitles.waitForExistence(timeout: 18), "The drawer must report every matching title")
            XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
            XCTAssertTrue(rows.firstMatch.label.contains("Atlas"))
            XCTAssertLessThanOrEqual(rows.count, 120, "Only the first window should be presented initially")
            let titleFound = ProcessInfo.processInfo.systemUptime
            let clear = app.buttons["nuwa.drawer.clearSearch"]
            XCTAssertTrue(clear.waitForExistence(timeout: 5))
            clear.tap()
            field.tap()
            // Neither marker occurs in a title or an in-memory session.
            let marker = reopening ? "884219756" : "997534128"
            let title = reopening ? "Atlas 99999" : "Atlas 299999"
            field.typeText(marker)
            let typed = ProcessInfo.processInfo.systemUptime
            let row = rows.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 18), "Expected disk-only match in \(title)")
            XCTAssertEqual(rows.count, 1, "A unique body marker must resolve to exactly one session")
            let found = ProcessInfo.processInfo.systemUptime
            row.tap()
            XCTAssertTrue(app.collectionViews["nuwa.timeline.collectionView"].waitForExistence(timeout: 15))
            let header = app.staticTexts.matching(identifier: "nuwa.header.title")
                .matching(NSPredicate(format: "label == %@", title)).firstMatch
            XCTAssertTrue(header.waitForExistence(timeout: 10), "Search opened a different session")
            let opened = ProcessInfo.processInfo.systemUptime
            XCTAssertEqual(app.state, .runningForeground)
            print("[NUWA_SCALE] reopen=\(reopening) catalog=300000 messages=300000 " +
                  "ready_ms=\(Int((ready - start) * 1000)) search_ui_ms=\(Int((found - typed) * 1000)) " +
                  "open_ui_ms=\(Int((opened - found) * 1000)) title_hits=300000 " +
                  "title_search_ms=\(Int((titleFound - titleTyped) * 1000)) \(runner) \(appPhases)")
            app.terminate()
        }
    }
}
