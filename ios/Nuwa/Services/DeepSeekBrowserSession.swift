/// 模块职责：提供 OAuth 授权视图呈现与 UA 初始化双条件汇合门控（`AuthPresentation`），以及清理遗留 DeepSeek 浏览器持久化 Cookie 与站点数据的注销辅助工具（`DeepSeekBrowserSession`）。
/// 调用链与依赖：由 `PlatformAuthViewController` 使用 `AuthPresentation` 决定何时安全发起 `startPkceInit()`；由账号退出流程调用 `DeepSeekBrowserSession.clear()`，依赖 `MigrationPolicy.isServiceHost` 过滤目标域名。
/// 核心约束与不变量：`AuthPresentation.ready` 无论 `viewDidAppear` 与异步 JS UA 读取哪一个先完成，都保证握手请求仅在两者均就绪后触发且至多触发一次；站点数据清理必须限定在 `MigrationPolicy.isServiceHost` 匹配的 DeepSeek 服务域内。

import Foundation
#if canImport(WebKit)
import WebKit
#endif

/// The initial authorization request must wait for UIKit presentation and
/// user-agent setup, regardless of which operation completes first.
struct AuthPresentation {
    private var appeared = false
    private var prepared = false
    private var started = false

    mutating func ready(appeared: Bool = false, prepared: Bool = false) -> Bool {
        self.appeared = self.appeared || appeared
        self.prepared = self.prepared || prepared
        guard self.appeared, self.prepared, !started else { return false }
        started = true
        return true
    }
}

/// 清理系统共享 `HTTPCookieStorage` 与默认 `WKWebsiteDataStore` 中归属 DeepSeek 服务域名的全部 Cookie 与网页存储。
@MainActor
enum DeepSeekBrowserSession {
    static func clear() {
        #if canImport(WebKit)
        let shared = HTTPCookieStorage.shared
        for cookie in shared.cookies ?? [] where MigrationPolicy.isServiceHost(cookie.domain) {
            shared.deleteCookie(cookie)
        }
        // Also revoke sessions retained by older builds in the persistent
        // browser. A fresh authorization sheet always uses an ephemeral store.
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.httpCookieStore.getAllCookies { cookies in
            for cookie in cookies where MigrationPolicy.isServiceHost(cookie.domain) {
                store.httpCookieStore.delete(cookie)
            }
        }
        store.fetchDataRecords(ofTypes: types) { records in
            let selected = records.filter { MigrationPolicy.isServiceHost($0.displayName) }
            guard !selected.isEmpty else { return }
            store.removeData(ofTypes: types, for: selected) {}
        }
        #endif
    }
}
