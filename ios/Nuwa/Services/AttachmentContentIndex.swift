import CryptoKit
import Darwin
import Foundation

/// Request-local identities for accepted originals only. Never use these to look up
/// permissions, rewrite file IDs, or search a different branch for replacement bytes.
struct AttachmentContentIndex {
    private static let cache = LockedState {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 4096
        return cache
    }

    private struct Source {
        let path: String
        let size: Int
        let version: String

        init?(_ path: String) {
            // One non-following metadata read per distinct source. Avoid building a
            // Foundation attribute dictionary for every archived image on every turn.
            var info = stat()
            guard !path.utf8.contains(0), Darwin.lstat(path, &info) == 0,
                  info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_size > 0, info.st_size <= Int64(AttachmentStore.maxFileBytes) else { return nil }
            self.path = path
            size = Int(info.st_size)
            let m = info.st_mtimespec
            let c = info.st_ctimespec
            version = "\(info.st_dev):\(info.st_ino):\(size):\(m.tv_sec):\(m.tv_nsec):\(c.tv_sec):\(c.tv_nsec):\(path)"
        }

        func digest() throws -> String? {
            let cached = AttachmentContentIndex.cache.withLock {
                $0.object(forKey: version as NSString).map { $0 as String }
            }
            if let cached { return cached }
            // UI-only estimates must never block on a full file read.
            guard !Thread.isMainThread else { return nil }
            let reader = try FileHandle(forReadingFrom: URL(fileURLWithPath: path, isDirectory: false))
            defer { try? reader.close() }
            var hash = SHA256()
            var remaining = size
            while remaining > 0 {
                try Task.checkCancellation()
                guard let chunk = try reader.read(upToCount: min(remaining, 256 * 1024)),
                      !chunk.isEmpty else { return nil }
                hash.update(data: chunk)
                remaining -= chunk.count
            }
            guard try reader.read(upToCount: 1)?.isEmpty != false,
                  Source(path)?.version == version else { return nil }
            let result = "sha256:" + Data(hash.finalize()).base64EncodedString()
            AttachmentContentIndex.cache.withLock { $0.setObject(result as NSString, forKey: version as NSString) }
            return result
        }
    }

    private var digests = [String: String]()
    private var sizes = [String: Int]()

    init(files: [FileAttachment] = [], comparingWith candidates: Set<String>? = nil) {
        guard files.count > 1 else { return }
        // Resolve and prepare Application Support once per projection, even for a
        // large batch. File metadata and digests still belong to each actual file.
        lazy var directory = AttachmentStore.filesDirectory.path + "/"
        var sources = [String: Source](minimumCapacity: files.count)
        var reused = Set<String>()
        for file in files where file.excludeFromMemory != true {
            guard !Task.isCancelled, let name = file.localFileName else { continue }
            if sources[name] != nil {
                reused.insert(name)
                continue
            }
            guard let component = AttachmentStore.localFileComponent(for: file),
                  let source = Source(directory + component) else { continue }
            sources[name] = source
            sizes[name] = source.size
        }
        // Size only rules out impossible matches. It never proves equality.
        for bucket in Dictionary(grouping: sources, by: { $0.value.size }).values {
            if let candidates {
                guard bucket.contains(where: { candidates.contains($0.key) }),
                      bucket.count > 1 || bucket.contains(where: { reused.contains($0.key) }) else { continue }
            } else if bucket.count < 2 { continue }
            for (name, source) in bucket {
                guard !Task.isCancelled else { return }
                digests[name] = try? source.digest()
            }
        }
    }

    static func mediaType(_ file: FileAttachment) -> String {
        var mime = String(file.mimeType.prefix { $0 != ";" }).trimmingCharacters(in: .whitespaces).lowercased()
        if mime.isEmpty || mime == "application/octet-stream" {
            mime = AttachmentStore.inferMimeType(fileName: file.name, isImage: file.isImage)
        }
        return (file.isImage ? "image:" : "doc:") + mime
    }

