//
//  CharacterStudioTests.swift
//  NuwaTests
//
//  模块职责：验证角色工坊（Character Studio）四大核心子系统：SQLite 双轨记忆防侵蚀机制、三层世界书检索与信息迷雾权限隔离、
//           PNG V2/V3 / CHARX / Studio 全量备份编解码与防串包校验，以及多气泡 IM 切分与导演 `<call_character>` 标签解析。
//  调用链与依赖：CharacterStudioTests -> KnowledgeDatabase / CharacterCreationService / CharacterCardImageCodec /
//              CharacterCardSource / StudioPackageCodec。
//  核心约束：
//  1. 不可变「事件」记忆严禁被 AI 的 `update` 指令覆盖篡改；可变「状态」槽位按 `slotKey` 原地去重更新且强制保持 `isPinned == false`；
//  2. 世界书检索严格执行信息迷雾（`allCharacters` / `specificCharacters` / `directorOnly`），禁止跨角色或向角色泄露导演机密，且 200+ 条目 p99 检索 < 25ms；
//  3. 同时内嵌 `chara`（V2）与 `ccv3`（V3）块的 PNG 角色卡必须优先采信 V3，且 Studio 导入器必须拒绝普通聊天备份 JSON；
//  4. 导演流 `<call_character>` 标签闭合后模型幻觉续写的角色台词必须从可见前缀中剥离。
//

import Foundation
import XCTest
@testable import Nuwa

/// 角色工坊知识库持久化、双轨记忆防侵蚀、信息迷雾检索、卡片编解码与导演标签解析测试套件。
final class CharacterStudioTests: XCTestCase {
    private var tempDir: URL!

    /// 创建每个测试用例隔离的临时目录以存放测试 SQLite 数据库文件。
    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nuwa-studio-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    /// 销毁临时目录及测试数据库。
    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - 1. SQLite KnowledgeDatabase Persistence & Dual-Track Memory Anti-Erosion

    /// 验证 SQLite 角色记忆往返持久化及双轨防侵蚀守卫：拦截对不可变「事件」的非法覆写、按 `slotKey` 去重更新可变「状态」（禁置顶）并正常追加新「偏好」。
    func testKnowledgeDatabaseRoundTripAndDualTrackMemoryAntiErosion() throws {
        let dbURL = tempDir.appendingPathComponent("test_knowledge.sqlite3")
        let db = KnowledgeDatabase(url: dbURL)

        let card = CharacterCard(
            id: "char-1",
            name: "沈听澜",
            aliases: ["阿澜", "沈师兄"],
            avatarPreset: .inkSword,
            persona: "清冷克制的江湖医者，说话短促克制。",
            openingGreeting: "怎么这么晚才来？"
        )
        try db.upsertCharacter(card)

        let eventMem = CharacterMemoryEntry(
            id: "mem-event-1",
            characterId: card.id,
            content: "在雨夜长街替用户包扎左手伤痕，约定下次去城南茶馆。",
            keywords: ["雨夜", "茶馆", "包扎"],
            category: "事件",
            slotKey: "",
            isPinned: false
        )
        let stateMem = CharacterMemoryEntry(
            id: "mem-state-1",
            characterId: card.id,
            content: "当前暂居城东客栈三楼。",
            keywords: ["客栈", "住处"],
            category: "状态",
            slotKey: "当前住处",
            isPinned: false
        )
        try db.upsertCharacterMemory(eventMem)
        try db.upsertCharacterMemory(stateMem)

        // Incoming AI mutation attempts:
        // 1) Illegal `update` trying to overwrite immutable `事件` (#1) -> MUST be blocked by anti-erosion guard!
        // 2) Valid `update` on mutable `状态` slot "当前住处" -> MUST overwrite slot cleanly and stay non-pinned!
        // 3) Valid `add` of a new `偏好` fact -> MUST append!
        let existing = db.loadAllCharacters().first?.memories ?? []
        XCTAssertEqual(existing.count, 2)
        let eventIdx = (existing.firstIndex(where: { $0.id == "mem-event-1" }) ?? 0) + 1
        let stateIdx = (existing.firstIndex(where: { $0.id == "mem-state-1" }) ?? 1) + 1
        let rawMutations = """
        [
          { "action": "update", "replace_index": \(eventIdx), "category": "事件", "content": "试图篡改旧事件", "keywords": ["篡改"], "slot_key": "", "pinned": true },
          { "action": "update", "replace_index": \(stateIdx), "category": "状态", "content": "已搬至城南药铺后院居住。", "keywords": ["城南", "药铺"], "slot_key": "当前住处", "pinned": true },
          { "action": "add", "category": "偏好", "content": "用户对海鲜过敏，不吃香菜。", "keywords": ["海鲜", "过敏", "香菜"], "slot_key": "", "pinned": false }
        ]
        """
        let parsed = CharacterCreationService.parseMemoryMutationsJson(
            rawMutations,
            characterId: card.id,
            existingMemories: existing,
            sourceSessionId: "sess-1"
        )
        for m in parsed {
            try db.upsertCharacterMemory(m)
        }

        let reloaded = KnowledgeDatabase(url: dbURL).loadAllCharacters()
        XCTAssertEqual(reloaded.count, 1)
        let mems = reloaded[0].memories
        XCTAssertTrue(mems.contains(where: { $0.content.contains("雨夜长街替用户包扎") }), "Immutable event memory was eroded!")
        XCTAssertFalse(mems.contains(where: { $0.content.contains("试图篡改旧事件") }), "Illegal mutation on immutable event should be blocked!")
        let locSlots = mems.filter { CharacterCreationService.slotsMatch($0.slotKey, "当前住处") }
        XCTAssertEqual(locSlots.count, 1, "Mutable slotKey should deduplicate cleanly to 1 active record")
        XCTAssertTrue(locSlots[0].content.contains("城南药铺后院"))
        XCTAssertFalse(locSlots[0].isPinned, "Mutable slot state must never stay pinned")
        XCTAssertTrue(mems.contains(where: { $0.category == "偏好" && $0.content.contains("海鲜过敏") }))
    }

