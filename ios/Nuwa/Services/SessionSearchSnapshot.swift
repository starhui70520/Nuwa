import Foundation

/// 模块职责：定义侧边栏抽屉的时间分桶随机访问行集合（`SessionRowBucket`）以及会话全文+标题混合搜索的不可变结果快照（`SessionSearchSnapshot`）。
/// 调用链与依赖：上游由 `SessionDrawerSnapshot`、`SessionDrawerView` 及侧边栏搜索任务构建与消费；依赖 `SearchTokenizer`、`SessionListStore`、`SessionSummaryItem` 与 `SearchHit`。
/// 核心约束：
/// 1. 内存最小化：仅正文命中保留完整的 `SearchHit` 跳转锚点；纯标题命中仅记录 `summaries` 整型下标，可见行渲染时再按需调用 `titleHit` 生成高亮摘要。
/// 2. ASCII 字节快筛：单条长度 ≤32 的纯 ASCII 查询词对纯 ASCII 标题直接走连续 UTF-8 字节扫描，多词或含非 ASCII/Unicode 组合字符标题回退至 `SearchTokenizer.matchesAllClauses`。

/// 绑定到不可变会话目录缓冲区的单个时间分桶（如“置顶”、“今天”、“最近 7 天”）行集合，滚动扩容时共享底层存储。
struct SessionRowBucket: Identifiable, RandomAccessCollection, Sendable {
    let kind: SessionBucket.Kind
    private let sessions: ArraySlice<SessionSummaryItem>
    private let offsets: ArraySlice<Int>?

    init(kind: SessionBucket.Kind, sessions: ArraySlice<SessionSummaryItem>, offsets: ArraySlice<Int>? = nil) {
        self.kind = kind
        self.sessions = sessions
        self.offsets = offsets
    }

    var id: String { kind.id }
    var startIndex: Int { offsets?.startIndex ?? sessions.startIndex }
    var endIndex: Int { offsets?.endIndex ?? sessions.endIndex }

    subscript(position: Int) -> SessionSummaryItem {
        sessions[offsets?[position] ?? position]
    }
}

/// 侧边栏会话搜索结果不可变快照：融合 FTS 正文命中与实时标题匹配，并按当前日期重算时间分桶边界。
struct SessionSearchSnapshot: Sendable {
    let query: String
    let revision: UInt64
    private let summaries: [SessionSummaryItem]
    private let clauses: [String]
    private let offsets: [Int]
    private let sections: [SessionBucketSlice]
    private let bodyHits: [UUID: SearchHit]

    var count: Int { offsets.count }

    /// 解析搜索词并扫描会话目录（每 128 条响应任务取消），合并正文命中与标题命中生成分桶偏移快照。
    static func build(
        query: String,
        revision: UInt64,
        summaries: [SessionSummaryItem],
        bodyHits: [UUID: SearchHit],
        now: Date = Date()
    ) -> SessionSearchSnapshot? {
        guard !Task.isCancelled else { return nil }
        let clauses = SearchTokenizer.parseQuery(query)?.clauses ?? []
        let asciiNeedle = shortASCIINeedle(clauses)
        var offsets: [Int] = []
        var sections: [SessionBucketSlice] = []
        if !clauses.isEmpty {
            // Re-evaluate date boundaries if the list has stayed open overnight.
            for section in SessionListStore.computeBucketSlices(summaries, now: now) {
                let first = offsets.count
                for index in section.range {
                    if index.isMultiple(of: 128), Task.isCancelled { return nil }
                    let item = summaries[index]
                    if bodyHits[item.id] != nil || matchesTitle(item.title, clauses: clauses, asciiNeedle: asciiNeedle) {
                        offsets.append(index)
                    }
                }
                if first < offsets.count {
                    sections.append(SessionBucketSlice(kind: section.kind, range: first..<offsets.count))
                }
            }
        }
        guard !Task.isCancelled else { return nil }
        return SessionSearchSnapshot(
            query: query, revision: revision, summaries: summaries, clauses: clauses,
            offsets: offsets, sections: sections, bodyHits: bodyHits
        )
    }

    /// Bound the cost of a byte scan. Longer or multiple terms keep the full
    /// matcher, as do non-ASCII titles with normalization or grapheme rules.
    private static func shortASCIINeedle(_ clauses: [String]) -> [UInt8]? {
        guard clauses.count == 1, let clause = clauses.first,
              (1...32).contains(clause.utf8.count),
              clause.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { return nil }
        return Array(clause.utf8)
    }

    private static func matchesTitle(_ title: String, clauses: [String], asciiNeedle: [UInt8]?) -> Bool {
        if let needle = asciiNeedle, title.utf8.allSatisfy({ $0 < 0x80 }),
           let found = title.lowercased().utf8.withContiguousStorageIfAvailable({ bytes in
               guard bytes.count >= needle.count else { return false }
               for i in 0...(bytes.count - needle.count) where bytes[i] == needle[0] {
                   if bytes[i...].starts(with: needle) { return true }
               }
               return false
           }) {
            return found
        }
        return SearchTokenizer.matchesAllClauses(title, clauses: clauses)
    }

    /// 按可见窗口区间返回搜索命中的时间分桶切片数组。
    func rows(in requested: Range<Int>) -> [SessionRowBucket] {
        let window = requested.clamped(to: offsets.indices)
        guard !window.isEmpty else { return [] }
        var buckets: [SessionRowBucket] = []
        for section in sections {
            if section.range.lowerBound >= window.upperBound { break }
            let visible = section.range.clamped(to: window)
            if !visible.isEmpty {
                buckets.append(SessionRowBucket(
                    kind: section.kind, sessions: summaries[...], offsets: offsets[visible]
                ))
            }
        }
        return buckets
    }

    /// 获取指定会话的搜索命中详情（优先返回正文命中锚点，否则按需构造标题高亮摘要）。
    func hit(for item: SessionSummaryItem) -> SearchHit? {
        bodyHits[item.id] ?? Self.titleHit(
            id: item.id, title: item.title, updatedAt: item.updatedAt, clauses: clauses
        )
    }

    /// 使用统一分词器按需提取标题匹配片段与高亮字符区间。
    static func titleHit(id: UUID, title: String, updatedAt: Date, clauses: [String]) -> SearchHit? {
        guard let snippet = SearchTokenizer.extractSnippet(
            title, clauses: clauses, radiusBefore: 24, radiusAfter: 48
        ) else { return nil }
        return SearchHit(
            sessionId: id, messageId: nil, roundNum: 0, isTitleHit: true,
            snippet: snippet.text, highlightStart: snippet.highlightStart,
            highlightEnd: snippet.highlightEnd, updatedAt: updatedAt.timeIntervalSince1970
        )
    }
}
