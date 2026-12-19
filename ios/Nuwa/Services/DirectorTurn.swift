/// 模块职责：为群像创作导演双阶段回合（首轮规划 + 子角色演绎 + 次轮汇总成文）提供子角色私密对话历史筛选（`DirectorContext`）、前置失败自愈重试封装（`DirectorAttempt`）及首轮联网检索证据收集器（`DirectorEvidence`）。
/// 调用链与依赖：由 `ChatStore` 的导演模式生成链路与 `CharacterCreationService.receiveDirectorResponse` 调用，依赖 `StreamRecovery`、`WebLinkPolicy` 与 `AIClient`。
/// 核心约束与不变量：`DirectorContext.dialogue` 仅能向当前被调用的子角色回放该角色自身在当前可见分支上的最近 4 次成功演绎问答，严禁混入其他角色的提示词、注入设定或私人记忆；`DirectorAttempt` 仅在模型尚未输出任何可见增量前允许针对单个明确被拒参数/过期文件执行有限重试，次轮汇总失败绝不重复扣费重跑已完成的子角色调用。

import Foundation

/// 导演回合上下文构造器：负责提取单角色专属历史对话与组装次轮汇总请求参数。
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
        let sessionKey = session.uuidString
        for message in visible.reversed() where message.role == .assistant && message.status == .done {
            let key = message.id.uuidString
            let lowerKey = key.lowercased()
            let records: [CharacterInvocationRecord]
            if let upper = calls[key], let lower = calls[lowerKey], lowerKey != key {
                records = upper + lower
            } else if let direct = calls[key] ?? calls[lowerKey] {
                records = direct
            } else {
                continue
            }
            for call in records.sorted(by: { $0.seqOrder > $1.seqOrder }) {
                guard CharacterStudioStore.canonicalUUIDKey(call.sessionId) == sessionKey,
                      CharacterStudioStore.canonicalUUIDKey(call.assistantMessageId) == key,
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

    /// 基于首轮导演请求参数构造次轮融合汇总（Synthesis）请求：清空首轮已消费的文件排除集与请求作用域、关闭二次联网搜索与思考开关以专注成文。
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
/// 跟踪导演单轮流式请求的状态观测与参数/过期附件前置自愈决策器（上限 12 次重试）。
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

/// 捕获导演首轮流式阶段产生的联网搜索块、网页抓取结果、角标引用与思考签名，并在次轮汇总时提取最多 8 条通过 `WebLinkPolicy` 安全校验的参考资料摘要。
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
