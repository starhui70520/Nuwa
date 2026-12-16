import Foundation

/// Small synchronous state for services that run on multiple queues on iOS 15.
/// Construct owned state inside the closure. Return only Sendable values, and
/// never invoke a client callback or start nested work while holding the lock.
final class LockedState<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ makeValue: () -> Value) {
        value = makeValue()
    }

    func withLock<Result: Sendable>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
