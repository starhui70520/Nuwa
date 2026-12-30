/// 模块职责：纯 Foundation + Apple Compression 实现的跨格式历史备份与通用压缩包导入引擎（`DeepSeekZipImporter`），支持 DeepSeek / Nuwa v3 ZIP（含 ZIP64、单层包裹目录剥离、截断归档本地头抢救）、旧版 `conversations.json`（含截断 JSON 数组顶层对象抢救）、Nuwa v2 JSON 全量归档以及面向聊天草稿的通用 ZIP 文档解包。
/// 调用链与依赖：1:1 对齐 `chat-demo/src/services/chat/history/toLocal.ts`，由 `ChatStore` 历史导入与附件解包流程以及 `AttachmentStore.extractDocxPlainText` 调用；依赖 `ArchiveZipDirectory`、`ArchiveImportStaging`、`ArchiveAttachments`、`ArchiveMemory` 与 `LegacyConversation`。
/// 核心约束与不变量：应用级历史导入必须通过 `prepareArchive(_:onProgress:)` 将完整会话流式写入 `ArchiveImportStaging` 并在内存中仅保留 `metadataOnly` 壳结构，防止数十万会话备份撑爆内存；单个 ZIP 条目解压严格受 `maxSingleEntryUncompressedBytes`（4GB 设备 160 MiB / 高配 320 MiB）与 CRC32 校验约束以防 Zip Bomb；纯 JSON 备份不含任何附件字节，导入时必须强制清空 `serverId` 与 `localFileName` 以防越权绑定本机已有路径或远端句柄。

import Compression
import CryptoKit
import Foundation
import zlib

/// 历史备份与 ZIP 归档解析过程中的细粒度用户可读诊断错误。
enum DeepSeekZipError: LocalizedError {
    case invalidArchive
    case noSessionsFound
    case emptyFile
    case htmlOrErrorPage
    case unsupportedArchiveFormat(String)
    case truncatedOrCorruptZip
    case invalidDirectory
    case incompleteBackup
    case archiveTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidArchive:
            return "无法识别该文件，请选择完整的 DeepSeek 历史对话 ZIP 或 Nuwa JSON / .nuwa 备份文件（导出包本身可重复使用）。"
        case .noSessionsFound:
            return "未在备份文件中找到可导入的会话记录。"
        case .emptyFile:
            return "所选文件为空（0 字节），可能尚未从 iCloud、微信或浏览器完整下载到本地。导出包本身可重复使用，请完整下载后再导入。"
        case .htmlOrErrorPage:
            return "所选文件实际是网页或错误提示页（常见于 DeepSeek 导出下载链接过期后被浏览器存为 .zip）。导出包本身可重复使用，请重新下载完整 ZIP 或使用「一键迁移」。"
        case .unsupportedArchiveFormat(let fmt):
            return "暂不支持 \(fmt) 压缩包，请导入原始 .zip 导出包，或解压后直接导入里面的 conversations.json。"
        case .invalidDirectory:
            return "ZIP 目录不完整或不支持此分卷格式，无法确认全部会话。请重新获取完整备份后导入。"
        case .incompleteBackup:
            return "备份中的会话或附件不完整，操作已停止。请检查源文件和可用存储空间后重试。"
        case .archiveTooLarge:
            return "备份中的单个文件或附件总量超过本机可处理的大小。请拆分文件后重试。"
        case .truncatedOrCorruptZip:
            return "该导出压缩包不完整或已损坏（无法读取尾部目录，常见于下载中断或传输截断）。导出包本身可重复使用，请重新下载完整 ZIP 或使用「一键迁移」。"
        }
    }
}

/// 归档文件头部魔数与格式探测分类结果（支持识别过期下载被存为 `.zip` 的 HTML 错误页、RAR/7z 及带前导字节的包裹 ZIP）。
enum ArchiveProbeKind: String {
    case empty
    case zip
    case zipWithPreamble
    case json
    case htmlOrXml
    case rar
    case sevenZip
    case unknown
}

/// 归档字节流前置嗅探快照（文件分类、字节大小、前 8 字节十六进制魔数及真实 PKZIP 起始偏移）。
struct ArchiveDataProbe {
    let kind: ArchiveProbeKind
    let sizeBytes: Int
    let magicHex: String
    let zipStartOffset: Int
}

/// Pure Foundation + Apple Compression ZIP reader for DeepSeek export archives (`deepseek_data-*.zip`).
/// Reads chat-demo v3 archives and retains compatibility with earlier iOS backups.
/// - Preserves full branching trees (rootMessageId / parentId / selectedChildId / current_message_id)
/// - Parses all fragments: REQUEST, FILE, THINK (with elapsed_secs), RESPONSE, TEMPLATE_RESPONSE,
///   TOOL_SEARCH, TOOL_OPEN, TOOL_FIND, READ_LINK
/// - Extracts embedded images from `chat_sessions/<id>_files/...` into AttachmentStore with MIME detection
/// - Supports legacy `conversations.json` archives as fallback
enum DeepSeekZipImporter {
    struct ZipEntry {
        let path: String
        let rawNameData: Data
        let compressionMethod: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let crc32: UInt32
        let localHeaderOffset: Int
    }

    struct ZipInspection: Equatable {
        let isNuwaOrDeepSeekBackup: Bool
        let backupSessionCount: Int
        let extractableFileCount: Int
    }

    struct ExtractedChatFile {
        let fileName: String
        let data: Data
        let isImage: Bool
    }

    struct ExtractedChatFiles {
        let files: [ExtractedChatFile]
        let skippedUnsupported: Int
        let skippedOversized: Int
        let truncatedByLimit: Int
    }

    static func isZipData(_ data: Data) -> Bool {
        data.count >= 4 && data[0] == 0x50 && data[1] == 0x4B && data[2] == 0x03 && data[3] == 0x04
    }

    /// 嗅探输入归档数据的真实容器类型（检测空文件、PKZIP、RAR、7z、跳过 UTF-8 BOM 后的 JSON 或 HTML 报错页，以及前 1MB 内嵌的 PKZIP 头）。
    static func probeArchiveData(_ data: Data) -> ArchiveDataProbe {
        let size = data.count
        guard size > 0 else {
            return ArchiveDataProbe(kind: .empty, sizeBytes: 0, magicHex: "", zipStartOffset: 0)
        }
        let headLen = min(size, 512)
        let head = [UInt8](data.prefix(headLen))
        let magicHex = head.prefix(8).map { String(format: "%02x", $0) }.joined()

        if headLen >= 4 && head[0] == 0x50 && head[1] == 0x4B &&
            ((head[2] == 0x03 && head[3] == 0x04) || (head[2] == 0x05 && head[3] == 0x06)) {
            return ArchiveDataProbe(kind: .zip, sizeBytes: size, magicHex: magicHex, zipStartOffset: 0)
        }
        if headLen >= 4 && head[0] == 0x52 && head[1] == 0x61 && head[2] == 0x72 && head[3] == 0x21 {
            return ArchiveDataProbe(kind: .rar, sizeBytes: size, magicHex: magicHex, zipStartOffset: 0)
        }
        if headLen >= 6 && head[0] == 0x37 && head[1] == 0x7A && head[2] == 0xBC &&
            head[3] == 0xAF && head[4] == 0x27 && head[5] == 0x1C {
            return ArchiveDataProbe(kind: .sevenZip, sizeBytes: size, magicHex: magicHex, zipStartOffset: 0)
        }

        var idx = 0
        if headLen >= 3 && head[0] == 0xEF && head[1] == 0xBB && head[2] == 0xBF {
            idx = 3
        }
        while idx < headLen && (head[idx] == 0x20 || head[idx] == 0x09 || head[idx] == 0x0A || head[idx] == 0x0D) {
            idx += 1
        }
        if idx < headLen {
            let first = head[idx]
            if first == 0x7B || first == 0x5B { // '{' or '['
                return ArchiveDataProbe(kind: .json, sizeBytes: size, magicHex: magicHex, zipStartOffset: 0)
            }
            if first == 0x3C { // '<'
                let snippetBytes = head[idx..<min(headLen, idx + 64)]
                let snippet = String(bytes: snippetBytes, encoding: .ascii)?.lowercased() ?? ""
                if snippet.hasPrefix("<!doctype") || snippet.hasPrefix("<html") || snippet.hasPrefix("<head") ||
                    snippet.hasPrefix("<body") || snippet.hasPrefix("<?xml") || snippet.hasPrefix("<error") ||
                    snippet.hasPrefix("<script") {
                    return ArchiveDataProbe(kind: .htmlOrXml, sizeBytes: size, magicHex: magicHex, zipStartOffset: 0)
                }
            }
        }

        // Scan up to 1 MB for embedded PK\x03\x04 local header (preamble/wrapper ZIP)
        let scanMax = min(size, 1024 * 1024)
        if scanMax >= 4 {
            let prefix = data.prefix(scanMax)
            let sig = Data([0x50, 0x4B, 0x03, 0x04])
            if let range = prefix.range(of: sig) {
                let offset = prefix.distance(from: prefix.startIndex, to: range.lowerBound)
                return ArchiveDataProbe(
                    kind: offset == 0 ? .zip : .zipWithPreamble,
                    sizeBytes: size,
                    magicHex: magicHex,
                    zipStartOffset: offset
                )
            }
        }
        return ArchiveDataProbe(kind: .unknown, sizeBytes: size, magicHex: magicHex, zipStartOffset: 0)
    }

