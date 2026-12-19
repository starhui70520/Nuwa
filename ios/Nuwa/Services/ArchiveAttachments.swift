/// 模块职责：定义 Nuwa ZIP 备份归档内会话专属附件目录（`chat_sessions/<session>_files/`）的跨平台安全路径生成、解包路径规范化校验及单文件实体合法性检查。
/// 调用链与依赖：由 `DeepSeekZipExporter` 在打包附件时调用 `path(for:session:used:)` 与 `validateRegularFile(_:)`，由 `DeepSeekZipImporter` 在解析归档附件条目时调用 `prefix(forSessionPath:)` 与 `normalizedPath(_:prefix:)`。
/// 核心约束与不变量：所有归档内附件必须严格限定在所属会话的 `_files/` 单层子目录下；文件名按 NFC 规范化并剔除控制字符与 Windows/POSIX 非法字符且 UTF-8 长度限制 ≤205 字节；导入侧绝不将归档原始叶文件名直接映射为磁盘落盘路径以防路径穿越。

import Foundation

/// 归档会话附件路径编解码与安全校验工具命名空间。
enum ArchiveAttachments {
    /// 单个归档包允许携带的附件累计未压缩字节上限（8 GiB）。
    static let totalLimit = 8 * 1024 * 1024 * 1024

    /// 为指定会话附件生成不冲突、跨平台文件系统安全的 ZIP 条目路径（`chat_sessions/<session>_files/<id>_<safeName>`）。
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

    /// 根据会话 JSON 在归档中的条目路径（`chat_sessions/<id>.json`）推导出其合法的配套附件目录前缀（`chat_sessions/<id>_files/`）。
    static func prefix(forSessionPath path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].lowercased() == "chat_sessions",
              parts[1].lowercased().hasSuffix(".json"), isComponent(parts[1].dropLast(5)) else { return nil }
        return String(path.dropLast(5)) + "_files/"
    }

    /// 校验并规范化归档内附件条目路径是否合法隶属于目标 `prefix` 目录（兼容旧版叶节点字面反斜杠，拦截 `..`、盘符与控制字符）。
    static func normalizedPath(_ raw: String, prefix: String) -> String? {
        let path = raw.replacingOccurrences(of: "\\", with: "/").precomposedStringWithCanonicalMapping
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        // Older exports kept a literal backslash in the leaf. The ZIP reader
        // converted it to a separator. Never resolve any of these names on disk.
        guard parts.count == 1 || raw.contains("\\"), parts.allSatisfy(isComponent) else { return nil }
        return path
    }

    /// 校验本地待导出或待暂存迁移的附件是否为非空且未超出单条目上限的常规文件（拒绝目录、符号链接与空文件）。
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
