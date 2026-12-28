//
//  BugfixStressPerfTests.swift
//  NuwaTests
//
//  模块职责：针对 v0.3.1 核心缺陷修复与大规模长会话场景提供回归校验与吞吐量基准压测（Token 统计、重度思考/搜索视图模型构建、
//           流式检查点落盘持久性、FTS4 倒排索引增量检索、归档魔数嗅探与截断 JSON 抢救、规则附件跨压缩保留及 DOCX 提取）。
//  调用链与依赖：BugfixStressPerfTests -> SettingsStore / ContextCompaction / ReplyPresentation /
//              ChatHistoryPersistence / ChatView / SearchIndexStore / DeepSeekZipImporter / AttachmentStore。
//  核心约束：
//  1. 1,000 轮（>32K Token）上下文统计与 300 次重度思考+10 来源 `ReplyPresentation` 构建必须满足严格 p50/p99 延迟预算；
//  2. 流中 `forcedDirtyIDs` 检查点保存绝不能推进 `savedRevisions`，确保同版本号的最终定稿回合必定落盘；
//  3. 倒排全文检索对未变更会话重复索引必须为 O(0) 空操作，且截断损坏的直传 JSON 数组必须抢救所有已完成前缀会话。
//

import XCTest
@testable import Nuwa

/// v0.3.1 核心功能回归与长文本/检索/归档抢救性能压测套件：
/// 1. 思考链默认展开与上拉新建会话配置持久化往返；
/// 2. 1,000 轮 32K 长篇小说上下文 Token 估算吞吐量；
/// 3. 重度思考块 + 10 条联网搜索来源 `ReplyPresentation` 构建吞吐量；
/// 4. 流式检查点落盘后同修订号定稿提交持久性、历史重生成后续轮次计数、FTS4 检索、归档嗅探抢救及压缩规则附件保留。
final class BugfixStressPerfTests: XCTestCase {

    /// 计算已升序排列纳秒耗时样本在分位点 `p`（0.0~1.0）处的毫秒耗时。
    private func percentileMs(_ sortedNanos: [UInt64], p: Double) -> Double {
        guard !sortedNanos.isEmpty else { return 0 }
        let idx = min(sortedNanos.count - 1, max(0, Int(Double(sortedNanos.count - 1) * p)))
        return Double(sortedNanos[idx]) / 1_000_000.0
    }

    /// 验证 `alwaysExpandThinking`（始终展开思考过程）开关在 `SettingsStore` 重载前后的持久化往返一致性。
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

    /// 验证 `pullUpNewChatEnabled`（底部上拉新建对话）缺省值为 `true`，且关闭与重新开启均可跨实例持久化。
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

    /// 压测 1,000 轮（2,000 条消息、有效上下文超过 32K Token）长会话在 120 次 `inspectContextStats` 调用下的 p50/p99 延迟上限。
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

    /// 压测含 18 段思考节点、服务端 `deep_search` 工具调用及 10 条网页搜索结果的回复在 300 次 `ReplyPresentation` 构建下的 p99 延迟（< 5ms）。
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

    /// 回归测试：流式输出中途通过 `forcedDirtyIDs` 触发的检查点保存不得推进 `ChatHistoryPersistence` 中的 `savedRevisions`，
    /// 确保流结束定稿时即使修订号未递增也必定将完整正文刷入 SQLite。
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

    /// 验证历史消息重新生成守卫准确统计目标助手回复之后紧随的已完成对话轮数，用于防误触二次确认提示。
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

    /// 验证 SQLite FTS4 倒排索引增量构建幂等性（未变更重索引耗时 O(0)）、多关键词与单字中文前缀召回及免全量解码摘要片段提取。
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

