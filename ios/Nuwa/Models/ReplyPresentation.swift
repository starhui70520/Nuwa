/// 模块职责：将 `ChatMessage` 持久化的原始流式 `ReplyBlock` 序列投影为面向 UI 渲染的只读视图模型（`ReplyPresentation`），负责配对乱序到达的工具调用与结果、合并同类搜索/网页操作步骤、编号去重引用来源并将裸角标 `[N]` 转换为 `[citation:N]` 徽标。
/// 调用链与依赖：1:1 对齐 `chat-demo/src/services/chat/view.ts`（`buildReplyView` 与 `convertInlineNumericCitations`），输入为 `ChatModels.swift` 中的 `ChatMessage`，输出供消息气泡、深度思考折叠面板、搜索来源抽屉及复制/TTS 纯文本读取。
/// 核心约束与不变量：此投影严禁反写回 `ChatMessage`；工具结果按 `toolUseId` 配对但步骤位置必须锚定在发起调用的位置；裸数字角标 `[N]` 转换必须严格跳过围栏代码块、行内代码、标识符下标（如 `arr[1]`）与 Markdown 链接（`[1](url)` / `[1]:`）。

import Foundation

/// 助手消息的只读展示层投影模型：聚合思考过程、工具前导语（preamble）、搜索/读网页步骤折叠流、Markdown 正文与去角标纯文本。
struct ReplyPresentation {
    /// 单个工具步骤的运行状态。
    enum Status { case active, done, failed }

    /// 合并后的联网搜索步骤视图模型（区分普通搜索、深度搜索与图片搜索）。
    struct Search {
        let kind: String
        var queries: [String]
        var results: [WebSearchResultItem]
        var status: Status

        var deep: Bool { kind == "deep_search" || kind == "deep_image_search" }
        var images: Bool { kind == "image_search" || kind == "deep_image_search" }

        /// 将同类型的后续搜索查询词与结果去重合并到当前搜索步骤中，并按“任一活跃则活跃”规则聚合状态。
        mutating func merge(_ other: Search) {
            queries += other.queries
            var seen = Set(results.map(\.url))
            results += other.results.filter { seen.insert($0.url).inserted }
            if status == .active || other.status == .active { status = .active }
            else if other.status == .done { status = .done }
        }
    }

    /// 网页打开/阅读/页内查找的单条页面状态项。
    struct Page: Identifiable {
        let id: UUID
        let label: String
        let url: String?
        let status: Status
    }

    /// 服务端网页工具的具体动作分类。
    enum PageAction: String { case open = "open_page", find = "find_in_page", read = "read_link" }

    /// 深度思考与联网过程折叠区内的单个时间线步骤。
    struct Step: Identifiable {
        enum Body {
            case thought(String), preamble(String), search(Search), pages(PageAction, [Page])
        }
        let id: UUID
        var body: Body
    }

    var steps: [Step] = []
    var answer = ""
    var copyAnswer = ""
    var citations: [TextCitation] = []
    var sources: [WebSearchResultItem] = []
    var results: [WebSearchResultItem] = []
    var thinkingSeconds: Double?
    var hasDisclosure = false
    let isStreaming: Bool
    let stopped: Bool
    var processing: Bool { isStreaming && answer.isEmpty }

    /// 按 URL 去重并分配稳定 1-based 引用序号（`[1..N]`）的内部来源注册表，后续同 URL 条目会自动补全缺失标题、摘要与站点图标。
    private final class SourceRegistry {
        var list: [WebSearchResultItem] = []
        private var indexByUrl: [String: Int] = [:]

        @discardableResult
        func add(_ item: WebSearchResultItem) -> Int {
            let trimmedUrl = item.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedUrl.isEmpty else { return 0 }
            if let idx = indexByUrl[trimmedUrl] {
                let prev = list[idx]
                list[idx] = WebSearchResultItem(
                    url: prev.url,
                    title: (prev.title == prev.url && item.title != trimmedUrl) ? item.title : prev.title,
                    snippet: prev.snippet ?? item.snippet,
                    siteName: prev.siteName ?? item.siteName,
                    siteIcon: prev.siteIcon ?? item.siteIcon,
                    pageAge: prev.pageAge ?? item.pageAge,
                    searchProvider: prev.searchProvider ?? item.searchProvider
                )
                return idx + 1
            }
            let normalized = WebSearchResultItem(
                url: trimmedUrl,
                title: item.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? trimmedUrl : item.title,
                snippet: item.snippet,
                siteName: item.siteName,
                siteIcon: item.siteIcon,
                pageAge: item.pageAge,
                searchProvider: item.searchProvider
            )
            list.append(normalized)
            indexByUrl[trimmedUrl] = list.count - 1
            return list.count
        }
    }

