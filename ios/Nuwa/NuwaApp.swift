/// 模块职责：Nuwa iOS 应用主入口与根场景生命周期编排器，负责初始化核心状态源（`SettingsStore`、`ChatStore`、`SpeechService`、`AppUpdateMonitor`）、监听系统内存警告/前后台切换/深链与 App Group 分享，并向所有 `UIWindow` 同步明暗主题。
/// 调用链与依赖：作为 `@main` 入口挂载 `NuwaRootView`（或引导页 `OnboardingScreenView`），协调 `RankChordAccountService`、`ShareSuggestionDonor`、各渲染缓存及 `ChatStore` 的生命周期钩子。
/// 核心约束与不变量：宿主单元测试（`isUnitTestHost == true`）启动时必须挂载空白 `Color.clear` 视图，严禁实例化在线 Store、发起网络同步或消费共享收件箱；UIWindow 主题样式覆盖必须在 `@MainActor` 上递归同步所有子控制器与模态弹窗以规避 SwiftUI `.preferredColorScheme` 的 Sheet 传播缺陷。

import SwiftUI
import UIKit

/// 设备物理内存预算判定命名空间。
enum ChatMemoryBudget {
    /// 将统一内存小于 5 GiB（即 ≤4GB RAM 机型）的 iOS/iPadOS 设备判定为内存受限设备，启用更激进的缩略图、历史驻留与流畅档位预算。
    static let isConstrainedDevice = ProcessInfo.processInfo.physicalMemory < 5 * 1024 * 1024 * 1024
}

/// 应用主业务根视图：持有全局单例级 `@StateObject` 并统一响应权限/提供商代际变更、内存告警、前后台切换与版本更新弹窗。
private struct NuwaRootView: View {
    @StateObject private var settings = SettingsStore()
    @StateObject private var chatStore = ChatStore()
    @StateObject private var speech = SpeechService()
    @StateObject private var updateMonitor = AppUpdateMonitor()

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if settings.hasChatCredential {
                ChatView(
                    chatStore: chatStore,
                    draftStore: chatStore.draftStore,
                    listStore: chatStore.listStore,
                    studioStore: chatStore.studioStore,
                    settings: settings,
                    speech: speech
                )
            } else {
                OnboardingScreenView(
                    settings: settings,
                    chatStore: chatStore
                )
            }
        }
        .nuwaLaunchTransition(signedIn: settings.hasChatCredential)
        .environment(\.nuwaFontScale, settings.effectiveFontScale)
        .environment(\.nuwaVisualTier, settings.effectiveVisualTier)
        .tint(Color.nuwaBrand)
        .background(
            NuwaWindowStyleApplier(preference: settings.themePreference)
                .frame(width: 0, height: 0)
        )
        .onAppear {
            NuwaApp.applyWindowUserInterfaceStyle(settings.themePreference)
        }
        .nuwaOnChange(of: settings.providerGeneration) { generation in
            speech.cancelRecording()
            speech.stopSpeaking()
            chatStore.cancelProviderWork(keeping: generation)
        }
        .nuwaOnChange(of: settings.allowExternalCompaction) { allowed in
            if !allowed { chatStore.cancelAllCompactions() }
        }
        .nuwaOnChange(of: settings.allowCompactionImageText) { allowed in
            if !allowed { chatStore.cancelAllCompactions() }
        }
        .nuwaOnChange(of: settings.allowAutomaticCharacterMemory) { allowed in
            if !allowed { chatStore.studioStore.cancelAutomaticMemoryExtraction() }
        }
        .nuwaOnChange(of: settings.themePreference) { nextPref in
            NuwaApp.applyWindowUserInterfaceStyle(nextPref)
        }
        .task {
            guard !NuwaUITestMode.isStressTestEnabled else { return }
            updateMonitor.start()
            ShareSuggestionDonor.donateDefaultSuggestionsIfNeeded()
            chatStore.consumePendingAppGroupShares(settings: settings)
            await RankChordAccountService.syncOnActive(settings: settings) { toast in
                chatStore.showToast(toast)
            }
        }
        .nuwaOnChange(of: chatStore.historyLoaded) { ready in
            if ready { chatStore.consumePendingAppGroupShares(settings: settings) }
        }
        .nuwaOnChange(of: chatStore.importingHistory) { busy in
            if !busy { chatStore.consumePendingAppGroupShares(settings: settings) }
        }
        .onOpenURL { url in
            chatStore.handleIncomingURL(url, settings: settings)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            AttachmentStore.purgeThumbnailCache()
            MarkdownMessageView.purgeRenderCaches()
            LatexParser.purgeCache()
            ContextCompaction.purgeTokenCache()
            URLCache.shared.removeAllCachedResponses()
            chatStore.handleMemoryWarning()
        }
        .nuwaOnChange(of: scenePhase) { phase in
            guard !NuwaUITestMode.isStressTestEnabled else { return }
            if phase == .active {
                chatStore.handleForegroundActive()
                updateMonitor.handleForegroundActive()
                ShareSuggestionDonor.donateDefaultSuggestionsIfNeeded()
                chatStore.consumePendingAppGroupShares(settings: settings)
                Task {
                    await RankChordAccountService.syncOnActive(settings: settings) { toast in
                        chatStore.showToast(toast)
                    }
                }
            } else if phase == .inactive {
                chatStore.handleSceneInactive()
            } else if phase == .background {
                chatStore.handleBackground()
                updateMonitor.handleBackground()
            }
        }
        .alert(
            settings.locale == .enUS ? "Update Available" : "发现新版本",
            isPresented: Binding(
                get: { updateMonitor.pendingPrompt != nil },
                set: { if !$0 { updateMonitor.dismissPrompt() } }
            )
        ) {
            if let url = updateMonitor.pendingPrompt?.storeUrl {
                Button(settings.locale == .enUS ? "Update Now" : "前往更新") {
                    updateMonitor.dismissPrompt()
                    openURL(url)
                }
            }
            Button(settings.locale == .enUS ? "Later" : "稍后再说", role: .cancel) {
                updateMonitor.dismissPrompt()
            }
        } message: {
            if let info = updateMonitor.pendingPrompt {
                let notes = info.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines)
                let summary = settings.locale == .enUS
                    ? "Version v\(info.latestVersion) is available (current: v\(info.currentVersion))."
                    : "发现新版本 v\(info.latestVersion)（当前 v\(info.currentVersion)）。"
                Text(notes.isEmpty ? summary : "\(summary)\n\(notes)")
            }
        }
    }
}

