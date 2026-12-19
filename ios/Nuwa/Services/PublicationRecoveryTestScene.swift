#if DEBUG && targetEnvironment(simulator)
import Foundation
import SwiftUI

/// 模块职责：模拟器 DEBUG 专用的归档导入日志化崩溃恢复（Publication Recovery）多进程探针测试场景。
/// 调用链与依赖：在应用启动入口早于正常业务根视图拦截 `-NUWA_PUBLICATION_RECOVERY` 参数运行；下游直接驱动 `ChatHistoryPersistence` 与 `ArchiveImportStaging` 验证跨进程强杀后的文件与数据库一致性。
/// 核心约束：
/// 1. 隔离性：绝不初始化线上账号、网络服务、共享目录或常规 `ChatStore`，全部测试产物限定于 `Application Support/NuwaPublicationRecovery/<UUID>`。
/// 2. 真实进程边界：`checkProcessBoundary` 通过进程唯一 `processNonce` 与 `launches.json` 严格验证 `interrupt -> recover -> verify` 必须跨越三个独立进程生命周期。
struct PublicationRecoveryTestScene: View {
    static let argument = "-NUWA_PUBLICATION_RECOVERY"
    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains(argument) }

    @State private var status = "starting"

    var body: some View {
        Text(verbatim: status)
            .accessibilityIdentifier("nuwa.publication.status")
            .task {
                guard status == "starting" else { return }
                status = "running"
                guard let probe = PublicationProbe(ProcessInfo.processInfo.arguments) else {
                    status = "failed-arguments"
                    return
                }
                for await result in probe.results() {
                    status = result
                }
            }
    }
}

/// 执行跨进程中断注入（`interrupt`）、崩溃后日志重放清理（`recover`）与最终幂等校验（`verify`）的后台测试探针。
private struct PublicationProbe: Sendable {
    private enum Launch: String, Sendable {
        case interrupt, recover, verify
        var priorLaunches: Int {
            switch self {
            case .interrupt: return 0
            case .recover: return 1
            case .verify: return 2
            }
        }
    }

    private enum Phase: String, Sendable {
        case recorded, first, all, committed
        var step: ArchiveImportStaging.PublicationStep {
            switch self {
            case .recorded: return .recorded
            case .first: return .moved(1)
            case .all: return .moved(2)
            case .committed: return .committed
            }
        }

        var movedFiles: Int {
            switch self {
            case .recorded: return 0
            case .first: return 1
            case .all, .committed: return 2
            }
        }
    }

    private enum Failure: String, Error {
        case unexpectedLaunch, checkpointTimeout, missedCheckpoint, catalog, payload, journal, files, scratch
    }

    private static let processNonce = UUID()
    private let id: UUID
    private let phase: Phase
    private let launch: Launch
    private let root: URL
    private var history: URL { root.appendingPathComponent("history.json") }
    private var files: URL { root.appendingPathComponent("files", isDirectory: true) }

