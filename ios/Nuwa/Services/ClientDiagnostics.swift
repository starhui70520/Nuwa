/// 模块职责：将网络请求参数与底层异常脱敏转换为仅包含固定枚举类别与有界计数的客户端诊断摘要（`ClientDiagnostics`）。
/// 调用链与依赖：供 `ChatStore`、`DraftStore`、`MigrationWebViewController`、`ContextCompaction` 在写入 `AppLogStore` 前格式化错误与请求画像。
/// 核心约束与不变量：输出字符串严禁包含用户提示词正文、文件名、服务器原始响应体、完整 URL 或任何账号凭据，仅允许输出路由分类、HTTP 状态码与计数指标。

import Foundation

/// 零隐私泄露的请求与异常诊断分类格式化工具。
enum ClientDiagnostics {
    /// 生成仅含请求用途（`chat`/`summary`）、协议路由、历史条数与当轮附件数的紧凑画像串。
    static func request(_ params: AIClient.StreamParams) -> String {
        let route = params.useAccount ? "account" : params.apiProtocol.rawValue
        let kind = params.requiresSummaryFinish ? "summary" : "chat"
        return "kind=\(kind) route=\(route) history=\(params.history.count) current_files=\(params.question.files.count)"
    }

    /// 将任意 `Error` 映射为无敏感上下文的受控错误分类码（如 `http=429`、`file_expired count=1`、`network=-1001`）。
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
