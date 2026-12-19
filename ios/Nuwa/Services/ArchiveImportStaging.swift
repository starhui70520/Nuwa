/// 模块职责：实现大容量历史归档导入的磁盘流式暂存缓冲池（Spooling Staging），将解析出的会话消息体按偏移量 + CRC32 顺序写入临时 `records` 文件、将归档附件暂存于 `images/`，使后台解析器向 `@MainActor` 及持久化队列传递时内存中仅保留轻量目录元数据。
/// 调用链与依赖：由 `DeepSeekZipImporter` 在后台任务创建并写入 `append(_:)` 后调用 `seal()` 封装为 `ArchiveImportBatch`，再由 `ChatStore` / `ChatHistoryPersistence` 重新 `open()` 按需读取原始 JSON 切片或通过预写清理日志（`withJournaledFiles`）原子发布附件。
/// 核心约束与不变量：进程启动与首次导入共享 `prepareTemporaryRoot` 一次性屏障以清理上次崩溃残留的 `NuwaImport-<UUID>` 暂存目录（严格校验目录结构与常规文件属性，绝不跟随或误删软链）；向正式附件目录移动文件前必须先将文件名落入 SQLite 待清理日志（Write-Ahead Cleanup Journal），保证任意时刻崩溃重启后均能精确回收未提交引用的孤儿文件。

import Foundation
import zlib

/// 从后台脱离式归档解析任务安全跨越至 `@MainActor` 与持久化队列的不可变导入批次载体（仅含元数据会话数组与已封口的磁盘暂存句柄）。
struct ArchiveImportBatch: Sendable {
    let records: [ChatSession]
    var staging: ArchiveImportStaging.Prepared? = nil
}

/// 归档导入磁盘顺序暂存缓冲与崩溃安全附件发布协调器。
final class ArchiveImportStaging {
    // Both startup and the first importer use this same one-time barrier. A new
    // importer cannot create a directory while the old process's work is swept.
    private static let prepareTemporaryRoot: Void = {
        _ = try? removeInterruptedWorkspaces(in: FileManager.default.temporaryDirectory)
    }()

    /// 触发一次性启动屏障以清扫系统临时目录中上次进程异常退出遗留的 `NuwaImport-<UUID>` 工作区。
    static func prepareForLaunch() { _ = prepareTemporaryRoot }

    /// 扫描指定父目录，仅清理完全符合 `NuwaImport-<UUID>` 命名且仅包含常规 `records` 文件与常规 `images/*` 子文件的中断工作区。
    static func removeInterruptedWorkspaces(in parent: URL) throws -> Int {
        let fm = FileManager.default
        let prefix = "NuwaImport-"
        func type(_ url: URL) -> FileAttributeType? {
            (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
        }
        guard type(parent) == .typeDirectory else { return 0 }
        var removed = 0
        for url in try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
            let name = url.lastPathComponent
            guard name.hasPrefix(prefix),
                  let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
                  name == prefix + id.uuidString, type(url) == .typeDirectory,
                  let children = try? fm.contentsOfDirectory(atPath: url.path),
                  Set(children).isSubset(of: ["records", "images"]),
                  type(url.appendingPathComponent("records")) == .typeRegular else { continue }
            if children.contains("images") {
                let images = url.appendingPathComponent("images", isDirectory: true)
                guard type(images) == .typeDirectory,
                      let files = try? fm.contentsOfDirectory(at: images, includingPropertiesForKeys: nil),
                      files.allSatisfy({ type($0) == .typeRegular }) else { continue }
            }
            do {
                try fm.removeItem(at: url)
                removed += 1
            } catch {
                // Locked or unavailable items remain eligible on the next cold launch.
                continue
            }
        }
        return removed
    }

    fileprivate struct Slice: Sendable {
        let offset: UInt64
        let size: Int
        let checksum: UInt32
    }

