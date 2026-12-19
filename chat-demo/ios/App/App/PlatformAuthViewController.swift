/// 模块职责：iOS 端 DeepSeek 开放平台（platform.deepseek.com）OAuth2 PKCE 原生模态授权控制器，对齐 Android `PlatformAuthActivity`。
/// 调用链与依赖：上游由 `DeepSeekMigrationPlugin.startPlatformAuth` 以全屏模态弹出并通过 `onResult` 闭包回传授权结果；
/// 下游依赖 CryptoKit（SHA-256 PKCE 摘要）、Security（`SecRandomCopyBytes`）、WebKit（`WKWebView`）与 `URLSession`。
/// 核心约束：
/// 1. 严格使用 32 字节密码学随机数生成 PKCE `code_verifier` 与 OAuth `state`，通过 S256 挑战码防止授权码劫持；
/// 2. 校验服务端返回的 `authorize_url` 必须以 `https://platform.deepseek.com/dsh/authorize` 为前缀，阻断开放重定向；
/// 3. 在 `WKNavigationDelegate` 中拦截本地回环 `http://127.0.0.1:<port>/oauth/callback` 取消真实跳转并换取 token；
/// 4. 若用户主动关闭或授权未完成退出，后台发送 `auth_cancel` 通知服务端作废本次挂起授权。
import CryptoKit
import UIKit
import WebKit

/// DeepSeek 开放平台 PKCE 授权登录页，对齐 Android 端 PlatformAuthActivity。
/// auth_init / auth_exchange / auth_cancel 直连 platform.deepseek.com，
/// redirect_uri 使用 http://127.0.0.1:<端口>/oauth/callback 并由 WKNavigationDelegate 拦截。
final class PlatformAuthViewController: UIViewController, WKNavigationDelegate {
    private static let platformOrigin = "https://platform.deepseek.com"
    private static let clientVersion = "0.2.2"
    private static let deviceIdKey = "dsapp_platform_auth.device_id"

    /// 授权结束后回调：token 非空为成功；error 非空为失败；均为 nil 为用户取消。
    var onResult: ((_ token: String?, _ accountLabel: String?, _ error: String?) -> Void)?

    private var webView: WKWebView?
    private var statusLabel: UILabel!
    private var verifier: String?
    private var state: String?
    private var redirectUri: String?
    private var authorizeId: String?
    private var exchanging = false
    private var completed = false

    /// 按系统首选语言映射开放平台接口所需的区域码（`zh_CN` 或 `en_US`）。
    private static func wireLocale() -> String {
        let lang = Locale.current.languageCode ?? "zh"
        return lang.lowercased().hasPrefix("zh") ? "zh_CN" : "en_US"
    }

    /// 构造开放平台鉴权 API 统一客户端标识与时区请求头字典。
    private static func clientHeaders() -> [String: String] {
        [
            "x-client-bundle-id": "",
            "x-client-platform": "web",
            "x-client-version": clientVersion,
            "x-client-locale": wireLocale(),
            "x-client-timezone-offset": String(TimeZone.current.secondsFromGMT()),
            "Content-Type": "application/json",
        ]
    }

