/// 模块职责：实现 DeepSeek 网页端官方对话历史一键迁移（自动登录检测、自动导航至设置页触发数据导出、拦截 `blob:` 512KB 分片流式落盘或 `WKDownload` 断点续传下载，并校验 ZIP 归档合法性后交接主应用导入）。
/// 调用链与依赖：由 `DeepSeekMigrationSheet` 包装为 SwiftUI Sheet 挂载，依赖 `MigrationPolicy`、`MigrationTransfer`、`MigrationBlobStreamWriter` 执行源白名单校验、流量配额预留与后台流式写盘，完成后通过 `onResult` 与 `UserDefaults` 待导入标记通知 `ChatStore`。
/// 核心约束与不变量：`WKScriptMessageHandler` 必须通过 `WeakMigrationScriptMessageHandler` 弱引用转发以消除 `WKUserContentController` 强引用环；所有 JS 桥回调与下载重定向必须经 `MigrationPolicy` 校验主 Frame 且来源为 `https://chat.deepseek.com`；Blob 传输必须采用带背压确认（`acknowledge` -> `__dsappResumeBlob`）的分片流式写盘，严禁整包 Base64 驻留内存。

import UIKit
import WebKit

/// 打破 `WKUserContentController` 对 `MigrationWebViewController` 强引用保留环的弱引用脚本消息代理。
private final class WeakMigrationScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(_ delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    /// 将 WebKit 投递的脚本消息弱引用转发至宿主控制器。
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

/// DeepSeek 官方历史一键迁移页，对齐 Android 端 MigrationWebViewActivity (v0.1.31)。
/// 支持：
/// - clearSession：清理 deepseek.com Cookies / LocalStorage / IndexedDB 切换账号
/// - forceReExport：强制先点击「导出数据」重新生成最新导出包再下载
/// - 顶部「换号」「自动导出」「关闭」操作栏
/// - 已校验来源的导出包写入独立临时文件，验证后持久化待导入标记
final class MigrationWebViewController: UIViewController, WKNavigationDelegate, WKScriptMessageHandler, WKDownloadDelegate {
    static let prefsName = "dsapp_migration"
    static let keyPendingPath = "pending_path"
    static let keyPendingName = "pending_name"
    private static let targetUrl = "https://chat.deepseek.com/"

    var clearSessionOnStart = false
    var forceReExport = false
    var onResult: ((_ filePath: String?, _ fileName: String?) -> Void)?

    private var webView: WKWebView?
    private var guideLabel: UILabel!
    private var loginPollTimer: Timer?
    private var completed = false
    private var autoExportTriggered = false
    private var pendingStorageClear = false
    private var needsInPageStorageClear = false
    private var downloadProgressObs: NSKeyValueObservation?
    private var lastProgressLabelUpdateAt: CFTimeInterval = 0
    private var downloadRetryCount = 0
    private var downloadSuggestedName = "deepseek_data.zip"
    private let maxDownloadRetries = 3
    private var didReportResult = false
    private let blobWriter = MigrationBlobStreamWriter()
    private var transfer = MigrationTransfer()
    private var activeDownload: WKDownload?
    private var downloadDestination: URL?
    private var downloadGeneration = UUID()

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
        let brandText = Self.dynamicColor(
            light: UIColor(red: 0x39 / 255, green: 0x64 / 255, blue: 0xFE / 255, alpha: 1),
            dark: UIColor(red: 0x67 / 255, green: 0x9E / 255, blue: 0xFE / 255, alpha: 1)
        )
        let controlFill = Self.dynamicColor(
            light: UIColor(red: 0x0F / 255, green: 0x17 / 255, blue: 0x2A / 255, alpha: 0.05),
            dark: UIColor.white.withAlphaComponent(0.08)
        )
        let controlBorder = Self.dynamicColor(
            light: UIColor(red: 0x0F / 255, green: 0x17 / 255, blue: 0x2A / 255, alpha: 0.09),
            dark: UIColor.white.withAlphaComponent(0.12)
        )
        let toggleActiveFill = Self.dynamicColor(
            light: UIColor(red: 0xED / 255, green: 0xF3 / 255, blue: 0xFE / 255, alpha: 1),
            dark: UIColor(red: 0x28 / 255, green: 0x31 / 255, blue: 0x42 / 255, alpha: 1)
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
        titleLabel.text = "一键迁移"
        titleLabel.textColor = labelPrimary
        titleLabel.font = .systemFont(ofSize: 16.5, weight: .semibold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        navRow.addSubview(titleLabel)

        let switchButton = UIButton(type: .system)
        switchButton.setTitle("换号", for: .normal)
        switchButton.setTitleColor(labelPrimary, for: .normal)
        switchButton.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .medium)
        switchButton.backgroundColor = controlFill
        switchButton.layer.cornerRadius = 15
        switchButton.contentEdgeInsets = UIEdgeInsets(top: 5, left: 12, bottom: 5, right: 12)
        switchButton.translatesAutoresizingMaskIntoConstraints = false
        switchButton.addTarget(self, action: #selector(switchAccountTapped), for: .touchUpInside)
        navRow.addSubview(switchButton)

        let autoButton = UIButton(type: .system)
        autoButton.setTitle("自动导出", for: .normal)
        autoButton.setTitleColor(brandText, for: .normal)
        autoButton.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .semibold)
        autoButton.backgroundColor = toggleActiveFill
        autoButton.layer.cornerRadius = 15
        autoButton.contentEdgeInsets = UIEdgeInsets(top: 5, left: 12, bottom: 5, right: 12)
        autoButton.translatesAutoresizingMaskIntoConstraints = false
        autoButton.addTarget(self, action: #selector(autoExportTapped), for: .touchUpInside)
        navRow.addSubview(autoButton)

        let guideStrip = UIView()
        guideStrip.backgroundColor = guideStripBg
        guideStrip.translatesAutoresizingMaskIntoConstraints = false
        headerWrap.addSubview(guideStrip)

        let statusDot = UIView()
        statusDot.backgroundColor = brandColor
        statusDot.layer.cornerRadius = 3
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        guideStrip.addSubview(statusDot)

        guideLabel = UILabel()
        guideLabel.text = "请先登录 DeepSeek 账号，登录成功后将自动辅助导出"
        guideLabel.textColor = labelSecondary
        guideLabel.font = .systemFont(ofSize: 12.5)
        guideLabel.numberOfLines = 2
        guideLabel.lineBreakMode = .byTruncatingTail
        guideLabel.translatesAutoresizingMaskIntoConstraints = false
        guideStrip.addSubview(guideLabel)

        let divider = UIView()
        divider.backgroundColor = controlBorder
        divider.translatesAutoresizingMaskIntoConstraints = false
        headerWrap.addSubview(divider)

        let config = WKWebViewConfiguration()
        config.userContentController.add(WeakMigrationScriptMessageHandler(self), name: "iOSMigrationBridge")
        let clickHook = WKUserScript(
            source: MigrationWebViewController.blobClickHookJs,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(clickHook)

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.backgroundColor = bgSurface
#if DEBUG
        if #available(iOS 16.4, *) { wv.isInspectable = true }
#endif
        wv.navigationDelegate = self
        wv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(wv)
        webView = wv

        switchButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        autoButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        closeButton.setContentCompressionResistancePriority(.required, for: .horizontal)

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
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: switchButton.leadingAnchor, constant: -8),

            switchButton.trailingAnchor.constraint(equalTo: autoButton.leadingAnchor, constant: -8),
            switchButton.centerYAnchor.constraint(equalTo: navRow.centerYAnchor),
            switchButton.heightAnchor.constraint(equalToConstant: 30),

            autoButton.trailingAnchor.constraint(equalTo: navRow.trailingAnchor, constant: -14),
            autoButton.centerYAnchor.constraint(equalTo: navRow.centerYAnchor),
            autoButton.heightAnchor.constraint(equalToConstant: 30),

            guideStrip.topAnchor.constraint(equalTo: navRow.bottomAnchor),
            guideStrip.leadingAnchor.constraint(equalTo: headerWrap.leadingAnchor),
            guideStrip.trailingAnchor.constraint(equalTo: headerWrap.trailingAnchor),

            statusDot.leadingAnchor.constraint(equalTo: guideStrip.leadingAnchor, constant: 16),
            statusDot.centerYAnchor.constraint(equalTo: guideStrip.centerYAnchor),
            statusDot.widthAnchor.constraint(equalToConstant: 6),
            statusDot.heightAnchor.constraint(equalToConstant: 6),

            guideLabel.leadingAnchor.constraint(equalTo: statusDot.trailingAnchor, constant: 8),
            guideLabel.trailingAnchor.constraint(equalTo: guideStrip.trailingAnchor, constant: -16),
            guideLabel.topAnchor.constraint(equalTo: guideStrip.topAnchor, constant: 7),
            guideLabel.bottomAnchor.constraint(equalTo: guideStrip.bottomAnchor, constant: -7),

            divider.topAnchor.constraint(equalTo: guideStrip.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: headerWrap.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: headerWrap.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: headerWrap.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale),

            wv.topAnchor.constraint(equalTo: headerWrap.bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            wv.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        wv.evaluateJavaScript("navigator.userAgent") { [weak self, weak wv] uaValue, _ in
            guard let self, let wv, !self.completed else { return }
            if let base = uaValue as? String, !base.isEmpty {
                let cleaned = base
                    .replacingOccurrences(of: "; wv)", with: ")")
                    .replacingOccurrences(of: "; wv", with: "")
                if cleaned != base {
                    wv.customUserAgent = cleaned
                }
            }
            if self.clearSessionOnStart {
                self.clearDeepSeekSessionAndReload()
            } else if let url = URL(string: Self.targetUrl) {
                wv.load(URLRequest(url: url))
            }
        }

        loginPollTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            self?.checkLoginState()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || parent?.isBeingDismissed == true || navigationController?.isBeingDismissed == true {
            handleExternalDismissIfNeeded()
        }
    }

    @objc private func closeTapped() {
        finish(filePath: nil, fileName: nil)
    }

    @objc private func switchAccountTapped() {
        clearDeepSeekSessionAndReload()
    }

    @objc private func autoExportTapped() {
        guideLabel.text = "正在尝试自动点击导出，请稍候..."
        runAutoExportScript(manualTrigger: true)
    }

    /// 清理当前 WebView 与系统共享存储中归属 DeepSeek 服务域名的全部 Cookie、WebsiteData、LocalStorage 与 IndexedDB，然后无缓存重载登录页以支持换号迁移。
    private func clearDeepSeekSessionAndReload() {
        cancelTransfers()
        autoExportTriggered = false
        pendingStorageClear = true
        needsInPageStorageClear = true
        guideLabel.text = "正在清除当前登录态，请稍候..."

        if let sharedCookies = HTTPCookieStorage.shared.cookies {
            for cookie in sharedCookies where MigrationPolicy.isServiceHost(cookie.domain) {
                HTTPCookieStorage.shared.deleteCookie(cookie)
            }
        }

        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        let store = webView?.configuration.websiteDataStore ?? WKWebsiteDataStore.default()
        store.httpCookieStore.getAllCookies { [weak self] cookies in
            let group = DispatchGroup()
            for cookie in cookies where MigrationPolicy.isServiceHost(cookie.domain) {
                group.enter()
                store.httpCookieStore.delete(cookie) { group.leave() }
            }
            group.notify(queue: .main) {
                store.fetchDataRecords(ofTypes: dataTypes) { [weak self] records in
                    let deepSeekRecords = records.filter { MigrationPolicy.isServiceHost($0.displayName) }
                    let reloadTarget = {
                        DispatchQueue.main.async {
                            guard let self else { return }
                            self.guideLabel.text = "已清除登录态，请登录目标 DeepSeek 账号"
                            if let url = URL(string: Self.targetUrl) {
                                var req = URLRequest(url: url)
                                req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                                self.webView?.load(req)
                            } else {
                                self.pendingStorageClear = false
                                self.needsInPageStorageClear = false
                            }
                        }
                    }
                    if deepSeekRecords.isEmpty {
                        reloadTarget()
                    } else {
                        store.removeData(ofTypes: dataTypes, for: deepSeekRecords) {
                            reloadTarget()
                        }
                    }
                }
            }
        }
    }

    // MARK: - 登录态检测（对齐 Android checkLoginState）

    /// 定时轮询检测主页面是否已处于 `chat.deepseek.com` 已登录聊天界面（存在聊天 `textarea` 且无密码框），命中后通过 JS 桥触发首次自动导出。
    private func checkLoginState() {
        guard MigrationPolicy.isChatPage(webView?.url), !autoExportTriggered, !completed, !pendingStorageClear else { return }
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

    // MARK: - 自动导出脚本（对齐 Android runAutoExportScript + forceReExport）

    /// 在主页面注入并启动 DOM 自动巡检状态机：依次自动点击汉堡菜单/个人栏 -> 系统设置 -> 数据管理 -> 导出数据（支持 `forceReExport` 强制重导出）-> 确认 -> 下载。
    private func runAutoExportScript(manualTrigger: Bool) {
        guard MigrationPolicy.isChatPage(webView?.url), !completed, !pendingStorageClear else { return }
        let resetJs = manualTrigger
            ? "if (window.__dsappAutoExportTimer) { clearInterval(window.__dsappAutoExportTimer); window.__dsappAutoExportTimer = null; } window.__dsappAutoExportRunning = false;"
            : ""
        let forceFlag = forceReExport ? "true" : "false"
        let js = """
        (function(){
        if (location.origin !== "https://chat.deepseek.com") return;
        \(resetJs)
        if (window.__dsappAutoExportRunning) return;
        window.__dsappAutoExportRunning = true;
        var forceReExport = \(forceFlag);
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
        var exportClickedTick = 0;
        var lastSection = '';
        var lastAction = '';
        var lastActionTick = -10;
        var timer = setInterval(function() {
            try {
                ticks++;
                var maxTicks = exportClicked ? 260 : 35;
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
                    if (!exportClicked && forceReExport) {
                        var freshExpBtn = findVisibleByText([/^(重新导出|导出数据|导出|Export Data|Export)$/i], true);
                        if (freshExpBtn && triggerClick(freshExpBtn)) {
                            exportClicked = true;
                            exportClickedTick = ticks;
                            bridge({event:'onStep', msg:'Clicked Fresh Export'});
                            bridge({event:'onWaitingExport'});
                            return;
                        }
                    }
                    var canDownloadNow = !forceReExport || (exportClicked && ticks - exportClickedTick >= 3);
                    if (canDownloadNow) {
                        var dlBtn = findVisibleByText([/^(下载|Download)$/i], true);
                        if (dlBtn && triggerClick(dlBtn)) {
                            bridge({event:'onStep', msg:'Clicked Download'});
                            clearInterval(timer);
                            window.__dsappAutoExportTimer = null;
                            window.__dsappAutoExportRunning = false;
                            return;
                        }
                    }
                    if (!exportClicked) {
                        var expBtn = findVisibleByText([/^(导出数据|导出|Export Data|Export)$/i], true);
                        if (expBtn && triggerClick(expBtn)) {
                            exportClicked = true;
                            exportClickedTick = ticks;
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

    // MARK: - blob 下载接管（512KB 分片流式落盘，避免整包 Base64 撑爆 4GB 设备内存）

    /// 文档启动期注入主 Frame 的 `blob:` 下载链接点击劫持与 `FileReader` 分片流式回传脚本。
    private static let blobClickHookJs = """
    (function(){
        if (location.origin !== "https://chat.deepseek.com" || window.__dsappBlobHookInstalled) return;
        window.__dsappBlobHookInstalled = true;
        var bridge = function(payload) {
            try { window.webkit.messageHandlers.iOSMigrationBridge.postMessage(payload); } catch (e) {}
        };
        window.__dsappStreamBlob = function(blob, name) {
            var total = blob.size || 0;
            if (total < 22 || total > \(MigrationPolicy.maxBytes)) {
                bridge({event:'onBlobError'});
                return;
            }
            var chunkSize = \(MigrationPolicy.chunkBytes);
            var offset = 0;
            var reader = new FileReader();
            bridge({event:'onBlobStart', name: name, total: total});
            var readNext = function() {
                if (offset >= total) {
                    bridge({event:'onBlobEnd', name: name, total: total});
                    return;
                }
                var end = Math.min(offset + chunkSize, total);
                var slice = blob.slice(offset, end);
                offset = end;
                reader.onloadend = function() {
                    if (reader.error) {
                        bridge({event:'onBlobError', error: String(reader.error)});
                        return;
                    }
                    var s = reader.result || '';
                    var comma = s.indexOf(',');
                    window.__dsappResumeBlob = readNext;
                    bridge({
                        event: 'onBlobChunk',
                        data: comma >= 0 ? s.slice(comma + 1) : s,
                        loaded: offset,
                        total: total
                    });
                };
                reader.readAsDataURL(slice);
            };
            readNext();
        };
        document.addEventListener('click', function(e) {
            try {
                var node = e.target;
                var a = node && node.closest ? node.closest('a[download], a[href^="blob:"]') : null;
                if (!a) return;
                var href = a.href || '';
                if (!href.startsWith('blob:https://chat.deepseek.com/')) return;
                e.preventDefault();
                e.stopPropagation();
                var name = (a.getAttribute('download') || 'deepseek_data.zip');
                fetch(href).then(function(r){ return r.blob(); }).then(function(b){
                    window.__dsappStreamBlob(b, name);
                }).catch(function(err){ bridge({event:'onBlobError', error: String(err)}); });
            } catch (err) {}
        }, true);
    })();
    """

    /// 当 `WKWebView` 触发主 Frame `blob:` 导航时，取消默认导航并在页面上下文内拉取该 Blob 启动分片流式回传。
    private func fetchBlobUrl(_ urlString: String, suggestedName: String) {
        guard let url = URL(string: urlString), MigrationPolicy.permitsBlob(url, page: webView?.url),
              let encodedUrl = urlString.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let encodedName = suggestedName.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { return }
        let js = """
        (function(){
            var bridge = function(payload) {
                try { window.webkit.messageHandlers.iOSMigrationBridge.postMessage(payload); } catch (e) {}
            };
            fetch(decodeURIComponent('\(encodedUrl)'))
            .then(function(r){ return r.blob(); })
            .then(function(b){
                if (window.__dsappStreamBlob) {
                    window.__dsappStreamBlob(b, decodeURIComponent('\(encodedName)'));
                } else {
                    bridge({event:'onBlobError', error: 'Stream bridge unavailable'});
                }
            })
            .catch(function(e){ bridge({event:'onBlobError', error: String(e)}); });
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard !completed, let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if url.scheme == "blob" {
            decisionHandler(.cancel)
            if navigationAction.sourceFrame.isMainFrame && MigrationPolicy.permitsBlob(url, page: webView.url) {
                fetchBlobUrl(url.absoluteString, suggestedName: "deepseek_data.zip")
            }
            return
        }
        if navigationAction.targetFrame?.isMainFrame == false {
            // Third-party challenge frames cannot drive the bridge or downloads.
            decisionHandler(url.scheme?.lowercased() == "https" || url.absoluteString == "about:blank" ? .allow : .cancel)
            return
        }
        decisionHandler(MigrationPolicy.permitsNavigation(url) ? .allow : .cancel)
    }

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
            let accepted = !completed && !pendingStorageClear && navigationResponse.isForMainFrame
                && MigrationPolicy.isChatPage(webView.url) && MigrationPolicy.permitsExportLanding(response.url)
                && response.expectedContentLength <= Int64(MigrationPolicy.maxBytes)
                && transfer.id == nil && activeDownload == nil
            decisionHandler(accepted ? .download : .cancel)
            return
        }
        decisionHandler(!navigationResponse.isForMainFrame || MigrationPolicy.permitsNavigation(response.url) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        downloadRetryCount = 0
        observeDownload(download)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard MigrationPolicy.isChatPage(webView.url) else { return }
        if needsInPageStorageClear {
            needsInPageStorageClear = false
            let clearJs = """
            (function(){
                try { localStorage.clear(); sessionStorage.clear(); } catch(e) {}
                try {
                    if (window.indexedDB && indexedDB.databases) {
                        indexedDB.databases().then(function(ds) {
                            ds.forEach(function(d) { if (d && d.name) indexedDB.deleteDatabase(d.name); });
                        }).catch(function(){});
                    }
                } catch(e) {}
                setTimeout(function(){ location.replace('\(Self.targetUrl)'); }, 80);
            })();
            """
            webView.evaluateJavaScript(clearJs) { [weak self] _, _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    self?.pendingStorageClear = false
                }
            }
            return
        }
        if pendingStorageClear {
            pendingStorageClear = false
        }
        if !autoExportTriggered && !pendingStorageClear {
            checkLoginState()
        }
    }

    // MARK: - WKDownloadDelegate (Progress + Resumable Retry + ZIP Verification per c064904)

    /// 终止所有正在进行的 Blob 分片流与 `WKDownload` 任务，失效旧的 `downloadGeneration` 并删除未完成的临时文件。
    private func cancelTransfers() {
        transfer = MigrationTransfer()
        blobWriter.cancel()
        downloadGeneration = UUID()
        downloadProgressObs?.invalidate()
        downloadProgressObs = nil
        let download = activeDownload
        activeDownload = nil
        download?.cancel { _ in }
        if let url = downloadDestination { try? FileManager.default.removeItem(at: url) }
        downloadDestination = nil
    }

    /// 绑定并监听新启动的 `WKDownload` 任务，节流更新 UI 下载进度并在字节数超出 `MigrationPolicy.maxBytes` 时立即熔断取消。
    private func observeDownload(_ download: WKDownload) {
        guard !completed, activeDownload == nil, transfer.id == nil else {
            download.cancel { _ in }
            return
        }
        let generation = UUID()
        downloadGeneration = generation
        activeDownload = download
        download.delegate = self
        downloadProgressObs?.invalidate()
        lastProgressLabelUpdateAt = 0
        downloadProgressObs = download.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] progress, _ in
            let completedBytes = progress.completedUnitCount
            let totalBytes = progress.totalUnitCount
            DispatchQueue.main.async {
                guard let self, !self.completed, self.downloadGeneration == generation else { return }
                if completedBytes > Int64(MigrationPolicy.maxBytes) || totalBytes > Int64(MigrationPolicy.maxBytes) {
                    self.cancelTransfers()
                    self.guideLabel.text = "导出包太大，请改用本地备份文件导入"
                    return
                }
                let now = CACurrentMediaTime()
                guard now - self.lastProgressLabelUpdateAt >= 0.12 else { return }
                self.lastProgressLabelUpdateAt = now
                let curMB = Double(completedBytes) / (1024.0 * 1024.0)
                if totalBytes > 0 {
                    let totMB = Double(totalBytes) / (1024.0 * 1024.0)
                    let pct = min(99, Int((Double(completedBytes) * 100.0) / Double(totalBytes)))
                    self.guideLabel.text = String(format: "正在下载导出包 %d%% (%.1f/%.1f MB)...", pct, curMB, totMB)
                } else if completedBytes > 0 {
                    self.guideLabel.text = String(format: "正在下载导出包 (%.1f MB)...", curMB)
                }
            }
        }
    }

    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, decisionHandler: @escaping (WKDownload.RedirectPolicy) -> Void) {
        decisionHandler(activeDownload === download && MigrationPolicy.permitsNavigation(request.url) ? .allow : .cancel)
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard activeDownload === download, !completed, !pendingStorageClear, MigrationPolicy.permitsNavigation(response.url),
              response.expectedContentLength <= Int64(MigrationPolicy.maxBytes) else { return nil }
        downloadSuggestedName = MigrationPolicy.displayName(suggestedFilename)
        guideLabel.text = "正在下载导出包..."
        let dest = MigrationPolicy.temporaryArchive()
        downloadDestination = dest
        return dest
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard activeDownload === download, let dest = downloadDestination else { return }
        downloadProgressObs?.invalidate()
        downloadProgressObs = nil
        let generation = downloadGeneration
        let suggested = downloadSuggestedName
        blobWriter.validateArchive(at: dest) { [weak self] valid in
            Task { @MainActor [weak self] in
                guard let self, !self.completed, self.downloadGeneration == generation else {
                    try? FileManager.default.removeItem(at: dest)
                    return
                }
                self.activeDownload = nil
                self.downloadDestination = nil
                guard valid else {
                    try? FileManager.default.removeItem(at: dest)
                    self.guideLabel.text = "下载到的不是有效 ZIP 导出包，请重新点击页面上的「下载」"
                    return
                }
                self.finishWithFile(dest, fileName: suggested)
            }
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard activeDownload === download else { return }
        activeDownload = nil
        let generation = downloadGeneration
        downloadProgressObs?.invalidate()
        downloadProgressObs = nil
        Task { @MainActor [weak self] in
            guard let self, !self.completed, self.downloadGeneration == generation else { return }
            AppLogStore.shared.record(
                .error,
                source: "migration.download",
                message: "Download failed (attempt \(self.downloadRetryCount + 1)/\(self.maxDownloadRetries)): \(ClientDiagnostics.failure(error))"
            )
            if let resumeData, self.downloadRetryCount < self.maxDownloadRetries, let webView = self.webView {
                self.downloadRetryCount += 1
                self.guideLabel.text = "网络波动，正在自动续传重试 (\(self.downloadRetryCount)/\(self.maxDownloadRetries))..."
                let delaySeconds = self.downloadRetryCount
                Task { @MainActor [weak self, weak webView] in
                    try? await Task.sleep(nanoseconds: UInt64(max(0, delaySeconds) * 1_000_000_000))
                    guard let self, let webView, !self.completed, self.downloadGeneration == generation else { return }
                    webView.resumeDownload(fromResumeData: resumeData) { [weak self] resumed in
                        guard let self, self.downloadGeneration == generation else { resumed.cancel { _ in }; return }
                        self.observeDownload(resumed)
                    }
                }
            } else {
                self.guideLabel.text = "下载未完成，请保持网络稳定后重新点击页面上的「下载」"
            }
        }
    }

    // MARK: - JS 桥回调

    /// 处理来自主页面 `iOSMigrationBridge` 的事件流：严格校验主 Frame 与 `securityOrigin` 后分发登录完成、导出等待/超时及 Blob 分片背压写盘逻辑。
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "iOSMigrationBridge", !completed, !pendingStorageClear,
              let webView, message.webView === webView else { return }
        let origin = message.frameInfo.securityOrigin
        guard MigrationPolicy.permitsBridge(page: webView.url, mainFrame: message.frameInfo.isMainFrame,
                                            scheme: origin.protocol, host: origin.host, port: origin.port) else { return }
        guard let body = message.body as? [String: Any], let event = body["event"] as? String else { return }
        switch event {
        case "onLoggedIn":
            if autoExportTriggered || completed { return }
            autoExportTriggered = true
            Task { @MainActor [weak self] in
                self?.guideLabel.text = "已检测到登录，正在自动打开设置并导出..."
                self?.runAutoExportScript(manualTrigger: false)
            }
        case "onStep":
            break
        case "onWaitingExport":
            Task { @MainActor [weak self] in
                self?.guideLabel.text = "已触发官方导出，正在等待生成导出包（约需 1-3 分钟，生成后将自动下载）..."
            }
        case "onAutoExportTimeout":
            Task { @MainActor [weak self] in
                self?.guideLabel.text = "未定位到按钮，请手动点「设置 → 数据管理 → 导出/下载」"
                AppLogStore.shared.record(.warn, source: "migration.autoExport", message: "Auto export timed out")
            }
        case "onBlobStart":
            guard activeDownload == nil, transfer.id == nil else { return }
            guard let total = body["total"] as? Int, transfer.begin(total: total) else { rejectTransfer(); return }
            guideLabel.text = "正在接收导出包..."
            lastProgressLabelUpdateAt = 0
            blobWriter.startStream(fileName: MigrationPolicy.displayName(body["name"] as? String), total: total)
        case "onBlobChunk":
            guard transfer.id != nil else { return }
            guard let base64 = body["data"] as? String,
                  let loaded = body["loaded"] as? Int, let total = body["total"] as? Int,
                  let reservation = transfer.reserve(encoded: base64, loaded: loaded, total: total)
            else { rejectTransfer(); return }
            let now = CACurrentMediaTime()
            if now - lastProgressLabelUpdateAt >= 0.14 {
                lastProgressLabelUpdateAt = now
                guideLabel.text = "正在接收导出包 \(min(99, loaded * 100 / total))%"
            }
            blobWriter.appendBase64Chunk(base64, size: reservation.size) { [weak self] success in
                Task { @MainActor [weak self] in
                    guard let self, self.transfer.id == reservation.id else { return }
                    guard success, self.transfer.acknowledge(reservation.id),
                          MigrationPolicy.isChatPage(self.webView?.url) else { self.rejectTransfer(); return }
                    self.webView?.evaluateJavaScript("""
                        if (location.origin === 'https://chat.deepseek.com' && window.__dsappResumeBlob) {
                            var next = window.__dsappResumeBlob; window.__dsappResumeBlob = null; next();
                        }
                        """, completionHandler: nil)
                }
            }
        case "onBlobEnd":
            guard transfer.id != nil else { return }
            guard let total = body["total"] as? Int, let id = transfer.finish(total: total)
            else { rejectTransfer(); return }
            blobWriter.finishStream(completion: completion(for: id))
        case "onBlobDownloaded":
            guard activeDownload == nil, transfer.id == nil else { return }
            guard let base64 = body["data"] as? String, let id = transfer.reserveSingle(base64)
            else { rejectTransfer(); return }
            blobWriter.writeSingleBase64(base64, fileName: MigrationPolicy.displayName(body["name"] as? String),
                                         completion: completion(for: id))
        case "onBlobError":
            rejectTransfer()
        default:
            break
        }
    }

    /// 在 Blob 分片校验失败或协议越界时中止底层流写入器、重置传输状态机并向用户提示失败。
    private func rejectTransfer() {
        if transfer.id != nil { blobWriter.cancel() }
        transfer = MigrationTransfer()
        guideLabel.text = "导出包接收失败，请重试或使用本地备份文件导入"
    }

    /// 生成绑定特定传输事务 `UUID` 的 Blob 落盘完成回调：校验会话未过期且页面仍处合法聊天域后移交有效 ZIP，否则清理临时文件。
    private func completion(for id: UUID) -> @Sendable (MigrationBlobStreamWriter.EndOutcome) -> Void {
        { [weak self] outcome in
            Task { @MainActor [weak self] in
                guard let self, !self.completed, self.transfer.id == id,
                      MigrationPolicy.isChatPage(self.webView?.url) else {
                    if case .success(let url, _) = outcome { try? FileManager.default.removeItem(at: url) }
                    return
                }
                self.transfer = MigrationTransfer()
                switch outcome {
                case .success(let dest, let fileName): self.finishWithFile(dest, fileName: fileName)
                case .invalidZip: self.guideLabel.text = "下载到的不是有效 ZIP 导出包，请重试"
                case .failed: self.guideLabel.text = "解析导出包失败，请重试"
                }
            }
        }
    }

    // MARK: - 收尾与资源彻底释放

    /// 幂等释放定时器、传输流、网页脚本计时器、消息处理器与 `WKWebView` 实例，防止控制器关闭后后台继续运行 JS 或驻留 WebContent 内存。
    func teardownResources() {
        completed = true
        cancelTransfers()
        loginPollTimer?.invalidate()
        loginPollTimer = nil
        if let wv = webView {
            wv.evaluateJavaScript(
                "if (window.__dsappAutoExportTimer) { clearInterval(window.__dsappAutoExportTimer); window.__dsappAutoExportTimer = null; } window.__dsappAutoExportRunning = false;",
                completionHandler: nil
            )
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "iOSMigrationBridge")
            wv.configuration.userContentController.removeAllUserScripts()
            wv.removeFromSuperview()
            webView = nil
        }
    }

    /// 响应系统下滑手势或外部容器销毁（`dismantleUIViewController`），确保资源被清理且 `onResult(nil, nil)` 最多回调一次。
    func handleExternalDismissIfNeeded() {
        let shouldNotify = !didReportResult
        didReportResult = true
        teardownResources()
        if shouldNotify {
            let callback = onResult
            onResult = nil
            callback?(nil, nil)
        }
    }

    /// 在导出包通过 ZIP 校验后将待导入路径持久化至 `UserDefaults`（防进程被杀丢失），并关闭迁移页返回文件信息。
    private func finishWithFile(_ file: URL, fileName: String) {
        if completed { return }
        completed = true
        UserDefaults.standard.set(file.path, forKey: Self.keyPendingPath)
        UserDefaults.standard.set(fileName, forKey: Self.keyPendingName)
        finish(filePath: file.path, fileName: fileName)
    }

    /// 统一收尾出口：清理 WebKit 资源后同步回调。关窗由 SwiftUI 绑定负责，避免 `dismiss` 完成块被跳过时吞掉导出路径。
    private func finish(filePath: String?, fileName: String?) {
        let shouldNotify = !didReportResult
        didReportResult = true
        teardownResources()
        let callback = onResult
        onResult = nil
        if shouldNotify { callback?(filePath, fileName) }
    }
}
