//
//  ClientIntegrityTests.swift
//  NuwaTests
//
//  模块职责：验证客户端基础路由与状态机不变量，涵盖 Provider 验活与文件 `purpose` 路由、语音识别路由前置校验、
//           流式回复文本缓冲与时间线重绘键、相册缩略图批次代际隔离、草稿箱一次性语音票据与长图切片连带删除、
//           App Store 国家区号回退及 iCloud 云备份容器准入策略。
//  调用链与依赖：ClientIntegrityTests -> ProviderRouting / SpeechRoute / ReplyTextBuffer / TimelineReplyState /
//              ThumbnailBatch / DraftStore / StorefrontLookup / CloudBackupPolicy。
//  核心约束：
//  1. 官方 Anthropic 与兼容端点严格区分鉴权头（`x-api-key` vs `Authorization`）且拒绝伪造后缀域名、明文 HTTP、非标端口及含 userinfo 的 URL；
//  2. 草稿箱语音回调票据仅允许消费一次，跨会话切换、显式作废或用户打字编辑均使在途票据失效；
//  3. 删除某张照片生成的任一切片附件时，必须按 `sourcePhotoAssetId` 连带移除同源切片并保护其他独立图片。
//

import Foundation
import XCTest
@testable import Nuwa

/// 客户端路由鉴权、时间线状态键、缩略图批次、草稿箱交互与云备份策略完整性测试套件。
final class ClientIntegrityTests: XCTestCase {
    /// 验证官方 Anthropic、Anthropic 兼容端点与 Gemini 的密钥校验请求构造、文件 Beta 头按需附加及非法/欺骗域名拦截。
    func testVerificationMatchesOfficialHostsAndPreservesCompatibleEndpoints() throws {
        let value = UUID().uuidString
        for base in ["https://api.anthropic.com", "https://api.anthropic.com/v1/"] {
            var request = try ProviderRouting.verificationRequest(key: value, api: .anthropic, baseURL: base)
            XCTAssertEqual(request.url?.path, "/v1/models")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertTrue(request.value(forHTTPHeaderField: "x-api-key") == value)
            XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
            XCTAssertNil(request.value(forHTTPHeaderField: "anthropic-beta"))
            ProviderRouting.authenticateAnthropic(&request, secret: value, account: false, files: true)
            XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-beta"), AIClient.filesBetaHeader)
        }
        let compatible = try ProviderRouting.verificationRequest(key: value, api: .anthropic, baseURL: AIClient.deepSeekOrigin)
        XCTAssertEqual(compatible.url?.path, "/models")
        XCTAssertTrue(compatible.value(forHTTPHeaderField: "Authorization") != nil)
        let gemini = try ProviderRouting.verificationRequest(key: value, api: .gemini, baseURL: " \n")
        XCTAssertEqual(gemini.url?.host, URL(string: AIClient.defaultGeminiBaseUrl)?.host)
        XCTAssertTrue(gemini.value(forHTTPHeaderField: "x-goog-api-key") == value)
        XCTAssertFalse(ProviderRouting.isAnthropic("https://api.anthropic.com.test.invalid"))
        XCTAssertFalse(ProviderRouting.isDeepSeek("http://api.deepseek.com"))
        XCTAssertFalse(ProviderRouting.isDeepSeek("https://api.deepseek.com:8080"))
        XCTAssertThrowsError(try ProviderRouting.verificationRequest(key: value, api: .anthropic, baseURL: "https://user@test.invalid"))
    }

    /// 验证云端语音识别路由仅对激活中的兼容 OpenAI 协议生效（拦截官方 DeepSeek 自动欺骗后缀与 Gemini/Anthropic），且文件上传 `purpose` 严格遵循协议规范。
    func testSpeechUsesOnlyActiveCompatibleAPIKeyAndVisionPurposeFollowsProtocol() {
        func route(_ engine: SpeechEngineOption, _ active: Bool, _ api: ApiProtocol, _ url: String) -> SpeechRoute? {
            SpeechRoute(engine: engine, usesAPIKey: active, api: api, baseURL: url, secret: UUID().uuidString)
        }
        XCTAssertTrue(route(.auto, true, .openai, AIClient.deepSeekOrigin) != nil)
        XCTAssertTrue(route(.cloud, false, .openai, AIClient.deepSeekOrigin) == nil)
        XCTAssertTrue(route(.auto, true, .openai, "https://api.deepseek.com.test.invalid") == nil)
        XCTAssertTrue(route(.cloud, true, .openai, "https://proxy.test.invalid") != nil)
        XCTAssertTrue(route(.cloud, true, .gemini, AIClient.defaultGeminiBaseUrl) == nil)
        XCTAssertTrue(route(.cloud, true, .anthropic, "https://api.anthropic.com") == nil)
        for official in [true, false] {
            XCTAssertNil(ProviderRouting.filePurpose("vision", openAI: false, officialAnthropic: official, isImage: true))
        }
        XCTAssertNil(ProviderRouting.filePurpose("user_data", openAI: false, officialAnthropic: true, isImage: false))
        XCTAssertEqual(ProviderRouting.filePurpose("vision", openAI: true, officialAnthropic: false, isImage: true), "vision")
    }

