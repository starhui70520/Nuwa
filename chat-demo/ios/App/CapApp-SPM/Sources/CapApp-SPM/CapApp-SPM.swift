/// 模块职责：`CapApp-SPM` 本地聚合 Swift Package 的占位源码入口，确保 SPM Target 具备至少一个编译单元。
/// 调用链与依赖：作为 `CapApp-SPM` 库产物由宿主 `App` Target 链接，无外部运行时调用开销。
/// 核心约束：保持轻量纯常量导出，由 Capacitor CLI 模板维护，不承载业务逻辑。

/// 标识当前编译目标为 Capacitor iOS 宿主应用的编译期常量。
public let isCapacitorApp = true
