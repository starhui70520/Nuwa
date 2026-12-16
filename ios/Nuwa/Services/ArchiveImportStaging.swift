import Foundation
import zlib

/// Only immutable metadata and a sealed spool cross from the detached parser
/// to the main actor and then to the serial persistence queue.
struct ArchiveImportBatch: Sendable {
    let records: [ChatSession]
    var staging: ArchiveImportStaging.Prepared? = nil
}

final class ArchiveImportStaging {
    // Both startup and the first importer use this same one-time barrier. A new
    // importer cannot create a directory while the old process's work is swept.
    private static let prepareTemporaryRoot: Void = {
        _ = try? removeInterruptedWorkspaces(in: FileManager.default.temporaryDirectory)
    }()

    static func prepareForLaunch() { _ = prepareTemporaryRoot }

    /// A process exit bypasses Directory.deinit. Only remove our UUID-named
    /// spool with the known records/images layout, never a link or unrelated folder.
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

    func payload(for id: UUID) throws -> Data? {
        guard let slice = positions[id] else { return nil }
        try flush()
        try reader.seek(toOffset: slice.offset)
        guard let bytes = try reader.read(upToCount: slice.size),
              bytes.count == slice.size, Self.checksum(bytes) == slice.checksum
        else { throw DeepSeekZipError.incompleteBackup }
        return bytes
    }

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