    /// 验证 `ReplyTextBuffer` 按块类型分流正文与思考增量，且 `TimelineReplyState` 包含思考展开开关、记忆提取角色 ID 与子角色调用状态以驱动精准刷新。
    func testReplyStartsAndTimelineKeyContainAllVisibleState() {
        var text = ReplyTextBuffer(content: "前", reasoning: "")
        text.begin(.text(id: UUID(), text: "文", citations: [], isTemplate: false))
        text.begin(.thinking(id: UUID(), text: "思", signature: nil, startedAt: nil, endedAt: nil, elapsedSeconds: nil))
        text.content += "后"
        text.reasoning += "考"
        XCTAssertEqual(text.content, "前文后")
        XCTAssertEqual(text.reasoning, "思考")
        var call = CharacterInvocationRecord(sessionId: "s", assistantMessageId: "a", characterId: "c", characterName: "A")
        func state(_ expand: Bool = false, _ memory: String? = nil) -> TimelineReplyState {
            TimelineReplyState(alwaysExpandThinking: expand, extractingMemoryCharacterId: memory, invocations: [call])
        }
        let old = state()
        XCTAssertNotEqual(old, state(true))
        XCTAssertNotEqual(old, state(false, "c"))
        call.status = .done
        XCTAssertNotEqual(old, state())
    }

    /// 验证相册重开递增代际后，旧代际迟到的缩略图入队与定时刷盘均被拒绝，不污染新批次。
    func testThumbnailTimerCannotFlushReopenedPicker() {
        var batch = ThumbnailBatch<String>()
        let first = batch.restart()
        XCTAssertTrue(batch.enqueue("old", id: "A", generation: first))
        let second = batch.restart()
        XCTAssertFalse(batch.enqueue("late", id: "B", generation: first))
        XCTAssertTrue(batch.enqueue("new", id: "A", generation: second))
        XCTAssertNil(batch.drain(generation: first))
        XCTAssertFalse(batch.enqueue("next", id: "B", generation: second))
        XCTAssertEqual(batch.drain(generation: second), ["A": "new", "B": "next"])
        XCTAssertTrue(batch.enqueue("more", id: "C", generation: second))
    }

    /// 验证草稿箱语音输入票据具备一次性消费语义，不会串入其他会话、不会在作废后生效，也不会覆盖用户在识别期间新键入的文本。
    @MainActor
    func testVoiceCallbackIsOneShotAndCannotCrossSessionOrOverwriteTyping() async {
        let store = DraftStore()
        let first = UUID(), second = UUID()
        let stale = store.beginVoiceInput(for: first)
        XCTAssertFalse(store.acceptVoiceInput("voice", ticket: stale, activeSession: second))
        let aba = store.beginVoiceInput(for: first)
        store.invalidateVoiceInput()
        XCTAssertFalse(store.acceptVoiceInput("voice", ticket: aba, activeSession: first))
        let changed = store.beginVoiceInput(for: first)
        store.setText("typed", for: first)
        XCTAssertFalse(store.acceptVoiceInput("voice", ticket: changed, activeSession: first))
        let fresh = store.beginVoiceInput(for: first)
        XCTAssertTrue(store.acceptVoiceInput("voice", ticket: fresh, activeSession: first))
        XCTAssertFalse(store.acceptVoiceInput("again", ticket: fresh, activeSession: first))
        XCTAssertEqual(store.draft(for: first).text, "typed voice")
        XCTAssertEqual(store.draft(for: second), DraftEntry())
    }

