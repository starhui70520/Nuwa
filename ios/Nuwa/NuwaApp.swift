import SwiftUI
import UIKit

enum ChatMemoryBudget {
    /// Treats ≤4GB unified-RAM iOS/iPadOS devices (<5 GiB physical memory) as memory-constrained.
    static let isConstrainedDevice = ProcessInfo.processInfo.physicalMemory < 5 * 1024 * 1024 * 1024
}

@main
struct NuwaApp: App {
    @StateObject private var settings = SettingsStore()
    @StateObject private var chatStore = ChatStore()
    @StateObject private var speech = SpeechService()
    @StateObject private var updateMonitor = AppUpdateMonitor()

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some Scene {
        WindowGroup {
            Group {
                if settings.hasActiveCredential {
                    ChatView(
                        chatStore: chatStore,
                        draftStore: chatStore.draftStore,
                        listStore: chatStore.listStore,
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
            .environment(\.nuwaFontScale, CGFloat(settings.chatFontSize / 16.0))
            .environment(\.nuwaVisualTier, settings.effectiveVisualTier)
            .preferredColorScheme(settings.themePreference.colorScheme)
            .tint(Color.nuwaBrand)
            .task {
                guard !NuwaUITestMode.isStressTestEnabled else { return }
                updateMonitor.start()
                ShareSuggestionDonor.donateDefaultSuggestionsIfNeeded()
                chatStore.consumePendingAppGroupShares(settings: settings)
                await RankChordAccountService.syncOnActive(settings: settings) { toast in
                    chatStore.showToast(toast)
                }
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
}
