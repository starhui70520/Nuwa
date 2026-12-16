import Foundation

struct HistoryCleanup: Codable, Sendable {
    var id = UUID()
    var sessionIDs: Set<UUID>
    var localFileNames: Set<String>
    let clearAll: Bool

    /// A replay must never enumerate and clear the current directory. Imported paths
    /// are untrusted and only regular files immediately inside this directory qualify.
    func removeFiles(in directory: URL, preserving: Set<String>) throws {
        let manager = FileManager.default
        for name in localFileNames.subtracting(preserving) {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
                  !name.contains("\0") else { continue }
            let url = directory.appendingPathComponent(name)
            do {
                let attrs = try manager.attributesOfItem(atPath: url.path)
                guard attrs[.type] as? FileAttributeType == .typeRegular else { continue }
                try manager.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                continue
            }
        }
    }
}