    /// 验证相册选图失败保留各自具体的 Toast 错误提示，且移除某张照片附件时仅一并清理共享同一 `sourcePhotoAssetId` 的长图切片。
    @MainActor
    func testPickerRejectionKeepsSpecificErrorAndRemovingPhotoDropsOnlyItsSlices() async {
        let store = DraftStore(), id = UUID()
        var toasts: [String] = []
        let batch = store.beginPhotoSelection(for: id, onToast: { toasts.append($0) }) { _, name, _ in
            toasts.append(name)
            return name == "size" ? nil : Task { false }
        }
        await batch.receive(Data(), "size", nil)
        await batch.receive(Data(), "limit", nil)
        batch.finish()
        XCTAssertTrue(store.draft(for: id).attachments.isEmpty)
        XCTAssertEqual(toasts, ["size", "limit"])
        let files = ["A", "B", "C"].map { name in
            FileAttachment(name: name, size: 1, isImage: true, localFileName: name)
        }
        var removed = Set<String>()
        store.onDiscardFiles = { removed.formUnion($0) }
        store.drafts[id.uuidString] = DraftEntry(attachments: files.map {
            DraftAttachment(id: $0.id, file: $0, status: .done, sourcePhotoAssetId: $0.name == "B" ? nil : "same")
        })
        store.removeAttachment(fileId: files[0].id, for: id)
        XCTAssertEqual(store.draft(for: id).attachments.map(\.file.name), ["B"])
        XCTAssertEqual(removed, ["A", "C"])
    }

    /// 验证版本更新检查优先采用 App Store Storefront 国家码并回退至系统区域设置，未知或缺失时不硬编码特定国家参数。
    func testAppUpdateUsesStorefrontWithLocaleFallbackAndNoHardcodedCountry() throws {
        XCTAssertEqual(StorefrontLookup.country("USA", fallback: "CN"), "us")
        XCTAssertEqual(StorefrontLookup.country("JPN", fallback: "DE"), "jp")
        XCTAssertEqual(StorefrontLookup.country("GBR", fallback: nil), "gb")
        XCTAssertEqual(StorefrontLookup.country("CHN", fallback: "US"), "cn")
        XCTAssertEqual(StorefrontLookup.country(nil, fallback: "SG"), "sg")
        XCTAssertEqual(StorefrontLookup.country("unknown", fallback: "FR"), "fr")
        let url = try XCTUnwrap(StorefrontLookup.url(bundleID: "test.example", storefront: nil, region: nil))
        XCTAssertFalse(url.absoluteString.contains("country="))
    }

    /// 验证 iCloud 备份目录解析同时要求已配置合法容器标识符（非空且非未展开宏）、用户已登录 iCloud 且容器路径实际可打开。
    func testCloudBackupRequiresConfiguredIdentifierSignedInAccountAndOpenContainer() {
        let folder = URL(fileURLWithPath: "container")
        XCTAssertNil(CloudBackupPolicy.resolve(nil, signedIn: true) { _ in XCTFail("Unexpected resolution"); return folder })
        XCTAssertNil(CloudBackupPolicy.resolve("$(UNCONFIGURED)", signedIn: true) { _ in folder })
        XCTAssertNil(CloudBackupPolicy.resolve("iCloud.example.test", signedIn: false) { _ in folder })
        XCTAssertNil(CloudBackupPolicy.resolve("iCloud.example.test", signedIn: true) { _ in nil })
        XCTAssertEqual(CloudBackupPolicy.resolve("iCloud.example.test", signedIn: true) { _ in folder }, folder)
    }

