//
//  ScaleHistoryUITests.swift
//  NuwaUITests
//
//  模块职责：在独立沙盒内对 300,000 会话（300,000 / 600,000 消息）生产级目录、FTS 全文检索器与按需懒加载详情页执行端到端播种与冷重启 UI 压测。
//  调用链与依赖：ScaleHistoryUITests (XCTest Runner) -> XCUIApplication (`-NUWA_UI_TEST_STRESS`, `-NUWA_SCALE_RUN`,
//              `-NUWA_SCALE_DENSE`, `-NUWA_SCALE_REOPEN`) -> 宿主目录加载器 / 侧边栏虚拟化列表 / FTS 磁盘检索与消息锚点跳转。
//  核心约束：
//  1. 仅在 `!NUWA_STUDIO_LAB` 构建下编译；冷重启轮（`reopening == true`）必须直接复用首轮进程落盘的 30 万条数据库文件而不重新播种；
//  2. 标题搜索命中全部 300,000 行时，UI 首屏仅允许渲染虚拟化首窗口（`<= 120` 行）；高频正文词磁盘检索结果上限为 80 条；
//  3. 仅存在于磁盘未加载会话中的唯一正文标记必须唯一定位目标会话，点击后打开对应会话并将命中消息自动滚动至可见视口内。
//

#if !NUWA_STUDIO_LAB
import XCTest

/// 30 万级历史会话目录冷启动加载、侧边栏首屏虚拟化、FTS 磁盘正文检索与视口精准跳转 UI 压测套件。
/// 在独立测试沙盒中驱动生产目录解码器、FTS 读取器与会话懒加载器；第二轮冷启动直接读取首轮生成的数据文件。
final class ScaleHistoryUITests: XCTestCase {
    /// 验证基线规模（300,000 会话 / 300,000 消息 / 3,000 完整对话）下的首次播种、磁盘搜索跳转与冷重启性能。
    func testDiskSearchAndColdReopen300kSessions300kMessages() {
        runScale(dense: false)
    }

    /// 验证高密度规模（300,000 会话 / 600,000 消息 / 全部 300,000 完整对话 + 高频正文词封顶）下的磁盘搜索与冷重启性能。
    func testDenseDiskSearchAndColdReopen300kSessions600kMessages() {
        runScale(dense: true)
    }

    /// 执行单组规模配置下的首次播种启动与二次冷重启全链路 UI 校验与阶段耗时打点。
    /// - Parameter dense: 是否启用全量 60 万消息高密度模式。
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
            var searchMetrics = ""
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
                searchMetrics += " common_body_hits=80 common_body_search_ms=\(Int((commonFound - commonTyped) * 1000))"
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
            let jumped = timeline.staticTexts.matching(identifier: "nuwa.scale.jump")
                .matching(NSPredicate(format: "label == %@", marker)).firstMatch
            XCTAssertTrue(jumped.waitForExistence(timeout: 10), "The target assistant reply did not handle the jump")
            assertJumpInViewport(jumped, timeline: timeline, app: app)
            let confirmed = ProcessInfo.processInfo.systemUptime
            searchMetrics += " jump_verified=1 jump_ui_ms=\(Int((confirmed - found) * 1000))"
            XCTAssertEqual(app.state, .runningForeground)
            print("[NUWA_SCALE] reopen=\(reopening) catalog=300000 messages=\(messages) " +
                  "ready_ms=\(Int((ready - start) * 1000)) search_ui_ms=\(Int((found - typed) * 1000)) " +
                  "open_ui_ms=\(Int((opened - found) * 1000)) title_hits=300000 " +
                  "title_search_ms=\(Int((titleFound - titleTyped) * 1000)) \(runner) \(appPhases) " +
                  "profile=\(profile) full_chats=\(fullChats)\(searchMetrics)")
            // Match the recovery suite's device teardown budget. This is outside
            // all measured intervals. Never relaunch while the old process is alive.
            let terminating = ProcessInfo.processInfo.systemUptime
            app.terminate()
            guard app.wait(for: .notRunning, timeout: 20) else {
                return XCTFail("Previous app process did not terminate before relaunch")
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - terminating
            print("[NUWA_PROCESS_EXIT] elapsed_ms=\(Int(elapsed * 1000))")
        }
    }

    /// The accessibility tree can update before the keyboard and drawer finish moving.
    /// Check the real reply's bounds twice, with the keyboard gone and no offscreen match.
    private func assertJumpInViewport(_ reply: XCUIElement, timeline: XCUIElement, app: XCUIApplication) {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        var previous: (reply: CGRect, viewport: CGRect)?
        var diagnostic = "missing timeline or reply"
        let searchField = app.textFields["nuwa.drawer.searchField"]
        repeat {
            if timeline.exists, reply.exists {
                let window = app.frame
                let timelineFrame = timeline.frame
                let viewport = timelineFrame.intersection(window)
                let frame = reply.frame
                let keyboard = app.keyboards.firstMatch.exists
                let compact = window.width < 680
                let drawer = compact && searchField.exists
                let settled = !compact || abs(timelineFrame.minX - window.minX) <= 1
                diagnostic = "timeline=\(timelineFrame) reply=\(frame) keyboard=\(keyboard) drawer=\(drawer)"
                if !keyboard, !drawer, settled, !frame.isEmpty, !viewport.isEmpty, frame.intersects(viewport),
                   frame.minX >= viewport.minX, frame.maxX <= viewport.maxX,
                   viewport.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                    if previous?.reply == frame.integral, previous?.viewport == viewport.integral {
                        XCTAssertGreaterThanOrEqual(frame.minX, viewport.minX)
                        XCTAssertLessThanOrEqual(frame.maxX, viewport.maxX)
                        XCTAssertTrue(timeline.frame.intersects(reply.frame), "The jump target must be in the viewport. \(diagnostic)")
                        return
                    }
                    previous = (frame.integral, viewport.integral)
                } else {
                    previous = nil
                }
            } else {
                previous = nil
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while ProcessInfo.processInfo.systemUptime < deadline
        XCTFail("The jump target must be in the viewport after the keyboard closes. \(diagnostic)")
    }
}
#endif
