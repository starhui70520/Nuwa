//
//  DirectorIntegrityTests.swift
//  NuwaTests
//
//  模块职责：验证群像导演编排（Director）子系统的 `<call_character>` 调用上限与引号语法解析、输出前渐进式参数降级恢复状态机、
//           历史不支持图片剔除与当前过期附件有界重刷、搜索来源与引用穿透汇总，以及子角色对话历史可见分支隔离。
//  调用链与依赖：DirectorIntegrityTests -> CharacterCreationService.completedDirectorPlan / DirectorAttempt /
//              DirectorContext / DirectorEvidence / AIClient.StreamParams。
//  核心约束：
//  1. 单轮导演计划最多允许 4 次 `<call_character>`（兼容双引号、单引号与中文直角引号），第 5 次调用或未闭合残缺标签必须抛错而非静默截断；
//  2. 参数与配额降级（关闭思考、切换搜索模式、文件块嵌套/内联回退、图片数量裁剪、32K 超长输入裁剪）仅在首个正文增量输出前允许重试，输出一旦开始即禁止重试；
//  3. 遇到不支持的图片仅允许忽略历史轮图片，当前轮图片不支持则必须停止；过期附件刷新最多执行一轮；
//  4. 子角色记忆对话上下文仅提取同一会话、当前可见分支上状态为 `.done` 的已完成调用记录。
//

import XCTest
@testable import Nuwa

/// 导演编排标签解析、输出前错误自愈状态机、证据聚合与子角色分支历史隔离测试套件。
final class DirectorIntegrityTests: XCTestCase {
    /// 构造默认开启思考、DeepSeek 工具搜索、标题生成与最多 6 图配额的导演请求基准参数。
    private var request: AIClient.StreamParams {
        AIClient.StreamParams(
            history: [], compactions: nil, question: ChatMessage(role: .user, content: "draft"), prefixReply: nil,
            useAccount: false, apiProtocol: .openai, baseUrl: "https://director.test.invalid", secret: UUID().uuidString,
            model: "reasoning", customSystemPrompt: "director", thinkingEnabled: true,
            searchEnabled: true, wantsTitle: true, latestReminder: nil, omitExtendedFor1M: false,
            rejectedFileIds: [], imageCap: 6, openAISearchMode: .deepseekTools, openAIIncludeThinking: true
        )
    }