    /// Parses direct JSON backups (NuwaBackupArchive, unzipped DeepSeek legacy `conversations.json` array,
    /// single DeepSeek v3 `chat_sessions/<id>.json` object, or truncated JSON arrays) with UTF-8 BOM stripping.
    static func parseDirectJsonData(_ data: Data) -> [ChatSession] {
        let stripped: Data
        if data.count >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF {
            stripped = data.dropFirst(3)
        } else {
            stripped = data
        }
        // 1. NuwaBackupArchive (`{"sessions":[...]}`)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let archive = try? decoder.decode(NuwaBackupArchive.self, from: stripped), !archive.sessions.isEmpty {
            return archive.sessions.map { session in
                var normalized = session
                normalized.ensureTreeNormalized()
                // A JSON-only backup carries no file bytes and cannot confer
                // authority to use this device's local paths or server handles.
                for i in normalized.messages.indices {
                    normalized.messages[i].archiveEntryDigest = nil
                    for j in normalized.messages[i].files.indices {
                        normalized.messages[i].files[j].serverId = nil
                        normalized.messages[i].files[j].serverIdScope = nil
                        normalized.messages[i].files[j].localFileName = nil
                    }
                }
                normalized.archiveAutoCompact = normalized.autoCompact ?? normalized.archiveAutoCompact
                normalized.autoCompact = nil
                normalized.compactionRetry = nil
                return normalized
            }
        }
        // 2. DeepSeek legacy `conversations.json` array (with truncated-array object salvage!)
        let dates = ArchiveDateParser()
        let legacy = parseLegacyConversations(stripped, dates: dates)
        if !legacy.isEmpty {
            return legacy
        }
        // 3. Single DeepSeek v3 session JSON (`{"id":...,"messages":[...]}`)
        let tmpStaging = FileManager.default.temporaryDirectory.appendingPathComponent("nuwa-json-single-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpStaging) }
        var dummyImages = 0
        if let single = try? parseSessionFile(
            stripped,
            path: "chat_sessions/direct.json",
            zipData: Data(),
            entriesByPath: [:],
            staging: tmpStaging, dates: dates,
            strict: false,
            extractedImagesCount: &dummyImages
        ) {
            return [single]
        }
        return []
    }

    /// Fast central-directory scan used by incoming file action sheet to detect whether a ZIP
    /// is a Nuwa/DeepSeek conversation backup vs a general archive for chat attachment.
    static func inspectZipData(_ data: Data) -> ZipInspection {
        guard isZipData(data), let rawEntries = try? readCentralDirectory(from: data) else {
            return ZipInspection(isNuwaOrDeepSeekBackup: false, backupSessionCount: 0, extractableFileCount: 0)
        }
        let entries = normalizeBackupRootPrefix(rawEntries)
        var hasValidManifest = false
        if let manifestEntry = entries.first(where: { $0.path == "manifest.json" }),
           manifestEntry.uncompressedSize > 0,
           manifestEntry.uncompressedSize <= 64 * 1024,
           let mData = try? extractEntry(manifestEntry, from: data),
           let obj = try? JSONSerialization.jsonObject(with: mData) as? [String: Any] {
            if (obj["export_format_version"] as? Int) == 3 || (obj["format_version"] as? Int) == 2 {
                hasValidManifest = true
            }
        }
        var backupSessions = 0
        var hasLegacyConversations = false
        var extractableFiles = 0
        for entry in entries {
            if isIgnoredArchiveJunk(entry.path) || entry.path.hasSuffix("/") { continue }
            if entry.uncompressedSize > 0 {
                extractableFiles += 1
            }
            let lower = entry.path.lowercased()
            if lower.hasPrefix("chat_sessions/") && lower.hasSuffix(".json") && !lower.contains("_files/") {
                backupSessions += 1
            } else if lower == "conversations.json" || lower.hasSuffix("/conversations.json") {
                hasLegacyConversations = true
            }
        }
        let isBackup = (hasValidManifest && backupSessions > 0) || backupSessions > 0 || hasLegacyConversations
        return ZipInspection(
            isNuwaOrDeepSeekBackup: isBackup,
            backupSessionCount: backupSessions,
            extractableFileCount: extractableFiles
        )
    }

    /// Unpacks readable documents/code/images from a general ZIP archive for attaching directly to a chat draft.
    static func extractFilesForChat(
        _ data: Data,
        maxFiles: Int,
        maxTotalBytes: Int = 64 * 1024 * 1024,
        policy: AttachmentPolicy = .standard
    ) throws -> ExtractedChatFiles {
        let rawEntries = try readCentralDirectory(from: data)
        let candidateEntries = rawEntries
            .filter { entry in
                let path = entry.path
                guard !path.isEmpty, !path.hasSuffix("/"), !isIgnoredArchiveJunk(path), entry.uncompressedSize > 0 else {
                    return false
                }
                let components = path.split(separator: "/")
                if components.contains(where: { $0 == ".git" || $0 == ".svn" || $0 == "__MACOSX" || $0 == "node_modules" }) {
                    return false
                }
                let base = String(components.last ?? "")
                if base.hasPrefix(".") || base.hasPrefix("._") {
                    return false
                }
                return true
            }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        var results: [ExtractedChatFile] = []
        var usedNames = Set<String>()
        var totalBytes = 0
        var skippedUnsupported = 0
        var skippedOversized = 0
        var truncatedByLimit = 0

        for entry in candidateEntries {
            guard results.count < maxFiles else {
                truncatedByLimit += 1
                continue
            }
            let baseName = (entry.path as NSString).lastPathComponent
            let ext = AttachmentStore.fileExtension(of: baseName)
            let isImgGuess = AttachmentStore.isImageName(baseName)
            let perFileLimit = policy.byteLimit(name: baseName, isImage: isImgGuess)
            if entry.uncompressedSize > perFileLimit || entry.uncompressedSize > maxTotalBytes - totalBytes {
                skippedOversized += 1
                continue
            }
            if !ext.isEmpty && AttachmentStore.normalizedChatFileForZipEntry(name: baseName, data: Data([0x20])) == nil {
                // Fast pre-skip known binary extensions without inflating them.
                skippedUnsupported += 1
                continue
            }
            guard let extracted = try? extractEntry(entry, from: data), !extracted.isEmpty else {
                skippedUnsupported += 1
                continue
            }
            guard let normalized = AttachmentStore.normalizedChatFileForZipEntry(name: baseName, data: extracted) else {
                skippedUnsupported += 1
                continue
            }
            var finalName = normalized.fileName
            let lowerKey = finalName.lowercased()
            if usedNames.contains(lowerKey) {
                let flattened = entry.path.replacingOccurrences(of: "/", with: "_")
                let stem = (flattened as NSString).deletingPathExtension
                let finalExt = AttachmentStore.fileExtension(of: finalName)
                let candidate = finalExt.isEmpty ? flattened : "\(stem).\(finalExt)"
                if !usedNames.contains(candidate.lowercased()) {
                    finalName = candidate
                } else {
                    var suffix = 2
                    while usedNames.contains("\(suffix)_\(finalName)".lowercased()) {
                        suffix += 1
                    }
                    finalName = "\(suffix)_\(finalName)"
                }
            }
            usedNames.insert(finalName.lowercased())
            totalBytes += extracted.count
            results.append(ExtractedChatFile(fileName: finalName, data: extracted, isImage: normalized.isImage))
        }

        return ExtractedChatFiles(
            files: results,
            skippedUnsupported: skippedUnsupported,
            skippedOversized: skippedOversized,
            truncatedByLimit: truncatedByLimit
        )
    }

