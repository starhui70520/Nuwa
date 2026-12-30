/// 模块职责：纯 Swift 流式 ZIP 归档导出器（`DeepSeekZipExporter`），将本地会话树、全量回复块（思考/回答/联网搜索/网页打开与查找/读链接）、本地图片及可选私有文档与压缩记忆打包为 1:1 兼容 DeepSeek / Nuwa v3 规范的 `.zip` 备份包，并支持零全量内存驻留的 iCloud Ubiquity 自动快照写入；同时按 `MarkdownExportOptions` 流式导出可阅读的 Markdown（`.md`）文档。
/// 调用链与依赖：1:1 对齐 `chat-demo/src/services/chat/history/toArchive.ts`，由 `ChatStore` 导出备份、单会话 `.nuwa` 分享及自动 iCloud 备份任务调用；依赖 `ArchiveAttachments`、`ArchiveMemory`、`ArchiveZipDirectory`、`AttachmentStore` 与 `CloudBackupPolicy`。Markdown 导出由 `ChatStore` 的单会话 / 多会话 / 全量 / 自选轮次导出入口调用，选项由 `SettingsStore` 持久化并在触发导出时读取。
/// 核心约束与不变量：`manifest.json`（`export_format_version: 3`）必须作为归档第 1 个条目写入；消息编号必须使用非递归拓扑父优先算法（`numberMessages`）确保 `parent_id < id` 且在万级深度消息链上绝不栈溢出；中央目录与会话索引通过旁路磁盘 `ScratchStream` 分块缓冲，整个归档仅在所有会话与附件完整刷盘后通过同目录 POSIX `rename` 原子发布。Markdown 导出仅影响 `.md` 输出：每轮顺序固定为 `## 第 k 轮` → `**用户：**` → 可选 `*时间*` → 可选 `> 附件：…` → 用户正文 → `**助手：**` → 可选思考块 → 助手正文 → `---`（四端统一），`.zip` 备份路径完全不变。

import Compression
import Foundation
import zlib

/// Markdown 导出选项（四端统一契约，仅影响 `.md` 输出）：控制是否输出助手「深度思考」`<details>` 折叠块（位于 `**助手：**` 之后、助手正文之前）与每轮用户消息的本地发送时间行。
struct MarkdownExportOptions {
    /// 是否输出 `<details><summary>深度思考</summary>` 折叠块，默认 `true`（与既有输出一致）。
    var includeThinking: Bool = true
    /// 是否在每轮 `**用户：**` 标签行之后、附件/正文之前输出 `*YYYY-MM-dd HH:mm*` 发送时间行（仅用户消息），默认 `false`。
    var includeTimestamps: Bool = false
}

extension MarkdownExportOptions: Equatable {}

/// Pure Swift Store-mode ZIP exporter producing DeepSeek/Nuwa v3 compatible archives
/// (`deepseek_data-YYYY-MM-DD.zip`) with 1:1 parity to chat-demo/src/services/chat/history/toArchive.ts:
/// - manifest.json first (export_format_version: 3)
/// - Iterative topological parent-first message numbering (parent_id < id guaranteed, zero stack overflow)
/// - Streaming FileHandle ZIP writer using zlib crc32_z (zero OOM on 4GB devices)
/// - All fragments exported: REQUEST, FILE (w/ export_path), THINK, RESPONSE, TEMPLATE_RESPONSE,
///   TOOL_SEARCH, TOOL_OPEN, TOOL_FIND, READ_LINK
/// - Local images and explicitly selected private backup files written to `chat_sessions/<sessionId>_files/<fileName>`
/// - chat_session_index.json with message_count & pinned flags
enum DeepSeekZipExporter {
    private struct PendingFileRef {
        let zipPath: String
        let localURL: URL
        let size: Int
    }