    /// 从单条 `ChatMessage` 构建完整的展示层投影：处理拒答短路、收集工具结果映射、注册搜索来源、拼接思考/工具步骤与最终回答角标。
    init(_ message: ChatMessage) {
        isStreaming = message.isStreaming
        stopped = message.status == .stopped
        if message.stopReason == "refusal" {
            answer = message.fullTextContent
            copyAnswer = answer
            return
        }

        var responses: [String: ReplyBlock] = [:]
        for block in message.blocks {
            switch block {
            case .webSearchResult(_, let id, _, _, _), .webFetchResult(_, let id, _, _, _):
                responses[id] = block
            default: break
            }
        }

        let registry = SourceRegistry()
        var orderedSearchResults: [WebSearchResultItem] = []
        var seenSearchUrls = Set<String>()
        for block in message.blocks {
            guard case .serverToolUse(_, let call) = block else { continue }
            let response = responses[call.id]
            if case .webSearchResult(_, _, _, let items, _) = response {
                for item in items {
                    let idx = registry.add(item)
                    if idx > 0 && seenSearchUrls.insert(item.url).inserted {
                        orderedSearchResults.append(registry.list[idx - 1])
                    }
                }
            } else if case .webFetchResult(_, _, _, let fetch, _) = response,
                      call.kind == "deep_search",
                      fetch.errorCode == nil,
                      let fetchedUrl = fetch.url, !fetchedUrl.isEmpty {
                registry.add(WebSearchResultItem(
                    url: fetchedUrl,
                    title: fetch.title ?? fetchedUrl,
                    snippet: nil,
                    siteName: nil,
                    siteIcon: nil,
                    pageAge: fetch.publishedAt
                ))
            }
        }
        // Also collect any orphan webSearchResult blocks not paired with a serverToolUse.
        for block in message.blocks {
            if case .webSearchResult(_, _, _, let items, _) = block {
                for item in items {
                    let idx = registry.add(item)
                    if idx > 0 && seenSearchUrls.insert(item.url).inserted {
                        orderedSearchResults.append(registry.list[idx - 1])
                    }
                }
            }
        }

        struct PendingTextChunk {
            let id: UUID
            let text: String
            let citations: [TextCitation]
        }

        var pendingText: [PendingTextChunk] = []
        var hasStructuredText = false
        var hasThinking = false
        var duration: Double = 0
        var hasDuration = false
        var ordinarySearches: [String: Int] = [:]

        func joinChunks(_ chunks: [PendingTextChunk]) -> (markdown: String, plain: String, citations: [TextCitation]) {
            let hasStructuredCitations = chunks.contains { !$0.citations.isEmpty }
            var markdown = ""
            var plain = ""
            var flatCitations: [TextCitation] = []
            var seenCiteUrls = Set<String>()
            for chunk in chunks {
                plain += chunk.text
                var indices: [Int] = []
                var seenIdx = Set<Int>()
                for cite in chunk.citations {
                    if seenCiteUrls.insert(cite.url).inserted {
                        flatCitations.append(cite)
                    }
                    let idx = registry.add(WebSearchResultItem(
                        url: cite.url,
                        title: cite.title ?? cite.url,
                        snippet: nil,
                        siteName: nil,
                        siteIcon: nil,
                        pageAge: nil
                    ))
                    if idx > 0 && seenIdx.insert(idx).inserted {
                        indices.append(idx)
                    }
                }
                if indices.isEmpty {
                    markdown += chunk.text
                } else {
                    var bodyEnd = chunk.text.endIndex
                    while bodyEnd > chunk.text.startIndex {
                        let prev = chunk.text.index(before: bodyEnd)
                        if chunk.text[prev].isWhitespace {
                            bodyEnd = prev
                        } else {
                            break
                        }
                    }
                    markdown += chunk.text[..<bodyEnd]
                    for idx in indices {
                        markdown += "[citation:\(idx)]"
                    }
                    markdown += chunk.text[bodyEnd...]
                }
            }
            if !hasStructuredCitations && !registry.list.isEmpty {
                let converted = Self.convertInlineNumericCitations(markdown, maxIndex: registry.list.count)
                return (converted.markdown, Self.stripCitationTags(converted.plain), flatCitations)
            }
            let cleanPlain = registry.list.isEmpty ? plain : Self.stripCitationTags(plain)
            return (markdown, cleanPlain, flatCitations)
        }

        func flushPreamble() {
            guard let first = pendingText.first else { return }
            let joined = joinChunks(pendingText)
            if !joined.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                steps.append(Step(id: first.id, body: .preamble(joined.markdown)))
            }
            pendingText.removeAll()
        }

