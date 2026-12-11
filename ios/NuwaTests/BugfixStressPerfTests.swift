import XCTest
@testable import Nuwa

/// Targeted single-feature unit & performance stress benchmarks for v0.3.1 on iOS:
/// 1. Classic v0.1 UI style & alwaysExpandThinking persistence / display labels
/// 2. 1,000-round heavy novel 32K long-chat token estimation & context stats throughput
/// 3. Heavy 4.2K-char thinking + 10 web search sources ReplyPresentation construction throughput
final class BugfixStressPerfTests: XCTestCase {

    private func percentileMs(_ sortedNanos: [UInt64], p: Double) -> Double {
        guard !sortedNanos.isEmpty else { return 0 }
        let idx = min(sortedNanos.count - 1, max(0, Int(Double(sortedNanos.count - 1) * p)))
        return Double(sortedNanos[idx]) / 1_000_000.0
    }

    @MainActor
    func testClassicUiAndAlwaysExpandSettingsRoundTrip() {
        XCTAssertEqual(UiStyle.modern.displayName(locale: .zhCN), "现代新版")
        XCTAssertEqual(UiStyle.classic.displayName(locale: .zhCN), "经典旧版 (v0.1)")
        XCTAssertEqual(UiStyle.modern.displayName(locale: .enUS), "Modern")
        XCTAssertEqual(UiStyle.classic.displayName(locale: .enUS), "Classic (v0.1)")

        let store = SettingsStore()
        let prevStyle = store.uiStyle
        let prevExpand = store.alwaysExpandThinking
        defer {
            store.uiStyle = prevStyle
            store.alwaysExpandThinking = prevExpand
        }

        store.uiStyle = .classic
        XCTAssertTrue(store.isClassicUi)
        store.alwaysExpandThinking = true
        XCTAssertTrue(store.alwaysExpandThinking)

        let reloaded = SettingsStore()
        XCTAssertEqual(reloaded.uiStyle, .classic)
        XCTAssertTrue(reloaded.isClassicUi)
        XCTAssertTrue(reloaded.alwaysExpandThinking)

        store.uiStyle = .modern
        store.alwaysExpandThinking = false
        XCTAssertFalse(store.isClassicUi)
    }

    func testLongChat32KTokenInspection1000RoundsThroughput() {
        var messages: [ChatMessage] = []
        messages.reserveCapacity(2000)
        var parentId: UUID? = nil
        let userBody = "请续写下一章悬疑小说，保持雨夜港口线索与前文怀表伏笔一致，并联网核实民国档案时间线。"
        let assistantBody = String(
            repeating: "雨点敲打在锈迹斑斑的铁皮屋檐上，沈砚翻开泛黄的航运记录，目光落在未曾盖章的离港日期上。\n\n",
            count: 6
        )

        for _ in 0..<1000 {
            let u = ChatMessage(parentId: parentId, role: .user, content: userBody)
            let a = ChatMessage(
                parentId: u.id,
                role: .assistant,
                content: assistantBody,
                blocks: [.text(id: UUID(), text: assistantBody, citations: [], isTemplate: false)],
                status: .done
            )
            messages.append(u)
            messages.append(a)
            parentId = a.id
        }

        // Warmup + 120 iterations
        _ = ContextCompaction.inspectContextStats(visibleMessages: messages, compactions: nil)
        var nanos: [UInt64] = []
        nanos.reserveCapacity(120)
        var lastTokens = 0
        for _ in 0..<120 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let stats = ContextCompaction.inspectContextStats(visibleMessages: messages, compactions: nil)
            let dt = DispatchTime.now().uptimeNanoseconds - t0
            nanos.append(dt)
            lastTokens = stats.effectiveTokens
        }
        nanos.sort()
        let p50 = percentileMs(nanos, p: 0.50)
        let p99 = percentileMs(nanos, p: 0.99)
        print(String(format: "[PERF][iOS 32K Token Check] rounds=1000 effectiveTokens=%d iters=120 p50=%.2fms p99=%.2fms", lastTokens, p50, p99))
        XCTAssertGreaterThan(lastTokens, 32_000)
        XCTAssertLessThan(p99, 25.0, "1,000-round inspectContextStats p99 should stay under 25ms (was \(p99)ms)")
    }

    func testHeavyThinkingAndSearchReplyPresentationThroughput() {
        let thinkingText = (1...18).map { idx in
            "**构思节点 \(idx)**：梳理本章雨夜伏笔与第十二章怀表刻字细节，确保动机、情绪递进与悬念留白严丝合缝。"
        }.joined(separator: "\n\n")
        let answerText = (1...6).map { idx in
            "### 场景 \(idx)\n\n沈砚收起怀表，窗外码头汽笛响起[citation:1]。<br>\n雨声渐密，线索指向旧港三号仓[citation:2]。"
        }.joined(separator: "\n\n")

        let searchResults = (1...10).map { i in
            WebSearchResultItem(
                url: "https://example.com/archive/\(i)",
                title: "历史档案参考资料 #\(i)",
                snippet: "摘要内容 \(i)",
                siteName: "档案馆",
                siteIcon: nil,
                pageAge: "2026-12"
            )
        }

        let toolId = "srvtoolu_perf_1"
        let msg = ChatMessage(
            role: .assistant,
            content: answerText,
            blocks: [
                .thinking(
                    id: UUID(),
                    text: thinkingText,
                    signature: nil,
                    startedAt: Date(timeIntervalSince1970: 100),
                    endedAt: Date(timeIntervalSince1970: 112),
                    elapsedSeconds: 12
                ),
                .serverToolUse(
                    id: UUID(),
                    info: ServerToolUseInfo(
                        id: toolId,
                        name: "deep_search",
                        kind: "deep_search",
                        action: "search",
                        queries: ["民国港口档案", "雨夜汽笛"],
                        url: nil,
                        pattern: nil
                    )
                ),
                .webSearchResult(
                    id: UUID(),
                    toolUseId: toolId,
                    kind: "deep_search",
                    items: searchResults,
                    errorCode: nil
                ),
                .text(id: UUID(), text: answerText, citations: [], isTemplate: false),
            ],
            status: .done
        )

        var nanos: [UInt64] = []
        nanos.reserveCapacity(300)
        var stepCount = 0
        var sourceCount = 0
        for _ in 0..<300 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let pres = ReplyPresentation(msg)
            let dt = DispatchTime.now().uptimeNanoseconds - t0
            nanos.append(dt)
            stepCount = pres.steps.count
            sourceCount = pres.results.count
        }
        nanos.sort()
        let p50 = percentileMs(nanos, p: 0.50)
        let p99 = percentileMs(nanos, p: 0.99)
        print(String(format: "[PERF][iOS ReplyPresentation] 300x heavy thinking+10 sources: steps=%d results=%d p50=%.3fms p99=%.3fms", stepCount, sourceCount, p50, p99))
        XCTAssertGreaterThanOrEqual(stepCount, 2)
        XCTAssertEqual(sourceCount, 10)
        XCTAssertLessThan(p99, 5.0, "ReplyPresentation p99 should stay under 5ms (was \(p99)ms)")
    }
}
