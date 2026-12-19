import Foundation

/// 模块职责：提供兼容 iOS 15+ 的轻量级同步互斥状态容器（替代 iOS 16+ `OSAllocatedUnfairLock`）。
/// 调用链与依赖：供跨多线程/多队列并发访问的底层服务（如流式请求作用域、音频/刷新协调器等）持有小粒度可变状态。
/// 核心约束：
/// 1. 必须在构造闭包内完成受管状态的独占初始化，`withLock` 返回值必须满足 `Sendable` 以防可变引用逃逸。
/// 2. 严禁在持有 `NSLock` 期间回调外部客户端闭包或派发嵌套同步任务，防止重入死锁。
final class LockedState<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    /// 通过工厂闭包在容器内部构建受锁保护的初始值。
    init(_ makeValue: () -> Value) {
        value = makeValue()
    }

    /// 在互斥锁保护下原地读写受管状态，并返回满足 `Sendable` 的结果值。
    func withLock<Result: Sendable>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