    /// 验证自动标题默认全渠道开启策略（显式关闭仍尊重）、闭合/未闭合思考块与占位词清洗、临时标题识别及流式 Markdown 导出格式。
    func testAutoTitlePolicySanitizationAndStreamingMarkdownExport() throws {
        XCTAssertTrue(ChatTitleGenerator.effectiveAutoGenerateTitle(preference: nil, isUsingDeepSeekAccount: true))
        XCTAssertTrue(ChatTitleGenerator.effectiveAutoGenerateTitle(preference: nil, isUsingDeepSeekAccount: false))
        XCTAssertTrue(ChatTitleGenerator.effectiveAutoGenerateTitle(preference: true, isUsingDeepSeekAccount: false))
        XCTAssertFalse(ChatTitleGenerator.effectiveAutoGenerateTitle(preference: false, isUsingDeepSeekAccount: true))
        XCTAssertFalse(ChatTitleGenerator.effectiveAutoGenerateTitle(preference: false, isUsingDeepSeekAccount: false))

        XCTAssertEqual(
            ChatTitleGenerator.sanitize("<think>分析主题</think>\n标题：《古风长文润色指南》！\n附注"),
            "古风长文润色指南"
        )
        XCTAssertEqual(ChatTitleGenerator.sanitize("### \"Swift Async Guide\"."), "Swift Async Guide")
        XCTAssertEqual(ChatTitleGenerator.sanitize("小说标题：《月球上的园丁》"), "月球上的园丁")
        XCTAssertNil(ChatTitleGenerator.sanitize("<think>无正文</think>   "))
        XCTAssertNil(ChatTitleGenerator.sanitize("<think>思考未闭合被截断"))
        XCTAssertNil(ChatTitleGenerator.sanitize("新对话"))

        let novelMsg = ChatMessage(role: .user, content: "请写一篇短篇小说：一位机器人在月球上发现了一朵花。")
        let prov = ChatTitleGenerator.provisionalTitle(ChatTitleGenerator.questionSummary(novelMsg))
        XCTAssertTrue(ChatTitleGenerator.isProvisionalTitle(prov, firstUserMessage: novelMsg))
        XCTAssertFalse(ChatTitleGenerator.isProvisionalTitle("月球上的园丁", firstUserMessage: novelMsg))
        let userOnlyPrompt = ChatTitleGenerator.buildUserPrompt(question: novelMsg.content, locale: .zhCN)
        XCTAssertTrue(userOnlyPrompt.contains("用户需求："))
        XCTAssertFalse(userOnlyPrompt.contains("助手："))

        var u1 = ChatMessage(role: .user, content: "请写一段开场白")
        let a1 = ChatMessage(parentId: u1.id, role: .assistant, content: "雨落青瓦，长街灯火初明。", reasoning: "构思江南意象")
        u1.selectedChildId = a1.id
        let session = ChatSession(title: "江南夜雨", rootMessageId: u1.id, messages: [u1, a1])
        let fileName = DeepSeekZipExporter.markdownFileName(singleTitle: session.title)
        XCTAssertTrue(fileName.hasSuffix(".md"))
        let url = try DeepSeekZipExporter.writeTemporaryMarkdownFile(fileName: fileName, sessions: [session])
        defer { try? FileManager.default.removeItem(at: url) }
        let md = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(md.contains("# 江南夜雨"))
        XCTAssertTrue(md.contains("<details><summary>深度思考</summary>"))
        XCTAssertTrue(md.contains("雨落青瓦，长街灯火初明。"))
    }

    /// 验证关闭环境/时间上下文、自定义最大输出 Token 持久化、分支删除/裁剪树与压缩长度预算提示词。
    @MainActor
    func testBranchDeletionMaxOutputTokensAndTimeContextSettings() {
        let suiteName = "nuwa.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let vault = CredentialVault(load: { _ in nil }, save: { _, _ in true })
        let store = SettingsStore(defaults: defaults, vault: vault, balanceLoader: { _, _, _, _ in nil })
        XCTAssertTrue(store.includeTimeContext)
        XCTAssertNil(store.maxOutputTokens)

        store.includeTimeContext = false
        store.maxOutputTokens = 16384
        let reloaded = SettingsStore(defaults: defaults, vault: vault, balanceLoader: { _, _, _, _ in nil })
        XCTAssertFalse(reloaded.includeTimeContext)
        XCTAssertEqual(reloaded.maxOutputTokens, 16384)

        // TurnContext suppresses time reminder when nil
        let q = ChatMessage(role: .user, content: "现在是架空历第 5 年")
        let noRem = TurnContext.question(q, opening: nil, reminder: nil)
        XCTAssertEqual(noRem.content, "现在是架空历第 5 年")

        // Branch deletion & pruning
        let shared = FileAttachment(name: "shared.png", size: 10, isImage: true, localFileName: "shared.png")
        let orphan = FileAttachment(name: "orphan.png", size: 10, isImage: true, localFileName: "orphan.png")
        let u1 = ChatMessage(role: .user, content: "q1", files: [shared])
        let a1 = ChatMessage(parentId: u1.id, role: .assistant, content: "ans1")
        let a2 = ChatMessage(parentId: u1.id, role: .assistant, content: "ans2")
        let u2 = ChatMessage(parentId: a2.id, role: .user, content: "follow", files: [shared, orphan])
        let a2b = ChatMessage(parentId: u2.id, role: .assistant, content: "follow-ans")
        let a3 = ChatMessage(parentId: u1.id, role: .assistant, content: "ans3")
        let now = Date()
        var session = ChatSession(
            rootMessageId: u1.id,
            messages: [u1, a1, a2, u2, a2b, a3],
            compactions: [
                CompactionSpan(
                    id: UUID(), startMessageId: u1.id, endMessageId: a1.id,
                    title: "keep", summary: "s", keywords: nil, editedByUser: nil, disabled: nil,
                    source: .manual, coveredRounds: 1, originalTokensEstimate: 100, summaryTokensEstimate: 20,
                    model: nil, createdAt: now, updatedAt: now
                ),
                CompactionSpan(
                    id: UUID(), startMessageId: u2.id, endMessageId: a2b.id,
                    title: "drop", summary: "s", keywords: nil, editedByUser: nil, disabled: nil,
                    source: .manual, coveredRounds: 1, originalTokensEstimate: 100, summaryTokensEstimate: 20,
                    model: nil, createdAt: now, updatedAt: now
                ),
            ]
        )

        var deleted = session
        let deletedOrphans = deleted.deleteBranch(targetMessageId: a2.id)
        XCTAssertEqual(deleted.messages.map(\.id), [u1.id, a1.id, a3.id])
        XCTAssertEqual(deleted.messages.first(where: { $0.id == u1.id })?.selectedChildId, a1.id)
        XCTAssertEqual(deleted.compactions?.count, 1)
        XCTAssertEqual(deletedOrphans, ["orphan.png"])

        let prunedOrphans = session.pruneOtherBranches(keeping: a3.id)
        XCTAssertEqual(session.messages.map(\.id), [u1.id, a3.id])
        XCTAssertNil(session.compactions)
        XCTAssertEqual(prunedOrphans, ["orphan.png"])

        // Compaction prompt includes explicit target length budget
        let target = CompactionTarget(
            rounds: [(question: u1, reply: a1)],
            startMessageId: u1.id,
            endMessageId: a1.id,
            startRoundNumber: 1,
            endRoundNumber: 1,
            scene: .creative,
            title: "段1",
            originalTokensEstimate: 500,
            previousSummaries: []
        )
        let prompt = ContextCompaction.formatTranscriptForCompaction(target)
        XCTAssertTrue(prompt.contains("篇幅控制"))
    }