    private static func isIgnoredArchiveJunk(_ path: String) -> Bool {
        let lower = path.lowercased()
        if path == "yejian_meta.json" || path.hasPrefix("yejian/") || path.hasPrefix("__MACOSX/") || lower.contains("/__macosx/") {
            return true
        }
        let base = (path as NSString).lastPathComponent
        return base == ".DS_Store" || base.hasPrefix("._")
    }

    /// If someone re-zipped a DeepSeek/Nuwa backup inside a single wrapper folder (e.g. `backup/manifest.json`),
    /// transparently strip that shared top-level folder prefix while preserving raw ZIP entry headers.
    private static func normalizeBackupRootPrefix(_ entries: [ZipEntry]) -> [ZipEntry] {
        if entries.contains(where: { $0.path == "manifest.json" || $0.path.lowercased().hasPrefix("chat_sessions/") }) {
            return entries
        }
        let meaningful = entries.filter { !isIgnoredArchiveJunk($0.path) && !$0.path.hasSuffix("/") }
        guard let firstSlash = meaningful.first?.path.firstIndex(of: "/") else {
            return entries
        }
        let prefix = String(meaningful[0].path[...firstSlash])
        guard meaningful.allSatisfy({ $0.path.hasPrefix(prefix) }) else {
            return entries
        }
        let stripped = entries.compactMap { entry -> ZipEntry? in
            if isIgnoredArchiveJunk(entry.path) { return nil }
            guard entry.path.hasPrefix(prefix) else { return nil }
            let trimmed = String(entry.path.dropFirst(prefix.count))
            guard !trimmed.isEmpty else { return nil }
            return ZipEntry(
                path: trimmed,
                rawNameData: entry.rawNameData,
                compressionMethod: entry.compressionMethod,
                compressedSize: entry.compressedSize,
                uncompressedSize: entry.uncompressedSize,
                crc32: entry.crc32,
                localHeaderOffset: entry.localHeaderOffset
            )
        }
        let looksLikeBackup = stripped.contains {
            $0.path == "manifest.json" || $0.path.lowercased().hasPrefix("chat_sessions/")
        }
        return looksLikeBackup ? stripped : entries
    }

    /// 解析并封装归档为磁盘暂存批次 `ArchiveImportBatch`（内存中仅驻留剥离消息体的轻量会话元数据列表，供 `ChatStore` 低内存合并入库）。
    static func prepareArchive(
        _ data: Data, onProgress: ((_ sessions: Int, _ images: Int) -> Void)? = nil
    ) throws -> ArchiveImportBatch {
        let staging = try ArchiveImportStaging()
        let records = try parseRecords(data, staging: staging, onProgress: onProgress)
        return try ArchiveImportBatch(records: records, staging: staging.seal())
    }

    /// Compatibility API for callers explicitly requesting complete in-memory sessions.
    /// The file and share-link flows always use prepareArchive instead.
    static func parseZipData(
        _ rawData: Data, onProgress: ((_ sessions: Int, _ images: Int) -> Void)? = nil
    ) throws -> [ChatSession] {
        let batch = try prepareArchive(rawData, onProgress: onProgress)
        guard let staging = try batch.staging?.open() else { return batch.records }
        return try staging.withPublishedImages(to: AttachmentStore.filesDirectory) {
            try batch.records.map { try staging.materialize($0) }
        }
    }

    /// 归档导入主解析流水线：执行格式探测、中央目录读取（针对无 ZIP64 痕迹的截断经典小归档回退至本地头扫描抢救）、附件配额建表、逐会话严格/宽容双模解析并追加至 `ArchiveImportStaging`。
    private static func parseRecords(
        _ rawData: Data, staging archive: ArchiveImportStaging,
        onProgress: ((_ sessions: Int, _ images: Int) -> Void)?
    ) throws -> [ChatSession] {
        let probe = probeArchiveData(rawData)
        switch probe.kind {
        case .empty:
            throw DeepSeekZipError.emptyFile
        case .htmlOrXml:
            throw DeepSeekZipError.htmlOrErrorPage
        case .rar:
            throw DeepSeekZipError.unsupportedArchiveFormat("RAR")
        case .sevenZip:
            throw DeepSeekZipError.unsupportedArchiveFormat("7z")
        case .json:
            let direct = parseDirectJsonData(rawData)
            guard !direct.isEmpty else { throw DeepSeekZipError.noSessionsFound }
            onProgress?(direct.count, 0)
            return direct
        case .zip, .zipWithPreamble, .unknown:
            break
        }
        let data = probe.zipStartOffset > 0 ? Data(rawData.dropFirst(probe.zipStartOffset)) : rawData

        var salvagedFromTruncated = false
        let rawEntries: [ZipEntry]
        var usesZip64 = false
        do {
            let directory = try ArchiveZipDirectory.bounds(data)
            usesZip64 = directory.zip64
            rawEntries = try readCentralDirectory(from: data, bounds: directory)
        } catch DeepSeekZipError.truncatedOrCorruptZip {
            // Preserve recovery of small classic archives without an EOCD. Never
            // convert a malformed directory or incomplete ZIP64 into partial success.
            let tail = data.suffix(65_557)
            guard tail.range(of: Data([0x50, 0x4B, 0x06, 0x06])) == nil,
                  tail.range(of: Data([0x50, 0x4B, 0x06, 0x07])) == nil
            else { throw DeepSeekZipError.invalidDirectory }
            let scanned = scanLocalFileHeaders(from: data)
            guard !scanned.isEmpty, scanned.count < Int(UInt16.max) else {
                throw (probe.kind == .zip || probe.kind == .zipWithPreamble)
                    ? DeepSeekZipError.truncatedOrCorruptZip
                    : DeepSeekZipError.invalidArchive
            }
            rawEntries = scanned
            salvagedFromTruncated = true
        }
        let entries = normalizeBackupRootPrefix(rawEntries)
        let requireComplete = usesZip64 || rawEntries.count >= Int(UInt16.max)
        let manifest = entries.filter { $0.path == "manifest.json" }
        var isV3 = false
        if !manifest.isEmpty {
            if manifest.count == 1, let first = manifest.first,
               let mData = try? extractEntry(first, from: data),
               let object = try? JSONSerialization.jsonObject(with: mData) as? [String: Any] {
                if let version = object["export_format_version"] {
                    if (version as? Int) == 3 {
                        isV3 = true
                    } else if !salvagedFromTruncated {
                        throw DeepSeekZipError.invalidArchive
                    }
                } else if (object["format_version"] as? Int) != 2 && !salvagedFromTruncated {
                    throw DeepSeekZipError.invalidArchive
                }
            } else if !salvagedFromTruncated {
                throw DeepSeekZipError.invalidArchive
            }
        }
        // Only referenced files require random access. Indexing every session path
        // as well would duplicate the entire directory on a 300,000-session backup.
        var entriesByNFCPath: [String: ZipEntry] = [:]
        var remainingBytes = ArchiveAttachments.totalLimit
        for entry in entries where entry.path.contains("_files/") && !entry.path.hasSuffix("/") {
            let path = entry.path.precomposedStringWithCanonicalMapping
            guard entry.uncompressedSize >= 0, entry.uncompressedSize <= maxSingleEntryUncompressedBytes,
                  entry.uncompressedSize <= remainingBytes else { throw DeepSeekZipError.archiveTooLarge }
            remainingBytes -= entry.uncompressedSize
            guard entriesByNFCPath.updateValue(entry, forKey: path) == nil
            else { throw DeepSeekZipError.incompleteBackup }
        }

        let staging = archive.images
        let dates = ArchiveDateParser()
        var sessions: [ChatSession] = []
        sessions.reserveCapacity(min(entries.count, 300_000))
        let progressInterval = max(10, entries.count / 300)
        var imageCount = 0
        var skippedCorruptSessions = 0
        var recoveredLeniently = false

        for entry in entries {
            let path = entry.path
            if isIgnoredArchiveJunk(path) || path.hasSuffix("/") {
                continue
            }
            let lower = path.lowercased()
            if lower.hasPrefix("chat_sessions/") && lower.hasSuffix(".json") && !lower.contains("_files/") {
                try Task.checkCancellation()
                guard entry.uncompressedSize <= maxSingleEntryUncompressedBytes,
                      entry.compressedSize <= maxSingleEntryUncompressedBytes
                else { throw DeepSeekZipError.archiveTooLarge }
                var extractedInSession = 0
                let parsed: ChatSession? = try autoreleasepool {
                    guard let entryData = try? extractEntry(entry, from: data) else { return nil }
                    let strict = isV3 && !salvagedFromTruncated
                    var record = try parseSessionFile(
                        entryData, path: path, zipData: data, entriesByPath: entriesByNFCPath,
                        staging: staging, dates: dates, strict: strict, extractedImagesCount: &extractedInSession
                    )
                    if record == nil, strict, !requireComplete {
                        // Retain compatibility with older small backups lacking optional tree fields.
                        recoveredLeniently = true
                        record = try parseSessionFile(
                            entryData, path: path, zipData: data, entriesByPath: entriesByNFCPath,
                            staging: staging, dates: dates, strict: false, extractedImagesCount: &extractedInSession
                        )
                    }
                    guard let record else { return nil }
                    return try archive.append(record)
                }
                if let session = parsed {
                    sessions.append(session)
                    imageCount += extractedInSession
                    if sessions.count.isMultiple(of: progressInterval) {
                        onProgress?(sessions.count, imageCount)
                    }
                } else if requireComplete {
                    throw DeepSeekZipError.incompleteBackup
                } else {
                    skippedCorruptSessions += 1
                }
            } else if (!isV3 || salvagedFromTruncated) && (lower == "conversations.json" || lower.hasSuffix("/conversations.json")) {
                let records = parseLegacyConversations(try extractEntry(entry, from: data), dates: dates)
                guard !records.isEmpty else { throw DeepSeekZipError.incompleteBackup }
                for session in records {
                    sessions.append(try archive.append(session))
                }
                onProgress?(sessions.count, imageCount)
            }
        }
        let count = sessions.count
        guard count > 0 else {
            if skippedCorruptSessions > 0 { throw DeepSeekZipError.incompleteBackup }
            throw DeepSeekZipError.noSessionsFound
        }
        onProgress?(count, imageCount)

        if skippedCorruptSessions > 0 || salvagedFromTruncated || recoveredLeniently {
            let skipped = skippedCorruptSessions
            let truncated = salvagedFromTruncated
            archive.recoveryNote = truncated ? "备份尾部缺失" :
                (skipped > 0 ? "跳过 \(skipped) 个损坏会话" : "部分会话结构异常")
            Task { @MainActor in
                AppLogStore.shared.record(.warn, source: "zipImport",
                    message: "Recovered \(count) sessions (skippedCorrupt=\(skipped), salvagedTruncated=\(truncated))")
            }
        }
        return sessions
    }

