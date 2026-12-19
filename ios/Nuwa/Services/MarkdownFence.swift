import Foundation

/// 模块职责：解析 Markdown 围栏代码块（Fenced Code Block）的起始围栏、闭合围栏、单行围栏及大模型漏换行围栏恢复。
/// 调用链与依赖：上游由 `MarkdownMessageView` 的块级解析器逐行调用；纯字符串解析，无外部可变状态。
/// 核心约束：
/// 1. 遵循 CommonMark 围栏规则：至少 3 个连续 `` ` `` 或 `~`，且反引号围栏的 info string 不得包含反引号，闭合围栏字符数须 ≥ 起始围栏且尾部仅允许空白。
/// 2. `afterIntro` 仅在列表符号或冒号引导语后紧跟带合法语言名且后续存在匹配闭合围栏时才补回漏掉的换行，避免误切散文中的行内代码说明。
enum MarkdownFence {
    /// 围栏代码块元信息：围栏字符、长度、语言标识及可选的单行内联代码正文。
    struct Info {
        let char: Character
        let count: Int
        let language: String
        let singleLineCode: String?
    }

    /// 检测代码块起始围栏（如 ```lang、````lang、~~~lang）以及同起同闭的单行围栏（如 ```swift print("hi") ```）。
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

    /// 判断去首尾空白后的行是否为匹配 `char` 且连续长度不少于 `minCount` 的合法闭合围栏。
    static func isClosing(_ trimmed: String, char: Character, minCount: Int) -> Bool {
        guard trimmed.first == char else { return false }
        let run = trimmed.prefix { $0 == char }
        guard run.count >= minCount else { return false }
        return trimmed.dropFirst(run.count).trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// 恢复大模型输出中紧贴在列表标记（`-` / `*` / `•` / `>`）或中英文冒号后的漏换行代码块围栏。
    /// 仅当多行围栏后续行确实存在对应闭合围栏时才触发拆分，防止包含反引号讨论的普通段落吞噬下文。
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
