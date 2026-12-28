/// 模块职责：为 DeepSeek 开放平台 PKCE OAuth 登录页（`PlatformAuthViewController`）与网页历史一键迁移页（`MigrationWebViewController`）提供 SwiftUI `UIViewControllerRepresentable` 模态包装器及启动参数模型。
/// 调用链与依赖：供引导页（`OnboardingScreenView`）与设置/数据管理页通过 `.sheet` 弹出，底层委托给 `PlatformAuthViewController` 与 `MigrationWebViewController`。
/// 核心约束与不变量：必须在 `dismantleUIViewController` 生命周期钩子中显式调用控制器的 `handleExternalDismissIfNeeded()`，确保用户通过手势下拉关闭 Sheet 时及时销毁 `WKWebView`、取消未完成授权或下载并以幂等语义触发取消回调。

import SwiftUI
import UIKit

/// 包装 `PlatformAuthViewController` 的 SwiftUI Sheet 桥接视图，用于执行 DeepSeek 开放平台 PKCE OAuth 授权登录。
struct DeepSeekAuthSheet: UIViewControllerRepresentable {
    let onResult: (_ token: String?, _ accountLabel: String?, _ email: String?, _ error: String?) -> Void

    func makeUIViewController(context: Context) -> PlatformAuthViewController {
        let authVC = PlatformAuthViewController()
        authVC.onResult = onResult
        return authVC
    }

    func updateUIViewController(_ uiViewController: PlatformAuthViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: PlatformAuthViewController, coordinator: ()) {
        uiViewController.handleExternalDismissIfNeeded()
    }
}

/// 触发网页一键迁移 Sheet 的参数配置项（每次构造生成唯一 `UUID` 以支持 SwiftUI `.sheet(item:)` 重复弹出）。
struct MigrationLaunchOptions: Identifiable, Equatable {
    let id = UUID()
    /// 启动时是否先清空当前 WebView 内已登录的 DeepSeek 会话以切换账号。
    let clearSession: Bool
    /// 是否强制点击“重新导出/导出数据”生成最新归档而非直接下载旧归档。
    let forceReExport: Bool

    static let standard = MigrationLaunchOptions(clearSession: false, forceReExport: false)
}

/// 包装 `MigrationWebViewController` 的 SwiftUI Sheet 桥接视图，用于执行 DeepSeek 历史记录一键导出与下载迁移。
struct DeepSeekMigrationSheet: UIViewControllerRepresentable {
    var clearSession: Bool = false
    var forceReExport: Bool = false
    let onResult: (_ filePath: String?, _ fileName: String?) -> Void

    func makeUIViewController(context: Context) -> MigrationWebViewController {
        let migVC = MigrationWebViewController()
        migVC.clearSessionOnStart = clearSession
        migVC.forceReExport = forceReExport
        migVC.onResult = onResult
        return migVC
    }

    func updateUIViewController(_ uiViewController: MigrationWebViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: MigrationWebViewController, coordinator: ()) {
        uiViewController.handleExternalDismissIfNeeded()
    }
}