    fileprivate final class Directory: Sendable {
        let root: URL
        var records: URL { root.appendingPathComponent("records") }

        init(parent: URL) throws {
            root = parent.appendingPathComponent("NuwaImport-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }
    }

    /// 已刷盘关闭文件句柄的跨线程只读暂存描述符，可在目标队列上通过 `open()` 重新打开执行按需读取与附件发布。
    struct Prepared: Sendable {
        fileprivate let directory: Directory
        fileprivate let positions: [UUID: Slice]
        let recoveryNote: String?

        func open() throws -> ArchiveImportStaging { try ArchiveImportStaging(prepared: self) }
    }

    private let directory: Directory
    var images: URL { directory.root.appendingPathComponent("images", isDirectory: true) }
    private let writer: FileHandle
    private let reader: FileHandle
    private var positions: [UUID: Slice] = [:]
    private var pending = Data()
    private var end: UInt64 = 0
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    var recoveryNote: String?

    convenience init(parent: URL = FileManager.default.temporaryDirectory) throws {
        if parent.standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL {
            Self.prepareForLaunch()
        }
        let directory = try Directory(parent: parent)
        guard FileManager.default.createFile(atPath: directory.records.path, contents: nil)
        else { throw CocoaError(.fileWriteUnknown) }
        try self.init(prepared: Prepared(directory: directory, positions: [:], recoveryNote: nil))
    }

    private init(prepared: Prepared) throws {
        directory = prepared.directory
        positions = prepared.positions
        recoveryNote = prepared.recoveryNote
        writer = try FileHandle(forWritingTo: directory.records)
        reader = try FileHandle(forReadingFrom: directory.records)
        end = try writer.seekToEnd()
        // Match ChatHistoryPersistence.write: unchanged blobs go to SQLite directly.
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    /// 刷空写缓冲并关闭底层读写 `FileHandle`，生成可安全跨并发域传递的 `Prepared` 封口凭证。
    func seal() throws -> Prepared {
        try flush()
        try writer.close()
        try reader.close()
        return Prepared(directory: directory, positions: positions, recoveryNote: recoveryNote)
    }

    private static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { bytes in
            UInt32(crc32_z(0, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
        }
    }

    /// 将已加载消息的完整会话编码为 `HistoryRecord` JSON 追加至暂存缓冲（每满 256KB 自动落盘，记录偏移与 CRC32），并返回剥离消息体的 `metadataOnly` 轻量壳对象。
    func append(_ session: ChatSession) throws -> ChatSession {
        guard session.hasLoadedMessages, positions[session.id] == nil
        else { throw DeepSeekZipError.incompleteBackup }
        let bytes = try encoder.encode(HistoryRecord(session))
        positions[session.id] = Slice(offset: end, size: bytes.count, checksum: Self.checksum(bytes))
        end += UInt64(bytes.count)
        pending.append(bytes)
        if pending.count >= 256 * 1024 { try flush() }
        return session.metadataOnly
    }

    func flush() throws {
        guard !pending.isEmpty else { return }
        try writer.write(contentsOf: pending)
        pending.removeAll(keepingCapacity: pending.count < 512 * 1024)
    }

    func contains(_ id: UUID) -> Bool { positions[id] != nil }

    func discard(_ id: UUID) {
        positions.removeValue(forKey: id)
    }

    /// 根据会话 ID 从磁盘 `records` 暂存文件定位读取原始 JSON 字节切片并校验长度与 CRC32 完整性（可直接透传写入 SQLite 避免二次编解码）。
    func payload(for id: UUID) throws -> Data? {
        guard let slice = positions[id] else { return nil }
        try flush()
        try reader.seek(toOffset: slice.offset)
        guard let bytes = try reader.read(upToCount: slice.size),
              bytes.count == slice.size, Self.checksum(bytes) == slice.checksum
        else { throw DeepSeekZipError.incompleteBackup }
        return bytes
    }

    /// 将轻量元数据壳会话从暂存切片反序列化还原为携带完整消息与最新目录元数据的 `ChatSession`。
    func materialize(_ record: ChatSession) throws -> ChatSession {
        if record.hasLoadedMessages { return record }
        guard let bytes = try payload(for: record.id) else { throw DeepSeekZipError.incompleteBackup }
        var session = try decoder.decode(HistoryRecord.self, from: bytes).session
        guard session.id == record.id else { throw DeepSeekZipError.incompleteBackup }
        session.applyMetadata(from: record)
        return session
    }

    enum PublicationStep: Equatable { case recorded, moved(Int), committed }

    /// Materializing a standalone export has no database. Undo only our new
    /// files if the caller rejects the materialized object.
    func withPublishedImages<T>(to directory: @autoclosure () -> URL, commit: () throws -> T) throws -> T {
        try publish(to: directory, journal: nil, checkpoint: { _ in }, commit: commit)
    }

    /// The durable cleanup record must be committed *before* the first move.
    /// On restart only files still unreferenced by the committed DB and live
    /// drafts may be removed. This includes a crash after the SQLite commit.
    func withJournaledFiles<T>(
        to directory: @autoclosure () -> URL,
        persistence: ChatHistoryPersistence, legacyURL: URL,
        checkpoint: (PublicationStep) throws -> Void = { _ in },
        commit: () throws -> T
    ) throws -> T {
        try publish(to: directory, journal: { names in
            _ = try persistence.commitDeletion(
                sessionIDs: [], clearAll: false, localFileNames: names, legacyURL: legacyURL
            )
        }, checkpoint: checkpoint, commit: commit)
    }

    private func publish<T>(
        to directory: () -> URL,
        journal: ((Set<String>) throws -> Void)?,
        checkpoint: (PublicationStep) throws -> Void,
        commit: () throws -> T
    ) throws -> T {
        let fm = FileManager.default
        var moved: [URL] = []
        do {
            try flush()
            if fm.fileExists(atPath: images.path) {
                let destination = directory()
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                var candidates = [(file: URL, target: URL)]()
                for file in try fm.contentsOfDirectory(at: images, includingPropertiesForKeys: nil) {
                    let bytes = try ArchiveAttachments.validateRegularFile(file)
                    let target = destination.appendingPathComponent(file.lastPathComponent)
                    if fm.fileExists(atPath: target.path) {
                        guard try ArchiveAttachments.validateRegularFile(target) == bytes,
                              fm.contentsEqual(atPath: file.path, andPath: target.path)
                        else { throw DeepSeekZipError.incompleteBackup }
                        continue
                    }
                    candidates.append((file, target))
                }
                if !candidates.isEmpty {
                    try journal?(Set(candidates.map { $0.target.lastPathComponent }))
                    try checkpoint(.recorded)
                    for candidate in candidates {
                        try fm.moveItem(at: candidate.file, to: candidate.target)
                        moved.append(candidate.target)
                        try checkpoint(.moved(moved.count))
                    }
                }
            }
            let result = try commit()
            try checkpoint(.committed)
            return result
        } catch {
            // A journaled operation may already have committed, or it may be
            // restoring the missing file of an existing session. Recheck refs.
            if journal == nil {
                for file in moved { try? fm.removeItem(at: file) }
            }
            throw error
        }
    }
}
