import Foundation

/// An end marker ends model output. Validate the remainder of the same HTTP
/// response before committing the reply, including errors after the marker.
struct StreamFrameReader {
    private(set) var sawDone = false

    mutating func read(_ rawLine: String, for params: AIClient.StreamParams) throws -> [String: Any]? {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix("event:") {
            let event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            if Self.failed(event) { try params.rejectMalformedFrame() }
            return nil
        }
        guard line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard !payload.isEmpty else { return nil }
        if payload == "[DONE]" {
            sawDone = true
            return nil
        }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else {
            try params.rejectMalformedFrame()
        }
        try Self.check(obj, for: params)
        for field in ["message", "delta", "response"] {
            if let value = obj[field] as? [String: Any] { try Self.check(value, for: params) }
        }
        for field in ["choices", "candidates"] {
            guard let first = (obj[field] as? [[String: Any]])?.first else { continue }
            try Self.check(first, for: params)
            if let delta = first["delta"] as? [String: Any] { try Self.check(delta, for: params) }
        }
        return sawDone ? nil : obj
    }

    private static func check(_ obj: [String: Any], for params: AIClient.StreamParams) throws {
        if let error = obj["error"], !(error is NSNull) {
            if let detail = (error as? [String: Any])?["message"] as? String, !detail.isEmpty {
                throw AIClientError.streamError(detail)
            }
            try params.rejectMalformedFrame()
        }
        for key in ["event", "type", "status", "finish_reason", "stop_reason", "finishReason"] {
            if let name = obj[key] as? String, failed(name) { try params.rejectMalformedFrame() }
        }
        for key in ["status", "code"] {
            let number = (obj[key] as? Int) ?? (obj[key] as? String).flatMap(Int.init)
            if let number, (400...599).contains(number) { try params.rejectMalformedFrame() }
        }
    }

    private static func failed(_ value: String) -> Bool {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "error", "failed", "failure", "aborted", "cancelled", "canceled", "timeout", "interrupted",
             "server_error", "api_error", "response.error", "response.failed", "response.incomplete",
             "malformed_function_call", "unexpected_tool_call", "too_many_tool_calls", "image_other":
            return true
        default: return false
        }
    }
}

extension ChatMessage {
    mutating func markStreamFailed(_ detail: String) {
        status = .error
        errorMessage = detail
        // A stop reason received before a later failure is not a completion.
        if stopReason != "refusal" { stopReason = nil }
    }
}
