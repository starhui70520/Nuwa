//
//  ArchiveInteroperabilityTests.swift
//  NuwaTests
//
//  模块职责：验证 Android、HarmonyOS、iOS 与 Web 四端导出的完整备份 ZIP 归档在 iOS 导入器上的跨平台互操作性。
//  调用链与依赖：ArchiveInteroperabilityTests -> Fixtures/<platform>-full.zip ->
//              DeepSeekZipImporter.prepareArchive -> ArchiveImportStaging -> AIClient.contextRounds。
//  核心约束：
//  1. 四端归档解码后必须一致还原 8 条消息、1 段上下文压缩区间（毫秒级时间戳一致）及文档/图片双附件；
//  2. 导入的跨端备份绝不能自动激活 `autoCompact == true`，也不得残留外部 `serverId` / `serverIdScope`；
//  3. 标记了 `excludeFromMemory == true` 的文档不得进入 `AIClient.contextRounds` 上下文轮次，且落盘字节 SHA-256 严格一致。
//

import CryptoKit
import Foundation
import XCTest
@testable import Nuwa

/// 四端（Android / HarmonyOS / iOS / Web）完整备份归档跨平台互操作性测试套件。
/// 四个合成备份夹具分别由对应平台导出器生成；各用例使用独立临时目录发布附件，避免污染宿主附件库。
final class ArchiveInteroperabilityTests: XCTestCase {
    /// 验证 Android 端导出的完整备份归档可无损解析并还原附件与压缩元数据。
    func testAndroidFullBackup() throws { try verify("android-full") }
    /// 验证 HarmonyOS 端导出的完整备份归档可无损解析并还原附件与压缩元数据。
    func testHarmonyFullBackup() throws { try verify("harmony-full") }
    /// 验证 iOS 端导出的完整备份归档可无损解析并还原附件与压缩元数据。
    func testIOSFullBackup() throws { try verify("ios-full") }
    /// 验证 Web 端导出的完整备份归档可无损解析并还原附件与压缩元数据。
    func testWebFullBackup() throws { try verify("web-full") }

    /// 加载指定平台 ZIP 夹具，校验会话树、压缩跨度、毫秒时间戳、记忆排除过滤及落盘附件 SHA-256 摘要。
    /// - Parameter name: `Fixtures` 子目录下不带 `.zip` 后缀的归档资源名。
    private func verify(_ name: String) throws {
        let bundle = Bundle(for: ArchiveInteroperabilityTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "zip", subdirectory: "Fixtures"))
        let batch = try DeepSeekZipImporter.prepareArchive(Data(contentsOf: url))
        XCTAssertEqual(batch.records.count, 1)
        let metadata = try XCTUnwrap(batch.records.first)
        let stage = try XCTUnwrap(batch.staging).open()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chat = try stage.withPublishedImages(to: directory) { try stage.materialize(metadata) }
        guard chat.messages.count == 8 else { return XCTFail("Expected eight messages") }

        XCTAssertEqual(chat.compactions?.count, 1)
        let span = try XCTUnwrap(chat.compactions?.first)
        XCTAssertEqual(span.startMessageId, chat.messages[0].id)
        XCTAssertEqual(span.endMessageId, chat.messages[3].id)
        XCTAssertEqual(span.archiveCreatedAtMS, 1_767_323_045_987)
        XCTAssertEqual(chat.archiveCompactionsUpdatedAtMS, 1_767_323_045_987)
        for timestamp in [chat.createdAt, chat.updatedAt, chat.messages[0].createdAt] {
            XCTAssertEqual(timestamp.timeIntervalSince1970, 1_767_323_045.987, accuracy: 0.0001)
        }
        XCTAssertNotEqual(chat.autoCompact, true)

        let files = chat.messages[0].files
        guard files.count == 2 else { return XCTFail("Expected a document and an image") }
        XCTAssertFalse(files[0].isImage)
        XCTAssertEqual(files[0].excludeFromMemory, true)
        XCTAssertTrue(files[1].isImage)
        XCTAssertTrue(files.allSatisfy { $0.serverId == nil && $0.serverIdScope == nil })
        let visible = try XCTUnwrap(AIClient.contextRounds(chat.messages).first?.question.files)
        XCTAssertEqual(visible.map(\.id), [files[1].id])

        func digest(_ file: FileAttachment) throws -> String {
            let filename = try XCTUnwrap(file.localFileName)
            let bytes = try Data(contentsOf: directory.appendingPathComponent(filename))
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        XCTAssertEqual(try digest(files[0]), "412278f6354d29a123ad5eec164bffedfceb36b06b3612d436d9277a2b114441")
        XCTAssertEqual(try digest(files[1]), "431ced6916a2a21a156e38701afe55bbd7f88969fbbfc56d7fe099d47f265460")
    }
}
