import Foundation

enum DirectorContext {
    typealias Prepared = (history: [ChatMessage], question: ChatMessage)
    static let maxCalls = 4

    /// Keep the current actor's successful dialogue on the visible branch.
    /// Never provide other actors' prompts, injected lore or private memories.
    static func dialogue(
        session: UUID, character: String, visible: [ChatMessage],
        calls: [String: [CharacterInvocationRecord]]
    ) -> [ChatMessage] {
        var pairs = [(String, String)]()
        for message in visible.reversed() where message.role == .assistant && message.status == .done {
            let key = message.id.uuidString
            guard let records = calls[key] else { continue }
            for call in records.sorted(by: { $0.seqOrder > $1.seqOrder }) {
                guard call.sessionId == session.uuidString, call.assistantMessageId == key,
                      call.characterId == character, call.status == .done,
                      !call.promptToCharacter.isEmpty, !call.characterReply.isEmpty else { continue }
                pairs.append((String(call.promptToCharacter.prefix(900)), String(call.characterReply.prefix(1200))))
                if pairs.count == 4 { break }
            }
            if pairs.count == 4 { break }
        }
        return pairs.reversed().flatMap { pair in
            [ChatMessage(role: .user, content: pair.0), ChatMessage(role: .assistant, content: pair.1)]
        }
    }

    static func synthesis(
        from original: AIClient.StreamParams, prompt: String, model: String
    ) -> AIClient.StreamParams {
        var next = original
        next.question.content = prompt
        next.model = model
        next.thinkingEnabled = false
        next.searchEnabled = false
        next.openAISearchMode = .none
        next.openAIIncludeThinking = !next.useAccount && next.apiProtocol == .openai
            && AIClient.shouldIncludeOpenAIThinking(for: next.baseUrl, model: model)
        return next
    }
}

/// A retry must change exactly one rejected input and happen before any
/// provider output. A failed synthesis never reruns a completed actor call.
struct DirectorAttempt {
    enum Recovery: Equatable { case retry, refresh(Set<String>), stop }

    private(set) var request: AIClient.StreamParams
    private var received = false
    private var refreshed = false
    private var tried = Set<OpenAISearchMode>()
    private var retries = 0

    init(_ params: AIClient.StreamParams) {
        request = params
        request.requiresStudioFinish = true
    }

    mutating func observe(_ event: AIStreamEvent) {
        switch event {
        case .historyAttachmentsOmitted, .disablePrefix: break
        default: received = true
        }
    }

    mutating func replaceAttachments(_ value: DirectorContext.Prepared) {
        request.history = value.history
        request.question = value.question
    }

    mutating func recover(_ error: AIClientError) -> Recovery {
        guard !received, retries < 12 else { return .stop }
        retries += 1
        let openAI = !request.useAccount && request.apiProtocol == .openai
        switch error {
        case .openAISearchParamRejected where openAI && request.openAISearchMode != .none:
            tried.insert(request.openAISearchMode)
            let next = AIClient.nextOpenAISearchFallback(
                current: request.openAISearchMode, tried: tried, baseUrl: request.baseUrl
            )
            guard !tried.contains(next) else { return .stop }
            request.openAISearchMode = next
            if next == .none { request.searchEnabled = false }
        case .openAIThinkingParamRejected where openAI && request.openAIIncludeThinking:
            request.openAIIncludeThinking = false
        case .openAIFileBlockRejected where openAI && !request.openAIForceInlineFallback:
            if request.openAIFileBlockStyle == .deepseekFlat && !AIClient.isDeepSeekHost(request.baseUrl) {
                request.openAIFileBlockStyle = .openaiNested
            } else {
                guard request.question.files.allSatisfy({
                    $0.isImage || AIClient.canInlineTextFile(name: $0.name, size: $0.size)
                }) else { return .stop }
                request.openAIForceInlineFallback = true
            }
        case .tooManyImages(let cap, _) where cap > 0 && cap < request.imageCap:
            request.imageCap = cap
        case .unsupportedImage(let ids, _):
            let historical = Set(request.history.flatMap(\.files).compactMap { $0.isImage ? $0.serverId : nil })
            let current = Set(request.question.files.compactMap(\.serverId))
            let excluded = Set(ids).intersection(historical).subtracting(current).subtracting(request.rejectedFileIds)
            guard !excluded.isEmpty else { return .stop }
            request.rejectedFileIds.formUnion(excluded)
        case .invalidatedFiles(let ids, _) where !refreshed && !ids.isEmpty:
            refreshed = true
            return .refresh(ids)
        default:
            guard !request.omitExtendedFor1M, error.is32kInputLimit else { return .stop }
            request.omitExtendedFor1M = true
            request.searchEnabled = false
            request.openAISearchMode = .none
        }
        return .retry
    }
}

struct DirectorEvidence {
    private(set) var tools = [ReplyBlock]()
    private(set) var citations = [TextCitation]()
    private(set) var signature = ""

    mutating func observe(_ event: AIStreamEvent) {
        switch event {
        case .blockStart(_, let block):
            switch block {
            case .serverToolUse, .webSearchResult, .webFetchResult: tools.append(block)
            case .text(_, _, let sources, _): append(sources)
            case .thinking(_, _, let initial, _, _, _): signature += initial ?? ""
            }
        case .prependToolBlocks(let blocks): tools.insert(contentsOf: blocks, at: 0)
        case .citationDelta(_, let citation): append([citation])
        case .signatureDelta(_, let value): signature += value
        default: break
        }
    }

    private mutating func append(_ values: [TextCitation]) {
        for value in values where !citations.contains(value) { citations.append(value) }
    }

    var synthesisSources: String {
        var lines = [String]()
        var seen = Set<String>()
        func add(_ url: String, _ title: String?, _ snippet: String?) {
            guard lines.count < 8, seen.insert(url).inserted,
                  let link = URL(string: url), WebLinkPolicy.allows(link) else { return }
            lines.append("\((title ?? "").prefix(160)) \(url.prefix(480))\n\((snippet ?? "").prefix(400))")
        }
        for tool in tools {
            switch tool {
            case .webSearchResult(_, _, _, let items, _):
                for item in items { add(item.url, item.title, item.snippet) }
            case .webFetchResult(_, _, _, let result, _):
                if let link = result.url { add(link, result.title, nil) }
            default: break
            }
        }
        for value in citations { add(value.url, value.title, value.citedText) }
        return lines.isEmpty ? "" : "【本轮检索资料，仅供参考】\n" + lines.joined(separator: "\n") + "\n\n"
    }
}
