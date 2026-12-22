import SwiftUI
import UIKit

/// 模块职责：实现聊天正文的高性能富文本 Markdown 解析与原生 SwiftUI/TextKit 混合渲染引擎（`MarkdownMessageView`），以及消息分支切换器（`BranchSwitcherView`）、全屏缩放看图灯箱（`ImageLightboxOverlay`）与搜索跳转三脉冲高亮蒙层（`SearchParagraphBlinkOverlay`）。
/// 调用链与依赖：上游由 `ChatView`、`CharacterIMMessageRowView` 与 `ReplyProcessView` 调用；下游依赖 `MarkdownFence`、`LatexParser` / `LatexRendererView`、`WebLinkPolicy`、`SearchTokenizer` 与 `ChatMemoryBudget`。
/// 核心约束：
/// 1. 流式前缀增量冻结：流式生成期间通过 `streamPrefixSlots` 缓存空行边界前已闭合稳定的块数组及其精确 UTF-8 字节偏移，后续增量帧仅解析活跃尾部文本，将长文流式解析复杂度从 O(N²) 降至近似 O(1)。
/// 2. 紧凑指纹与等值短路：每个 `MarkdownBlock` 计算 64-bit FNV-1a `signature`，配合 `MarkdownBlockRowView: Equatable` 确保已闭合段落、表格与代码块在流式刷新和滚动中零重复构建。
/// 3. 安全链接与联网引用角标：`[citation:N]` 仅在代码块外且落在 `1...searchSources.count` 范围内时重写为 `nuwa-citation://N`（iOS 16+ 由 TextKit 1 `CitationRichTextView` 绘制气泡角标并精确命中，外部 URL 统一经 `WebLinkPolicy.allows` 过滤）。

// MARK: - Cached Rich Markdown Parser (Bulletproof Code Blocks, Inline Code Bubbles, Zero Scroll Jank)

/// 块级 Markdown 语法单元（含稳定顺序 ID、64 位内容哈希签名与是否包含联网引用角标标记）。
private struct MarkdownBlock: Identifiable {
    enum Kind {
        case heading(level: Int, attributed: AttributedString)
        case paragraph(attributed: AttributedString)
        case listItem(marker: String, attributed: AttributedString)
        case blockquote(attributed: AttributedString)
        case code(language: String, code: String)
        case math(formula: String)
        case table(headers: [AttributedString], rows: [[AttributedString]])
        case divider
    }

    let id: Int
    let signature: UInt64
    let hasCitations: Bool
    let kind: Kind

    init(id: Int, signature: UInt64, hasCitations: Bool = false, kind: Kind) {
        self.id = id
        self.signature = signature
        self.hasCitations = hasCitations
        self.kind = kind
    }
}

private final class CachedMarkdownBlocks: NSObject {
    let blocks: [MarkdownBlock]
    init(_ blocks: [MarkdownBlock]) { self.blocks = blocks }
}

private final class CachedInlineMarkdown: NSObject {
    let value: AttributedString
    init(_ value: AttributedString) { self.value = value }
}

private final class CachedCodeHighlight: NSObject {
    let value: AttributedString
    init(_ value: AttributedString) { self.value = value }
}

