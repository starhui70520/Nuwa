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
        next.rejectedFileIds.removeAll()
        next.requestScope = nil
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
    typealias Recovery = StreamRecovery.Decision
    private(set) var request: AIClient.StreamParams
    private var recovery = StreamRecovery(maxRetries: 12)

    init(_ params: AIClient.StreamParams) {
        request = params
        request.requiresStudioFinish = true
        request.requestScope = recovery.scope
    }

    mutating func observe(_ event: AIStreamEvent) {
        recovery.observe(event)
    }

    mutating func replaceAttachments(_ value: DirectorContext.Prepared) {
        request.history = value.history
        request.question = value.question
    }

    mutating func recover(_ error: AIClientError) -> Recovery {
        let decision = recovery.recover(error, sent: request)
        if let next = recovery.pending { request = next }
        return decision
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
