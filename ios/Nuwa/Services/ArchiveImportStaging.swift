import Foundation
import zlib

/// The detached reader owns this file until it hands the batch to the serial
/// persistence queue. The main actor only inspects the metadata and recovery note.
struct ArchiveImportBatch {
    let records: [ChatSession]
    var staging: ArchiveImportStaging? = nil
}

final class ArchiveImportStaging {
    private struct Slice {
        let offset: UInt64
        let size: Int
        let checksum: UInt32
    }

    private let root: URL
    let images: URL
    private let writer: FileHandle
    private let reader: FileHandle
    private var positions: [UUID: Slice] = [:]
    private var pending = Data()
    private var end: UInt64 = 0
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    var recoveryNote: String?

    init(parent: URL = FileManager.default.temporaryDirectory) throws {
        root = parent.appendingPathComponent("NuwaImport-\(UUID().uuidString)", isDirectory: true)
        images = root.appendingPathComponent("images", isDirectory: true)
        let url = root.appendingPathComponent("records")
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        do {
            guard fm.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            writer = try FileHandle(forWritingTo: url)
            reader = try FileHandle(forReadingFrom: url)
        } catch {
            try? fm.removeItem(at: root)
            throw error
        }
        // Match ChatHistoryPersistence.write: unchanged blobs go to SQLite directly.
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    deinit {
        try? writer.close()
        try? reader.close()
        try? FileManager.default.removeItem(at: root)
    }

    private static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { bytes in
            UInt32(crc32_z(0, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
        }
    }

    func append(_ session: ChatSession) throws -> ChatSession {
        guard session.hasLoadedMessages, positions[session.id] == nil
        else { throw DeepSeekZipError.incompleteBackup }
        let bytes = try encoder.encode(session)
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
        var session = try decoder.decode(ChatSession.self, from: bytes)
        guard session.id == record.id else { throw DeepSeekZipError.incompleteBackup }
        session.applyMetadata(from: record)
        return session
    }

    /// Promote only after validation. A failed database commit rolls back new
    /// files, never pre-existing content-addressed files shared with other chats.
    func withPublishedImages<T>(to directory: @autoclosure () -> URL, commit: () throws -> T) throws -> T {
        let fm = FileManager.default
        var moved: [URL] = []
        do {
            try flush()
            if fm.fileExists(atPath: images.path) {
                let destination = directory()
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                for file in try fm.contentsOfDirectory(at: images, includingPropertiesForKeys: nil) {
                    let target = destination.appendingPathComponent(file.lastPathComponent)
                    if fm.fileExists(atPath: target.path) {
                        guard fm.contentsEqual(atPath: file.path, andPath: target.path)
                        else { throw DeepSeekZipError.incompleteBackup }
                        continue
                    }
                    try fm.moveItem(at: file, to: target)
                    moved.append(target)
                }
            }
            return try commit()
        } catch {
            for file in moved { try? fm.removeItem(at: file) }
            throw error
        }
    }
}