/// 带双级 `NSCache` 与流式已闭合前缀冻结槽位的 Markdown 块级/行内解析缓存引擎。
private enum MarkdownParseCache {
    static let citationRegex: NSRegularExpression? = try? NSRegularExpression(pattern: "\\[citation:(\\d+)\\]")
    static let inlineOptions = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)

    static let cache: NSCache<NSString, CachedMarkdownBlocks> = {
        let c = NSCache<NSString, CachedMarkdownBlocks>()
        c.countLimit = ChatMemoryBudget.isConstrainedDevice ? 80 : 220
        c.totalCostLimit = (ChatMemoryBudget.isConstrainedDevice ? 2 : 8) * 1024 * 1024
        return c
    }()

    static let inlineCache: NSCache<NSString, CachedInlineMarkdown> = {
        let cache = NSCache<NSString, CachedInlineMarkdown>()
        cache.countLimit = ChatMemoryBudget.isConstrainedDevice ? 192 : 512
        cache.totalCostLimit = (ChatMemoryBudget.isConstrainedDevice ? 512 : 2048) * 1024
        return cache
    }()

    /// Fast 64-bit FNV-1a hash used for O(1) Equatable short-circuiting of completed Markdown blocks.
    static func hash64(_ text: String, seed: UInt64 = 0xcbf29ce484222325) -> UInt64 {
        var h = seed
        for byte in text.utf8 {
            h = (h ^ UInt64(byte)) &* 0x100000001b3
        }
        return (h ^ UInt64(text.utf8.count)) &* 0x100000001b3
    }

    static func tableSignature(headers: [String], rows: [[String]]) -> UInt64 {
        var h: UInt64 = 0x700
        for cell in headers {
            h = hash64(cell, seed: h ^ 0x1f)
        }
        for row in rows {
            h = (h ^ 0x2f) &* 0x100000001b3
            for cell in row {
                h = hash64(cell, seed: h ^ 0x3f)
            }
        }
        return h
    }

    /// Compact 128-bit dual FNV-1a key so NSCache never retains duplicate 30KB message Strings as keys.
    static func compactKey(prefix: String, text: String) -> NSString {
        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x84222325cbf29ce4
        for byte in text.utf8 {
            let b = UInt64(byte)
            h1 = (h1 ^ b) &* 0x100000001b3
            h2 = (h2 ^ (b &+ 31)) &* 0x100000001b3
        }
        return "\(prefix):\(text.utf8.count):\(String(h1, radix: 16)):\(String(h2, radix: 16))" as NSString
    }

    private struct StreamingPrefixEntry {
        let darkMode: Bool
        let maxCitationIndex: Int
        let prefixUTF8Count: Int
        let prefix: String
        let blocks: [MarkdownBlock]
    }

    private static let streamPrefixLock = NSLock()
    private static var streamPrefixSlots: [StreamingPrefixEntry] = []

    static func purgeStreamingPrefixCache() {
        streamPrefixLock.lock()
        streamPrefixSlots.removeAll(keepingCapacity: false)
        streamPrefixLock.unlock()
    }

    static func parse(_ rawInput: String, isStreaming: Bool, darkMode: Bool, maxCitationIndex: Int = 0) -> [MarkdownBlock] {
        let prefix = "\(darkMode ? "D" : "L"):\(maxCitationIndex)"
        if isStreaming {
            return parseStreaming(rawInput, darkMode: darkMode, maxCitationIndex: maxCitationIndex)
        }
        let key = compactKey(prefix: prefix, text: rawInput)
        if let hit = cache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = parseBlocks(rawInput, isStreaming: false, darkMode: darkMode, maxCitationIndex: maxCitationIndex, startId: 0).blocks
        cache.setObject(CachedMarkdownBlocks(parsed), forKey: key, cost: max(256, rawInput.utf8.count * 10))
        return parsed
    }

    private static func parseStreaming(_ rawInput: String, darkMode: Bool, maxCitationIndex: Int) -> [MarkdownBlock] {
        let normalized = rawInput.contains("\r")
            ? rawInput.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            : rawInput

        streamPrefixLock.lock()
        let matchedIndex = streamPrefixSlots.firstIndex { slot in
            slot.darkMode == darkMode
                && slot.maxCitationIndex == maxCitationIndex
                && normalized.utf8.count >= slot.prefixUTF8Count
                && normalized.hasPrefix(slot.prefix)
        }
        let matchedSlot = matchedIndex.map { streamPrefixSlots[$0] }
        streamPrefixLock.unlock()

        if let slot = matchedSlot {
            let splitIdx = normalized.utf8.index(normalized.utf8.startIndex, offsetBy: slot.prefixUTF8Count)
            let tail = String(normalized[splitIdx...])
            let tailParsed = parseBlocks(tail, isStreaming: true, darkMode: darkMode, maxCitationIndex: maxCitationIndex, startId: slot.blocks.count)
            var combined = slot.blocks
            combined.reserveCapacity(slot.blocks.count + tailParsed.blocks.count)
            combined.append(contentsOf: tailParsed.blocks)

            if tailParsed.checkpointBlockCount > 0 && tailParsed.checkpointUTF8Offset > 0 {
                let advanceIdx = tail.utf8.index(tail.utf8.startIndex, offsetBy: tailParsed.checkpointUTF8Offset)
                let newPrefix = slot.prefix + String(tail[..<advanceIdx])
                let totalFrozenCount = slot.blocks.count + tailParsed.checkpointBlockCount
                let updatedEntry = StreamingPrefixEntry(
                    darkMode: darkMode,
                    maxCitationIndex: maxCitationIndex,
                    prefixUTF8Count: newPrefix.utf8.count,
                    prefix: newPrefix,
                    blocks: Array(combined.prefix(totalFrozenCount))
                )
                storeStreamingSlot(updatedEntry, replacingPrefix: slot.prefix)
            }
            return combined
        }

        let fullParsed = parseBlocks(normalized, isStreaming: true, darkMode: darkMode, maxCitationIndex: maxCitationIndex, startId: 0)
        if fullParsed.checkpointBlockCount > 0 && fullParsed.checkpointUTF8Offset > 0 {
            let splitIdx = normalized.utf8.index(normalized.utf8.startIndex, offsetBy: fullParsed.checkpointUTF8Offset)
            let frozenPrefix = String(normalized[..<splitIdx])
            let entry = StreamingPrefixEntry(
                darkMode: darkMode,
                maxCitationIndex: maxCitationIndex,
                prefixUTF8Count: frozenPrefix.utf8.count,
                prefix: frozenPrefix,
                blocks: Array(fullParsed.blocks.prefix(fullParsed.checkpointBlockCount))
            )
            storeStreamingSlot(entry, replacingPrefix: nil)
        }
        return fullParsed.blocks
    }

    private static func storeStreamingSlot(_ entry: StreamingPrefixEntry, replacingPrefix: String?) {
        streamPrefixLock.lock()
        defer { streamPrefixLock.unlock() }
        if let replacingPrefix,
           let idx = streamPrefixSlots.firstIndex(where: {
               $0.darkMode == entry.darkMode && $0.maxCitationIndex == entry.maxCitationIndex && $0.prefix == replacingPrefix
           }) {
            streamPrefixSlots[idx] = entry
            return
        }
        streamPrefixSlots.insert(entry, at: 0)
        if streamPrefixSlots.count > 2 {
            streamPrefixSlots.removeLast()
        }
    }

    private static func mayContainInlineMarkdown(_ raw: String) -> Bool {
        let check: (UnsafeBufferPointer<UInt8>) -> Bool = { buf in
            for b in buf {
                switch b {
                case 0x2A, // '*'
                     0x5F, // '_'
                     0x60, // '`'
                     0x5B, // '['
                     0x7E, // '~'
                     0x5C, // '\\'
                     0x24, // '$'
                     0x3C, // '<'
                     0x3A: // ':' (for autolinks like https://)
                    return true
                default:
                    continue
                }
            }
            return false
        }
        return raw.utf8.withContiguousStorageIfAvailable(check) ?? Array(raw.utf8).withUnsafeBufferPointer(check)
    }

    private static func isStandaloneBrLine(_ trimmed: String) -> Bool {
        guard trimmed.first == "<", trimmed.last == ">" else { return false }
        var rest = Substring(trimmed)
        var matchedAny = false
        while !rest.isEmpty {
            rest = rest.drop { $0 == " " || $0 == "\t" }
            if rest.isEmpty { break }
            guard rest.first == "<" else { return false }
            rest = rest.dropFirst()
            let lowerPrefix = rest.prefix(2).lowercased()
            guard lowerPrefix == "br" else { return false }
            rest = rest.dropFirst(2).drop { $0 == " " || $0 == "\t" }
            if rest.first == "/" {
                rest = rest.dropFirst().drop { $0 == " " || $0 == "\t" }
            }
            guard rest.first == ">" else { return false }
            rest = rest.dropFirst()
            matchedAny = true
        }
        return matchedAny
    }

    private static func replaceInlineHtmlBreaksOutsideCode(_ raw: String) -> String {
        guard raw.contains("<") && (raw.contains("br") || raw.contains("BR") || raw.contains("Br") || raw.contains("bR")) else {
            return raw
        }
        let chars = Array(raw)
        let n = chars.count
        var out = ""
        out.reserveCapacity(n)
        var i = 0
        var inCodeTicks = 0
        while i < n {
            let c = chars[i]
            if c == "`" {
                var ticks = 0
                while i + ticks < n && chars[i + ticks] == "`" { ticks += 1 }
                if inCodeTicks == 0 {
                    inCodeTicks = ticks
                } else if inCodeTicks == ticks {
                    inCodeTicks = 0
                }
                for _ in 0..<ticks { out.append("`") }
                i += ticks
                continue
            }
            if inCodeTicks == 0 && c == "<" && i + 3 < n {
                let c1 = chars[i + 1]
                let c2 = chars[i + 2]
                if (c1 == "b" || c1 == "B") && (c2 == "r" || c2 == "R") {
                    var j = i + 3
                    while j < n && (chars[j] == " " || chars[j] == "\t") { j += 1 }
                    if j < n && chars[j] == "/" { j += 1 }
                    while j < n && (chars[j] == " " || chars[j] == "\t") { j += 1 }
                    if j < n && chars[j] == ">" {
                        out.append("\n")
                        i = j + 1
                        continue
                    }
                }
            }
            out.append(c)
            i += 1
        }
        return out
    }

    static func inlineAttributed(
        _ rawInput: String,
        cacheable: Bool = true,
        darkMode: Bool = false,
        maxCitationIndex: Int = 0
    ) -> (attributed: AttributedString, hasCitations: Bool) {
        let normalizedBreaks = replaceInlineHtmlBreaksOutsideCode(rawInput)
        let prepared = rewriteCitationTagsToLinks(normalizedBreaks, maxCitationIndex: maxCitationIndex)
        let raw = prepared.text
        // Fast path: plain text with zero Markdown/LaTeX/link characters bypasses cmark + inlineCache entirely.
        if !prepared.hasCitations && !mayContainInlineMarkdown(raw) {
            return (AttributedString(raw), false)
        }
        let key = compactKey(prefix: "\(darkMode ? "D" : "L"):\(maxCitationIndex)", text: rawInput)
        if let cached = inlineCache.object(forKey: key) {
            return (cached.value, prepared.hasCitations)
        }

        let styled: AttributedString
        if raw.contains("\\(") || raw.contains("$") {
            styled = parseInlineWithLatex(raw, darkMode: darkMode)
        } else {
            let parsed = (try? AttributedString(markdown: raw, options: inlineOptions)) ?? AttributedString(raw)
            styled = styleInlineRuns(parsed, darkMode: darkMode)
        }

        if cacheable {
            inlineCache.setObject(CachedInlineMarkdown(styled), forKey: key, cost: max(128, raw.utf8.count * 8))
        }
        return (styled, prepared.hasCitations)
    }

    /// Splits inline `$...$` and `\(...\)` math spans out of Markdown text (never touching backtick code spans
    /// or plain currency like `$100`), rendering math via `LatexParser.inlineAttributed` and normal text via Markdown.
    private static func parseInlineWithLatex(_ raw: String, darkMode: Bool) -> AttributedString {
        let chars = Array(raw)
        var result = AttributedString()
        var mdBuf = ""
        var i = 0
        var inCodeTicks = 0

        func flushMarkdown() {
            guard !mdBuf.isEmpty else { return }
            let parsed = (try? AttributedString(markdown: mdBuf, options: inlineOptions)) ?? AttributedString(mdBuf)
            result.append(styleInlineRuns(parsed, darkMode: darkMode))
            mdBuf.removeAll(keepingCapacity: true)
        }

        while i < chars.count {
            let c = chars[i]

            // Preserve inline code spans verbatim so `$var` or `\(` inside backticks is untouched
            if c == "`" {
                var ticks = 0
                while i + ticks < chars.count && chars[i + ticks] == "`" { ticks += 1 }
                if inCodeTicks == 0 {
                    inCodeTicks = ticks
                } else if inCodeTicks == ticks {
                    inCodeTicks = 0
                }
                for _ in 0..<ticks { mdBuf.append("`") }
                i += ticks
                continue
            }

            if inCodeTicks > 0 {
                mdBuf.append(c)
                i += 1
                continue
            }

            // Inline \( ... \)
            if c == "\\" && i + 1 < chars.count && chars[i + 1] == "(" {
                if let closeIdx = findClosingParenMath(in: chars, from: i + 2) {
                    let formula = String(chars[(i + 2)..<closeIdx])
                    flushMarkdown()
                    result.append(LatexParser.inlineAttributed(from: formula, darkMode: darkMode))
                    i = closeIdx + 2
                    continue
                }
            }

            // Inline $ ... $ (skip escaped \$ and currency like "$100" without closing "$")
            if c == "$" && (i == 0 || chars[i - 1] != "\\") && !(i + 1 < chars.count && chars[i + 1] == "$") {
                if let closeIdx = findClosingDollarMath(in: chars, from: i + 1) {
                    let formula = String(chars[(i + 1)..<closeIdx])
                    flushMarkdown()
                    result.append(LatexParser.inlineAttributed(from: formula, darkMode: darkMode))
                    i = closeIdx + 1
                    continue
                }
            }

            mdBuf.append(c)
            i += 1
        }

        flushMarkdown()
        return result
    }

    private static func findClosingParenMath(in chars: [Character], from start: Int, limit: Int? = nil) -> Int? {
        let upper = limit ?? chars.count
        var j = start
        while j + 1 < upper {
            if chars[j] == "\\" && chars[j + 1] == "\\" {
                j += 2
                continue
            }
            if chars[j] == "\\" && chars[j + 1] == ")" {
                return j > start ? j : nil
            }
            j += 1
        }
        return nil
    }

    private static func findClosingBracketMath(in chars: [Character], from start: Int, limit: Int? = nil) -> Int? {
        let upper = limit ?? chars.count
        var j = start
        while j + 1 < upper {
            if chars[j] == "\\" && chars[j + 1] == "\\" {
                j += 2
                continue
            }
            if chars[j] == "\\" && chars[j + 1] == "]" {
                return j > start ? j : nil
            }
            j += 1
        }
        return nil
    }

    private static func findClosingDoubleDollarMath(in chars: [Character], from start: Int, limit: Int? = nil) -> Int? {
        let upper = limit ?? chars.count
        var j = start
        while j + 1 < upper {
            if chars[j] == "\n" { return nil }
            if chars[j] == "\\" {
                j += 2
                continue
            }
            if chars[j] == "$" && chars[j + 1] == "$" {
                return j > start ? j : nil
            }
            j += 1
        }
        return nil
    }

    private static func findClosingDollarMath(in chars: [Character], from start: Int, limit: Int? = nil) -> Int? {
        let upper = limit ?? chars.count
        guard start < upper, chars[start] != " " && chars[start] != "\t" && chars[start] != "\n" else {
            return nil
        }
        var j = start
        while j < upper {
            if chars[j] == "\n" { return nil }
            if chars[j] == "\\" {
                j += 2
                continue
            }
            if chars[j] == "$" {
                if j + 1 < upper && chars[j + 1] == "$" { return nil }
                if j + 1 < upper && chars[j + 1].isASCII && chars[j + 1].isNumber { return nil }
                if j > start && chars[j - 1] != " " && chars[j - 1] != "\t" {
                    // Reject pure digit currency pairs like "$10 and $20"
                    let inner = String(chars[start..<j])
                    let looksLikeCurrency = inner.first?.isNumber == true && inner.contains(" ") && !inner.contains("\\") && !inner.contains("^") && !inner.contains("_") && !inner.contains("=")
                    return looksLikeCurrency ? nil : j
                }
                return nil
            }
            j += 1
        }
        return nil
    }

    /// Styles inline `code` runs and `nuwa-citation://N` inline citation badges cleanly.
    private static func styleInlineRuns(_ source: AttributedString, darkMode: Bool) -> AttributedString {
        var needsTransform = false
        for run in source.runs {
            if run.inlinePresentationIntent?.contains(.code) == true || run.link?.scheme == "nuwa-citation" {
                needsTransform = true
                break
            }
        }
        guard needsTransform else { return source }

        var result = AttributedString()
        for run in source.runs {
            var segment = AttributedString(source[run.range])
            if run.link?.scheme == "nuwa-citation" {
                let numStr = String(segment.characters)
                var spacer = AttributedString("\u{200A}")
                spacer.font = .system(size: 8)
                var badge = AttributedString("\u{2009}\(numStr)\u{2009}")
                badge.link = run.link
                badge.font = .system(size: 10, weight: .semibold, design: .monospaced)
                badge.baselineOffset = 4
                badge.foregroundColor = darkMode
                    ? Color(red: 229/255, green: 231/255, blue: 235/255)
                    : Color(red: 71/255, green: 85/255, blue: 105/255)
                badge.backgroundColor = darkMode
                    ? Color.white.opacity(0.14)
                    : Color(red: 236/255, green: 239/255, blue: 245/255)
                result.append(spacer)
                result.append(badge)
                result.append(spacer)
            } else if run.inlinePresentationIntent?.contains(.code) == true {
                var pad = AttributedString("\u{2009}")
                pad.inlinePresentationIntent = .code
                pad.backgroundColor = Color.nuwaInlineCodeFill
                segment.backgroundColor = Color.nuwaInlineCodeFill
                segment.foregroundColor = Color.nuwaLabelPrimary
                result.append(pad)
                result.append(segment)
                result.append(pad)
            } else {
                result.append(segment)
            }
        }
        return result
    }

    /// Rewrites `[citation:N]` outside inline backtick code spans into `[N](nuwa-citation://N)` links
    /// when `N` is within `1...maxCitationIndex`, and strips unmatched `[citation:N]` tags cleanly
    /// (matching `chat-demo/src/services/markdown/parse.ts`).
    private static func rewriteCitationTagsToLinks(_ input: String, maxCitationIndex: Int) -> (text: String, hasCitations: Bool) {
        guard input.contains("[citation:") else {
            return (input, false)
        }
        let chars = Array(input)
        let n = chars.count
        var out = ""
        out.reserveCapacity(input.count + 24)
        var i = 0
        var inCodeTicks = 0
        var hasCitations = false
        let prefix: [Character] = Array("[citation:")

        while i < n {
            if chars[i] == "`" {
                var ticks = 0
                while i + ticks < n && chars[i + ticks] == "`" { ticks += 1 }
                if inCodeTicks == 0 {
                    inCodeTicks = ticks
                } else if inCodeTicks == ticks {
                    inCodeTicks = 0
                }
                for _ in 0..<ticks { out.append("`") }
                i += ticks
                continue
            }
            if inCodeTicks == 0 && chars[i] == "[" && i + prefix.count < n {
                var matchesPrefix = true
                for k in 0..<prefix.count {
                    if chars[i + k] != prefix[k] {
                        matchesPrefix = false
                        break
                    }
                }
                if matchesPrefix {
                    var j = i + prefix.count
                    let numStart = j
                    while j < n && chars[j] >= "0" && chars[j] <= "9" { j += 1 }
                    if j > numStart && j < n && chars[j] == "]" {
                        let numVal = Int(String(chars[numStart..<j])) ?? 0
                        if maxCitationIndex > 0 && numVal >= 1 && numVal <= maxCitationIndex {
                            out += "[\(numVal)](nuwa-citation://\(numVal))"
                            hasCitations = true
                        }
                        i = j + 1
                        continue
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }
        return (out, hasCitations)
    }

    private static let blockLatexEnvs = [
        "array", "aligned", "align", "align*", "gathered", "gather", "gather*",
        "cases", "dcases", "matrix", "pmatrix", "bmatrix", "Bmatrix", "vmatrix", "Vmatrix", "tabular"
    ]

    private static func matchOpeningBareEnv(_ trimmed: String) -> String? {
        guard trimmed.hasPrefix("\\begin{") else { return nil }
        let after = trimmed.dropFirst(7)
        guard let closeBrace = after.firstIndex(of: "}") else { return nil }
        let env = String(after[..<closeBrace])
        return blockLatexEnvs.contains(env) ? env : nil
    }

    private struct ParsedBlockBatch {
        let blocks: [MarkdownBlock]
        let checkpointUTF8Offset: Int
        let checkpointBlockCount: Int
    }

    private static func parseBlocks(
        _ input: String,
        isStreaming: Bool,
        darkMode: Bool,
        maxCitationIndex: Int = 0,
        startId: Int = 0
    ) -> ParsedBlockBatch {
        var result: [MarkdownBlock] = []
        let normalized = input.contains("\r")
            ? input.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            : input
        let lines = normalized.components(separatedBy: "\n")
        var lineStartUTF8 = [Int](repeating: 0, count: lines.count + 1)
        if isStreaming {
            var cursorUTF8 = 0
            for i in 0..<lines.count {
                lineStartUTF8[i] = cursorUTF8
                cursorUTF8 += lines[i].utf8.count + 1
            }
            lineStartUTF8[lines.count] = normalized.utf8.count
        }
        var checkpointUTF8 = 0
        var checkpointBlocks = 0
        var idx = 0
        var nextId = startId
        var paraBuf: [String] = []

        func flushParagraph(closed: Bool = true) {
            let joined = paraBuf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                let canCache = !isStreaming || closed
                let parsed = inlineAttributed(joined, cacheable: canCache, darkMode: darkMode, maxCitationIndex: maxCitationIndex)
                result.append(MarkdownBlock(
                    id: nextId,
                    signature: hash64(joined, seed: 0x200 &+ UInt64(maxCitationIndex)),
                    hasCitations: parsed.hasCitations,
                    kind: .paragraph(attributed: parsed.attributed)
                ))
                nextId += 1
            }
            paraBuf.removeAll(keepingCapacity: true)
        }

        func consumeCodeBlock(fence: MarkdownFence.Info, startLine: Int) -> Int {
            if let single = fence.singleLineCode {
                result.append(MarkdownBlock(
                    id: nextId,
                    signature: hash64(single, seed: hash64(fence.language, seed: 0x500)),
                    kind: .code(language: fence.language, code: single)
                ))
                nextId += 1
                return startLine + 1
            }
            let closingToken = String(repeating: fence.char, count: fence.count)
            var codeLines: [String] = []
            var cursor = startLine + 1
            while cursor < lines.count {
                let rawLine = lines[cursor]
                let candidate = rawLine.trimmingCharacters(in: .whitespaces)
                if MarkdownFence.isClosing(candidate, char: fence.char, minCount: fence.count) {
                    cursor += 1
                    break
                }
                if candidate.hasSuffix(closingToken), candidate.count > closingToken.count {
                    let trimmedRight = rawLine.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
                    if trimmedRight.hasSuffix(closingToken) {
                        codeLines.append(String(trimmedRight.dropLast(closingToken.count)))
                        cursor += 1
                        break
                    }
                }
                codeLines.append(rawLine)
                cursor += 1
            }
            let joinedCode = codeLines.joined(separator: "\n")
            result.append(MarkdownBlock(
                id: nextId,
                signature: hash64(joinedCode, seed: hash64(fence.language, seed: 0x500)),
                kind: .code(language: fence.language, code: joinedCode)
            ))
            nextId += 1
            return cursor
        }

        while idx < lines.count {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 1. Standard fenced code block (``` or ~~~, 3+ chars, including single-line fences)
            if let fence = MarkdownFence.opening(trimmed) {
                flushParagraph()
                idx = consumeCodeBlock(fence: fence, startLine: idx)
                continue
            }

            if let intro = MarkdownFence.afterIntro(trimmed, lines: lines, index: idx) {
                if !intro.prefix.isEmpty { paraBuf.append(intro.prefix) }
                flushParagraph()
                idx = consumeCodeBlock(fence: intro.fence, startLine: idx)
                continue
            }

            // 3. LaTeX / KaTeX block: $$...$$, \[...\], multi-line or standalone \(...\), or bare \begin{array}...\end{array}
            if trimmed.hasPrefix("$$") || trimmed.hasPrefix("\\[") || trimmed.hasPrefix("\\(") {
                let opener = String(trimmed.prefix(2))
                let closer: String = opener == "$$" ? "$$" : (opener == "\\[" ? "\\]" : "\\)")
                let afterOpen = String(trimmed.dropFirst(2))

                // Case A: Single-line standalone math block (e.g. $$...$$, \[...\], or standalone \(...\))
                if afterOpen.hasSuffix(closer) && afterOpen.count >= closer.count {
                    let inner = String(afterOpen.dropLast(closer.count)).trimmingCharacters(in: .whitespaces)
                    if !inner.isEmpty {
                        flushParagraph()
                        result.append(MarkdownBlock(id: nextId, signature: hash64(inner, seed: 0x600), kind: .math(formula: inner)))
                        nextId += 1
                        idx += 1
                        continue
                    }
                }

                // Case B: Multi-line math block (e.g. \(\begin{array}{c} ... \end{array}\), $$ ... $$, \[ ... \])
                // Only treat `\(` as a block if it does NOT close on the same line (otherwise paragraph handles inline math + prose).
                let closesMidLine = afterOpen.contains(closer)
                if !closesMidLine {
                    flushParagraph()
                    var mathLines: [String] = []
                    if !afterOpen.trimmingCharacters(in: .whitespaces).isEmpty {
                        mathLines.append(afterOpen)
                    }
                    idx += 1
                    while idx < lines.count {
                        let curLine = lines[idx]
                        let curTrimmed = curLine.trimmingCharacters(in: .whitespaces)
                        if curTrimmed == closer {
                            idx += 1
                            break
                        }
                        if curTrimmed.hasSuffix(closer) {
                            let withoutCloser = String(curTrimmed.dropLast(closer.count))
                            if !withoutCloser.isEmpty {
                                mathLines.append(withoutCloser)
                            }
                            idx += 1
                            break
                        }
                        mathLines.append(curLine)
                        idx += 1
                    }
                    let formula = mathLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !formula.isEmpty {
                        result.append(MarkdownBlock(id: nextId, signature: hash64(formula, seed: 0x600), kind: .math(formula: formula)))
                        nextId += 1
                    }
                    continue
                }
            }

            // 3b. Bare LaTeX environment without outer delimiters (e.g. \begin{array}{c} ... \end{array})
            if let envName = matchOpeningBareEnv(trimmed) {
                flushParagraph()
                let endToken = "\\end{\(envName)}"
                var mathLines: [String] = [line]
                idx += 1
                if !trimmed.contains(endToken) {
                    while idx < lines.count {
                        let curLine = lines[idx]
                        mathLines.append(curLine)
                        idx += 1
                        if curLine.contains(endToken) {
                            break
                        }
                    }
                }
                let joinedFormula = mathLines.joined(separator: "\n")
                result.append(MarkdownBlock(id: nextId, signature: hash64(joinedFormula, seed: 0x600), kind: .math(formula: joinedFormula)))
                nextId += 1
                continue
            }

            // 4. Markdown table
            if trimmed.contains("|") && idx + 1 < lines.count && isTableSeparator(lines[idx + 1]) {
                flushParagraph()
                let headers = splitTableRow(trimmed)
                idx += 2
                var rows: [[String]] = []
                while idx < lines.count {
                    let rowLine = lines[idx].trimmingCharacters(in: .whitespaces)
                    if rowLine.isEmpty || !rowLine.contains("|") { break }
                    rows.append(splitTableRow(rowLine))
                    idx += 1
                }
                let canCacheCells = !isStreaming || (idx < lines.count)
                let parsedHeaders = headers.map { inlineAttributed($0, cacheable: canCacheCells, darkMode: darkMode, maxCitationIndex: maxCitationIndex).attributed }
                let parsedRows = rows.map { row in
                    row.map { inlineAttributed($0, cacheable: canCacheCells, darkMode: darkMode, maxCitationIndex: maxCitationIndex).attributed }
                }
                result.append(MarkdownBlock(
                    id: nextId,
                    signature: tableSignature(headers: headers, rows: rows) ^ UInt64(maxCitationIndex),
                    kind: .table(headers: parsedHeaders, rows: parsedRows)
                ))
                nextId += 1
                continue
            }

            if trimmed.isEmpty || isStandaloneBrLine(trimmed) {
                flushParagraph()
                if isStreaming && idx + 1 < lines.count && !result.isEmpty {
                    checkpointUTF8 = lineStartUTF8[idx + 1]
                    checkpointBlocks = result.count
                }
                idx += 1
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushParagraph()
                result.append(MarkdownBlock(id: nextId, signature: 0x800, kind: .divider))
                nextId += 1
                idx += 1
                continue
            }

            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix { $0 == "#" }
                let level = hashes.count
                if (1...4).contains(level), trimmed.dropFirst(level).hasPrefix(" ") {
                    flushParagraph()
                    let content = String(trimmed.dropFirst(level + 1)).trimmingCharacters(in: .whitespaces)
                    let canCache = !isStreaming || (idx + 1 < lines.count)
                    let parsed = inlineAttributed(content, cacheable: canCache, darkMode: darkMode, maxCitationIndex: maxCitationIndex)
                    result.append(MarkdownBlock(
                        id: nextId,
                        signature: hash64(content, seed: 0x100 &+ UInt64(level) &+ UInt64(maxCitationIndex << 4)),
                        hasCitations: parsed.hasCitations,
                        kind: .heading(level: level, attributed: parsed.attributed)
                    ))
                    nextId += 1
                    idx += 1
                    continue
                }
            }

            if trimmed.hasPrefix("> ") || trimmed == ">" {
                flushParagraph()
                var quoteLines: [String] = []
                while idx < lines.count {
                    let t = lines[idx].trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix("> ") {
                        quoteLines.append(String(t.dropFirst(2)))
                        idx += 1
                    } else if t == ">" {
                        quoteLines.append("")
                        idx += 1
                    } else {
                        break
                    }
                }
                let canCache = !isStreaming || (idx < lines.count)
                let joinedQuote = quoteLines.joined(separator: "\n")
                let parsed = inlineAttributed(joinedQuote, cacheable: canCache, darkMode: darkMode, maxCitationIndex: maxCitationIndex)
                result.append(MarkdownBlock(
                    id: nextId,
                    signature: hash64(joinedQuote, seed: 0x400 &+ UInt64(maxCitationIndex)),
                    hasCitations: parsed.hasCitations,
                    kind: .blockquote(attributed: parsed.attributed)
                ))
                nextId += 1
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushParagraph()
                let content = String(trimmed.dropFirst(2))
                let canCache = !isStreaming || (idx + 1 < lines.count)
                let parsed = inlineAttributed(content, cacheable: canCache, darkMode: darkMode, maxCitationIndex: maxCitationIndex)
                result.append(MarkdownBlock(
                    id: nextId,
                    signature: hash64(content, seed: 0x301 &+ UInt64(maxCitationIndex)),
                    hasCitations: parsed.hasCitations,
                    kind: .listItem(marker: "•", attributed: parsed.attributed)
                ))
                nextId += 1
                idx += 1
                continue
            }

            if let dotIdx = trimmed.firstIndex(of: "."),
               trimmed[..<dotIdx].allSatisfy(\.isNumber),
               !trimmed[..<dotIdx].isEmpty,
               trimmed.index(after: dotIdx) < trimmed.endIndex,
               trimmed[trimmed.index(after: dotIdx)] == " " {
                flushParagraph()
                let marker = String(trimmed[...dotIdx])
                let afterSpace = trimmed.index(dotIdx, offsetBy: 2)
                let content = String(trimmed[afterSpace...])
                let canCache = !isStreaming || (idx + 1 < lines.count)
                let parsed = inlineAttributed(content, cacheable: canCache, darkMode: darkMode, maxCitationIndex: maxCitationIndex)
                result.append(MarkdownBlock(
                    id: nextId,
                    signature: hash64(content, seed: hash64(marker, seed: 0x302 &+ UInt64(maxCitationIndex))),
                    hasCitations: parsed.hasCitations,
                    kind: .listItem(marker: marker, attributed: parsed.attributed)
                ))
                nextId += 1
                idx += 1
                continue
            }

            paraBuf.append(line)
            idx += 1
        }

        flushParagraph(closed: !isStreaming)
        return ParsedBlockBatch(
            blocks: result,
            checkpointUTF8Offset: checkpointUTF8,
            checkpointBlockCount: checkpointBlocks
        )
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.contains("-") && t.contains("|") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// 按未转义且不在行内代码或合法闭合数学公式里的 `|` 切表。`\|` 留在单元格内，代码与 `$...$` / `$$...$$` / `\(...\)` / `\[...\]` 里的竖线不另起一列；独立货币 `$12` 与转义 `\$` 不吞列。
    static func splitTableRow(_ line: String) -> [String] {
        let chars = Array(line)
        var begin = 0
        var end = chars.count
        while begin < end, chars[begin] == " " || chars[begin] == "\t" { begin += 1 }
        while end > begin, chars[end - 1] == " " || chars[end - 1] == "\t" { end -= 1 }
        if begin < end, chars[begin] == "|" { begin += 1 }
        if end > begin, chars[end - 1] == "|" {
            var slashes = 0
            var probe = end - 2
            while probe >= begin, chars[probe] == "\\" {
                slashes += 1
                probe -= 1
            }
            if slashes % 2 == 0 { end -= 1 }
        }

        var cells: [String] = []
        var cell = ""
        var inCode = false
        var codeRun = 0
        var index = begin
        while index < end {
            let ch = chars[index]
            if ch == "`" {
                var run = 0
                var cursor = index
                while cursor < end, chars[cursor] == "`" {
                    run += 1
                    cursor += 1
                }
                let ticks = String(repeating: "`", count: run)
                if !inCode {
                    inCode = true
                    codeRun = run
                } else if run == codeRun {
                    inCode = false
                    codeRun = 0
                }
                cell.append(ticks)
                index = cursor
                continue
            }
            if !inCode && ch == "\\" && index + 1 < end {
                let next = chars[index + 1]
                if next == "|" {
                    cell.append("|")
                    index += 2
                    continue
                }
                if next == "$" || next == "\\" {
                    cell.append(ch)
                    cell.append(next)
                    index += 2
                    continue
                }
                if next == "(", let closeIdx = findClosingParenMath(in: chars, from: index + 2, limit: end) {
                    cell.append(contentsOf: chars[index..<(closeIdx + 2)])
                    index = closeIdx + 2
                    continue
                }
                if next == "[", let closeIdx = findClosingBracketMath(in: chars, from: index + 2, limit: end) {
                    cell.append(contentsOf: chars[index..<(closeIdx + 2)])
                    index = closeIdx + 2
                    continue
                }
            }
            if !inCode && ch == "$" {
                if index + 1 < end && chars[index + 1] == "$" {
                    if let closeIdx = findClosingDoubleDollarMath(in: chars, from: index + 2, limit: end) {
                        cell.append(contentsOf: chars[index..<(closeIdx + 2)])
                        index = closeIdx + 2
                        continue
                    }
                    var cursor = index
                    while cursor < end, chars[cursor] == "$" {
                        cell.append("$")
                        cursor += 1
                    }
                    index = cursor
                    continue
                }
                if let closeIdx = findClosingDollarMath(in: chars, from: index + 1, limit: end) {
                    cell.append(contentsOf: chars[index...closeIdx])
                    index = closeIdx + 1
                    continue
                }
                cell.append(ch)
                index += 1
                continue
            }
            if ch == "|" && !inCode {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
                index += 1
                continue
            }
            cell.append(ch)
            index += 1
        }
        cells.append(cell.trimmingCharacters(in: .whitespaces))
        return cells
    }
}

// MARK: - Lightweight Cached Syntax Highlighter for Code Bubbles

/// 面向围栏代码块的轻量级正则语法高亮器（带 `NSCache` 缓存，单块超过 16,000 字符或处于流式活跃尾部时自动跳过高亮以保障帧率）。
private enum CodeSyntaxHighlighter {
    private static let cache: NSCache<NSString, CachedCodeHighlight> = {
        let c = NSCache<NSString, CachedCodeHighlight>()
        c.countLimit = ChatMemoryBudget.isConstrainedDevice ? 32 : 128
        c.totalCostLimit = (ChatMemoryBudget.isConstrainedDevice ? 1 : 4) * 1024 * 1024
        return c
    }()

    static func purgeCache() {
        cache.removeAllObjects()
    }

    private static let tokenRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(//[^\\n]*|#[^\\n]*|/\\*[\\s\\S]*?\\*/)|(\"(?:\\\\.|[^\"\\\\\\n])*\"|'(?:\\\\.|[^'\\\\\\n])*'|`(?:\\\\.|[^`\\\\])*`)|\\b(func|var|let|const|class|struct|enum|protocol|extension|import|return|if|else|for|while|switch|case|default|break|continue|guard|defer|async|await|try|catch|throw|throws|public|private|internal|fileprivate|final|static|override|init|self|super|true|false|nil|null|None|True|False|def|from|as|with|yield|lambda|in|not|and|or|function|export|interface|type|new|this|typeof|void|int|float|double|bool|string|char|auto|package|go|chan|select|match|fn|pub|mut|impl|use|mod|SELECT|FROM|WHERE|JOIN|INSERT|UPDATE|DELETE|CREATE|TABLE)\\b|\\b(\\d+(?:\\.\\d+)?)\\b",
        options: []
    )

    static func highlight(_ code: String, language: String, dark: Bool) -> AttributedString {
        guard code.count <= 16_000, let regex = tokenRegex else {
            return AttributedString(code)
        }
        let cacheKey = MarkdownParseCache.compactKey(prefix: "\(dark ? "D" : "L"):\(language)", text: code)
        if let hit = cache.object(forKey: cacheKey) {
            return hit.value
        }

        let nsCode = code as NSString
        var attr = AttributedString(code)
        let commentColor = dark ? Color(red: 128/255, green: 140/255, blue: 154/255) : Color(red: 106/255, green: 115/255, blue: 125/255)
        let stringColor = dark ? Color(red: 152/255, green: 195/255, blue: 121/255) : Color(red: 10/255, green: 122/255, blue: 58/255)
        let keywordColor = dark ? Color(red: 198/255, green: 120/255, blue: 221/255) : Color(red: 147/255, green: 51/255, blue: 234/255)
        let numberColor = dark ? Color(red: 209/255, green: 154/255, blue: 102/255) : Color(red: 194/255, green: 65/255, blue: 12/255)

        let fullRange = NSRange(location: 0, length: nsCode.length)
        let matches = regex.matches(in: code, range: fullRange)
        for match in matches {
            let color: Color
            if match.range(at: 1).location != NSNotFound {
                color = commentColor
            } else if match.range(at: 2).location != NSNotFound {
                color = stringColor
            } else if match.range(at: 3).location != NSNotFound {
                color = keywordColor
            } else if match.range(at: 4).location != NSNotFound {
                color = numberColor
            } else {
                continue
            }
            if let swiftRange = Range(match.range, in: code),
               let lower = AttributedString.Index(swiftRange.lowerBound, within: attr),
               let upper = AttributedString.Index(swiftRange.upperBound, within: attr) {
                attr[lower..<upper].foregroundColor = color
            }
        }
        cache.setObject(CachedCodeHighlight(attr), forKey: cacheKey, cost: max(256, code.utf8.count * 10 + matches.count * 64))
        return attr
    }
}

/// 聊天消息富文本 Markdown 主视图：组织块级间距、流式尾部 210ms 渐显动画、搜索命中段落闪烁定位及底部兜底来源胶囊条。
struct MarkdownMessageView: View, Equatable {
    /// 清空 Markdown 块缓存、行内缓存、流式冻结前缀及代码语法高亮缓存（供内存警告时调用）。
    static func purgeRenderCaches() {
        MarkdownParseCache.cache.removeAllObjects()
        MarkdownParseCache.inlineCache.removeAllObjects()
        MarkdownParseCache.purgeStreamingPrefixCache()
        CodeSyntaxHighlighter.purgeCache()
    }

    /// 按 Markdown 表格切列规则拆分单行单元格（内部测试入口）。
    nonisolated static func splitTableRow(_ line: String) -> [String] {
        MarkdownParseCache.splitTableRow(line)
    }

    let text: String
    let citations: [TextCitation]
    let searchSources: [WebSearchResultItem]
    let fontSize: Double
    let isStreaming: Bool
    let searchBlinkQuery: String?
    let searchBlinkToken: Int
    let onCopyCode: (String) -> Void
    let onTapCitation: ((Int) -> Void)?

    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale

    static func == (lhs: MarkdownMessageView, rhs: MarkdownMessageView) -> Bool {
        lhs.text == rhs.text && lhs.fontSize == rhs.fontSize && lhs.citations == rhs.citations
            && lhs.searchSources.count == rhs.searchSources.count
            && lhs.isStreaming == rhs.isStreaming
            && lhs.searchBlinkToken == rhs.searchBlinkToken
            && lhs.searchBlinkQuery == rhs.searchBlinkQuery
    }

    init(
        text: String,
        citations: [TextCitation] = [],
        searchSources: [WebSearchResultItem] = [],
        fontSize: Double,
        isStreaming: Bool = false,
        searchBlinkQuery: String? = nil,
        searchBlinkToken: Int = 0,
        onCopyCode: @escaping (String) -> Void,
        onTapCitation: ((Int) -> Void)? = nil
    ) {
        self.text = text
        self.citations = citations
        self.searchSources = searchSources
        self.fontSize = fontSize
        self.isStreaming = isStreaming
        self.searchBlinkQuery = searchBlinkQuery
        self.searchBlinkToken = searchBlinkToken
        self.onCopyCode = onCopyCode
        self.onTapCitation = onTapCitation
    }

    private func handleCitationTap(_ index: Int) {
        if let onTapCitation {
            onTapCitation(index)
        } else if index >= 1 && index <= searchSources.count,
                  let url = URL(string: searchSources[index - 1].url), WebLinkPolicy.allows(url) {
            openURL(url)
        }
    }

    private static func blockTopGap(
        current: MarkdownBlock,
        previous: MarkdownBlock?,
        fontSize: Double
    ) -> CGFloat {
        guard let previous else { return 0 }
        let scale = max(0.85, CGFloat(fontSize) / 16.0)
        let isMuted = fontSize < 15.0
        if isMuted {
            switch (current.kind, previous.kind) {
            case (.listItem, .listItem):
                return 4 * scale
            case (.heading, _):
                return 14 * scale
            default:
                return 12 * scale
            }
        }
        switch current.kind {
        case .heading(let level, _):
            let base: CGFloat = level <= 3 ? 24 : 16
            return base * scale
        case .listItem:
            switch previous.kind {
            case .listItem:
                return 6 * scale
            case .heading(let level, _) where level >= 4:
                return 8 * scale
            default:
                return 15 * scale
            }
        case .divider:
            return 16 * scale
        default:
            return 15 * scale
        }
    }

    private static func plainText(of block: MarkdownBlock) -> String {
        switch block.kind {
        case .heading(_, let attr), .paragraph(let attr), .listItem(_, let attr), .blockquote(let attr):
            return String(attr.characters)
        case .code(_, let code):
            return code
        case .math(let formula):
            return formula
        case .table(let headers, let rows):
            let h = headers.map { String($0.characters) }.joined(separator: " ")
            let r = rows.flatMap { $0.map { String($0.characters) } }.joined(separator: " ")
            return "\(h) \(r)"
        case .divider:
            return ""
        }
    }

    private static func matchedBlinkBlockId(in blocks: [MarkdownBlock], query: String?) -> Int? {
        guard let raw = query?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = SearchTokenizer.parseQuery(raw)
        else { return nil }
        for block in blocks {
            if SearchTokenizer.matchesAllClauses(plainText(of: block), clauses: parsed.clauses) {
                return block.id
            }
        }
        for block in blocks {
            let norm = SearchTokenizer.normalizeForMatch(plainText(of: block))
            if parsed.clauses.contains(where: { norm.contains($0) }) {
                return block.id
            }
        }
        return blocks.first?.id
    }

    var body: some View {
        let darkMode = colorScheme == .dark
        let maxCitationIndex = searchSources.count
        let blocks = MarkdownParseCache.parse(text, isStreaming: isStreaming, darkMode: darkMode, maxCitationIndex: maxCitationIndex)
        let lastBlockId = blocks.last?.id
        let blinkBlockId = searchBlinkToken > 0 ? Self.matchedBlinkBlockId(in: blocks, query: searchBlinkQuery) : nil
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.element.id) { idx, block in
                let prev = idx > 0 ? blocks[idx - 1] : nil
                let topGap = Self.blockTopGap(current: block, previous: prev, fontSize: fontSize)
                MarkdownBlockRowView(
                    block: block,
                    fontSize: fontSize,
                    darkMode: darkMode,
                    blockIsLiveTail: isStreaming && block.id == lastBlockId,
                    selectionEnabled: !isStreaming,
                    onCopyCode: onCopyCode,
                    onTapCitation: handleCitationTap
                )
                .equatable()
                .background {
                    if block.id == blinkBlockId && searchBlinkToken > 0 {
                        SearchParagraphBlinkOverlay(token: searchBlinkToken)
                            .padding(.horizontal, -8)
                            .padding(.vertical, -5)
                    }
                }
                .padding(.top, topGap)
            }

            if searchSources.isEmpty && !citations.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(citations.prefix(8).enumerated()), id: \.offset) { idx, cite in
                            Button {
                                if let url = URL(string: cite.url), WebLinkPolicy.allows(url) {
                                    openURL(url)
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text("\(idx + 1)")
                                        .font(NuwaFont.sized(10, weight: .bold, scale: fontScale))
                                        .foregroundStyle(.white)
                                        .frame(width: max(16, 16 * fontScale), height: max(16, 16 * fontScale))
                                        .background(Color.nuwaBrand, in: Circle())
                                    Text(cite.title ?? URL(string: cite.url)?.host ?? "来源")
                                        .font(NuwaFont.sized(12, scale: fontScale))
                                        .foregroundStyle(Color.nuwaLabelSecondary)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .nuwaPillSurface()
                            }
                            .buttonStyle(NuwaTactileButtonStyle())
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 单个 `MarkdownBlock` 的等值短路渲染行：按块类别分发至标题、段落、列表项、引用块、代码气泡、LaTeX 公式、自适应表格或分割线。
private struct MarkdownBlockRowView: View, Equatable {
    let block: MarkdownBlock
    let fontSize: Double
    let darkMode: Bool
    let blockIsLiveTail: Bool
    let selectionEnabled: Bool
    let onCopyCode: (String) -> Void
    let onTapCitation: (Int) -> Void

    @Environment(\.openURL) private var openURL

    static func == (lhs: MarkdownBlockRowView, rhs: MarkdownBlockRowView) -> Bool {
        lhs.block.id == rhs.block.id
            && lhs.block.signature == rhs.block.signature
            && lhs.block.hasCitations == rhs.block.hasCitations
            && lhs.fontSize == rhs.fontSize
            && lhs.darkMode == rhs.darkMode
            && lhs.blockIsLiveTail == rhs.blockIsLiveTail
            && lhs.selectionEnabled == rhs.selectionEnabled
    }

    @ViewBuilder
    private func richInlineView(
        attributed: AttributedString,
        textFontSize: CGFloat,
        weight: UIFont.Weight,
        swiftUIWeight: Font.Weight,
        baseColor: Color,
        uiTextColor: UIColor,
        lineSpacing: CGFloat
    ) -> some View {
        if block.hasCitations {
            if #available(iOS 16.0, *) {
                CitationRichTextView(
                    attributed: attributed,
                    fontSize: textFontSize,
                    weight: weight,
                    textColor: uiTextColor,
                    lineSpacing: lineSpacing,
                    darkMode: darkMode,
                    onTapCitation: onTapCitation,
                    onOpenURL: { if WebLinkPolicy.allows($0) { openURL($0) } }
                )
            } else {
                Text(attributed)
                    .font(.system(size: textFontSize, weight: swiftUIWeight))
                    .foregroundStyle(baseColor)
                    .lineSpacing(lineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.openURL, OpenURLAction { url in
                        if url.scheme == "nuwa-citation", let host = url.host, let num = Int(host) {
                            onTapCitation(num)
                            return .handled
                        }
                        guard WebLinkPolicy.allows(url) else { return .discarded }
                        openURL(url)
                        return .handled
                    })
            }
        } else {
            StreamingFadeTextView(
                attributed: attributed,
                signature: block.signature,
                baseColor: baseColor,
                isLiveTail: blockIsLiveTail
            )
            .font(.system(size: textFontSize, weight: swiftUIWeight))
            .foregroundStyle(baseColor)
            .lineSpacing(lineSpacing)
            .modifier(ConditionalTextSelection(enabled: selectionEnabled))
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    var body: some View {
        switch block.kind {
        case .heading(let level, let attributed):
            let size: CGFloat = level == 1 ? fontSize * 1.5 : (level == 2 ? fontSize * 1.375 : (level == 3 ? fontSize * 1.25 : fontSize))
            richInlineView(
                attributed: attributed,
                textFontSize: size,
                weight: level <= 3 ? .bold : .semibold,
                swiftUIWeight: level <= 3 ? .bold : .semibold,
                baseColor: Color.nuwaLabelPrimary,
                uiTextColor: UIColor(Color.nuwaLabelPrimary),
                lineSpacing: max(3, size * 0.22)
            )

        case .paragraph(let attributed):
            richInlineView(
                attributed: attributed,
                textFontSize: CGFloat(fontSize),
                weight: .regular,
                swiftUIWeight: .regular,
                baseColor: Color.nuwaLabelPrimary,
                uiTextColor: UIColor(Color.nuwaLabelPrimary),
                lineSpacing: max(6, fontSize * 0.45)
            )

        case .listItem(let marker, let attributed):
            HStack(alignment: .top, spacing: 8) {
                Text(marker)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    .frame(minWidth: 16, alignment: .trailing)
                richInlineView(
                    attributed: attributed,
                    textFontSize: CGFloat(fontSize),
                    weight: .regular,
                    swiftUIWeight: .regular,
                    baseColor: Color.nuwaLabelPrimary,
                    uiTextColor: UIColor(Color.nuwaLabelPrimary),
                    lineSpacing: max(6, fontSize * 0.45)
                )
            }

        case .blockquote(let attributed):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.nuwaBrand.opacity(0.6))
                    .frame(width: 3)
                richInlineView(
                    attributed: attributed,
                    textFontSize: CGFloat(fontSize * 0.9375),
                    weight: .regular,
                    swiftUIWeight: .regular,
                    baseColor: Color.nuwaLabelSecondary,
                    uiTextColor: UIColor(Color.nuwaLabelSecondary),
                    lineSpacing: max(4, fontSize * 0.32)
                )
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)

        case .code(let language, let code):
            CodeBlockView(language: language, code: code, fontSize: fontSize * 0.8125, isStreaming: blockIsLiveTail, onCopy: onCopyCode)

        case .math(let formula):
            LatexRendererView(formula: formula, baseFontSize: fontSize, isStreaming: blockIsLiveTail)

        case .table(let headers, let rows):
            MarkdownTableView(headers: headers, rows: rows, fontSize: fontSize * 0.9375)
                .environment(\.openURL, OpenURLAction { url in
                    if url.scheme == "nuwa-citation", let host = url.host, let num = Int(host) {
                        onTapCitation(num)
                        return .handled
                    }
                    guard WebLinkPolicy.allows(url) else { return .discarded }
                    openURL(url)
                    return .handled
                })

        case .divider:
            Divider()
                .padding(.vertical, 4)
        }
    }
}

// MARK: - Inline Rounded Citation Bubble Renderer & UITextView (iOS 16+ Native Speech-Bubble Pills)

private extension NSAttributedString.Key {
    static let nuwaCitationIndex = NSAttributedString.Key("com.nuwa.citationIndex")
}

/// 绘制并缓存 DeepSeek/Nuwa 标志性左下微尖角（`2pt`）对话气泡样式的联网引用数字角标图片。
private enum CitationBubbleRenderer {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 96
        return c
    }()

    static func bubbleImage(number: Int, fontSize: CGFloat, darkMode: Bool) -> UIImage {
        let quantized = Int((fontSize * 2).rounded())
        let key = "\(number):\(quantized):\(darkMode ? 1 : 0)" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let digitFontSize = max(9.5, min(13.0, fontSize * 0.60))
        let digitFont = UIFont.monospacedDigitSystemFont(ofSize: digitFontSize, weight: .semibold)
        let label = "\(number)" as NSString
        let textColor = darkMode
            ? UIColor(red: 229 / 255, green: 231 / 255, blue: 235 / 255, alpha: 1)
            : UIColor(red: 64 / 255, green: 76 / 255, blue: 92 / 255, alpha: 1)
        let fillColor = darkMode
            ? UIColor.white.withAlphaComponent(0.15)
            : UIColor(red: 236 / 255, green: 239 / 255, blue: 245 / 255, alpha: 1)
        let borderColor = darkMode
            ? UIColor.white.withAlphaComponent(0.20)
            : UIColor.black.withAlphaComponent(0.10)

        let textSize = label.size(withAttributes: [.font: digitFont])
        let pillHeight = max(15.0, ceil(digitFontSize * 1.48))
        let pillWidth = max(pillHeight, ceil(textSize.width) + 8.0)
        let sideMargin: CGFloat = 2.0
        let canvasSize = CGSize(width: pillWidth + sideMargin * 2, height: pillHeight)

        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: canvasSize, format: format)
        let img = renderer.image { ctx in
            let rect = CGRect(x: sideMargin + 0.5, y: 0.5, width: pillWidth - 1.0, height: pillHeight - 1.0)
            let r = min(rect.height / 2, 7.0)
            // Canonical Nuwa/DeepSeek citation speech-bubble corner radii: 6px 6px 6px 1.5px
            let bl: CGFloat = 2.0
            let path = UIBezierPath()
            path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
            path.addArc(withCenter: CGPoint(x: rect.maxX - r, y: rect.minY + r), radius: r, startAngle: -.pi / 2, endAngle: 0, clockwise: true)
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
            path.addArc(withCenter: CGPoint(x: rect.maxX - r, y: rect.maxY - r), radius: r, startAngle: 0, endAngle: .pi / 2, clockwise: true)
            path.addLine(to: CGPoint(x: rect.minX + bl, y: rect.maxY))
            path.addArc(withCenter: CGPoint(x: rect.minX + bl, y: rect.maxY - bl), radius: bl, startAngle: .pi / 2, endAngle: .pi, clockwise: true)
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
            path.addArc(withCenter: CGPoint(x: rect.minX + r, y: rect.minY + r), radius: r, startAngle: .pi, endAngle: -.pi / 2, clockwise: true)
            path.close()

            fillColor.setFill()
            path.fill()
            borderColor.setStroke()
            path.lineWidth = 0.65
            path.stroke()

            let drawRect = CGRect(
                x: sideMargin + (pillWidth - textSize.width) / 2.0,
                y: (pillHeight - textSize.height) / 2.0,
                width: textSize.width,
                height: textSize.height
            )
            label.draw(in: drawRect, withAttributes: [
                .font: digitFont,
                .foregroundColor: textColor,
            ])
        }
        cache.setObject(img, forKey: key)
        return img
    }
}

/// 基于显式 TextKit 1（`UITextView(usingTextLayoutManager: false)`）的含引用角标段落视图：将 `nuwa-citation://N` 渲染为上标 `NSTextAttachment` 气泡并通过五点字形包围盒探测实现精准点击响应。
@available(iOS 16.0, *)
private struct CitationRichTextView: UIViewRepresentable {
    let attributed: AttributedString
    let fontSize: CGFloat
    let weight: UIFont.Weight
    let textColor: UIColor
    let lineSpacing: CGFloat
    let darkMode: Bool
    let onTapCitation: (Int) -> Void
    let onOpenURL: (URL) -> Void

    @MainActor
    final class Coordinator: NSObject {
        var onTapCitation: (Int) -> Void
        var onOpenURL: (URL) -> Void

        init(onTapCitation: @escaping (Int) -> Void, onOpenURL: @escaping (URL) -> Void) {
            self.onTapCitation = onTapCitation
            self.onOpenURL = onOpenURL
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let tv = gesture.view as? UITextView else { return }
            let rawPoint = gesture.location(in: tv)
            let basePoint = CGPoint(
                x: rawPoint.x - tv.textContainerInset.left,
                y: rawPoint.y - tv.textContainerInset.top
            )
            let probes: [CGPoint] = [
                basePoint,
                CGPoint(x: basePoint.x - 6, y: basePoint.y),
                CGPoint(x: basePoint.x + 6, y: basePoint.y),
                CGPoint(x: basePoint.x, y: basePoint.y - 6),
                CGPoint(x: basePoint.x, y: basePoint.y + 6),
            ]
            let attrStr = tv.attributedText ?? NSAttributedString()
            guard attrStr.length > 0 else { return }
            let lm = tv.layoutManager
            let tc = tv.textContainer
            for pt in probes {
                var frac: CGFloat = 0
                let idx = lm.characterIndex(for: pt, in: tc, fractionOfDistanceBetweenInsertionPoints: &frac)
                guard idx < attrStr.length else { continue }
                let glyphIdx = lm.glyphIndexForCharacter(at: idx)
                let rect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIdx, length: 1), in: tc)
                if !rect.insetBy(dx: -8, dy: -8).contains(pt) { continue }
                if let citeIdx = attrStr.attribute(.nuwaCitationIndex, at: idx, effectiveRange: nil) as? Int {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onTapCitation(citeIdx)
                    return
                }
                if let link = attrStr.attribute(.link, at: idx, effectiveRange: nil) as? URL {
                    onOpenURL(link)
                    return
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onTapCitation: onTapCitation, onOpenURL: onOpenURL)
    }

    func makeUIView(context: Context) -> UITextView {
        // Use TextKit 1 explicitly so layoutManager glyph hit-testing is deterministic on iOS 16–26.
        let tv = UITextView(usingTextLayoutManager: false)
        tv.isEditable = false
        tv.isSelectable = false
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.setContentHuggingPriority(.required, for: .vertical)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tv.addGestureRecognizer(tap)
        tv.attributedText = buildNSAttributed()
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.onTapCitation = onTapCitation
        context.coordinator.onOpenURL = onOpenURL
        let next = buildNSAttributed()
        if uiView.attributedText != next {
            uiView.attributedText = next
            uiView.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIScreen.main.bounds.width - 32
        guard width > 1 else { return nil }
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(fitted.height))
    }

    private func buildNSAttributed() -> NSAttributedString {
        let result = NSMutableAttributedString()
        let baseFont = UIFont.systemFont(ofSize: fontSize, weight: weight)
        let inlineCodeBg = UIColor(Color.nuwaInlineCodeFill)
        let brandColor = UIColor(Color.nuwaBrandText)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing

        for run in attributed.runs {
            let segment = String(attributed[run.range].characters)
            if run.link?.scheme == "nuwa-citation",
               let host = run.link?.host,
               let num = Int(host) {
                let img = CitationBubbleRenderer.bubbleImage(number: num, fontSize: fontSize, darkMode: darkMode)
                let attachment = NSTextAttachment()
                attachment.image = img
                // Raise slightly as a crisp superscript pill aligned with cap height.
                let yOffset = max(1.0, (baseFont.capHeight - img.size.height) * 0.5 + fontSize * 0.14)
                attachment.bounds = CGRect(x: 0, y: yOffset, width: img.size.width, height: img.size.height)
                let attachAttr = NSMutableAttributedString(attachment: attachment)
                attachAttr.addAttributes([
                    .nuwaCitationIndex: num,
                    .paragraphStyle: paragraph,
                ], range: NSRange(location: 0, length: attachAttr.length))
                result.append(attachAttr)
                continue
            }
            // Skip tiny hairline spacer runs we inserted around iOS 15 fallback citation pills
            if segment == "\u{200A}" { continue }

            var attrs: [NSAttributedString.Key: Any] = [
                .font: resolvedFont(for: run, base: baseFont),
                .foregroundColor: textColor,
                .paragraphStyle: paragraph,
            ]
            if let color = run.foregroundColor {
                attrs[.foregroundColor] = UIColor(color)
            }
            if let background = run.backgroundColor {
                attrs[.backgroundColor] = UIColor(background)
            }
            if run.inlinePresentationIntent?.contains(.code) == true {
                attrs[.backgroundColor] = inlineCodeBg
                attrs[.font] = UIFont.monospacedSystemFont(ofSize: max(12, fontSize * 0.88), weight: .regular)
            }
            if run.inlinePresentationIntent?.contains(.strikethrough) == true || run.strikethroughStyle != nil {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = run.link, WebLinkPolicy.allows(link) {
                attrs[.link] = link
                attrs[.foregroundColor] = brandColor
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if let offset = run.baselineOffset {
                attrs[.baselineOffset] = offset
            }
            result.append(NSAttributedString(string: segment, attributes: attrs))
        }
        return result
    }

    private func resolvedFont(for run: AttributedString.Runs.Run, base: UIFont) -> UIFont {
        guard let intent = run.inlinePresentationIntent else { return base }
        if intent.contains(.code) {
            return UIFont.monospacedSystemFont(ofSize: max(12, fontSize * 0.88), weight: .regular)
        }
        var traits: UIFontDescriptor.SymbolicTraits = []
        if intent.contains(.stronglyEmphasized) || weight == .bold || weight == .semibold {
            traits.insert(.traitBold)
        }
        if intent.contains(.emphasized) {
            traits.insert(.traitItalic)
        }
        if !traits.isEmpty, let desc = base.fontDescriptor.withSymbolicTraits(traits) {
            return UIFont(descriptor: desc, size: fontSize)
        }
        return base
    }
}

private struct StreamFadeWave: Equatable {
    let start: Int
    let end: Int
    let born: TimeInterval
}

/// Zero-layout-jitter gentle 210ms foreground alpha wave for newly appended streaming tail text
/// (matching Android `NativeMarkdownView` & HarmonyOS streaming reveal). Automatically disabled
/// for settled blocks, `.smooth` visual tier, and Reduce Motion.
private struct StreamingFadeTextView: View {
    let attributed: AttributedString
    let signature: UInt64
    let baseColor: Color
    let isLiveTail: Bool

    @Environment(\.nuwaVisualTier) private var visualTier
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var prevCharCount: Int = 0
    @State private var waves: [StreamFadeWave] = []
    @State private var waveGen: Int = 0

    private static let fadeDuration: TimeInterval = 0.21

    private var animateFade: Bool {
        isLiveTail && visualTier == .visual && !reduceMotion
    }

    var body: some View {
        Group {
            if animateFade && !waves.isEmpty {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                    Text(renderedAttributed(at: context.date.timeIntervalSinceReferenceDate))
                }
            } else {
                Text(attributed)
            }
        }
        .onAppear {
            let count = attributed.characters.count
            if animateFade && count > 0 && count <= 160 {
                let now = Date.timeIntervalSinceReferenceDate
                waves = [StreamFadeWave(start: 0, end: count, born: now)]
                scheduleWaveCleanup()
            }
            prevCharCount = count
        }
        .nuwaOnChange(of: signature) { _ in
            let newCount = attributed.characters.count
            guard animateFade else {
                prevCharCount = newCount
                if !waves.isEmpty { waves.removeAll() }
                return
            }
            let now = Date.timeIntervalSinceReferenceDate
            var next = waves.filter { (now - $0.born) < Self.fadeDuration }
            if newCount > prevCharCount {
                next.append(StreamFadeWave(start: prevCharCount, end: newCount, born: now))
                if next.count > 16 {
                    next.removeFirst(next.count - 16)
                }
                waves = next
                scheduleWaveCleanup()
            } else if newCount < prevCharCount {
                waves.removeAll()
            }
            prevCharCount = newCount
        }
        .nuwaOnChange(of: isLiveTail) { live in
            if !live && !waves.isEmpty {
                waves.removeAll()
            }
        }
    }

    private func scheduleWaveCleanup() {
        waveGen &+= 1
        let targetGen = waveGen
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.fadeDuration + 0.03) {
            guard waveGen == targetGen else { return }
            let now = Date.timeIntervalSinceReferenceDate
            let remaining = waves.filter { (now - $0.born) < Self.fadeDuration }
            if remaining.count != waves.count {
                waves = remaining
            }
        }
    }

    private func renderedAttributed(at now: TimeInterval) -> AttributedString {
        var styled = attributed
        let totalCount = styled.characters.count
        guard totalCount > 0 else { return styled }
        for wave in waves {
            let s = max(0, min(wave.start, totalCount))
            let e = max(0, min(wave.end, totalCount))
            guard e > s else { continue }
            let progress = max(0.0, min(1.0, (now - wave.born) / Self.fadeDuration))
            guard progress < 1.0 else { continue }
            let eased = 1.0 - (1.0 - progress) * (1.0 - progress)
            let alpha = max(0.08, min(1.0, 0.08 + 0.92 * eased))
            let lower = styled.characters.index(styled.startIndex, offsetBy: s)
            let upper = styled.characters.index(styled.startIndex, offsetBy: e)
            styled[lower..<upper].foregroundColor = baseColor.opacity(alpha)
        }
        return styled
    }
}

private struct ConditionalTextSelection: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.textSelection(.enabled)
        } else {
            content
        }
    }
}