    /// 旁路磁盘缓冲流：将可能高达数十 MB 的 ZIP 中央目录或 `chat_session_index.json` 按 256KB 分块溢写至临时文件并实时累计 CRC32，销毁时自动清理临时文件。
    private final class ScratchStream {
        let url: URL
        private let file: FileHandle
        private var pending = Data()
        var bufferedPayload: Data? { length == 0 ? pending : nil }
        private(set) var length: UInt64 = 0
        private(set) var checksum: UInt32 = 0

        init(beside url: URL) throws {
            self.url = url.deletingLastPathComponent().appendingPathComponent(".nuwa-\(UUID().uuidString)")
            guard FileManager.default.createFile(atPath: self.url.path, contents: nil)
            else { throw CocoaError(.fileWriteUnknown) }
            do { file = try FileHandle(forUpdating: self.url) }
            catch {
                try? FileManager.default.removeItem(at: self.url)
                throw error
            }
        }

        deinit {
            try? file.close()
            try? FileManager.default.removeItem(at: url)
        }

        func append(_ bytes: Data) throws {
            pending.append(bytes)
            if pending.count >= 256 * 1024 { try flush() }
        }

        func flush() throws {
            guard !pending.isEmpty else { return }
            try file.write(contentsOf: pending)
            checksum = pending.withUnsafeBytes { bytes in
                UInt32(crc32_z(UInt(checksum), bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
            }
            length += UInt64(pending.count)
            pending.removeAll(keepingCapacity: true)
        }

        func copy(to output: FileHandle) throws {
            try flush()
            try file.seek(toOffset: 0)
            var copied: UInt64 = 0
            while let bytes = try file.read(upToCount: 256 * 1024), !bytes.isEmpty {
                try output.write(contentsOf: bytes)
                copied += UInt64(bytes.count)
            }
            guard copied == length else { throw DeepSeekZipError.incompleteBackup }
        }
    }

    /// 基于 `FileHandle` 的单遍流式 ZIP / ZIP64 写入器（JSON 条目 >256B 自动尝试 Raw Deflate 压缩，二进制图片/附件采用 Store 直写避免重复压缩 CPU 开销）。
    private final class StreamingZipWriter {
        private let handle: FileHandle
        private let central: ScratchStream
        private var isClosed = false
        private var offset: UInt64 = 0
        private var entryCount: UInt64 = 0

        init(url: URL) throws {
            let fm = FileManager.default
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            central = try ScratchStream(beside: url)
            guard fm.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            handle = try FileHandle(forWritingTo: url)
        }

        deinit {
            if !isClosed { try? handle.close() }
        }

        func writeEntry(path: String, data: Data) throws {
            guard data.count <= DeepSeekZipImporter.maxSingleEntryUncompressedBytes
            else { throw DeepSeekZipError.archiveTooLarge }
            let compress = data.count > 256 && path.lowercased().hasSuffix(".json")
            let deflated = compress ? Self.deflateRaw(data) : nil
            let payload = deflated ?? data
            try writeEntry(path: path, crc: Self.crc32(data), method: deflated == nil ? 0 : 8,
                           stored: UInt64(payload.count), original: UInt64(data.count)) {
                try handle.write(contentsOf: payload)
            }
        }

        func writeIndex(_ index: ScratchStream) throws {
            // Keep normal backups compressed without reloading a large spooled index.
            if let data = index.bufferedPayload {
                try writeEntry(path: "chat_session_index.json", data: data)
                return
            }
            try index.flush()
            try writeEntry(path: "chat_session_index.json", crc: index.checksum, method: 0,
                           stored: index.length, original: index.length) {
                try index.copy(to: handle)
            }
        }

        private func writeEntry(
            path: String, crc: UInt32, method: UInt16, stored: UInt64, original: UInt64,
            writePayload: () throws -> Void
        ) throws {
            let name = Data(path.utf8)
            guard let nameSize = UInt16(exactly: name.count),
                  stored < UInt32.max, original < UInt32.max else { throw DeepSeekZipError.archiveTooLarge }
            let extended = offset >= UInt32.max
            let version: UInt16 = extended ? 45 : 20
            var common = Data(capacity: 26)
            common.appendZipLE(version)
            common.appendZipLE(UInt16(0x0800))
            common.appendZipLE(method)
            common.appendZipLE(UInt32(0)) // MS-DOS timestamp
            common.appendZipLE(crc)
            common.appendZipLE(UInt32(stored))
            common.appendZipLE(UInt32(original))
            common.appendZipLE(nameSize)

            var header = Data(capacity: 30 + name.count)
            header.appendZipLE(UInt32(0x04034B50))
            header.append(common)
            header.appendZipLE(UInt16(0))
            header.append(name)
            try handle.write(contentsOf: header)
            try writePayload()

            var record = Data(capacity: 58 + name.count)
            record.appendZipLE(UInt32(0x02014B50))
            record.appendZipLE(version)
            record.append(common)
            record.appendZipLE(UInt16(extended ? 12 : 0))
            record.append(Data(count: 10)) // comment length, disk, internal and external attributes
            record.appendZipLE(UInt32(clamping: offset))
            record.append(name)
            if extended {
                record.appendZipLE(UInt16(1))
                record.appendZipLE(UInt16(8))
                record.appendZipLE(offset)
            }
            try central.append(record)
            offset += UInt64(header.count) + stored
            entryCount += 1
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
            try central.copy(to: handle)
            try handle.write(contentsOf: ArchiveZipDirectory.footer(count: entryCount, size: central.length, offset: offset))
            try handle.synchronize()
            try handle.close()
            isClosed = true
        }

        private static func crc32(_ data: Data) -> UInt32 {
            data.withUnsafeBytes { bytes in
                UInt32(crc32_z(0, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
            }
        }
    }

    /// 将给定会话集合流式导出到目标路径的 v3 ZIP 归档文件中（按需通过 `loadSession` 懒加载消息体，仅当 `includePrivateData == true` 时打包非图片私有附件与 `ArchiveMemory` 压缩跨度，最后通过 `rename` 原子落盘）。
    static func exportSessionsToZipFile(
        at destinationURL: URL,
        sessions: [ChatSession],
        includePrivateData: Bool = false,
        loadSession: (ChatSession) throws -> ChatSession = { $0 }
    ) throws {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let tempURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".tmp-\(UUID().uuidString)-\(destinationURL.lastPathComponent)")
        defer {
            if FileManager.default.fileExists(atPath: tempURL.path) {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
        let writer = try StreamingZipWriter(url: tempURL)
        let index = try ScratchStream(beside: tempURL)
        var fileRefs: [PendingFileRef] = []
        var addedFilePaths = Set<String>()
        var remainingBytes = ArchiveAttachments.totalLimit

        // 1. manifest.json (must be first entry per checkArchiveFormat in importArchive.ts)
        let manifestObj = ["export_format_version": 3]
        let manifestData = try JSONSerialization.data(withJSONObject: manifestObj, options: [.prettyPrinted])
        try writer.writeEntry(path: "manifest.json", data: manifestData)

        // 2. Abort the unpublished file on any loader, encoder or I/O failure.
        try index.append(Data("[".utf8))
        var seen = Set<UUID>()
        for record in sessions {
            try Task.checkCancellation()
            try autoreleasepool {
                var session = try loadSession(record)
                guard session.hasLoadedMessages, session.id == record.id, seen.insert(record.id).inserted
                else { throw DeepSeekZipError.incompleteBackup }
                session.ensureTreeNormalized()
                let sessionIdStr = session.id.uuidString.lowercased()
                let insertedStr = iso.string(from: session.createdAt)
                let updatedStr = iso.string(from: session.updatedAt)

                // Iterative topological parent-first ordering so parent_id < id always holds without stack overflow
                let (ordered, numIdByUUID) = numberMessages(session.messages)
                guard ordered.count == session.messages.count else { throw DeepSeekZipError.incompleteBackup }

                var exportedMessages: [[String: Any]] = []
                exportedMessages.reserveCapacity(ordered.count)
                for msg in ordered {
                    guard let numId = numIdByUUID[msg.id] else { throw DeepSeekZipError.incompleteBackup }
                    let parentNum: Any = msg.parentId.flatMap { numIdByUUID[$0] } ?? NSNull()
                    let msgTimeStr = iso.string(from: msg.createdAt)
                    var fragments: [[String: Any]] = []

                    if msg.role == .user {
                        if !msg.files.isEmpty {
                            let fileObjs: [[String: Any]] = try msg.files.map { f in
                                var exportPath: Any = NSNull()
                                var exportedSize = f.size
                                if (f.isImage || includePrivateData), f.localFileName != nil {
                                    guard let localURL = AttachmentStore.localURL(for: f) else {
                                        throw DeepSeekZipError.incompleteBackup
                                    }
                                    let size = try ArchiveAttachments.validateRegularFile(localURL)
                                    guard size <= remainingBytes else { throw DeepSeekZipError.archiveTooLarge }
                                    remainingBytes -= size
                                    let zipPath = ArchiveAttachments.path(for: f, session: sessionIdStr, used: &addedFilePaths)
                                    exportPath = zipPath
                                    exportedSize = size
                                    fileRefs.append(PendingFileRef(zipPath: zipPath, localURL: localURL, size: size))
                                }
                                return [
                                    "id": f.id,
                                    "file_name": f.name,
                                    "file_size": exportedSize,
                                    "nuwa_exclude_from_memory": f.excludeFromMemory == true,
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
                    } else if msg.replyEdit != nil && !includePrivateData {
                        fragments = [["type": "RESPONSE", "content": msg.fullTextContent]]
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

                    var exportedMessage: [String: Any] = [
                        "id": numId,
                        "parent_id": parentNum,
                        "role": msg.role == .user ? "USER" : "ASSISTANT",
                        "status": statusStr,
                        "thinking_enabled": msg.thinkingEnabled,
                        "search_enabled": msg.searchEnabled,
                        "accumulated_token_usage": 0,
                        "inserted_at": msgTimeStr,
                        "fragments": fragments,
                    ]
                    if msg.role == .assistant, let edit = msg.replyEdit {
                        exportedMessage["nuwa_reply_edit"] = edit.archive(includePrivateData: includePrivateData)
                    }
                    exportedMessages.append(exportedMessage)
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
                if includePrivateData {
                    ArchiveMemory.encode(session, numbers: numIdByUUID, into: &sessionObj)
                }
                let sData = try JSONSerialization.data(withJSONObject: sessionObj)
                try writer.writeEntry(path: "chat_sessions/\(sessionIdStr).json", data: sData)

                if seen.count > 1 { try index.append(Data(",".utf8)) }
                let summary: [String: Any] = [
                    "id": sessionIdStr,
                    "title": session.title.isEmpty ? NSNull() : session.title,
                    "pinned": session.isPinned,
                    "message_count": exportedMessages.count,
                    "inserted_at": insertedStr,
                    "updated_at": updatedStr,
                ]
                try index.append(JSONSerialization.data(withJSONObject: summary))
            }
        }
        try index.append(Data("]".utf8))
        try writer.writeIndex(index)

        for ref in fileRefs {
            try Task.checkCancellation()
            try autoreleasepool {
                guard try ArchiveAttachments.validateRegularFile(ref.localURL) == ref.size else {
                    throw DeepSeekZipError.incompleteBackup
                }
                let bytes = try Data(contentsOf: ref.localURL, options: .mappedIfSafe)
                guard bytes.count == ref.size else { throw DeepSeekZipError.incompleteBackup }
                try writer.writeEntry(path: ref.zipPath, data: bytes)
            }
        }

        try writer.finish()
        try Task.checkCancellation()
        // The two paths are siblings. POSIX rename atomically publishes the
        // completed file and leaves any old backup in place on failure.
        let status = tempURL.withUnsafeFileSystemRepresentation { source in
            destinationURL.withUnsafeFileSystemRepresentation { target -> Int32 in
                guard let source, let target else { return -1 }
                return rename(source, target)
            }
        }
        if status != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// 导出会话集合为内存映射的 ZIP `Data`（内部先流式写入临时文件再以 `.mappedIfSafe` 映射返回）。
    static func exportSessionsToZip(
        _ sessions: [ChatSession],
        includePrivateData: Bool = false,
        loadSession: (ChatSession) throws -> ChatSession = { $0 }
    ) throws -> Data {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nuwa-export-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try exportSessionsToZipFile(at: tempURL, sessions: sessions, includePrivateData: includePrivateData, loadSession: loadSession)
        return try Data(contentsOf: tempURL, options: .mappedIfSafe)
    }

    /// 在分享临时根目录下生成带指定文件名的导出 ZIP 文件 URL（供系统分享面板调起分享，失败时自动清理创建的子目录）。
    static func writeTemporaryZipFile(
        fileName: String,
        sessions: [ChatSession],
        includePrivateData: Bool = false,
        loadSession: (ChatSession) throws -> ChatSession = { $0 }
    ) throws -> URL {
        let folder = NuwaShareTypes.shareTempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(fileName)
        do {
            try exportSessionsToZipFile(at: url, sessions: sessions, includePrivateData: includePrivateData, loadSession: loadSession)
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

    /// 将助手消息的 `ReplyBlock` 序列还原为 DeepSeek v3 归档协议要求的 `THINK`、`RESPONSE`、`TEMPLATE_RESPONSE`、`TOOL_SEARCH`、`TOOL_OPEN`、`TOOL_FIND` 与带签名的 `READ_LINK` 片段数组。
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
                    var provider: WebSearchProvider?
                    if case .webSearchResult(_, _, _, let items, let errCode) = resultBlock {
                        statusStr = errCode != nil ? "FAILED" : "FINISHED"
                        provider = items.first?.searchProvider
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
                    var searchFragment: [String: Any] = [
                        "type": "TOOL_SEARCH",
                        "queries": info.queries,
                        "status": statusStr,
                        "results": resArr,
                    ]
                    if let provider, provider != .native { searchFragment["nuwa_search_provider"] = provider.rawValue }
                    fragments.append(searchFragment)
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

    /// 生成标准全量导出默认文件名（`deepseek_data-YYYY-MM-DD.zip`）。
    static func defaultFileName(date: Date = Date()) -> String {
        "deepseek_data-\(formatExportDate(date)).zip"
    }

    /// 根据会话标题清洗非法路径字符并截断至 32 字符，生成单会话导出文件名（`nuwa-<标题>-YYYY-MM-DD.zip`）。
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

    // MARK: - iCloud Ubiquity Auto-Backup (matches backup.ts)

    static func isIcloudAvailable() -> Bool {
        CloudBackupPolicy.container() != nil
    }

    /// Streams the iCloud auto-backup archive to a local temp file and moves it into iCloud Documents,
    /// avoiding holding the entire archive in RAM during foreground auto-backup on 4GB iPhones.
    @discardableResult
    static func writeIcloudSnapshotFile(
        sessions: [ChatSession],
        loadSession: (ChatSession) throws -> ChatSession
    ) -> Bool {
        guard let container = CloudBackupPolicy.container() else {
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
            try Task.checkCancellation()
            guard CloudBackupPolicy.container() == container else { return false }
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

    /// 生成 Markdown 文档导出文件名：单会话使用清洗后标题，多会话使用日期戳文件名。
    static func markdownFileName(singleTitle: String?, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let stamp = formatter.string(from: date)
        guard let rawTitle = singleTitle else {
            return "nuwa-conversations-\(stamp).md"
        }
        let clean = rawTitle
            .replacingOccurrences(of: #"[\\/:*?"<>|\r\n\t]"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: "_", options: .regularExpression)
        let stem = clean.isEmpty ? "chat" : String(clean.prefix(32))
        return "nuwa-\(stem)-\(stamp).md"
    }

    /// Markdown 导出时间格式化器（`en_US_POSIX`、本地时区、24 小时制 `yyyy-MM-dd HH:mm`）；`DateFormatter` 非线程安全，读写均需持有 `markdownTimeStampLock`。
    private static let markdownTimeStampLock = NSLock()
    private static let markdownTimeStampFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.calendar = Calendar(identifier: .gregorian)
        df.timeZone = .current
        df.dateFormat = "yyyy-MM-dd HH:mm"
        return df
    }()

    /// 将日期格式化为 Markdown 导出时间文本 `YYYY-MM-dd HH:mm`（本地时区、24 小时制、补零），供文档头导出时间与用户消息发送时间行共用。
    static func markdownExportTimeStamp(_ date: Date) -> String {
        markdownTimeStampLock.lock()
        defer { markdownTimeStampLock.unlock() }
        // 缓存格式化器仅在全量导出期间复用；每次调用都以当前本地时区刷新，用户跨时区后仍按新时区输出
        markdownTimeStampFormatter.timeZone = .current
        return markdownTimeStampFormatter.string(from: date)
    }

    /// 生成文档头行 `> 导出时间：YYYY-MM-dd HH:mm · 共 N 轮对话`（含结尾空行）；`roundCount` 为该会话可见轮数（按 `role == .user` 计数）或自选轮次导出的选中轮数。
    private static func markdownDocumentHeader(roundCount: Int, exportedAt: Date) -> String {
        "> 导出时间：\(markdownExportTimeStamp(exportedAt)) · 共 \(roundCount) 轮对话\n\n"
    }

    /// 生成 `**用户：**` 标签行之后的发送时间行 `*YYYY-MM-dd HH:mm*`（含结尾空行）；`includeTimestamps` 关闭或 `createdAt` 不晚于 1970-01-01 00:00:00 UTC（`<= 0`，占位/缺失时间，四端同一口径）时返回空串。仅用户消息调用。
    private static func markdownUserTimeStampLine(_ message: ChatMessage, options: MarkdownExportOptions) -> String {
        guard options.includeTimestamps, message.createdAt.timeIntervalSince1970 > 0 else { return "" }
        return "*\(markdownExportTimeStamp(message.createdAt))*\n\n"
    }

    /// 生成发送时间行之后的附件名清单行 `> 附件：a、b`（含结尾空行）；无附件时返回空串。空文件名回退为附件 ID。
    private static func markdownAttachmentsLine(_ message: ChatMessage) -> String {
        guard !message.files.isEmpty else { return "" }
        let names = message.files.map { $0.name.isEmpty ? $0.id : $0.name }.joined(separator: "、")
        return "> 附件：\(names)\n\n"
    }

    /// 将自选问答轮次拼接为单会话 Markdown 文档字符串（供自选轮次导出与单元测试复用）：文档头轮数取选中轮数并自 1 重新编号；
    /// 每轮顺序与四端统一：`**用户：**` → 可选发送时间行 → 可选 `> 附件：…` → 用户正文 → `**助手：**` → 可选思考块 → 助手正文 → `---`；
    /// 思考块固定位于 `**助手：**` 之后、助手正文之前，`includeThinking == false` 时省略。
    static func markdownDocument(
        title: String,
        rounds: [(question: ChatMessage, reply: ChatMessage)],
        options: MarkdownExportOptions = MarkdownExportOptions(),
        exportedAt: Date = Date()
    ) -> String {
        var md = "# \(title)\n\n"
        md += markdownDocumentHeader(roundCount: rounds.count, exportedAt: exportedAt)
        for (i, r) in rounds.enumerated() {
            md += "## 第 \(i + 1) 轮\n\n"
            md += "**用户：**\n\n"
            md += markdownUserTimeStampLine(r.question, options: options)
            md += markdownAttachmentsLine(r.question)
            let questionText = r.question.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !questionText.isEmpty { md += "\(questionText)\n\n" }
            md += r.reply.replyEdit == nil ? "**助手：**\n\n" : "**助手（用户已编辑）：**\n\n"
            if options.includeThinking && r.reply.replyEdit == nil {
                let think = r.reply.fullThinkingContent.trimmingCharacters(in: .whitespacesAndNewlines)
                if !think.isEmpty {
                    md += "<details><summary>深度思考</summary>\n\n\(think)\n\n</details>\n\n"
                }
            }
            md += "\(r.reply.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines))\n\n---\n\n"
        }
        return md
    }

    /// 将单条或多条会话按当前可见主分支流式写出为 UTF-8 Markdown 临时文档（恒定 O(1) 内存，支持大历史零 OOM）；每轮顺序：`## 第 k 轮` → `**用户：**` → 可选时间行 → 可选 `> 附件：` → 用户正文 → `**助手：**` → 可选思考块 → 助手正文 → `---`。
    /// `options` 控制深度思考折叠块与用户消息发送时间行；`# 标题` 后输出文档头 `> 导出时间：… · 共 N 轮对话`，N 为该会话加载后可见链中的用户轮数（流式写入前先算）。
    static func writeTemporaryMarkdownFile(
        fileName: String,
        sessions: [ChatSession],
        options: MarkdownExportOptions = MarkdownExportOptions(),
        loadSession: (ChatSession) throws -> ChatSession = { $0 }
    ) throws -> URL {
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(".nuwa-md-\(UUID().uuidString).tmp")
        try? FileManager.default.removeItem(at: tempURL)
        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let handle = try FileHandle(forWritingTo: tempURL)
        // 同一份文档内所有会话的文档头共用同一导出时刻
        let exportedAt = Date()
        var exported = 0
        do {
            for record in sessions {
                try Task.checkCancellation()
                let session = try loadSession(record)
                let visible = session.visibleMessages()
                guard !visible.isEmpty else { continue }
                var chunk = ""
                if exported > 0 { chunk += "\n---\n\n" }
                let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
                chunk += "# \(title.isEmpty ? "Nuwa 对话记录" : title)\n\n"
                // 文档头轮数按可见链中的用户消息计数，须在流式写入正文前先行得出
                let roundCount = visible.filter { $0.role == .user }.count
                chunk += markdownDocumentHeader(roundCount: roundCount, exportedAt: exportedAt)
                var roundIndex = 0
                for msg in visible {
                    if msg.role == .user {
                        roundIndex += 1
                        chunk += "## 第 \(roundIndex) 轮\n\n**用户：**\n\n"
                        // 发送时间行 → 附件名清单 → 用户正文（四端统一顺序），时间行仅用户消息输出
                        chunk += markdownUserTimeStampLine(msg, options: options)
                        chunk += markdownAttachmentsLine(msg)
                        let text = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { chunk += "\(text)\n\n" }
                    } else {
                        chunk += msg.replyEdit == nil ? "**助手：**\n\n" : "**助手（用户已编辑）：**\n\n"
                        // 思考块固定位于 `**助手：**` 之后、助手正文之前（四端统一）
                        if options.includeThinking && msg.replyEdit == nil {
                            let think = msg.fullThinkingContent.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !think.isEmpty {
                                chunk += "<details><summary>深度思考</summary>\n\n\(think)\n\n</details>\n\n"
                            }
                        }
                        let body = msg.fullTextContent.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !body.isEmpty { chunk += "\(body)\n\n" }
                        chunk += "---\n\n"
                    }
                    if chunk.utf8.count >= 32 * 1024 {
                        try handle.write(contentsOf: Data(chunk.utf8))
                        chunk.removeAll(keepingCapacity: true)
                    }
                }
                if !chunk.isEmpty {
                    try handle.write(contentsOf: Data(chunk.utf8))
                }
                exported += 1
            }
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard exported > 0 else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        try? FileManager.default.removeItem(at: outURL)
        try FileManager.default.moveItem(at: tempURL, to: outURL)
        return outURL
    }
}