    // MARK: - 2. Information Fog Isolation & 3-Tier Retrieval Stress (<15ms p99 over 200 entries)

    /// 验证世界书三层检索（常驻法则 / 关键词触发 / FTS 召回）在不同角色与导演视角下的信息迷雾机密隔离，以及 203 条目下 100 次检索 p99 < 25ms 性能指标。
    func testInformationFogAndThreeTierRetrievalStress() throws {
        let db = KnowledgeDatabase(url: tempDir.appendingPathComponent("fog_test.sqlite3"))
        let charA = CharacterCard(id: "char-a", name: "顾清辞", persona: "冷静谋士")
        let charB = CharacterCard(id: "char-b", name: "陆沉舟", persona: "热血少年")
        try db.upsertCharacter(charA)
        try db.upsertCharacter(charB)

        let group = CreationGroup(id: "grp-1", name: "长安诡事录", description: "盛唐悬疑", characterIds: [charA.id, charB.id])
        try db.upsertCreationGroup(group)

        var entries: [WorldbookEntry] = [
            WorldbookEntry(
                id: "lore-public",
                groupId: group.id,
                title: "朱雀大街宵禁",
                category: "常驻法则",
                content: "长安城亥时敲鼓宵禁，巡城武侯持铁牌巡街。",
                keywords: ["宵禁", "朱雀大街"],
                activationMode: .always,
                visibilityScope: .allCharacters,
                priority: 95
            ),
            WorldbookEntry(
                id: "lore-specific",
                groupId: group.id,
                title: "青铜虎符暗号",
                category: "组织秘密",
                content: "仅有顾清辞知晓：青铜虎符背面刻着西市典当行的密室机关。",
                keywords: ["虎符", "西市"],
                activationMode: .keyword,
                visibilityScope: .specificCharacters,
                allowedCharacterIds: [charA.id],
                priority: 90
            ),
            WorldbookEntry(
                id: "lore-director",
                groupId: group.id,
                title: "幕后真凶身份",
                category: "导演机密",
                content: "真正的幕后黑手其实是礼部侍郎，目前全员角色均不知情。",
                keywords: ["真凶", "幕后", "礼部侍郎"],
                activationMode: .keyword,
                visibilityScope: .directorOnly,
                priority: 100
            ),
        ]
        for idx in 0..<200 {
            entries.append(WorldbookEntry(
                id: "lore-bulk-\(idx)",
                groupId: group.id,
                title: "坊市轶闻 \(idx)",
                category: "地点",
                content: "第 \(idx) 条长安坊市记录，提及香料、胡商与夜市的常规风物。",
                keywords: ["坊市\(idx)", "夜市\(idx)"],
                activationMode: .keyword,
                visibilityScope: .allCharacters,
                priority: 50
            ))
        }
        try db.upsertWorldbookEntries(entries)

        // Character A sees public + specific, NEVER director secret!
        let resA = db.retrieveKnowledge(
            queryText: "我们去查一下青铜虎符和幕后真凶吧",
            groupEntries: entries,
            forCharacter: charA
        )
        let resALore = resA.pinnedLore + resA.triggeredLore + resA.ftsRecalledLore
        XCTAssertTrue(resA.pinnedLore.contains(where: { $0.id == "lore-public" }))
        XCTAssertTrue(resA.triggeredLore.contains(where: { $0.id == "lore-specific" }))
        XCTAssertFalse(resALore.contains(where: { $0.id == "lore-director" }), "Director secret leaked to Character A!")
        XCTAssertTrue(resA.blockedSecretTitles.contains("幕后真凶身份"))

        // Character B sees ONLY public, NEITHER specific NOR director secret!
        let resB = db.retrieveKnowledge(
            queryText: "我们去查一下青铜虎符和幕后真凶吧",
            groupEntries: entries,
            forCharacter: charB
        )
        let resBLore = resB.pinnedLore + resB.triggeredLore + resB.ftsRecalledLore
        XCTAssertFalse(resBLore.contains(where: { $0.id == "lore-specific" }), "CharA-specific secret leaked to CharB!")
        XCTAssertFalse(resBLore.contains(where: { $0.id == "lore-director" }), "Director secret leaked to CharB!")
        XCTAssertTrue(resB.blockedSecretTitles.contains("青铜虎符暗号"))
        XCTAssertTrue(resB.blockedSecretTitles.contains("幕后真凶身份"))

        // Director sees everything
        let resDirector = db.retrieveKnowledge(
            queryText: "我们去查一下青铜虎符和幕后真凶吧",
            groupEntries: entries,
            forCharacter: nil
        )
        XCTAssertTrue(resDirector.triggeredLore.contains(where: { $0.id == "lore-director" }))
        XCTAssertTrue(resDirector.blockedSecretTitles.isEmpty)

        // Latency benchmark across 100 queries on 203 entries
        var samplesMs: [Double] = []
        for i in 0..<100 {
            let t0 = CFAbsoluteTimeGetCurrent()
            _ = db.retrieveKnowledge(
                queryText: "检查坊市\(i % 200)的青铜虎符与幕后真凶",
                groupEntries: entries,
                forCharacter: charA
            )
            samplesMs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        }
        samplesMs.sort()
        let p99 = samplesMs[Int(Double(samplesMs.count - 1) * 0.99)]
        XCTAssertLessThan(p99, 25.0, "3-tier retrieval p99 exceeded 25ms: \(p99)ms")
    }