/// 兼容 iOS 16+ 原生 `Grid` 与 iOS 15 `NuwaLegacyGrid` 的横向可滚动斑马纹 Markdown 表格组件。
private struct MarkdownTableView: View {
    let headers: [AttributedString]
    let rows: [[AttributedString]]
    let fontSize: Double

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Group {
                if #available(iOS 16.0, *) {
                    nativeGrid
                } else {
                    legacyGrid
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.75)
            )
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @available(iOS 16.0, *)
    private var nativeGrid: some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                    tableCell(header, isHeader: true)
                }
            }
            .background(Color.primary.opacity(0.05))

            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    ForEach(0..<max(headers.count, row.count), id: \.self) { column in
                        tableCell(column < row.count ? row[column] : AttributedString())
                    }
                }
                .background(rowBackground(index))
            }
        }
    }

    private var legacyGrid: some View {
        let columns = rows.reduce(headers.count) { max($0, $1.count) }
        return NuwaLegacyGrid(verticalSpacing: 0) {
            legacyRow(headers, columns: columns, isHeader: true)
                .background(Color.primary.opacity(0.05))
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                legacyRow(row, columns: columns)
                    .background(rowBackground(index))
                    .overlay(alignment: .top) { Divider() }
            }
        }
    }

    private func legacyRow(_ values: [AttributedString], columns: Int, isHeader: Bool = false) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<columns, id: \.self) { column in
                NuwaLegacyGridCell(column: column) {
                    tableCell(column < values.count ? values[column] : AttributedString(), isHeader: isHeader)
                }
            }
        }
    }

    private func tableCell(_ value: AttributedString, isHeader: Bool = false) -> some View {
        Text(value)
            .font(.system(size: fontSize, weight: isHeader ? .semibold : .regular))
            .foregroundStyle(Color.nuwaLabelPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, isHeader ? 8 : 7)
            .frame(minWidth: 90, maxWidth: .infinity, alignment: .leading)
    }

    private func rowBackground(_ index: Int) -> Color {
        index % 2 == 1 ? Color.primary.opacity(0.02) : .clear
    }
}