        for block in message.blocks {
            switch block {
            case .text(let id, let text, let references, let isTemplate):
                hasStructuredText = true
                guard !isTemplate else { continue }
                pendingText.append(PendingTextChunk(id: id, text: text, citations: references))
            case .thinking(let id, let text, _, let start, let end, let elapsed):
                hasThinking = true
                if let seconds = elapsed ?? start.flatMap({ start in end.map { $0.timeIntervalSince(start) } }) {
                    duration += seconds
                    hasDuration = true
                }
                guard !text.isEmpty else { continue }
                flushPreamble()
                if let last = steps.last, case .thought(let previous) = last.body {
                    steps[steps.count - 1].body = .thought(previous + text)
                } else {
                    steps.append(Step(id: id, body: .thought(text)))
                }
            case .serverToolUse(let id, let call):
                let response = responses[call.id]
                if call.action == "search" {
                    flushPreamble()
                    var items: [WebSearchResultItem] = []
                    var status: Status = isStreaming ? .active : .failed
                    if case .webSearchResult(_, _, _, let found, let error) = response {
                        var seen: Set<String> = []
                        items = found.filter { seen.insert($0.url).inserted }
                        status = error == nil ? .done : .failed
                    }
                    let group = Search(kind: call.kind, queries: call.queries, results: items, status: status)
                    let target = group.deep ? steps.indices.last : ordinarySearches[call.kind]
                    if let target, case .search(var existing) = steps[target].body, existing.kind == group.kind {
                        existing.merge(group)
                        steps[target].body = .search(existing)
                    } else {
                        if !group.deep { ordinarySearches[call.kind] = steps.count }
                        steps.append(Step(id: id, body: .search(group)))
                    }
                } else if let action = PageAction(rawValue: call.action) {
                    var url = call.url
                    var title: String?
                    var status: Status = isStreaming ? .active : .failed
                    if case .webFetchResult(_, _, _, let result, _) = response {
                        url = url ?? result.url
                        title = result.title
                        status = result.errorCode == nil ? .done : .failed
                    }
                    if action == .read && (url?.isEmpty != false || status != .active) { continue }
                    flushPreamble()
                    let page = Page(id: id, label: action == .find ? call.pattern ?? "" : title ?? url ?? "", url: url, status: status)
                    if let last = steps.last, case .pages(action, let pages) = last.body {
                        steps[steps.count - 1].body = .pages(action, pages + [page])
                    } else {
                        steps.append(Step(id: id, body: .pages(action, [page])))
                    }
                }
            case .webSearchResult, .webFetchResult: break
            }
        }

