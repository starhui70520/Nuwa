/**
 * @fileoverview 纯本地零延迟记忆回溯的专有名词索引归一化与词边界匹配工具。
 *
 * 模块职责：
 * - 对查询文本与压缩块索引关键词（`CompactionSpan.keywords`）做统一的 NFKC + 小写 + 空白折叠归一化；
 * - 提供兼顾拉丁字母词边界（防止短英文词误命中长单词内部）与中文长专名连续子串匹配的 `includesIndexedTerm` 与 `matchIndexedTerms`。
 *
 * 调用链与依赖：
 * - 上游：`./compaction.ts`（`recallRelevantHistory` 检索本轮提问命中的已折叠历史轮次）；
 * - 下游：无外部依赖（纯字符串与正则计算）。
 *
 * 核心约束：
 * - 仅匹配长度 `>= 2` 且尚未出现在近期未压缩原文窗口（`tail`）中的关键词，避免重复召回已在活跃上下文中的信息。
 */

/** 与普通分词并行匹配完整索引词，保留长中文专名和多词英文名称。 */
export const normalizeRecallText = (text: string): string =>
  text.normalize('NFKC').trim().toLowerCase().replace(/\s+/gu, ' ')

const isWordChar = (ch: string | undefined) => Boolean(ch && /[a-z0-9_]/.test(ch))

/** 判断已归一化文本 `text` 中是否包含完整索引词 `term`（ASCII 字母数字首尾强制校验词边界）。 */
export const includesIndexedTerm = (text: string, term: string): boolean => {
  if (!term) {
    return false
  }
  for (let at = text.indexOf(term); at >= 0; at = text.indexOf(term, at + 1)) {
    if (isWordChar(term[0]) && isWordChar(text[at - 1])) {
      continue
    }
    if (isWordChar(term.at(-1)) && isWordChar(text[at + term.length])) {
      continue
    }
    return true
  }
  return false
}

/** 在用户提问 `query` 中检索命中但未在近期窗口 `tail` 出现的索引关键词集合。 */
export const matchIndexedTerms = (query: string, tail: string, keywords: ReadonlySet<string>) => {
  const normalized = normalizeRecallText(query)
  const hits = new Set<string>()
  for (const term of keywords) {
    if (
      term.length >= 2 &&
      term.length <= normalized.length &&
      includesIndexedTerm(normalized, term) &&
      !includesIndexedTerm(tail, term)
    ) {
      hits.add(term)
    }
  }
  return hits
}
