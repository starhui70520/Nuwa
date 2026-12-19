import Foundation

/// 模块职责：定义角色工坊（Character Studio）各类表单编辑器的防重复异步提交状态机（`StudioSubmission`）以及角色记忆、创作项目、世界书词条的值类型草稿模型。
/// 调用链与依赖：上游由 `CharacterCreationSheets` 中的角色/记忆/项目/世界书编辑表单持有与驱动；依赖 `CharacterMemoryEntry`、`WorldbookEntry`、`LoreActivationMode` 与 `LoreVisibilityScope`。
/// 核心约束：每个编辑器同一时间仅允许一个相同草稿内容的挂起保存操作；异步落库成功回调（`committed`）仅在用户等待期间未继续修改表单（`submitted.draft == current`）时才返回 `true` 允许自动关闭面板或清空输入框，失败时完整保留用户草稿以便直接重试。

/// 泛型表单单飞提交状态机：隔离同一草稿的重复点击，并防止异步保存期间用户新编辑的内容被迟到成功事件误清空或误关闭。
struct StudioSubmission<Draft: Equatable> {
    private var pending: (id: UUID, draft: Draft)?

    init() {}

    /// 尝试登记一次新的草稿提交并生成提交 `UUID`；若与当前挂起草稿完全相同则返回 `nil` 拦截重复提交。
    mutating func begin(_ draft: Draft) -> UUID? {
        guard pending?.draft != draft else { return nil }
        let id = UUID()
        pending = (id, draft)
        return id
    }

    /// 标记指定 `id` 的提交失败，释放挂起锁以允许用户直接原样重试。
    mutating func failed(_ id: UUID) {
        if pending?.id == id { pending = nil }
    }

    /// 确认指定 `id` 的提交已成功落库，并返回当前表单内容是否与提交瞬间保持一致。
    mutating func committed(_ id: UUID, current: Draft) -> Bool {
        guard let submitted = pending, submitted.id == id else { return false }
        pending = nil
        return submitted.draft == current
    }
}

/// 角色记忆新增/编辑表单草稿。
struct StudioMemoryDraft: Equatable {
    var content = ""
    var keywords = ""
    var category = CharacterMemoryEntry.defaultCategory
    var pinned = false

    mutating func clearSavedText() {
        content = ""
        keywords = ""
    }
}

/// 创作项目组编辑表单草稿快照（含项目元数据、参演角色 ID 集合与当前标签页）。
struct StudioProjectDraft: Equatable {
    let id: String
    let name: String
    let description: String
    let cast: Set<String>
    let tab: Int
}

/// 世界书设定词条新增/编辑表单草稿（负责多分隔符关键词拆分与 `WorldbookEntry` 实体转换）。
struct StudioLoreDraft: Equatable {
    let editor = UUID()
    let owner: String
    let entryID: String
    let createdAt: Int64
    var title: String
    var category: String
    var keywords: String
    var content: String
    var activation: LoreActivationMode
    var visibility: LoreVisibilityScope
    var allowedChars: Set<String>
    var priority: Int
    var enabled: Bool

    init(owner: String, entry: WorldbookEntry? = nil) {
        self.owner = owner
        entryID = entry?.id ?? UUID().uuidString
        createdAt = entry?.createdAt ?? Int64(Date().timeIntervalSince1970 * 1000)
        title = entry?.title ?? ""
        category = entry?.category ?? "设定"
        keywords = entry?.keywords.joined(separator: "、") ?? ""
        content = entry?.content ?? ""
        activation = entry?.activationMode ?? .keyword
        visibility = entry?.visibilityScope ?? .allCharacters
        allowedChars = Set(entry?.allowedCharacterIds ?? [])
        priority = entry?.priority ?? 70
        enabled = entry?.enabled ?? true
    }

    var entry: WorldbookEntry {
        let keys = keywords.components(separatedBy: CharacterSet(charactersIn: "、,，/｜| \n\t"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let cleanCategory = category.trimmingCharacters(in: .whitespacesAndNewlines)
        return WorldbookEntry(
            id: entryID, groupId: owner, title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            category: cleanCategory.isEmpty ? "设定" : cleanCategory,
            content: content.trimmingCharacters(in: .whitespacesAndNewlines), keywords: keys,
            activationMode: activation, visibilityScope: visibility,
            allowedCharacterIds: allowedChars.sorted(), priority: priority, enabled: enabled, createdAt: createdAt
        )
    }
}
