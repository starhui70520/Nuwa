import Foundation

enum WebLinkPolicy {
    static func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return false }
        return true
    }
}

enum MigrationPolicy {
    static let maxBytes = 8 * 1024 * 1024 * 1024
    static let chunkBytes = 512 * 1024
    static let singleMessageBytes = 8 * 1024 * 1024
    static let chatHost = "chat.deepseek.com"

    static func isServiceHost(_ host: String) -> Bool {
        let name = host.lowercased()
        return name == "deepseek.com" || name.hasSuffix(".deepseek.com")
    }

    static func permitsNavigation(_ url: URL?) -> Bool {
        guard let url, WebLinkPolicy.allows(url), url.scheme?.lowercased() == "https",
              url.port == nil || url.port == 443, let host = url.host else { return false }
        return isServiceHost(host)
    }

    static func isChatPage(_ url: URL?) -> Bool {
        permitsNavigation(url) && url?.host?.lowercased() == chatHost
    }

    static func permitsBridge(page: URL?, mainFrame: Bool, scheme: String, host: String, port: Int) -> Bool {
        mainFrame && isChatPage(page) && scheme.lowercased() == "https" &&
        host.lowercased() == chatHost && (port == 0 || port == 443)
    }

    static func permitsBlob(_ url: URL, page: URL?) -> Bool {
        guard url.scheme == "blob", isChatPage(page) else { return false }
        return isChatPage(URL(string: String(url.absoluteString.dropFirst(5))))
    }

    static func displayName(_ input: String?) -> String {
        guard let name = input, name.utf8.count <= 255, !name.contains("/"), !name.contains("\\"),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              name.lowercased().hasSuffix(".zip") else { return "deepseek_data.zip" }
        return name
    }

    static func temporaryArchive() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("pending_migration-\(UUID().uuidString).zip")
    }
}

/// Flow control for the page bridge. The next read starts only after the
/// previous write completes. A late completion cannot advance a new transfer.
struct MigrationTransfer {
    private(set) var id: UUID?
    private(set) var expected = 0
    private var received = 0
    private var pending: Int?
    private var finishing = false

    mutating func begin(total: Int) -> Bool {
        guard id == nil, total >= 22, total <= MigrationPolicy.maxBytes else { return false }
        self = MigrationTransfer()
        id = UUID()
        expected = total
        return true
    }

    mutating func reserve(encoded: String, loaded: Int, total: Int) -> (id: UUID, size: Int)? {
        guard let id, !finishing, pending == nil, total == expected, loaded > received, loaded <= total,
              loaded - received <= MigrationPolicy.chunkBytes else { return nil }
        let size = loaded - received
        guard encoded.utf8.count == ((size + 2) / 3) * 4 else { return nil }
        pending = loaded
        return (id, size)
    }

    mutating func acknowledge(_ transfer: UUID) -> Bool {
        guard let pending, id == transfer, !finishing else { return false }
        received = pending
        self.pending = nil
        return true
    }

    mutating func finish(total: Int) -> UUID? {
        guard let id, !finishing, received == total, total == expected, pending == nil else { return nil }
        finishing = true
        return id
    }

    mutating func reserveSingle(_ encoded: String) -> UUID? {
        guard id == nil, !encoded.isEmpty, encoded.utf8.count <= (MigrationPolicy.singleMessageBytes / 3) * 4 else { return nil }
        id = UUID()
        finishing = true
        return id
    }
}