    /// 验证 4 个以内带引号/直角引号的角色名调用可精确解析并保留前导旁白，而出现第 5 个调用或未闭合 `<call_character` 残片时立即抛错。
    func testFourCallsPreserveQuotedNamesAndFifthDoesNotSilentlyDisappear() throws {
        let four = #"""
        Intro
        <call_character name="O'Connor"><prompt>one</prompt></call_character>
        <call_character name='R "Ace" M'><prompt>two</prompt></call_character>
        <call_character name=「三」><prompt>three</prompt></call_character>
        <call_character name="four"><prompt>four</prompt></call_character>
        """#
        let plan = try CharacterCreationService.completedDirectorPlan(four)
        XCTAssertEqual(plan.calls.map(\.characterName), ["O'Connor", "R \"Ace\" M", "三", "four"])
        XCTAssertEqual(plan.preText, "Intro")
        let fifth = #"<call_character name="extra">text</call_character>"#
        XCTAssertThrowsError(try CharacterCreationService.completedDirectorPlan(four + fifth))
        XCTAssertThrowsError(try CharacterCreationService.completedDirectorPlan(four + "<call_character"))
    }

    /// 验证导演请求在产生正文输出前可依次针对思考参数、搜索参数、文件块格式、图片超限及 32K 输入超长执行有界降级重试，综合阶段切换至非思考模型且继承降级后的图片上限，而正文一旦开始输出即拒绝恢复重试。
    func testRecoverableInputsChangeBeforeOutputOnlyAndSynthesisUsesTheSelectedNonThinkingModel() throws {
        let files = (0..<4).map { FileAttachment(name: "history-\($0).png", size: 8, isImage: true) }
        var original = request
        original.history = [
            ChatMessage(role: .user, content: "history", files: files),
            ChatMessage(role: .assistant, content: "reply")
        ]
        var attempt = DirectorAttempt(original)
        XCTAssertTrue(attempt.request.requiresStudioFinish)
        XCTAssertEqual(attempt.recover(.openAIThinkingParamRejected(message: "")), .retry)
        XCTAssertFalse(attempt.request.openAIIncludeThinking)
        XCTAssertEqual(attempt.recover(.openAISearchParamRejected(message: "")), .retry)
        XCTAssertEqual(attempt.request.openAISearchMode, .openaiWebSearchOptions)
        XCTAssertEqual(attempt.recover(.openAIFileBlockRejected(message: "")), .retry)
        XCTAssertEqual(attempt.request.openAIFileBlockStyle, .openaiNested)
        XCTAssertEqual(attempt.recover(.openAIFileBlockRejected(message: "")), .retry)
        XCTAssertTrue(attempt.request.openAIForceInlineFallback)
        let scope = try XCTUnwrap(attempt.request.requestScope)
        let images = scope.beginImages()
        for (index, file) in files.enumerated() { images.turn(0).included(file, at: index) }
        _ = try scope.encode(["web_search_options": [String: String]()], images: images, canDropExtendedFields: true)
        XCTAssertEqual(attempt.recover(.tooManyImages(maxImages: 3, message: "")), .retry)
        let limit = AIClientError.httpError(400, "user input too long, exceeds max 32768 tokens")
        XCTAssertEqual(attempt.recover(limit), .retry)
        XCTAssertTrue(attempt.request.omitExtendedFor1M)
        XCTAssertFalse(attempt.request.searchEnabled)
        XCTAssertEqual(attempt.recover(limit), .stop)
        let final = DirectorContext.synthesis(from: attempt.request, prompt: "answer", model: "nonreasoning")
        XCTAssertEqual(final.model, "nonreasoning")
        XCTAssertNil(final.requestScope)
        XCTAssertFalse(final.thinkingEnabled)
        XCTAssertEqual(final.openAISearchMode, .none)
        XCTAssertTrue(final.omitExtendedFor1M)
        XCTAssertEqual(final.imageCap, 3)
        XCTAssertEqual(final.question.id, attempt.request.question.id)
        attempt.observe(.textDelta(index: 0, text: "started"))
        XCTAssertEqual(attempt.recover(.tooManyImages(maxImages: 1, message: "")), .stop)
    }

    /// 验证图片格式不支持时仅剔除历史图片而保护当前轮图片不丢失，且当前轮过期 `file_id` 刷新替换后若再次失效即刻终止以防死循环。
    func testRefreshIsBoundedAndOnlyHistoricalImagesCanBeOmitted() {
        var params = request
        let old = FileAttachment(serverId: "previous", name: "a.png", size: 32, isImage: true)
        let current = FileAttachment(serverId: "current", name: "b.png", size: 32, isImage: true)
        params.history = [ChatMessage(role: .user, content: "previous", files: [old])]
        params.question.files = [current]
        var attempt = DirectorAttempt(params)
        XCTAssertEqual(attempt.recover(.unsupportedImage(historyFileIds: ["previous", "current"], message: "")), .retry)
        XCTAssertEqual(attempt.request.rejectedFileIds, ["previous"])
        XCTAssertEqual(attempt.recover(.unsupportedImage(historyFileIds: ["current"], message: "")), .stop)
        let expired = AIClientError.invalidatedFiles(["current"], message: "")
        XCTAssertEqual(attempt.recover(expired), .refresh(["current"]))
        var fresh = params.question
        fresh.files[0].serverId = "replacement"
        attempt.replaceAttachments((params.history, fresh))
        XCTAssertEqual(attempt.request.question.files.first?.serverId, "replacement")
        XCTAssertEqual(attempt.recover(expired), .stop)
    }

    /// 验证流中观察到的网页搜索工具结果块与行内文本引用均被 `DirectorEvidence` 完整收集并注入最终综合上下文。
    func testSourcesAndCitationsReachTheFinalResponseAndSynthesisContext() {
        let source = TextCitation(url: "https://example.org/s", title: "A", citedText: "excerpt")
        let item = WebSearchResultItem(url: "https://example.org/result", title: "B", snippet: "read", siteName: nil, siteIcon: nil, pageAge: nil)
        let block = ReplyBlock.webSearchResult(id: UUID(), toolUseId: "one", kind: "search", items: [item], errorCode: nil)
        var evidence = DirectorEvidence()
        evidence.observe(.blockStart(index: 0, block: block))
        evidence.observe(.citationDelta(index: 1, citation: source))
        evidence.observe(.blockStart(index: 1, block: .text(id: UUID(), text: "answer", citations: [source], isTemplate: false)))
        XCTAssertEqual(evidence.tools, [block])
        XCTAssertEqual(evidence.citations, [source])
        XCTAssertTrue(evidence.synthesisSources.contains("excerpt"))
        XCTAssertTrue(evidence.synthesisSources.contains("read"))
    }

    /// 验证构建子角色历史对话记录时严格过滤掉其他角色、其他会话、失败状态以及非当前可见分支上的调用记录。
    func testActorDialogueHistoryOnlyUsesCompletedRecordsOnSameVisibleBranch() {
        let session = UUID()
        let a = ChatMessage(role: .assistant, content: "visible")
        let b = ChatMessage(role: .assistant, content: "hidden")
        func record(_ message: ChatMessage, session: UUID, character: String, status: CharacterCallStatus) -> CharacterInvocationRecord {
            CharacterInvocationRecord(
                sessionId: session.uuidString, assistantMessageId: message.id.uuidString,
                characterId: character, characterName: character, injectedKnowledge: "private",
                promptToCharacter: "prompt", characterReply: message.content, status: status, seqOrder: 0
            )
        }
        let records = [
            a.id.uuidString: [
                record(a, session: session, character: "A", status: .done),
                record(a, session: session, character: "B", status: .done),
                record(a, session: UUID(), character: "A", status: .done),
                record(a, session: session, character: "A", status: .error)
            ],
            b.id.uuidString: [record(b, session: session, character: "A", status: .done)]
        ]
        let history = DirectorContext.dialogue(session: session, character: "A", visible: [a], calls: records)
        XCTAssertEqual(history.map(\.content), ["prompt", "visible"])
    }

    /// 验证导入或历史存量小写 UUID 的 `sessionId` 与 `assistantMessageId` 在 `DirectorContext.dialogue` 中均可正确规范化命中。
    func testActorDialogueHistoryMatchesLowercaseUUIDKeys() {
        let session = UUID()
        let assistant = ChatMessage(role: .assistant, content: "scene reply")
        let lowerCall = CharacterInvocationRecord(
            sessionId: session.uuidString.lowercased(),
            assistantMessageId: assistant.id.uuidString.lowercased(),
            characterId: "A",
            characterName: "A",
            injectedKnowledge: "private",
            promptToCharacter: "lower prompt",
            characterReply: "scene reply",
            status: .done,
            seqOrder: 0
        )
        let fromUpperKey = DirectorContext.dialogue(
            session: session,
            character: "A",
            visible: [assistant],
            calls: [assistant.id.uuidString: [lowerCall]]
        )
        XCTAssertEqual(fromUpperKey.map(\.content), ["lower prompt", "scene reply"])

        let fromLowerKey = DirectorContext.dialogue(
            session: session,
            character: "A",
            visible: [assistant],
            calls: [assistant.id.uuidString.lowercased(): [lowerCall]]
        )
        XCTAssertEqual(fromLowerKey.map(\.content), ["lower prompt", "scene reply"])
    }
}
