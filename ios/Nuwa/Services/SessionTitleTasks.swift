import Foundation

/// One title request per session. A cancelled generator may still return a result.
@MainActor
final class SessionTitleTasks {
    private struct Entry {
        let token: UUID
        let task: Task<Void, Never>
    }

    private var entries: [UUID: Entry] = [:]

    @discardableResult
    func replace<Value: Sendable>(
        for id: UUID,
        generate: @escaping @MainActor () async -> Value,
        apply: @escaping @MainActor (Value) -> Void
    ) -> Task<Void, Never> {
        cancel(for: id)
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.entries[id]?.token == token {
                    self?.entries.removeValue(forKey: id)
                }
            }
            guard !Task.isCancelled, self?.entries[id]?.token == token else { return }
            let result = await generate()
            // No suspension between checking ownership and publishing the title.
            guard !Task.isCancelled, self?.entries[id]?.token == token else { return }
            apply(result)
        }
        entries[id] = Entry(token: token, task: task)
        return task
    }

    func cancel(for id: UUID) {
        entries.removeValue(forKey: id)?.task.cancel()
    }

    func cancelAll() {
        let pending = entries.values
        entries.removeAll()
        for entry in pending { entry.task.cancel() }
    }
}
