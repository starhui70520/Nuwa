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
