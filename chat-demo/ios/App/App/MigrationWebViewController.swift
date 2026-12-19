/// 模块职责：iOS 端 DeepSeek 历史导出 ZIP 持久化待导入队列（`PendingMigrationExports`）与官方网页自动辅助迁移模态控制器（`MigrationWebViewController`）。
/// 调用链与依赖：上游由 `DeepSeekMigrationPlugin` 的 `openExportBrowser`、`consumePendingExport` 与 `clearPendingExport` 调用；
/// 下游依赖 `WKWebView`、`WKDownloadDelegate`、`WKScriptMessageHandler` 以及应用沙盒 `Application Support/PendingMigrationExports` 目录（排除出 iCloud 系统备份）。
/// 核心约束：
/// 1. `PendingMigrationExports` 标注 `@MainActor`，所有发布、查询与清理均在主线程串行执行，避免与 `openExportBrowser` 回调及窗口聚焦恢复产生并发误删；
/// 2. 临时下载分片写入 `temporaryDirectory/<UUID>.part`，仅当完整移动为 `UUID.zip` 后才对前端消费可见；
/// 3. `clear` 必须同时校验合法 `UUID.zip` 格式、常规文件属性及 `expectedPath` 精确一致，并兼容迁移旧版固定路径 `pending_migration.zip`。
import UIKit
import WebKit

/// 只有已经完整移入目录的 UUID.zip 才能进入导入队列。所有队列操作在主线程串行执行。
@MainActor
enum PendingMigrationExports {
    private static let defaults = UserDefaults.standard
    private static let fallbackName = "deepseek_data.zip"

    /// 创建并返回位于 `Application Support/PendingMigrationExports` 且已标记 `isExcludedFromBackup = true` 的队列存储目录。
    private static func directory() throws -> URL {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
        var dir = root.appendingPathComponent("PendingMigrationExports", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        return dir
    }

    /// 在系统临时目录下生成唯一 `.part` 下载暂存文件路径。
    static func staging() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".part")
    }

    /// 将下载完毕的暂存文件移入持久化队列目录（命名为 `<UUID>.zip`）并保存原始展示文件名。
    static func publish(_ file: URL, name: String) throws -> URL {
        let id = UUID().uuidString + ".zip"
        let target = try directory().appendingPathComponent(id)
        try FileManager.default.moveItem(at: file, to: target)
        defaults.set(name, forKey: "pending.name." + id)
        return target
    }

    /// 读取队列文件关联的原始展示名称，缺失时回退为 `deepseek_data.zip`。
    static func displayName(_ file: URL) -> String {
        defaults.string(forKey: "pending.name." + file.lastPathComponent) ?? fallbackName
    }

    /// 校验队列项 ID 是否符合 `<UUID>.zip` 规范。
    private static func validId(_ id: String) -> Bool {
        id.hasSuffix(".zip") && UUID(uuidString: String(id.dropLast(4))) != nil
    }

    /// 扫描队列目录并返回修改时间最新（且不在 `excluded` 排除集合内）的待导入 ZIP 文件，同时安全接管旧版固定路径遗留文件。
    static func latest(excluding excluded: Set<String> = []) throws -> URL? {
        let manager = FileManager.default
        // 旧壳使用临时目录固定路径。迁移时仅接纳该固定文件，绝不按任意偏好路径删除。
        if let old = defaults.string(forKey: MigrationWebViewController.keyPendingPath),
           URL(fileURLWithPath: old).lastPathComponent == "pending_migration.zip" {
            let file = manager.temporaryDirectory.appendingPathComponent("pending_migration.zip")
            if manager.fileExists(atPath: file.path) {
                let name = defaults.string(forKey: MigrationWebViewController.keyPendingName) ?? fallbackName
                _ = try publish(file, name: name)
                defaults.removeObject(forKey: MigrationWebViewController.keyPendingPath)
                defaults.removeObject(forKey: MigrationWebViewController.keyPendingName)
            }
        }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        let items = try manager.contentsOfDirectory(at: directory(), includingPropertiesForKeys: Array(keys))
        var chosen: URL?
        var newest = Date.distantPast
        for file in items where validId(file.lastPathComponent) && !excluded.contains(file.lastPathComponent) {
            let values = try file.resourceValues(forKeys: keys)
            guard values.isRegularFile == true else { continue }
            let date = values.contentModificationDate ?? Date.distantPast
            if date >= newest {
                newest = date
                chosen = file
            }
        }
        return chosen
    }

    /// 在前端成功提交至 IndexedDB 后校验 `id` 与 `expectedPath` 一致性并删除对应的队列 ZIP 文件。
    static func clear(id: String?, expectedPath: String?) throws -> Bool {
        guard let id, validId(id), let expectedPath else { return false }
        let target = try directory().appendingPathComponent(id)
        guard target.path == expectedPath, FileManager.default.fileExists(atPath: target.path) else { return false }
        let attributes = try target.resourceValues(forKeys: [.isRegularFileKey])
        guard attributes.isRegularFile == true else { return false }
        try FileManager.default.removeItem(at: target)
        defaults.removeObject(forKey: "pending.name." + id)
        return true
    }
}

