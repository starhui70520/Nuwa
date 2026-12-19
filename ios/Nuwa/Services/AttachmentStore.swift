/// 模块职责：管理本地聊天附件的持久化存储（`Application Support/Nuwa/files`）、上传前图片格式/分辨率流式归一化（HEIC 等转 JPEG 并限制 ≤4096px）、带并发上限与协程取消门控的内存缓存缩略图解码队列，以及供上下文压缩使用的本地文本/DOCX 有界摘要提取。
/// 调用链与依赖：被 `ChatStore`、`DraftStore`、`AIClient+AttachmentDelivery`、`ContextCompaction`、`IOS15Compatibility` 及消息附件视图调用；DOCX 解包复用 `DeepSeekZipImporter.extractBoundedEntry`，文本裁剪复用 `CompactionRules.excerpt`。
/// 核心约束与不变量：主线程严禁同步解码磁盘原图；缩略图解码通过限流 `OperationQueue`（4GB 设备最多 2 并发）+ `CancellableDecodeGate` 保证快速滑过数百张图片时不堆积线程且 `CheckedContinuation` 必被精确恢复一次；参与上下文压缩的附件读取必须遵守 `excludeFromMemory != true` 隐私标记并严格限制读取字节数。超限文本的头尾切片按 UTF-8 码点边界对齐，UTF-8 替换符过多时回退 GB18030 与 UTF-16，仍乱码则放弃该段。

import Foundation
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 本地聊天附件存储、ImageIO 无损/降采样归一化、异步可取消缩略图缓存及压缩文本提取服务。
enum AttachmentStore {
    static let maxSizeMB = 64
    static let maxFileBytes = maxSizeMB * 1024 * 1024
    static let maxUserDataSizeMB = 32
    static let maxCount = 50
    static let maxImageDimension = 4096

