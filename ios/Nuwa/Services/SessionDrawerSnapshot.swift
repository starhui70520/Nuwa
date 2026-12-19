import Foundation

/// 模块职责：在每次目录列表或会话绑定版本（`Revision`）变更时一次性完成全量会话摘要与角色/创作项目绑定的后台预连接（Join），为侧边栏抽屉提供 O(1) 窗口切片视图。
/// 调用链与依赖：上游由 `SessionDrawerView` / 会话列表控制器在版本号变化时异步调用 `prepare`；依赖 `SessionSummaryItem`、`SessionBucketSlice`、`SessionRowBucket` 与 `SessionCreationBinding`。
/// 核心约束：
/// 1. 零冗余拷贝：分组结果仅存储指向同一不可变 `summaries` 数组的整型下标偏移量（`ordinaryOffsets` / `projectOffsets` / `latestCharacterOffsets`），支持 30 万会话规模下的低内存驻留。
/// 2. 稀疏加速与可取消性：当绑定数量远小于总会话数时构建 `UUID` 预过滤集合避免逐行格式化字符串；后台 `Task.detached` 每 256 行检查一次取消标记并联动 `withTaskCancellationHandler`。
struct SessionDrawerSnapshot: Sendable {
    /// 抽屉快照联合修订号（会话目录版本 + 创作绑定版本）。
    struct Revision: Equatable, Sendable {
        let list: UInt64
        let bindings: UInt64
    }

    /// 特定创作项目组下的随机访问会话行切片（基于下标间接寻址）。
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

    /// 构建无任何角色/创作项目绑定的零偏移直通抽屉快照。
    static func unbound(
        revision: Revision, summaries: [SessionSummaryItem], slices: [SessionBucketSlice]
    ) -> Self {
        Self(revision: revision, summaries: summaries, sections: slices,
             ordinaryOffsets: nil, projectOffsets: [:], latestCharacterOffsets: [:])
    }

    /// 异步在后台分离任务中构建会话目录与创作绑定的连接索引快照；任务取消时联动终止计算并返回 `nil`。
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
                guard sparseIDs?.contains(item.id) != false,
                      let binding = bindings[item.id.uuidString] ?? bindings[item.id.uuidString.lowercased()] else {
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

    /// 按请求的可见行区间裁剪并返回普通对话的时间分桶切片列表。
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

    /// 返回指定创作项目组关联的会话总数。
    func projectCount(_ groupId: String) -> Int { projectOffsets[groupId]?.count ?? 0 }

    /// 按请求的区间切片返回指定创作项目组下的会话集合（按 `updatedAt` 降序）。
    func projectRows(_ groupId: String, in requested: Range<Int>) -> ProjectRows {
        let offsets = projectOffsets[groupId] ?? []
        return ProjectRows(summaries: summaries, offsets: offsets[requested.clamped(to: offsets.indices)])
    }

    /// 查找独立单角色私聊模式下指定角色最近活跃的会话 `UUID`。
    func existingCharacterSessionId(for characterId: String) -> UUID? {
        latestCharacterOffsets[characterId].map { summaries[$0].id }
    }
}
