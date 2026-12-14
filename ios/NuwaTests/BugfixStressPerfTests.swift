import XCTest
@testable import Nuwa

/// Targeted single-feature unit & performance stress benchmarks for v0.3.1 on iOS:
/// 1. alwaysExpandThinking persistence round-trip
/// 2. 1,000-round heavy novel 32K long-chat token estimation & context stats throughput
/// 3. Heavy 4.2K-char thinking + 10 web search sources ReplyPresentation construction throughput
final class BugfixStressPerfTests: XCTestCase {

    private func percentileMs(_ sortedNanos: [UInt64], p: Double) -> Double {
        guard !sortedNanos.isEmpty else { return 0 }
        let idx = min(sortedNanos.count - 1, max(0, Int(Double(sortedNanos.count - 1) * p)))
        return Double(sortedNanos[idx]) / 1_000_000.0
    }

    @MainActor
    func testAlwaysExpandThinkingSettingsRoundTrip() {
        let store = SettingsStore()
        let prevExpand = store.alwaysExpandThinking
        defer {
            store.alwaysExpandThinking = prevExpand
        }

        store.alwaysExpandThinking = true
        XCTAssertTrue(store.alwaysExpandThinking)

        let reloaded = SettingsStore()
        XCTAssertTrue(reloaded.alwaysExpandThinking)

        store.alwaysExpandThinking = false
        XCTAssertFalse(store.alwaysExpandThinking)
    }