    /// 验证消息自由裁剪复制工具的 UTF-16 代理对边界安全截取、字数统计与段落有序合并逻辑。
    func testMessageTextSelectionHelperCropAndParagraphJoin() {
        let sample = "你好😀世界"
        XCTAssertEqual(MessageTextSelectionHelper.extractRange(source: sample, start: 0, end: 2), "你好")
        XCTAssertEqual(MessageTextSelectionHelper.extractRange(source: sample, start: 2, end: 0), "你好")
        XCTAssertEqual(MessageTextSelectionHelper.extractRange(source: sample, start: 2, end: 2), "")
        XCTAssertEqual(MessageTextSelectionHelper.extractRange(source: sample, start: -5, end: 99), sample)
        XCTAssertEqual(MessageTextSelectionHelper.extractRange(source: sample, location: 2, length: 1), "😀")
        XCTAssertEqual(MessageTextSelectionHelper.extractRange(source: sample, start: 3, end: (sample as NSString).length), "😀世界")
        XCTAssertEqual(MessageTextSelectionHelper.characterCount(sample), 5)

        let multiPara = "第一段\r\n含续行\r\n\r\n第二段\n   \n第三段"
        let blocks = MessageTextSelectionHelper.splitSelectableBlocks(multiPara)
        XCTAssertEqual(blocks.items, ["第一段\n含续行", "第二段", "第三段"])
        XCTAssertEqual(blocks.separator, "\n\n")
        XCTAssertEqual(
            MessageTextSelectionHelper.joinSelectedBlocks(blocks, selectedIndices: [2, 0, -1, 99]),
            "第一段\n含续行\n\n第三段"
        )

        let lineBlocks = MessageTextSelectionHelper.splitSelectableBlocks("条目一\n条目二\n条目三")
        XCTAssertEqual(lineBlocks.items, ["条目一", "条目二", "条目三"])
        XCTAssertEqual(lineBlocks.separator, "\n")
        XCTAssertEqual(
            MessageTextSelectionHelper.joinSelectedBlocks(lineBlocks, selectedIndices: [2, 1]),
            "条目二\n条目三"
        )
    }

