//
//  PublicationIntegrityTests.swift
//  NuwaTests
//
//  模块职责：在进程内通过检查点异常注入模拟冷启动恢复，验证归档导入暂存文件日志化发布（`withJournaledFiles`）在各事务阶段的原子性、
//           残留暂存工作区（`NuwaImport-*`）防符号链接清理以及已有同名异构文件的防覆盖保护。
//  调用链与依赖：PublicationIntegrityTests -> ArchiveImportStaging.withJournaledFiles / removeInterruptedWorkspaces ->
//              ChatHistoryPersistence.pendingCleanup / referencedLocalFiles / acknowledgeCleanup。
//  核心约束：
//  1. 无论在日志落盘后（`.recorded`）、首个文件搬移后（`.moved(1)`）还是全部搬移完成但数据库提交前（`.moved(2)`）崩溃，冷重开后会话数为 0，
//     重放 `pendingCleanup` 必须彻底回收未提交的新文件并完好保护已有共享文件（`shared.png`）；
//  2. 若在数据库已提交但确认清理前（`.committed`）中断，冷重开后新会话与新图片必须完整保留，清理日志仅移除未被引用的多余暂存文件；
//  3. 启动清理仅删除符合精确 `NuwaImport-<UUID>` 命名、不含未知杂项且不含任何符号链接的自有残留暂存目录；同名但内容不同的既有文件严禁被覆盖或列入清理表。
//

import XCTest
@testable import Nuwa

/// 归档附件日志化发布四阶段中断恢复、残留暂存目录安全清扫与同名异构文件冲突保护测试套件。
final class PublicationIntegrityTests: XCTestCase {
    /// 用于在指定发布检查点主动模拟进程中断的测试错误类型。
    private enum Interrupted: Error { case forced }
    private var root: URL!

    /// 创建每个测试用例独立的临时沙盒根目录。
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// 清理临时沙盒根目录。
    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// 在指定发布步骤抛出强制中断，随后不借助任何内存态回滚、仅从磁盘重新实例化 `ChatHistoryPersistence` 执行冷启动清理重放与状态校验。
    private func interrupt(at phase: ArchiveImportStaging.PublicationStep) throws {
        let fm = FileManager.default
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let files = directory.appendingPathComponent("files", isDirectory: true)
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("history.json")
        let keep = files.appendingPathComponent("shared.png")
        try Data([9]).write(to: keep)
        let staging = try ArchiveImportStaging(parent: directory)
        try fm.createDirectory(at: staging.images, withIntermediateDirectories: true)
        try Data([9]).write(to: staging.images.appendingPathComponent("shared.png"))
        try Data([1]).write(to: staging.images.appendingPathComponent("new.png"))
        try Data([2]).write(to: staging.images.appendingPathComponent("unused.txt"))
        let file = FileAttachment(name: "new.png", size: 1, isImage: true, localFileName: "new.png")
        let session = ChatSession(title: "incoming", messages: [ChatMessage(role: .user, content: "draft", files: [file])])
        let writer = ChatHistoryPersistence()
        _ = try writer.load(legacyURL: url)
        XCTAssertThrowsError(try staging.withJournaledFiles(
            to: files, persistence: writer, legacyURL: url, checkpoint: { step in
                if step == phase { throw Interrupted.forced }
            }, commit: {
                try writer.save([session], revisions: [:], legacyURL: url)
            }
        )) { XCTAssertTrue($0 is Interrupted) }

        // Rebuild state only from disk. There is no synchronous undo after the
        // injected interruption, just as on the next cold application launch.
        let reopened = ChatHistoryPersistence()
        let persisted = try reopened.load(legacyURL: url)
        XCTAssertEqual(persisted.count, phase == .committed ? 1 : 0)
        let pending = try reopened.pendingCleanup(legacyURL: url)
        XCTAssertEqual(pending.count, 1)
        for job in pending {
            XCTAssertFalse(job.localFileNames.contains("shared.png"))
            let keep = try reopened.referencedLocalFiles(legacyURL: url)
            try job.removeFiles(in: files, preserving: keep)
            try job.removeFiles(in: files, preserving: keep)
            try reopened.acknowledgeCleanup(job.id, legacyURL: url)
        }
        XCTAssertEqual(try Data(contentsOf: keep), Data([9]))
        XCTAssertEqual(fm.fileExists(atPath: files.appendingPathComponent("new.png").path), phase == .committed)
        XCTAssertFalse(fm.fileExists(atPath: files.appendingPathComponent("unused.txt").path))
        XCTAssertTrue(try ChatHistoryPersistence().pendingCleanup(legacyURL: url).isEmpty)
        if phase == .committed {
            let chat = try reopened.loadSession(session.id, revision: 1, legacyURL: url)
            XCTAssertEqual(chat.messages.first?.files.first?.localFileName, "new.png")
            XCTAssertEqual(try Data(contentsOf: files.appendingPathComponent("new.png")), Data([1]))
        }
    }

