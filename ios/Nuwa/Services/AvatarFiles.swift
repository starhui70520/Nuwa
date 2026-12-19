/// 模块职责：管理角色工坊自定义头像文件（`avatar_<UUID>.jpg`）的安全路径白名单解析、带数据保护属性的原子暂存写入以及基于数据库活跃引用集合的孤儿头像垃圾回收。
/// 调用链与依赖：被 `CharacterStudioStore`、`CharacterCardImporter` 及知识库持久化层调用，依赖 `LockedState` 跨线程保护尚未完成入库事务的在途暂存文件集合 `pending`。
/// 核心约束与不变量：仅允许访问和回收严格匹配 `avatar_<UUID>.jpg` 命名模式的本应用自有常规文件（旧版绝对路径仅在父目录为 `character_avatars` 且无 `.`/`..`/`\` 时提取叶文件名，绝不访问外部任意目录）；`reclaim(references:)` 必须在数据库持有角色卡与历史调用记录一致性读快照期间执行，且严禁误删仍在 `pending` 集合中的新暂存头像。

import Foundation

/// 角色头像本地 JPEG 文件的安全命名解析、暂存保护与孤儿回收管理器。
struct AvatarFiles {
    let directory: URL
    /// 记录已落盘但尚未完成 SQLite 事务提交（或尚未显式释放）的暂存头像路径小写集合，防止并发 GC 误删在途文件。
    private static let pending = LockedState { Set<String>() }

    /// 校验并提取合法的 `avatar_<UUID>.jpg` 叶文件名（兼容旧版 `.../character_avatars/avatar_<UUID>.jpg` 绝对路径，拒绝任何路径穿越或非 UUID 文件名）。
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

    /// 返回头像目录内确实存在且为常规文件（非目录/软链）的合法头像文件 `URL`。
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

    /// 将归一化后的头像 JPEG 字节以全新 `avatar_<UUID>.jpg` 文件名原子写入头像目录（iOS 下启用首次解锁后完全文件保护），并在写入前登记至 `pending` 防并发回收。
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

    /// 在数据库事务已持久化引用或导入草稿被丢弃后，从 `pending` 保护集合中解除指定头像文件名的在途锁定。
    func relinquish(_ values: [String?]) {
        let paths = values.compactMap(Self.name).map { directory.appendingPathComponent($0).path.lowercased() }
        Self.pending.withLock { $0.subtract(paths) }
    }

    /// 在数据库持有角色卡表与历史调用快照表的一致性读视图期间执行，删除目录内既不在 `references` 引用集中也不处于 `pending` 暂存保护态的孤儿头像文件。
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
