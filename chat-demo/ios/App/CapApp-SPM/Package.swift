// swift-tools-version: 5.9
/// 模块职责：Capacitor iOS 宿主工程的 Swift Package Manager（SPM）包清单定义（`CapApp-SPM`）。
/// 调用链与依赖：上游由 Xcode 工程（`App.xcodeproj`）在编译期解析并链接；下游精确锁定依赖 `capacitor-swift-pm` 8.6.2，
/// 向宿主 Target 导出 `Capacitor` 与 `Cordova` 核心运行时模块。
/// 核心约束：首行 `// swift-tools-version: 5.9` 为 SwiftPM 语法硬约束，绝不可下移；本文件受 Capacitor CLI 同步托管，禁止手工篡改依赖声明。
import PackageDescription

// DO NOT MODIFY THIS FILE - managed by Capacitor CLI commands
let package = Package(
    name: "CapApp-SPM",
    platforms: [.iOS(.v15)],
    products: [
        .library(
            name: "CapApp-SPM",
            targets: ["CapApp-SPM"])
    ],
    dependencies: [
        .package(url: "https://github.com/ionic-team/capacitor-swift-pm.git", exact: "8.6.2")
    ],
    targets: [
        .target(
            name: "CapApp-SPM",
            dependencies: [
                .product(name: "Capacitor", package: "capacitor-swift-pm"),
                .product(name: "Cordova", package: "capacitor-swift-pm")
            ]
        )
    ]
)