    private static let layoutRecognitionExts: Set<String> = ["pdf", "doc", "docx", "ppt", "pptx"]
    private static let imageExts: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "avif"]
    private static let supportedDocumentAndCodeExts: Set<String> = [
        // Documents & Office & E-books
        "pdf", "doc", "docx", "ppt", "pptx", "xls", "xlsx", "rtf", "epub", "csv", "tsv",
        // Images (HEIC/HEIF/BMP/TIFF/AVIF are normalized to JPEG before upload)
        "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "avif", "svg",
        // Text, Markdown, Config, Data
        "txt", "md", "markdown", "json", "jsonl", "json5", "jsonc", "xml", "yaml", "yml",
        "toml", "ini", "conf", "cfg", "env", "log", "html", "htm", "css", "scss", "less",
        "sass", "sql", "graphql", "gql", "proto", "plist", "xcconfig", "pbxproj", "tex", "bib",
        // Source Code
        "swift", "m", "mm", "h", "hh", "hpp", "hxx", "c", "cc", "cpp", "cxx", "cs", "csx",
        "java", "kt", "kts", "scala", "groovy", "gradle", "go", "rs", "py", "py3", "pyi",
        "rb", "php", "js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts", "vue", "svelte",
        "dart", "ets", "wxml", "wxss", "wxs", "sh", "bash", "zsh", "fish", "ps1", "bat", "cmd",
        "lua", "r", "pl", "pm", "ex", "exs", "erl", "hs", "clj", "cljs", "lisp", "el",
        "cmake", "dockerfile", "makefile", "diff", "patch", "asm", "s", "v", "sv", "vhd", "zig",
    ]
    private static let unsupportedBinaryExts: Set<String> = [
        "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "dmg", "iso", "pkg", "deb", "rpm",
        "exe", "dll", "so", "dylib", "a", "o", "bin", "class", "jar", "war", "apk", "ipa", "hap",
        "mp3", "wav", "m4a", "aac", "flac", "ogg", "mp4", "mov", "avi", "mkv", "webm", "wmv",
        "ttf", "otf", "woff", "woff2", "eot", "sqlite", "db", "psd", "ai", "sketch", "fig",
    ]

    /// 通过采样前 4KB 是否不含空字节且可解码为 UTF-8，启发式判定 ≤2 MiB 的未知文件是否为纯文本。
    static func isLikelyUTF8Text(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= 2 * 1024 * 1024 else { return false }
        let sample = data.prefix(4096)
        if sample.contains(0) { return false }
        return String(data: sample, encoding: .utf8) != nil
    }

    /// 判断从 ZIP 压缩包解出的单个子条目是否可作为聊天附件导入（过滤二进制音视频/嵌套压缩包，自动为无扩展名纯文本文件补齐 `.txt`）。
    static func normalizedChatFileForZipEntry(name: String, data: Data) -> (fileName: String, isImage: Bool)? {
        let ext = fileExtension(of: name)
        if !ext.isEmpty {
            if unsupportedBinaryExts.contains(ext) {
                return nil
            }
            if supportedDocumentAndCodeExts.contains(ext) {
                return (name, isImageName(name))
            }
            if isLikelyUTF8Text(data) {
                return (name, false)
            }
            return nil
        }
        // Extensionless UTF-8 text files (e.g., README, LICENSE, Makefile, Dockerfile)
        if isLikelyUTF8Text(data) {
            return ("\(name).txt", false)
        }
        return nil
    }

    private static let thumbnailCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = ChatMemoryBudget.isConstrainedDevice ? 40 : 120
        cache.totalCostLimit = (ChatMemoryBudget.isConstrainedDevice ? 8 : 32) * 1024 * 1024
        return cache
    }()

    /// Bounded, cancellable thumbnail decode queue so flinging past 500 distinct JPEGs never spawns
    /// unbounded concurrent ImageIO decode threads or transient bitmap memory spikes on 4GB devices.
    private static let thumbnailDecodeQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.rankchord.nuwa.thumbnailDecode"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = ChatMemoryBudget.isConstrainedDevice ? 2 : 4
        return queue
    }()

    /// 线程安全的单次恢复门控器：协调 Swift 结构化并发取消（`onCancel`）与 `OperationQueue` 队列取消，确保 `CheckedContinuation` 不泄漏且不重复恢复。
    private final class CancellableDecodeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<UIImage?, Never>?
        private var operation: Operation?
        private var completed = false
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            let flag = cancelled
            lock.unlock()
            return flag
        }

        func attach(continuation: CheckedContinuation<UIImage?, Never>, operation: Operation) {
            var shouldResumeNil = false
            lock.lock()
            if cancelled {
                completed = true
                shouldResumeNil = true
            } else {
                self.continuation = continuation
                self.operation = operation
            }
            lock.unlock()
            if shouldResumeNil {
                operation.cancel()
                continuation.resume(returning: nil)
            }
        }

        func cancel() {
            var cont: CheckedContinuation<UIImage?, Never>?
            var op: Operation?
            lock.lock()
            cancelled = true
            if !completed {
                completed = true
                cont = continuation
                continuation = nil
            }
            op = operation
            operation = nil
            lock.unlock()
            op?.cancel()
            cont?.resume(returning: nil)
        }

        func finish(_ image: UIImage?) {
            var cont: CheckedContinuation<UIImage?, Never>?
            lock.lock()
            if !completed {
                completed = true
                cont = continuation
                continuation = nil
            }
            operation = nil
            lock.unlock()
            cont?.resume(returning: image)
        }
    }

    /// 收到系统内存警告时取消所有排队中的缩略图解码任务并清空内存 `NSCache`。
    static func purgeThumbnailCache() {
        thumbnailDecodeQueue.cancelAllOperations()
        thumbnailCache.removeAllObjects()
    }

    /// 本地聊天附件持久化根目录（`Application Support/Nuwa/files`）。
    static var filesDirectory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Nuwa/files", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func fileExtension(of name: String) -> String {
        (name as NSString).pathExtension.lowercased()
    }

    static func isImageName(_ name: String) -> Bool {
        imageExts.contains(fileExtension(of: name))
    }

    static func isRegularChatFile(_ name: String) -> Bool {
        let ext = fileExtension(of: name)
        guard !imageExts.contains(ext), !unsupportedBinaryExts.contains(ext) else { return false }
        if let type = UTType(filenameExtension: ext),
           type.conforms(to: .movie) || type.conforms(to: .audio) || type.conforms(to: .image) { return false }
        return true
    }

    /// 根据文件名与图片标识推导 DeepSeek / OpenAI 文件上传接口的 `purpose` 字段（版式文档使用 `rich_layout_recognition`，其余非图文件使用 `user_data`）。
    static func uploadPurpose(fileName: String, isImage: Bool) -> String? {
        if isImage { return nil }
        return layoutRecognitionExts.contains(fileExtension(of: fileName))
            ? "rich_layout_recognition"
            : "user_data"
    }

    /// 安全解析附件在本地 `filesDirectory` 下的文件 URL（剥离目录前缀并拒绝 `.` / `..` 防路径穿越）。
    static func localURL(for attachment: FileAttachment) -> URL? {
        guard let rawName = attachment.localFileName else { return nil }
        let fileName = (rawName as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fileName.isEmpty, fileName != ".", fileName != ".." else { return nil }
        return filesDirectory.appendingPathComponent(fileName)
    }

    static func cachedThumbnail(for attachment: FileAttachment, maxPixels: Int) -> UIImage? {
        guard attachment.isImage, let rawName = attachment.localFileName else { return nil }
        let fileName = (rawName as NSString).lastPathComponent
        let key = "\(fileName)@\(maxPixels)" as NSString
        return thumbnailCache.object(forKey: key)
    }

    private static func loadThumbnail(for attachment: FileAttachment, maxPixels: Int) -> UIImage? {
        guard attachment.isImage, let rawName = attachment.localFileName else { return nil }
        let fileName = (rawName as NSString).lastPathComponent
        let key = "\(fileName)@\(maxPixels)" as NSString
        if let cached = thumbnailCache.object(forKey: key) {
            return cached
        }
        return autoreleasepool {
            guard let url = localURL(for: attachment),
                  let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceShouldCacheImmediately: true,
                      kCGImageSourceThumbnailMaxPixelSize: maxPixels
                  ] as CFDictionary)
            else { return nil }

            let thumb = UIImage(cgImage: image)
            thumbnailCache.setObject(thumb, forKey: key, cost: image.bytesPerRow * image.height)
            return thumb
        }
    }

    /// 异步加载指定最大像素边长的图片缩略图（命中缓存则同步返回，否则排入有界后台队列解码并支持任务取消即刻中止）。
    static func thumbnail(for attachment: FileAttachment, maxPixels: Int) async -> UIImage? {
        if let cached = cachedThumbnail(for: attachment, maxPixels: maxPixels) {
            return cached
        }
        if Task.isCancelled { return nil }
        let gate = CancellableDecodeGate()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let op = BlockOperation()
                op.addExecutionBlock { [weak op] in
                    guard let op, !op.isCancelled, !gate.isCancelled else {
                        gate.finish(nil)
                        return
                    }
                    let decoded = loadThumbnail(for: attachment, maxPixels: maxPixels)
                    gate.finish(decoded)
                }
                op.completionBlock = {
                    // Ensures continuation always resumes even if queue.cancelAllOperations() drops an unstarted op.
                    gate.finish(nil)
                }
                gate.attach(continuation: continuation, operation: op)
                if !gate.isCancelled {
                    thumbnailDecodeQueue.addOperation(op)
                }
            }
        } onCancel: {
            gate.cancel()
        }
    }

    /// Display-capped image for Lightbox preview so 48MP photos never allocate 192MB RGBA bitmaps on 4GB devices.
    static func loadLocalImage(for attachment: FileAttachment, maxPixels: Int? = nil) -> UIImage? {
        guard attachment.isImage, let url = localURL(for: attachment) else { return nil }
        let limit = maxPixels ?? (ChatMemoryBudget.isConstrainedDevice ? 2048 : 3072)
        return autoreleasepool {
            if let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
               let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                   kCGImageSourceCreateThumbnailFromImageAlways: true,
                   kCGImageSourceCreateThumbnailWithTransform: true,
                   kCGImageSourceShouldCacheImmediately: true,
                   kCGImageSourceThumbnailMaxPixelSize: limit
               ] as CFDictionary) {
                return UIImage(cgImage: cgImage)
            }
            return nil
        }
    }

    /// Sniffs actual file magic bytes for DeepSeek Messages API natively supported image formats
    /// (JPEG / PNG / GIF / WebP), matching Android `6ba574f` (`sniffApiSupportedImageMime`).
    static func sniffApiSupportedImageMime(_ data: Data) -> String? {
        guard data.count >= 4 else { return nil }
        let header = [UInt8](data.prefix(12))
        if header.count >= 3 && header[0] == 0xFF && header[1] == 0xD8 && header[2] == 0xFF {
            return "image/jpeg"
        }
        if header.count >= 8
            && header[0] == 0x89 && header[1] == 0x50 && header[2] == 0x4E && header[3] == 0x47
            && header[4] == 0x0D && header[5] == 0x0A && header[6] == 0x1A && header[7] == 0x0A {
            return "image/png"
        }
        if header.count >= 6 {
            let prefix6 = String(bytes: header.prefix(6), encoding: .ascii)
            if prefix6 == "GIF87a" || prefix6 == "GIF89a" {
                return "image/gif"
            }
        }
        if header.count >= 12 {
            let riff = String(bytes: header[0..<4], encoding: .ascii)
            let webp = String(bytes: header[8..<12], encoding: .ascii)
            if riff == "RIFF" && webp == "WEBP" {
                return "image/webp"
            }
        }
        return nil
    }

    /// Reads pixel dimensions from image headers without decoding the full bitmap.
    private static func imagePixelDimensions(_ data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawW = props[kCGImagePropertyPixelWidth] as? Int,
              let rawH = props[kCGImagePropertyPixelHeight] as? Int,
              rawW > 0, rawH > 0
        else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        if (5...8).contains(orientation) {
            return (rawH, rawW)
        }
        return (rawW, rawH)
    }

    /// Normalizes images before upload (matching Android v0.1.33):
    /// - Transcodes non-standard formats (HEIC/HEIF/AVIF/BMP/TIFF) to JPEG (0.92);
    /// - Proportionally downscales any image whose width or height exceeds 4096px (e.g. long screenshots)
    ///   via memory-safe `CGImageSourceCreateThumbnailAtIndex` so DeepSeek API never rejects with `too large to process`;
    /// - Leaves standard-format images within 4096px untouched and lossless.
    static func normalizeImageForUpload(data: Data, fileName: String) -> (data: Data, fileName: String, mimeType: String) {
        let supportedMime = sniffApiSupportedImageMime(data)
        let dims = imagePixelDimensions(data)
        let needsResize = dims.map { $0.width > maxImageDimension || $0.height > maxImageDimension } ?? false

        if let supportedMime, !needsResize {
            return (data, fileName, supportedMime)
        }

        let jpegName: String = {
            let stem = (fileName as NSString).deletingPathExtension
            return stem.isEmpty ? "\(fileName).jpg" : "\(stem).jpg"
        }()

        // Always transcode/downscale via ImageIO (`CGImageSource` + `CGImageDestination`) inside an
        // `autoreleasepool` — including ≤4096px HEIC/HEIF photos where `supportedMime == nil` —
        // so 12MP–48MP photos never fall through to `UIImage(data:)` full-bitmap RGBA decoding on 4GB devices.
        let targetMaxPixel = max(
            1,
            min(maxImageDimension, dims.map { max($0.width, $0.height) } ?? maxImageDimension)
        )
        if let transcoded: Data = autoreleasepool(invoking: {
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceShouldCacheImmediately: true,
                      kCGImageSourceThumbnailMaxPixelSize: targetMaxPixel
                  ] as CFDictionary)
            else { return nil }
            let outData = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(
                outData,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                return UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.90)
            }
            CGImageDestinationAddImage(
                dest,
                cgImage,
                [kCGImageDestinationLossyCompressionQuality: 0.90] as CFDictionary
            )
            guard CGImageDestinationFinalize(dest), outData.length > 0 else { return nil }
            return outData as Data
        }), !transcoded.isEmpty {
            return (transcoded, jpegName, "image/jpeg")
        }

        return (data, fileName, supportedMime ?? inferMimeType(fileName: fileName, isImage: true))
    }

    /// 将图片或文档原子写入本地 `filesDirectory`（图片写入前自动执行 `normalizeImageForUpload`），返回构建好的 `FileAttachment` 与最终落盘字节。
    static func saveLocally(data: Data, originalName: String, isImage: Bool) throws -> (FileAttachment, Data) {
        var finalData = data
        var finalName = originalName
        var mimeType = inferMimeType(fileName: originalName, isImage: isImage)

        if isImage {
            let normalized = normalizeImageForUpload(data: data, fileName: originalName)
            finalData = normalized.data
            finalName = normalized.fileName
            mimeType = normalized.mimeType
        }

        let id = UUID().uuidString
        let ext = fileExtension(of: finalName)
        let localFileName = ext.isEmpty ? id : "\(id).\(ext)"
        let targetURL = filesDirectory.appendingPathComponent(localFileName)
        try finalData.write(to: targetURL, options: [.atomic])

        let attachment = FileAttachment(
            id: id,
            serverId: nil,
            name: finalName,
            size: finalData.count,
            isImage: isImage,
            mimeType: mimeType,
            localFileName: localFileName
        )
        return (attachment, finalData)
    }

    static func inferMimeType(fileName: String, isImage: Bool) -> String {
        let ext = fileExtension(of: fileName)
        if let utType = UTType(filenameExtension: ext), let mime = utType.preferredMIMEType {
            return mime
        }
        return isImage ? "image/jpeg" : "application/octet-stream"
    }

    static func formatByteSize(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        return String(format: "%.1f MB", kb / 1024.0)
    }

    static let maxCompactionExtractChars = 6_000
    static let maxRuleOriginalChars = 16_000
    private static let maxDocxXmlBytes = 512 * 1024
    private static let maxRuleDocxXmlBytes = 2 * 1024 * 1024

    struct ExtractedDocumentText: Equatable, Sendable {
        let text: String
        let complete: Bool
    }

    private static let compactionPlainTextExts: Set<String> = [
        "txt", "md", "markdown", "mkd", "csv", "tsv", "json", "json5", "jsonl", "yaml", "yml",
        "toml", "ini", "cfg", "conf", "env", "log", "xml", "html", "htm", "css", "scss", "less",
        "js", "jsx", "mjs", "cjs", "ts", "tsx", "py", "java", "kt", "swift", "c", "cpp", "h",
        "hpp", "cs", "go", "rs", "rb", "php", "sh", "sql", "tex", "rst", "adoc", "org", "srt", "vtt"
    ]

    /// Reads bounded plain text from a local attachment for context compaction summarization.
    /// Supports plain-text files (via bounded `FileHandle`, never full multi-MB load) and `.docx`.
    static func readTextForCompaction(
        for attachment: FileAttachment,
        maxChars: Int = maxCompactionExtractChars
    ) -> String? {
        readTextWithCompleteness(for: attachment, maxChars: maxChars, maxDocxXmlBytes: maxDocxXmlBytes)?.text
    }

    /// 读取用于规则原文顶部锚定的本地文档正文（纯文本与 `.docx` 均按 `16,000` 字上限读取），并在任何字节或字符截断时返回 `complete: false`。
    static func readRuleOriginal(
        for attachment: FileAttachment,
        maxChars: Int = maxRuleOriginalChars
    ) -> ExtractedDocumentText? {
        readTextWithCompleteness(for: attachment, maxChars: maxChars, maxDocxXmlBytes: maxRuleDocxXmlBytes)
    }

    /// 仅在确认全文完整未截断时返回规则原文；发生任何截断、缺失或标记 `excludeFromMemory` 时返回 `nil`，迫使投影回退为原实体附件。
    static func readCompleteRuleOriginal(
        for attachment: FileAttachment,
        maxChars: Int = maxRuleOriginalChars
    ) -> String? {
        guard let extracted = readRuleOriginal(for: attachment, maxChars: maxChars),
              extracted.complete else {
            return nil
        }
        return extracted.text
    }

    private static func readTextWithCompleteness(
        for attachment: FileAttachment,
        maxChars: Int,
        maxDocxXmlBytes: Int
    ) -> ExtractedDocumentText? {
        guard !attachment.isImage, attachment.excludeFromMemory != true,
              maxChars > 0, let url = localURL(for: attachment) else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSizeNum = attrs[.size] as? NSNumber else { return nil }
        let fileSize = fileSizeNum.intValue
        guard fileSize > 0 else { return nil }
        let ext = fileExtension(of: attachment.name)
        if ext == "docx" {
            // Cap raw .docx load to 12MB to prevent OOM on giant media-heavy Word files
            guard fileSize <= 12 * 1024 * 1024,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return extractDocxPlainTextWithCompleteness(from: data, maxChars: maxChars, maxXmlBytes: maxDocxXmlBytes)
        }
        let byteCap = min(64 * 1024, max(4_096, maxChars * 4))
        let isKnownText = !ext.isEmpty && compactionPlainTextExts.contains(ext)
        if !isKnownText && fileSize > byteCap { return nil }
        // 已声明文本且在工作上限内时整文件按同一编码解码，GB18030/UTF-16 不从头尾中段猜测字符边界，避免尾片错位乱码。
        if fileSize <= legacyWholeDecodeLimit {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let decoded = decodeWholeCompactionText(data, allowLegacy: isKnownText) else { return nil }
            let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let complete = trimmed.count <= maxChars
            let text = complete ? trimmed : CompactionRules.excerpt(trimmed, limit: maxChars)
            return ExtractedDocumentText(text: text, complete: complete)
        }
        // 超大 UTF-8 文本仍采用有界头尾双窗口读取，避免整文件解码占用数倍内存；不支持的超大旧编码安全返回 nil，绝不输出乱码。
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let probeLen = min(fileSize, 4_096)
        guard let probe = try? handle.read(upToCount: probeLen), !probe.isEmpty else { return nil }
        if probe.contains(0) { return nil }
        let headLen = (byteCap * 7) / 10
        let tailLen = byteCap - headLen
        var headData = probe
        if headLen > probe.count, let more = try? handle.read(upToCount: headLen - probe.count) {
            headData.append(more)
        } else if headLen < probe.count {
            headData = probe.prefix(headLen)
        }
        try? handle.seek(toOffset: UInt64(max(0, fileSize - tailLen)))
        let tailData = (try? handle.read(upToCount: tailLen)) ?? Data()
        let alignedHead = alignedCompactionSlice(headData, dropLeadingContinuation: false)
        let alignedTail = alignedCompactionSlice(tailData, dropLeadingContinuation: true)
        guard let headStr = String(data: alignedHead, encoding: .utf8),
              let tailStr = String(data: alignedTail, encoding: .utf8),
              compactionDecodedTextIsUsable(headStr), compactionDecodedTextIsUsable(tailStr) else { return nil }
        let rawText = "\(headStr)\n...[中间内容已省略，原文件共 \(formatByteSize(fileSize))]...\n\(tailStr)"
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return ExtractedDocumentText(text: CompactionRules.excerpt(trimmed, limit: maxChars), complete: false)
    }

    /// 把头尾字节切到完整 UTF-8 序列上。尾部丢掉起始续字节，两端都丢掉末尾残缺序列。
    static func alignedCompactionSlice(_ data: Data, dropLeadingContinuation: Bool) -> Data {
        var bytes = [UInt8](data)
        if dropLeadingContinuation {
            while let first = bytes.first, (0x80...0xBF).contains(first) {
                bytes.removeFirst()
            }
        }
        var index = 0
        while index < bytes.count {
            let lead = bytes[index]
            let width: Int
            if lead < 0x80 {
                width = 1
            } else if lead & 0xE0 == 0xC0 {
                width = 2
            } else if lead & 0xF0 == 0xE0 {
                width = 3
            } else if lead & 0xF8 == 0xF0 {
                width = 4
            } else {
                bytes.removeSubrange(index...)
                break
            }
            if index + width > bytes.count {
                bytes.removeSubrange(index...)
                break
            }
            index += width
        }
        return Data(bytes)
    }

    private static let gb18030Encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
    )
    /// 旧编码整文件有界解码上限：16 MiB 文本足以覆盖规则文档，同时避免无界读入；MIME 仍是普通 UTF-8 有界切片。
    private static let legacyWholeDecodeLimit = 16 * 1024 * 1024

    /// 识别 UTF-16 字节序：BOM 优先；无 BOM 时根据 ASCII 文本每隔一字节为零的密度判定小端/大端（纯随机二进制不会通过后续控制符校验）。
    private static func utf16EncodingHint(_ data: Data) -> String.Encoding? {
        guard data.count >= 2 else { return nil }
        let prefix = [UInt8](data.prefix(2))
        if prefix[0] == 0xFF && prefix[1] == 0xFE { return .utf16 }
        if prefix[0] == 0xFE && prefix[1] == 0xFF { return .utf16 }
        let sample = [UInt8](data.prefix(min(data.count, 4_096)))
        guard sample.count >= 4 else { return nil }
        var evenZeros = 0
        var oddZeros = 0
        for (index, byte) in sample.enumerated() where byte == 0 {
            if index % 2 == 0 { evenZeros += 1 } else { oddZeros += 1 }
        }
        let dense = max(evenZeros, oddZeros) * 8 >= sample.count
        guard dense, evenZeros != oddZeros else { return nil }
        return oddZeros > evenZeros ? .utf16LittleEndian : .utf16BigEndian
    }

    /// 解码结果必须非空、无替换符且不含 NUL/非文本控制符，防止二进制字节被旧编码回退误当成可读正文。
    private static func compactionDecodedTextIsUsable(_ text: String) -> Bool {
        guard !text.isEmpty, !compactionTextLooksGarbled(text) else { return false }
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value == 0xFFFD { return false }
            if value < 0x20 && value != 0x09 && value != 0x0A && value != 0x0D { return false }
            if value >= 0x7F && value <= 0x9F { return false }
        }
        return true
    }

    /// 对已完整读入的有界文本按同一编码解码：严格 UTF-8 优先；已知文本类型才回退 GB18030/UTF-16，避免修改二进制被误认成正文。
    private static func decodeWholeCompactionText(_ data: Data, allowLegacy: Bool) -> String? {
        guard !data.isEmpty else { return nil }
        let bomOnly = CharacterSet(charactersIn: "\u{FEFF}")
        if allowLegacy, let encoding = utf16EncodingHint(data),
           let decoded = String(data: data, encoding: encoding) {
            let text = decoded.trimmingCharacters(in: bomOnly)
            if compactionDecodedTextIsUsable(text) { return text }
        }
        if let decoded = String(data: data, encoding: .utf8) {
            let text = decoded.trimmingCharacters(in: bomOnly)
            if compactionDecodedTextIsUsable(text) { return text }
        }
        guard allowLegacy else { return nil }
        if let decoded = String(data: data, encoding: gb18030Encoding) {
            let text = decoded.trimmingCharacters(in: bomOnly)
            if compactionDecodedTextIsUsable(text) { return text }
        }
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
            if let decoded = String(data: data, encoding: encoding) {
                let text = decoded.trimmingCharacters(in: bomOnly)
                if compactionDecodedTextIsUsable(text) { return text }
            }
        }
        return nil
    }

    private static func compactionTextLooksGarbled(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count >= 8 else { return false }
        let broken = scalars.reduce(into: 0) { count, scalar in
            if scalar.value == 0xFFFD { count += 1 }
        }
        return broken * 5 > scalars.count
    }

    /// 从 `.docx` 字节流中有界提取 `word/document.xml`（上限 512KB）并解析出纯文本段落摘要。
    static func extractDocxPlainText(from data: Data, maxChars: Int = maxCompactionExtractChars) -> String? {
        extractDocxPlainTextWithCompleteness(from: data, maxChars: maxChars, maxXmlBytes: maxDocxXmlBytes)?.text
    }

    /// 从 `.docx` 字节流中提取 `word/document.xml` 并返回完整度标记；XML 超限、UTF-8 损坏或正文超字数上限均返回 `complete: false`。
    static func extractDocxPlainTextWithCompleteness(
        from data: Data,
        maxChars: Int = maxRuleOriginalChars,
        maxXmlBytes: Int = maxRuleDocxXmlBytes
    ) -> ExtractedDocumentText? {
        guard maxChars > 0,
              let xmlEntry = DeepSeekZipImporter.extractBoundedEntryResult(
                  from: data,
                  targetPathLowercased: "word/document.xml",
                  maxBytes: maxXmlBytes
              ),
              !xmlEntry.data.isEmpty else {
            return nil
        }
        let strictUtf8 = String(data: xmlEntry.data, encoding: .utf8)
        let xml = strictUtf8 ?? String(decoding: xmlEntry.data, as: UTF8.self)
        guard let extracted = extractPlainTextFromWordXmlWithCompleteness(xml, maxChars: maxChars) else {
            return nil
        }
        let complete = xmlEntry.complete && strictUtf8 != nil && extracted.complete
        return ExtractedDocumentText(text: extracted.text, complete: complete)
    }

    /// The ZIP reader limits XML bytes before this scan. Keep both ends of
    /// the extracted text so a final paragraph can contain binding rules.
    static func extractPlainTextFromWordXml(_ xml: String, maxChars: Int = maxCompactionExtractChars) -> String? {
        extractPlainTextFromWordXmlWithCompleteness(xml, maxChars: maxChars)?.text
    }

    static func extractPlainTextFromWordXmlWithCompleteness(
        _ xml: String,
        maxChars: Int = maxRuleOriginalChars
    ) -> ExtractedDocumentText? {
        guard !xml.isEmpty, maxChars > 0 else { return nil }
        let scalars = Array(xml.unicodeScalars)
        let n = scalars.count
        var out = ""
        out.reserveCapacity(min(maxChars + 16, 4096))
        var outChars = 0
        var consecutiveNewlines = 0

        @inline(__always)
        func appendNewline() {
            if outChars == 0 || consecutiveNewlines >= 2 { return }
            out.append("\n")
            outChars += 1
            consecutiveNewlines += 1
        }

        @inline(__always)
        func appendScalar(_ s: UnicodeScalar) {
            if s == "\r" { return }
            if s == "\n" {
                appendNewline()
                return
            }
            out.unicodeScalars.append(s)
            outChars += 1
            consecutiveNewlines = 0
        }

        func matchesASCII(_ idx: Int, _ pattern: [UInt32]) -> Bool {
            guard idx + pattern.count <= n else { return false }
            for k in 0..<pattern.count {
                var v = scalars[idx + k].value
                if v >= 65 && v <= 90 { v += 32 } // ASCII lowercase
                if v != pattern[k] { return false }
            }
            return true
        }

        let patWP: [UInt32] = [119, 58, 112]             // "w:p"
        let patWTr: [UInt32] = [119, 58, 116, 114]       // "w:tr"
        let patWBr: [UInt32] = [119, 58, 98, 114]        // "w:br"
        let patWCr: [UInt32] = [119, 58, 99, 114]        // "w:cr"
        let patWTab: [UInt32] = [119, 58, 116, 97, 98]   // "w:tab"

        var i = 0
        while i < n {
            let sc = scalars[i]
            if sc == "<" {
                var closeIdx = i + 1
                while closeIdx < n && scalars[closeIdx] != ">" { closeIdx += 1 }
                if closeIdx >= n { break }
                let tagStart = i + 1
                let tagLen = closeIdx - tagStart
                if tagLen >= 3 {
                    let c0 = scalars[tagStart].value
                    if c0 == 47 { // '/'
                        if (tagLen >= 4 && matchesASCII(tagStart + 1, patWP) &&
                            (tagLen == 4 || scalars[tagStart + 4] == " " || scalars[tagStart + 4] == "\t")) ||
                           (tagLen >= 5 && matchesASCII(tagStart + 1, patWTr) &&
                            (tagLen == 5 || scalars[tagStart + 5] == " " || scalars[tagStart + 5] == "\t")) {
                            appendNewline()
                        }
                    } else if c0 == 119 || c0 == 87 { // 'w' / 'W'
                        if tagLen >= 4 && (matchesASCII(tagStart, patWBr) || matchesASCII(tagStart, patWCr)) &&
                            (tagLen == 4 || scalars[tagStart + 4] == " " || scalars[tagStart + 4] == "/" || scalars[tagStart + 4] == "\t") {
                            appendNewline()
                        } else if tagLen >= 5 && matchesASCII(tagStart, patWTab) &&
                            (tagLen == 5 || scalars[tagStart + 5] == " " || scalars[tagStart + 5] == "/" || scalars[tagStart + 5] == "\t") {
                            appendScalar("\t")
                        }
                    }
                }
                i = closeIdx + 1
            } else if sc == "&" {
                var semi = i + 1
                let limit = min(n, i + 13)
                while semi < limit && scalars[semi] != ";" { semi += 1 }
                if semi < limit && semi > i + 1 {
                    let ent = String(String.UnicodeScalarView(scalars[(i + 1)..<semi]))
                    switch ent {
                    case "amp": appendScalar("&")
                    case "lt": appendScalar("<")
                    case "gt": appendScalar(">")
                    case "quot": appendScalar("\"")
                    case "apos": appendScalar("'")
                    default:
                        var cp: UInt32? = nil
                        if ent.hasPrefix("#x") || ent.hasPrefix("#X") {
                            cp = UInt32(ent.dropFirst(2), radix: 16)
                        } else if ent.hasPrefix("#") {
                            cp = UInt32(ent.dropFirst(1), radix: 10)
                        }
                        if let cp, let decoded = UnicodeScalar(cp) {
                            appendScalar(decoded)
                        } else {
                            appendScalar("&")
                            i += 1
                            continue
                        }
                    }
                    i = semi + 1
                } else {
                    appendScalar(sc)
                    i += 1
                }
            } else {
                appendScalar(sc)
                i += 1
            }
        }
        let cleaned = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let complete = cleaned.count <= maxChars
        let text = complete ? cleaned : CompactionRules.excerpt(cleaned, limit: maxChars)
        return ExtractedDocumentText(text: text, complete: complete)
    }

}

/// 自动按屏幕像素倍率（`displayScale`）请求缓存或异步解码本地图片缩略图的通用 SwiftUI 包装视图。
struct AttachmentThumbnail<Content: View>: View {
    let file: FileAttachment
    let pointSize: CGFloat
    @ViewBuilder let content: (UIImage?) -> Content
    @Environment(\.displayScale) private var displayScale
    @State private var loaded: (key: String, image: UIImage?)?

    var body: some View {
        let maxPixels = max(1, Int((pointSize * displayScale).rounded(.up)))
        let key = "\(file.localFileName ?? file.id)@\(maxPixels)"
        let immediate = (loaded?.key == key ? loaded?.image : nil)
            ?? AttachmentStore.cachedThumbnail(for: file, maxPixels: maxPixels)
        content(immediate)
            .task(id: key) {
                guard immediate == nil, file.isImage, file.localFileName != nil else { return }
                let image = await AttachmentStore.thumbnail(for: file, maxPixels: maxPixels)
                if !Task.isCancelled { loaded = (key, image) }
            }
    }
}