    // MARK: - 3. PNG V3/V2 & CHARX & SillyTavern Card Codec

    /// 验证 PNG（V3 优先于 V2 并提取内嵌世界书）、`.charx` 无压缩 ZIP 角色包与 Studio 全量 JSON 备份的编解码往返，并确保聊天会话备份 JSON 不会被误识别为工坊包。
    func testPngCharacterCardAndCharxAndStudioBackupRoundTrip() {
        // Construct a minimal valid PNG with both `chara` (V2) and `ccv3` (V3) tEXt chunks -> V3 must win!
        let v2Json = #"{"spec":"chara_card_v2","data":{"name":"旧版名","description":"V2描述","first_mes":"V2开场"}}"#
        let v3Json = #"{"spec":"chara_card_v3","data":{"name":"星野凛","description":"外冷内热的侦探少女","personality":"敏锐","first_mes":"案件的线索就在眼前。","character_book":{"name":"侦探手账","entries":[{"comment":"红雾事件","keys":["红雾"],"content":"三年前港口的离奇失踪案。","constant":false,"enabled":true}]}}}"#
        let v2B64 = Data(v2Json.utf8).base64EncodedString()
        let v3B64 = Data(v3Json.utf8).base64EncodedString()

        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        png.append(makePngChunk(type: "IHDR", payload: Data(repeating: 0, count: 13)))
        png.append(makePngChunk(type: "tEXt", payload: Data("chara\0\(v2B64)".utf8)))
        png.append(makePngChunk(type: "tEXt", payload: Data("ccv3\0\(v3B64)".utf8)))
        png.append(makePngChunk(type: "IEND", payload: Data()))

        let draft = CharacterCardImageCodec.parsePngCardBytes(png)
        XCTAssertNotNil(draft)
        XCTAssertEqual(draft?.name, "星野凛")
        XCTAssertEqual(draft?.sourceKind, .pngCCV3)
        XCTAssertEqual(draft?.openingGreeting, "案件的线索就在眼前。")
        XCTAssertEqual(draft?.embeddedWorldbook.count, 1)
        XCTAssertEqual(draft?.embeddedWorldbook.first?.title, "红雾事件")

        // Construct a stored ZIP `.charx` archive with card.json
        let charxData = makeStoredZip(entries: [("card.json", Data(v3Json.utf8))])
        let charxDraft = CharacterCardImageCodec.parseCharxBytes(charxData)
        XCTAssertNotNil(charxDraft)
        XCTAssertEqual(charxDraft?.name, "星野凛")
        XCTAssertEqual(charxDraft?.sourceKind, .charxV3)

        #if canImport(UIKit)
        for bytes in [png, charxData, Data(v3Json.utf8)] {
            guard case .local(let value, _) = CharacterCardSource.inspect(bytes) else {
                return XCTFail("An embedded card must stay on the local path")
            }
            XCTAssertEqual(value.name, "星野凛")
        }
        #endif

        // Studio Full Backup JSON round-trip & Chat-Backup Guard
        let card = CharacterCard(
            id: "c-rt",
            name: "星野凛",
            persona: "侦探少女",
            memories: [CharacterMemoryEntry(characterId: "c-rt", content: "记得港口的红雾", keywords: ["红雾"], category: "事件")]
        )
        let grp = CreationGroup(id: "g-rt", name: "港口诡案", description: "推理企划", characterIds: ["c-rt"])
        let lore = WorldbookEntry(id: "l-rt", groupId: "g-rt", title: "港口灯塔", content: "每晚十点熄灯。", keywords: ["灯塔"])
        let exported = StudioPackageCodec.exportAllStudioDataJson(
            groups: [grp],
            characters: [card],
            worldbookByGroupId: [grp.id: [lore]]
        )
        let restored = StudioPackageCodec.importProjectOrWorldbookJson(exported)
        XCTAssertNotNil(restored)
        XCTAssertEqual(restored?.characters.count, 1)
        XCTAssertEqual(restored?.characters.first?.memories.count, 1)
        XCTAssertEqual(restored?.groups.count, 1)
        XCTAssertEqual(restored?.worldbook.count, 1)

        // Must NOT mistake a Nuwa chat session export JSON for a Studio JSON
        let chatBackupJson = #"{"sessions":[{"id":"s1","title":"普通聊天","messages":[]}]}"#
        XCTAssertNil(StudioPackageCodec.importProjectOrWorldbookJson(chatBackupJson))
    }

