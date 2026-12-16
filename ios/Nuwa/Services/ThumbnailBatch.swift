import Foundation

/// A timer belongs to one fetch. A late timer must not drain or disarm a newer fetch.
struct ThumbnailBatch<Image> {
    private(set) var generation = 0
    private var pending: [String: Image] = [:]
    private var scheduled = false

    @discardableResult
    mutating func restart() -> Int {
        generation &+= 1
        pending.removeAll()
        scheduled = false
        return generation
    }

    mutating func enqueue(_ image: Image, id: String, generation: Int) -> Bool {
        guard self.generation == generation else { return false }
        pending[id] = image
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    mutating func drain(generation: Int) -> [String: Image]? {
        guard self.generation == generation, scheduled else { return nil }
        defer { pending.removeAll(); scheduled = false }
        return pending
    }
}