    /// 验证纯中文无 BOM UTF-16LE（含“一” U+4E00 低字节 0x00）、奇尾 UTF-16 BOM、偶发 NUL UTF-8 上传归一化、二进制魔数拦截与 400 单文件拒收不污染端点能力缓存。
    func testPlainTextUploadNormalizationAndUnsupportedFileErrorIsolation() {
        let novel = String(repeating: "第一章 月球上的花，风吹过荒芜的静海。\n", count: 20)
        let utf16LE = novel.data(using: .utf16LittleEndian)!
        XCTAssertEqual(AIClient.decodeInlineText(utf16LE), novel)

        let normalized = AttachmentStore.normalizePlainTextBytesForUpload(utf16LE, fileName: "novel.txt", mimeType: "text/plain")
        XCTAssertEqual(normalized.flatMap { String(data: $0, encoding: .utf8) }, novel)

        var oddBom = Data([0xFF, 0xFE])
        oddBom.append("第二章 归途\n".data(using: .utf16LittleEndian)!)
        oddBom.append(0x20)
        let oddNormalized = AttachmentStore.normalizePlainTextBytesForUpload(oddBom, fileName: "odd.txt", mimeType: "text/plain")
        XCTAssertEqual(oddNormalized.flatMap { String(data: $0, encoding: .utf8) }, "第二章 归途\n")

        let asciiWithNul = (String(repeating: "hello world nuwa log line\n", count: 6) + "\0tail").data(using: .utf8)!
        let asciiNormalized = AttachmentStore.normalizePlainTextBytesForUpload(asciiWithNul, fileName: "app.log", mimeType: "text/plain")
        XCTAssertEqual(
            asciiNormalized.flatMap { String(data: $0, encoding: .utf8) },
            String(repeating: "hello world nuwa log line\n", count: 6) + "tail"
        )

        let fakeZip = Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00])
        XCTAssertNil(AIClient.decodeInlineText(fakeZip))
        XCTAssertNil(AttachmentStore.normalizePlainTextBytesForUpload(fakeZip, fileName: "fake.txt", mimeType: "text/plain"))
        XCTAssertNil(AttachmentStore.normalizePlainTextBytesForUpload(utf16LE, fileName: "doc.pdf", mimeType: "application/pdf"))

        let unsupportedErr = AIClientError.httpError(400, "Unsupported file format. (unsupported_file_type)")
        XCTAssertTrue(AIClient.isUnsupportedFileTypeError(unsupportedErr))
        XCTAssertFalse(AIClient.isOpenAIFilesEndpointUnsupportedError(unsupportedErr))

        let endpointErr = AIClientError.httpError(404, "Not Found")
        XCTAssertFalse(AIClient.isUnsupportedFileTypeError(endpointErr))
        XCTAssertTrue(AIClient.isOpenAIFilesEndpointUnsupportedError(endpointErr))
    }

    /// 验证 RankAI 标题生成路由优先使用 MiniCPM-V-4.7-35B-A3B 并支持未开通 404 回退主模型，而非 RankAI 渠道保持当前模型。
    func testRankAITitleModelRoutingAndUnavailableFallback() {
        let rankAi = ChatTitleGenerator.resolveModels(
            useAccount: false,
            apiProtocol: .openai,
            baseUrl: SettingsStore.rankAIBaseUrl,
            activeModel: SettingsStore.rankAIModel
        )
        XCTAssertEqual(rankAi.primary, "MiniCPM-V-4.7-35B-A3B")
        XCTAssertEqual(rankAi.fallback, "deepseek-v4.1-flash")

        let byok = ChatTitleGenerator.resolveModels(
            useAccount: false,
            apiProtocol: .openai,
            baseUrl: "https://api.openai.com/v1",
            activeModel: "gpt-4o-mini"
        )
        XCTAssertEqual(byok.primary, "gpt-4o-mini")
        XCTAssertNil(byok.fallback)

        let deepSeek = ChatTitleGenerator.resolveModels(
            useAccount: true,
            apiProtocol: .anthropic,
            baseUrl: "https://api.deepseek.com",
            activeModel: "deepseek-flash"
        )
        XCTAssertEqual(deepSeek.primary, "deepseek-flash")
        XCTAssertNil(deepSeek.fallback)

        XCTAssertTrue(ChatTitleGenerator.isModelUnavailableError(
            AIClientError.httpError(404, "The model is not included in an active package.")
        ))
        XCTAssertTrue(ChatTitleGenerator.isModelUnavailableError(
            AIClientError.httpError(400, "model_not_available")
        ))
        XCTAssertFalse(ChatTitleGenerator.isModelUnavailableError(
            AIClientError.httpError(401, "Unauthorized")
        ))
    }
}