    // MARK: - Minimal Central Directory ZIP Reader (Store=0, Deflate=8)

    private static let gb18030Encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
    )

    /// 按 UTF-8 -> GB18030 -> ISO-Latin-1 顺序解码 ZIP 条目原始文件名并将反斜杠统一归一化为 `/`。
    private static func decodeZipFileName(_ raw: Data) -> String {
        let decoded = String(data: raw, encoding: .utf8)
            ?? String(data: raw, encoding: gb18030Encoding)
            ?? String(data: raw, encoding: .isoLatin1)
            ?? ""
        return decoded.replacingOccurrences(of: "\\", with: "/")
    }

    /// 遍历解析 ZIP / ZIP64 中央目录条目列表（兼容早期 Nuwa iOS 导出超过 65,535 条目时的模 65536 计数回绕特征）。
    private static func readCentralDirectory(
        from data: Data, bounds: ArchiveZipDirectory.Bounds? = nil
    ) throws -> [ZipEntry] {
        let directory = try bounds ?? ArchiveZipDirectory.bounds(data)
        var entries: [ZipEntry] = []
        entries.reserveCapacity(min(directory.count, 300_000))
        var cursor = directory.start
        while cursor < directory.end {
            guard cursor <= directory.end - 46, readUInt32(data, at: cursor) == 0x02014B50
            else { throw DeepSeekZipError.invalidDirectory }
            let nameStart = cursor + 46
            let nameEnd = nameStart + Int(readUInt16(data, at: cursor + 28))
            let extraEnd = nameEnd + Int(readUInt16(data, at: cursor + 30))
            let next = extraEnd + Int(readUInt16(data, at: cursor + 32))
            guard nameEnd > nameStart, next <= directory.end else { throw DeepSeekZipError.invalidDirectory }
            let sizes = try ArchiveZipDirectory.entrySizes(data, at: cursor, extra: nameEnd..<extraEnd)
            let local = sizes.localOffset
            guard local <= directory.start - 30, sizes.compressed <= directory.start - local - 30
            else { throw DeepSeekZipError.invalidDirectory }
            let rawName = data.subdata(in: nameStart..<nameEnd)
            entries.append(ZipEntry(
                path: decodeZipFileName(rawName), rawNameData: rawName,
                compressionMethod: readUInt16(data, at: cursor + 10),
                compressedSize: sizes.compressed, uncompressedSize: sizes.uncompressed,
                crc32: readUInt32(data, at: cursor + 16), localHeaderOffset: local
            ))
            cursor = next
        }
        // Only tolerate the exact modulo-65536 signature of old Nuwa iOS archives.
        // Every byte of the directory must already have parsed successfully.
        guard entries.count == directory.count || (
            !directory.zip64 && entries.count > Int(UInt16.max) && entries.count % 65_536 == directory.count
        ) else { throw DeepSeekZipError.invalidDirectory }
        return entries
    }

    /// Sequential local-header scanner (`0x04034B50`) used to salvage healthy sessions/images when a ZIP archive
    /// is truncated before its central directory (e.g. interrupted download or partial file transfer).
    private static func scanLocalFileHeaders(from data: Data) -> [ZipEntry] {
        let count = data.count
        var entries: [ZipEntry] = []
        var cursor = 0
        while cursor + 30 <= count {
            guard readUInt32(data, at: cursor) == 0x04034b50 else { break }
            let flags = readUInt16(data, at: cursor + 6)
            let method = readUInt16(data, at: cursor + 8)
            let crc32 = readUInt32(data, at: cursor + 14)
            let compSize = Int(readUInt32(data, at: cursor + 18))
            let uncompSize = Int(readUInt32(data, at: cursor + 22))
            let nameLen = Int(readUInt16(data, at: cursor + 26))
            let extraLen = Int(readUInt16(data, at: cursor + 28))
            let nameStart = cursor + 30
            let nameEnd = nameStart + nameLen
            let payloadStart = nameEnd + extraLen
            guard nameEnd <= count, payloadStart <= count, compSize >= 0 else { break }
            // Data-descriptor (bit 3) entries without known size cannot be skipped reliably when truncated
            if (flags & 0x0008) != 0 && compSize == 0 && uncompSize == 0 {
                break
            }
            let payloadEnd = payloadStart + compSize
            guard payloadEnd >= payloadStart, payloadEnd <= count else { break }
            let rawName = data.subdata(in: nameStart..<nameEnd)
            let name = decodeZipFileName(rawName)
            entries.append(
                ZipEntry(
                    path: name,
                    rawNameData: rawName,
                    compressionMethod: method,
                    compressedSize: compSize,
                    uncompressedSize: uncompSize,
                    crc32: crc32,
                    localHeaderOffset: cursor
                )
            )
            cursor = payloadEnd
            // Skip optional 12-byte or 16-byte data descriptor if present right after payload
            if (flags & 0x0008) != 0 {
                if cursor + 16 <= count && readUInt32(data, at: cursor) == 0x08074b50 {
                    cursor += 16
                } else if cursor + 12 <= count {
                    cursor += 12
                }
            }
        }
        return entries
    }

    /// Hard per-entry decompression ceiling preventing ZIP64 `0xFFFFFFFF` (4.29 GB) headers or zip bombs
    /// from causing instant Jetsam OOM crashes on 4GB devices.
    static var maxSingleEntryUncompressedBytes: Int {
        ChatMemoryBudget.isConstrainedDevice ? 160 * 1024 * 1024 : 320 * 1024 * 1024
    }

    /// 提取并校验单个 ZIP 条目的完整字节流：核对本地头签名、未加密标志、原始文件名字节一致性、单条目体积上限及解压后长度与 CRC32。
    private static func extractEntry(_ entry: ZipEntry, from data: Data) throws -> Data {
        let base = entry.localHeaderOffset
        guard base >= 0,
              entry.compressedSize >= 0,
              entry.uncompressedSize >= 0,
              entry.uncompressedSize <= maxSingleEntryUncompressedBytes,
              entry.compressedSize <= maxSingleEntryUncompressedBytes,
              base <= data.count - 30,
              readUInt32(data, at: base) == 0x04034b50,
              readUInt16(data, at: base + 6) & 1 == 0,
              readUInt16(data, at: base + 8) == entry.compressionMethod
        else {
            throw DeepSeekZipError.invalidArchive
        }
        let nameLen = Int(readUInt16(data, at: base + 26))
        let extraLen = Int(readUInt16(data, at: base + 28))
        let nameStart = base + 30
        let nameEnd = nameStart + nameLen
        guard nameEnd <= data.count, data.subdata(in: nameStart..<nameEnd) == entry.rawNameData
        else { throw DeepSeekZipError.invalidArchive }
        let payloadStart = base + 30 + nameLen + extraLen
        let payloadEnd = payloadStart + entry.compressedSize
        guard payloadStart >= 0, payloadEnd >= payloadStart, payloadEnd <= data.count else {
            throw DeepSeekZipError.invalidArchive
        }
        if entry.uncompressedSize == 0 {
            guard entry.crc32 == 0 else { throw DeepSeekZipError.invalidArchive }
            return Data()
        }

        let compressed = data.subdata(in: payloadStart..<payloadEnd)
        let decoded: Data
        switch entry.compressionMethod {
        case 0: decoded = compressed
        case 8: decoded = try inflateRawDeflate(compressed, expectedSize: max(entry.uncompressedSize, 4096))
        default: throw DeepSeekZipError.invalidArchive
        }
        guard decoded.count == entry.uncompressedSize,
              decoded.withUnsafeBytes({ bytes in
                  crc32_z(0, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
              }) == UInt(entry.crc32)
        else { throw DeepSeekZipError.invalidArchive }
        return decoded
    }

    /// Extracts a single named ZIP entry (e.g. `word/document.xml` from `.docx`) capped strictly
    /// at `maxBytes` decompressed bytes via streaming `compression_stream_process` so oversized/zip-bomb
    /// documents can never cause Jetsam OOM on 4GB devices.
    static func extractBoundedEntryResult(
        from data: Data,
        targetPathLowercased: String,
        maxBytes: Int = 512 * 1024
    ) -> (data: Data, complete: Bool)? {
        guard maxBytes > 0, data.count >= 30 else { return nil }
        let entries: [ZipEntry]
        if let parsed = try? readCentralDirectory(from: data), !parsed.isEmpty {
            entries = parsed
        } else {
            entries = scanLocalFileHeaders(from: data)
        }
        guard let entry = entries.first(where: {
            $0.path
                .replacingOccurrences(of: "\\", with: "/")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .lowercased() == targetPathLowercased
        }) else {
            return nil
        }
        let base = entry.localHeaderOffset
        guard base >= 0, base + 30 <= data.count, readUInt32(data, at: base) == 0x04034b50 else {
            return nil
        }
        let nameLen = Int(readUInt16(data, at: base + 26))
        let extraLen = Int(readUInt16(data, at: base + 28))
        let payloadStart = base + 30 + nameLen + extraLen
        let payloadEnd = entry.compressedSize > 0 ? min(data.count, payloadStart + entry.compressedSize) : data.count
        guard payloadStart >= 0, payloadEnd > payloadStart else { return nil }
        let compressed = data.subdata(in: payloadStart..<payloadEnd)
        if entry.compressionMethod == 0 {
            let complete = compressed.count <= maxBytes
            let out = complete ? compressed : Data(compressed.prefix(maxBytes))
            return out.isEmpty ? nil : (out, complete)
        }
        guard entry.compressionMethod == 8 else { return nil }

        // Streaming raw-deflate inflate strictly bounded at `maxBytes` (+1 probe byte to detect truncation).
        let probeLimit = maxBytes == Int.max ? Int.max : maxBytes + 1
        return compressed.withUnsafeBytes { srcBuf -> (data: Data, complete: Bool)? in
            guard let srcBase = srcBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
            defer { dummy.deallocate() }
            var stream = compression_stream(
                dst_ptr: dummy,
                dst_size: 0,
                src_ptr: srcBase,
                src_size: compressed.count,
                state: nil
            )
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                return nil
            }
            defer { compression_stream_destroy(&stream) }

            let chunkSize = min(32_768, probeLimit)
            let chunkBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
            defer { chunkBuf.deallocate() }

            var out = Data()
            out.reserveCapacity(min(maxBytes, max(4096, compressed.count * 4)))
            var reachedEnd = false
            while out.count < probeLimit {
                let remaining = probeLimit - out.count
                let stepCap = min(chunkSize, remaining)
                stream.dst_ptr = chunkBuf
                stream.dst_size = stepCap
                let status = compression_stream_process(&stream, 0)
                let produced = stepCap - stream.dst_size
                if produced > 0 {
                    out.append(chunkBuf, count: produced)
                }
                if status == COMPRESSION_STATUS_END {
                    reachedEnd = true
                    break
                }
                if status != COMPRESSION_STATUS_OK {
                    return out.isEmpty ? nil : (Data(out.prefix(maxBytes)), false)
                }
                if produced == 0 && stream.src_size == 0 {
                    break
                }
            }
            guard !out.isEmpty else { return nil }
            if out.count > maxBytes {
                return (Data(out.prefix(maxBytes)), false)
            }
            return (out, reachedEnd)
        }
    }

    /// 按指数扩容策略（上限 `maxSingleEntryUncompressedBytes`）在 `autoreleasepool` 中解压 Raw Deflate 数据块，防止伪造超大 `expectedSize` 一次性预分配数百 MB 缓冲区。
    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) throws -> Data {
        let hardLimit = maxSingleEntryUncompressedBytes
        guard expectedSize > 0, expectedSize <= hardLimit, !compressed.isEmpty else {
            throw DeepSeekZipError.invalidArchive
        }
        // Cap initial buffer to a reasonable multiple of compressed.count so corrupt headers can't pre-allocate hundreds of MB.
        let safeInitial = min(hardLimit, max(4096, min(expectedSize + 1024, max(compressed.count * 8 + 4096, 64 * 1024))))
        var capacity = safeInitial
        for _ in 0..<8 {
            let attemptResult: Data? = autoreleasepool {
                var output = Data(count: capacity)
                let decodedSize = output.withUnsafeMutableBytes { dstPtr in
                    compressed.withUnsafeBytes { srcPtr -> Int in
                        guard let dst = dstPtr.bindMemory(to: UInt8.self).baseAddress,
                              let src = srcPtr.bindMemory(to: UInt8.self).baseAddress
                        else { return 0 }
                        return compression_decode_buffer(
                            dst,
                            capacity,
                            src,
                            compressed.count,
                            nil,
                            COMPRESSION_ZLIB
                        )
                    }
                }
                if decodedSize > 0 && decodedSize < capacity {
                    output.count = decodedSize
                    return output
                }
                return nil
            }
            if let decoded = attemptResult {
                return decoded
            }
            if capacity >= hardLimit {
                break
            }
            capacity = min(hardLimit, max(capacity * 2, min(expectedSize + 1024, hardLimit)))
        }
        throw DeepSeekZipError.invalidArchive
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    // MARK: - V2 DeepSeek Session Parser (Full Branching Tree + All Fragments + Images)

    /// One parser belongs to one synchronous import. Keep the exact ISO spelling
    /// as the key, including the offset and fractional seconds. A bounded set is
    /// enough for repeated timestamps within a page of an Android backup.
    final class ArchiveDateParser {
        static let capacity = 128
        private let fractional = ISO8601DateFormatter()
        private let seconds = ISO8601DateFormatter()
        private var recent: [String: Date] = [:]
        var cachedDateCount: Int { recent.count }

        init() {
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            seconds.formatOptions = [.withInternetDateTime]
        }

        func parse(_ raw: String?) -> Date {
            guard let raw else { return Date() }
            let cacheable = raw.utf8.count <= 64
            if cacheable, let cached = recent[raw] { return cached }
            guard let date = fractional.date(from: raw) ?? seconds.date(from: raw) else {
                // Preserve the original current-time fallback for each invalid value.
                return Date()
            }
            if cacheable {
                if recent.count >= Self.capacity { recent.removeAll(keepingCapacity: true) }
                recent[raw] = date
            }
            return date
        }
    }

    private static func isWebUrl(_ value: String?) -> Bool {
        guard let value, let url = URL(string: value), let scheme = url.scheme?.lowercased() else {
            return false
        }
        return scheme == "http" || scheme == "https"
    }

    private static func detectImageMime(_ data: Data) -> String {
        guard data.count >= 12 else { return "" }
        let b = [UInt8](data.prefix(12))
        if b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF { return "image/jpeg" }
        if b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return "image/png" }
        let ascii = String(bytes: b, encoding: .ascii) ?? ""
        if ascii.hasPrefix("GIF87a") || ascii.hasPrefix("GIF89a") { return "image/gif" }
        if ascii.hasPrefix("RIFF") && ascii.dropFirst(8).hasPrefix("WEBP") { return "image/webp" }
        if b[0] == 0x42 && b[1] == 0x4D { return "image/bmp" }
        if (b[0] == 0x49 && b[1] == 0x49 && b[2] == 0x2A && b[3] == 0x00)
            || (b[0] == 0x4D && b[1] == 0x4D && b[2] == 0x00 && b[3] == 0x2A) {
            return "image/tiff"
        }
        return ""
    }

    private struct ImportedFile {
        let localFileName: String
        let mimeType: String
        let size: Int
        let isImage: Bool
    }

    /// 从归档中提取会话引用的附件文件，按内容 SHA-256 哈希命名去重写入暂存 `images/` 目录（若正式目录或暂存区已存在同哈希文件则严格校验字节完全相等以防哈希截断或损坏污染）。
    private static func saveExtractedFile(
        fileName: String, isImage: Bool, path: String, zipData: Data,
        entriesByPath: [String: ZipEntry], staging: URL
    ) throws -> ImportedFile {
        guard let entry = entriesByPath[path] else { throw DeepSeekZipError.incompleteBackup }
        let bytes = try extractEntry(entry, from: zipData)
        guard !bytes.isEmpty else { throw DeepSeekZipError.incompleteBackup }
        let mime = isImage ? detectImageMime(bytes) : ""
        let ext: String
        switch mime {
        case "image/png": ext = "png"
        case "image/gif": ext = "gif"
        case "image/webp": ext = "webp"
        case "image/jpeg": ext = "jpg"
        default:
            let original = AttachmentStore.fileExtension(of: fileName)
            ext = original.range(of: #"^[A-Za-z0-9]{1,10}$"#, options: .regularExpression) != nil
                ? original.lowercased() : (isImage ? "jpg" : "bin")
        }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let localName = "\(digest).\(ext)"
        let localURL = AttachmentStore.filesDirectory.appendingPathComponent(localName)
        let stagedURL = staging.appendingPathComponent(localName)
        let manager = FileManager.default
        // Keep a staged copy even when the live digest currently exists. A
        // deletion can finish while the confirmation sheet is still open.
        for existing in [localURL, stagedURL] where manager.fileExists(atPath: existing.path) {
            guard try ArchiveAttachments.validateRegularFile(existing) == bytes.count,
                  try Data(contentsOf: existing, options: .mappedIfSafe) == bytes else {
                throw DeepSeekZipError.incompleteBackup
            }
        }
        if !manager.fileExists(atPath: stagedURL.path) {
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
            try bytes.write(to: stagedURL, options: [.atomic])
        }
        return ImportedFile(localFileName: localName,
                            mimeType: mime.isEmpty ? AttachmentStore.inferMimeType(fileName: fileName, isImage: isImage) : mime,
                            size: bytes.count, isImage: isImage)
    }

    private static func parseSessionFile(
        _ data: Data,
        path: String,
        zipData: Data,
        entriesByPath: [String: ZipEntry],
        staging: URL,
        dates: ArchiveDateParser,
        strict: Bool,
        extractedImagesCount: inout Int
    ) throws -> ChatSession? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return try parseSessionObject(
            obj, source: data, path: path, zipData: zipData, entriesByPath: entriesByPath,
            staging: staging, dates: dates, strict: strict, extractedImagesCount: &extractedImagesCount
        )
    }

    /// 解析单个 v3 会话 JSON 字典：按数字 `id` 升序重建父子分支树、还原全部工具/思考/文件片段、由 `current_message_id` 回溯标记激活分支路径，并调用 `ArchiveMemory.restore` 恢复压缩跨度。
    private static func parseSessionObject(
        _ obj: [String: Any],
        source data: Data,
        path: String,
        zipData: Data,
        entriesByPath: [String: ZipEntry],
        staging: URL,
        dates: ArchiveDateParser,
        strict: Bool,
        extractedImagesCount: inout Int
    ) throws -> ChatSession? {
        guard let rawMessages = obj["messages"] as? [[String: Any]] else { return nil }

        let title = (obj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let createdAt = dates.parse(obj["inserted_at"] as? String)
        let updatedAt = dates.parse(obj["updated_at"] as? String)
        let externalId = obj["id"] as? String
        let isPinned = (obj["pinned"] as? Bool) ?? false
        let pinnedAt: Date? = (obj["pinned_at"] as? String).map(dates.parse) ?? (isPinned ? updatedAt : nil)
        if strict, let externalId, !externalId.isEmpty {
            guard !externalId.contains("/") else { return nil }
            if path != "chat_sessions/\(externalId).json" {
                let trimmed = externalId.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.isEmpty || path == "chat_sessions/\(trimmed).json" else { return nil }
            }
        }
        guard let filePrefix = ArchiveAttachments.prefix(forSessionPath: path) else {
            throw DeepSeekZipError.incompleteBackup
        }
        var importedFiles: [String: ImportedFile] = [:]

        // Sort ascending by numeric id so parent_id always appears before child (1:1 toLocal.ts buildTree)
        let sortedRaw = rawMessages.sorted { ($0["id"] as? Int ?? 0) < ($1["id"] as? Int ?? 0) }
        var indexByNumId = [Int: Int](minimumCapacity: sortedRaw.count)
        var messages: [ChatMessage] = []
        var parentIndices: [Int?] = []
        messages.reserveCapacity(sortedRaw.count)
        parentIndices.reserveCapacity(sortedRaw.count)
        var lastTimestamp: (raw: String, date: Date)?
        var hasSiblings = false

        for raw in sortedRaw {
            guard let numId = raw["id"] as? Int else {
                if strict { return nil }
                continue
            }
            let localId = UUID()
            let parentIndex = (raw["parent_id"] as? Int).flatMap { indexByNumId[$0] }
            let roleStr = (raw["role"] as? String ?? "").uppercased()
            if strict {
                guard numId >= 0, indexByNumId[numId] == nil, roleStr == "USER" || roleStr == "ASSISTANT"
                else { return nil }
                if let parentIndex {
                    guard (messages[parentIndex].role == .user) != (roleStr == "USER") else { return nil }
                } else {
                    // Character sessions can begin with an assistant greeting.
                    guard raw["parent_id"] is NSNull, roleStr == "USER" || messages.isEmpty else { return nil }
                }
            }
            let parentUUID = parentIndex.map { messages[$0].id }
            let insertedAt: Date
            if let rawDate = raw["inserted_at"] as? String {
                if let lastTimestamp, lastTimestamp.raw == rawDate {
                    insertedAt = lastTimestamp.date
                } else {
                    insertedAt = dates.parse(rawDate)
                    lastTimestamp = (rawDate, insertedAt)
                }
            } else {
                insertedAt = Date()
            }
            let fragments = raw["fragments"] as? [[String: Any]] ?? []

            var built: ChatMessage
            if roleStr == "USER" {
                var contentParts: [String] = []
                var files: [FileAttachment] = []
                for frag in fragments {
                    let type = (frag["type"] as? String ?? "").uppercased()
                    if type == "REQUEST", let text = frag["content"] as? String, !text.isEmpty {
                        contentParts.append(text)
                    } else if type == "FILE", let rawFiles = frag["files"] as? [[String: Any]] {
                        for rf in rawFiles {
                            let fid = (rf["id"] as? String) ?? UUID().uuidString
                            let fname = (rf["file_name"] as? String) ?? "file"
                            let fsize = max(0, (rf["file_size"] as? Int) ?? 0)
                            let isImg = ArchiveMemory.boolean(rf["is_image"]) ?? AttachmentStore.isImageName(fname)
                            var saved: ImportedFile?
                            if let rawPath = rf["export_path"] as? String, !rawPath.isEmpty {
                                guard let pathKey = ArchiveAttachments.normalizedPath(rawPath, prefix: filePrefix),
                                      externalId.map({ "chat_sessions/\($0.trimmingCharacters(in: .whitespacesAndNewlines))_files/" == filePrefix }) ?? true
                                else { throw DeepSeekZipError.incompleteBackup }
                                let copy = try importedFiles[pathKey] ?? saveExtractedFile(
                                    fileName: fname, isImage: isImg, path: pathKey, zipData: zipData,
                                    entriesByPath: entriesByPath, staging: staging
                                )
                                guard copy.isImage == isImg, isImg || fsize == 0 || fsize == copy.size else {
                                    throw DeepSeekZipError.incompleteBackup
                                }
                                importedFiles[pathKey] = copy
                                saved = copy
                            } else if let value = rf["export_path"], !(value is NSNull), !(value is String) {
                                throw DeepSeekZipError.incompleteBackup
                            }
                            files.append(
                                FileAttachment(
                                    id: fid,
                                    serverId: nil,
                                    name: fname,
                                    size: saved?.size ?? fsize,
                                    isImage: isImg,
                                    mimeType: saved?.mimeType ?? "",
                                    localFileName: saved?.localFileName,
                                    excludeFromMemory: ArchiveMemory.boolean(rf["nuwa_exclude_from_memory"]) == true ? true : nil
                                )
                            )
                        }
                    }
                }
                built = ChatMessage(
                    id: localId,
                    parentId: parentUUID,
                    role: .user,
                    content: contentParts.joined(),
                    files: files,
                    status: .done,
                    createdAt: insertedAt
                )
            } else {
                let rawStatus = (raw["status"] as? String ?? "FINISHED").uppercased()
                let refused = rawStatus == "CONTENT_FILTER"
                let status: ReplyStatus
                switch rawStatus {
                case "FAILED", "CONTEXT_LENGTH_EXCEEDED", "TIMEOUT": status = .error
                case "INCOMPLETE", "WIP": status = .stopped
                default: status = .done
                }

                let hasDeepSearch = fragments.contains {
                    let t = ($0["type"] as? String ?? "").uppercased()
                    return t == "TOOL_OPEN" || t == "TOOL_FIND"
                }
                let searchKind = hasDeepSearch ? "deep_search" : "search"

                var blocks: [ReplyBlock] = []
                var textParts: [String] = []
                var thinkParts: [String] = []
                var elapsedTotal: Double?

                for (fIdx, frag) in fragments.enumerated() {
                    let type = (frag["type"] as? String ?? "").uppercased()
                    let toolId = "history-\(numId)-\(fIdx)"
                    switch type {
                    case "RESPONSE", "TEMPLATE_RESPONSE":
                        let text = frag["content"] as? String ?? ""
                        let isTemplate = type == "TEMPLATE_RESPONSE"
                        if !text.isEmpty && (!refused || isTemplate) {
                            textParts.append(text)
                            blocks.append(.text(id: UUID(), text: text, citations: [], isTemplate: isTemplate))
                        }

                    case "THINK":
                        let text = frag["content"] as? String ?? ""
                        if !text.isEmpty && !refused {
                            let secs = frag["elapsed_secs"] as? Double
                            if let secs { elapsedTotal = secs }
                            thinkParts.append(text)
                            blocks.append(.thinking(id: UUID(), text: text, signature: nil, startedAt: nil, endedAt: nil, elapsedSeconds: secs))
                        }

                    case "TOOL_SEARCH":
                        let queries = frag["queries"] as? [String] ?? []
                        let provider = (frag["nuwa_search_provider"] as? String).flatMap(WebSearchProvider.init(rawValue:))
                            .flatMap { $0 == .native ? nil : $0 }
                        let fragStatus = (frag["status"] as? String ?? "FINISHED").uppercased()
                        blocks.append(
                            .serverToolUse(
                                id: UUID(),
                                info: ServerToolUseInfo(
                                    id: toolId,
                                    name: provider.map { "nuwa_search_\($0.rawValue)" } ?? "deepseek_web_search",
                                    kind: searchKind,
                                    action: "search",
                                    queries: queries,
                                    url: nil,
                                    pattern: nil
                                )
                            )
                        )
                        if fragStatus != "WIP" {
                            if fragStatus == "FAILED" {
                                blocks.append(.webSearchResult(id: UUID(), toolUseId: toolId, kind: searchKind, items: [], errorCode: "unavailable"))
                            } else {
                                let rawResults = frag["results"] as? [[String: Any]] ?? []
                                let items: [WebSearchResultItem] = rawResults.compactMap { r in
                                    guard let url = r["url"] as? String, isWebUrl(url),
                                          let title = r["title"] as? String
                                    else { return nil }
                                    return WebSearchResultItem(
                                        url: url,
                                        title: title,
                                        snippet: r["snippet"] as? String,
                                        siteName: r["site_name"] as? String,
                                        siteIcon: (r["site_icon"] as? String).flatMap { isWebUrl($0) ? $0 : nil },
                                        pageAge: r["published_at"] as? String,
                                        searchProvider: provider
                                    )
                                }
                                blocks.append(.webSearchResult(id: UUID(), toolUseId: toolId, kind: searchKind, items: items, errorCode: nil))
                            }
                        }

                    case "TOOL_OPEN":
                        guard let url = frag["url"] as? String, isWebUrl(url) else { break }
                        let fragStatus = (frag["status"] as? String ?? "FINISHED").uppercased()
                        blocks.append(
                            .serverToolUse(
                                id: UUID(),
                                info: ServerToolUseInfo(
                                    id: toolId,
                                    name: "deepseek_web_search",
                                    kind: "deep_search",
                                    action: "open_page",
                                    queries: [],
                                    url: url,
                                    pattern: nil
                                )
                            )
                        )
                        if fragStatus != "WIP" {
                            let info = fragStatus == "FINISHED"
                                ? WebFetchResultInfo(url: url, title: frag["title"] as? String, publishedAt: frag["published_at"] as? String, errorCode: nil)
                                : WebFetchResultInfo(url: nil, title: nil, publishedAt: nil, errorCode: "unavailable")
                            blocks.append(.webFetchResult(id: UUID(), toolUseId: toolId, kind: "deep_search", result: info, signature: nil))
                        }

                    case "TOOL_FIND":
                        let pattern = frag["pattern"] as? String ?? ""
                        let fragStatus = (frag["status"] as? String ?? "FINISHED").uppercased()
                        blocks.append(
                            .serverToolUse(
                                id: UUID(),
                                info: ServerToolUseInfo(
                                    id: toolId,
                                    name: "deepseek_web_search",
                                    kind: "deep_search",
                                    action: "find_in_page",
                                    queries: [],
                                    url: "",
                                    pattern: pattern
                                )
                            )
                        )
                        if fragStatus != "WIP" {
                            let info = fragStatus == "FINISHED"
                                ? WebFetchResultInfo(url: "", title: nil, publishedAt: nil, errorCode: nil)
                                : WebFetchResultInfo(url: nil, title: nil, publishedAt: nil, errorCode: "unavailable")
                            blocks.append(.webFetchResult(id: UUID(), toolUseId: toolId, kind: "deep_search", result: info, signature: nil))
                        }

                    case "READ_LINK":
                        let rawResults = frag["results"] as? [[String: Any]] ?? []
                        for (rIdx, r) in rawResults.enumerated() {
                            let url = (r["url"] as? String).flatMap { isWebUrl($0) ? $0 : nil } ?? ""
                            let sig = (r["signature"] as? String) ?? ""
                            if url.isEmpty && sig.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                            let subId = "\(toolId)-\(rIdx)"
                            blocks.append(
                                .serverToolUse(
                                    id: UUID(),
                                    info: ServerToolUseInfo(
                                        id: subId,
                                        name: "deepseek_read_url",
                                        kind: "read_link",
                                        action: "read_link",
                                        queries: [],
                                        url: url,
                                        pattern: nil
                                    )
                                )
                            )
                            blocks.append(
                                .webFetchResult(
                                    id: UUID(),
                                    toolUseId: subId,
                                    kind: "read_link",
                                    result: WebFetchResultInfo(url: url, title: r["title"] as? String, publishedAt: nil, errorCode: nil),
                                    signature: sig.isEmpty ? nil : sig
                                )
                            )
                        }

                    default:
                        break
                    }
                }

                built = ChatMessage(
                    id: localId,
                    parentId: parentUUID,
                    role: .assistant,
                    content: textParts.joined(separator: "\n"),
                    reasoning: thinkParts.joined(separator: "\n"),
                    thinkingSeconds: elapsedTotal,
                    blocks: blocks,
                    status: status,
                    stopReason: refused ? "refusal" : nil,
                    thinkingEnabled: (raw["thinking_enabled"] as? Bool) ?? false,
                    searchEnabled: (raw["search_enabled"] as? Bool) ?? false,
                    prefixEnabled: false,
                    createdAt: insertedAt
                )
                if raw["nuwa_reply_edit"] != nil, built.canEditReply {
                    built.replyEdit = ReplyEdit.fromArchive(raw["nuwa_reply_edit"])
                }
            }

            if let pIdx = parentIndex {
                if messages[pIdx].selectedChildId != nil { hasSiblings = true }
                messages[pIdx].selectedChildId = localId
            } else if !messages.isEmpty {
                hasSiblings = true
            }
            indexByNumId[numId] = messages.count
            messages.append(built)
            parentIndices.append(parentIndex)
        }

        // Select the active path from current_message_id back to root (1:1 toLocal.ts)
        var rootId = messages.first(where: { $0.parentId == nil })?.id ?? messages.first?.id
        if let currentNum = obj["current_message_id"] as? Int, let curIdx = indexByNumId[currentNum] {
            messages[curIdx].selectedChildId = nil
            var cursorIdx = curIdx
            while let pIdx = parentIndices[cursorIdx] {
                messages[pIdx].selectedChildId = messages[cursorIdx].id
                cursorIdx = pIdx
            }
            rootId = messages[cursorIdx].id
        } else if strict && !messages.isEmpty {
            return nil
        }

        // Distinct wire statuses can share one local representation. Keep the
        // original source digest for ambiguous sibling replays.
        if strict && hasSiblings {
            messages[0].archiveEntryDigest = Data(SHA256.hash(data: data))
        }
        extractedImagesCount = importedFiles.values.filter(\.isImage).count
        let sessionId = archiveSessionID(externalId)
        var session = ChatSession(
            id: sessionId,
            title: title,
            rootMessageId: rootId,
            messages: messages,
            createdAt: createdAt,
            updatedAt: updatedAt,
            isPinned: isPinned,
            pinnedAt: pinnedAt
        )
        ArchiveMemory.restore(obj, into: &session, indices: indexByNumId)
        return session
    }

    /// 解析旧版 `conversations.json` 会话数组（当 JSON 数组尾部截断损坏时自动调用括号平衡扫描器抢救前面完整的会话对象）。
    private static func parseLegacyConversations(_ data: Data, dates: ArchiveDateParser) -> [ChatSession] {
        let list: [[String: Any]]
        if let parsed = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            list = parsed
        } else {
            list = salvageTruncatedJsonObjects(from: data)
            guard !list.isEmpty else { return [] }
        }
        return list.compactMap { conv in
            guard let session = LegacyConversation.convert(conv) else { return nil }
            var unused = 0
            return try? parseSessionObject(
                session, source: Data(), path: "chat_sessions/legacy.json",
                zipData: Data(), entriesByPath: [:], staging: FileManager.default.temporaryDirectory,
                dates: dates, strict: false, extractedImagesCount: &unused
            )
        }
    }

    /// Linear bracket-balanced scanner extracting complete top-level `{...}` JSON objects from a truncated array.
    private static func salvageTruncatedJsonObjects(from data: Data) -> [[String: Any]] {
        let bytes = [UInt8](data)
        let n = bytes.count
        var results: [[String: Any]] = []
        var inString = false
        var escaped = false
        var depth = 0
        var objStart = -1
        for i in 0..<n {
            let b = bytes[i]
            if inString {
                if escaped {
                    escaped = false
                } else if b == 0x5C { // '\\'
                    escaped = true
                } else if b == 0x22 { // '"'
                    inString = false
                }
                continue
            }
            if b == 0x22 {
                inString = true
            } else if b == 0x7B { // '{'
                if depth == 0 { objStart = i }
                depth += 1
            } else if b == 0x7D { // '}'
                if depth > 0 {
                    depth -= 1
                    if depth == 0 && objStart >= 0 {
                        let slice = Data(bytes[objStart...i])
                        if let obj = try? JSONSerialization.jsonObject(with: slice) as? [String: Any] {
                            results.append(obj)
                        }
                        objStart = -1
                    }
                }
            }
        }
        return results
    }

    /// Canonical cross-client ID for external archives. Never look up an old
    /// XOR-derived ID: different original IDs may have shared that same key.
    static func archiveSessionID(_ raw: String?) -> UUID {
        guard let raw else { return UUID() }
        if raw.utf8.count == 36, let id = UUID(uuidString: raw) { return id }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return UUID() }
        if trimmed.utf8.count == 36, let id = UUID(uuidString: trimmed) { return id }
        var input = Data("nuwa.archive.session/v1\0".utf8)
        input.append(contentsOf: trimmed.utf8)
        return archiveUUID(input)
    }

    /// This key only selects a candidate. ChatStore verifies its tree before
    /// coalescing. Byte ordering and domain agree with Android ArchiveSessionIdentity.
    static func archiveBranchID(_ session: ChatSession, attempt: Int) -> UUID {
        var input = Data("nuwa.archive.branch/v1\0\(session.id.uuidString.lowercased())\0\(attempt)\0".utf8)
        let signatures: [[UInt8]] = session.messages.map { message in
            let parts = message.blocks.compactMap { block -> String? in
                if case .text(_, let text, _, _) = block { return text }
                return nil
            }.joined(separator: "\n")
            let text = message.role == .user || parts.isEmpty ? message.content : parts
            var data = Data(message.role.rawValue.utf8)
            data.append(0)
            data.append(contentsOf: text.utf8)
            for file in message.files {
                data.append(contentsOf: "\0\(file.size):\(file.name)".utf8)
            }
            return Array(SHA256.hash(data: data))
        }
        for digest in signatures.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            input.append(contentsOf: digest)
        }
        return archiveUUID(input)
    }

    private static func archiveUUID(_ input: Data) -> UUID {
        var bytes = Array(SHA256.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return NSUUID(uuidBytes: bytes) as UUID
    }
}
