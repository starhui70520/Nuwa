/// 模块职责：定义聊天会话删除或导入回滚时的持久化待清理附件任务记录（`HistoryCleanup`），在数据库事务提交后安全删除不再被任何存活会话或草稿引用的本地常规附件文件。
/// 调用链与依赖：由 `ChatHistoryPersistence` 写入 SQLite 清理日志并在后台队列重放调用 `removeFiles(in:preserving:)`，亦供 `ArchiveImportStaging.withJournaledFiles` 保障崩溃后孤儿附件可回收。
/// 核心约束与不变量：严禁在重放时盲目遍历清空整个 `files` 目录；仅对 `localFileNames` 中显式列出、不在 `preserving` 保护集（大小写不敏感叶文件名对齐 APFS 默认语义）内、不含路径分隔符或 `..`/空字符、且在目标目录下一级确实为常规文件（`.typeRegular`，绝不误删子目录或符号链接）的条目执行删除。

import Foundation

/// SQLite 预写日志持久化的待清理会话与本地附件文件名清单。
struct HistoryCleanup: Codable, Sendable {
    var id = UUID()
    var sessionIDs: Set<UUID>
    var localFileNames: Set<String>
    let clearAll: Bool

    /// A replay must never enumerate and clear the current directory. Imported paths
    /// are untrusted and only regular files immediately inside this directory qualify.
    func removeFiles(in directory: URL, preserving: Set<String>) throws {
        let manager = FileManager.default
        let directoryInfo = try? manager.attributesOfItem(atPath: directory.path)
        guard directoryInfo?[.type] as? FileAttributeType == .typeDirectory else {
            if manager.fileExists(atPath: directory.path) { throw CocoaError(.fileWriteNoPermission) }
            return
        }
        // APFS is typically case insensitive. Match the basename convention
        // used by AttachmentStore.localURL for old absolute references too.
        let keep = Set(preserving.map { ($0 as NSString).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        for name in localFileNames where !keep.contains(name.lowercased()) {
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
