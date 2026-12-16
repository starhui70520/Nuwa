import Foundation

enum NuwaShareGroup {
    static let appGroupID = "group.com.rankchord.nuwa"
    static let urlScheme = "nuwa"

    static let intentConversationChat = "nuwa_chat"
    static let intentConversationImport = "nuwa_import"

    enum ActionMode: String, Codable, Equatable {
        case chat
        case `import`
        case ask
    }

    struct HandoffManifest: Codable, Equatable {
        let token: String
        let mode: ActionMode
        let fileNames: [String]
        let text: String?
        let createdAt: TimeInterval
    }

    static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    static var shareInboxURL: URL? {
        guard let root = containerURL else { return nil }
        let inbox = root.appendingPathComponent("ShareInbox", isDirectory: true)
        do { try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true) }
        catch { return nil }
        return itemType(inbox) == .typeDirectory ? inbox : nil
    }

    static func isToken(_ value: String) -> Bool {
        guard value.utf8.count == 36, let id = UUID(uuidString: value) else { return false }
        return id.uuidString.lowercased() == value.lowercased()
    }

    static func token(from url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == urlScheme, parts.host?.lowercased() == "share",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.path.isEmpty,
              let items = parts.queryItems?.filter({ $0.name == "token" }), items.count == 1,
              let value = items[0].value, isToken(value) else { return nil }
        return value
    }

    private static func itemType(_ url: URL) -> FileAttributeType? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attrs?[.type] as? FileAttributeType
    }

    static func folderURL(forToken token: String, in inbox: URL? = shareInboxURL) -> URL? {
        guard isToken(token), let inbox, inbox.isFileURL, itemType(inbox) == .typeDirectory else { return nil }
        let folder = inbox.appendingPathComponent(token, isDirectory: true)
        if let type = itemType(folder), type != .typeDirectory { return nil }
        return folder
    }

    static func handoff(forToken token: String, in inbox: URL? = shareInboxURL)
        -> (folder: URL, manifest: HandoffManifest, files: [URL])? {
        guard let folder = folderURL(forToken: token, in: inbox), itemType(folder) == .typeDirectory else { return nil }
        let source = manifestURL(in: folder)
        guard itemType(source) == .typeRegular,
              let size = try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0, size <= 2 * 1024 * 1024,
              let bytes = try? Data(contentsOf: source),
              let manifest = try? JSONDecoder().decode(HandoffManifest.self, from: bytes),
              manifest.token == token else { return nil }
        var files: [URL] = []
        var seen: Set<String> = ["handoff.json"]
        for name in manifest.fileNames {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
                  !name.contains("\0"), seen.insert(name.lowercased()).inserted else { return nil }
            let url = folder.appendingPathComponent(name)
            guard itemType(url) == .typeRegular else { return nil }
            files.append(url)
        }
        return (folder, manifest, files)
    }

    static func removeHandoff(forToken token: String, in inbox: URL? = shareInboxURL) {
        guard let folder = folderURL(forToken: token, in: inbox), itemType(folder) == .typeDirectory else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    static func prefersURL(hasURL: Bool, fileURL: Bool, image: Bool, archive: Bool) -> Bool {
        hasURL && !fileURL && !image && !archive
    }

    static func preserveImageSource(isPNG: Bool, width: Int, height: Int) -> Bool {
        guard width > 0 && height > 0 else { return true }
        return isPNG || Double(max(width, height)) / Double(min(width, height)) >= 2.5
    }

    static func manifestURL(in folder: URL) -> URL {
        folder.appendingPathComponent("handoff.json")
    }

    static func deepLinkURL(token: String, mode: ActionMode) -> URL? {
        guard isToken(token) else { return nil }
        var components = URLComponents()
        components.scheme = urlScheme
        components.host = "share"
        components.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "mode", value: mode.rawValue),
        ]
        return components.url
    }

    static func cleanupStaleInboxEntries(olderThan seconds: TimeInterval = 3600) {
        guard let inbox = shareInboxURL,
              let entries = try? FileManager.default.contentsOfDirectory(
                at: inbox,
                includingPropertiesForKeys: [.creationDateKey],
                options: [.skipsHiddenFiles]
              )
        else { return }
        let cutoffTs = Date().addingTimeInterval(-seconds).timeIntervalSinceReferenceDate
        for dir in entries {
            guard let created = try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  created.timeIntervalSinceReferenceDate < cutoffTs else { continue }
            removeHandoff(forToken: dir.lastPathComponent, in: inbox)
        }
    }
}