        if hasStructuredText {
            let joined = joinChunks(pendingText)
            answer = joined.markdown
            copyAnswer = joined.plain
            citations = joined.citations
        } else {
            if !registry.list.isEmpty {
                let converted = Self.convertInlineNumericCitations(message.content, maxIndex: registry.list.count)
                answer = converted.markdown
                copyAnswer = Self.stripCitationTags(converted.plain)
            } else {
                answer = message.content
                copyAnswer = message.content
            }
        }
        if !hasThinking, !message.reasoning.isEmpty {
            hasThinking = true
            steps.insert(Step(id: message.id, body: .thought(message.reasoning)), at: 0)
        }
        if answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            answer = ""
            copyAnswer = ""
        }
        sources = registry.list
        results = orderedSearchResults.isEmpty ? registry.list : orderedSearchResults
        hasDisclosure = (hasThinking || (message.thinkingEnabled && processing)) && (!steps.isEmpty || processing)
        thinkingSeconds = hasDuration ? duration : message.thinkingSeconds
    }

    private static let citationTagRegex = try? NSRegularExpression(pattern: "\\[citation:\\d+\\]")

    /// 从复制/朗读用的纯文本中剥离所有 `[citation:N]` 内部标记。
    private static func stripCitationTags(_ input: String) -> String {
        guard input.contains("[citation:"), let regex = citationTagRegex else { return input }
        let range = NSRange(input.startIndex..., in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: "")
    }

    /// 严格镜像 `chat-demo/src/services/chat/view.ts#convertInlineNumericCitations`：
    /// 将围栏代码块、行内反引号、变量下标及 Markdown 链接以外的裸引用 `[N]`（`1 <= N <= maxIndex`，支持连续 `[1] [2]`）转换为 `[citation:N]` 徽标语法，并在 `plain` 输出中同步剔除。
    static func convertInlineNumericCitations(_ input: String, maxIndex: Int) -> (markdown: String, plain: String) {
        guard maxIndex > 0, input.contains("[") else { return (input, input) }
        let chars = Array(input)
        let len = chars.count
        var mdOut = ""
        var txtOut = ""
        mdOut.reserveCapacity(input.count + 32)
        txtOut.reserveCapacity(input.count)
        var i = 0
        var inFence = false
        var fenceChar: Character = "`"
        var fenceLen = 0
        var inlineTicks = 0

        func isIdentChar(_ ch: Character) -> Bool {
            (ch >= "a" && ch <= "z") || (ch >= "A" && ch <= "Z") || (ch >= "0" && ch <= "9") || ch == "_" || ch == "$"
        }

        func isAsciiDigit(_ ch: Character) -> Bool {
            ch >= "0" && ch <= "9"
        }

        while i < len {
            let atLineStart = (i == 0 || chars[i - 1] == "\n")
            if inlineTicks == 0 && atLineStart {
                var j = i
                while j < len && chars[j] == " " { j += 1 }
                if j < len && (chars[j] == "`" || chars[j] == "~") {
                    let ch = chars[j]
                    var k = j
                    while k < len && chars[k] == ch { k += 1 }
                    let run = k - j
                    if !inFence && run >= 3 {
                        inFence = true
                        fenceChar = ch
                        fenceLen = run
                        var eol = k
                        while eol < len && chars[eol] != "\n" { eol += 1 }
                        if eol < len { eol += 1 }
                        let line = String(chars[i..<eol])
                        mdOut += line
                        txtOut += line
                        i = eol
                        continue
                    }
                    if inFence && ch == fenceChar && run >= fenceLen {
                        var rest = k
                        while rest < len && (chars[rest] == " " || chars[rest] == "\r") { rest += 1 }
                        if rest == len || chars[rest] == "\n" {
                            inFence = false
                            let end = rest < len ? rest + 1 : len
                            let line = String(chars[i..<end])
                            mdOut += line
                            txtOut += line
                            i = end
                            continue
                        }
                    }
                }
            }
            if inFence {
                var eol = i
                while eol < len && chars[eol] != "\n" { eol += 1 }
                if eol < len { eol += 1 }
                let line = String(chars[i..<eol])
                mdOut += line
                txtOut += line
                i = eol
                continue
            }
            if chars[i] == "`" {
                var k = i
                while k < len && chars[k] == "`" { k += 1 }
                let run = k - i
                if inlineTicks == 0 {
                    inlineTicks = run
                } else if inlineTicks == run {
                    inlineTicks = 0
                }
                let chunk = String(chars[i..<k])
                mdOut += chunk
                txtOut += chunk
                i = k
                continue
            }
            if inlineTicks == 0 {
                let prevChar: Character? = i > 0 ? chars[i - 1] : nil
                var scan = i
                while scan < len && (chars[scan] == " " || chars[scan] == "\t") { scan += 1 }
                if scan < len && chars[scan] == "[" && (scan > i || prevChar.map { !isIdentChar($0) } ?? true) {
                    var cursor = scan
                    var nums: [Int] = []
                    while cursor < len && chars[cursor] == "[" {
                        let numStart = cursor + 1
                        var numEnd = numStart
                        while numEnd < len && isAsciiDigit(chars[numEnd]) { numEnd += 1 }
                        if numEnd == numStart || numEnd - numStart > 3 || numEnd >= len || chars[numEnd] != "]" {
                            break
                        }
                        let nextAfter: Character? = (numEnd + 1 < len) ? chars[numEnd + 1] : nil
                        if nextAfter == "(" || nextAfter == ":" {
                            break
                        }
                        guard let value = Int(String(chars[numStart..<numEnd])), value >= 1 && value <= maxIndex else {
                            break
                        }
                        nums.append(value)
                        cursor = numEnd + 1
                        var ws = cursor
                        while ws < len && chars[ws] == " " { ws += 1 }
                        if ws < len && chars[ws] == "[" {
                            var p = ws + 1
                            while p < len && isAsciiDigit(chars[p]) { p += 1 }
                            if p > ws + 1 && p - (ws + 1) <= 3 && p < len && chars[p] == "]" {
                                let pNext: Character? = (p + 1 < len) ? chars[p + 1] : nil
                                if pNext != "(" && pNext != ":",
                                   let nextVal = Int(String(chars[(ws + 1)..<p])),
                                   nextVal >= 1 && nextVal <= maxIndex {
                                    cursor = ws
                                }
                            }
                        }
                    }
                    if !nums.isEmpty && (!atLineStart || scan > i) {
                        for n in nums {
                            mdOut += "[citation:\(n)]"
                        }
                        i = cursor
                        continue
                    }
                }
            }
            mdOut.append(chars[i])
            txtOut.append(chars[i])
            i += 1
        }
        return (mdOut, txtOut)
    }
}