    @MainActor
    func testPullUpNewChatSettingsDefaultAndRoundTrip() {
        let key = "nuwa.pullUpNewChatEnabled"
        let prevObj = UserDefaults.standard.object(forKey: key)
        defer {
            if let prevObj {
                UserDefaults.standard.set(prevObj, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        UserDefaults.standard.removeObject(forKey: key)
        let freshStore = SettingsStore()
        XCTAssertTrue(freshStore.pullUpNewChatEnabled)

        freshStore.pullUpNewChatEnabled = false
        XCTAssertFalse(freshStore.pullUpNewChatEnabled)

        let reloadedOff = SettingsStore()
        XCTAssertFalse(reloadedOff.pullUpNewChatEnabled)

        reloadedOff.pullUpNewChatEnabled = true
        let reloadedOn = SettingsStore()
        XCTAssertTrue(reloadedOn.pullUpNewChatEnabled)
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
        #if DEBUG
        // Unoptimized -Onone Debug builds on shared CI VMs can see single-sample scheduling spikes;
        // enforce tight median (p50 < 20ms) plus bounded tail (p99 < 60ms).
        XCTAssertLessThan(p50, 20.0, "1,000-round inspectContextStats Debug p50 should stay under 20ms (was \(p50)ms)")
        XCTAssertLessThan(p99, 60.0, "1,000-round inspectContextStats Debug p99 should stay under 60ms (was \(p99)ms)")
        #else
        XCTAssertLessThan(p99, 25.0, "1,000-round inspectContextStats Release p99 should stay under 25ms (was \(p99)ms)")
        #endif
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

    /// Regression test: a mid-stream forcedDirty checkpoint MUST NOT advance `savedRevisions`
    /// in `ChatHistoryPersistence`, guaranteeing the finalized turn commit ALWAYS persists to SQLite!
    func testCheckpointSaveNeverSkipsFinalizedTurnCommit() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nuwa-persistence-durability-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let legacyURL = tmpDir.appendingPathComponent("sessions.json")
        let persistence = ChatHistoryPersistence()
        _ = try persistence.load(legacyURL: legacyURL)

        let sid = UUID()
        let u1 = ChatMessage(role: .user, content: "推进剧情点")
        var a1 = ChatMessage(parentId: u1.id, role: .assistant, content: "半截章节…", status: .streaming)
        var u1Linked = u1
        u1Linked.selectedChildId = a1.id

        var checkpointSession = ChatSession(
            id: sid,
            title: "连载小说",
            rootMessageId: u1Linked.id,
            messages: [u1Linked, a1],
            createdAt: Date(),
            updatedAt: Date()
        )

        // 1. Mid-stream forcedDirty checkpoint at revision 5
        try persistence.save(
            [checkpointSession],
            revisions: [sid: 5],
            forcedDirtyIDs: [sid],
            legacyURL: legacyURL
        )

        // 2. Finalized commit STILL at revision 5 (worst-case edge where revision didn't advance)
        //    MUST still write to disk because the checkpoint cleared `savedRevisions[sid]`!
        a1.content = "完整定稿章节"
        a1.status = .done
        checkpointSession.messages[1] = a1
        try persistence.save(
            [checkpointSession],
            revisions: [sid: 5],
            forcedDirtyIDs: [],
            legacyURL: legacyURL
        )
        persistence.checkpointWalPassive(legacyURL: legacyURL)

        // 3. Reopen fresh persistence instance and verify finalized chapter survived
        let reopened = ChatHistoryPersistence()
        _ = try reopened.load(legacyURL: legacyURL)
        let loaded = try reopened.loadSession(sid, revision: 10, legacyURL: legacyURL)
        XCTAssertEqual(loaded.messages.count, 2)
        XCTAssertEqual(loaded.messages[1].status, .done)
        XCTAssertEqual(loaded.messages[1].content, "完整定稿章节")
    }

    func testHistoricalRegenerateGuardCountsFollowingRounds() {
        var session = ChatSession(title: "连载测试")
        var assistantIds: [UUID] = []
        var parentId: UUID? = nil
        for round in 1...5 {
            let u = ChatMessage(role: .user, content: "第\(round)轮")
            let a = ChatMessage(role: .assistant, content: "第\(round)章正文", status: .done)
            session.appendBranch(parentId: parentId, newMessages: [u, a])
            assistantIds.append(a.id)
            parentId = a.id
        }
        let timeline = session.visibleMessages()
        XCTAssertEqual(timeline.count, 10)
        XCTAssertEqual(ChatView.countFollowingRoundsAfter(messages: timeline, messageId: assistantIds[4]), 0)
        XCTAssertEqual(ChatView.countFollowingRoundsAfter(messages: timeline, messageId: assistantIds[3]), 1)
        XCTAssertEqual(ChatView.countFollowingRoundsAfter(messages: timeline, messageId: assistantIds[1]), 3)
        XCTAssertEqual(ChatView.countFollowingRoundsAfter(messages: timeline, messageId: assistantIds[0]), 4)
        XCTAssertEqual(ChatView.countFollowingRoundsAfter(messages: timeline, messageId: UUID()), 0)
    }

    func testInvertedFts4SearchEngineAndZeroDecodeSnippet() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nuwa-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let legacyURL = tmpDir.appendingPathComponent("sessions.json")

        let sid = UUID()
        var session = ChatSession(id: sid, title: "青云修仙传")
        var parentId: UUID? = nil
        var targetAssistantId = UUID()
        for round in 1...100 {
            let u = ChatMessage(role: .user, content: "写第\(round)章")
            let body = round == 42
                ? "第四十二章：林辰取出太古龙血玉佩，触发 DeepSeek-V4 秘境传送阵。"
                : "第\(round)章日常剧情推进，角色在青石街道交谈。"
            let a = ChatMessage(role: .assistant, content: body, status: .done)
            if round == 42 { targetAssistantId = a.id }
            session.appendBranch(parentId: parentId, newMessages: [u, a])
            parentId = a.id
        }

        let persistence = ChatHistoryPersistence()
        _ = try persistence.load(legacyURL: legacyURL)
        try persistence.save([session], revisions: [sid: 1], legacyURL: legacyURL)

        let indexStore = SearchIndexStore(legacyURL: legacyURL)
        let firstCount = indexStore.indexSessionIncrementalSync(session)
        XCTAssertGreaterThan(firstCount, 100)
        // Re-indexing unchanged session must be O(0) incremental no-op
        XCTAssertEqual(indexStore.indexSessionIncrementalSync(session), 0)

        let token = SearchCancellationToken()
        let hits = indexStore.search(
            query: "龙血玉佩 deepseek",
            titleBySessionId: [sid: session.title],
            cancellation: token
        )
        let hit = try XCTUnwrap(hits[sid])
        XCTAssertFalse(hit.isTitleHit)
        XCTAssertEqual(hit.messageId, targetAssistantId)
        XCTAssertEqual(hit.roundNum, 42)
        XCTAssertTrue(hit.snippet.contains("龙血玉佩"))

        // 1-char CJK prefix recall check
        let singleHits = indexStore.search(
            query: "佩",
            titleBySessionId: [sid: session.title],
            cancellation: SearchCancellationToken()
        )
        XCTAssertEqual(singleHits[sid]?.messageId, targetAssistantId)
    }
}
