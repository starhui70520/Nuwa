#if !NUWA_STUDIO_LAB
import XCTest

/// Exercises the production catalog, FTS reader and lazy detail loader in a dedicated
/// sandbox. A cold reopen is required to use the first process's files without reseeding.
final class ScaleHistoryUITests: XCTestCase {
    func testDiskSearchAndColdReopen300kSessions300kMessages() {
        runScale(dense: false)
    }

    func testDenseDiskSearchAndColdReopen300kSessions600kMessages() {
        runScale(dense: true)
    }

    private func runScale(dense: Bool) {
        continueAfterFailure = false
        let profile = dense ? "dense" : "baseline"
        let messages = dense ? 600_000 : 300_000
        let fullChats = dense ? 300_000 : 3_000
        let run = UUID().uuidString
        let app = XCUIApplication()
        defer { app.terminate() }

        for reopening in [false, true] {
            app.launchArguments = ["-NUWA_UI_TEST_STRESS", "-NUWA_SCALE_RUN", run]
            if dense { app.launchArguments.append("-NUWA_SCALE_DENSE") }
            if reopening { app.launchArguments.append("-NUWA_SCALE_REOPEN") }
            let start = ProcessInfo.processInfo.systemUptime
            app.launch()
            let launched = ProcessInfo.processInfo.systemUptime
            let welcome = app.otherElements["nuwa.welcome.container"]
            let readyTimeout: TimeInterval = reopening ? 90 : (dense ? 720 : 480)
            XCTAssertTrue(welcome.waitForExistence(timeout: readyTimeout),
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
            var denseMetrics = ""
            if dense {
                // Every user message contains this body-only term. Production returns
                // at most 80 disk hits before any conversation is opened.
                field.typeText("781260")
                let commonTyped = ProcessInfo.processInfo.systemUptime
                let capped = app.descendants(matching: .any).matching(identifier: "nuwa.drawer.searchCount")
                    .matching(NSPredicate(format: "label ENDSWITH %@", " 80")).firstMatch
                XCTAssertTrue(capped.waitForExistence(timeout: 18), "Expected the full disk search window")
                let hit = rows.matching(NSPredicate(format: "label CONTAINS %@", "781260")).firstMatch
                XCTAssertTrue(hit.waitForExistence(timeout: 5), "The visible snippet must contain the shared term")
                XCTAssertLessThanOrEqual(rows.count, 80)
                let commonFound = ProcessInfo.processInfo.systemUptime
                denseMetrics += " common_body_hits=80 common_body_search_ms=\(Int((commonFound - commonTyped) * 1000))"
                clear.tap()
                field.tap()
            }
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
            let timeline = app.collectionViews["nuwa.timeline.collectionView"]
            XCTAssertTrue(timeline.waitForExistence(timeout: 15))
            let header = app.staticTexts.matching(identifier: "nuwa.header.title")
                .matching(NSPredicate(format: "label == %@", title)).firstMatch
            XCTAssertTrue(header.waitForExistence(timeout: 10), "Search opened a different session")
            let opened = ProcessInfo.processInfo.systemUptime
            if dense {
                let jumped = app.staticTexts.matching(identifier: "nuwa.scale.jump")
                    .matching(NSPredicate(format: "label == %@", marker)).firstMatch
                XCTAssertTrue(jumped.waitForExistence(timeout: 10), "The target assistant reply did not handle the jump")
                XCTAssertTrue(timeline.frame.intersects(jumped.frame), "The jump target must be in the viewport")
                let confirmed = ProcessInfo.processInfo.systemUptime
                denseMetrics += " jump_verified=1 jump_ui_ms=\(Int((confirmed - found) * 1000))"
            }
            XCTAssertEqual(app.state, .runningForeground)
            print("[NUWA_SCALE] reopen=\(reopening) catalog=300000 messages=\(messages) " +
                  "ready_ms=\(Int((ready - start) * 1000)) search_ui_ms=\(Int((found - typed) * 1000)) " +
                  "open_ui_ms=\(Int((opened - found) * 1000)) title_hits=300000 " +
                  "title_search_ms=\(Int((titleFound - titleTyped) * 1000)) \(runner) \(appPhases) " +
                  "profile=\(profile) full_chats=\(fullChats)\(denseMetrics)")
            app.terminate()
        }
    }
}
#endif
