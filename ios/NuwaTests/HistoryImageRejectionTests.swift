//
//  HistoryImageRejectionTests.swift
//  NuwaTests
//
//  模块职责：验证服务端返回图片格式不支持/无效（HTTP 400）时的精确位置反查（`HistoryImageRejection`）、
//           单次请求级历史坏图隔离重试，以及旧版全局坏图偏好缓存清理。
//  调用链与依赖：HistoryImageRejectionTests -> AIClient.buildAnthropicUserMessage / AIClient.buildCurrentAnthropicTurn ->
//              HistoryImageRejection / DirectorAttempt / DirectorContext。
//  核心约束：
//  1. 仅当错误报文指明的精确消息与内容块下标（兼容点号与方括号语法，计入 `latest_reminder` 与文档块偏移）恰好命中唯一历史图片时才标记为可剔除；
//  2. 若精确下标指向当前轮图片，必须直接转化为针对该文件名的 `AttachmentDeliveryError`；若位置越界、指向文本/文档、含多个位置或 `file_id` 存在重复复用，一律保持原 HTTP 400 不盲猜；
//  3. `rejectedFileIds` 仅对当前 `DirectorAttempt` 的单次重试生效，不得延续到新请求或综合阶段（`DirectorContext.synthesis`），且启动时清理旧版全局 `UserDefaults` 缓存键。
//

import Foundation
import XCTest
@testable import Nuwa

/// 历史图片拒收精确坐标反查、防误删歧义保护与单次尝试级剔除隔离测试套件。
final class HistoryImageRejectionTests: XCTestCase {
    /// 构造带统一测试作用域 `scope` 的合成图片或文档 `FileAttachment`。
    private func file(_ id: String, image: Bool = true) -> FileAttachment {
        var value = FileAttachment(serverId: id, name: id + (image ? ".png" : ".pdf"), size: 10, isImage: image)
        value.serverIdScope = "scope"
        return value
    }

    /// 当前提问轮携带的一份文档与一张图片夹具。
    private var current: [FileAttachment] { [file("now-doc", image: false), file("now-image")] }

    /// 构造包含前置系统提醒、历史图文混合消息、助手回复、最新提醒、当前图文提问及助手前缀的序列化消息数组。
    private func sent() throws -> [[String: Any]] {
        let old = ChatMessage(role: .user, content: "caption",
                              files: [file("kept"), file("doc", image: false), file("rejected")])
        let history = try XCTUnwrap(AIClient.buildAnthropicUserMessage(old, rejectedFileIds: [], currentScope: "scope"))
        let question = try AIClient.buildCurrentAnthropicTurn(
            ChatMessage(role: .user, content: "new", files: current), currentScope: "scope", imageCap: 3
        )
        return [
            ["role": "latest_reminder", "content": "reminder"],
            history.0,
            ["role": "assistant", "content": "answer"],
            ["role": "latest_reminder", "content": "reminder"],
            question.0,
            ["role": "assistant", "content": "prefix"]
        ]
    }

    /// 调用 `HistoryImageRejection.resolve` 将模拟的 HTTP 400 错误文案映射为具体图片剔除或投递错误。
    private func rejection(_ description: String, sent: [[String: Any]], excluded: Set<String> = []) -> Error? {
        HistoryImageRejection.resolve(
            .httpError(400, description), sent: sent, current: current, excluded: excluded
        )
    }

    /// 验证点号与数组下标格式的错误路径在穿插提醒消息与文档块时，能精确命中历史目标图片或将当前轮坏图归因为 `AttachmentDeliveryError`。
    func testMatchesTheImageAtTheExactSentPositionIncludingReminderAndDocument() throws {
        let messages = try sent()
        for path in ["messages.1.content.2", "messages[1].content[2]"] {
            let error = try XCTUnwrap(rejection(path + ": unsupported image", sent: messages) as? AIClientError)
            guard case .unsupportedImage(let ids, _) = error else { return XCTFail("Expected one image") }
            XCTAssertEqual(ids, ["rejected"])
        }
        let now = try XCTUnwrap(rejection("messages.4.content.1: invalid image", sent: messages) as? AttachmentDeliveryError)
        XCTAssertEqual(now.fileName, "now-image.png")
    }

