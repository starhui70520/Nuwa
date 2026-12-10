import SwiftUI
import UIKit

// MARK: - Cached Rich Markdown Parser (Bulletproof Code Blocks, Inline Code Bubbles, Zero Scroll Jank)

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
    let kind: Kind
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

    static func parse(_ rawInput: String, isStreaming: Bool, darkMode: Bool) -> [MarkdownBlock] {
        let prefix = darkMode ? "D" : "L"
        if isStreaming {
            return parseStreaming(rawInput, darkMode: darkMode)
        }
        let key = compactKey(prefix: prefix, text: rawInput)
        if let hit = cache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = parseBlocks(rawInput, isStreaming: false, darkMode: darkMode, startId: 0).blocks
        cache.setObject(CachedMarkdownBlocks(parsed), forKey: key, cost: max(256, rawInput.utf8.count * 10))
        return parsed
    }

    private static func parseStreaming(_ rawInput: String, darkMode: Bool) -> [MarkdownBlock] {
        let normalized = rawInput.contains("\r")
            ? rawInput.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            : rawInput

        streamPrefixLock.lock()
        let matchedIndex = streamPrefixSlots.firstIndex { slot in
            slot.darkMode == darkMode
                && normalized.utf8.count >= slot.prefixUTF8Count
                && normalized.hasPrefix(slot.prefix)
        }
        let matchedSlot = matchedIndex.map { streamPrefixSlots[$0] }
        streamPrefixLock.unlock()

        if let slot = matchedSlot {
            let splitIdx = normalized.utf8.index(normalized.utf8.startIndex, offsetBy: slot.prefixUTF8Count)
            let tail = String(normalized[splitIdx...])
            let tailParsed = parseBlocks(tail, isStreaming: true, darkMode: darkMode, startId: slot.blocks.count)
            var combined = slot.blocks
            combined.reserveCapacity(slot.blocks.count + tailParsed.blocks.count)
            combined.append(contentsOf: tailParsed.blocks)

            if tailParsed.checkpointBlockCount > 0 && tailParsed.checkpointUTF8Offset > 0 {
                let advanceIdx = tail.utf8.index(tail.utf8.startIndex, offsetBy: tailParsed.checkpointUTF8Offset)
                let newPrefix = slot.prefix + String(tail[..<advanceIdx])
                let totalFrozenCount = slot.blocks.count + tailParsed.checkpointBlockCount
                let updatedEntry = StreamingPrefixEntry(
                    darkMode: darkMode,
                    prefixUTF8Count: newPrefix.utf8.count,
                    prefix: newPrefix,
                    blocks: Array(combined.prefix(totalFrozenCount))
                )
                storeStreamingSlot(updatedEntry, replacingPrefix: slot.prefix)
            }
            return combined
        }

        let fullParsed = parseBlocks(normalized, isStreaming: true, darkMode: darkMode, startId: 0)
        if fullParsed.checkpointBlockCount > 0 && fullParsed.checkpointUTF8Offset > 0 {
            let splitIdx = normalized.utf8.index(normalized.utf8.startIndex, offsetBy: fullParsed.checkpointUTF8Offset)
            let frozenPrefix = String(normalized[..<splitIdx])
            let entry = StreamingPrefixEntry(
                darkMode: darkMode,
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
           let idx = streamPrefixSlots.firstIndex(where: { $0.darkMode == entry.darkMode && $0.prefix == replacingPrefix }) {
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

    static func inlineAttributed(_ rawInput: String, cacheable: Bool = true, darkMode: Bool = false) -> AttributedString {
        let raw = cleanCitationTags(rawInput)
        // Fast path: plain text with zero Markdown/LaTeX/link characters bypasses cmark + inlineCache entirely.
        if !mayContainInlineMarkdown(raw) {
            return AttributedString(raw)
        }
        let key = compactKey(prefix: darkMode ? "D" : "L", text: raw)
        if let cached = inlineCache.object(forKey: key) { return cached.value }

        let styled: AttributedString
        if raw.contains("\\(") || raw.contains("$") {
            styled = parseInlineWithLatex(raw, darkMode: darkMode)
        } else {
            let parsed = (try? AttributedString(markdown: raw, options: inlineOptions)) ?? AttributedString(raw)
            styled = styleInlineCodeRuns(parsed)
        }

        if cacheable {
            inlineCache.setObject(CachedInlineMarkdown(styled), forKey: key, cost: max(128, raw.utf8.count * 8))
        }
        return styled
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
            result.append(styleInlineCodeRuns(parsed))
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

    private static func findClosingParenMath(in chars: [Character], from start: Int) -> Int? {
        var j = start
        while j + 1 < chars.count {
            if chars[j] == "\\" && chars[j + 1] == ")" {
                return j > start ? j : nil
            }
            j += 1
        }
        return nil
    }

    private static func findClosingDollarMath(in chars: [Character], from start: Int) -> Int? {
        guard start < chars.count, chars[start] != " " && chars[start] != "\t" && chars[start] != "\n" else {
            return nil
        }
        var j = start
        while j < chars.count {
            if chars[j] == "\n" { return nil }
            if chars[j] == "\\" {
                j += 2
                continue
            }
            if chars[j] == "$" {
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

    /// Styles inline `code` runs as distinct rounded-feeling highlight pills (matching theme.css inline-code bubble).
    private static func styleInlineCodeRuns(_ source: AttributedString) -> AttributedString {
        var hasCode = false
        for run in source.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                hasCode = true
                break
            }
        }
        guard hasCode else { return source }

        var result = AttributedString()
        for run in source.runs {
            var segment = AttributedString(source[run.range])
            if run.inlinePresentationIntent?.contains(.code) == true {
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

    private static func cleanCitationTags(_ input: String) -> String {
        guard let regex = citationRegex, input.contains("[citation:") else {
            return input
        }
        let range = NSRange(input.startIndex..., in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: " [$1]")
    }

    private struct FenceInfo {
        let char: Character
        let count: Int
        let language: String
        let singleLineCode: String?
    }

    /// Detects opening code fences: ```lang, ````lang, ~~~lang, as well as single-line ```lang code ```.
    private static func parseOpeningFence(_ trimmed: String) -> FenceInfo? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let fencePrefix = trimmed.prefix { $0 == first }
        guard fencePrefix.count >= 3 else { return nil }
        let rest = String(trimmed.dropFirst(fencePrefix.count))
        let closingFence = String(repeating: first, count: fencePrefix.count)

        // Single-line fenced block e.g. ```swift print("hi") ```
        if rest.hasSuffix(closingFence), rest.count > closingFence.count {
            let inner = String(rest.dropLast(closingFence.count)).trimmingCharacters(in: .whitespaces)
            if !inner.isEmpty {
                let parts = inner.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
                if parts.count == 2 && parts[0].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "#" || $0 == "-" || $0 == "_" }) {
                    return FenceInfo(char: first, count: fencePrefix.count, language: String(parts[0]), singleLineCode: String(parts[1]))
                }
                return FenceInfo(char: first, count: fencePrefix.count, language: "", singleLineCode: inner)
            }
        }

        // Standard multi-line opening fence: info string cannot contain backticks for backtick fences
        if first == "`" && rest.contains("`") {
            return nil
        }
        let info = rest.trimmingCharacters(in: .whitespaces)
        let lang = info.split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        return FenceInfo(char: first, count: fencePrefix.count, language: lang, singleLineCode: nil)
    }

    private static func isClosingFence(_ trimmed: String, char: Character, minCount: Int) -> Bool {
        guard trimmed.first == char else { return false }
        let run = trimmed.prefix { $0 == char }
        guard run.count >= minCount else { return false }
        return trimmed.dropFirst(run.count).trimmingCharacters(in: .whitespaces).isEmpty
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
                result.append(MarkdownBlock(
                    id: nextId,
                    signature: hash64(joined, seed: 0x200),
                    kind: .paragraph(attributed: inlineAttributed(joined, cacheable: canCache, darkMode: darkMode))
                ))
                nextId += 1
            }
            paraBuf.removeAll(keepingCapacity: true)
        }

        func consumeCodeBlock(fence: FenceInfo, startLine: Int) -> Int {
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
                if isClosingFence(candidate, char: fence.char, minCount: fence.count) {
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
            if let fence = parseOpeningFence(trimmed) {
                flushParagraph()
                idx = consumeCodeBlock(fence: fence, startLine: idx)
                continue
            }

            // 2. Mid-line opening fence without preceding newline (e.g. "示例代码：```python")
            if let fenceRange = trimmed.range(of: "```"),
               fenceRange.lowerBound > trimmed.startIndex {
                let before = String(trimmed[..<fenceRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                let after = String(trimmed[fenceRange.lowerBound...])
                if let fence = parseOpeningFence(after) {
                    if !before.isEmpty && before != "-" && before != "*" && before != "•" && before != ">" {
                        paraBuf.append(before)
                    }
                    flushParagraph()
                    idx = consumeCodeBlock(fence: fence, startLine: idx)
                    continue
                }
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
                let parsedHeaders = headers.map { inlineAttributed($0, cacheable: canCacheCells, darkMode: darkMode) }
                let parsedRows = rows.map { row in
                    row.map { inlineAttributed($0, cacheable: canCacheCells, darkMode: darkMode) }
                }
                result.append(MarkdownBlock(
                    id: nextId,
                    signature: tableSignature(headers: headers, rows: rows),
                    kind: .table(headers: parsedHeaders, rows: parsedRows)
                ))
                nextId += 1
                continue
            }

            if trimmed.isEmpty {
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
                    result.append(MarkdownBlock(
                        id: nextId,
                        signature: hash64(content, seed: 0x100 &+ UInt64(level)),
                        kind: .heading(level: level, attributed: inlineAttributed(content, cacheable: canCache, darkMode: darkMode))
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
                result.append(MarkdownBlock(
                    id: nextId,
                    signature: hash64(joinedQuote, seed: 0x400),
                    kind: .blockquote(attributed: inlineAttributed(joinedQuote, cacheable: canCache, darkMode: darkMode))
                ))
                nextId += 1
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushParagraph()
                let content = String(trimmed.dropFirst(2))
                let canCache = !isStreaming || (idx + 1 < lines.count)
                result.append(MarkdownBlock(
                    id: nextId,
                    signature: hash64(content, seed: 0x301),
                    kind: .listItem(marker: "•", attributed: inlineAttributed(content, cacheable: canCache, darkMode: darkMode))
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
                result.append(MarkdownBlock(
                    id: nextId,
                    signature: hash64(content, seed: hash64(marker, seed: 0x302)),
                    kind: .listItem(marker: marker, attributed: inlineAttributed(content, cacheable: canCache, darkMode: darkMode))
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

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

// MARK: - Lightweight Cached Syntax Highlighter for Code Bubbles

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

struct MarkdownMessageView: View, Equatable {
    static func purgeRenderCaches() {
        MarkdownParseCache.cache.removeAllObjects()
        MarkdownParseCache.inlineCache.removeAllObjects()
        MarkdownParseCache.purgeStreamingPrefixCache()
        CodeSyntaxHighlighter.purgeCache()
    }

    let text: String
    let citations: [TextCitation]
    let fontSize: Double
    let isStreaming: Bool
    let onCopyCode: (String) -> Void

    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.nuwaFontScale) private var fontScale

    static func == (lhs: MarkdownMessageView, rhs: MarkdownMessageView) -> Bool {
        lhs.text == rhs.text && lhs.fontSize == rhs.fontSize && lhs.citations == rhs.citations
            && lhs.isStreaming == rhs.isStreaming
    }

    init(text: String, citations: [TextCitation] = [], fontSize: Double, isStreaming: Bool = false, onCopyCode: @escaping (String) -> Void) {
        self.text = text
        self.citations = citations
        self.fontSize = fontSize
        self.isStreaming = isStreaming
        self.onCopyCode = onCopyCode
    }

    var body: some View {
        let darkMode = colorScheme == .dark
        let blocks = MarkdownParseCache.parse(text, isStreaming: isStreaming, darkMode: darkMode)
        let lastBlockId = blocks.last?.id
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { block in
                MarkdownBlockRowView(
                    block: block,
                    fontSize: fontSize,
                    darkMode: darkMode,
                    blockIsLiveTail: isStreaming && block.id == lastBlockId,
                    selectionEnabled: !isStreaming,
                    onCopyCode: onCopyCode
                )
                .equatable()
            }

            if !citations.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(citations.prefix(8).enumerated()), id: \.offset) { idx, cite in
                            Button {
                                if let url = URL(string: cite.url) {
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

private struct MarkdownBlockRowView: View, Equatable {
    let block: MarkdownBlock
    let fontSize: Double
    let darkMode: Bool
    let blockIsLiveTail: Bool
    let selectionEnabled: Bool
    let onCopyCode: (String) -> Void

    static func == (lhs: MarkdownBlockRowView, rhs: MarkdownBlockRowView) -> Bool {
        lhs.block.id == rhs.block.id
            && lhs.block.signature == rhs.block.signature
            && lhs.fontSize == rhs.fontSize
            && lhs.darkMode == rhs.darkMode
            && lhs.blockIsLiveTail == rhs.blockIsLiveTail
            && lhs.selectionEnabled == rhs.selectionEnabled
    }

    var body: some View {
        switch block.kind {
        case .heading(let level, let attributed):
            let size: CGFloat = level == 1 ? fontSize * 1.5 : (level == 2 ? fontSize * 1.375 : (level == 3 ? fontSize * 1.25 : fontSize))
            StreamingFadeTextView(
                attributed: attributed,
                signature: block.signature,
                baseColor: Color.nuwaLabelPrimary,
                isLiveTail: blockIsLiveTail
            )
            .font(.system(size: size, weight: level <= 3 ? .bold : .semibold))
            .foregroundStyle(Color.nuwaLabelPrimary)
            .padding(.top, 4)
            .modifier(ConditionalTextSelection(enabled: selectionEnabled))

        case .paragraph(let attributed):
            StreamingFadeTextView(
                attributed: attributed,
                signature: block.signature,
                baseColor: Color.nuwaLabelPrimary,
                isLiveTail: blockIsLiveTail
            )
            .font(.system(size: fontSize))
            .foregroundStyle(Color.nuwaLabelPrimary)
            .lineSpacing(max(4, fontSize * 0.375))
            .modifier(ConditionalTextSelection(enabled: selectionEnabled))
            .fixedSize(horizontal: false, vertical: true)

        case .listItem(let marker, let attributed):
            HStack(alignment: .top, spacing: 8) {
                Text(marker)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(Color.nuwaLabelSecondary)
                    .frame(minWidth: 16, alignment: .trailing)
                StreamingFadeTextView(
                    attributed: attributed,
                    signature: block.signature,
                    baseColor: Color.nuwaLabelPrimary,
                    isLiveTail: blockIsLiveTail
                )
                .font(.system(size: fontSize))
                .foregroundStyle(Color.nuwaLabelPrimary)
                .lineSpacing(max(4, fontSize * 0.375))
                .modifier(ConditionalTextSelection(enabled: selectionEnabled))
                .fixedSize(horizontal: false, vertical: true)
            }

        case .blockquote(let attributed):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.nuwaBrand.opacity(0.6))
                    .frame(width: 3)
                StreamingFadeTextView(
                    attributed: attributed,
                    signature: block.signature,
                    baseColor: Color.nuwaLabelSecondary,
                    isLiveTail: blockIsLiveTail
                )
                .font(.system(size: fontSize * 0.9375))
                .foregroundStyle(Color.nuwaLabelSecondary)
                .lineSpacing(max(3, fontSize * 0.25))
                .modifier(ConditionalTextSelection(enabled: selectionEnabled))
                .fixedSize(horizontal: false, vertical: true)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)

        case .code(let language, let code):
            CodeBlockView(language: language, code: code, fontSize: fontSize * 0.8125, isStreaming: blockIsLiveTail, onCopy: onCopyCode)

        case .math(let formula):
            LatexRendererView(formula: formula, baseFontSize: fontSize, isStreaming: blockIsLiveTail)

        case .table(let headers, let rows):
            MarkdownTableView(headers: headers, rows: rows, fontSize: fontSize * 0.9375)

        case .divider:
            Divider()
                .padding(.vertical, 4)
        }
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

struct BranchSwitcherView: View {
    let versionInfo: MessageVersionInfo
    let onSelect: (UUID) -> Void

    @Environment(\.nuwaFontScale) private var fontScale

    var body: some View {
        if versionInfo.count > 1 {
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
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 28)
            .nuwaPillSurface()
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