/// 弱引用包装 `WKScriptMessageHandler`，阻断 `WKUserContentController` 对视图控制器的强引用环。
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(_ delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

/// DeepSeek 官方历史一键迁移页，对齐 Android 端 MigrationWebViewActivity。
/// 内嵌 WKWebView 打开 chat.deepseek.com，登录后自动点击「设置 → 数据管理 → 导出 → 下载」，
/// 拦截 blob / HTTP 下载，以独立文件加入持久化队列。
final class MigrationWebViewController: UIViewController, WKNavigationDelegate, WKScriptMessageHandler, WKDownloadDelegate {
    static let prefsName = "dsapp_migration"
    static let keyPendingPath = "pending_path"
    static let keyPendingName = "pending_name"
    private static let targetUrl = "https://chat.deepseek.com/"

    var onResult: ((_ filePath: String?, _ fileName: String?) -> Void)?

    private var webView: WKWebView?
    private var guideLabel: UILabel!
    private var loginPollTimer: Timer?
    private var completed = false
    private var autoExportTriggered = false
    private var stagedDownloads: [ObjectIdentifier: URL] = [:]

    /// 初始化顶部蓝色引导操作栏、注册了 `iOSMigrationBridge` 与 `blobClickHookJs` 的 `WKWebView` 并启动登录态轮询定时器。
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let banner = UIView()
        banner.backgroundColor = UIColor(red: 0x1D / 255, green: 0x4E / 255, blue: 0xD8 / 255, alpha: 1)
        banner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(banner)

        guideLabel = UILabel()
        guideLabel.text = "请先登录 DeepSeek 账号，登录成功后将自动辅助导出"
        guideLabel.textColor = .white
        guideLabel.font = .systemFont(ofSize: 12.5)
        guideLabel.lineBreakMode = .byTruncatingTail
        guideLabel.translatesAutoresizingMaskIntoConstraints = false
        banner.addSubview(guideLabel)

        let autoButton = UIButton(type: .system)
        autoButton.setTitle("自动导出", for: .normal)
        autoButton.setTitleColor(.white, for: .normal)
        autoButton.titleLabel?.font = .systemFont(ofSize: 12.5)
        autoButton.translatesAutoresizingMaskIntoConstraints = false
        autoButton.addTarget(self, action: #selector(autoExportTapped), for: .touchUpInside)
        banner.addSubview(autoButton)

        let closeButton = UIButton(type: .system)
        closeButton.setTitle("关闭", for: .normal)
        closeButton.setTitleColor(.white, for: .normal)
        closeButton.titleLabel?.font = .systemFont(ofSize: 12.5)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        banner.addSubview(closeButton)

        let config = WKWebViewConfiguration()
        config.userContentController.add(WeakScriptMessageHandler(self), name: "iOSMigrationBridge")
        // blob: 下载点击兜底拦截（decidePolicyFor 也会拦截，此处更早接管拿到文件名）
        let clickHook = WKUserScript(
            source: MigrationWebViewController.blobClickHookJs,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(clickHook)

        let wv = WKWebView(frame: .zero, configuration: config)
        #if DEBUG
        if #available(iOS 16.4, *) { wv.isInspectable = true }
        #endif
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
            banner.heightAnchor.constraint(equalToConstant: 44),
            guideLabel.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 12),
            guideLabel.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            guideLabel.trailingAnchor.constraint(lessThanOrEqualTo: autoButton.leadingAnchor, constant: -8),
            autoButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -4),
            autoButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            closeButton.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -8),
            closeButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            wv.topAnchor.constraint(equalTo: banner.bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            wv.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        if let url = URL(string: Self.targetUrl) {
            wv.load(URLRequest(url: url))
        }
        loginPollTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            self?.checkLoginState()
        }
    }

    @objc private func closeTapped() {
        completed = true
        finish(filePath: nil, fileName: nil)
    }

    @objc private func autoExportTapped() {
        guideLabel.text = "正在尝试自动点击导出，请稍候..."
        runAutoExportScript(manualTrigger: true)
    }

    // MARK: - 登录态检测（对齐 Android checkLoginState）

    /// 周期性在 `chat.deepseek.com` 页面检测是否已处于登录后的主对话视图，检测到后回传 `onLoggedIn` 触发自动导出。
    private func checkLoginState() {
        guard webView != nil, !autoExportTriggered, !completed else { return }
        let js = """
        (function(){
            if (location.hostname !== 'chat.deepseek.com') return;
            var p = location.pathname || '';
            if (p.indexOf('sign_in') >= 0 || p.indexOf('login') >= 0) return;
            var hasInput = !!document.querySelector('textarea');
            var hasPassInput = !!document.querySelector('input[type="password"]');
            if (hasInput && !hasPassInput) {
                window.webkit.messageHandlers.iOSMigrationBridge.postMessage({event:'onLoggedIn'});
            }
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - 自动导出脚本（对齐 Android runAutoExportScript）

    /// 向网页注入 700ms 间隔的自动点击状态机脚本，依次导航进入数据管理面板并触发导出与下载。
    private func runAutoExportScript(manualTrigger: Bool) {
        guard webView != nil, !completed else { return }
        let resetJs = manualTrigger
            ? "if (window.__dsappAutoExportTimer) { clearInterval(window.__dsappAutoExportTimer); window.__dsappAutoExportTimer = null; } window.__dsappAutoExportRunning = false;"
            : ""
        let js = """
        (function(){
        \(resetJs)
        if (window.__dsappAutoExportRunning) return;
        window.__dsappAutoExportRunning = true;
        var bridge = function(payload) {
            try { window.webkit.messageHandlers.iOSMigrationBridge.postMessage(payload); } catch (e) {}
        };
        var triggerClick = function(el) {
            if (!el) return false;
            var target = (el.closest && el.closest('button, [role="button"], [role="menuitem"], [role="tab"], [tabindex="0"], a')) || el;
            if (!target || typeof target.click !== 'function') return false;
            try { target.scrollIntoView({ block: 'nearest', inline: 'center' }); } catch (e) {}
            target.click();
            return true;
        };
        var findVisibleByText = function(patterns, excludeDanger) {
            var nodes = Array.from(document.querySelectorAll('button, [role="button"], [role="menuitem"], [role="tab"], [tabindex="0"], a, li, div, span'));
            var best = null;
            var bestLen = 999;
            var bestArea = 999999999;
            for (var i = 0; i < nodes.length; i++) {
                var el = nodes[i];
                var rect = el.getBoundingClientRect();
                if (rect.width <= 0 || rect.height <= 0) continue;
                var text = (el.innerText || '').trim();
                var label = (el.getAttribute && (el.getAttribute('aria-label') || el.getAttribute('title') || '') || '').trim();
                if (label && (!text || text.length > 32 || !patterns.some(function(p){ return p.test(text); }))) { text = label; }
                if (!text || text.length > 32) continue;
                if (excludeDanger && /^(删除|Delete)$/i.test(text)) continue;
                for (var j = 0; j < patterns.length; j++) {
                    if (patterns[j].test(text)) {
                        var area = rect.width * rect.height;
                        if (text.length < bestLen || (text.length === bestLen && area < bestArea)) {
                            best = el;
                            bestLen = text.length;
                            bestArea = area;
                        }
                        break;
                    }
                }
            }
            return best;
        };
        var clickHamburger = function() {
            var els = Array.from(document.querySelectorAll('[tabindex="0"], button, [role="button"], div'));
            var best = null;
            var bestArea = 999999;
            for (var i = 0; i < els.length; i++) {
                var el = els[i];
                var r = el.getBoundingClientRect();
                if (r.width >= 20 && r.width <= 72 && r.height >= 20 && r.height <= 72 && r.left >= 0 && r.left < 80 && r.top >= 0 && r.top < 110 && el.querySelector('svg')) {
                    var area = r.width * r.height;
                    if (area < bestArea) { best = el; bestArea = area; }
                }
            }
            return triggerClick(best);
        };
        var clickProfileBar = function() {
            var els = Array.from(document.querySelectorAll('[tabindex="0"], button, [role="button"]'));
            for (var i = 0; i < els.length; i++) {
                var el = els[i];
                if (el.tagName === 'A') continue;
                var r = el.getBoundingClientRect();
                if (r.width >= 120 && r.width <= 340 && r.height >= 32 && r.height <= 80 && r.left >= 0 && r.left < 80 && r.bottom > window.innerHeight - 90) {
                    return triggerClick(el);
                }
            }
            return false;
        };
        var ticks = 0;
        var exportClicked = false;
        var lastSection = '';
        var lastAction = '';
        var lastActionTick = -10;
        var timer = setInterval(function() {
            try {
                ticks++;
                var maxTicks = exportClicked ? 260 : 30;
                if (ticks > maxTicks) {
                    clearInterval(timer);
                    window.__dsappAutoExportTimer = null;
                    window.__dsappAutoExportRunning = false;
                    bridge({event:'onAutoExportTimeout'});
                    return;
                }
                var confirmBtn = findVisibleByText([/^(确认导出|确认|确定|Confirm)$/i], true);
                if (confirmBtn && triggerClick(confirmBtn)) {
                    bridge({event:'onStep', msg:'Clicked Confirm'});
                    return;
                }
                if (lastSection === 'data' || findVisibleByText([/导出所有历史对话|Export all/i], true)) {
                    var dlBtn = findVisibleByText([/^(下载|Download)$/i], true);
                    if (dlBtn && triggerClick(dlBtn)) {
                        bridge({event:'onStep', msg:'Clicked Download'});
                        clearInterval(timer);
                        window.__dsappAutoExportTimer = null;
                        window.__dsappAutoExportRunning = false;
                        return;
                    }
                    if (!exportClicked) {
                        var expBtn = findVisibleByText([/^(导出数据|导出|Export Data|Export)$/i], true);
                        if (expBtn && triggerClick(expBtn)) {
                            exportClicked = true;
                            bridge({event:'onStep', msg:'Clicked Export'});
                            bridge({event:'onWaitingExport'});
                            return;
                        }
                    }
                    return;
                }
                if (findVisibleByText([/^(通用设置|账号管理|General|Account)$/i], true) || findVisibleByText([/^(数据管理|Data Controls|Data management|Data)$/i], true)) {
                    var dataTab = findVisibleByText([/^(数据管理|Data Controls|Data management|Data)$/i], true);
                    if (dataTab && triggerClick(dataTab)) {
                        lastSection = 'data';
                        bridge({event:'onStep', msg:'Clicked Data tab'});
                        return;
                    }
                }
                var settingsItem = findVisibleByText([/^(系统设置|Settings)$/i], true);
                if (settingsItem && triggerClick(settingsItem)) {
                    bridge({event:'onStep', msg:'Clicked System Settings'});
                    return;
                }
                if (findVisibleByText([/^(开启新对话|New chat)$/i], true)) {
                    if (lastAction !== 'profile' || ticks - lastActionTick >= 3) {
                        if (clickProfileBar()) {
                            lastAction = 'profile';
                            lastActionTick = ticks;
                            bridge({event:'onStep', msg:'Clicked Profile bar'});
                        }
                    }
                    return;
                }
                if (lastAction !== 'hamburger' || ticks - lastActionTick >= 3) {
                    if (clickHamburger()) {
                        lastAction = 'hamburger';
                        lastActionTick = ticks;
                        bridge({event:'onStep', msg:'Clicked Hamburger'});
                    }
                }
            } catch (err) {
                bridge({event:'onStep', msg:'ERR: ' + err});
            }
        }, 700);
        window.__dsappAutoExportTimer = timer;
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - blob 下载接管

    /// document 起始注入：拦截 a[download] 的 blob 点击，直接 fetch 转 base64 回传。
    private static let blobClickHookJs = """
    (function(){
        if (window.__dsappBlobHookInstalled) return;
        window.__dsappBlobHookInstalled = true;
        var bridge = function(payload) {
            try { window.webkit.messageHandlers.iOSMigrationBridge.postMessage(payload); } catch (e) {}
        };
        document.addEventListener('click', function(e) {
            try {
                var node = e.target;
                var a = node && node.closest ? node.closest('a[download], a[href^="blob:"]') : null;
                if (!a) return;
                var href = a.href || '';
                if (!href.startsWith('blob:')) return;
                e.preventDefault();
                e.stopPropagation();
                var name = (a.getAttribute('download') || 'deepseek_data.zip');
                fetch(href).then(function(r){ return r.blob(); }).then(function(b){
                    var rd = new FileReader();
                    rd.onloadend = function(){
                        var s = rd.result || '';
                        var i = s.indexOf(',');
                        bridge({event:'onBlobDownloaded', data: i >= 0 ? s.slice(i+1) : s, name: name});
                    };
                    rd.readAsDataURL(b);
                }).catch(function(err){ bridge({event:'onBlobError', error: String(err)}); });
            } catch (err) {}
        }, true);
    })();
    """

    /// decidePolicyFor 兜底：WKWebView 对 blob: 导航也可能走到这里。
    private func fetchBlobUrl(_ urlString: String, suggestedName: String) {
        guard let encoded = urlString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return }
        let js = """
        (function(){
            var bridge = function(payload) {
                try { window.webkit.messageHandlers.iOSMigrationBridge.postMessage(payload); } catch (e) {}
            };
            fetch(decodeURIComponent('\(encoded)'))
            .then(function(r){ return r.blob(); })
            .then(function(b){
                var rd = new FileReader();
                rd.onloadend = function(){
                    var s = rd.result || '';
                    var i = s.indexOf(',');
                    bridge({event:'onBlobDownloaded', data: i >= 0 ? s.slice(i+1) : s, name: '\(suggestedName)'});
                };
                rd.readAsDataURL(b);
            })
            .catch(function(e){ bridge({event:'onBlobError', error: String(e)}); });
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - 源站安全与 ZIP 魔数校验

    /// 校验 URL 是否为受信任的 `https://chat.deepseek.com` 默认 443 源。
    private static func isTrustedChatUrl(_ url: URL?) -> Bool {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host?.lowercased(),
              host == "chat.deepseek.com",
              url.port == nil || url.port == 443 else {
            return false
        }
        return true
    }

    /// 校验 URL 是否为允许承接导出包重定向下载的华为云 OBS HTTPS 443 地址（`*.myhuaweicloud.com`）。
    private static func isTrustedHuaweiObsUrl(_ url: URL?) -> Bool {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host?.lowercased(),
              host.count > ".myhuaweicloud.com".count,
              host.hasSuffix(".myhuaweicloud.com"),
              url.port == nil || url.port == 443 else {
            return false
        }
        return true
    }

    /// 校验 `WKSecurityOrigin` 是否精确匹配 `https://chat.deepseek.com`（端口 0 或 443）。
    private static func isTrustedSecurityOrigin(_ origin: WKSecurityOrigin) -> Bool {
        origin.protocol.lowercased() == "https"
            && origin.host.lowercased() == "chat.deepseek.com"
            && (origin.port == 0 || origin.port == 443)
    }

    /// 校验内存字节头部是否为标准 ZIP Local File Header 魔数（`PK\x03\x04`）。
    private static func isZipMagic(_ data: Data) -> Bool {
        data.count >= 4
            && data[data.startIndex] == 0x50
            && data[data.startIndex + 1] == 0x4B
            && data[data.startIndex + 2] == 0x03
            && data[data.startIndex + 3] == 0x04
    }

    /// 读取磁盘文件前 4 字节校验是否为标准 ZIP 魔数（`PK\x03\x04`）。
    private static func isZipMagic(at fileURL: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4) else { return false }
        return isZipMagic(header)
    }

    // MARK: - WKNavigationDelegate

    /// 拦截 `blob:` 导航动作（仅限受信任源）并限制顶层导航至 `https://chat.deepseek.com` 或华为云 OBS 导出下载跳转。
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let reqUrl = navigationAction.request.url
        if let urlString = reqUrl?.absoluteString, urlString.lowercased().hasPrefix("blob:") {
            decisionHandler(.cancel)
            if urlString.lowercased().hasPrefix("blob:https://chat.deepseek.com/"),
               Self.isTrustedChatUrl(webView.url) {
                fetchBlobUrl(urlString, suggestedName: "deepseek_data.zip")
            }
            return
        }
        let isMainFrame = navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == true
        if isMainFrame {
            if Self.isTrustedChatUrl(reqUrl) || (Self.isTrustedHuaweiObsUrl(reqUrl) && Self.isTrustedChatUrl(webView.url)) {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
            return
        }
        decisionHandler(.allow)
    }

    /// 识别附件响应（`attachment` / `application/zip` / `.zip`）并交由 `WKDownload` 原生下载管线接管落盘；拦截华为云 OBS 非附件顶层渲染。
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        let response = navigationResponse.response
        let mime = response.mimeType ?? ""
        let disposition = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        let path = response.url?.path.lowercased() ?? ""
        let isAttachment = disposition.lowercased().contains("attachment")
            || mime == "application/zip"
            || mime == "application/octet-stream"
            || path.hasSuffix(".zip")
        if isAttachment {
            if Self.isTrustedChatUrl(response.url) || Self.isTrustedHuaweiObsUrl(response.url) {
                decisionHandler(.download)
            } else {
                decisionHandler(.cancel)
            }
            return
        }
        if navigationResponse.isForMainFrame && !Self.isTrustedChatUrl(response.url) {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if !autoExportTriggered {
            checkLoginState()
        }
    }

    // MARK: - WKDownloadDelegate（HTTP/HTTPS 附件落盘）

    /// 为 `WKDownload` 分配唯一 `.part` 临时落盘目标路径。
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard !completed else { return nil }
        let destination = PendingMigrationExports.staging()
        stagedDownloads[ObjectIdentifier(download)] = destination
        return destination
    }

    /// HTTP 附件下载完成后取出暂存路径并发布至待导入队列。
    func downloadDidFinish(_ download: WKDownload) {
        guard let staged = stagedDownloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        finishWithFile(staged, fileName: "deepseek_data.zip")
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        if let staged = stagedDownloads.removeValue(forKey: ObjectIdentifier(download)) {
            try? FileManager.default.removeItem(at: staged)
        }
        guideLabel.text = "下载接管失败，请重试"
    }

    // MARK: - JS 桥回调

    /// 处理网页脚本发往 `iOSMigrationBridge` 的消息（严格校验主帧与 `https://chat.deepseek.com` 安全源）。
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "iOSMigrationBridge",
              !completed,
              message.frameInfo.isMainFrame,
              Self.isTrustedSecurityOrigin(message.frameInfo.securityOrigin),
              Self.isTrustedChatUrl(message.webView?.url ?? webView?.url) else { return }
        guard let body = message.body as? [String: Any], let event = body["event"] as? String else { return }
        switch event {
        case "onLoggedIn":
            if autoExportTriggered || completed { return }
            autoExportTriggered = true
            DispatchQueue.main.async { [weak self] in
                self?.guideLabel.text = "已检测到登录，正在自动打开设置并导出..."
                self?.runAutoExportScript(manualTrigger: false)
            }
        case "onStep":
            break
        case "onWaitingExport":
            DispatchQueue.main.async { [weak self] in
                self?.guideLabel.text = "已触发官方导出，正在等待生成导出包（约需 1-3 分钟，生成后将自动下载）..."
            }
        case "onAutoExportTimeout":
            DispatchQueue.main.async { [weak self] in
                self?.guideLabel.text = "未定位到按钮，请手动点「设置 → 数据管理 → 导出/下载」"
            }
        case "onBlobDownloaded":
            guard let base64 = body["data"] as? String,
                  let data = Data(base64Encoded: base64) else {
                guideLabel.text = "解析导出包失败"
                return
            }
            guard Self.isZipMagic(data) else {
                guideLabel.text = "导出的不是有效 ZIP 文件，请重试"
                return
            }
            let fileName = (body["name"] as? String)?.lowercased().hasSuffix(".zip") == true
                ? body["name"] as! String
                : "deepseek_data.zip"
            let dest = PendingMigrationExports.staging()
            do {
                try data.write(to: dest, options: .atomic)
                finishWithFile(dest, fileName: fileName)
            } catch {
                try? FileManager.default.removeItem(at: dest)
                guideLabel.text = "解析导出包失败"
            }
        case "onBlobError":
            guideLabel.text = "导出失败: \(body["error"] as? String ?? "")"
        default:
            break
        }
    }

    // MARK: - 收尾（对齐 Android finishWithFile：持久化待导入标记）

    /// 将已落盘的暂存导出包校验 ZIP 魔数后原子发布至 `PendingMigrationExports` 并关闭模态页回调结果；若已完成则清理多余分片。
    private func finishWithFile(_ file: URL, fileName: String) {
        guard !completed else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        guard Self.isZipMagic(at: file) else {
            try? FileManager.default.removeItem(at: file)
            guideLabel.text = "导出的不是有效 ZIP 文件，请重试"
            return
        }
        do {
            let target = try PendingMigrationExports.publish(file, name: fileName)
            completed = true
            finish(filePath: target.path, fileName: fileName)
        } catch {
            try? FileManager.default.removeItem(at: file)
            guideLabel.text = "导出包保存失败，请重试"
        }
    }

    /// 解除 `WKUserContentController` 消息处理器绑定并停止加载，释放 WebView 资源。
    private func cleanupWebView() {
        loginPollTimer?.invalidate()
        loginPollTimer = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "iOSMigrationBridge")
    }

    /// 停止登录轮询定时器、卸载 JS 桥、关闭当前模态视图控制器并在动画结束后触发单次 `onResult` 回调。
    private func finish(filePath: String?, fileName: String?) {
        cleanupWebView()
        let completion = onResult
        onResult = nil
        dismiss(animated: true) {
            completion?(filePath, fileName)
        }
    }

    deinit {
        loginPollTimer?.invalidate()
        let wv = webView
        if Thread.isMainThread {
            wv?.configuration.userContentController.removeScriptMessageHandler(forName: "iOSMigrationBridge")
        } else if let wv {
            DispatchQueue.main.async {
                wv.configuration.userContentController.removeScriptMessageHandler(forName: "iOSMigrationBridge")
            }
        }
    }
}
