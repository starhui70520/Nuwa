import Compression
import Foundation
import zlib

/// Pure Swift Store-mode ZIP exporter producing DeepSeek/Nuwa v3 compatible archives
/// (`deepseek_data-YYYY-MM-DD.zip`) with 1:1 parity to chat-demo/src/services/chat/history/toArchive.ts:
/// - manifest.json first (export_format_version: 3)
/// - Iterative topological parent-first message numbering (parent_id < id guaranteed, zero stack overflow)
/// - Streaming FileHandle ZIP writer using zlib crc32_z (zero OOM on 4GB devices)
/// - All fragments exported: REQUEST, FILE (w/ export_path), THINK, RESPONSE, TEMPLATE_RESPONSE,
///   TOOL_SEARCH, TOOL_OPEN, TOOL_FIND, READ_LINK
/// - Embedded local image files written to `chat_sessions/<sessionId>_files/<fileName>`
/// - chat_session_index.json with message_count & pinned flags
enum DeepSeekZipExporter {
    private struct PendingImageRef {
        let zipPath: String
        let localURL: URL
    }

    private final class StreamingZipWriter {
        private let handle: FileHandle
        private var isClosed = false
        private var offset: UInt64 = 0
        private var entryCount: UInt64 = 0
        private var centralDirectory = Data()

        init(url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            handle = try FileHandle(forWritingTo: url)
        }

        deinit {
            if !isClosed {
                try? handle.close()
            }
        }

        func writeEntry(path: String, data: Data) throws {
            let nameData = Data(path.utf8)
            let crc = Self.crc32(data)
            let uncompressedSize = UInt32(truncatingIfNeeded: data.count)
            let localOffset = UInt32(truncatingIfNeeded: offset)

            // Deflate-compress JSON entries >256B so iCloud Drive backups shrink 5–8x (avoiding `bird` daemon I/O thrash),
            // while keeping pre-compressed media files in zero-overhead Store mode.
            let shouldAttemptDeflate = data.count > 256 && path.lowercased().hasSuffix(".json")
            var method: UInt16 = 0
            var payloadToWrite = data
            if shouldAttemptDeflate, let deflated = Self.deflateRaw(data), deflated.count < data.count {
                method = 8
                payloadToWrite = deflated
            }
            let compressedSize = UInt32(truncatingIfNeeded: payloadToWrite.count)

            var header = Data(capacity: 30 + nameData.count)
            Self.appendUInt32(&header, 0x04034B50)
            Self.appendUInt16(&header, 20)
            Self.appendUInt16(&header, 0x0800)
            Self.appendUInt16(&header, method)
            Self.appendUInt16(&header, 0)
            Self.appendUInt16(&header, 0)
            Self.appendUInt32(&header, crc)
            Self.appendUInt32(&header, compressedSize)
            Self.appendUInt32(&header, uncompressedSize)
            Self.appendUInt16(&header, UInt16(truncatingIfNeeded: nameData.count))
            Self.appendUInt16(&header, 0)
            header.append(nameData)

            try handle.write(contentsOf: header)
            if !payloadToWrite.isEmpty {
                try handle.write(contentsOf: payloadToWrite)
            }
            offset += UInt64(header.count) + UInt64(payloadToWrite.count)
            entryCount += 1

            Self.appendUInt32(&centralDirectory, 0x02014B50)
            Self.appendUInt16(&centralDirectory, 20)
            Self.appendUInt16(&centralDirectory, 20)
            Self.appendUInt16(&centralDirectory, 0x0800)
            Self.appendUInt16(&centralDirectory, method)
            Self.appendUInt16(&centralDirectory, 0)
            Self.appendUInt16(&centralDirectory, 0)
            Self.appendUInt32(&centralDirectory, crc)
            Self.appendUInt32(&centralDirectory, compressedSize)
            Self.appendUInt32(&centralDirectory, uncompressedSize)
            Self.appendUInt16(&centralDirectory, UInt16(truncatingIfNeeded: nameData.count))
            Self.appendUInt16(&centralDirectory, 0)
            Self.appendUInt16(&centralDirectory, 0)
            Self.appendUInt16(&centralDirectory, 0)
            Self.appendUInt16(&centralDirectory, 0)
            Self.appendUInt32(&centralDirectory, 0)
            Self.appendUInt32(&centralDirectory, localOffset)
            centralDirectory.append(nameData)
        }

