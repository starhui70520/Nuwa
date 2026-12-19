import Foundation

/// 模块职责：定义外部网页链接安全策略、DeepSeek 历史一键迁移的源站白名单/容量限制，以及 JS Bridge 分块传输背压状态机。
/// 调用链与依赖：上游由网页跳转拦截、一键迁移 WebView 桥接层及 `MigrationBlobStreamWriter` 调用；纯 `Foundation` 值类型与静态策略。
/// 核心约束：
/// 1. 源站隔离：迁移导航仅允许 `https` + 443 端口的 `deepseek.com` 及其子域。导出下载的最终地址还可以落到 `*.myhuaweicloud.com`，但页面本身必须仍是 `chat.deepseek.com`。JS Bridge 与 `blob:` URL 仅允许主框架下的 `chat.deepseek.com` 触发，严禁携带 URL 用户名/密码凭据。
/// 2. 背压流控：`MigrationTransfer` 保证同一时刻最多一个 `pending` 分块处于待落盘状态，且通过传输 `UUID` 隔离旧传输的迟到回调。

/// 通用外部 Web 链接校验策略：仅放行不含内嵌认证信息（`user`/`password`）的非空主机 `http`/`https` 链接。
enum WebLinkPolicy {
    static func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return false }
        return true
    }
}

/// DeepSeek 历史迁移的字节配额常量、源站安全校验与文件名清洗策略。
enum MigrationPolicy {
    /// 单个迁移归档最大允许字节数（8 GiB）。
    static let maxBytes = 8 * 1024 * 1024 * 1024
    /// 流式桥接单块最大原始字节数（512 KiB）。
    static let chunkBytes = 512 * 1024
    /// 非分块单消息桥接最大原始字节数（8 MiB）。
    static let singleMessageBytes = 8 * 1024 * 1024
    /// 允许注入与接收迁移桥接消息的唯一聊天主机名。
    static let chatHost = "chat.deepseek.com"

    /// 判断主机名是否属于 DeepSeek 官方域名（`deepseek.com` 或 `*.deepseek.com`）。
    static func isServiceHost(_ host: String) -> Bool {
        let name = host.lowercased()
        return name == "deepseek.com" || name.hasSuffix(".deepseek.com")
    }

    /// 华为云 OBS 落点：只接受真正的子域，拒绝裸域和仿冒后缀。
    static func isHuaweiObsHost(_ host: String) -> Bool {
        let name = host.lowercased()
        let suffix = ".myhuaweicloud.com"
        return name.count > suffix.count && name.hasSuffix(suffix)
    }

    /// 导出包最终地址：DeepSeek 或华为云 OBS，HTTPS 443，无 userinfo。页面导航不能用这个放行。
    static func permitsExportLanding(_ url: URL?) -> Bool {
        guard let url, WebLinkPolicy.allows(url), url.scheme?.lowercased() == "https",
              url.port == nil || url.port == 443, let host = url.host else { return false }
        return isServiceHost(host) || isHuaweiObsHost(host)
    }

    /// 校验迁移 WebView 是否允许导航至目标 URL（仅限标准 443 端口 HTTPS 的 DeepSeek 服务域）。
    static func permitsNavigation(_ url: URL?) -> Bool {
        guard let url, WebLinkPolicy.allows(url), url.scheme?.lowercased() == "https",
              url.port == nil || url.port == 443, let host = url.host else { return false }
        return isServiceHost(host)
    }

    /// 判断 URL 是否位于允许执行历史导出的 `chat.deepseek.com` 页面。
    static func isChatPage(_ url: URL?) -> Bool {
        permitsNavigation(url) && url?.host?.lowercased() == chatHost
    }

    /// 校验 WKScriptMessage 来源帧是否有权调用原生迁移桥接（必须为主帧且页面与来源同为 HTTPS `chat.deepseek.com`）。
    static func permitsBridge(page: URL?, mainFrame: Bool, scheme: String, host: String, port: Int) -> Bool {
        mainFrame && isChatPage(page) && scheme.lowercased() == "https" &&
        host.lowercased() == chatHost && (port == 0 || port == 443)
    }

    /// 校验 `blob:` 下载链接是否由合法的 `chat.deepseek.com` 页面生成。
    static func permitsBlob(_ url: URL, page: URL?) -> Bool {
        guard url.scheme == "blob", isChatPage(page) else { return false }
        return isChatPage(URL(string: String(url.absoluteString.dropFirst(5))))
    }

    /// 清洗外部传入的归档展示文件名，拒绝路径穿越符、控制字符、超长名或非 `.zip` 后缀，不合法时回退为 `"deepseek_data.zip"`。
    static func displayName(_ input: String?) -> String {
        guard let name = input, name.utf8.count <= 255, !name.contains("/"), !name.contains("\\"),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              name.lowercased().hasSuffix(".zip") else { return "deepseek_data.zip" }
        return name
    }

    /// 生成位于系统临时目录下的唯一待迁移 ZIP 文件路径。
    static func temporaryArchive() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("pending_migration-\(UUID().uuidString).zip")
    }
}

/// 迁移页面桥接的分块流控状态机：仅当前一分块落盘确认后才允许预留下一分块，迟到的旧传输回调无法推进新会话。
struct MigrationTransfer {
    private(set) var id: UUID?
    private(set) var expected = 0
    private var received = 0
    private var pending: Int?
    private var finishing = false

    /// 启动一次新的分块迁移传输并分配会话 `UUID`；若已有活跃传输或总字节越界则返回 `false`。
    mutating func begin(total: Int) -> Bool {
        guard id == nil, total >= 22, total <= MigrationPolicy.maxBytes else { return false }
        self = MigrationTransfer()
        id = UUID()
        expected = total
        return true
    }

    /// 预留下一段待写分块配额，校验累计进度单调递增、单块不超限且 Base64 字节数严格吻合。
    mutating func reserve(encoded: String, loaded: Int, total: Int) -> (id: UUID, size: Int)? {
        guard let id, !finishing, pending == nil, total == expected, loaded > received, loaded <= total,
              loaded - received <= MigrationPolicy.chunkBytes else { return nil }
        let size = loaded - received
        guard encoded.utf8.count == ((size + 2) / 3) * 4 else { return nil }
        pending = loaded
        return (id, size)
    }

    /// 确认指定 `transfer` 的在途分块已成功写入磁盘，推进已接收字节游标。
    mutating func acknowledge(_ transfer: UUID) -> Bool {
        guard let pending, id == transfer, !finishing else { return false }
        received = pending
        self.pending = nil
        return true
    }

    /// 在全部预期字节均已确认且无在途分块时将传输标记为完成态并返回会话 `UUID`。
    mutating func finish(total: Int) -> UUID? {
        guard let id, !finishing, received == total, total == expected, pending == nil else { return nil }
        finishing = true
        return id
    }

    /// 为单次整包 Base64 消息预留一次性传输会话并直接置为 `finishing` 状态。
    mutating func reserveSingle(_ encoded: String) -> UUID? {
        guard id == nil, !encoded.isEmpty, encoded.utf8.count <= ((MigrationPolicy.singleMessageBytes + 2) / 3) * 4 else { return nil }
        id = UUID()
        finishing = true
        return id
    }
}
