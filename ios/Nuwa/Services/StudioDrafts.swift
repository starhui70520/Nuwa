import Foundation

/// One pending save per editor. A late success may close or clear only the
/// unchanged form that submitted it. Failure leaves the form and retry intact.
struct StudioSubmission<Draft: Equatable> {
    private var pending: (id: UUID, draft: Draft)?

    init() {}

    mutating func begin(_ draft: Draft) -> UUID? {
        guard pending?.draft != draft else { return nil }
        let id = UUID()
        pending = (id, draft)
        return id
    }

    mutating func failed(_ id: UUID) {
        if pending?.id == id { pending = nil }
    }

    mutating func committed(_ id: UUID, current: Draft) -> Bool {
        guard let submitted = pending, submitted.id == id else { return false }
        pending = nil
        return submitted.draft == current
    }
}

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

struct StudioProjectDraft: Equatable {
    let id: String
    let name: String
    let description: String
    let cast: Set<String>
    let tab: Int
}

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