        private static func deflateRaw(_ data: Data) -> Data? {
            guard !data.isEmpty else { return nil }
            return autoreleasepool {
                var dstBuffer = Data(count: data.count)
                let written = dstBuffer.withUnsafeMutableBytes { dstPtr in
                    data.withUnsafeBytes { srcPtr -> Int in
                        guard let dst = dstPtr.bindMemory(to: UInt8.self).baseAddress,
                              let src = srcPtr.bindMemory(to: UInt8.self).baseAddress
                        else { return 0 }
                        return compression_encode_buffer(
                            dst,
                            data.count,
                            src,
                            data.count,
                            nil,
                            COMPRESSION_ZLIB
                        )
                    }
                }
                guard written > 0 && written < data.count else { return nil }
                dstBuffer.count = written
                return dstBuffer
            }
        }

        func finish() throws {
            let cdOffset = UInt32(truncatingIfNeeded: offset)
            let cdSize = UInt32(truncatingIfNeeded: centralDirectory.count)
            if !centralDirectory.isEmpty {
                try handle.write(contentsOf: centralDirectory)
            }

            var eocd = Data(capacity: 22)
            Self.appendUInt32(&eocd, 0x06054B50)
            Self.appendUInt16(&eocd, 0)
            Self.appendUInt16(&eocd, 0)
            Self.appendUInt16(&eocd, UInt16(truncatingIfNeeded: entryCount))
            Self.appendUInt16(&eocd, UInt16(truncatingIfNeeded: entryCount))
            Self.appendUInt32(&eocd, cdSize)
            Self.appendUInt32(&eocd, cdOffset)
            Self.appendUInt16(&eocd, 0)
            try handle.write(contentsOf: eocd)
            try? handle.synchronize()
            isClosed = true
            try handle.close()
        }

        private static func crc32(_ data: Data) -> UInt32 {
            guard !data.isEmpty else { return 0 }
            let raw = data.withUnsafeBytes { bytes -> UInt in
                guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return crc32_z(0, base, bytes.count)
            }
            return UInt32(truncatingIfNeeded: raw)
        }