    // MARK: - 4. Multi-Bubble IM Splitter, Style Override & Director <call_character> Parser

    func testFirstCharacterReplyPublishesOneRoundWithOrWithoutGreeting() {
        for hasGreeting in [false, true] {
            var session = ChatSession(title: "沈听澜")
            session.autoCompact = true
            let question = ChatMessage(role: .user, content: "今晚下雨了，一起去喝茶吗？")
            let pending = ChatMessage(role: .assistant, content: "", status: .pending)
            let greeting = ChatMessage(role: .assistant, content: "你好。")
            session.appendBranch(parentId: nil, newMessages: hasGreeting ? [greeting, question, pending] : [question, pending])
            let initial = ChatStore.buildTimeline(for: session, version: 1)
            XCTAssertEqual(initial.contextStats.totalRounds, 0)
            XCTAssertFalse(initial.contextStats.showsSessionSettings(character: true, automatic: true, compacting: false))

            let last = session.messages.count - 1
            var draft = session.messages[last]
            draft.status = .streaming
            draft.content = NuwaUITestMode.simulatedCharacterChunks.joined()
            draft.blocks = [.text(id: UUID(), text: draft.content, citations: [], isTemplate: false)]
            session.messages[last] = draft
            XCTAssertEqual(ChatStore.buildTimeline(for: session, version: 2).contextStats.totalRounds, 0)
            session.messages[last] = NuwaUITestMode.finishedReply(draft)
            let final = ChatStore.buildTimeline(for: session, version: 3)
            XCTAssertEqual(final.messages.count, initial.messages.count)
            XCTAssertEqual(final.messages.last?.parentId, question.id)
            XCTAssertEqual(final.messages.last?.stopReason, "end_turn")
            XCTAssertEqual(final.contextStats.totalRounds, 1)
            XCTAssertTrue(final.contextStats.showsSessionSettings(character: true, automatic: true, compacting: false))
            XCTAssertEqual(CharacterCreationService.splitCharacterChatBubbles(draft.content).count, 2)
        }
    }