/// Nuwa iOS 应用程序主入口结构。
@main
struct NuwaApp: App {
    /// 检测当前进程是否作为 XCTest 托管单元测试宿主运行（排除独立进程的 UI 压测模式），避免单元测试期间触发真实存储、网络与账号同步副作用。
    static var isUnitTestHost: Bool {
        #if DEBUG
        guard !NuwaUITestMode.isStressTestEnabled else { return false }
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestBundlePath"]?.hasSuffix("NuwaTests.xctest") == true
            || environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
        #else
        return false
        #endif
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG && targetEnvironment(simulator)
            if PublicationRecoveryTestScene.isRequested {
                PublicationRecoveryTestScene()
            } else {
                regularContent
            }
            #else
            regularContent
            #endif
        }
    }

    @ViewBuilder
    private var regularContent: some View {
        if MediaMemoryTestScene.isRequested {
            MediaMemoryTestScene()
        } else if Self.isUnitTestHost {
            Color.clear
        } else {
            NuwaRootView()
        }
    }

    /// 将用户设定的 `ThemePreference` 直接应用至当前已连接的所有 `UIWindow` 及其控制器树。
    @MainActor
    static func applyWindowUserInterfaceStyle(_ preference: ThemePreference, preferredWindow: UIWindow? = nil) {
        let style = preference.uiInterfaceStyle
        var windows: [UIWindow] = []
        if let preferredWindow {
            windows.append(preferredWindow)
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where !windows.contains(where: { $0 === window }) {
                windows.append(window)
            }
        }
        for window in windows {
            if window.overrideUserInterfaceStyle != style {
                window.overrideUserInterfaceStyle = style
            }
            applyUserInterfaceStyle(style, to: window.rootViewController)
        }
    }

    /// 递归遍历 `UIViewController` 的子控制器与 `presentedViewController` 链，强制同步 `overrideUserInterfaceStyle` 与状态栏外观。
    @MainActor
    private static func applyUserInterfaceStyle(_ style: UIUserInterfaceStyle, to viewController: UIViewController?) {
        guard let viewController else { return }
        if viewController.overrideUserInterfaceStyle != style {
            viewController.overrideUserInterfaceStyle = style
            viewController.setNeedsStatusBarAppearanceUpdate()
        }
        for child in viewController.children {
            applyUserInterfaceStyle(style, to: child)
        }
        if let presented = viewController.presentedViewController {
            applyUserInterfaceStyle(style, to: presented)
        }
    }
}

/// 将 `ThemePreference` 在挂载及变更时直接写入宿主 `UIWindow` 与弹窗控制器链的桥接视图，
/// 规避 SwiftUI 原生 `.preferredColorScheme` 在 `.light` / `.dark` / `.system` 之间切换时 Sheet 外观不同步的问题。
struct NuwaWindowStyleApplier: UIViewRepresentable {
    let preference: ThemePreference

    func makeUIView(context: Context) -> StyleObserverView {
        let view = StyleObserverView()
        view.preference = preference
        return view
    }

    func updateUIView(_ uiView: StyleObserverView, context: Context) {
        uiView.preference = preference
        NuwaApp.applyWindowUserInterfaceStyle(preference, preferredWindow: uiView.window)
    }

    final class StyleObserverView: UIView {
        var preference: ThemePreference = .system

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isHidden = true
            backgroundColor = .clear
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window else { return }
            NuwaApp.applyWindowUserInterfaceStyle(preference, preferredWindow: window)
        }
    }
}