        private static func appendUInt16(_ data: inout Data, _ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        private static func appendUInt32(_ data: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
    }

    /// Streams a full DeepSeek/Nuwa v3 ZIP archive directly to `destinationURL` with O(1) session RAM.
    static func exportSessionsToZipFile(
        at destinationURL: URL,
        sessions: [ChatSession],
        loadSession: (ChatSession) throws -> ChatSession = { $0 }
    ) throws {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let tempURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".tmp-\(UUID().uuidString)-\(destinationURL.lastPathComponent)")
        let writer = try StreamingZipWriter(url: tempURL)
        defer {
            if FileManager.default.fileExists(atPath: tempURL.path) {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
        var imageRefs: [PendingImageRef] = []
        var addedImagePaths = Set<String>()

        // 1. manifest.json (must be first entry per checkArchiveFormat in importArchive.ts)
        let manifestObj = ["export_format_version": 3]
        let manifestData = try JSONSerialization.data(withJSONObject: manifestObj, options: [.prettyPrinted])
        try writer.writeEntry(path: "manifest.json", data: manifestData)

        // 2. chat_sessions/<id>.json (streamed one session at a time inside autoreleasepool; skip unreadable session instead of aborting whole backup)
        var indexList: [[String: Any]] = []
        indexList.reserveCapacity(sessions.count)

        for record in sessions {
            autoreleasepool {
                do {
                var session = try loadSession(record)
                session.ensureTreeNormalized()
                let sessionIdStr = session.id.uuidString.lowercased()
                let insertedStr = iso.string(from: session.createdAt)
                let updatedStr = iso.string(from: session.updatedAt)

                // Iterative topological parent-first ordering so parent_id < id always holds without stack overflow
                let (ordered, numIdByUUID) = numberMessages(session.messages)

                var exportedMessages: [[String: Any]] = []
                exportedMessages.reserveCapacity(ordered.count)
                for msg in ordered {
                    guard let numId = numIdByUUID[msg.id] else { continue }
                    let parentNum: Any = msg.parentId.flatMap { numIdByUUID[$0] } ?? NSNull()
                    let msgTimeStr = iso.string(from: msg.createdAt)
                    var fragments: [[String: Any]] = []

                    if msg.role == .user {
                        if !msg.files.isEmpty {
                            let fileObjs: [[String: Any]] = msg.files.map { f in
                                var exportPath: Any = NSNull()
                                if f.isImage,
                                   let localURL = AttachmentStore.localURL(for: f),
                                   let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path),
                                   let fileSize = attrs[.size] as? NSNumber,
                                   fileSize.intValue > 0 {
                                    let safeName = "\(f.id)_\(f.name)".replacingOccurrences(of: "/", with: "_")
                                    let zipPath = "chat_sessions/\(sessionIdStr)_files/\(safeName)"
                                    exportPath = zipPath
                                    if addedImagePaths.insert(zipPath).inserted {
                                        imageRefs.append(PendingImageRef(zipPath: zipPath, localURL: localURL))
                                    }
                                }
                                return [
                                    "id": f.id,
                                    "file_name": f.name,
                                    "file_size": f.size,
                                    "token_usage": NSNull(),
                                    "inserted_at": msgTimeStr,
                                    "export_path": exportPath,
                                    "is_image": f.isImage,
                                    "width": NSNull(),
                                    "height": NSNull(),
                                ]
                            }
                            fragments.append(["type": "FILE", "files": fileObjs])
                        }
                        fragments.append(["type": "REQUEST", "content": msg.content])
                    } else {
                        fragments = exportAssistantFragments(msg)
                    }

                    let statusStr: String
                    if msg.role == .user {
                        statusStr = "FINISHED"
                    } else if msg.stopReason == "refusal" {
                        statusStr = "CONTENT_FILTER"
                    } else {
                        switch msg.status {
                        case .error: statusStr = "FAILED"
                        case .stopped: statusStr = "INCOMPLETE"
                        case .done: statusStr = msg.stopReason == "max_tokens" ? "INCOMPLETE" : "FINISHED"
                        default: statusStr = "WIP"
                        }
                    }

                    exportedMessages.append([
                        "id": numId,
                        "parent_id": parentNum,
                        "role": msg.role == .user ? "USER" : "ASSISTANT",
                        "status": statusStr,
                        "thinking_enabled": msg.thinkingEnabled,
                        "search_enabled": msg.searchEnabled,
                        "accumulated_token_usage": 0,
                        "inserted_at": msgTimeStr,
                        "fragments": fragments,
                    ])
                }

                let visible = session.visibleMessages()
                let currentId = visible.last.flatMap { numIdByUUID[$0.id] } ?? 0

                var sessionObj: [String: Any] = [
                    "id": sessionIdStr,
                    "title": session.title.isEmpty ? NSNull() : session.title,
                    "pinned": session.isPinned,
                    "inserted_at": insertedStr,
                    "updated_at": updatedStr,
                    "current_message_id": currentId,
                    "messages": exportedMessages,
                ]
                if let pinnedAt = session.pinnedAt {
                    sessionObj["pinned_at"] = iso.string(from: pinnedAt)
                }
                let sData = try JSONSerialization.data(withJSONObject: sessionObj)
                try writer.writeEntry(path: "chat_sessions/\(sessionIdStr).json", data: sData)

                indexList.append([
                    "id": sessionIdStr,
                    "title": session.title.isEmpty ? NSNull() : session.title,
                    "pinned": session.isPinned,
                    "message_count": exportedMessages.count,
                    "inserted_at": insertedStr,
                    "updated_at": updatedStr,
                ])
                } catch {
                    // Skip a single malformed/unreadable session so the rest of the user's backup always succeeds.
                }
            }
        }

        // 3. chat_session_index.json
        let indexData = try JSONSerialization.data(withJSONObject: indexList)
        try writer.writeEntry(path: "chat_session_index.json", data: indexData)

        // 4. Embedded session image files (streamed one image at a time after index)
        for ref in imageRefs {
            try autoreleasepool {
                if let imgData = try? Data(contentsOf: ref.localURL, options: .mappedIfSafe), !imgData.isEmpty {
                    try writer.writeEntry(path: ref.zipPath, data: imgData)
                }
            }
        }

        try writer.finish()
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.moveItem(at: tempURL, to: destinationURL)
    }

    static func exportSessionsToZip(
        _ sessions: [ChatSession],
        loadSession: (ChatSession) throws -> ChatSession = { $0 }
    ) throws -> Data {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nuwa-export-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try exportSessionsToZipFile(at: tempURL, sessions: sessions, loadSession: loadSession)
        return try Data(contentsOf: tempURL, options: .mappedIfSafe)
    }

    static func writeTemporaryZipFile(
        fileName: String,
        sessions: [ChatSession],
        loadSession: (ChatSession) throws -> ChatSession = { $0 }
    ) throws -> URL {
        let folder = NuwaShareTypes.shareTempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(fileName)
        do {
            try exportSessionsToZipFile(at: url, sessions: sessions, loadSession: loadSession)
            return url
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Iterative topological parent-first numbering: guaranteed parent_id < id and immune to
    /// 512KB background-thread stack overflows or duplicate UUID crashes on 10,000+ message chats.
    private static func numberMessages(_ messages: [ChatMessage]) -> ([ChatMessage], [UUID: Int]) {
        var indexById = [UUID: Int](minimumCapacity: messages.count)
        for (idx, msg) in messages.enumerated() where indexById[msg.id] == nil {
            indexById[msg.id] = idx
        }
        var ids = [UUID: Int](minimumCapacity: messages.count)
        var ordered: [ChatMessage] = []
        ordered.reserveCapacity(messages.count)

        for start in messages {
            if ids[start.id] != nil { continue }
            var chain: [ChatMessage] = []
            var visiting = Set<UUID>()
            var cur: ChatMessage? = start
            while let node = cur, ids[node.id] == nil, visiting.insert(node.id).inserted {
                chain.append(node)
                cur = node.parentId.flatMap { indexById[$0] }.map { messages[$0] }
            }
            for node in chain.reversed() {
                if ids[node.id] == nil {
                    ordered.append(node)
                    ids[node.id] = ordered.count
                }
            }
        }
        return (ordered, ids)
    }

    private static func exportAssistantFragments(_ msg: ChatMessage) -> [[String: Any]] {
        guard !msg.blocks.isEmpty else {
            var out: [[String: Any]] = []
            if !msg.reasoning.isEmpty {
                var f: [String: Any] = ["type": "THINK", "content": msg.reasoning]
                if let secs = msg.thinkingSeconds { f["elapsed_secs"] = secs }
                out.append(f)
            }
            if !msg.content.isEmpty {
                out.append(["type": "RESPONSE", "content": msg.content])
            }
            return out
        }

        var resultsByToolId: [String: ReplyBlock] = [:]
        for block in msg.blocks {
            switch block {
            case .webSearchResult(_, let toolId, _, _, _):
                resultsByToolId[toolId] = block
            case .webFetchResult(_, let toolId, _, _, _):
                resultsByToolId[toolId] = block
            default:
                break
            }
        }

        var fragments: [[String: Any]] = []
        for block in msg.blocks {
            switch block {
            case .thinking(_, let text, _, let started, let ended, let secs):
                if !text.isEmpty {
                    var f: [String: Any] = ["type": "THINK", "content": text]
                    if let secs {
                        f["elapsed_secs"] = secs
                    } else if let s = started, let e = ended {
                        f["elapsed_secs"] = e.timeIntervalSince(s)
                    } else {
                        f["elapsed_secs"] = NSNull()
                    }
                    fragments.append(f)
                }

            case .text(_, let text, _, let isTemplate):
                if !text.isEmpty {
                    fragments.append(["type": isTemplate ? "TEMPLATE_RESPONSE" : "RESPONSE", "content": text])
                }

            case .serverToolUse(_, let info):
                let resultBlock = resultsByToolId[info.id]
                if info.action == "search" {
                    var statusStr = "WIP"
                    var resArr: [[String: Any]] = []
                    if case .webSearchResult(_, _, _, let items, let errCode) = resultBlock {
                        statusStr = errCode != nil ? "FAILED" : "FINISHED"
                        resArr = items.map { item in
                            [
                                "url": item.url,
                                "title": item.title,
                                "snippet": item.snippet ?? "",
                                "published_at": item.pageAge ?? NSNull(),
                                "site_name": item.siteName ?? NSNull(),
                                "site_icon": item.siteIcon ?? NSNull(),
                            ]
                        }
                    }
                    fragments.append([
                        "type": "TOOL_SEARCH",
                        "queries": info.queries,
                        "status": statusStr,
                        "results": resArr,
                    ])
                } else if info.action == "read_link" {
                    if case .webFetchResult(_, _, _, let fetchInfo, let sig) = resultBlock,
                       let sig, !sig.trimmingCharacters(in: .whitespaces).isEmpty {
                        var r: [String: Any] = [
                            "title": fetchInfo.title ?? NSNull(),
                            "signature": sig,
                        ]
                        if let u = fetchInfo.url ?? info.url, !u.isEmpty {
                            r["url"] = u
                        }
                        fragments.append(["type": "READ_LINK", "results": [r]])
                    }
                } else if info.action == "find_in_page" {
                    var statusStr = "WIP"
                    if case .webFetchResult(_, _, _, let fetchInfo, _) = resultBlock {
                        statusStr = fetchInfo.errorCode == nil ? "FINISHED" : "FAILED"
                    }
                    fragments.append([
                        "type": "TOOL_FIND",
                        "status": statusStr,
                        "pattern": info.pattern ?? "",
                    ])
                } else {
                    var statusStr = "WIP"
                    var pageTitle: Any = NSNull()
                    var pubAt: Any = NSNull()
                    var pageUrl: Any = info.url ?? NSNull()
                    if case .webFetchResult(_, _, _, let fetchInfo, _) = resultBlock {
                        statusStr = fetchInfo.errorCode == nil ? "FINISHED" : "FAILED"
                        pageTitle = fetchInfo.title ?? NSNull()
                        pubAt = fetchInfo.publishedAt ?? NSNull()
                        if let u = fetchInfo.url, !u.isEmpty { pageUrl = u }
                    }
                    fragments.append([
                        "type": "TOOL_OPEN",
                        "status": statusStr,
                        "url": pageUrl,
                        "title": pageTitle,
                        "snippet": statusStr == "FINISHED" ? "" : NSNull(),
                        "site_name": NSNull(),
                        "published_at": pubAt,
                    ])
                }

            default:
                break
            }
        }
        return fragments
    }

    private static let exportDateFormatterLock = NSLock()
    private static let exportDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.calendar = Calendar(identifier: .gregorian)
        df.dateFormat = "yyyy-MM-dd"
        return df
    }()

    private static func formatExportDate(_ date: Date) -> String {
        exportDateFormatterLock.lock()
        defer { exportDateFormatterLock.unlock() }
        return exportDateFormatter.string(from: date)
    }

    static func defaultFileName(date: Date = Date()) -> String {
        "deepseek_data-\(formatExportDate(date)).zip"
    }

    static func singleSessionFileName(title: String, date: Date = Date()) -> String {
        let invalid = CharacterSet(charactersIn: "\\/:*?\"<>|\r\n\t")
        let cleaned = title
            .components(separatedBy: invalid)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: "_", options: .regularExpression)
        let safeTitle = cleaned.isEmpty ? "session" : String(cleaned.prefix(32))
        return "nuwa-\(safeTitle)-\(formatExportDate(date)).zip"
    }

    static func writeTemporaryZip(data: Data, fileName: String) throws -> URL {
        let folder = NuwaShareTypes.shareTempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(fileName)
        try data.write(to: url, options: [.atomic])
        return url
    }

    // MARK: - iCloud Ubiquity Auto-Backup (matches backup.ts)

    static func isIcloudAvailable() -> Bool {
        FileManager.default.ubiquityIdentityToken != nil
    }

    static func writeIcloudSnapshot(zipData: Data) -> Bool {
        guard let container = FileManager.default.url(forUbiquityContainerIdentifier: nil) else {
            return false
        }
        let docs = container.appendingPathComponent("Documents", isDirectory: true)
        try? FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let target = docs.appendingPathComponent("deepseek_data-latest.zip")
        do {
            try zipData.write(to: target, options: [.atomic])
            return true
        } catch {
            return false
        }
    }

    /// Streams the iCloud auto-backup archive to a local temp file and moves it into iCloud Documents,
    /// avoiding holding the entire archive in RAM during foreground auto-backup on 4GB iPhones.
    @discardableResult
    static func writeIcloudSnapshotFile(
        sessions: [ChatSession],
        loadSession: (ChatSession) throws -> ChatSession
    ) -> Bool {
        guard let container = FileManager.default.url(forUbiquityContainerIdentifier: nil) else {
            return false
        }
        let docs = container.appendingPathComponent("Documents", isDirectory: true)
        try? FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let target = docs.appendingPathComponent("deepseek_data-latest.zip")
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nuwa-icloud-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        do {
            try exportSessionsToZipFile(at: tempURL, sessions: sessions, loadSession: loadSession)
            if FileManager.default.fileExists(atPath: target.path) {
                _ = try FileManager.default.replaceItemAt(target, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: target)
            }
            return true
        } catch {
            return false
        }
    }
}