    /// 验证清理清单刚持久化、尚未移动任何文件时中断的冷启动恢复一致性。
    func testRestartImmediatelyAfterDurableRecord() throws { try interrupt(at: .recorded) }
    /// 验证首个暂存文件已移入目标目录后中断的冷启动清理与共享文件保护。
    func testRestartAfterFirstFileMoved() throws { try interrupt(at: .moved(1)) }
    /// 验证全部暂存文件已移动但 SQLite 会话尚未提交时中断的冷启动回滚清理。
    func testRestartAfterAllFilesBeforeDatabaseCommit() throws { try interrupt(at: .moved(2)) }
    /// 验证 SQLite 已提交成功但清理确认尚未执行时中断的冷启动保留已引用新文件与清除冗余文件语义。
    func testRestartImmediatelyAfterCommitBeforeAcknowledgement() throws { try interrupt(at: .committed) }

    /// 验证冷启动清扫仅移除结构纯净且无符号链接的自有废弃 `NuwaImport-<UUID>` 暂存目录，绝不误删非 UUID 目录、含未知文件目录或符号链接。
    func testColdLaunchRecognizesOnlyOwnUnlinkedSpoolDirectories() throws {
        let fm = FileManager.default
        func spool(_ name: String = "NuwaImport-" + UUID().uuidString) throws -> URL {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data([3]).write(to: dir.appendingPathComponent("records"))
            return dir
        }
        let abandoned = try spool()
        let unrelated = try spool("NuwaImport-not-a-run")
        let extra = try spool()
        try Data([4]).write(to: extra.appendingPathComponent("unrelated"))
        let linked = try spool()
        try fm.createSymbolicLink(at: linked.appendingPathComponent("images"), withDestinationURL: unrelated)
        let alias = root.appendingPathComponent("NuwaImport-" + UUID().uuidString)
        try fm.createSymbolicLink(at: alias, withDestinationURL: unrelated)

        XCTAssertEqual(try ArchiveImportStaging.removeInterruptedWorkspaces(in: root), 1)
        XCTAssertEqual(try ArchiveImportStaging.removeInterruptedWorkspaces(in: root), 0)
        XCTAssertFalse(fm.fileExists(atPath: abandoned.path))
        for kept in [unrelated, extra, linked, alias] {
            XCTAssertEqual(try Data(contentsOf: kept.appendingPathComponent("records")), Data([3]))
        }
    }

    /// 验证当目标目录已存在同名但字节内容不同的文件时，日志化发布直接报错拒绝且不进入提交回调，原文件内容完好且不生成误删清理任务。
    func testExistingDifferentContentIsNeverReplacedOrIncludedInCleanup() throws {
        let files = root.appendingPathComponent("files", isDirectory: true)
        let url = root.appendingPathComponent("local.json")
        let writer = ChatHistoryPersistence()
        _ = try writer.load(legacyURL: url)
        let staging = try ArchiveImportStaging(parent: root)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging.images, withIntermediateDirectories: true)
        let shared = files.appendingPathComponent("shared.png")
        try Data([1]).write(to: shared)
        try Data([2]).write(to: staging.images.appendingPathComponent("shared.png"))
        var attempted = false
        XCTAssertThrowsError(try staging.withJournaledFiles(
            to: files, persistence: writer, legacyURL: url, commit: { attempted = true }
        ))
        XCTAssertFalse(attempted)
        XCTAssertEqual(try Data(contentsOf: shared), Data([1]))
        XCTAssertTrue(try writer.pendingCleanup(legacyURL: url).isEmpty)
    }
}
