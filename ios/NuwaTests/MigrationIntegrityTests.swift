//
//  MigrationIntegrityTests.swift
//  NuwaTests
//
//  模块职责：验证网页端数据迁移桥接安全策略（`MigrationPolicy` / `WebLinkPolicy`）、App Group 分享扩展交接清单校验与符号链接防护（`NuwaShareGroup`）、
//           分块确认流控状态机（`MigrationTransfer`）及流式归档落盘器（`MigrationBlobStreamWriter`）的完整性保护。
//  调用链与依赖：MigrationIntegrityTests -> MigrationPolicy / WebLinkPolicy / NuwaShareGroup /
//              MigrationTransfer / MigrationBlobStreamWriter / DeepSeekZipExporter。
//  核心约束：
//  1. 迁移 JS 桥仅允许主框架（`mainFrame == true`）、HTTPS 默认端口的受信任 DeepSeek 官方源通信；聊天内跳链接禁止打开 `file://` 与内部应用深链；
//  2. Share Extension 交接目录必须包含 token 匹配的完整清单且声明的所有文件全部就位，严禁跟随或删除符号链接伪造的 token 目录；
//  3. 迁移分块传输严格限制最大总字节数、要求前序分块先确认（Ack）再预留下一连续偏移分块，未完成或已取消的流绝不能覆盖先前已成功的归档。
//

import Foundation
import XCTest
@testable import Nuwa

/// 网页迁移源安全隔离、分享扩展交接防符号链接穿越与分块归档流原子落盘测试套件。
final class MigrationIntegrityTests: XCTestCase {
    /// 验证迁移 WebView 导航、JS 桥接（限定主 Frame 与标准 HTTPS 端口）、Blob URL 同源校验及普通网页外链白名单策略。
    func testBrowserAndChatLinkPoliciesRequireTheAppropriateOrigin() throws {
        let page = try XCTUnwrap(URL(string: "https://chat.deepseek.com/"))
        XCTAssertTrue(MigrationPolicy.permitsNavigation(page))
        XCTAssertTrue(MigrationPolicy.permitsNavigation(URL(string: "https://platform.deepseek.com/")))
        XCTAssertFalse(MigrationPolicy.permitsNavigation(URL(string: "https://other.test.invalid/")))
        XCTAssertFalse(MigrationPolicy.permitsNavigation(URL(string: "http://chat.deepseek.com/")))
        XCTAssertFalse(MigrationPolicy.permitsNavigation(URL(string: "https://deepseek-user-export.obs.cn-north-4.myhuaweicloud.com/deepseek_data.zip")))
        let obs = URL(string: "https://deepseek-user-export.obs.cn-north-4.myhuaweicloud.com/deepseek_data.zip")
        XCTAssertTrue(MigrationPolicy.permitsExportLanding(obs))
        XCTAssertFalse(MigrationPolicy.permitsExportLanding(URL(string: "https://myhuaweicloud.com/deepseek_data.zip")))
        XCTAssertFalse(MigrationPolicy.permitsExportLanding(URL(string: "https://evilmyhuaweicloud.com/deepseek_data.zip")))
        XCTAssertFalse(MigrationPolicy.permitsExportLanding(URL(string: "https://user:pass@bucket.myhuaweicloud.com/a.zip")))
        XCTAssertFalse(MigrationPolicy.permitsExportLanding(URL(string: "https://bucket.myhuaweicloud.com:8443/a.zip")))
        XCTAssertTrue(MigrationPolicy.permitsBridge(page: page, mainFrame: true, scheme: "https", host: "chat.deepseek.com", port: 0))
        XCTAssertFalse(MigrationPolicy.permitsBridge(page: page, mainFrame: false, scheme: "https", host: "chat.deepseek.com", port: 0))
        XCTAssertFalse(MigrationPolicy.permitsBridge(page: page, mainFrame: true, scheme: "https", host: "other.test.invalid", port: 443))
        XCTAssertFalse(MigrationPolicy.permitsBridge(page: page, mainFrame: true, scheme: "https", host: "chat.deepseek.com", port: 8443))
        XCTAssertTrue(MigrationPolicy.permitsBlob(try XCTUnwrap(URL(string: "blob:https://chat.deepseek.com/fixture")), page: page))
        XCTAssertTrue(WebLinkPolicy.allows(page))
        XCTAssertFalse(WebLinkPolicy.allows(URL(fileURLWithPath: "fixture")))
        let app = try XCTUnwrap(NuwaShareGroup.deepLinkURL(token: UUID().uuidString, mode: .chat))
        XCTAssertFalse(WebLinkPolicy.allows(app))
    }