    func key(_ file: FileAttachment) -> String? {
        let bytes = file.localFileName.flatMap { sizes[$0] } ?? file.size
        let prefix = "\(Self.mediaType(file)):\(bytes):"
        if let name = file.localFileName, !name.isEmpty {
            if let digest = digests[name] { return prefix + digest }
            // An imported filename prefix is a legacy lookup hint, not proof
            // that two different paths contain the same bytes.
            return prefix + "path:" + name
        }
        return ContextCompaction.attachmentDedupKey(file).map { prefix + $0 }
    }

    /// Suppressing a source excerpt requires the complete on-disk bytes.
    /// A legacy file ID or even a shared local path alone is insufficient.
    func verifiedKey(_ file: FileAttachment) -> String? {
        guard file.excludeFromMemory != true, let name = file.localFileName,
              digests[name] != nil, sizes[name] != nil else { return nil }
        return key(file)
    }

    /// Filtering and ordinal lookup must have finished before removing any occurrence.
    /// Keep current uploads untouched, then prefer an explicitly addressed source,
    /// then the most recent copy that the selected route can actually use.
    func uniqueHistory(_ items: [ProjectedContextItem], request: DocumentRecall?,
                       selected: DocumentRecall.Hit?, images: ImageMemoryPlan?) -> [ProjectedContextItem] {
        struct Slot {
            let item: Int
            let offset: Int
        }
        let current = Set((request?.currentFiles ?? []).compactMap(key))
        var keep = [String: Slot]()
        var duplicates = Set<String>()
        func files(_ item: ProjectedContextItem) -> [FileAttachment] {
            switch item {
            case .round(let question, _): return question.files
            case .compaction(_, let carried): return carried
            }
        }
        func rank(_ slot: Slot) -> Int {
            let file = files(items[slot.item])[slot.offset]
            if file.isImage {
                if images?.hits.contains(where: { $0.file.id == file.id && $0.file.localFileName == file.localFileName }) == true {
                    return 2
                }
                guard let request else { return 1 }
                if !request.inlineOnly && !request.context.isGemini &&
                    AIClient.isServerIdUsable(file.serverId, scope: file.serverIdScope, currentScope: request.context.scope) {
                    return 1
                }
                guard request.preparingUpload || request.context.isOpenAI || request.context.isGemini ||
                    request.context.isStandardAnthropicProxy, let url = AttachmentStore.localURL(for: file) else { return 0 }
                return FileManager.default.isReadableFile(atPath: url.path) ? 1 : 0
            }
            if selected?.file == file { return 2 }
            return request?.canAttempt(file) == false ? 0 : 1
        }
        for index in items.indices.reversed() {
            for (offset, file) in files(items[index]).enumerated() {
                guard let key = self.key(file) else { continue }
                let slot = Slot(item: index, offset: offset)
                if current.contains(key) {
                    duplicates.insert(key)
                } else if let newer = keep[key] {
                    if index != newer.item { duplicates.insert(key) }
                    if rank(slot) > rank(newer) { keep[key] = slot }
                } else {
                    keep[key] = slot
                }
            }
        }
        guard !duplicates.isEmpty else { return items }
        var result = items
        for index in items.indices {
            let original = files(items[index])
            guard !original.isEmpty else { continue }
            // Keep all intentional copies in the winning turn, in upload order.
            let retained = original.filter { file in
                guard let key = self.key(file), duplicates.contains(key) else { return true }
                return keep[key]?.item == index
            }
            guard retained.count != original.count else { continue }
            switch items[index] {
            case .round(var question, let reply):
                question.files = retained
                if retained.isEmpty && question.content.isEmpty { question.content = "（相同附件已随其他消息提供）" }
                result[index] = .round(question: question, reply: reply)
            case .compaction(let span, _):
                result[index] = .compaction(span, carriedFiles: retained)
            }
        }
        return result
    }
}