/// 带语言标题栏、一键复制状态反馈与横向滚动等宽代码区的围栏代码块卡片视图。
private struct CodeBlockView: View {
    let language: String
    let code: String
    let fontSize: Double
    let isStreaming: Bool
    let onCopy: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale
    @State private var copied = false

    var body: some View {
        let highlighted = isStreaming
            ? AttributedString(code)
            : CodeSyntaxHighlighter.highlight(code, language: language, dark: colorScheme == .dark)

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language.lowercased())
                    .font(NuwaFont.sized(12.5, weight: .medium, design: .monospaced, scale: fontScale))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    onCopy(code)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copied = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(NuwaFont.sized(11.5, weight: .medium, scale: fontScale))
                        Text(copied ? "已复制" : "复制")
                            .font(NuwaFont.sized(12.5, weight: .medium, scale: fontScale))
                    }
                    .foregroundStyle(copied ? .green : Color.nuwaLabelSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(NuwaTactileButtonStyle())
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(Color.nuwaCodeBannerFill)

            Divider()
                .opacity(0.5)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(highlighted)
                    .font(.system(size: fontSize, design: .monospaced))
                    .foregroundStyle(Color.nuwaLabelPrimary)
                    .lineSpacing(3.5)
                    .modifier(ConditionalTextSelection(enabled: !isStreaming))
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(12)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.nuwaCodeBlockFill)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.nuwaControlBorder, lineWidth: 0.9)
        )
        .padding(.vertical, 2)
        .nuwaOnChange(of: code) { _ in
            if copied { copied = false }
        }
    }
}