    /// 验证人设文风覆盖检测、IM 多气泡切分（保护 Markdown 代码围栏完整）、流式空内容输入态指示器、导演 `<call_character>` 幻觉后缀截断及联网搜索系统提示词注入。
    func testMultiBubbleSplitterStyleOverrideAndCharacterCalls() {
        XCTAssertFalse(CharacterCreationService.hasExplicitStyleOrFormatOverride(persona: "温柔毒舌的青梅竹马"))
        XCTAssertTrue(CharacterCreationService.hasExplicitStyleOrFormatOverride(persona: "要求每次输出500字以上，带环境描写"))

        let bubbles = CharacterCreationService.splitCharacterChatBubbles("刚到家\n\n外面雨好大，你带伞了吗？\n\n记得喝点热的")
        XCTAssertEqual(bubbles.count, 3)
        XCTAssertEqual(bubbles[0], "刚到家")

        // Code fence stays intact as a single bubble
        let codeBubbles = CharacterCreationService.splitCharacterChatBubbles("看这段代码：\n\n```swift\nlet a = 1\n\nlet b = 2\n```")
        XCTAssertEqual(codeBubbles.count, 2)
        XCTAssertTrue(codeBubbles[1].contains("let b = 2"))

        // Streaming state keeps typing bubble active while empty / thinking
        let emptyStream = CharacterCreationService.splitStreamingCharacterBubbles("", isStreaming: true)
        XCTAssertTrue(emptyStream.showTypingIndicator)
        XCTAssertTrue(emptyStream.committedBubbles.isEmpty)

        // The director's call stays hidden while later frames are still pending.
        let directorRaw = """
        夜色渐沉，巷口传来脚步声。
        <call_character name="沈听澜">
        <knowledge>雨夜长街，灯笼熄灭了一半。</knowledge>
        <prompt>你听到身后有脚步声逼近，第一反应是什么？</prompt>
        </call_character>
        """
        let hallucinatedAfterTag = directorRaw + "\n沈听澜冷冷地回答：这绝不可能，我方才已经查验过现场的每一处细节。"
        XCTAssertEqual(CharacterCreationService.visibleDirectorStreamPrefix(hallucinatedAfterTag), "夜色渐沉，巷口传来脚步声。")
        XCTAssertEqual(try CharacterCreationService.completedDirectorPlan(hallucinatedAfterTag).calls.count, 1)
        let visiblePrefix = CharacterCreationService.visibleDirectorStreamPrefix(directorRaw)
        XCTAssertEqual(visiblePrefix, "夜色渐沉，巷口传来脚步声。")
        let extracted = CharacterCreationService.extractCharacterCalls(directorRaw)
        XCTAssertEqual(extracted.calls.count, 1)
        XCTAssertEqual(extracted.calls[0].characterName, "沈听澜")
        XCTAssertTrue(extracted.calls[0].injectedKnowledge.contains("雨夜长街"))
        XCTAssertTrue(extracted.calls[0].promptToCharacter.contains("脚步声"))

        // Search-enabled character system prompt includes explicit web search guidance
        let sysPrompt = CharacterCreationService.buildCharacterSystemPrompt(
            character: CharacterCard(name: "沈听澜", persona: "江湖医者"),
            group: nil,
            pinnedLore: [],
            pinnedMemories: [],
            isSubAgentInvocation: false,
            searchEnabled: true
        )
        XCTAssertTrue(sysPrompt.contains("联网搜索已开启"))
    }

