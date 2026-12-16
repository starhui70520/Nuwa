#if NUWA_STUDIO_LAB
import XCTest

/// The dedicated build includes only this case. All selection, pagination and
/// search actions below use the same controls and gestures as an iPhone user.
final class StudioScaleUITests: XCTestCase {
    private lazy var app = XCUIApplication()
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private func ms(_ start: TimeInterval) -> Int { Int((now - start) * 1000) }
    private var probe: XCUIElement { app.staticTexts["nuwa.studio.window"] }
    private var rows: XCUIElementQuery { app.buttons.matching(identifier: "nuwa.drawer.sessionRow") }

    func testStudioDrawer300kSessions270kBindings() throws {
        continueAfterFailure = false
        let run = UUID().uuidString
        defer { app.terminate() }

        try launch(run, reopen: false)
        let role = app.buttons.matching(identifier: "nuwa.drawer.characterRow")
            .matching(NSPredicate(format: "label CONTAINS %@", "Orbit")).firstMatch
        XCTAssertTrue(role.waitForExistence(timeout: 8))
        let start = now
        role.tap()
        // Atlas 0 is a newer grouped role chat. Old direct chats are pinned.
        // Neither may displace the newest independent conversation, Atlas 8.
        try verifyReply(8, header: "Orbit")
        print("[NUWA_STUDIO] stage=character session=8 open_ms=\(ms(start))")
        try openDrawer()
        try setProject(expanded: true)
        try scrollAndOpen(project: true)
        app.terminate()

        try launch(run, reopen: true)
        try setProject(expanded: false)
        try scrollAndOpen(project: false)
        try openDrawer()
        try searchAndJump()
        XCTAssertEqual(app.state, .runningForeground)
    }

    private func launch(_ run: String, reopen: Bool) throws {
        app.launchArguments = ["-NUWA_UI_TEST_STRESS", "-NUWA_STUDIO_LAB", "-NUWA_SCALE_RUN", run]
        if reopen { app.launchArguments.append("-NUWA_SCALE_REOPEN") }
        let start = now
        app.launch()
        let timing = app.staticTexts["nuwa.scale.startup"]
        XCTAssertTrue(timing.waitForExistence(timeout: reopen ? 90 : 420), "Missing complete disk catalog")
        let ready = ms(start)
        let trace = parse(timing.label)
        let seed = try XCTUnwrap(trace["seed_ms"])
        let catalog = try XCTUnwrap(trace["catalog_read_decode_ms"])
        let opening = now
        try openDrawer()
        let drawer = ms(opening)
        let state = parse(probe.label)
        let expected = ["catalog": 300_000, "bindings": 270_000, "ordinary": 30_000,
                        "grouped": 240_000, "projects": 32, "first": 7_504, "chats": 120]
        for (key, expectedValue) in expected { XCTAssertEqual(state[key], expectedValue, key) }
        let read = try XCTUnwrap(state["read_ms"])
        XCTAssertGreaterThanOrEqual(read, 0)
        let counts = expected.keys.sorted().map { "\($0)=\(state[$0] ?? -1)" }.joined(separator: " ")
        let stage = reopen ? "reopen" : "initial"
        print("[NUWA_STUDIO] stage=\(stage) \(counts) read_ms=\(read) ready_ms=\(ready) " +
              "seed_ms=\(seed) catalog_ms=\(catalog) drawer_ms=\(drawer)")
    }

    private func parse(_ label: String) -> [String: Int] {
        var values: [String: Int] = [:]
        for pair in label.split(separator: " ") {
            let parts = pair.split(separator: "=")
            if parts.count == 2 { values[String(parts[0])] = Int(parts[1]) }
        }
        return values
    }

