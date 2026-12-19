//
//  PublicationRelaunchUITests.swift
//  NuwaRecoveryUITests
//
//  模块职责：验证离线发布（Offline Publication）事务在跨进程冷启动场景下的崩溃恢复与幂等性。
//  调用链与依赖：XCTest UI Runner（独立进程） -> XCUIApplication 启动参数 `-NUWA_PUBLICATION_RECOVERY` ->
//              宿主 App 离线发布恢复状态机与 `nuwa.publication.status` 状态标记视图。
//  核心约束：仅在 DEBUG + Simulator 环境下编译运行；每个阶段必须在独立 run UUID 工作区中经历
//           interrupt -> recover -> verify 三次完整进程生命周期，确保文件搬移与 SQLite 提交原子收敛。
//

#if DEBUG && targetEnvironment(simulator)
import XCTest

/// 离线发布跨进程中断与冷启动恢复 UI 测试套件。
/// 测试运行器与宿主应用处于不同进程；每个用例在指定发布阶段中断现场后，
/// 在同一隔离工作区内连续执行两次冷启动以验证恢复与二次校验幂等性。
final class PublicationRelaunchUITests: XCTestCase {
    /// 验证发布意图已写入日志但尚未移动首个文件时中断，冷启动后能安全回滚或重放并收敛至已验证状态。
    @MainActor
    func testRecordedBeforeFirstMove() throws { try interrupt("recorded") }

    /// 验证首个附件文件已移动、其余文件尚未完成搬移时中断，冷启动恢复不会产生孤儿文件或半成品状态。
    @MainActor
    func testFirstFileMoved() throws { try interrupt("first") }

    /// 验证全部文件均已移动到位但 SQLite 数据库事务尚未提交时中断，冷启动能完成原子恢复或清理。
    @MainActor
    func testAllFilesMovedBeforeCommit() throws { try interrupt("all") }

    /// 验证 SQLite 数据库已提交但发布确认标记尚未落盘时中断，冷启动恢复不会回滚已提交数据且二次校验通过。
    @MainActor
    func testDatabaseCommittedBeforeAcknowledgement() throws { try interrupt("committed") }

    /// 驱动宿主应用依次经历指定阶段的中断造势（`interrupt`）、冷启动恢复（`recover`）与状态核验（`verify`）。
    /// - Parameter phase: 注入中断的发布阶段标识（`recorded` / `first` / `all` / `committed`）。
    @MainActor
    private func interrupt(_ phase: String) throws {
        let run = UUID().uuidString
        let app = XCUIApplication()
        defer { app.terminate() }

        for (launch, expected) in [
            ("interrupt", "ready-" + phase), ("recover", "recovered"), ("verify", "verified")
        ] {
            app.launchArguments = ["-NUWA_PUBLICATION_RECOVERY", run, phase, launch]
            app.launch()
            let marker = app.staticTexts["nuwa.publication.status"]
            guard marker.waitForExistence(timeout: 30) else {
                return XCTFail("Missing offline publication scene for \(phase), \(launch)")
            }
            let finished = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label == %@ OR label BEGINSWITH %@", expected, "failed-"),
                object: marker
            )
            guard XCTWaiter.wait(for: [finished], timeout: 45) == .completed, marker.label == expected else {
                return XCTFail("Unexpected result for \(phase), \(launch): \(marker.label)")
            }
            app.terminate()
            guard app.wait(for: .notRunning, timeout: 20) else {
                return XCTFail("Application did not terminate for \(phase), \(launch)")
            }
        }
    }
}
#endif