    /// 验证指向提醒行、助手行、文档块、越界下标、多位置并列或不含坐标的笼统图片错误均原样保留 HTTP 400，绝不猜测邻近图片或丢弃整轮。
    func testUnknownPositionsNeverGuessANearbyImageOrDropTheWholeTurn() throws {
        let messages = try sent()
        for message in [
            "messages.0.content.0: invalid image", "messages.2.content.0: unsupported image",
            "messages.1.content.1: invalid image", "messages.1.content.3: invalid image",
            "messages.1.content.9: unsupported image", "messages.4.content.0: unsupported image",
            "messages.1.content.0 and messages.1.content.2: invalid image", "invalid image"
        ] {
            let failure = try XCTUnwrap(rejection(message, sent: messages) as? AIClientError)
            guard case .httpError(400, _) = failure else { return XCTFail("Ambiguous position was retried") }
        }
    }

    /// 验证跨轮重复出现、已在排除集合中或与当前轮共用的图片 `file_id` 因存在消歧风险而拒绝自动静默剔除。
    func testRepeatedOrAlreadyExcludedIDsCannotBeSilentlyRemoved() throws {
        var duplicate = try sent()
        duplicate.insert(duplicate[1], at: 2)
        let message = "messages.1.content.2: unsupported image"
        for result in [rejection(message, sent: duplicate), rejection(message, sent: try sent(), excluded: ["rejected"])] {
            let failure = try XCTUnwrap(result as? AIClientError)
            guard case .httpError(400, _) = failure else { return XCTFail("Ambiguous ID was removed") }
        }
        let old = ChatMessage(role: .user, content: "a", files: [file("reused")])
        XCTAssertNil(HistoryImageRejection.eligible(["reused"], in: [old, old], current: [], excluded: []))
        XCTAssertNil(HistoryImageRejection.eligible(["reused"], in: [old], current: [file("reused")], excluded: []))
    }

    /// 验证历史坏图剔除仅在当次 `DirectorAttempt` 内触发一次重试，不跨请求持久污染后续新尝试或综合阶段模型调用。
    func testExclusionAppliesToOneAttemptAndDoesNotCarryToANewRequest() throws {
        let prior = ChatMessage(role: .user, content: "old", files: [file("rejected"), file("kept")])
        let params = AIClient.StreamParams(
            history: [prior], compactions: nil, question: ChatMessage(role: .user, content: "new"),
            prefixReply: nil, useAccount: false, apiProtocol: .anthropic, baseUrl: "https://test.invalid",
            secret: UUID().uuidString, model: "demo", customSystemPrompt: "", thinkingEnabled: false,
            searchEnabled: false, wantsTitle: false, latestReminder: nil, omitExtendedFor1M: false,
            rejectedFileIds: [], imageCap: 3
        )
        var first = DirectorAttempt(params)
        let rejection = AIClientError.unsupportedImage(historyFileIds: ["rejected"], message: "")
        XCTAssertEqual(first.recover(rejection), .retry)
        XCTAssertEqual(first.recover(rejection), .stop)
        let retry = try XCTUnwrap(AIClient.buildAnthropicUserMessage(
            prior, rejectedFileIds: first.request.rejectedFileIds, currentScope: "scope"
        ))
        let parts = try XCTUnwrap(retry.0["content"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual((parts.first?["source"] as? [String: Any])?["file_id"] as? String, "kept")
        let next = DirectorAttempt(params)
        XCTAssertTrue(next.request.rejectedFileIds.isEmpty)
        let synthesis = DirectorContext.synthesis(from: first.request, prompt: "next", model: "second")
        XCTAssertTrue(synthesis.rejectedFileIds.isEmpty)
        let sentAgain = try XCTUnwrap(AIClient.buildAnthropicUserMessage(
            prior, rejectedFileIds: next.request.rejectedFileIds, currentScope: "scope"
        ))
        XCTAssertEqual((sentAgain.0["content"] as? [[String: Any]])?.count, 3)
    }

    /// 验证启动清理幂等移除旧版全局 `nuwa_rejected_history_images` 偏好项，且不影响同域其他配置。
    func testOldGlobalCacheIsDiscardedWithoutChangingOtherPreferences() throws {
        let suite = "images-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["reused"], forKey: "nuwa_rejected_history_images")
        defaults.set(true, forKey: "unrelated")
        HistoryImageRejection.discardLegacyCache(in: defaults)
        HistoryImageRejection.discardLegacyCache(in: defaults)
        XCTAssertNil(defaults.object(forKey: "nuwa_rejected_history_images"))
        XCTAssertTrue(defaults.bool(forKey: "unrelated"))
    }
}
