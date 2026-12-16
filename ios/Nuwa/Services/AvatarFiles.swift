import Foundation

/// Only Nuwa's own generated JPEG names can be reopened or reclaimed. Legacy
/// absolute paths contribute a basename, never an external directory.
struct AvatarFiles {
    let directory: URL
    private static let pending = LockedState { Set<String>() }

    static func name(_ stored: String?) -> String? {
        guard let stored, !stored.contains("\0"), !stored.contains("\\") else { return nil }
        let components = stored.split(separator: "/", omittingEmptySubsequences: false)
        guard let last = components.last, components.count == 1 ||
                (stored.hasPrefix("/") && components.count >= 3 &&
                 components[components.count - 2] == "character_avatars" &&
                 !components.contains("..") && !components.contains(".")) else { return nil }
        let lower = last.lowercased()
        guard lower.hasPrefix("avatar_"), lower.hasSuffix(".jpg"),
              UUID(uuidString: String(lower.dropFirst(7).dropLast(4))) != nil else { return nil }
        return String(last)
    }

    func existingURL(_ stored: String?) -> URL? {
        guard let leaf = Self.name(stored), isDirectory else { return nil }
        let url = directory.appendingPathComponent(leaf)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attrs?[.type] as? FileAttributeType == .typeRegular ? url : nil
    }

    private var isDirectory: Bool {
        let attrs = try? FileManager.default.attributesOfItem(atPath: directory.path)
        return attrs?[.type] as? FileAttributeType == .typeDirectory
    }

    func stageJPEG(_ data: Data) throws -> String {
        guard !data.isEmpty else { throw CocoaError(.fileWriteUnknown) }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        guard isDirectory else { throw CocoaError(.fileWriteNoPermission) }
        let leaf = "avatar_\(UUID().uuidString).jpg"
        let url = directory.appendingPathComponent(leaf)
        let key = url.path.lowercased()
        _ = Self.pending.withLock { $0.insert(key) }
        do {
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: .atomic)
            #endif
            return leaf
        } catch {
            _ = Self.pending.withLock { $0.remove(key) }
            throw error
        }
    }

    func relinquish(_ values: [String?]) {
        let paths = values.compactMap(Self.name).map { directory.appendingPathComponent($0).path.lowercased() }
        Self.pending.withLock { $0.subtract(paths) }
    }

    /// Call while the knowledge database holds a consistent read of both the
    /// character cards and their historical invocation snapshots.
    func reclaim(references: Set<String>) throws {
        guard isDirectory else { return }
        let keep = Set(references.compactMap(Self.name).map { $0.lowercased() })
        let manager = FileManager.default
        for leaf in try manager.contentsOfDirectory(atPath: directory.path) {
            guard let url = existingURL(leaf) else { continue }
            if keep.contains(leaf.lowercased()) {
                relinquish([leaf])
            } else if !Self.pending.withLock({ $0.contains(url.path.lowercased()) }) {
                try manager.removeItem(at: url)
            }
        }
    }
}
