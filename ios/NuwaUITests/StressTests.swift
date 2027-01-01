//
//  StressTests.swift
//  NuwaUITests
//
//  模块职责：针对真机与模拟器极限负载数据集（1,200 轮主会话 + 600 轮副会话 + 50,000 历史抽屉会话）执行高强度交互折磨测试与 CPU/内存/时钟基准度量。
//  调用链与依赖：StressTests (XCTest Runner) -> XCUIApplication (`-NUWA_UI_TEST_STRESS`) ->
//              聊天时间线 / 图片灯箱 / 侧边栏抽屉与上下文记忆面板 / 视觉模式(Liquid Glass)与字号外观设置 / 离线流式模拟器 / 角色工坊 1v1 IM 气泡。
//  核心约束：
//  1. 仅在 `!NUWA_STUDIO_LAB` 构建下启用；应用必须在 25 秒内于超大规模离线数据集下完成首屏时间线可交互挂载，且全流程严禁发生崩溃或退后台；
//  2. 侧边栏高速滚动后，会话行底部严禁穿透或重叠至左下角用户资料栏（`profileButton`）下方；1v1 角色直聊模式必须隐藏上下文环与新建会话按钮并渲染多气泡回复。
//

#if !NUWA_STUDIO_LAB
import XCTest

/// Nuwa iOS 极限规模真机 XCUITest 折磨压测与性能基准套件。
///
/// 通过 `-NUWA_UI_TEST_STRESS` 启动离线大规模生产级合成数据集：
/// - 主会话 #0：1,200 轮（2,400 条消息，超 200 万字符），含思考链、表格、代码围栏、LaTeX 公式、16+ 张本地高清 JPEG 附件及 12 段压缩记忆；
/// - 副会话 #1：600 轮（1,200 条消息，约 100 万字符），用于跨大体积会话乒乓切换压测；
/// - 侧边栏抽屉共 50,000 条跨日期分桶的历史会话。
///
/// 设计用于 Firebase Test Lab 多档硬件阶梯验证（iPhone 16 Pro 8GB -> iPhone SE 3 4GB）。
final class StressTests: XCTestCase {
    private var app: XCUIApplication!

    /// 以极限压测参数启动应用，并断言 2,400 消息时间线在 25 秒超时前成功呈现。
    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-NUWA_UI_TEST_STRESS"]
        app.launch()

