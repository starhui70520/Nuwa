import XCTest
@testable import Nuwa

final class DirectorIntegrityTests: XCTestCase {
    private var request: AIClient.StreamParams {
        AIClient.StreamParams(
            history: [], compactions: nil, question: ChatMessage(role: .user, content: "draft"), prefixReply: nil,
            useAccount: false, apiProtocol: .openai, baseUrl: "https://director.test.invalid", secret: UUID().uuidString,
            model: "reasoning", customSystemPrompt: "director", thinkingEnabled: true,
            searchEnabled: true, wantsTitle: true, latestReminder: nil, omitExtendedFor1M: false,
            rejectedFileIds: [], imageCap: 6, openAISearchMode: .deepseekTools, openAIIncludeThinking: true
        )
    }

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
}
