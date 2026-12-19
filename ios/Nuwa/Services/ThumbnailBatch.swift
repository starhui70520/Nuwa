import Foundation

/// 模块职责：提供带代数隔离的缩略图微批合并缓冲器，将短时间窗口内高频并发完成的图片解码结果合并为单次 `@Published` 字典更新。
/// 调用链与依赖：由 `RecentPhotosStore` 等缩略图加载器持有并在主线程调用。
/// 核心约束：每次重新拉取（`restart`）均递增 `generation` 并清空旧缓冲；前一批次迟到的定时器回调调用 `drain(generation:)` 时因代数不匹配自动返回 `nil`，绝不误排空或解除新一轮拉取的定时器标记。
struct ThumbnailBatch<Image> {
    private(set) var generation = 0
    private var pending: [String: Image] = [:]
    private var scheduled = false

    /// 递增批次代数、清空未刷新的待发布缩略图并重置定时器调度标记。
    @discardableResult
    mutating func restart() -> Int {
        generation &+= 1
        pending.removeAll()
        scheduled = false
        return generation
    }

    /// 在代数匹配时将单张缩略图放入待发布批次；仅在当前批次尚未安排合并定时器时返回 `true` 通知调用方启动延迟排水。
    mutating func enqueue(_ image: Image, id: String, generation: Int) -> Bool {
        guard self.generation == generation else { return false }
        pending[id] = image
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    /// 在代数匹配且处于已调度状态时一次性取出全部待发布缩略图并复位内部缓冲。
    mutating func drain(generation: Int) -> [String: Image]? {
        guard self.generation == generation, scheduled else { return nil }
        defer { pending.removeAll(); scheduled = false }
        return pending
    }
}
