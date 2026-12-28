//
//  StudioScaleUITests.swift
//  NuwaUITests
//
//  模块职责：在专用 `NUWA_STUDIO_LAB` 构建下验证 300,000 总会话 + 270,000 工坊角色/企划绑定的超大规模侧边栏分页、
//           角色独立直聊路由、企划折叠/展开三页深滑打开以及分组角色正文检索跳转与冷重启持久性。
//  调用链与依赖：StudioScaleUITests (XCTest Runner) -> XCUIApplication (`-NUWA_UI_TEST_STRESS`, `-NUWA_STUDIO_LAB`,
//              `-NUWA_SCALE_RUN`, `-NUWA_SCALE_REOPEN`) -> `nuwa.studio.window` 探针 / 侧边栏企划与普通虚拟列表 / FTS 跳转。
//  核心约束：
//  1. 仅在 `NUWA_STUDIO_LAB` 编译宏开启时包含本用例，所有点选、分页滚动与搜索均走真实用户手势；
//  2. 300,000 目录行必须精确划分为 270,000 绑定行（32 个企划共 240,000 分组行 + 30,000 独立角色直聊）与 30,000 普通对话行，首屏窗口恒为 120 行；
//  3. 点击侧边栏角色行必须路由至最新的非企划独立直聊会话（`Atlas 8`），不得被更新的企划内群聊（`Atlas 0`）或更早的已置顶直聊抢占；
//  4. 企划列表与普通列表在连续快滑跨越第 2 页（120..<240）与第 3 页（240..<360）边界后必须保持精确索引公式与可点击性。
//

#if NUWA_STUDIO_LAB
import XCTest

/// 30 万会话 + 27 万角色工坊绑定超大规模侧边栏虚拟分页、直聊路由与跨分组检索冷启动 UI 测试套件。
/// 专用构建仅包含本测试类；全部选择、深页滚动与搜索跳转均通过真实用户控件与手势驱动。
final class StudioScaleUITests: XCTestCase {
    private lazy var app = XCUIApplication()
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    /// 计算自 `start` 起经过的毫秒耗时。
    private func ms(_ start: TimeInterval) -> Int { Int((now - start) * 1000) }
    private var probe: XCUIElement { app.staticTexts["nuwa.studio.window"] }
    private var rows: XCUIElementQuery { app.buttons.matching(identifier: "nuwa.drawer.sessionRow") }

    /// 端到端验证 30 万会话与 27 万绑定下的角色直聊跳转、企划展开三页深滑、冷重启后企划收起普通列表三页深滑及分组角色正文检索跳转。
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
        // Match the recovery suite's device teardown budget. This is outside
        // all measured intervals. Never relaunch while the old process is alive.
        let terminating = ProcessInfo.processInfo.systemUptime
        app.terminate()
        guard app.wait(for: .notRunning, timeout: 20) else {
            return XCTFail("Previous app process did not terminate before relaunch")
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - terminating
        print("[NUWA_PROCESS_EXIT] elapsed_ms=\(Int(elapsed * 1000))")

        try launch(run, reopen: true)
        try setProject(expanded: false)
        try scrollAndOpen(project: false)
        try openDrawer()
        try searchAndJump()
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// 按首次播种或冷重启模式启动应用，校验启动阶段耗时与侧边栏探针公布的 30 万目录/绑定分桶计数精确无误。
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

    /// 将探针标签中的 `key=value` 空格分隔遥测字符串解析为整型字典。
    private func parse(_ label: String) -> [String: Int] {
        var values: [String: Int] = [:]
        for pair in label.split(separator: " ") {
            let parts = pair.split(separator: "=")
            if parts.count == 2 { values[String(parts[0])] = Int(parts[1]) }
        }
        return values
    }

    /// 点击顶栏抽屉按钮打开侧边栏，等待窗口探针发布并校验初始普通窗口（120 行）与企划窗口（0 或 120 行）容量。
    private func openDrawer() throws {
        let button = app.buttons["nuwa.header.drawerButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()
        XCTAssertTrue(probe.waitForExistence(timeout: 30), "Drawer index did not publish")
        let state = parse(probe.label)
        XCTAssertEqual(state["chats"], 120)
        XCTAssertTrue([0, 120].contains(try XCTUnwrap(state["project"])), "Unexpected initial project window")
    }

    /// 展开或折叠首个企划分组（`Shelf 0`），校验窗口探针中的企划可见行数更新，并在展开时确认最新群角色对话 `Atlas 0` 领跑首行。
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

    /// 在单次手势滑动后的无障碍树快照中递归查找位于屏幕中央视口内、且其 `Atlas <i >` 编号落在指定分页偏移区间内的会话行。
    /// （规避 `LazyVStack` 预取的屏外元素，找到候选后仍须二次查询执行真实 `isHittable` 校验。）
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

    /// 在企划列表或普通会话列表上最多执行 36 次上滑，依次确认第 2 页（120..<240）与第 3 页（240..<360）中心可点击行出现并点击打开验证详情。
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

    /// 校验打开会话后的顶栏标题、时间线容器存在性，以及目标回复（或搜索跳转锚点回复）已渲染且位于时间线可视视口之内。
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

    /// 验证全局标题搜索返回 300,000 总命中且虚拟化首屏不超过 120 行，随后用唯一正文标记精确检索并跳转至企划内角色会话 `Atlas 299990`。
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