    // MARK: - Binary Helpers

    /// 构造带大端长度头、4 字节块类型与占位 CRC 尾部的合成 PNG 数据块。
    private func makePngChunk(type: String, payload: Data) -> Data {
        var out = Data()
        var len = UInt32(payload.count).bigEndian
        out.append(Data(bytes: &len, count: 4))
        out.append(Data(type.utf8.prefix(4)))
        out.append(payload)
        var crc = UInt32(0).bigEndian
        out.append(Data(bytes: &crc, count: 4))
        return out
    }

    /// 构造采用 STORE（无压缩）方式的最小标准 ZIP 字节流，用于合成 `.charx` 测试归档。
    private func makeStoredZip(entries: [(name: String, data: Data)]) -> Data {
        var body = Data()
        var central = Data()
        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let localOffset = UInt32(body.count)

            body.append(contentsOf: [0x50, 0x4B, 0x03, 0x04]) // Local file header signature
            appendU16(&body, 20) // version needed
            appendU16(&body, 0)  // flags
            appendU16(&body, 0)  // compression = STORE
            appendU16(&body, 0)  // mod time
            appendU16(&body, 0)  // mod date
            appendU32(&body, 0)  // crc32
            appendU32(&body, UInt32(entry.data.count))
            appendU32(&body, UInt32(entry.data.count))
            appendU16(&body, UInt16(nameData.count))
            appendU16(&body, 0)  // extra len
            body.append(nameData)
            body.append(entry.data)

            central.append(contentsOf: [0x50, 0x4B, 0x01, 0x02]) // Central dir header
            appendU16(&central, 20)
            appendU16(&central, 20)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU32(&central, 0)
            appendU32(&central, UInt32(entry.data.count))
            appendU32(&central, UInt32(entry.data.count))
            appendU16(&central, UInt16(nameData.count))
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU32(&central, 0)
            appendU32(&central, localOffset)
            central.append(nameData)
        }
        let cdOffset = UInt32(body.count)
        let cdSize = UInt32(central.count)
        body.append(central)

        body.append(contentsOf: [0x50, 0x4B, 0x05, 0x06]) // End of central dir
        appendU16(&body, 0)
        appendU16(&body, 0)
        appendU16(&body, UInt16(entries.count))
        appendU16(&body, UInt16(entries.count))
        appendU32(&body, cdSize)
        appendU32(&body, cdOffset)
        appendU16(&body, 0)
        return body
    }

    /// 向缓冲区追加小端序 16 位无符号整数。
    private func appendU16(_ data: inout Data, _ value: UInt16) {
        var v = value.littleEndian
        data.append(Data(bytes: &v, count: 2))
    }

    /// 向缓冲区追加小端序 32 位无符号整数。
    private func appendU32(_ data: inout Data, _ value: UInt32) {
        var v = value.littleEndian
        data.append(Data(bytes: &v, count: 4))
    }
}