    private func openDrawer() throws {
        let button = app.buttons["nuwa.header.drawerButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()
        XCTAssertTrue(probe.waitForExistence(timeout: 30), "Drawer index did not publish")
        let state = parse(probe.label)
        XCTAssertEqual(state["chats"], 120)
        XCTAssertTrue([0, 120].contains(try XCTUnwrap(state["project"])), "Unexpected initial project window")
    }

    private func setProject(expanded: Bool) throws {
        let project = app.buttons.matching(identifier: "nuwa.drawer.projectRow")
            .matching(NSPredicate(format: "label CONTAINS %@", "Shelf 0")).firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 10))
        let target = expanded ? 120 : 0
        if parse(probe.label)["project"] != target { project.tap() }
        let updated = app.staticTexts.matching(identifier: "nuwa.studio.window")
            .matching(NSPredicate(format: "label CONTAINS %@", " project=\(target) ")).firstMatch
        XCTAssertTrue(updated.waitForExistence(timeout: 8))
        if expanded {
            let newest = rows.matching(NSPredicate(format: "label CONTAINS %@", "Atlas 0")).firstMatch
            XCTAssertTrue(newest.waitForExistence(timeout: 8))
            XCTAssertTrue(newest.isHittable, "The most recent grouped character chat must lead Shelf 0")
        }
    }

    /// Read a single accessibility snapshot after a fling. LazyVStack may expose
    /// prefetched off-screen rows. Require a row in the central viewport and
    /// re-query it for a real hit test before tapping.
    private func visibleRow(_ node: XCUIElementSnapshot, center: CGRect,
                            project: Bool, offsets: Range<Int>) -> (String, Int)? {
        if node.identifier == "nuwa.drawer.sessionRow", center.contains(CGPoint(x: node.frame.midX, y: node.frame.midY)),
           let start = node.label.range(of: "Atlas ")?.upperBound,
           let i = Int(node.label[start...].prefix(while: { $0.isNumber })) {
            if project {
                let offset = (i / 320) * 8 + i % 10
                if (i / 10) % 32 == 0, (1...7).contains(i % 10), offsets.contains(offset) {
                    return (node.label, i)
                }
            } else if i % 10 == 9, offsets.contains(i / 10) {
                return (node.label, i)
            }
        }
        for child in node.children {
            if let match = visibleRow(child, center: center, project: project, offsets: offsets) { return match }
        }
        return nil
    }

    private func scrollAndOpen(project: Bool) throws {
        let stage = project ? "project" : "ordinary"
        let key = project ? "project" : "chats"
        let frame = app.frame
        let center = frame.insetBy(dx: 0, dy: frame.height * 0.25)
        let start = now
        var second: (index: Int, elapsed: Int)?
        var slow = false
        for swipe in 1...36 {
            app.swipeUp(velocity: slow ? .slow : .fast)
            let state = parse(probe.label)
            XCTAssertEqual(state[project ? "chats" : "project"], project ? 120 : 0)
            let limit = try XCTUnwrap(state[key])
            let offsets = second == nil ? 120..<240 : 240..<360
            guard limit >= offsets.upperBound else { continue }
            slow = true
            guard let (label, index) = visibleRow(try app.snapshot(), center: center,
                                                  project: project, offsets: offsets) else { continue }
            let row = rows.matching(NSPredicate(format: "label == %@", label)).firstMatch
            guard row.exists, row.isHittable else { continue }
            guard let page2 = second else {
                second = (index, ms(start))
                slow = false
                continue
            }
            let page3 = ms(start)
            let opening = now
            row.tap()
            try verifyReply(index, header: "Atlas \(index)")
            print("[NUWA_STUDIO] stage=\(stage) session=\(index) cap=\(limit) swipes=\(swipe) " +
                  "page2_session=\(page2.index) page2_ms=\(page2.elapsed) page3_ms=\(page3) open_ms=\(ms(opening))")
            return
        }
        XCTFail("No hittable third-page row in \(stage) after 36 gestures")
    }

    private func verifyReply(_ index: Int, header: String, query: String? = nil) throws {
        let title = app.staticTexts.matching(identifier: "nuwa.header.title")
            .matching(NSPredicate(format: "label == %@", header)).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 12))
        let timeline = app.collectionViews["nuwa.timeline.collectionView"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 15))
        let expected = query.map { "Reply \(index) \($0) \($0)" } ?? "Reply \(index) -"
        let reply = app.staticTexts.matching(identifier: "nuwa.studio.reply")
            .matching(NSPredicate(format: "label == %@", expected)).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 12), "Different reply or unhandled search jump")
        XCTAssertTrue(timeline.frame.intersects(reply.frame))
    }

    private func searchAndJump() throws {
        let field = app.textFields["nuwa.drawer.searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText("Atlas")
        let typedTitle = now
        let titles = app.descendants(matching: .any).matching(identifier: "nuwa.drawer.searchCount")
            .matching(NSPredicate(format: "label ENDSWITH %@", "300000")).firstMatch
        XCTAssertTrue(titles.waitForExistence(timeout: 20))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(rows.count, 120)
        let titleMS = ms(typedTitle)
        let clear = app.buttons["nuwa.drawer.clearSearch"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.tap()
        field.tap()
        let marker = "895731402"
        field.typeText(marker)
        let typed = now
        let row = rows.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@ AND label CONTAINS %@",
                                           "Orbit", "Atlas 299990", marker)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "Missing grouped character body hit")
        XCTAssertEqual(rows.count, 1)
        let search = ms(typed)
        let jump = now
        row.tap()
        try verifyReply(299_990, header: "Orbit", query: marker)
        print("[NUWA_STUDIO] stage=search title_hits=300000 body_hits=1 session=299990 jump=1 " +
              "title_ms=\(titleMS) search_ms=\(search) jump_ms=\(ms(jump))")
    }
}
#endif