        let timeline = app.collectionViews["nuwa.timeline.collectionView"]
        XCTAssertTrue(
            timeline.waitForExistence(timeout: 25),
            "Chat timeline failed to appear under 1,200-turn + 50,000-session extreme load."
        )
    }

    /// 终止宿主被测应用进程并释放引用。
    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
        try super.tearDownWithError()
    }

    // MARK: - 1. 1,200-Turn Mega Novel Violent Scroll, Image Lightbox, Thinking Toggles & Pull-Up New Chat

    /// 压测一：在 1,200 轮巨型长篇会话上连续执行原图灯箱缩放、18 轮双向暴力快滑、思考块折叠切换、双击标题回顶/悬浮回底及底部粘滞上拉新建对话。
    func test01_Extreme1200TurnNovelScrollImageAndDisclosureTorture() {
        let timeline = app.collectionViews["nuwa.timeline.collectionView"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 15))

        // Open & zoom MULTIPLE distinct real 1600x1200 JPEG attachment thumbnails across turns to stress ImageLightboxOverlay + AttachmentStore.
        for lightCycle in 0..<3 {
            let thumbs = app.buttons.matching(identifier: "nuwa.message.imageThumbnail")
            if thumbs.count > 0 {
                let targetIdx = min(lightCycle, thumbs.count - 1)
                let thumb = thumbs.element(boundBy: targetIdx)
                if thumb.waitForExistence(timeout: 4) && thumb.isHittable {
                    thumb.tap()
                    let zoomBtn = app.buttons["nuwa.lightbox.zoomButton"]
                    let closeBtn = app.buttons["nuwa.lightbox.closeButton"]
                    if zoomBtn.waitForExistence(timeout: 4) && zoomBtn.isHittable {
                        zoomBtn.tap()
                        assertAppAlive("Zoomed full-res image lightbox #\(lightCycle)")
                        zoomBtn.tap()
                    }
                    if closeBtn.waitForExistence(timeout: 4) && closeBtn.isHittable {
                        closeBtn.tap()
                    }
                    assertAppAlive("Dismissed image lightbox #\(lightCycle)")
                }
            }
            timeline.swipeDown(velocity: .fast)
        }

        // 24 rapid alternating violent up/down flings across 2,400 cells + periodic thinking toggles.
        for cycle in 0..<18 {
            timeline.swipeDown(velocity: .fast)
            timeline.swipeDown(velocity: .fast)
            assertAppAlive("1200-turn scroll down burst #\(cycle)")

            if cycle % 4 == 0 {
                let toggles = app.buttons.matching(identifier: "nuwa.reply.thinkingToggle")
                if toggles.count > 0 {
                    let toggle = toggles.element(boundBy: 0)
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
            assertAppAlive("1200-turn scroll up burst #\(cycle)")
        }

        // Double-tap header title jump-to-top <-> floating scroll-to-bottom sweeps across 2,400 cells.
        let headerTitle = app.staticTexts["nuwa.header.title"]
        let scrollToBottomBtn = app.buttons["nuwa.timeline.scrollToBottomButton"]
        for round in 0..<3 {
            if headerTitle.exists && headerTitle.isHittable {
                headerTitle.doubleTap()
                assertAppAlive("Double-tap jump-to-top across 2,400 cells #\(round)")
            } else {
                timeline.swipeDown(velocity: .fast)
                timeline.swipeDown(velocity: .fast)
            }

            if scrollToBottomBtn.waitForExistence(timeout: 4) && scrollToBottomBtn.isHittable {
                scrollToBottomBtn.tap()
                assertAppAlive("Tap scroll-to-bottom across 2,400 cells #\(round)")
            } else {
                timeline.swipeUp(velocity: .fast)
                timeline.swipeUp(velocity: .fast)
            }
        }

        // Viscous pull-up-at-bottom new chat gesture & bottom-to-top push-up transition.
        for _ in 0..<3 {
            timeline.swipeUp(velocity: .fast)
        }
        let start = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
        let end = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.20))
        start.press(forDuration: 0.05, thenDragTo: end)
        assertAppAlive("Viscous pull-up-at-bottom new chat gesture")

        let welcome = app.otherElements["nuwa.welcome.container"]
        if !welcome.waitForExistence(timeout: 3) {
            let newChatBtn = app.buttons["nuwa.header.newChatButton"]
            XCTAssertTrue(newChatBtn.waitForExistence(timeout: 5))
            newChatBtn.tap()
            XCTAssertTrue(welcome.waitForExistence(timeout: 5), "Welcome screen failed to appear after creating new chat.")
        }
        assertAppAlive("Post pull-up / push-up new chat")
    }

    // MARK: - 2. 1,200-Turn <-> 600-Turn Mega Session Ping-Pong & 50,000-Session Drawer/Search Torture

    /// 压测二：在 1,200 轮会话、600 轮会话与懒加载归档会话间高频乒乓切换，穿插 50,000 会话抽屉快滑、12 段上下文记忆面板开关与实时搜索。
    func test02_MegaSessionPingPongAnd50kDrawerSearchTorture() {
        let drawerBtn = app.buttons["nuwa.header.drawerButton"]
        let contextBtn = app.buttons["nuwa.header.contextButton"]
        let newChatBtn = app.buttons["nuwa.header.newChatButton"]

        for iteration in 0..<6 {
            openDrawerIfNeeded(drawerButton: drawerBtn, context: "50k drawer iteration \(iteration)")

            let sessionRows = app.buttons.matching(identifier: "nuwa.drawer.sessionRow")
            XCTAssertTrue(
                sessionRows.element(boundBy: 0).waitForExistence(timeout: 8),
                "50,000-session drawer failed to appear on iteration \(iteration)"
            )

            // Stress scrolling inside the 50,000-session sidebar on iteration 0 & 3.
            if iteration == 0 || iteration == 3 {
                let drawerStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.72))
                let drawerUp = app.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.25))
                for _ in 0..<3 {
                    drawerStart.press(forDuration: 0.02, thenDragTo: drawerUp)
                }
                assertAppAlive("Scroll 50,000-session drawer iteration #\(iteration)")
                for _ in 0..<3 {
                    drawerUp.press(forDuration: 0.02, thenDragTo: drawerStart)
                }
            }

            // Ping-pong between Session #1 (600 turns / 1,200 msgs), archived metadataOnly session, and Session #0 (1,200 turns / 2,400 msgs).
            let targetIndex: Int
            switch iteration % 3 {
            case 0: targetIndex = 1 // 600-turn mega session
            case 1: targetIndex = min(3, max(0, sessionRows.count - 1)) // lazy-materialized archive session
            default: targetIndex = 0 // 1,200-turn mega session
            }
            let row = sessionRows.element(boundBy: targetIndex)
            if row.exists && row.isHittable {
                row.tap()
            } else {
                sessionRows.element(boundBy: 0).tap()
            }
            assertAppAlive("Mega session switch iteration #\(iteration)")

            let timeline = app.collectionViews["nuwa.timeline.collectionView"]
            XCTAssertTrue(timeline.waitForExistence(timeout: 12), "Timeline failed to load after mega session switch")
            timeline.swipeDown(velocity: .fast)
            timeline.swipeUp(velocity: .fast)

            // Open Context Memory sheet with 12 compaction spans on even loops.
            if iteration % 2 == 0, contextBtn.waitForExistence(timeout: 4), contextBtn.isHittable {
                contextBtn.tap()
                let closeContext = app.buttons["nuwa.contextSheet.closeButton"]
                XCTAssertTrue(closeContext.waitForExistence(timeout: 6), "Context sheet failed to open")
                app.swipeUp()
                app.swipeDown()
                closeContext.tap()
                assertAppAlive("Dismiss 12-span context sheet iteration #\(iteration)")
            }

            if iteration == 2 && newChatBtn.exists && newChatBtn.isHittable {
                newChatBtn.tap()
                let welcome = app.otherElements["nuwa.welcome.container"]
                XCTAssertTrue(welcome.waitForExistence(timeout: 5))
                assertAppAlive("Push-up new chat during mega ping-pong")
            }
        }

        // Exercise live search across 50,000 sessions in the drawer.
        openDrawerIfNeeded(drawerButton: drawerBtn, context: "before 50k search")
        let searchField = app.textFields["nuwa.drawer.searchField"]
        if searchField.waitForExistence(timeout: 5) && searchField.isHittable {
            searchField.tap()
            searchField.typeText("SwiftUI")
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            assertAppAlive("Search across 50,000 sessions")
        }
        closeDrawerIfOpen(drawerButton: drawerBtn)
        assertAppAlive("Close drawer after 50,000-session search")
    }

    // MARK: - 3. Dynamic Visual Mode (Liquid Glass / Smooth), Theme & Font-Size Re-Layout Torture on 1,200 Turns

    /// 压测三：在 1,200 轮会话挂载状态下动态切换视觉层级（Liquid Glass / 流畅 / 自动）、字号（22/12/16px）、深浅色外观及设置二级子页以压测全量重排重绘。
    func test03_DynamicVisualTierThemeAndFontSizeReLayoutTorture() {
        let drawerBtn = app.buttons["nuwa.header.drawerButton"]
        let timeline = app.collectionViews["nuwa.timeline.collectionView"]

        // 1. Switch Visual Mode: visual (Liquid Glass) -> violent scroll -> smooth -> violent scroll -> auto.
        for mode in ["visual", "smooth", "auto"] {
            openSettings(drawerButton: drawerBtn)
            chooseVisualMode(mode)
            closeSettingsAndDrawer(drawerButton: drawerBtn)

            XCTAssertTrue(timeline.waitForExistence(timeout: 10))
            for _ in 0..<4 {
                timeline.swipeDown(velocity: .fast)
                timeline.swipeUp(velocity: .fast)
            }
            assertAppAlive("Violent scroll on 1,200 turns under visual mode \(mode)")
        }

        // 2. Switch Font Size (22px -> scroll -> 12px -> scroll -> 16px) & Dark/Light Appearance on 1,200 turns.
        for fontId in ["22", "12", "16"] {
            openSettings(drawerButton: drawerBtn)
            selectSettingsDropdown(rowIdentifier: "nuwa.settings.row.fontSize", optionId: fontId)
            closeSettingsAndDrawer(drawerButton: drawerBtn)

            XCTAssertTrue(timeline.waitForExistence(timeout: 10))
            timeline.swipeDown(velocity: .fast)
            timeline.swipeUp(velocity: .fast)
            assertAppAlive("Re-layout 1,200 turns at font size \(fontId)px")
            assertComposerSlots(action: app.buttons["nuwa.composer.voiceButton"])
        }

        for themeId in ["dark", "light", "system"] {
            openSettings(drawerButton: drawerBtn)
            selectSettingsDropdown(rowIdentifier: "nuwa.settings.row.appearance", optionId: themeId)
            closeSettingsAndDrawer(drawerButton: drawerBtn)

            XCTAssertTrue(timeline.waitForExistence(timeout: 10))
            timeline.swipeDown(velocity: .fast)
            timeline.swipeUp(velocity: .fast)
            assertAppAlive("Re-render 1,200 turns under appearance \(themeId)")
        }

        // 3. Cycle through Settings subpages (Account / Data / Location / Feedback).
        openSettings(drawerButton: drawerBtn)
        for subpage in ["nuwa.settings.row.account", "nuwa.settings.row.data", "nuwa.settings.row.location",
                        "nuwa.settings.row.chat", "nuwa.settings.row.voice", "nuwa.settings.row.about"] {
            let row = app.buttons[subpage]
            XCTAssertTrue(row.waitForExistence(timeout: 5), subpage)
            revealSetting(row)
            row.tap()
            let backBtn = app.buttons["nuwa.settings.backButton"]
            XCTAssertTrue(backBtn.waitForExistence(timeout: 5), subpage)
            app.swipeUp()
            backBtn.tap()
            assertDismissed(backBtn, "Settings did not return to root")
            assertAppAlive("Settings subpage \(subpage)")
        }
        closeSettingsAndDrawer(drawerButton: drawerBtn)
    }

    // MARK: - 4. Concurrent Heavy Streaming + Mid-Stream Violent Scroll, Thinking Preview & Stop Stress

    /// 压测四：在 1,200 轮会话末尾连续发起 3 轮重度带思考流式输出，并发执行流中快滑、流中展开实时思考预览并中途点击停止打断。
    func test04_ConcurrentStreamingScrollPreviewAndComposerTorture() {
        let thinkingPill = app.buttons["nuwa.composer.thinkingToggle"]
        let timeline = app.collectionViews["nuwa.timeline.collectionView"]

        // Stream directly onto the bottom of the 1,200-turn mega session to maximize layout pressure!
        if thinkingPill.waitForExistence(timeout: 5),
           thinkingPill.isHittable,
           (thinkingPill.value as? String) != "on" {
            thinkingPill.tap()
        }

        for round in 1...3 {
            let input = composerInputElement()
            XCTAssertTrue(input.waitForExistence(timeout: 8), "Composer input missing on round \(round)")
            input.tap()
            input.typeText("Extreme 1200-turn stream stress round \(round)")

            let sendBtn = app.buttons["nuwa.composer.sendButton"]
            XCTAssertTrue(sendBtn.waitForExistence(timeout: 5), "Send button missing after typing")
            sendBtn.tap()
            assertAppAlive("Started heavy stream onto 1,200-turn session round \(round)")

            if round == 1 {
                // Violently scroll up & down WHILE tokens are actively streaming onto a 2,400-message timeline!
                if timeline.exists {
                    timeline.swipeDown(velocity: .fast)
                    timeline.swipeUp(velocity: .fast)
                }
                assertAppAlive("Concurrent scroll during active streaming")
            }

            if round == 2 {
                // Tap live 144pt thinking preview mid-stream to expand, then interrupt with Stop.
                let preview = app.buttons["nuwa.reply.thinkingPreview"]
                if preview.waitForExistence(timeout: 3) && preview.isHittable {
                    preview.tap()
                    assertAppAlive("Expanded live thinking preview mid-stream")
                }
                let stopBtn = app.buttons["nuwa.composer.stopButton"]
                if stopBtn.waitForExistence(timeout: 3) && stopBtn.isHittable {
                    stopBtn.tap()
                    assertAppAlive("Interrupted live stream mid-flight")
                }
            } else {
                let stopBtn = app.buttons["nuwa.composer.stopButton"]
                let deadline = Date().addingTimeInterval(15)
                while stopBtn.exists && Date() < deadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.25))
                }
                XCTAssertFalse(stopBtn.exists, "Stream did not finish before the stress round deadline")
                assertAppAlive("Completed heavy stream round \(round)")
            }
        }
    }

    // MARK: - 5. Performance Baseline #1: 1,200-Turn Scroll + 50,000-Session Drawer + 600-Turn Swap (Auto Tier)

    /// 压测五（性能基线 #1）：在默认自动视觉档位下采集 1,200 轮快滑 + 600/1,200 轮跨卷切换 + 记忆面板开关的时钟/CPU/内存 XCTMetric 指标。
    func test05_PerformanceBaseline1200TurnsAnd50kHistory() {
        runPerformanceBenchmark(forceVisualLiquidGlass: false)
    }

    // MARK: - 6. Performance Baseline #2: Forced Liquid Glass ('visual') Extreme Stress Comparison

    /// 压测六（性能基线 #2）：强制开启 Liquid Glass（`visual`）高特效模式执行同等 3 轮性能采集以对比渲染开销。
    func test06_PerformanceBaselineForcedVisualLiquidGlass() {
        runPerformanceBenchmark(forceVisualLiquidGlass: true)
    }

    // MARK: - 7. Performance Baseline #3: Always-Expand Thinking Torture

    /// 压测七（性能基线 #3）：开启全局“始终展开思考过程”后遍历外观切换快滑，并采集全部思考链展开态下的 3 轮 CPU/内存基准。
    func test07_AlwaysExpandThinkingPerformanceBenchmark() {
        let drawerBtn = app.buttons["nuwa.header.drawerButton"]
        let timeline = app.collectionViews["nuwa.timeline.collectionView"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 15))

        // 1. Enable alwaysExpandThinking and torture 1,200-turn violent scrolling + theme switches.
        openSettings(drawerButton: drawerBtn)
        setThinkingExpanded(true)
        closeSettingsAndDrawer(drawerButton: drawerBtn)

        for themeId in ["dark", "light", "system"] {
            openSettings(drawerButton: drawerBtn)
            selectSettingsDropdown(rowIdentifier: "nuwa.settings.row.appearance", optionId: themeId)
            closeSettingsAndDrawer(drawerButton: drawerBtn)

            XCTAssertTrue(timeline.waitForExistence(timeout: 10))
            timeline.swipeDown(velocity: .fast)
            timeline.swipeUp(velocity: .fast)
            assertAppAlive("Always-expand thinking 1,200-turn re-render under appearance \(themeId)")
        }

        // 2. Run identical 3-iteration CPU/RAM/Clock benchmark with alwaysExpandThinking ON.
        runPerformanceBenchmark(forceVisualLiquidGlass: false)

        // 3. Restore alwaysExpandThinking OFF.
        openSettings(drawerButton: drawerBtn)
        setThinkingExpanded(false)
        closeSettingsAndDrawer(drawerButton: drawerBtn)
    }

    // MARK: - 8. Character Studio, Creation Project, 1v1 IM Multi-Bubble & Bottom-Left Sidebar Bleed Verification

    /// 压测八：校验 50,000 会话侧边栏滚动零左下角穿透（保存截图）、新建角色卡进入 1v1 IM 多气泡流式对话与点击头像回跳编辑器，以及新建创作企划与跨分区检索。
    func test08_CharacterStudioProjectAndSidebarBleedVerification() {
        let drawerBtn = app.buttons["nuwa.header.drawerButton"]

        // 1. Open 50k-session drawer, aggressively scroll it, and verify ZERO bleed under bottom-left user info!
        openDrawerIfNeeded(drawerButton: drawerBtn, context: "sidebar bleed verification")
        let profileBtn = app.buttons["nuwa.drawer.profileButton"]
        let settingsBtn = app.buttons["nuwa.drawer.settingsButton"]
        XCTAssertTrue(profileBtn.waitForExistence(timeout: 8), "Bottom-left profileButton missing")
        XCTAssertTrue(settingsBtn.waitForExistence(timeout: 5), "Bottom-left settingsButton missing")

        let drawerStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.70))
        let drawerUp = app.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.25))
        for _ in 0..<3 {
            drawerStart.press(forDuration: 0.02, thenDragTo: drawerUp)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))

        let profileFrame = profileBtn.frame
        let screenHeight = app.frame.height
        XCTAssertGreaterThan(profileFrame.height, 28, "Profile button collapsed")
        XCTAssertLessThanOrEqual(profileFrame.maxY, screenHeight + 2, "Profile button clipped off-screen")

        // Verify NO hittable session row overlaps into or beneath the bottom-left user info bar.
        let sessionRows = app.buttons.matching(identifier: "nuwa.drawer.sessionRow")
        let inspectCount = min(sessionRows.count, 16)
        for i in 0..<inspectCount {
            let row = sessionRows.element(boundBy: i)
            if row.exists && row.isHittable {
                XCTAssertLessThanOrEqual(
                    row.frame.maxY,
                    profileFrame.minY + 4,
                    "Sidebar sessionRow[\(i)] (maxY=\(row.frame.maxY)) bled into/under bottom-left user info (minY=\(profileFrame.minY))!"
                )
            }
        }

        // Capture visual screenshot artifact of scrolled drawer bottom-left for Firebase Test Lab review.
        let drawerShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        drawerShot.name = "08_ScrolledDrawer_ZeroBottomLeftBleed"
        drawerShot.lifetime = .keepAlways
        add(drawerShot)

        // Scroll back to top so `+` buttons in 角色 / 项目 headers are visible.
        for _ in 0..<4 {
            drawerUp.press(forDuration: 0.02, thenDragTo: drawerStart)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))

        // 2. Create a Character Card via sidebar `+`, enter 1v1 IM chat, verify multi-bubble streaming & avatar tap!
        let addCharBtn = app.buttons["nuwa.drawer.addCharacterButton"]
        XCTAssertTrue(addCharBtn.waitForExistence(timeout: 6), "Add Character (+) button missing in drawer")
        addCharBtn.tap()

        let nameField = app.textFields["nuwa.characterEditor.nameField"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 6), "Character editor nameField missing")
        nameField.tap()
        nameField.typeText("沈听澜")

        let saveCharBtn = app.buttons["nuwa.characterEditor.saveButton"]
        XCTAssertTrue(saveCharBtn.waitForExistence(timeout: 5), "Character editor saveButton missing")
        saveCharBtn.tap()
        assertAppAlive("Saved new character card")

        let closeCharStudio = app.buttons["nuwa.characterStudio.closeButton"]
        if closeCharStudio.waitForExistence(timeout: 3) && closeCharStudio.isHittable {
            closeCharStudio.tap()
        }

        openDrawerIfNeeded(drawerButton: drawerBtn, context: "open created character")
        let charRow = app.buttons.matching(identifier: "nuwa.drawer.characterRow").element(boundBy: 0)
        XCTAssertTrue(charRow.waitForExistence(timeout: 6), "Created character row not shown in sidebar")
        charRow.tap()

        // A new character session has no completed turns or image history yet.
        let headerTitle = app.staticTexts["nuwa.header.title"]
        XCTAssertTrue(headerTitle.waitForExistence(timeout: 6), "Character chat header title missing")
        XCTAssertEqual(headerTitle.label, "沈听澜")
        XCTAssertFalse(app.buttons["nuwa.header.contextButton"].exists, "Context ring should stay hidden until the first completed turn")
        XCTAssertFalse(app.buttons["nuwa.header.newChatButton"].exists, "New chat button must stay hidden in 1v1 character chat")

        // Send a message -> offline stress simulator streams LINE-style multi-bubbles!
        let input = composerInputElement()
        XCTAssertTrue(input.waitForExistence(timeout: 6))
        input.tap()
        input.typeText("今晚下雨了，一起去喝茶吗？")
        let sendBtn = app.buttons["nuwa.composer.sendButton"]
        XCTAssertTrue(sendBtn.waitForExistence(timeout: 5))
        sendBtn.tap()

        let imBubbles = app.descendants(matching: .any).matching(identifier: "nuwa.character.imBubble")
        XCTAssertTrue(
            imBubbles.element(boundBy: 0).waitForExistence(timeout: 15),
            "1v1 Character IM multi-bubble reply failed to render"
        )
        let stopBtn = app.buttons["nuwa.composer.stopButton"]
        let streamDeadline = Date().addingTimeInterval(10)
        while stopBtn.exists && Date() < streamDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertFalse(stopBtn.exists, "Character IM reply stream did not finish before the deadline")
        let charShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        charShot.name = "08_CharacterIM_MultiBubbleChat"
        charShot.lifetime = .keepAlways
        add(charShot)

        XCTAssertTrue(imBubbles.element(boundBy: 1).waitForExistence(timeout: 5),
                      "The second simulated character bubble did not render")
        XCTAssertEqual(headerTitle.label, "沈听澜", "The active character changed after the first reply")
        let characterContext = app.buttons["nuwa.header.contextButton"]
        guard waitForVisibleButton(characterContext) else {
            let exists = characterContext.exists
            let frame = exists ? characterContext.frame : .zero
            let tappable = exists && characterContext.isHittable
            let tts = app.buttons["nuwa.header.ttsButton"]
            return XCTFail("Character image memory is unreachable after the first reply. " +
                           "exists=\(exists) frame=\(frame) tappable=\(tappable) window=\(app.frame) " +
                           "tts=\(tts.exists && tts.isHittable) keyboard=\(app.keyboards.firstMatch.exists)")
        }
        let turns = characterContext.value as? String
        XCTAssertTrue(turns == "1 轮" || turns == "1 turn", "The header must report exactly one completed turn")
        characterContext.tap()
        let closeContext = app.buttons["nuwa.contextSheet.closeButton"]
        XCTAssertTrue(waitForVisibleButton(closeContext))
        let memory = app.buttons["nuwa.imageMemory.expand"]
        XCTAssertTrue(memory.waitForExistence(timeout: 5), "Missing image memory control in character session")
        XCTAssertTrue(app.buttons["nuwa.fixedMemory.expand"].waitForExistence(timeout: 5),
                      "Missing fixed memory control in character session")
        closeContext.tap()
        assertDismissed(closeContext, "Character settings did not dismiss")

        // Tap character avatar in chat timeline -> opens Character Card editor!
        let chatAvatar = app.buttons.matching(identifier: "nuwa.character.chatAvatarButton").element(boundBy: 0)
        if chatAvatar.waitForExistence(timeout: 4) && chatAvatar.isHittable {
            chatAvatar.tap()
            XCTAssertTrue(
                app.buttons["nuwa.characterEditor.saveButton"].waitForExistence(timeout: 6) ||
                app.buttons["nuwa.characterStudio.closeButton"].waitForExistence(timeout: 3),
                "Tapping character chat avatar failed to open Character Card editor"
            )
            if app.buttons["nuwa.characterStudio.closeButton"].exists {
                app.buttons["nuwa.characterStudio.closeButton"].tap()
            }
        }

        // 3. Create a Creation Project & Worldbook entry, then verify cross-section drawer search.
        openDrawerIfNeeded(drawerButton: drawerBtn, context: "create project")
        let addProjBtn = app.buttons["nuwa.drawer.addProjectButton"]
        XCTAssertTrue(addProjBtn.waitForExistence(timeout: 6), "Add Project (+) button missing in drawer")
        addProjBtn.tap()

        let projName = app.textFields["nuwa.projectEditor.nameField"]
        XCTAssertTrue(projName.waitForExistence(timeout: 6), "Project nameField missing")
        projName.tap()
        projName.typeText("长安诡事录")

        let saveProj = app.buttons["nuwa.projectEditor.saveButton"]
        XCTAssertTrue(saveProj.waitForExistence(timeout: 5))
        saveProj.tap()

        let closeProj = app.buttons["nuwa.projectSheet.closeButton"]
        if closeProj.waitForExistence(timeout: 4) && closeProj.isHittable {
            closeProj.tap()
        }

        openDrawerIfNeeded(drawerButton: drawerBtn, context: "verify project & search")
        let searchField = app.textFields["nuwa.drawer.searchField"]
        if searchField.waitForExistence(timeout: 5) && searchField.isHittable {
            searchField.tap()
            searchField.typeText("沈听澜")
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            XCTAssertTrue(
                app.buttons.matching(identifier: "nuwa.drawer.characterRow").element(boundBy: 0).waitForExistence(timeout: 4),
                "Cross-section drawer search failed to match character card"
            )
        }
        assertAppAlive("Completed Character Studio, Project & Bottom-Left Bleed E2E verification")
    }

    /// Check the two trailing actions without granting photo or microphone access.
    func test09_ComposerAttachmentSeparationAndQuotaSettings() {
        let attach = app.buttons["nuwa.composer.attachmentButton"]
        let voice = app.buttons["nuwa.composer.voiceButton"]
        let send = app.buttons["nuwa.composer.sendButton"]
        let stop = app.buttons["nuwa.composer.stopButton"]
        XCTAssertTrue(waitForVisibleButton(attach))
        XCTAssertTrue(waitForVisibleButton(voice))
        assertComposerSlots(action: voice)
        XCTAssertFalse(send.exists)
        XCTAssertFalse(stop.exists)
        attach.tap()
        let photos = app.buttons["nuwa.composer.gallery"]
        let documents = app.buttons["nuwa.composer.documents"]
        XCTAssertTrue(waitForVisibleButton(photos))
        XCTAssertTrue(waitForVisibleButton(documents))
        XCTAssertFalse(photos.frame.intersects(documents.frame))
        attach.tap()
        assertDismissed(photos, "Photo picker action should close with the tray")
        let drawer = app.buttons["nuwa.header.drawerButton"]
        openSettings(drawerButton: drawer)
        openPreferencePage("account")
        let quota = app.switches["nuwa.settings.autoQuotas"]
        XCTAssertTrue(quota.waitForExistence(timeout: 6), "Missing opt-in quota switch")
        closeSettingsAndDrawer(drawerButton: drawer)
        XCTAssertTrue(waitForVisibleButton(voice))
        voice.tap()
        let keyboard = app.buttons["nuwa.composer.keyboardButton"]
        XCTAssertTrue(waitForVisibleButton(keyboard))
        assertComposerSlots(action: keyboard)
        keyboard.tap()
        let input = composerInputElement()
        XCTAssertTrue(input.waitForExistence(timeout: 6))
        input.tap()
        assertComposerSlots(action: voice)
        input.typeText("Draft")
        XCTAssertTrue(waitForVisibleButton(attach))
        XCTAssertTrue(waitForVisibleButton(send))
        XCTAssertFalse(voice.exists)
        XCTAssertFalse(stop.exists)
        XCTAssertFalse(attach.frame.intersects(send.frame))
        assertComposerSlots(action: send)

        // The attachment button must still open its own tray while the keyboard is up.
        attach.tap()
        XCTAssertTrue(waitForVisibleButton(photos))
        XCTAssertTrue(waitForVisibleButton(documents))
        XCTAssertEqual(input.value as? String, "Draft")
        XCTAssertTrue(waitForVisibleButton(send))
        XCTAssertFalse(stop.exists)
        attach.tap()
        assertDismissed(photos, "The draft attachment tray should close without sending")
        XCTAssertEqual(input.value as? String, "Draft")
        assertComposerSlots(action: send)
    }

    private func assertComposerSlots(action: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let thinking = app.buttons["nuwa.composer.thinkingToggle"]
        let search = app.buttons["nuwa.composer.searchToggle"]
        let attach = app.buttons["nuwa.composer.attachmentButton"]
        let controls = [thinking, search, attach, action]
        for control in controls {
            XCTAssertTrue(waitForVisibleButton(control), "Composer action is not tappable: \(control.identifier)",
                          file: file, line: line)
        }
        let frames = controls.map { $0.frame }
        for (left, right) in zip(frames, frames.dropFirst()) {
            XCTAssertFalse(left.intersects(right), "Overlapping composer controls: \(left), \(right)",
                           file: file, line: line)
        }
        // During keyboard layout iOS 18 reports fractional coordinates. A 44 pt
        // frame can be just below 44 after conversion to screen coordinates.
        let pointTolerance: CGFloat = 0.001
        for slot in frames.suffix(2) {
            XCTAssertGreaterThanOrEqual(min(slot.width, slot.height), 44 - pointTolerance,
                                        "Trailing action too small: \(slot)", file: file, line: line)
        }
    }

    /// 统一执行 3 轮 `XCTClockMetric`、`XCTCPUMetric` 与 `XCTMemoryMetric` 度量闭环（快滑 -> 切 600 轮卷 -> 快滑 -> 切回 1,200 轮卷 -> 开关上下文记忆抽屉）。
    /// - Parameter forceVisualLiquidGlass: 是否在测试前强制锁定 `visual` 液态玻璃模式并在结束后恢复 `auto`。
    private func runPerformanceBenchmark(forceVisualLiquidGlass: Bool) {
        let drawerBtn = app.buttons["nuwa.header.drawerButton"]
        let timeline = app.collectionViews["nuwa.timeline.collectionView"]
        let contextBtn = app.buttons["nuwa.header.contextButton"]

        XCTAssertTrue(timeline.waitForExistence(timeout: 15))

        if forceVisualLiquidGlass {
            openSettings(drawerButton: drawerBtn)
            chooseVisualMode("visual")
            closeSettingsAndDrawer(drawerButton: drawerBtn)
        } else {
            // Brief settle before attaching XCTCPUMetric on iOS 18.3 to avoid Apple's MetricMeasurement
            // cold-attach race in -[MXMMetric willStartAtEstimatedTime:] (outside measured block).
            RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        }

        let options = XCTMeasureOptions()
        options.iterationCount = 3

        let metrics: [XCTMetric] = [
            XCTClockMetric(),
            XCTCPUMetric(application: app),
            XCTMemoryMetric(application: app),
        ]

        measure(metrics: metrics, options: options) {
            // 1. Rapidly scroll the 1,200-turn mega novel.
            timeline.swipeDown(velocity: .fast)
            timeline.swipeDown(velocity: .fast)
            timeline.swipeUp(velocity: .fast)
            timeline.swipeUp(velocity: .fast)

            // A visible timeline alone can still belong to the previous session.
            self.openBenchmarkSession("第二卷·深海档案馆600轮·150图设定集", drawer: drawerBtn)
            timeline.swipeDown(velocity: .fast)
            self.openBenchmarkSession("长篇连载《潮汐钟楼》1200轮·500图极限卷", drawer: drawerBtn)

            // Include the memory sheet in every iteration, including on a small display.
            XCTAssertTrue(self.waitForVisibleButton(contextBtn), "Missing context menu after switching back")
            contextBtn.tap()
            let closeBtn = self.app.buttons["nuwa.contextSheet.closeButton"]
            XCTAssertTrue(self.waitForVisibleButton(closeBtn), "Missing context memory sheet")
            closeBtn.tap()
            self.assertDismissed(closeBtn, "Context memory sheet stayed open")
        }

        if forceVisualLiquidGlass {
            openSettings(drawerButton: drawerBtn)
            chooseVisualMode("auto")
            closeSettingsAndDrawer(drawerButton: drawerBtn)
        }
        assertAppAlive("Post performance benchmark (forceVisual=\(forceVisualLiquidGlass))")
    }

    // MARK: - Helpers

    /// 打开侧边栏并点击包含指定标题的置顶基准会话，等待顶部标题与时间线切换就绪。
    private func openBenchmarkSession(_ title: String, drawer: XCUIElement) {
        openDrawerIfNeeded(drawerButton: drawer, context: "benchmark session switch")
        let row = app.buttons.matching(identifier: "nuwa.drawer.sessionRow")
            .matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(benchmarkReady { row.exists && row.isHittable }, "Target pinned session missing")
        row.tap()
        let header = app.staticTexts.matching(identifier: "nuwa.header.title")
            .matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 12), "Opened a different session")
        XCTAssertTrue(app.collectionViews["nuwa.timeline.collectionView"].waitForExistence(timeout: 12))
    }

    /// 在 8 秒时间窗口内以 100ms 步进轮询给定条件闭包是否就绪。
    private func benchmarkReady(_ ready: () -> Bool) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + 8
        repeat {
            if ready() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.10))
        } while ProcessInfo.processInfo.systemUptime < end
        return false
    }

    /// 在设置表单中最多上滑 5 次以将目标控件滚动至屏幕可点击区域。
    private func revealSetting(_ control: XCUIElement) {
        for _ in 0..<5 {
            if control.exists && control.isHittable { return }
            app.swipeUp()
        }
        XCTAssertTrue(waitForVisibleButton(control), "Required benchmark setting unavailable")
    }

    /// 滚动查找并选中指定的视觉模式按钮（`visual` / `smooth` / `auto`）。
    private func chooseVisualMode(_ mode: String) {
        openPreferencePage("interface")
        let button = app.buttons["nuwa.settings.visualMode.\(mode)"]
        revealSetting(button)
        button.tap()
        XCTAssertTrue(benchmarkReady { button.exists && button.isSelected }, "Visual mode not selected")
    }

    /// 切换设置页中的“始终展开思考过程”开关至预期布尔状态。
    private func setThinkingExpanded(_ enabled: Bool) {
        openPreferencePage("chat")
        let control = app.switches.matching(identifier: "nuwa.settings.toggle.alwaysExpandThinking").firstMatch
        revealSetting(control)
        let expected = enabled ? "1" : "0"
        if (control.value as? String) != expected { control.tap() }
        XCTAssertTrue(benchmarkReady { control.exists && (control.value as? String) == expected },
                      "Thinking toggle did not change")
    }

    /// 确保侧边栏打开并进入设置弹窗。
    private func openSettings(drawerButton: XCUIElement) {
        openDrawerIfNeeded(drawerButton: drawerButton, context: "openSettings")
        let settingsBtn = app.buttons["nuwa.drawer.settingsButton"]
        XCTAssertTrue(settingsBtn.waitForExistence(timeout: 6), "Drawer settings button missing")
        settingsBtn.tap()
        let closeBtn = app.buttons["nuwa.settings.closeButton"]
        XCTAssertTrue(closeBtn.waitForExistence(timeout: 6), "Settings sheet failed to open")
    }

    /// 关闭设置弹窗并收起侧边栏抽屉。
    private func closeSettingsAndDrawer(drawerButton: XCUIElement) {
        let closeBtn = app.buttons["nuwa.settings.closeButton"]
        XCTAssertTrue(waitForVisibleButton(closeBtn), "Settings close button did not become interactive")
        closeBtn.tap()
        assertDismissed(closeBtn, "Settings sheet did not close")
        closeDrawerIfOpen(drawerButton: drawerButton)
    }

    /// 等待目标无障碍元素在关闭动画完成后彻底从视图树中消失（仅检查 `exists == false` 以避免退场期间查询几何边框引发竞态异常）。
    private func assertDismissed(_ element: XCUIElement, _ message: String) {
        // Once dismissal starts, the accessibility element can disappear between
        // any two queries. Only test existence here, never its frame or hit point.
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 8), .completed, message)
    }

    /// 在 8 秒超时内等待按钮进入屏幕可视边界且处于 `isHittable` 可点击状态。
    private func waitForVisibleButton(_ element: XCUIElement) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        repeat {
            if isOnScreenAndHittable(element) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }

    /// 打开指定设置下拉菜单行并点选给定选项 ID。
    private func openPreferencePage(_ identifier: String) {
        let entry = app.buttons["nuwa.settings.row.\(identifier)"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        revealSetting(entry)
        entry.tap()
        XCTAssertTrue(app.buttons["nuwa.settings.backButton"].waitForExistence(timeout: 5))
    }

    private func selectSettingsDropdown(rowIdentifier: String, optionId: String) {
        openPreferencePage("interface")
        let row = app.buttons[rowIdentifier]
        guard row.waitForExistence(timeout: 4) else {
            XCTFail("Missing settings row \(rowIdentifier)")
            return
        }
        if !row.isHittable { app.swipeUp() }
        guard row.isHittable else {
            XCTFail("Settings row \(rowIdentifier) is not hittable")
            return
        }
        row.tap()
        let opt = app.buttons["nuwa.settings.dropdown.\(optionId)"]
        guard opt.waitForExistence(timeout: 3) else {
            XCTFail("Missing settings option \(optionId)")
            return
        }
        guard opt.isHittable else {
            XCTFail("Settings option \(optionId) is not hittable")
            return
        }
        opt.tap()
    }

    /// 判断无障碍元素的几何尺寸是否非空（>= 16x16）且完全位于应用窗口屏幕边界之内。
    private func isOnScreenFrame(_ element: XCUIElement) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame
        let bounds = app.frame
        return !frame.isEmpty
            && frame.width >= 16
            && frame.height >= 16
            && frame.minX >= 4
            && frame.maxX <= bounds.width - 2
            && frame.minY >= 0
            && frame.maxY <= bounds.height + 2
    }

    /// 判断元素是否同时处于屏幕几何可视范围内且可响应点击。
    private func isOnScreenAndHittable(_ element: XCUIElement) -> Bool {
        guard isOnScreenFrame(element) else { return false }
        return element.isHittable
    }

    /// 若侧边栏尚未展开则点击顶栏抽屉按钮并等待左下角设置入口就绪。
    private func openDrawerIfNeeded(drawerButton: XCUIElement, context: String) {
        let settingsBtn = app.buttons["nuwa.drawer.settingsButton"]
        if isOnScreenAndHittable(settingsBtn) {
            return
        }
        XCTAssertTrue(drawerButton.waitForExistence(timeout: 8), "Drawer button missing (\(context))")
        drawerButton.tap()
        XCTAssertTrue(waitForVisibleButton(settingsBtn), "Drawer failed to open (\(context))")
    }

    /// 若侧边栏当前处于打开状态则点击抽屉按钮或右侧蒙层将其收起，并确认聊天顶栏恢复可交互。
    private func closeDrawerIfOpen(drawerButton: XCUIElement) {
        let settingsBtn = app.buttons["nuwa.drawer.settingsButton"]
        if settingsBtn.waitForExistence(timeout: 3) {
            if isOnScreenAndHittable(drawerButton) {
                drawerButton.tap()
            } else {
                let rightEdge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5))
                rightEdge.tap()
            }
        }
        assertDismissed(settingsBtn, "Drawer remained accessible after dismissal")
        XCTAssertTrue(waitForVisibleButton(drawerButton), "Chat header did not become interactive after closing the drawer")
    }

    /// 按 `textViews` -> `textFields` -> 通用后代元素的优先序解析底部输入框元素。
    private func composerInputElement() -> XCUIElement {
        let textView = app.textViews["nuwa.composer.input"]
        if textView.exists { return textView }
        let textField = app.textFields["nuwa.composer.input"]
        if textField.exists { return textField }
        return app.descendants(matching: .any)["nuwa.composer.input"]
    }

    /// 断言宿主应用当前仍稳定运行于前台（`.runningForeground`），未发生内存溢出强杀或崩溃退后台。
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
#endif
