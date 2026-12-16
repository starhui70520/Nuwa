import UIKit
import XCTest
@testable import Nuwa

final class CharacterCardConsentTests: XCTestCase {
    @MainActor
    private final class Editor {
        var id = UUID()
        var fields = ["unchanged"]
        var applied = [String]()
        var rejected = 0
        var attempts = 0
        var staged: URL?

        var destination: CharacterCardImporter.Editor {
            .init(state: { .init(id: self.id, fields: self.fields) }, apply: { outcome in
                switch outcome {
                case .success(let value, _, _): self.applied.append(value.name)
                case .failure: self.rejected += 1
                }
            }, discard: { _ in })
        }
    }

    @MainActor
    private func settings(_ api: ApiProtocol? = .openai) throws -> SettingsStore {
        let name = "nuwa-card-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsStore(
            defaults: defaults, vault: CredentialVault(load: { _ in nil }, save: { _, _ in true }),
            clearBrowserSession: {}, balanceLoader: { _, _, _, _ in nil }
        )
        if let api {
            try settings.installAPIKey(
                UUID().uuidString, api: api, baseURL: "https://vision.test.invalid:8443/route", model: "image-1"
            )
        }
        return settings
    }

    @MainActor
    private func picture() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("personal-name.png")
        let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 18)).pngData { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 24, height: 18))
        }
        // Extra bytes from the original container are not part of the visible first frame.
        try (image + Data("fixture-extra".utf8)).write(to: file)
        return file
    }

    @MainActor
    private func localOnly() -> CharacterCardImporter {
        CharacterCardImporter(recognize: { _, _, _ in
            XCTFail("Unexpected image request")
            return nil
        }, stage: { _ in nil })
    }

    @MainActor
    func testOfflineJSONAndNonImagesNeverAskToSend() async throws {
        let settings = try settings(nil)
        let editor = Editor()
        let importer = localOnly()
        let file = try picture()
        try Data(#"{"name":"Local","description":"short description"}"#.utf8).write(to: file)
        await importer.select(file, settings: settings, editor: editor.destination).value
        XCTAssertEqual(editor.applied, ["Local"])
        XCTAssertNil(importer.confirmation)
        try Data("ordinary text".utf8).write(to: file)
        await importer.select(file, settings: settings, editor: editor.destination).value
        XCTAssertEqual(editor.rejected, 1)
        XCTAssertNil(importer.confirmation)
        await importer.select(try picture(), settings: settings, editor: editor.destination).value
        XCTAssertEqual(editor.rejected, 2)
        XCTAssertFalse(importer.isBusy)
    }

    @MainActor
    func testCancelAndNewSelectionInvalidateThePreviousConfirmation() async throws {
        let settings = try settings()
        let editor = Editor()
        let importer = localOnly()
        let file = try picture()
        await importer.select(file, settings: settings, editor: editor.destination).value
        let first = try XCTUnwrap(importer.confirmation)
        XCTAssertEqual(first.origin, "https://vision.test.invalid:8443")
        XCTAssertEqual(first.model, "image-1")
        for field in [first.channel, first.model, first.origin, "完整画面", "费用"] {
            XCTAssertTrue(first.disclosure.contains(field))
        }
        XCTAssertFalse(first.disclosure.contains("personal-name"))
        XCTAssertFalse(first.disclosure.contains("/route"))
        await importer.select(file, settings: settings, editor: editor.destination).value
        let second = try XCTUnwrap(importer.confirmation)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertNil(importer.approve(first.id, settings: settings, editor: editor.destination))
        XCTAssertEqual(importer.confirmation?.id, second.id)
        importer.cancel()
        XCTAssertNil(importer.approve(second.id, settings: settings, editor: editor.destination))
        XCTAssertFalse(importer.isBusy)
        XCTAssertTrue(editor.applied.isEmpty)
    }

    @MainActor
    func testApprovalBindsProviderEvenIfEndpointAndModelStayTheSame() async throws {
        let settings = try settings()
        let editor = Editor()
        let importer = localOnly()
        let file = try picture()
        await importer.select(file, settings: settings, editor: editor.destination).value
        let first = try XCTUnwrap(importer.confirmation)
        try settings.installAPIKey(
            UUID().uuidString, api: .openai, baseURL: "https://vision.test.invalid:8443/route", model: "image-1"
        )
        XCTAssertNil(importer.approve(first.id, settings: settings, editor: editor.destination))
        await importer.select(file, settings: settings, editor: editor.destination).value
        let second = try XCTUnwrap(importer.confirmation)
        editor.fields.append("edited")
        XCTAssertNil(importer.approve(second.id, settings: settings, editor: editor.destination))
        XCTAssertFalse(importer.isBusy)
    }

    @MainActor
    func testOneApprovalSendsOneDecodedImageAndNoChatHistory() async throws {
        let settings = try settings()
        let editor = Editor()
        let importer = CharacterCardImporter(recognize: { config, image, validate in
            XCTAssertNil(image.range(of: Data("fixture-extra".utf8)))
            XCTAssertTrue(CharacterCardImageCodec.isPngBytes(image))
            return try await CharacterCreationService.extractCharacterCardFromImage(
                config: config, image: image, validate: validate,
                upload: { _, _, _ in XCTFail("Inline vision does not upload first"); return "" },
                recognize: { params in
                    XCTAssertTrue(params.history.isEmpty)
                    XCTAssertNil(params.compactions)
                    XCTAssertNil(params.latestReminder)
                    XCTAssertEqual(params.model, "image-1")
                    XCTAssertEqual(params.baseUrl, "https://vision.test.invalid:8443/route")
                    XCTAssertEqual(params.question.files.count, 1)
                    let file = try XCTUnwrap(params.question.files.first)
                    XCTAssertEqual(file.name, "character.png")
                    let url = try XCTUnwrap(AttachmentStore.localURL(for: file))
                    XCTAssertEqual(try Data(contentsOf: url), image)
                    await MainActor.run {
                        editor.attempts += 1
                        editor.staged = url
                    }
                    return #"{"name":"Image","persona":"Extracted"}"#
                }
            )
        }, stage: { _ in nil })
        let file = try picture()
        await importer.select(file, settings: settings, editor: editor.destination).value
        let id = try XCTUnwrap(importer.confirmation?.id)
        XCTAssertEqual(editor.attempts, 0)
        let task = try XCTUnwrap(importer.approve(id, settings: settings, editor: editor.destination))
        XCTAssertNil(importer.approve(id, settings: settings, editor: editor.destination))
        await task.value
        XCTAssertEqual(editor.attempts, 1)
        XCTAssertEqual(editor.applied, ["Image"])
        let url = try XCTUnwrap(editor.staged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(importer.isBusy)
    }

    @MainActor
    func testAccountInvalidatedDuringUploadStopsBeforeModelAndRemovesTemporaryFile() async throws {
        let settings = try settings(.anthropic)
        let editor = Editor()
        let importer = CharacterCardImporter(recognize: { config, image, validate in
            try await CharacterCreationService.extractCharacterCardFromImage(
                config: config, image: image, validate: validate,
                upload: { file, _, _ in
                    let url = try XCTUnwrap(AttachmentStore.localURL(for: file))
                    await MainActor.run {
                        editor.attempts += 1
                        editor.staged = url
                        settings.clearRankChordAuthLocal()
                    }
                    return "synthetic-file"
                },
                recognize: { _ in XCTFail("Account changed after upload"); return "" }
            )
        }, stage: { _ in nil })
        await importer.select(try picture(), settings: settings, editor: editor.destination).value
        let id = try XCTUnwrap(importer.confirmation?.id)
        let task = try XCTUnwrap(importer.approve(id, settings: settings, editor: editor.destination))
        await task.value
        XCTAssertEqual(editor.attempts, 1)
        XCTAssertTrue(editor.applied.isEmpty)
        let url = try XCTUnwrap(editor.staged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(importer.isBusy)
    }

    @MainActor
    func testLateModelResultCannotOverwriteAReplacedEditor() async throws {
        let settings = try settings()
        let editor = Editor()
        let importer = CharacterCardImporter(recognize: { _, _, validate in
            try await validate()
            await MainActor.run {
                editor.attempts += 1
                editor.id = UUID()
            }
            return ImportedCharacterDraft(name: "Stale", persona: "Old", sourceKind: .aiVision)
        }, stage: { _ in XCTFail("Stale image was staged"); return nil })
        await importer.select(try picture(), settings: settings, editor: editor.destination).value
        let id = try XCTUnwrap(importer.confirmation?.id)
        let task = try XCTUnwrap(importer.approve(id, settings: settings, editor: editor.destination))
        await task.value
        XCTAssertEqual(editor.attempts, 1)
        XCTAssertTrue(editor.applied.isEmpty)
        XCTAssertFalse(importer.isBusy)
    }
}
