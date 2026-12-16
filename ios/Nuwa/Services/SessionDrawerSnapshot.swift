import Foundation

/// Resolve the catalog/binding join once per revision. Rows retain only integer
/// offsets into the same immutable summaries used to create the index.
struct SessionDrawerSnapshot: Sendable {
    struct Revision: Equatable, Sendable {
        let list: UInt64
        let bindings: UInt64
    }

    struct ProjectRows: RandomAccessCollection, Sendable {
        let summaries: [SessionSummaryItem]
        let offsets: ArraySlice<Int>
        var startIndex: Int { offsets.startIndex }
        var endIndex: Int { offsets.endIndex }
        subscript(position: Int) -> SessionSummaryItem { summaries[offsets[position]] }
    }

    let revision: Revision
    private let summaries: [SessionSummaryItem]
    private let sections: [SessionBucketSlice]
    private let ordinaryOffsets: [Int]?
    private let projectOffsets: [String: [Int]]
    private let latestCharacterOffsets: [String: Int]

    var ordinaryCount: Int { ordinaryOffsets?.count ?? summaries.count }

    static func unbound(
        revision: Revision, summaries: [SessionSummaryItem], slices: [SessionBucketSlice]
    ) -> Self {
        Self(revision: revision, summaries: summaries, sections: slices,
             ordinaryOffsets: nil, projectOffsets: [:], latestCharacterOffsets: [:])
    }

    static func prepare(
        revision: Revision, summaries: [SessionSummaryItem], slices: [SessionBucketSlice],
        bindings: [String: SessionCreationBinding]
    ) async -> Self? {
        guard !Task.isCancelled else { return nil }
        guard !bindings.isEmpty, !summaries.isEmpty else {
            return unbound(revision: revision, summaries: summaries, slices: slices)
        }
        let work = Task.detached(priority: .userInitiated) {
            build(revision: revision, summaries: summaries, slices: slices, bindings: bindings)
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private static func build(
        revision: Revision, summaries: [SessionSummaryItem], slices: [SessionBucketSlice],
        bindings: [String: SessionCreationBinding]
    ) -> Self? {
        var ordinary: [Int] = []
        ordinary.reserveCapacity(max(0, summaries.count - bindings.count))
        var sections: [SessionBucketSlice] = []
        var projects: [String: [Int]] = [:]
        var needsSorting = Set<String>()
        var characters: [String: Int] = [:]
        // Avoid formatting every UUID in a large, mostly ordinary catalog.
        // Still verify the original key to preserve legacy case sensitivity.
        let sparseIDs: Set<UUID>? = bindings.count <= 4096 && bindings.count < summaries.count / 8
            ? Set(bindings.keys.lazy.compactMap { UUID(uuidString: $0) })
            : nil

        for slice in slices {
            let start = ordinary.count
            for index in slice.range {
                if index.isMultiple(of: 256), Task.isCancelled { return nil }
                let item = summaries[index]
                guard sparseIDs?.contains(item.id) != false, let binding = bindings[item.id.uuidString] else {
                    ordinary.append(index)
                    continue
                }
                if let group = binding.groupId {
                    // Pinned rows are ordered by pin time in the catalog. Projects
                    // have always used update time, including for grouped characters.
                    if let last = projects[group]?.last, summaries[last].updatedAt < item.updatedAt {
                        needsSorting.insert(group)
                    }
                    projects[group, default: []].append(index)
                }
                if binding.mode == .characterChat, (binding.groupId ?? "").isEmpty,
                   let character = binding.characterId {
                    if let last = characters[character], summaries[last].updatedAt >= item.updatedAt { continue }
                    characters[character] = index
                }
            }
            if start < ordinary.count {
                sections.append(SessionBucketSlice(kind: slice.kind, range: start..<ordinary.count))
            }
        }
        for group in needsSorting {
            guard !Task.isCancelled else { return nil }
            projects[group]?.sort { summaries[$0].updatedAt > summaries[$1].updatedAt }
        }
        guard !Task.isCancelled else { return nil }
        return Self(revision: revision, summaries: summaries, sections: sections,
                    ordinaryOffsets: ordinary, projectOffsets: projects, latestCharacterOffsets: characters)
    }

    func ordinaryRows(in requested: Range<Int>) -> [SessionRowBucket] {
        let window = requested.clamped(to: 0..<ordinaryCount)
        guard !window.isEmpty else { return [] }
        var rows: [SessionRowBucket] = []
        for section in sections {
            if section.range.lowerBound >= window.upperBound { break }
            let visible = section.range.clamped(to: window)
            guard !visible.isEmpty else { continue }
            if let ordinaryOffsets {
                rows.append(SessionRowBucket(kind: section.kind, sessions: summaries[...], offsets: ordinaryOffsets[visible]))
            } else {
                rows.append(SessionRowBucket(kind: section.kind, sessions: summaries[visible]))
            }
        }
        return rows
    }

    func projectCount(_ groupId: String) -> Int { projectOffsets[groupId]?.count ?? 0 }

    func projectRows(_ groupId: String, in requested: Range<Int>) -> ProjectRows {
        let offsets = projectOffsets[groupId] ?? []
        return ProjectRows(summaries: summaries, offsets: offsets[requested.clamped(to: offsets.indices)])
    }

    func existingCharacterSessionId(for characterId: String) -> UUID? {
        latestCharacterOffsets[characterId].map { summaries[$0].id }
    }
}
