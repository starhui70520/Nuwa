import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import Nuwa

/// One isolated route per case. Every URL is intercepted, including unexpected
/// additional attempts. No request header, query string or body is recorded.
final class ScriptedStream: URLProtocol {
    struct Observation: Sendable {
        let byteCount: Int
        let files: [String]
        let hasUsage: Bool
        let hasThinking: Bool
        let hasSearch: Bool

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
                    } else if part["type"] as? String == "image_url" {
                        detected.append("inline")
                    }
                }
            }
            files = detected
            hasUsage = body["stream_options"] != nil
            hasThinking = body["thinking"] != nil || body["generationConfig"] != nil
            hasSearch = body["tools"] != nil || body["web_search_options"] != nil
        }
    }

    struct Reply: Sendable {
        let status: Int
        let body: String
        var failures = [String]()
        var observations = [Observation]()
        var calls = 0
    }
    static let replies = LockedState { [String: Reply]() }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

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

    static func request(_ api: ApiProtocol, host: String) -> AIClient.StreamParams {
        AIClient.StreamParams(
            history: [], compactions: nil, question: ChatMessage(role: .user, content: "question"),
            prefixReply: nil, useAccount: false, apiProtocol: api, baseUrl: "https://" + host,
            secret: UUID().uuidString, model: "demo", customSystemPrompt: "", thinkingEnabled: true,
            searchEnabled: true, wantsTitle: false, latestReminder: nil, omitExtendedFor1M: false,
            rejectedFileIds: [], imageCap: 5, openAISearchMode: .deepseekTools, openAIIncludeThinking: true
        )
    }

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
