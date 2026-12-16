import Foundation

enum MarkdownFence {
    struct Info {
        let char: Character
        let count: Int
        let language: String
        let singleLineCode: String?
    }

    /// Detects opening code fences: ```lang, ````lang, ~~~lang, as well as single-line ```lang code ```.
    static func opening(_ trimmed: String) -> Info? {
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
                    return Info(char: first, count: fencePrefix.count, language: String(parts[0]), singleLineCode: String(parts[1]))
                }
                return Info(char: first, count: fencePrefix.count, language: "", singleLineCode: inner)
            }
        }

        // Standard multi-line opening fence: info string cannot contain backticks for backtick fences
        if first == "`" && rest.contains("`") {
            return nil
        }
        let info = rest.trimmingCharacters(in: .whitespaces)
        let lang = info.split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        return Info(char: first, count: fencePrefix.count, language: lang, singleLineCode: nil)
    }

    static func isClosing(_ trimmed: String, char: Character, minCount: Int) -> Bool {
        guard trimmed.first == char else { return false }
        let run = trimmed.prefix { $0 == char }
        guard run.count >= minCount else { return false }
        return trimmed.dropFirst(run.count).trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Recover an omitted line break only for an explicit introduction and a complete fence.
    /// Prose discussing a delimiter must leave subsequent paragraphs available to Markdown.
    static func afterIntro(
        _ trimmed: String, lines: [String], index: Int
    ) -> (prefix: String, fence: Info)? {
        guard let mark = trimmed.range(of: "```"), mark.lowerBound > trimmed.startIndex else { return nil }
        let before = String(trimmed[..<mark.lowerBound]).trimmingCharacters(in: .whitespaces)
        let marker = ["-", "*", "•", ">"].contains(before)
        guard marker || before.hasSuffix("：") || before.hasSuffix(":") else { return nil }
        let after = String(trimmed[mark.lowerBound...])
        guard let fence = opening(after) else { return nil }
        if fence.singleLineCode == nil {
            let info = after.dropFirst(fence.count).trimmingCharacters(in: .whitespaces)
            guard info == fence.language, info.allSatisfy({
                $0.isASCII && ($0.isLetter || $0.isNumber || "+#-_.".contains($0))
            }), lines.dropFirst(index + 1).contains(where: {
                isClosing($0.trimmingCharacters(in: .whitespaces), char: fence.char, minCount: fence.count)
            }) else { return nil }
        }
        return (marker ? "" : before, fence)
    }
}
