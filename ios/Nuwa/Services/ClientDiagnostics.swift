import Foundation

/// Only bounded categories and counts may be exported in diagnostic logs.
enum ClientDiagnostics {
    static func request(_ params: AIClient.StreamParams) -> String {
        let route = params.useAccount ? "account" : params.apiProtocol.rawValue
        let kind = params.requiresSummaryFinish ? "summary" : "chat"
        return "kind=\(kind) route=\(route) history=\(params.history.count) current_files=\(params.question.files.count)"
    }

    static func failure(_ error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if error is AttachmentDeliveryError { return "attachment_unavailable" }
        if let error = error as? URLError { return "network=\(error.code.rawValue)" }
        if let error = error as? AIClientError {
            switch error {
            case .httpError(let status, _): return "http=\(status)"
            case .invalidatedFiles(let ids, _): return "file_expired count=\(ids.count)"
            case .tooManyImages(let cap, _): return "image_limit=\(cap)"
            case .unsupportedImage: return "image_unsupported"
            case .openAIModelFileUnsupported, .openAIFilesUnsupported, .openAIFileBlockRejected: return "file_unsupported"
            case .interruptedStream: return "stream_interrupted"
            case .decodingError: return "decode_failed"
            case .missingConfiguration, .invalidURL: return "configuration"
            case .uploadFailed: return "upload_failed"
            case .openAISearchParamRejected, .openAIThinkingParamRejected: return "parameter_rejected"
            case .streamError: return "stream_failed"
            }
        }
        return "failed"
    }
}
