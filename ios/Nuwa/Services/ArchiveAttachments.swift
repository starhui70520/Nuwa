import Foundation

/// Archive entries remain under the owning chat's directory. The display name
/// is preserved separately, including characters unsupported in ZIP paths.
enum ArchiveAttachments {
    static let totalLimit = 8 * 1024 * 1024 * 1024

    static func path(for file: FileAttachment, session: String, used: inout Set<String>) -> String {
        let prefix = "chat_sessions/\(session)_files/"
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let raw = "\(file.id)_\(file.name)".precomposedStringWithCanonicalMapping
        var safe = ""
        for scalar in raw.unicodeScalars {
            guard safe.utf8.count + scalar.utf8.count <= 205 else { break }
            safe.unicodeScalars.append(forbidden.contains(scalar) ? "_" : scalar)
        }
        safe = safe.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if safe.isEmpty { safe = "file" }
        var path = prefix + safe
        var index = 1
        while !used.insert(path.lowercased()).inserted {
            index += 1
            path = prefix + "\(index)_" + safe
        }
        return path
    }

    private static func isComponent(_ value: Substring) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains(":") &&
        !value.contains("\\") && value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func prefix(forSessionPath path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].lowercased() == "chat_sessions",
              parts[1].lowercased().hasSuffix(".json"), isComponent(parts[1].dropLast(5)) else { return nil }
        return String(path.dropLast(5)) + "_files/"
    }

    static func normalizedPath(_ raw: String, prefix: String) -> String? {
        let path = raw.replacingOccurrences(of: "\\", with: "/").precomposedStringWithCanonicalMapping
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        // Older exports kept a literal backslash in the leaf. The ZIP reader
        // converted it to a separator. Never resolve any of these names on disk.
        guard parts.count == 1 || raw.contains("\\"), parts.allSatisfy(isComponent) else { return nil }
        return path
    }

    static func validateRegularFile(_ url: URL) throws -> Int {
        let info = try FileManager.default.attributesOfItem(atPath: url.path)
        guard info[.type] as? FileAttributeType == .typeRegular,
              let size = (info[.size] as? NSNumber)?.intValue,
              size > 0, size <= DeepSeekZipImporter.maxSingleEntryUncompressedBytes else {
            throw DeepSeekZipError.incompleteBackup
        }
        return size
    }
}
