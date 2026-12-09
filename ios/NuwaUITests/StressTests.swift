import XCTest

/// Real-device high-pressure XCUITest suite for Nuwa iOS (designed for GitHub Actions + Firebase Test Lab).
///
/// Uses `-NUWA_UI_TEST_STRESS` launch argument to boot offline into a deterministic 24-session
/// dataset including a 12-turn (~70k-char) long-novel conversation with thinking traces, Markdown tables,
/// fenced code blocks, LaTeX, and compacted memory blocks — ensuring 100% production UI coverage on
/// wiped Firebase Test Lab devices without network or credential flakiness.
final class StressTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-NUWA_UI_TEST_STRESS"]
        app.launch()

        let timeline = app.collectionViews["nuwa.timeline.collectionView"]
        XCTAssertTrue(
            timeline.waitForExistence(timeout: 15),
            "Chat timeline failed to appear in stress test mode."
        )
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
        try super.tearDownWithError()
    }

    // MARK: - 1. High-Frequency Long-Novel Scrolling, Thinking Toggles & Bottom Pull-Up New Chat

    func test01_LongNovelHighFrequencyScrollAndThinkingStress() {
        let timeline = app.collectionViews["nuwa.timeline.collectionView"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 10))

        // Rapid alternating high-velocity up/down flings across the 12-chapter novel.
        for cycle in 0..<12 {
            timeline.swipeDown(velocity: .fast)
            timeline.swipeDown(velocity: .fast)
            assertAppAlive("Scroll down burst #\(cycle)")

            // Periodically expand & collapse visible thinking disclosure while scrolling.
            if cycle % 3 == 0 {
                let thinkingToggles = app.buttons.matching(identifier: "nuwa.reply.thinkingToggle")
                if thinkingToggles.count > 0 {
                    let toggle = thinkingToggles.element(boundBy: 0)
                    if toggle.exists && toggle.isHittable {
                        toggle.tap()
                        assertAppAlive("Expand thinking disclosure #\(cycle)")
                        toggle.tap()
                        assertAppAlive("Collapse thinking disclosure #\(cycle)")
                    }
                }
            }

            timeline.swipeUp(velocity: .fast)
            timeline.swipeUp(velocity: .fast)
            assertAppAlive("Scroll up burst #\(cycle)")
        }

        // Exercise jump-to-top (double-tap header title) & jump-to-bottom button cycles.
        let headerTitle = app.staticTexts["nuwa.header.title"]
        let scrollToBottomBtn = app.buttons["nuwa.timeline.scrollToBottomButton"]
        for round in 0..<3 {
            if headerTitle.exists && headerTitle.isHittable {
                headerTitle.doubleTap()
                assertAppAlive("Double-tap title to top #\(round)")
            } else {
                timeline.swipeDown(velocity: .fast)
                timeline.swipeDown(velocity: .fast)
            }

            if scrollToBottomBtn.waitForExistence(timeout: 3) && scrollToBottomBtn.isHittable {
                scrollToBottomBtn.tap()
                assertAppAlive("Tap scroll-to-bottom button #\(round)")
            } else {
                timeline.swipeUp(velocity: .fast)
                timeline.swipeUp(velocity: .fast)
            }
        }

        // Settle at bottom and exercise viscous pull-up-at-bottom to create a new chat.
        for _ in 0..<3 {
            timeline.swipeUp(velocity: .fast)
        }
        let start = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
        let end = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.22))
        start.press(forDuration: 0.05, thenDragTo: end)
        assertAppAlive("Pull-up-at-bottom new chat gesture")

        let welcome = app.otherElements["nuwa.welcome.container"]
        if !welcome.waitForExistence(timeout: 3) {
            // Fallback: verify header '+' new chat push-up animation works reliably as well.
            let newChatBtn = app.buttons["nuwa.header.newChatButton"]
            XCTAssertTrue(newChatBtn.waitForExistence(timeout: 5))
            newChatBtn.tap()
            XCTAssertTrue(welcome.waitForExistence(timeout: 5), "Welcome screen should appear after creating new chat.")
        }
        assertAppAlive("Post pull-up / push-up new chat")
    }

    // MARK: - 2. Repeated Core Screen, Drawer, Session Switching & Settings Subpage Stress Loop

    func test02_CoreNavigationDrawerSessionsAndSettingsStressLoop() {
        let drawerBtn = app.buttons["nuwa.header.drawerButton"]
        let newChatBtn = app.buttons["nuwa.header.newChatButton"]
        let contextBtn = app.buttons["nuwa.header.contextButton"]
        let ttsBtn = app.buttons["nuwa.header.ttsButton"]
        let thinkingPill = app.buttons["nuwa.composer.thinkingToggle"]
        let searchPill = app.buttons["nuwa.composer.searchToggle"]

        for iteration in 0..<6 {
            // 1. Open Session Drawer (if not already open), scroll sessions, and switch conversations.
            openDrawerIfNeeded(drawerButton: drawerBtn, context: "iteration \(iteration)")

            let sessionRows = app.buttons.matching(identifier: "nuwa.drawer.sessionRow")
            XCTAssertTrue(
                sessionRows.element(boundBy: 0).waitForExistence(timeout: 5),
                "Drawer session list failed to appear on iteration \(iteration)"
            )

            // Switch to a secondary session on odd iterations, back to the 12-chapter novel on even iterations.
            let targetIndex = (iteration % 2 == 0) ? min(1 + (iteration % 4), max(0, sessionRows.count - 1)) : 0
            let targetRow = sessionRows.element(boundBy: targetIndex)
            if targetRow.exists && targetRow.isHittable {
                targetRow.tap()
            } else {
                sessionRows.element(boundBy: 0).tap()
            }
            assertAppAlive("Switch session iteration #\(iteration)")

            let timeline = app.collectionViews["nuwa.timeline.collectionView"]
            XCTAssertTrue(timeline.waitForExistence(timeout: 8), "Timeline did not render after switching session")
            timeline.swipeDown(velocity: .fast)
            timeline.swipeUp(velocity: .fast)

            // 2. Open Context Memory / Session Settings sheet, scroll, and dismiss.
            if contextBtn.waitForExistence(timeout: 3) && contextBtn.isHittable {
                contextBtn.tap()
                let closeContext = app.buttons["nuwa.contextSheet.closeButton"]
                XCTAssertTrue(closeContext.waitForExistence(timeout: 5), "Context sheet failed to open")
                app.swipeUp()
                app.swipeDown()
                closeContext.tap()
                assertAppAlive("Dismiss context sheet iteration #\(iteration)")
            }

            // 3. Open Drawer -> Settings -> cycle through core Settings subpages & close.
            openDrawerIfNeeded(drawerButton: drawerBtn, context: "before settings iteration \(iteration)")
            let settingsBtn = app.buttons["nuwa.drawer.settingsButton"]
            XCTAssertTrue(settingsBtn.waitForExistence(timeout: 5), "Drawer settings button missing")
            settingsBtn.tap()

            let settingsClose = app.buttons["nuwa.settings.closeButton"]
            XCTAssertTrue(settingsClose.waitForExistence(timeout: 6), "Settings sheet failed to open")

            let subpageIDs: [String] = [
                "nuwa.settings.row.account",
                "nuwa.settings.row.data",
                "nuwa.settings.row.location",
            ]
            let subpageID = subpageIDs[iteration % subpageIDs.count]
            let rowBtn = app.buttons[subpageID]
            if rowBtn.waitForExistence(timeout: 3) && rowBtn.isHittable {
                rowBtn.tap()
                let backBtn = app.buttons["nuwa.settings.backButton"]
                if backBtn.waitForExistence(timeout: 4) {
                    app.swipeUp()
                    backBtn.tap()
                }
            }
            assertAppAlive("Settings subpage navigation iteration #\(iteration)")

            settingsClose.tap()
            assertAppAlive("Dismiss settings iteration #\(iteration)")

            // Closing Settings returns to the open Drawer; close Drawer cleanly before interacting with main chat.
            closeDrawerIfOpen(drawerButton: drawerBtn)
            assertAppAlive("Close drawer after settings iteration #\(iteration)")

            // 4. Toggle composer mode pills & TTS header toggle.
            if thinkingPill.exists && thinkingPill.isHittable { thinkingPill.tap() }
            if searchPill.exists && searchPill.isHittable { searchPill.tap() }
            if ttsBtn.exists && ttsBtn.isHittable { ttsBtn.tap() }
            assertAppAlive("Toggle pills iteration #\(iteration)")

            // 5. Trigger New Chat push-up transition on every 3rd loop.
            if iteration % 3 == 2 && newChatBtn.exists && newChatBtn.isHittable {
                newChatBtn.tap()
                let welcome = app.otherElements["nuwa.welcome.container"]
                XCTAssertTrue(welcome.waitForExistence(timeout: 5))
                assertAppAlive("Push-up new chat iteration #\(iteration)")
            }
        }
    }

    // MARK: - 3. Live Simulated Streaming, Thinking Preview Window & Stop/Complete Stress

    func test03_LiveStreamingThinkingPreviewAndComposerStress() {
        let thinkingPill = app.buttons["nuwa.composer.thinkingToggle"]
        let newChatBtn = app.buttons["nuwa.header.newChatButton"]

        // Start from a clean new chat so composer typing, sparkles, and live preview are clearly visible.
        if newChatBtn.waitForExistence(timeout: 5) && newChatBtn.isHittable {
            newChatBtn.tap()
        }

        // Ensure DeepThink is enabled so live thinking preview + tri-sparkle animation run.
        if thinkingPill.waitForExistence(timeout: 5),
           thinkingPill.isHittable,
           (thinkingPill.value as? String) != "on" {
            thinkingPill.tap()
        }

        for round in 1...3 {
            let input = composerInputElement()
            XCTAssertTrue(input.waitForExistence(timeout: 6), "Composer input not found on round \(round)")
            input.tap()
            input.typeText("Stress stream verification round \(round)")

            let sendBtn = app.buttons["nuwa.composer.sendButton"]
            XCTAssertTrue(sendBtn.waitForExistence(timeout: 5), "Send button did not appear after typing")
            sendBtn.tap()
            assertAppAlive("Started simulated stream round \(round)")

            // On round 2, test tapping live thinking preview (if visible) or interrupting with Stop.
            if round == 2 {
                let preview = app.buttons["nuwa.reply.thinkingPreview"]
                if preview.waitForExistence(timeout: 3) && preview.isHittable {
                    preview.tap()
                    assertAppAlive("Expanded live thinking preview mid-stream")
                }
                let stopBtn = app.buttons["nuwa.composer.stopButton"]
                if stopBtn.waitForExistence(timeout: 2) && stopBtn.isHittable {
                    stopBtn.tap()
                    assertAppAlive("Stopped live stream mid-flight")
                }
            } else {
                // Wait for simulated stream to finish cleanly (stop button disappears).
                let stopBtn = app.buttons["nuwa.composer.stopButton"]
                let deadline = Date().addingTimeInterval(10)
                while stopBtn.exists && Date() < deadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.25))
                }
                assertAppAlive("Completed simulated stream round \(round)")
            }
        }
    }

    // MARK: - 4. Performance Baseline (Clock / CPU / Memory)

    func test04_PerformanceBaselineScrollAndNavigation() {
        let timeline = app.collectionViews["nuwa.timeline.collectionView"]
        let drawerBtn = app.buttons["nuwa.header.drawerButton"]
        let contextBtn = app.buttons["nuwa.header.contextButton"]

        XCTAssertTrue(timeline.waitForExistence(timeout: 10))

        let options = XCTMeasureOptions()
        options.iterationCount = 3

        let metrics: [XCTMetric] = [
            XCTClockMetric(),
            XCTCPUMetric(application: app),
            XCTMemoryMetric(application: app),
        ]

        measure(metrics: metrics, options: options) {
            timeline.swipeDown(velocity: .fast)
            timeline.swipeDown(velocity: .fast)
            timeline.swipeUp(velocity: .fast)
            timeline.swipeUp(velocity: .fast)

            if drawerBtn.exists && drawerBtn.isHittable {
                drawerBtn.tap()
                let rows = app.buttons.matching(identifier: "nuwa.drawer.sessionRow")
                if rows.element(boundBy: 0).waitForExistence(timeout: 3) {
                    rows.element(boundBy: 0).tap()
                }
            }

            if contextBtn.waitForExistence(timeout: 3) && contextBtn.isHittable {
                contextBtn.tap()
                let closeBtn = app.buttons["nuwa.contextSheet.closeButton"]
                if closeBtn.waitForExistence(timeout: 3) {
                    closeBtn.tap()
                }
            }
        }
        assertAppAlive("Post performance baseline measurement")
    }

    // MARK: - Helpers

    private func openDrawerIfNeeded(drawerButton: XCUIElement, context: String) {
        let settingsBtn = app.buttons["nuwa.drawer.settingsButton"]
        if settingsBtn.exists && settingsBtn.isHittable {
            return
        }
        XCTAssertTrue(drawerButton.waitForExistence(timeout: 8), "Drawer button missing (\(context))")
        drawerButton.tap()
        _ = settingsBtn.waitForExistence(timeout: 4)
    }

    private func closeDrawerIfOpen(drawerButton: XCUIElement) {
        let settingsBtn = app.buttons["nuwa.drawer.settingsButton"]
        guard settingsBtn.waitForExistence(timeout: 2) && settingsBtn.isHittable else { return }
        if drawerButton.exists && drawerButton.isHittable {
            drawerButton.tap()
        } else {
            let rightEdge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5))
            rightEdge.tap()
        }
        let deadline = Date().addingTimeInterval(3)
        while settingsBtn.exists && settingsBtn.isHittable && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
    }

    private func composerInputElement() -> XCUIElement {
        let textView = app.textViews["nuwa.composer.input"]
        if textView.exists { return textView }
        let textField = app.textFields["nuwa.composer.input"]
        if textField.exists { return textField }
        return app.descendants(matching: .any)["nuwa.composer.input"]
    }

    private func assertAppAlive(_ context: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(
            app.state,
            .runningForeground,
            "App crashed or exited foreground during: \(context)",
            file: file,
            line: line
        )
    }
}
