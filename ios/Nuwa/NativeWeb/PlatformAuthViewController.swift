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
    private var didReportResult = false
    private var presentation = AuthPresentation()
    private var didSendCancel = false
    private var authTask: Task<Void, Never>?

    private static func wireLocale() -> String {
        let lang: String
        if #available(iOS 16.0, *) {
            lang = Locale.current.language.languageCode?.identifier ?? "zh"
        } else {
            lang = Locale.current.languageCode ?? "zh"
        }
        return lang.lowercased().hasPrefix("zh") ? "zh_CN" : "en_US"
    }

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

    private static func randomBase64Url(_ byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func sha256Base64Url(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func deviceId() -> String {
        if let existing = UserDefaults.standard.string(forKey: deviceIdKey), !existing.isEmpty {
            return existing
        }
        let created = UUID().uuidString
        UserDefaults.standard.set(created, forKey: deviceIdKey)
        return created
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .default }

    private static func dynamicColor(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { traits in traits.userInterfaceStyle == .dark ? dark : light }
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        let bgSurface = Self.dynamicColor(
            light: .white,
            dark: UIColor(red: 0x17 / 255, green: 0x17 / 255, blue: 0x1A / 255, alpha: 1)
        )
        let headerBg = Self.dynamicColor(
            light: .white,
            dark: UIColor(red: 0x1D / 255, green: 0x1E / 255, blue: 0x22 / 255, alpha: 1)
        )
        let guideStripBg = Self.dynamicColor(
            light: UIColor(red: 0xF3 / 255, green: 0xF6 / 255, blue: 0xFF / 255, alpha: 1),
            dark: UIColor(red: 0x23 / 255, green: 0x2A / 255, blue: 0x38 / 255, alpha: 1)
        )
        let labelPrimary = Self.dynamicColor(
            light: UIColor(red: 0x0F / 255, green: 0x11 / 255, blue: 0x15 / 255, alpha: 1),
            dark: UIColor(red: 0xF9 / 255, green: 0xFA / 255, blue: 0xFB / 255, alpha: 1)
        )
        let labelSecondary = Self.dynamicColor(
            light: UIColor(red: 0x52 / 255, green: 0x58 / 255, blue: 0x66 / 255, alpha: 1),
            dark: UIColor(red: 0xCF / 255, green: 0xD3 / 255, blue: 0xD6 / 255, alpha: 1)
        )
        let brandColor = Self.dynamicColor(
            light: UIColor(red: 0x39 / 255, green: 0x64 / 255, blue: 0xFE / 255, alpha: 1),
            dark: UIColor(red: 0x56 / 255, green: 0x86 / 255, blue: 0xFE / 255, alpha: 1)
        )
        let controlFill = Self.dynamicColor(
            light: UIColor(red: 0x0F / 255, green: 0x17 / 255, blue: 0x2A / 255, alpha: 0.05),
            dark: UIColor.white.withAlphaComponent(0.08)
        )
        let controlBorder = Self.dynamicColor(
            light: UIColor(red: 0x0F / 255, green: 0x17 / 255, blue: 0x2A / 255, alpha: 0.09),
            dark: UIColor.white.withAlphaComponent(0.12)
        )

        view.backgroundColor = bgSurface

        let headerWrap = UIView()
        headerWrap.backgroundColor = headerBg
        headerWrap.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(headerWrap)

        let navRow = UIView()
        navRow.translatesAutoresizingMaskIntoConstraints = false
        headerWrap.addSubview(navRow)

        let closeButton = UIButton(type: .system)
        closeButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)), for: .normal)
        closeButton.tintColor = labelPrimary
        closeButton.backgroundColor = controlFill
        closeButton.layer.cornerRadius = 17
        closeButton.layer.masksToBounds = true
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        navRow.addSubview(closeButton)

        let titleLabel = UILabel()
        titleLabel.text = "DeepSeek 账号登录"
        titleLabel.textColor = labelPrimary
        titleLabel.font = .systemFont(ofSize: 16.5, weight: .semibold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        navRow.addSubview(titleLabel)

        let statusStrip = UIView()
        statusStrip.backgroundColor = guideStripBg
        statusStrip.translatesAutoresizingMaskIntoConstraints = false
        headerWrap.addSubview(statusStrip)

        let statusDot = UIView()
        statusDot.backgroundColor = brandColor
        statusDot.layer.cornerRadius = 3
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusStrip.addSubview(statusDot)

        statusLabel = UILabel()
        statusLabel.text = "正在连接 DeepSeek 开放平台..."
        statusLabel.textColor = labelSecondary
        statusLabel.font = .systemFont(ofSize: 12.5)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusStrip.addSubview(statusLabel)

        let divider = UIView()
        divider.backgroundColor = controlBorder
        divider.translatesAutoresizingMaskIntoConstraints = false
        headerWrap.addSubview(divider)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.backgroundColor = bgSurface
        wv.navigationDelegate = self
        wv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(wv)
        webView = wv

        NSLayoutConstraint.activate([
            headerWrap.topAnchor.constraint(equalTo: view.topAnchor),
            headerWrap.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerWrap.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            navRow.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            navRow.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            navRow.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            navRow.heightAnchor.constraint(equalToConstant: 50),

            closeButton.leadingAnchor.constraint(equalTo: navRow.leadingAnchor, constant: 14),
            closeButton.centerYAnchor.constraint(equalTo: navRow.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 34),
            closeButton.heightAnchor.constraint(equalToConstant: 34),

            titleLabel.leadingAnchor.constraint(equalTo: closeButton.trailingAnchor, constant: 10),
            titleLabel.centerYAnchor.constraint(equalTo: navRow.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: navRow.trailingAnchor, constant: -14),

            statusStrip.topAnchor.constraint(equalTo: navRow.bottomAnchor),
            statusStrip.leadingAnchor.constraint(equalTo: headerWrap.leadingAnchor),
            statusStrip.trailingAnchor.constraint(equalTo: headerWrap.trailingAnchor),

            statusDot.leadingAnchor.constraint(equalTo: statusStrip.leadingAnchor, constant: 16),
            statusDot.centerYAnchor.constraint(equalTo: statusStrip.centerYAnchor),
            statusDot.widthAnchor.constraint(equalToConstant: 6),
            statusDot.heightAnchor.constraint(equalToConstant: 6),

            statusLabel.leadingAnchor.constraint(equalTo: statusDot.trailingAnchor, constant: 8),
            statusLabel.trailingAnchor.constraint(equalTo: statusStrip.trailingAnchor, constant: -16),
            statusLabel.topAnchor.constraint(equalTo: statusStrip.topAnchor, constant: 7),
            statusLabel.bottomAnchor.constraint(equalTo: statusStrip.bottomAnchor, constant: -7),

            divider.topAnchor.constraint(equalTo: statusStrip.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: headerWrap.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: headerWrap.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: headerWrap.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale),

            wv.topAnchor.constraint(equalTo: headerWrap.bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            wv.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        // 去掉 WebView "; wv" 标记（通过标准异步 JS 读取，避免私有 KVC 在 iOS 26–27 触发 NSUndefinedKeyException）
        wv.evaluateJavaScript("navigator.userAgent") { [weak self, weak wv] uaValue, _ in
            guard let self, !self.completed else { return }
            if let wv, let base = uaValue as? String, !base.isEmpty {
                let cleaned = base
                    .replacingOccurrences(of: "; wv)", with: ")")
                    .replacingOccurrences(of: "; wv", with: "")
                if cleaned != base {
                    wv.customUserAgent = cleaned
                }
            }
            if self.presentation.ready(prepared: true) { self.startPkceInit() }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !completed, presentation.ready(appeared: true) { startPkceInit() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || parent?.isBeingDismissed == true || navigationController?.isBeingDismissed == true {
            handleExternalDismissIfNeeded()
        }
    }

    @objc private func closeTapped() {
        finish(token: nil, label: nil)
    }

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

        authTask?.cancel()
        authTask = Task { [weak self] in
            guard let self, !self.completed else { return }
            do {
                let bizData = try await self.postPlatform("auth_init", body: body)
                guard !Task.isCancelled, !self.completed else { return }
                guard let authUrl = bizData["authorize_url"] as? String,
                      authUrl.hasPrefix("\(Self.platformOrigin)/dsh/authorize") else {
                    throw NSError(domain: "PlatformAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unexpected authorize_url"])
                }
                await MainActor.run { [weak self] in
                    guard let self, !self.completed else { return }
                    self.authorizeId = bizData["authorize_id"] as? String
                    self.statusLabel.text = "请登录并授权 Nuwa 使用你的 DeepSeek API 账号"
                    if let url = URL(string: authUrl) {
                        self.webView?.load(URLRequest(url: url))
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, !self.completed else { return }
                    self.statusLabel.text = "连接开放平台失败，请检查网络后重试"
                    self.finish(token: nil, label: nil, error: error.localizedDescription)
                }
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url, let redirect = redirectUri.flatMap(URL.init(string:)),
              url.scheme?.lowercased() == redirect.scheme?.lowercased(), url.host?.lowercased() == redirect.host?.lowercased(),
              url.port == redirect.port, url.path == redirect.path, url.user == nil, url.password == nil else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        if exchanging || completed {
            return
        }
        guard navigationAction.targetFrame?.isMainFrame != false else { return }
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard queryItems.filter({ $0.name == "state" }).count == 1,
              queryItems.filter({ $0.name == "code" }).count == 1 else {
            showToast("授权回调校验失败，请重试")
            return
        }
        let query = Dictionary(queryItems.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, latest in latest })
        guard query["state"] == state, let code = query["code"], !code.isEmpty else {
            showToast("授权回调校验失败，请重试")
            return
        }
        exchanging = true
        statusLabel.text = "授权成功，正在获取账号令牌..."
        authTask?.cancel()
        authTask = Task { [weak self] in
            await self?.exchange(code)
        }
    }

    private func exchange(_ code: String) async {
        guard !completed else { return }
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
            guard !Task.isCancelled, !completed else { return }
            guard let token = bizData["token"] as? String, !token.isEmpty else {
                throw NSError(domain: "PlatformAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "empty token"])
            }
            let label = extractLabel(bizData["user"] as? [String: Any])
            await MainActor.run { [weak self] in
                guard let self, !self.completed else { return }
                self.completed = true
                self.didSendCancel = true
                self.finish(token: token, label: label)
            }
        } catch {
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.completed else { return }
                self.exchanging = false
                self.statusLabel.text = "换取账号令牌失败，正在刷新授权页面..."
                self.startPkceInit()
            }
        }
    }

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

    private func postPlatform(_ method: String, body: [String: Any]) async throws -> [String: Any] {
        guard let endpointURL = URL(string: "\(Self.platformOrigin)/auth-api/v0/dsh/\(method)") else {
            throw NSError(domain: "PlatformAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效接口地址"])
        }
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        Self.clientHeaders().forEach { request.setValue($1, forHTTPHeaderField: $0) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "PlatformAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效响应"])
        }
        if http.statusCode == 429 {
            AppLogStore.shared.record(.warn, source: "platformAuth.\(method)", message: "HTTP 429 rate limited")
            throw NSError(domain: "PlatformAuth", code: 429, userInfo: [NSLocalizedDescriptionKey: "请求过于频繁，请稍后再试（HTTP 429）"])
        }
        guard (200..<300).contains(http.statusCode) else {
            AppLogStore.shared.record(.error, source: "platformAuth.\(method)", message: "HTTP \(http.statusCode)")
            throw NSError(domain: "PlatformAuth", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "开放平台授权失败（HTTP \(http.statusCode)）"])
        }
        let parsedEnvelope = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let envelope = parsedEnvelope,
              (envelope["code"] as? Int) == 0 else {
            let msg = parsedEnvelope?["msg"] as? String
            AppLogStore.shared.record(.error, source: "platformAuth.\(method)", message: msg ?? "envelope error")
            throw NSError(domain: "PlatformAuth", code: -2, userInfo: [NSLocalizedDescriptionKey: msg ?? "开放平台授权失败"])
        }
        guard let bizData = envelope["data"] as? [String: Any],
              (bizData["biz_code"] as? Int) == 0 else {
            let bizMsg = (envelope["data"] as? [String: Any])?["biz_msg"] as? String
            AppLogStore.shared.record(.error, source: "platformAuth.\(method)", message: bizMsg ?? "biz error")
            throw NSError(domain: "PlatformAuth", code: -3, userInfo: [NSLocalizedDescriptionKey: bizMsg ?? "开放平台授权校验失败"])
        }
        return bizData["biz_data"] as? [String: Any] ?? [:]
    }

    private func showToast(_ text: String) {
        statusLabel.text = text
    }

    func teardownResources(sendCancelIfNeeded: Bool) {
        if sendCancelIfNeeded && !completed && !didSendCancel,
           let cancelId = authorizeId, let verifier {
            didSendCancel = true
            let body: [String: Any] = ["authorize_id": cancelId, "code_verifier": verifier]
            let headers = Self.clientHeaders()
            let origin = Self.platformOrigin
            Task.detached(priority: .utility) {
                guard let url = URL(string: "\(origin)/auth-api/v0/dsh/auth_cancel"),
                      let httpBody = try? JSONSerialization.data(withJSONObject: body)
                else { return }
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 10
                headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
                req.httpBody = httpBody
                _ = try? await URLSession.shared.data(for: req)
            }
        }
        completed = true
        authTask?.cancel()
        authTask = nil
        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.removeFromSuperview()
            webView = nil
        }
    }

    func handleExternalDismissIfNeeded() {
        let shouldNotify = !didReportResult
        didReportResult = true
        teardownResources(sendCancelIfNeeded: true)
        if shouldNotify {
            let callback = onResult
            onResult = nil
            callback?(nil, nil, nil)
        }
    }

    private func finish(token: String?, label: String?, error: String? = nil) {
        let shouldNotify = !didReportResult
        didReportResult = true
        teardownResources(sendCancelIfNeeded: token == nil)
        let callback = onResult
        onResult = nil
        // SwiftUI owns dismissal. Report exactly once even when the sheet is
        // still appearing or another UIKit transition is already under way.
        if shouldNotify { callback?(token, label, error) }
    }
}
