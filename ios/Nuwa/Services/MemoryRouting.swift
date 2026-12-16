import Foundation

/// An explicit manual approval covers one batch (including its retries), on the
/// same provider generation. It never turns on automatic submission.
struct SponsoredCompaction: Sendable {
    let generation: UUID
    let includeImageText: Bool
    private let approvedOnce: Bool

    @MainActor
    init?(settings: SettingsStore, source: CompactionSource, manualApproval: UUID? = nil) {
        generation = settings.providerGeneration
        includeImageText = settings.allowCompactionImageText
        approvedOnce = source == .manual && manualApproval == generation
        guard isAllowed(settings) else { return nil }
    }

    @MainActor
    func isAllowed(_ settings: SettingsStore) -> Bool {
        generation == settings.providerGeneration && settings.hasActiveCredential
            && (approvedOnce || settings.mayUseSponsoredCompaction)
            && (!includeImageText || settings.allowCompactionImageText)
    }

    /// This is the sole request builder using the platform-paid credential.
    func request(
        prompt: String, system: String, limit: CompactionRequestLimit = CompactionRequestLimit()
    ) -> AIClient.StreamParams {
        AIClient.StreamParams(
            history: [], compactions: nil, question: ChatMessage(role: .user, content: prompt),
            prefixReply: nil, useAccount: false, apiProtocol: .openai,
            baseUrl: SettingsStore.rankAIBaseUrl, secret: SettingsStore.rankAIKey, model: SettingsStore.rankAIModel,
            customSystemPrompt: system, thinkingEnabled: false, searchEnabled: false, wantsTitle: false,
            latestReminder: nil, omitExtendedFor1M: true, rejectedFileIds: [], imageCap: 0,
            openAIIncludeThinking: true, requiresSummaryFinish: true, compactionLimit: limit
        )
    }
}

extension SettingsStore {
    var mayUseSponsoredCompaction: Bool {
        hasActiveCredential && (isUsingRankAIFree || allowExternalCompaction)
    }

    var mayExtractMemoryAutomatically: Bool {
        hasActiveCredential && (isUsingRankAIFree || allowAutomaticCharacterMemory)
    }

    func shouldAutoCompact(_ session: ChatSession?) -> Bool {
        autoCompactEnabled && session?.autoCompact == true && mayUseSponsoredCompaction
    }
}
