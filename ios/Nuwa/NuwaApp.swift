import SwiftUI
import UIKit

enum ChatMemoryBudget {
    /// Treats ≤4GB unified-RAM iOS/iPadOS devices (<5 GiB physical memory) as memory-constrained.
    static let isConstrainedDevice = ProcessInfo.processInfo.physicalMemory < 5 * 1024 * 1024 * 1024
}

private struct NuwaRootView: View {
    @StateObject private var settings = SettingsStore()
    @StateObject private var chatStore = ChatStore()
    @StateObject private var speech = SpeechService()
    @StateObject private var updateMonitor = AppUpdateMonitor()

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if settings.hasActiveCredential {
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

@main
struct NuwaApp: App {
    // Hosted unit tests must not instantiate the live stores, start network
    // work, consume shares or sync a signed-in account. UI tests launch a
    // separate app process and must retain its normal scene lifecycle.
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
        if Self.isUnitTestHost {
            Color.clear
        } else {
            NuwaRootView()
        }
    }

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

/// Applies `ThemePreference` directly to the host `UIWindow` and presented view controllers on mount
/// and preference updates, avoiding SwiftUI's `.preferredColorScheme` sheet propagation bug when
/// toggling directly between `.light` and `.dark` (or returning to `.system`).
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