    /// 验证分享交接包要求合法 UUID 令牌、清单内嵌令牌一致且附件实体齐全，并拒绝解析或误删通过符号链接伪造的交接目录。
    func testShareMustOwnACompleteMatchingManifestAndOnlyKnownTokensCanBeRemoved() throws {
        let fm = FileManager.default
        let inbox = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: inbox) }
        let value = UUID().uuidString
        let url = try XCTUnwrap(NuwaShareGroup.deepLinkURL(token: value, mode: .import))
        XCTAssertEqual(NuwaShareGroup.token(from: url), value)
        XCTAssertNil(NuwaShareGroup.deepLinkURL(token: "unregistered", mode: .chat))
        XCTAssertNil(NuwaShareGroup.folderURL(forToken: "not-a-uuid", in: inbox))
        let folder = try XCTUnwrap(NuwaShareGroup.folderURL(forToken: value, in: inbox))
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        func write(_ token: String) throws {
            let manifest = NuwaShareGroup.HandoffManifest(token: token, mode: .import, fileNames: ["file.txt"],
                                                         text: nil, createdAt: Date().timeIntervalSince1970)
            try JSONEncoder().encode(manifest).write(to: NuwaShareGroup.manifestURL(in: folder))
        }
        try write(value)
        XCTAssertNil(NuwaShareGroup.handoff(forToken: value, in: inbox))
        try Data([1]).write(to: folder.appendingPathComponent("file.txt"))
        XCTAssertEqual(NuwaShareGroup.handoff(forToken: value, in: inbox)?.files.count, 1)
        try write(UUID().uuidString)
        XCTAssertNil(NuwaShareGroup.handoff(forToken: value, in: inbox))
        let link = UUID().uuidString
        try fm.createSymbolicLink(at: inbox.appendingPathComponent(link), withDestinationURL: folder)
        XCTAssertNil(NuwaShareGroup.folderURL(forToken: link, in: inbox))
        NuwaShareGroup.removeHandoff(forToken: link, in: inbox)
        XCTAssertTrue(fm.fileExists(atPath: folder.path))
        NuwaShareGroup.removeHandoff(forToken: value, in: inbox)
        XCTAssertFalse(fm.fileExists(atPath: folder.path))
    }

    /// 验证分享类型优先级对非文件网页链接优先提取 URL，且对 PNG 或超长比例截图（如 920x14400）保留无损原图源。
    func testURLAndLongImageRepresentationRemainAvailable() {
        XCTAssertTrue(NuwaShareGroup.prefersURL(hasURL: true, fileURL: false, image: false, archive: false))
        XCTAssertFalse(NuwaShareGroup.prefersURL(hasURL: true, fileURL: true, image: false, archive: false))
        XCTAssertTrue(NuwaShareGroup.preserveImageSource(isPNG: true, width: 4800, height: 3600))
        XCTAssertTrue(NuwaShareGroup.preserveImageSource(isPNG: false, width: 920, height: 14400))
        XCTAssertFalse(NuwaShareGroup.preserveImageSource(isPNG: false, width: 4032, height: 3024))
    }

    /// 验证分块迁移状态机拦截超限总大小、字节数不连续或前块未确认的并发预留，且旧会话块 ID 无法推进重置后的新传输实例。
    func testTransferRequiresAnAcknowledgedContiguousChunkAndNeverAdvancesAReplacement() throws {
        let encoded = Data(repeating: 1, count: 24).base64EncodedString()
        var transfer = MigrationTransfer()
        XCTAssertFalse(transfer.begin(total: MigrationPolicy.maxBytes + 1))
        XCTAssertTrue(transfer.begin(total: 48))
        XCTAssertNil(transfer.reserve(encoded: encoded, loaded: 25, total: 48))
        let first = try XCTUnwrap(transfer.reserve(encoded: encoded, loaded: 24, total: 48))
        XCTAssertNil(transfer.reserve(encoded: encoded, loaded: 48, total: 48))
        XCTAssertNil(transfer.finish(total: 48))
        XCTAssertTrue(transfer.acknowledge(first.id))
        XCTAssertFalse(transfer.acknowledge(first.id))
        let second = try XCTUnwrap(transfer.reserve(encoded: encoded, loaded: 48, total: 48))
        XCTAssertTrue(transfer.acknowledge(second.id))
        XCTAssertEqual(transfer.finish(total: 48), first.id)
        XCTAssertNil(transfer.finish(total: 48))
        transfer = MigrationTransfer()
        XCTAssertTrue(transfer.begin(total: 24))
        let new = try XCTUnwrap(transfer.reserve(encoded: encoded, loaded: 24, total: 24))
        XCTAssertFalse(transfer.acknowledge(first.id))
        XCTAssertTrue(transfer.acknowledge(new.id))
    }

    /// 验证 `MigrationBlobStreamWriter` 完整写入合法归档后，后续半截流结束或中途取消的流均返回失败且绝不污染先前已发布的归档文件。
    func testIncompleteMigrationCannotOverwriteAnotherCompletedArchive() async throws {
        let data = try DeepSeekZipExporter.exportSessionsToZip([ChatSession(title: "fixture")])
        let writer = MigrationBlobStreamWriter()
        func append(_ bytes: Data) async -> Bool {
            await withCheckedContinuation { continuation in
                writer.appendBase64Chunk(bytes.base64EncodedString(), size: bytes.count) { continuation.resume(returning: $0) }
            }
        }
        func finish() async -> MigrationBlobStreamWriter.EndOutcome {
            await withCheckedContinuation { continuation in
                writer.finishStream { continuation.resume(returning: $0) }
            }
        }
        writer.startStream(fileName: "one.zip", total: data.count)
        let first = await append(data.prefix(24))
        let second = await append(data.dropFirst(24))
        XCTAssertTrue(first && second)
        guard case .success(let file, _) = await finish() else { return XCTFail("Expected a valid archive") }
        defer { try? FileManager.default.removeItem(at: file) }
        writer.startStream(fileName: "two.zip", total: data.count)
        _ = await append(data.prefix(24))
        guard case .failed = await finish() else { return XCTFail("Incomplete archive was published") }
        writer.startStream(fileName: "three.zip", total: data.count)
        writer.cancel()
        let cancelled = await append(data)
        XCTAssertFalse(cancelled)
        XCTAssertEqual(try Data(contentsOf: file), data)
    }
}
