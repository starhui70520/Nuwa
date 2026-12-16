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
            let welcome = app.otherElements["nuwa.welcome.container"]
            XCTAssertTrue(welcome.waitForExistence(timeout: reopening ? 90 : 480),
                          "History must finish seeding or cold loading all 300,000 rows")
            let ready = ProcessInfo.processInfo.systemUptime

            let drawer = app.buttons["nuwa.header.drawerButton"]
            XCTAssertTrue(drawer.waitForExistence(timeout: 10))
            drawer.tap()
            let field = app.textFields["nuwa.drawer.searchField"]
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            // Neither marker occurs in a title or an in-memory session.
            let marker = reopening ? "884219756" : "997534128"
            let title = reopening ? "Atlas 99999" : "Atlas 299999"
            field.typeText(marker)
            let typed = ProcessInfo.processInfo.systemUptime
            let rows = app.buttons.matching(identifier: "nuwa.drawer.sessionRow")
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
                  "open_ui_ms=\(Int((opened - found) * 1000))")
            app.terminate()
        }
    }
}
