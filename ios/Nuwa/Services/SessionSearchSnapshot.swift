import Foundation

/// A drawer section bound to the immutable catalog captured for this search.
/// A larger visible prefix shares the same buffers, including while scrolling back.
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

/// Keep exact title matches as catalog offsets. Only body matches require a
/// retained SearchHit for their jump target. Visible rows materialize title
/// highlights on demand using the same tokenizer as the full-result API.
struct SessionSearchSnapshot: Sendable {
    let query: String
    let revision: UInt64
    private let summaries: [SessionSummaryItem]
    private let clauses: [String]
    private let offsets: [Int]
    private let sections: [SessionBucketSlice]
    private let bodyHits: [UUID: SearchHit]

    var count: Int { offsets.count }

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

    func hit(for item: SessionSummaryItem) -> SearchHit? {
        bodyHits[item.id] ?? Self.titleHit(
            id: item.id, title: item.title, updatedAt: item.updatedAt, clauses: clauses
        )
    }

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
