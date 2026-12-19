//
//  CharacterCardConsentTests.swift
//  NuwaTests
//
//  模块职责：验证角色卡导入器（`CharacterCardImporter`）的本地解析优先策略、AI 视觉提取隐私知情同意（Consent）门禁、
//           Provider / 账户代际与编辑器状态强绑定、图像重编码去隐写尾数据及临时文件确定性清理。
//  调用链与依赖：CharacterCardConsentTests -> CharacterCardImporter / CharacterCreationService.extractCharacterCardFromImage /
//              CharacterCardImageCodec / SettingsStore / AttachmentStore。
//  核心约束：
//  1. 离线 JSON 与非图像文件以及未配置模型时的图像均在本地直接完成或拒绝，绝不弹出或偷偷发起外部视觉请求；
//  2. 隐私确认单披露目标渠道、模型与精确源（不含具体路径与个人文件名），一旦重选、取消、重装 API Key（哪怕同端点同模型）或编辑器发生修改，旧确认单立即失效；
//  3. 单次授权至多发送一张经本地重编码剥离容器附加字节的纯 PNG 图像，不携带任何聊天历史、压缩记忆或系统提醒，且在上传中途账户失效或编辑器替换时立即中止并清理暂存文件。
//

import UIKit
import XCTest
@testable import Nuwa

/// 角色卡图片视觉导入隐私授权绑定、单图无历史脱敏投递与在途失效清理测试套件。
final class CharacterCardConsentTests: XCTestCase {
    /// 模拟角色编辑器目标宿主的测试桩，记录当前编辑器实例 ID、字段快照、已应用的角色名与拒绝次数。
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

    /// 创建隔离的 `SettingsStore` 测试实例，按需安装指向虚拟视觉端点的指定协议 API Key。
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

    /// 在临时目录生成带个人化文件名且尾部附带非图像容器额外字节（`fixture-extra`）的合成 PNG 文件。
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

    /// 构造断言绝不触发任何远端视觉识别请求的纯本地模式 `CharacterCardImporter`。
    @MainActor
    private func localOnly() -> CharacterCardImporter {
        CharacterCardImporter(recognize: { _, _, _ in
            XCTFail("Unexpected image request")
            return nil
        }, stage: { _ in nil })
    }

    /// 验证离线 JSON 直接本地导入、普通文本与未配置凭据时的图片直接本地拒绝，全程不生成外发确认单也不发起网络请求。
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

    /// 验证确认弹窗完整披露渠道/模型/源站点与费用提示且隐藏本地隐私文件名及路由后缀，且重新选图或取消会令旧确认 ID 立即失效。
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

    /// 验证即使端点 URL 与模型名完全相同，只要重装 API Key 更新了 Provider 代际或用户在确认前编辑了表单，旧授权即刻作废。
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

    /// 验证一次有效批准仅能消费一次，发送的图像已重编码剥离尾部附加字节并重命名为 `character.png`，请求不含任何历史上下文且完成后删除暂存文件、保留用户原文件。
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

    /// 验证文件上传阶段发生账户状态变更时，在调用视觉模型前立即中止流程并删除本地暂存附件。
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

    /// 验证视觉模型返回结果前若目标编辑器已被切换到新角色实例，迟到的识别草稿不会被暂存或覆盖新编辑器。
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
