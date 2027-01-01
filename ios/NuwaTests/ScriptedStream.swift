//
//  ScriptedStream.swift
//  NuwaTests
//
//  模块职责：提供按虚拟主机名（`*.test.invalid`）严格隔离的脚本化 `URLProtocol` 流式测试桩，支持编排连续失败序列、连接中断模拟与脱敏请求结构观测。
//  调用链与依赖：SponsoredCompactionWorkerTests / StreamBoundaryTests / StreamRetryTests ->
//              ScriptedStream (URLProtocol) -> AIClient.streamChat。
//  核心约束：
//  1. 仅放行 `POST https://<host>.test.invalid` 请求，未注册路由或意外额外请求立即以 `URLError.badURL` 失败；
//  2. 仅当主机名以 `capture.` 开头时解析请求体结构特征（字节数、夹具 `file_id`/内联标记、是否携带 usage/thinking/search 字段），绝不留存请求头、密钥或用户正文。
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import Nuwa

/// 按用例虚拟主机隔离的脚本化 SSE 流式传输拦截器。
/// 每个路由可预设多次前置 HTTP 400 错误体或底层断连（`status == 0`），并按需采集脱敏后的请求结构摘要。
final class ScriptedStream: URLProtocol {
    /// 单次拦截请求的结构化脱敏观测快照（不保存原始请求头、Query 或对话文本）。
    struct Observation: Sendable {
        let byteCount: Int
        let files: [String]
        let hasUsage: Bool
        let hasThinking: Bool
        let hasSearch: Bool
        let hasExternalFixture: Bool

        /// 从 `httpBody` 或 `httpBodyStream` 读取 JSON 请求体，提取附件传递形态与扩展开关特征。
        init(_ request: URLRequest) throws {
            let data: Data
            if let bytes = request.httpBody {
                data = bytes
            } else if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var bytes = Data()
                var buffer = [UInt8](repeating: 0, count: 8192)
                while true {
                    let count = stream.read(&buffer, maxLength: 8192)
                    guard count >= 0 else { throw URLError(.cannotParseResponse) }
                    if count == 0 { break }
                    bytes.append(contentsOf: buffer.prefix(count))
                }
                data = bytes
            } else {
                throw URLError(.zeroByteResource)
            }
            byteCount = data.count
            let json = try JSONSerialization.jsonObject(with: data)
            guard let body = json as? [String: Any] else { throw URLError(.cannotParseResponse) }
            let messages = body["messages"] as? [[String: Any]] ?? []
            var detected = [String]()
            for message in messages where message["role"] as? String == "user" {
                guard let parts = message["content"] as? [[String: Any]] else { continue }
                for part in parts {
                    let source = (part["source"] ?? part["file"]) as? [String: Any]
                    if let id = (source?["file_id"] ?? part["file_id"]) as? String {
                        detected.append(id.hasPrefix("file-fixture-") ? id : "other")
                    } else if part["type"] as? String == "image_url" || source?["type"] as? String == "base64" {
                        detected.append("inline")
                    }
                }
            }
            for content in body["contents"] as? [[String: Any]] ?? [] {
                for part in content["parts"] as? [[String: Any]] ?? [] where part["inlineData"] != nil || part["inline_data"] != nil {
                    detected.append("inline")
                }
            }
            files = detected
            hasUsage = body["stream_options"] != nil
            hasThinking = body["thinking"] != nil || body["generationConfig"] != nil
            hasSearch = body["tools"] != nil || body["web_search_options"] != nil
            hasExternalFixture = String(decoding: data, as: UTF8.self).contains("fixture-external.test.invalid")
        }
    }

    /// 单个虚拟主机路由的脚本化响应队列与调用统计状态。
    struct Reply: Sendable {
        let status: Int
        let body: String
        var failures = [String]()
        var observations = [Observation]()
        var calls = 0
    }
    /// 线程安全的全局主机路由表（由各测试用例按唯一随机主机名注册与清理）。
    static let replies = LockedState { [String: Reply]() }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    /// 拦截请求并按主机名弹出预设失败响应、模拟网络闪断或返回最终 SSE / JSON 响应体。
    override func startLoading() {
        guard let url = request.url, let host = url.host, host.hasSuffix(".test.invalid"),
              request.httpMethod == "POST" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let observation = host.hasPrefix("capture.") ? (try? Observation(request)) : nil
        guard let result = Self.replies.withLock({ (entries: inout [String: Reply]) -> Reply? in
            guard var reply = entries[host] else { return nil }
            reply.calls += 1
            if let observation { reply.observations.append(observation) }
            let error = reply.failures.isEmpty ? nil : reply.failures.removeFirst()
            entries[host] = reply
            return error.map { Reply(status: 400, body: $0) } ?? reply
        }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard result.status != 0 else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let mime = result.status == 200 ? "text/event-stream" : "application/json"
        guard let response = HTTPURLResponse(url: url, statusCode: result.status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": mime]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(result.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    /// 构造指向指定测试主机、默认开启思考与工具搜索的 `AIClient.StreamParams`。
    static func request(_ api: ApiProtocol, host: String) -> AIClient.StreamParams {
        AIClient.StreamParams(
            history: [], compactions: nil, question: ChatMessage(role: .user, content: "question"),
            prefixReply: nil, useAccount: false, apiProtocol: api, baseUrl: "https://" + host,
            secret: UUID().uuidString, model: "demo", customSystemPrompt: "", thinkingEnabled: true,
            searchEnabled: true, wantsTitle: false, latestReminder: nil, omitExtendedFor1M: false,
            rejectedFileIds: [], imageCap: 5, openAISearchMode: .deepseekTools, openAIIncludeThinking: true
        )
    }

    /// 生成 OpenAI、Anthropic 或 Gemini 协议下包含 `"partial"` 文本增量与正常停止原因的完整 SSE 响应报文。
    static func complete(_ api: ApiProtocol) -> String {
        func line(_ value: String) -> String { "data: " + value + "\n\n" }
        switch api {
        case .openai:
            return line(#"{"choices":[{"delta":{"content":"partial"},"finish_reason":"stop"}]}"#)
                + line(#"{"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":23}}"#) + line("[DONE]")
        case .anthropic:
            return line(#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"partial"}}"#)
                + line(#"{"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#)
                + line(#"{"type":"message_stop"}"#)
        case .gemini:
            return line(#"{"candidates":[{"content":{"parts":[{"text":"partial"}]},"finishReason":"STOP"}]}"#)
        }
    }
}
