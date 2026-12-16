import Foundation
import XCTest
@testable import Nuwa

final class ClientIntegrityTests: XCTestCase {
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

    func testCloudBackupRequiresConfiguredIdentifierSignedInAccountAndOpenContainer() {
        let folder = URL(fileURLWithPath: "container")
        XCTAssertNil(CloudBackupPolicy.resolve(nil, signedIn: true) { _ in XCTFail("Unexpected resolution"); return folder })
        XCTAssertNil(CloudBackupPolicy.resolve("$(UNCONFIGURED)", signedIn: true) { _ in folder })
        XCTAssertNil(CloudBackupPolicy.resolve("iCloud.example.test", signedIn: false) { _ in folder })
        XCTAssertNil(CloudBackupPolicy.resolve("iCloud.example.test", signedIn: true) { _ in nil })
        XCTAssertEqual(CloudBackupPolicy.resolve("iCloud.example.test", signedIn: true) { _ in folder }, folder)
    }
}