    /// 验证导入归档魔数嗅探（空数据、过期网页 HTML、RAR、7z、带 UTF-8 BOM 的直传 JSON）友好报错、120 会话尾部截断抢救及 20,000 次嗅探性能。
    func testArchiveMagicSniffDirectJsonAndTruncatedSalvagePerf() throws {
        // 1. Verify magic-byte probing & friendly localized errors (never raw decode errors!)
        XCTAssertEqual(DeepSeekZipImporter.probeArchiveData(Data()).kind, .empty)
        let htmlBytes = Data("<!DOCTYPE html><html><body>403 Link Expired</body></html>".utf8)
        XCTAssertEqual(DeepSeekZipImporter.probeArchiveData(htmlBytes).kind, .htmlOrXml)
        XCTAssertThrowsError(try DeepSeekZipImporter.parseZipData(htmlBytes)) { err in
            XCTAssertTrue(err.localizedDescription.contains("网页"))
            XCTAssertTrue(err.localizedDescription.contains("可重复使用"))
        }
        let rarBytes = Data([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00, 0x00])
        XCTAssertEqual(DeepSeekZipImporter.probeArchiveData(rarBytes).kind, .rar)
        let sevenZBytes = Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0x00, 0x04])
        XCTAssertEqual(DeepSeekZipImporter.probeArchiveData(sevenZBytes).kind, .sevenZip)

        // 2. Build a 120-session legacy DeepSeek conversations.json with UTF-8 BOM, then truncate the tail mid-object!
        var items: [String] = []
        items.reserveCapacity(120)
        for i in 1...120 {
            let item = """
            {"id":"conv-\(i)","title":"第\(i)卷手稿","inserted_at":"2026-12-12T10:00:00Z","updated_at":"2026-12-12T10:05:00Z","mapping":{"root":{"children":["m1"]},"m1":{"message":{"inserted_at":"2026-12-12T10:00:00Z","fragments":[{"type":"REQUEST","content":"写第\(i)章"}]},"children":["m2"]},"m2":{"message":{"inserted_at":"2026-12-12T10:01:00Z","fragments":[{"type":"RESPONSE","content":"第\(i)章雨夜正文内容。"}]},"children":[]}}}
            """
            items.append(item)
        }
        let fullJsonStr = "[" + items.joined(separator: ",") + "]"
        var bomJson = Data([0xEF, 0xBB, 0xBF])
        bomJson.append(Data(fullJsonStr.utf8))
        XCTAssertEqual(DeepSeekZipImporter.probeArchiveData(bomJson).kind, .json)

        // Direct intact BOM JSON -> all 120 sessions imported directly!
        let directFull = DeepSeekZipImporter.parseDirectJsonData(bomJson)
        XCTAssertEqual(directFull.count, 120)

        // Truncate last 90 bytes (breaking the 120th session mid-JSON!) -> MUST salvage 119 sessions!
        let truncatedJson = Data(bomJson.prefix(bomJson.count - 90))
        let salvaged = DeepSeekZipImporter.parseDirectJsonData(truncatedJson)
        XCTAssertEqual(salvaged.count, 119)

        // 3. Perf stress: 20,000 probes + 30x 120-session truncated JSON salvage
        let probeSamples = [Data(), htmlBytes, rarBytes, sevenZBytes, bomJson]
        let tProbe0 = DispatchTime.now().uptimeNanoseconds
        var probeAcc = 0
        for idx in 0..<20_000 {
            let k = DeepSeekZipImporter.probeArchiveData(probeSamples[idx % probeSamples.count]).kind
            if k == .json { probeAcc += 1 }
        }
        let probeMs = Double(DispatchTime.now().uptimeNanoseconds - tProbe0) / 1_000_000.0

        var salvageNanos: [UInt64] = []
        salvageNanos.reserveCapacity(30)
        for _ in 0..<30 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let res = DeepSeekZipImporter.parseDirectJsonData(truncatedJson)
            salvageNanos.append(DispatchTime.now().uptimeNanoseconds - t0)
            XCTAssertEqual(res.count, 119)
        }
        salvageNanos.sort()
        let p50 = percentileMs(salvageNanos, p: 0.50)
        let p99 = percentileMs(salvageNanos, p: 0.99)
        print(String(format: "[PERF][iOS ArchiveSniff+Salvage] probes20k=%.2fms (json=%d) | salvage119Sessions30x p50=%.2fms p99=%.2fms", probeMs, probeAcc, p50, p99))
        XCTAssertLessThan(probeMs, 500.0)
        #if DEBUG
        XCTAssertLessThan(p99, 250.0)
        #else
        XCTAssertLessThan(p99, 80.0)
        #endif
    }

    /// 验证单遍提前退出式 Word XML 纯文本提取、200 轮角色扮演会话跨 8 段压缩后的唯一规则文档/截图携带上限、增量自动压缩防抖、1M 模式滞回释放及投影吞吐量。
    func testCompactionRuleAttachmentRetentionAndDocxExtractionPerf() async throws {
        // 1. Verify single-pass early-exit Word XML extraction (paragraphs, tabs, XML entities, clamp)
        let sampleXml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <w:document><w:body>
          <w:p><w:r><w:t>规则一：每轮必须包含环境描写 &amp; 心理细节</w:t></w:r></w:p>
          <w:p><w:r><w:t>规则二：单次回复不超过 1200 字</w:t><w:tab/><w:t>禁止「突然」&lt;硬性&gt;</w:t></w:r></w:p>
        </w:body></w:document>
        """
        let extracted = AttachmentStore.extractPlainTextFromWordXml(sampleXml)
        XCTAssertNotNil(extracted)
        XCTAssertTrue(extracted?.contains("规则一：每轮必须包含环境描写 & 心理细节") == true)
        XCTAssertTrue(extracted?.contains("规则二：单次回复不超过 1200 字\t禁止「突然」<硬性>") == true)

        // The first rule document and screenshot have unique bytes. Every other eligible
        // source occurs again under a different local path in the uncovered tail. A shared
        // filename prefix, an equal size or a text file with a similar name proves nothing.
        let folder = AttachmentStore.filesDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let namespace = UUID().uuidString
        var originals = [URL]()
        defer { for url in originals { try? FileManager.default.removeItem(at: url) } }
        func fixture(index: Int, media: String, content: UInt8, bytes: Int) throws -> String {
            let name = "perf-\(namespace)-\(index).\(media)"
            let url = folder.appendingPathComponent(name)
            try Data(repeating: content, count: bytes).write(to: url, options: .withoutOverwriting)
            originals.append(url)
            return name
        }
        // 2. Build 200-round heavy RP session with 8 spans + 200 mixed rule/casual files & images
        var msgs: [ChatMessage] = []
        msgs.reserveCapacity(400)
        let now = Date()
        for i in 1...200 {
            var files: [FileAttachment] = []
            if i % 4 == 1 {
                let isRuleDoc = (i % 20 == 1)
                files.append(
                    FileAttachment(
                        id: "doc-\(i)",
                        name: isRuleDoc ? "写作格式规范_\(i).docx" : "整本小说_\(i).txt",
                        size: isRuleDoc ? 24_000 : 220_000,
                        isImage: false,
                        mimeType: isRuleDoc ? "application/vnd.openxmlformats-officedocument.wordprocessingml.document" : "text/plain",
                        localFileName: try fixture(index: i, media: isRuleDoc ? "docx" : "txt",
                            content: i == 1 ? 80 : UInt8(isRuleDoc ? 1 + (i / 20) % 2 : 10 + i % 6),
                            bytes: isRuleDoc ? 24_000 : 220_000)
                    )
                )
            }
            if i % 2 == 0 {
                let isRuleImg = (i % 16 == 0)
                files.append(
                    FileAttachment(
                        id: "img-\(i)",
                        name: isRuleImg ? "对话规则截图_\(i).png" : "随手配图_\(i).jpg",
                        size: 180_000,
                        isImage: true,
                        mimeType: "image/png",
                        localFileName: try fixture(index: i, media: "png",
                            content: i == 16 ? 180 : UInt8(i % 12 + 100), bytes: 180_000)
                    )
                )
            }
            let u = ChatMessage(
                role: .user,
                content: i % 16 == 0 ? "请严格遵守这张图里的格式与环境描写规则。" : "继续第 \(i) 轮剧情推进。",
                files: files,
                createdAt: now.addingTimeInterval(Double(i * 2))
            )
            let a = ChatMessage(
                role: .assistant,
                content: "明白，第 \(i) 轮夜雨长街风声渐起，人物神态与伏笔自然延续。",
                usage: i == 200 ? MessageTokenUsage(inputTokens: 30_500, outputTokens: 400) : nil,
                createdAt: now.addingTimeInterval(Double(i * 2 + 1))
            )
            msgs.append(u)
            msgs.append(a)
        }

        var spans: [CompactionSpan] = []
        for s in 0..<8 {
            let startIdx = s * 40
            let endIdx = startIdx + 39
            spans.append(
                CompactionSpan(
                    id: UUID(),
                    startMessageId: msgs[startIdx].id,
                    endMessageId: msgs[endIdx].id,
                    title: "第 \(s * 20 + 1)–\((s + 1) * 20) 轮剧情记忆",
                    summary: "### 0. 硬性格式、篇幅与写作约束\n- 必须写环境描写",
                    keywords: ["环境描写"],
                    editedByUser: nil,
                    disabled: nil,
                    source: .auto,
                    coveredRounds: 20,
                    originalTokensEstimate: 14_000,
                    summaryTokensEstimate: 600,
                    model: "deepseek-v4.1-flash",
                    createdAt: now,
                    updatedAt: now
                )
            )
        }

        // Verify rule files + screenshots survive compaction with strict caps & Prefix Cache immutability
        XCTAssertEqual(originals.count, 150)
        XCTAssertEqual(Set(originals).count, originals.count)
        let projected1 = await Task.detached { [msgs, spans] in
            ContextCompaction.projectContextItems(history: msgs, compactions: spans)
        }.value
        var docsCount = 0
        var imgsCount = 0
        var hasGiantTxt = false
        for item in projected1 {
            if case .compaction(let sp, let carried) = item {
                for f in carried {
                    XCTAssertTrue(["doc-1", "img-16"].contains(f.id), "A file already in an original turn should not be carried again")
                    if f.isImage { imgsCount += 1 } else { docsCount += 1 }
                    if f.size >= 220_000 && f.name.hasSuffix(".txt") { hasGiantTxt = true }
                }
                if !carried.isEmpty {
                    let pair = ContextCompaction.toCompactionMessagePair(sp, carriedFiles: carried)
                    XCTAssertTrue(pair.userText.contains("严格遵循记忆与附件中的格式规范"))
                }
            }
        }
        XCTAssertTrue(docsCount >= 1 && docsCount <= ContextCompaction.maxCarriedCompactionDocs)
        XCTAssertTrue(imgsCount >= 1 && imgsCount <= ContextCompaction.maxCarriedCompactionImages)
        XCTAssertEqual(docsCount, 1, "Only the unique first document belongs in carried files")
        XCTAssertEqual(imgsCount, 1, "Only the unique screenshot belongs in carried files")
        XCTAssertFalse(hasGiantTxt)

        // Verify incremental auto-compact suppresses 6-round churn when active spans exist
        let tail14Slice = Array(msgs[0..<(160 * 2 + 14 * 2)])
        let auto6 = ContextCompaction.selectAutoCompactionTargets(
            visibleMessages: tail14Slice,
            compactions: spans,
            compactionsUpdatedAt: now
        )
        XCTAssertTrue(auto6.isEmpty)

        // Verify formatTranscriptForCompaction includes ### 0 section & resolved attachment text
        let sampleTarget = CompactionTarget(
            rounds: [(question: msgs[0], reply: msgs[1])],
            startMessageId: msgs[0].id,
            endMessageId: msgs[1].id,
            startRoundNumber: 1,
            endRoundNumber: 1,
            scene: .creative,
            title: "第 1–1 轮剧情记忆",
            originalTokensEstimate: 200,
            previousSummaries: []
        )
        let prompt = ContextCompaction.formatTranscriptForCompaction(sampleTarget) { _ in extracted }
        XCTAssertTrue(prompt.contains("### 0. 硬性格式、篇幅与写作约束"))
        XCTAssertTrue(prompt.contains("规则一：每轮必须包含环境描写 & 心理细节"))

        // Verify 1M hysteresis release
        let imgOnlySpan: [ProjectedContextItem] = [.compaction(spans[0], carriedFiles: [])]
        XCTAssertTrue(ContextCompaction.shouldRelease1MMode(effectiveTokens: 18_000, questionTokens: 500, projectedItems: imgOnlySpan))
        XCTAssertFalse(ContextCompaction.shouldRelease1MMode(effectiveTokens: 26_800, questionTokens: 500, projectedItems: imgOnlySpan))

        // 3. Perf stress: 500x 200-round projection + 100x 600KB Word XML single-pass early-exit extraction
        var projNanos: [UInt64] = []
        projNanos.reserveCapacity(500)
        for _ in 0..<500 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            // Include the cost of releasing Foundation temporaries in every sample.
            // A single test invocation otherwise holds 500 requests in one pool.
            autoreleasepool {
                _ = ContextCompaction.projectContextItems(history: msgs, compactions: spans)
            }
            projNanos.append(DispatchTime.now().uptimeNanoseconds - t0)
        }
        projNanos.sort()

        let paraXml = "<w:p><w:r><w:t>规则条款：必须写环境描写，对话使用直角引号「」，避免重复句式 &amp; 保持人物口癖。</w:t></w:r></w:p>"
        let bigXml = "<w:document><w:body>" + String(repeating: paraXml, count: 3_600) + "</w:body></w:document>"
        var xmlNanos: [UInt64] = []
        xmlNanos.reserveCapacity(100)
        for _ in 0..<100 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let text = AttachmentStore.extractPlainTextFromWordXml(bigXml)
            xmlNanos.append(DispatchTime.now().uptimeNanoseconds - t0)
            XCTAssertNotNil(text)
            XCTAssertLessThanOrEqual(text?.count ?? 0, 6_020)
        }
        xmlNanos.sort()
        let projP50 = percentileMs(projNanos, p: 0.50)
        let projP99 = percentileMs(projNanos, p: 0.99)
        let xmlP50 = percentileMs(xmlNanos, p: 0.50)
        let xmlP99 = percentileMs(xmlNanos, p: 0.99)
        print(String(format: "[PERF][iOS CompactionRuleRetention] proj200Rounds500x(docs=%d,imgs=%d) p50=%.3fms p99=%.3fms | wordXml600KB100x p50=%.2fms p99=%.2fms", docsCount, imgsCount, projP50, projP99, xmlP50, xmlP99))
        #if DEBUG
        XCTAssertLessThan(projP99, 60.0)
        XCTAssertLessThan(xmlP99, 120.0)
        #else
        XCTAssertLessThan(projP99, 10.0)
        XCTAssertLessThan(xmlP99, 20.0)
        #endif
    }
}
