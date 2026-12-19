/// 模块职责：定义主应用（`Nuwa`）与系统分享扩展（`NuwaShareExtension`）共享的 App Group 容器协议、令牌校验、Deep Link 编解码及暂存目录清理工具。
/// 调用链与依赖：由 `ShareViewController` 写入分享清单与文件并构造 `nuwa://share` 链接，由主应用 `NuwaApp` / `ChatStore.consumePendingAppGroupShares` 与 `handleIncomingURL` 读取消费并清理。
/// 核心约束与不变量：所有跨进程 `token` 必须为严格 36 字节合法 UUID；`handoff.json` 体积上限为 2 MiB，且 `fileNames` 严禁包含路径分隔符（`/`、`\`）、`.`/`..`、空字节或大小写重复文件名，防止目录遍历与覆盖攻击。

import Foundation

/// 主应用与 Share Extension 共享的 App Group 交接协议与沙盒目录访问命名空间。
enum NuwaShareGroup {
    /// App Group 安全容器标识符。
    static let appGroupID = "group.com.rankchord.nuwa"
    /// 主应用自定义 URL Scheme。
    static let urlScheme = "nuwa"

    /// 系统分享面板第一行快捷建议（`INSendMessageIntent`）对应的“用 Nuwa 对话”会话标识。
    static let intentConversationChat = "nuwa_chat"
    /// 系统分享面板第一行快捷建议对应的“导入到 Nuwa”会话标识。
    static let intentConversationImport = "nuwa_import"

    /// 分享负载进入主应用后的目标处理模式。
    enum ActionMode: String, Codable, Equatable {
        /// 作为聊天附件或输入草稿进入当前对话。
        case chat
        /// 作为历史归档（ZIP / JSON / `.nuwa`）或角色卡执行导入。
        case `import`
        /// 由主应用提示用户进一步选择处理方式。
        case ask
    }

    /// 写入每个分享令牌子目录 `handoff.json` 的跨进程交接清单。
    struct HandoffManifest: Codable, Equatable {
        /// 唯一标识本次分享事务的 UUID 字符串。
        let token: String
        /// 目标处理动作模式。
        let mode: ActionMode
        /// 同目录下已落盘的附件文件名有序列表。
        let fileNames: [String]
        /// 内联短文本（超过 64 KB 时由扩展侧溢写为独立 `.txt` 文件并置空此字段）。
        let text: String?
        /// 交接清单创建的 Unix 时间戳（秒）。
        let createdAt: TimeInterval
    }

    /// App Group 共享根目录 URL（未配置权限或沙盒不可达时返回 `nil`）。
    static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// 存放待消费分享事务的 `ShareInbox` 目录 URL（不存在时自动创建并校验确实为目录而非符号链接）。
    static var shareInboxURL: URL? {
        guard let root = containerURL else { return nil }
        let inbox = root.appendingPathComponent("ShareInbox", isDirectory: true)
        do { try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true) }
        catch { return nil }
        return itemType(inbox) == .typeDirectory ? inbox : nil
    }

    /// 校验字符串是否为标准 36 字符 UUID 格式的分享令牌。
    static func isToken(_ value: String) -> Bool {
        guard value.utf8.count == 36, let id = UUID(uuidString: value) else { return false }
        return id.uuidString.lowercased() == value.lowercased()
    }

    /// 从 `nuwa://share?token=<UUID>` 深链 URL 中安全提取并校验唯一 `token` 参数（拒绝携带用户信息、端口、多余路径或重复 `token` 的畸形 URL）。
    static func token(from url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == urlScheme, parts.host?.lowercased() == "share",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.path.isEmpty,
              let items = parts.queryItems?.filter({ $0.name == "token" }), items.count == 1,
              let value = items[0].value, isToken(value) else { return nil }
        return value
    }

    /// 读取指定路径的底层文件系统类型（不跟随符号链接解析目标类型，用于防御软链逃逸）。
    private static func itemType(_ url: URL) -> FileAttributeType? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attrs?[.type] as? FileAttributeType
    }

    /// 返回指定合法令牌在 `ShareInbox` 下的子目录 URL；若同名非目录条目已存在则返回 `nil`。
    static func folderURL(forToken token: String, in inbox: URL? = shareInboxURL) -> URL? {
        guard isToken(token), let inbox, inbox.isFileURL, itemType(inbox) == .typeDirectory else { return nil }
        let folder = inbox.appendingPathComponent(token, isDirectory: true)
        if let type = itemType(folder), type != .typeDirectory { return nil }
        return folder
    }

    /// 读取并严格校验指定令牌的分享交接目录、`handoff.json` 清单与全部普通附件文件 URL。
    /// 任一文件名非法、清单超限（>2 MiB）、令牌不匹配或附件非常规文件时整体返回 `nil`。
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

    /// 删除指定令牌对应的分享暂存子目录及其全部文件。
    static func removeHandoff(forToken token: String, in inbox: URL? = shareInboxURL) {
        guard let folder = folderURL(forToken: token, in: inbox), itemType(folder) == .typeDirectory else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// 判断 `NSItemProvider` 是否应作为纯网页链接提取文本而非当作二进制文件拷贝（由于网页 URL 同时遵循 `public.data`，需排除本地文件、图片与压缩包）。
    static func prefersURL(hasURL: Bool, fileURL: Bool, image: Bool, archive: Bool) -> Bool {
        hasURL && !fileURL && !image && !archive
    }

    /// 判断分享图片是否需要保留原始字节（PNG 角色卡 tEXt 元数据或长宽比 >= 2.5 的长截图禁止在扩展侧有损转码为 JPEG）。
    static func preserveImageSource(isPNG: Bool, width: Int, height: Int) -> Bool {
        guard width > 0 && height > 0 else { return true }
        return isPNG || Double(max(width, height)) / Double(min(width, height)) >= 2.5
    }

    /// 返回分享事务子目录内的 `handoff.json` 文件路径。
    static func manifestURL(in folder: URL) -> URL {
        folder.appendingPathComponent("handoff.json")
    }

    /// 构造唤起主应用消费分享事务的 `nuwa://share?token=...&mode=...` 深链 URL。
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

    /// 清理 `ShareInbox` 中创建时间超过指定秒数（默认 3600 秒）的陈旧未消费分享目录。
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