    /// 使用系统安全随机源生成指定字节数的无填充 Base64URL 字符串。
    private static func randomBase64Url(_ byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 计算输入字符串的 SHA-256 哈希并编码为无填充 Base64URL（用于 PKCE `code_challenge`）。
    private static func sha256Base64Url(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 读取或初始化持久化于 `UserDefaults` 的开放平台逻辑设备 UUID。
    private static func deviceId() -> String {
        if let existing = UserDefaults.standard.string(forKey: deviceIdKey), !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString
        UserDefaults.standard.set(created, forKey: deviceIdKey)
        return created
    }

    /// 构建顶部暗色状态导航栏与清洗过 User-Agent 的授权 `WKWebView`，并启动 PKCE 握手。
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let banner = UIView()
        banner.backgroundColor = UIColor(red: 0x18 / 255, green: 0x18 / 255, blue: 0x1B / 255, alpha: 1)
        banner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(banner)

        statusLabel = UILabel()
        statusLabel.text = "正在连接 DeepSeek 开放平台..."
        statusLabel.textColor = .white
        statusLabel.font = .systemFont(ofSize: 13)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        banner.addSubview(statusLabel)

        let closeButton = UIButton(type: .system)
        closeButton.setTitle("关闭", for: .normal)
        closeButton.setTitleColor(.white, for: .normal)
        closeButton.titleLabel?.font = .systemFont(ofSize: 13)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        banner.addSubview(closeButton)

        let config = WKWebViewConfiguration()
        let wv = WKWebView(frame: .zero, configuration: config)
        // 去掉 WebView "; wv" 标记，避免第三方 OAuth 登录被拦截
        if let base = wv.value(forKey: "userAgent") as? String ?? wv.customUserAgent {
            wv.customUserAgent = base.replacingOccurrences(of: "; wv)", with: ")")
                .replacingOccurrences(of: "; wv", with: "")
        }
        wv.navigationDelegate = self
        wv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(wv)
        webView = wv

        NSLayoutConstraint.activate([
            banner.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            banner.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 14),
            statusLabel.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            closeButton.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -8),
            closeButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            banner.heightAnchor.constraint(equalToConstant: 44),
            wv.topAnchor.constraint(equalTo: banner.bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            wv.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        startPkceInit()
    }

    /// 用户点击顶部「关闭」按钮取消授权。
    @objc private func closeTapped() {
        finish(token: nil, label: nil)
    }

    /// 生成单次 PKCE 凭证并调用 `auth_init` 获取授权页地址，校验前缀安全后在主线程加载授权页面。
    private func startPkceInit() {
        let verifier = Self.randomBase64Url(32)
        let state = Self.randomBase64Url(32)
        let challenge = Self.sha256Base64Url(verifier)
        let port = 30000 + Int(arc4random_uniform(25000))
        let redirectUri = "http://127.0.0.1:\(port)/oauth/callback"
        self.verifier = verifier
        self.state = state
        self.redirectUri = redirectUri

        let body: [String: Any] = [
            "code_challenge": challenge,
            "code_challenge_method": "S256",
            "state": state,
            "redirect_uri": redirectUri,
            "locale": Self.wireLocale(),
            "login_source": "web",
        ]

        Task {
            do {
                let bizData = try await postPlatform("auth_init", body: body)
                guard let authUrl = bizData["authorize_url"] as? String,
                      authUrl.hasPrefix("\(Self.platformOrigin)/dsh/authorize") else {
                    throw NSError(domain: "PlatformAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unexpected authorize_url"])
                }
                authorizeId = bizData["authorize_id"] as? String
                await MainActor.run {
                    statusLabel.text = "请登录并授权 Nuwa 使用你的 DeepSeek API 账号"
                    if let url = URL(string: authUrl) {
                        webView?.load(URLRequest(url: url))
                    }
                }
            } catch {
                await MainActor.run {
                    statusLabel.text = "连接开放平台失败，请检查网络后重试"
                }
                finish(token: nil, label: nil, error: error.localizedDescription)
            }
        }
    }

    /// 拦截回环 `redirect_uri` 跳转，校验 `state` 防重放与防并发后提取 `code` 进入令牌换取流程。
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let urlString = navigationAction.request.url?.absoluteString,
              let redirect = redirectUri,
              urlString.hasPrefix(redirect) else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        if exchanging || completed {
            return
        }
        let queryItems = URLComponents(string: urlString)?.queryItems ?? []
        let query = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value ?? "") })
        guard query["state"] == state, let code = query["code"], !code.isEmpty else {
            showToast("授权回调校验失败，请重试")
            return
        }
        exchanging = true
        statusLabel.text = "授权成功，正在获取账号令牌..."
        Task { await exchange(code) }
    }

    /// 调用 `auth_exchange` 将授权码与 `code_verifier` 换取为用户访问令牌；失败时重置状态并重新发起 PKCE 初始化。
    private func exchange(_ code: String) async {
        do {
            let body: [String: Any] = [
                "code": code,
                "code_verifier": verifier ?? "",
                "redirect_uri": redirectUri ?? "",
                "device_id": Self.deviceId(),
                "device_model": "\(UIDevice.current.model)-\(UIDevice.current.name)",
                "os_version": "iOS \(UIDevice.current.systemVersion)",
            ]
            let bizData = try await postPlatform("auth_exchange", body: body)
            guard let token = bizData["token"] as? String, !token.isEmpty else {
                throw NSError(domain: "PlatformAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "empty token"])
            }
            let label = extractLabel(bizData["user"] as? [String: Any])
            completed = true
            finish(token: token, label: label)
        } catch {
            exchanging = false
            await MainActor.run {
                statusLabel.text = "换取账号令牌失败，正在刷新授权页面..."
            }
            await MainActor.run { startPkceInit() }
        }
    }

    /// 按用户昵称、手机号、邮箱顺序提取可读的开放平台账号展示名称。
    private func extractLabel(_ user: [String: Any]?) -> String {
        if let idProfile = user?["id_profile"] as? [String: Any],
           let name = idProfile["name"] as? String,
           !name.trimmingCharacters(in: .whitespaces).isEmpty {
            return name.trimmingCharacters(in: .whitespaces)
        }
        for key in ["mobile", "mobile_number", "email"] {
            if let val = user?[key] as? String, !val.trimmingCharacters(in: .whitespaces).isEmpty {
                return val.trimmingCharacters(in: .whitespaces)
            }
        }
        return "DeepSeek API 账号"
    }

    /// 调用开放平台 `/auth-api/v0/dsh/<method>` 接口并校验 HTTP 2xx、外层 `code == 0` 与业务层 `biz_code == 0`。
    private func postPlatform(_ method: String, body: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "\(Self.platformOrigin)/auth-api/v0/dsh/\(method)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        Self.clientHeaders().forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "PlatformAuth", code: (response as? HTTPURLResponse)?.statusCode ?? -1, userInfo: nil)
        }
        guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              (envelope["code"] as? Int) == 0 else {
            throw NSError(domain: "PlatformAuth", code: -2, userInfo: nil)
        }
        guard let bizData = envelope["data"] as? [String: Any],
              (bizData["biz_code"] as? Int) == 0 else {
            throw NSError(domain: "PlatformAuth", code: -3, userInfo: nil)
        }
        return bizData["biz_data"] as? [String: Any] ?? [:]
    }

    private func showToast(_ text: String) {
        statusLabel.text = text
    }

    /// 关闭模态授权页并回调 `onResult`；若尚未完成换取令牌则异步补发 `auth_cancel` 清理服务端授权上下文。
    private func finish(token: String?, label: String?, error: String? = nil) {
        // 中途退出时对齐 Android：通知平台取消本次授权
        if !completed, let cancelId = authorizeId, let verifier {
            let body: [String: Any] = ["authorize_id": cancelId, "code_verifier": verifier]
            Task.detached { try? await self.postPlatform("auth_cancel", body: body) }
        }
        dismiss(animated: true) { [weak self] in
            self?.onResult?(token, label, error)
        }
    }
}