    init?(_ arguments: [String]) {
        guard let i = arguments.firstIndex(of: "-NUWA_PUBLICATION_RECOVERY"), arguments.count > i + 3,
              let id = UUID(uuidString: arguments[i + 1]),
              let phase = Phase(rawValue: arguments[i + 2]),
              let launch = Launch(rawValue: arguments[i + 3]),
              let parent = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        self.id = id
        self.phase = phase
        self.launch = launch
        self.root = parent.appendingPathComponent("NuwaPublicationRecovery", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func results() -> AsyncStream<String> {
        AsyncStream { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                defer { continuation.finish() }
                do {
                    try self.checkProcessBoundary()
                    switch self.launch {
                    case .interrupt:
                        try self.interrupt {
                            continuation.yield("ready-" + self.phase.rawValue)
                        }
                    case .recover:
                        try self.reopen(replay: true)
                        continuation.yield("recovered")
                    case .verify:
                        try self.reopen(replay: false)
                        try FileManager.default.removeItem(at: self.root)
                        continuation.yield("verified")
                    }
                } catch let failure as Failure {
                    continuation.yield("failed-" + failure.rawValue)
                } catch {
                    continuation.yield("failed-io")
                }
            }
        }
    }

    /// 校验当前运行确实处于预期的独立新进程轮次，防止同一进程内视图重建或前后台切换伪造冷启动恢复。
    private func checkProcessBoundary() throws {
        let fm = FileManager.default
        let log = root.appendingPathComponent("launches.json")
        var previous: [UUID] = []
        if launch == .interrupt {
            guard !fm.fileExists(atPath: root.path) else { throw Failure.unexpectedLaunch }
            try fm.createDirectory(at: files, withIntermediateDirectories: true)
        } else {
            previous = try JSONDecoder().decode([UUID].self, from: Data(contentsOf: log))
        }
        guard previous.count == launch.priorLaunches, !previous.contains(Self.processNonce) else {
            throw Failure.unexpectedLaunch
        }
        try JSONEncoder().encode(previous + [Self.processNonce]).write(to: log, options: .atomic)
    }

    /// 构造基线会话与待导入暂存目录，推进 `withJournaledFiles` 至指定检查点后挂起等待外部 XCTest 宿主强杀进程。
    private func interrupt(ready: () -> Void) throws {
        let db = ChatHistoryPersistence()
        guard try db.load(legacyURL: history).isEmpty else { throw Failure.catalog }
        let shared = FileAttachment(name: "shared.png", size: 1, isImage: true, localFileName: "shared.png")
        let original = ChatSession(id: id, title: "original", messages: [
            ChatMessage(role: .user, content: "original", files: [shared])
        ])
        try Data([9]).write(to: files.appendingPathComponent("shared.png"))
        try db.save([original], revisions: [:], legacyURL: history)

        let staging = try ArchiveImportStaging(parent: root)
        try FileManager.default.createDirectory(at: staging.images, withIntermediateDirectories: true)
        try Data([9]).write(to: staging.images.appendingPathComponent("shared.png"))
        try Data([1]).write(to: staging.images.appendingPathComponent("incoming.png"))
        try Data([2]).write(to: staging.images.appendingPathComponent("unused.txt"))
        let item = FileAttachment(name: "incoming.png", size: 1, isImage: true, localFileName: "incoming.png")
        let incoming = ChatSession(title: "incoming", messages: [
            ChatMessage(role: .user, content: "incoming", files: [item])
        ])

        try staging.withJournaledFiles(
            to: files, persistence: db, legacyURL: history,
            checkpoint: { step in
                guard step == phase.step else { return }
                ready()
                // Only this worker waits. The external XCTest process terminates the entire app.
                _ = DispatchSemaphore(value: 0).wait(timeout: .now() + 120)
                throw Failure.checkpointTimeout
            },
            commit: {
                try db.save([original, incoming], revisions: [:], legacyURL: history)
            }
        )
        throw Failure.missedCheckpoint
    }

    /// 重启后校验会话目录、消息载荷、引用文件集合、清理日志回放（`replay == true`）及废弃暂存工作区回收结果。
    private func reopen(replay: Bool) throws {
        let fm = FileManager.default
        let committed = phase == .committed
        let db = ChatHistoryPersistence()
        let sessions = try db.load(legacyURL: history)
        guard sessions.count == (committed ? 2 : 1), sessions.contains(where: { $0.id == id }) else {
            throw Failure.catalog
        }
        for session in sessions {
            let value = try db.loadSession(session.id, revision: 0, legacyURL: history)
            let expected = session.id == id ? "original" : "incoming"
            let name = session.id == id ? "shared.png" : "incoming.png"
            guard value.title == expected, value.messages.count == 1,
                  value.messages.first?.content == expected,
                  value.messages.first?.files.first?.localFileName == name else { throw Failure.payload }
        }
        let jobs = try db.pendingCleanup(legacyURL: history)
        let refs = try db.referencedLocalFiles(legacyURL: history)
        let expectedFiles: Set<String> = committed ? ["shared.png", "incoming.png"] : ["shared.png"]
        guard refs == expectedFiles, jobs.count == (replay ? 1 : 0) else { throw Failure.journal }
        if replay {
            let moved = Set(try fm.contentsOfDirectory(atPath: files.path)).subtracting(["shared.png"])
            let candidates: Set<String> = ["incoming.png", "unused.txt"]
            guard moved.isSubset(of: candidates), moved.count == phase.movedFiles,
                  jobs.first?.localFileNames == candidates.subtracting(refs) else { throw Failure.files }
            for job in jobs {
                try job.removeFiles(in: files, preserving: refs)
                try db.acknowledgeCleanup(job.id, legacyURL: history)
            }
        }
        guard try db.pendingCleanup(legacyURL: history).isEmpty,
              Set(try fm.contentsOfDirectory(atPath: files.path)) == expectedFiles,
              try Data(contentsOf: files.appendingPathComponent("shared.png")) == Data([9]) else {
            throw Failure.journal
        }
        if committed {
            guard try Data(contentsOf: files.appendingPathComponent("incoming.png")) == Data([1]) else {
                throw Failure.files
            }
        }
        let abandoned = try ArchiveImportStaging.removeInterruptedWorkspaces(in: root)
        guard abandoned == (replay ? 1 : 0) else { throw Failure.scratch }
    }
}
#endif
