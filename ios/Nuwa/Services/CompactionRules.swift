/// 模块职责：提供上下文压缩（Compaction）与历史记忆召回（Recall）的基础确定性规则集，包括保留首尾结论的字符级安全摘录、长文档判定、防碎片尾块均衡切分、文学/情感陪伴文风检测、经用户显式授权的本机 Vision 图片 OCR 提取以及中英混合词边界关键词匹配索引（`RecallIndex`）。
/// 调用链与依赖：被 `ContextCompaction`、`AttachmentStore.readTextForCompaction` 及设置/压缩工作流调用。
/// 核心约束与不变量：`excerpt(_:limit:)` 必须按 Swift `Character`（扩展字素簇）边界保留前 70% 与后 30% 内容，确保文档末尾的约束性结论不因二次分块预算缩小而被截断且绝不切碎 Emoji/组合字符；`imageText(_:approved:)` 仅在 `approved == true` 且 `excludeFromMemory != true` 时使用设备端 Apple `Vision` 框架离线识别，绝不上传原图或调用任何云端接口。

import Foundation
#if canImport(Vision)
import Vision
#endif

/// 上下文压缩文本摘录、分块均衡、文风识别与端侧离线 OCR 规则工具集。
enum CompactionRules {
    /// Keep the conclusion even when a second budget (per chunk) is smaller
    /// than the first budget (per document). All cuts are at Character edges.
    static func excerpt(_ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard let boundary = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex),
              boundary != text.endIndex else { return text }
        let marker = "\n…[中间已省略]…\n"
        let separator = limit > marker.count + 2 ? marker : ""
        let available = limit - separator.count
        let tail = max(1, available * 3 / 10)
        return String(text.prefix(available - tail)) + separator + String(text.suffix(tail))
    }

    /// 判断附件是否属于压缩后不宜长期原样随摘要携带的大体积或富格式办公文档（如 PDF/Office/EPUB 或超字节阈值文本）。
    static func needsLongContext(_ file: FileAttachment) -> Bool {
        guard !file.isImage, file.excludeFromMemory != true else { return false }
        let ext = (file.name as NSString).pathExtension.lowercased()
        // On-disk size does not bound the uncompressed provider input.
        return ["docx", "xlsx", "pptx", "pdf", "odt", "rtf", "epub"].contains(ext)
            || file.size <= 0 || file.size > ContextCompaction.maxCarriedPlainTextDocBytes
    }

    /// 调整分块压缩单批覆盖轮数，避免切分后剩余不足 6 轮的零碎尾块导致下一批摘要性价比过低。
    static func balancedCount(remaining: Int, proposed: Int) -> Int {
        let tail = remaining - proposed
        guard tail > 0, tail < 6, proposed >= 4 else { return proposed }
        let desired = min(6, remaining / 2)
        return min(proposed, remaining - desired)
    }

    /// 启发式检测会话采样文本是否包含现代文学创作或高频情感陪伴信号（命中时在压缩提示词中保留关键情感基调与叙事笔触）。
    static func styleSignal(_ sample: String) -> Bool {
        let lower = sample.lowercased()
        if ["现代文学", "散文创作", "都市爱情", "现代言情", "情感陪伴", "陪伴式对话",
            "写一篇散文", "请续写", "日常向短篇", "心理描写", "文学创作", "创作短篇",
            "literary fiction", "emotional companionship", "continue the story"].contains(where: lower.contains) {
            return true
        }
        let signals = ["陪我聊", "抱抱我", "想听你说", "安慰我", "陪着我", "别离开我", "想你了",
                       "想和你说", "听我说", "我很难过", "最近很孤独"]
        return signals.filter(lower.contains).count >= 2
    }

    /// Only the caller with explicit image-text approval may reach Vision.
    /// This never uploads the original image or uses a provider's file reference.
    static func imageText(_ file: FileAttachment, approved: Bool) -> String? {
        #if canImport(Vision)
        guard approved, file.isImage, file.excludeFromMemory != true, !Task.isCancelled,
              let url = AttachmentStore.localURL(for: file) else { return nil }
        return autoreleasepool {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            do {
                try VNImageRequestHandler(url: url, options: [:]).perform([request])
                guard !Task.isCancelled else { return nil }
                let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                    .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : excerpt(text, limit: ContextCompaction.maxCompactionAttachmentCharsPerFile)
            } catch { return nil }
        }
        #else
        return nil
        #endif
    }
}

/// 历史压缩跨度关键词召回匹配索引：对 ASCII 词项强制校验左右词边界以防短词误命中子串，对中日韩字符执行规范化子串匹配，并过滤近期尾部上下文已出现的重复词。
enum RecallIndex {
    static func normalize(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func contains(_ text: String, term: String) -> Bool {
        guard !term.isEmpty else { return false }
        func word(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || c == "_") }
        let left = term.first.map(word) == true
        let right = term.last.map(word) == true
        if !left && !right { return text.contains(term) }
        var start = text.startIndex
        while start < text.endIndex, let match = text.range(of: term, range: start..<text.endIndex) {
            let before = !left || match.lowerBound == text.startIndex || !word(text[text.index(before: match.lowerBound)])
            let after = !right || match.upperBound == text.endIndex || !word(text[match.upperBound])
            if before && after { return true }
            start = text.index(after: match.lowerBound)
        }
        return false
    }

    static func matches(query: String, tail: String, keywords: Set<String>) -> [String] {
        let input = normalize(query)
        let recent = normalize(tail)
        return keywords.filter {
            $0.count >= 2 && contains(input, term: $0) && !contains(recent, term: $0)
        }.sorted { $0.count == $1.count ? $0 < $1 : $0.count > $1.count }
    }
}