// MARK: - Lightweight In-Scroll Message Controls (Zero Glass Shader Overhead)

/// 消息多分支版本（如 `< 1/2 >`）左右切换与冗余分支清理胶囊控件（仅在分支数 `> 1` 时渲染，零毛玻璃着色器开销）。
struct BranchSwitcherView: View {
    let versionInfo: MessageVersionInfo
    var locale: AppLocale = .zhCN
    var onDeleteCurrentBranch: ((UUID) -> Void)? = nil
    var onPruneOtherBranches: ((UUID) -> Void)? = nil
    let onSelect: (UUID) -> Void

    @Environment(\.nuwaFontScale) private var fontScale
    @State private var pendingAction: PendingBranchAction?

    private enum PendingBranchAction: Identifiable {
        case current(UUID)
        case others(UUID)

        var id: String {
            switch self {
            case .current(let uid): return "cur-\(uid.uuidString)"
            case .others(let uid): return "oth-\(uid.uuidString)"
            }
        }
    }

    var body: some View {
        if versionInfo.count > 1 {
            let currentId = versionInfo.ids.indices.contains(versionInfo.index) ? versionInfo.ids[versionInfo.index] : nil
            let canManage = currentId != nil && (onDeleteCurrentBranch != nil || onPruneOtherBranches != nil)
            let isEn = locale == .enUS
            let otherCount = max(1, versionInfo.count - 1)

            HStack(spacing: 2) {
                Button {
                    if versionInfo.index > 0 {
                        onSelect(versionInfo.ids[versionInfo.index - 1])
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(NuwaFont.sized(11, weight: .semibold, scale: fontScale))
                        .foregroundStyle(versionInfo.index > 0 ? Color.nuwaLabelSecondary : Color.nuwaLabelTertiary.opacity(0.4))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.86))
                .disabled(versionInfo.index == 0)

                Text("\(versionInfo.index + 1)/\(versionInfo.count)")
                    .font(NuwaFont.badge(fontScale).monospacedDigit())
                    .foregroundStyle(Color.nuwaLabelSecondary)

                Button {
                    if versionInfo.index + 1 < versionInfo.count {
                        onSelect(versionInfo.ids[versionInfo.index + 1])
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(NuwaFont.sized(11, weight: .semibold, scale: fontScale))
                        .foregroundStyle(versionInfo.index + 1 < versionInfo.count ? Color.nuwaLabelSecondary : Color.nuwaLabelTertiary.opacity(0.4))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.86))
                .disabled(versionInfo.index + 1 >= versionInfo.count)

                if canManage, let cid = currentId {
                    Menu {
                        if onDeleteCurrentBranch != nil {
                            Button(role: .destructive) {
                                pendingAction = .current(cid)
                            } label: {
                                Label(
                                    isEn ? "Delete current branch" : "删除当前分支",
                                    systemImage: "trash"
                                )
                            }
                        }
                        if onPruneOtherBranches != nil {
                            Button {
                                pendingAction = .others(cid)
                            } label: {
                                Label(
                                    isEn ? "Keep only current (delete \(otherCount))" : "仅保留当前分支（删其余 \(otherCount) 条）",
                                    systemImage: "scissors"
                                )
                            }
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(NuwaFont.sized(11, weight: .medium, scale: fontScale))
                            .foregroundStyle(Color.nuwaLabelTertiary)
                            .frame(width: 24, height: 28)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(isEn ? "Manage branches" : "清理分支")
                }
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 28)
            .nuwaPillSurface()
            .alert(
                pendingAlertTitle(isEn: isEn),
                isPresented: Binding(
                    get: { pendingAction != nil },
                    set: { if !$0 { pendingAction = nil } }
                ),
                presenting: pendingAction
            ) { action in
                Button(isEn ? "Delete" : "确认删除", role: .destructive) {
                    pendingAction = nil
                    switch action {
                    case .current(let id): onDeleteCurrentBranch?(id)
                    case .others(let id): onPruneOtherBranches?(id)
                    }
                }
                Button(isEn ? "Cancel" : "取消", role: .cancel) {
                    pendingAction = nil
                }
            } message: { action in
                switch action {
                case .current:
                    Text(isEn
                         ? "This will permanently delete this message version and all following replies under it, then switch to an adjacent branch."
                         : "将永久删除该版本及其后续所有对话分支，并自动切换到相邻版本。此操作不可撤销。")
                case .others:
                    Text(isEn
                         ? "This will permanently delete the other \(otherCount) sibling branch(es) and their following replies while keeping the current branch."
                         : "将永久删除同级的其余 \(otherCount) 条分支及其后续对话，仅保留当前正在查看的分支。此操作不可撤销。")
                }
            }
        }
    }

    private func pendingAlertTitle(isEn: Bool) -> String {
        switch pendingAction {
        case .current: return isEn ? "Delete current branch?" : "删除当前分支？"
        case .others: return isEn ? "Keep only current branch?" : "仅保留当前分支？"
        case nil: return ""
        }
    }
}

/// Full-screen image preview overlay supporting tap-to-zoom, pinch-to-zoom,
/// smooth scrolling for super-tall / super-wide images, and reliable dismissal.
struct ImageLightboxOverlay: View {
    let image: UIImage
    var topSafeInset: CGFloat = 0
    var bottomSafeInset: CGFloat = 0
    let onDismiss: () -> Void

    @State private var isZoomed = false
    @State private var pinchScale: CGFloat = 1.0
    @State private var baseScale: CGFloat = 1.0

    private var imageAspect: CGFloat {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return 1.0 }
        return size.height / size.width
    }

    private var isTallImage: Bool { imageAspect > 1.6 }
    private var isWideImage: Bool { imageAspect < 1.0 / 1.6 }

    private func toggleZoom() {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            if isZoomed || baseScale > 1.05 {
                isZoomed = false
                baseScale = 1.0
                pinchScale = 1.0
            } else {
                isZoomed = true
                baseScale = 1.0
                pinchScale = 1.0
            }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let viewportW = max(1, proxy.size.width)
            let viewportH = max(1, proxy.size.height)
            let effectiveScale = max(1.0, min(4.0, baseScale * pinchScale))
            let showingZoomed = isZoomed || effectiveScale > 1.05

            ZStack {
                Color.black.opacity(0.94)
                    .ignoresSafeArea()
                    .onTapGesture { onDismiss() }

                if showingZoomed {
                    ScrollView(isTallImage && effectiveScale <= 1.05 ? .vertical : [.horizontal, .vertical], showsIndicators: true) {
                        let targetW: CGFloat = {
                            if isTallImage {
                                return viewportW * effectiveScale
                            } else if isWideImage {
                                return max(viewportW * 1.8, (viewportH - 120) / max(0.05, imageAspect)) * effectiveScale
                            } else {
                                return viewportW * max(1.8, effectiveScale)
                            }
                        }()
                        let targetH = max(1, targetW * imageAspect)
                        Image(uiImage: image)
                            .resizable()
                            .frame(width: targetW, height: targetH)
                            .padding(.top, 64)
                            .padding(.bottom, 84)
                            .frame(minWidth: viewportW, minHeight: viewportH, alignment: isTallImage ? .top : .center)
                            .contentShape(Rectangle())
                            .onTapGesture { toggleZoom() }
                    }
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                pinchScale = value
                            }
                            .onEnded { value in
                                let finalScale = baseScale * value
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                                    pinchScale = 1.0
                                    if finalScale < 0.85 {
                                        isZoomed = false
                                        baseScale = 1.0
                                    } else {
                                        baseScale = max(1.0, min(4.0, finalScale))
                                    }
                                }
                            }
                    )
                } else {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(effectiveScale)
                        .contentShape(Rectangle())
                        .onTapGesture { toggleZoom() }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 64)
                        .gesture(
                            MagnificationGesture()
                                .onChanged { value in
                                    pinchScale = max(1.0, value)
                                }
                                .onEnded { value in
                                    withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                                        pinchScale = 1.0
                                        if value > 1.15 {
                                            isZoomed = true
                                            baseScale = min(4.0, value)
                                        }
                                    }
                                }
                        )
                }

                VStack {
                    HStack {
                        Spacer()
                        Button(action: onDismiss) {
                            Image(systemName: "xmark")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 40)
                                .nuwaGlass(in: Circle(), interactive: true)
                                .contentShape(Circle())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.88))
                        .accessibilityIdentifier("nuwa.lightbox.closeButton")
                    }
                    .padding(.top, max(14, topSafeInset + 10))
                    .padding(.trailing, 18)

                    Spacer()

                    HStack(spacing: 12) {
                        Button(action: toggleZoom) {
                            Text(showingZoomed ? "适应屏幕" : "放大查看")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .nuwaGlass(in: Capsule(), interactive: true)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.94))
                        .accessibilityIdentifier("nuwa.lightbox.zoomButton")

                        Button(action: onDismiss) {
                            Text("关闭")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .nuwaGlass(in: Capsule(), interactive: true)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(NuwaTactileButtonStyle(pressedScale: 0.94))
                    }
                    .padding(.bottom, max(24, bottomSafeInset + 16))
                }
            }
        }
    }
}

/// Smooth 3-pulse paragraph highlight played after jumping from sidebar search (symmetric, zero layout shift).
struct SearchParagraphBlinkOverlay: View {
    let token: Int
    var cornerRadius: CGFloat = 10
    @Environment(\.colorScheme) private var colorScheme
    @State private var pulseOpacity: Double = 0

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.nuwaBrand.opacity((colorScheme == .dark ? 0.24 : 0.14) * pulseOpacity))
            .allowsHitTesting(false)
            .task(id: token) {
                guard token > 0 else {
                    pulseOpacity = 0
                    return
                }
                pulseOpacity = 0
                try? await Task.sleep(nanoseconds: 240_000_000)
                for _ in 0..<3 {
                    if Task.isCancelled { break }
                    withAnimation(.easeInOut(duration: 0.18)) {
                        pulseOpacity = 1
                    }
                    try? await Task.sleep(nanoseconds: 240_000_000)
                    if Task.isCancelled { break }
                    withAnimation(.easeInOut(duration: 0.21)) {
                        pulseOpacity = 0
                    }
                    try? await Task.sleep(nanoseconds: 215_000_000)
                }
                pulseOpacity = 0
            }
    }
}
