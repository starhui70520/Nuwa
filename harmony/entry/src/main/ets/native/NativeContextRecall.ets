/**
 * 模块职责：基于轻量级本地 TF-IDF + 压缩跨度实体关键词匹配，从已被压缩摘要替代的早期对话轮次中按需召回高相关原文切片（Context Recall）。
 * 调用链与依赖：上游由 `NativeContextCompaction.ets`（`recallNativeRelevantHistory`）及聊天上下文组装模块调用；下游仅依赖 `NativeConversation.ets` 与 `NativeContextCompaction.ets` 的纯数据类型。
 * 核心约束：
 * 1. 零网络开销与确定性：完全在本地完成分词（索引关键词、引号短语、ASCII 词元、中文 2/3-gram）与文档频率（DF）过滤，单次最多采样查询首尾 800 字符、提取 96 个词项。
 * 2. 防重复注入：自动排除未压缩尾部轮次中已出现的关键词或尾部回复 `recalledMemory` 已召回过的轮次编号，最多召回得分超过阈值的 Top-2 轮次并聚焦裁剪至每端 700 字符以内。
 */
import type { NativeConversationMessage } from './NativeConversation';
import type { NativeContextRound, NativeResolvedCompaction, NativeRecalledMemoryResult } from './NativeContextCompaction';

interface CoveredRecallEntry {
  roundNumber: number;
  spanTitle: string;
  userText: string;
  replyText: string;
  docLower: string;
}

interface WeightedRecallTerm {
  lower: string;
  weight: number;
}

interface ScoredRecallEntry {
  entry: CoveredRecallEntry;
  score: number;
}

const MAX_RECALL_QUERY_SAMPLE_CHARS: number = 800;
const MAX_RECALL_TERMS: number = 96;

const RECALL_INTENT_REGEX: RegExp =
  /记得|记不记得|来着|当初|之前|最早|上次|那次|那块|那半张|那个|刻着|写着|发誓|答应|说过|原话|临终|临走|叫什么|具体|背错|暗号|押的|真名|付出|失去|记得吗/;

const ASCII_TERM_REGEX: RegExp = /[A-Za-z0-9][A-Za-z0-9._-]{1,}/g;
const QUOTED_TERM_REGEX: RegExp = /[「『“"]([^「『“"」』”]{2,12})[」』”"]/g;
const CJK_SEGMENT_REGEX: RegExp = /[\u4e00-\u9fff]{2,}/g;

const RECALL_STOP_WORDS: Set<string> = new Set<string>([
  '我们', '你们', '他们', '她们', '自己', '这个', '那个', '一个', '什么', '怎么', '为什么', '可以', '已经',
  '还是', '但是', '因为', '所以', '如果', '然后', '现在', '觉得', '知道', '看着', '抬头', '低声', '问道',
  '笑着', '摇头', '点头', '时候', '地方', '东西', '一下', '一点', '有些', '有点', '好像', '刚才', '其实',
  '不是', '没有', '不会', '不能', '应该', '可能', '这么', '那么', '这里', '那里', '出来', '进去', '这样',
  '那样', '大家', '需要', '一定', '非常', '比较', '接着', '继续', '开始', '之后', '以前', '记得', '来着',
]);

/**
 * 提取助手消息中真正属于最终回答的正文片段（跳过 `toolTimeline.answerOffset` 之前的工具调用前置输出）。
 */
export function assistantContextText(message: NativeConversationMessage): string {
  const offset = message.toolTimeline?.answerOffset ?? 0;
  return offset > 0 && offset <= message.content.length ? message.content.slice(offset) : message.content;
}

function sampleQueryForRecall(text: string): string {
  if (text.length <= MAX_RECALL_QUERY_SAMPLE_CHARS) return text;
  const headCount = 500;
  const tailCount = MAX_RECALL_QUERY_SAMPLE_CHARS - headCount;
  return `${text.slice(0, headCount)}\n${text.slice(text.length - tailCount)}`;
}

function recallKey(value: string): string {
  return value.trim().toLowerCase().replace(/\s+/g, ' ');
}

function matchesIndexTerm(sample: string, keyword: string): boolean {
  let cursor = 0;
  while (cursor < sample.length) {
    const at = sample.indexOf(keyword, cursor);
    if (at < 0) return false;
    const after = at + keyword.length;
    const partialLeft = /[a-z0-9_]/.test(keyword.charAt(0)) && /[a-z0-9_]/.test(sample.charAt(at - 1));
    const partialRight = /[a-z0-9_]/.test(keyword.charAt(keyword.length - 1)) && /[a-z0-9_]/.test(sample.charAt(after));
    if (!partialLeft && !partialRight) return true;
    cursor = at + 1;
  }
  return false;
}

function extractRecallTerms(rawText: string, indexTerms: string[]): string[] {
  const text = sampleQueryForRecall(rawText);
  const seen = new Set<string>();
  const ordered: string[] = [];
  const insert = (term: string): void => {
    if (ordered.length >= MAX_RECALL_TERMS) return;
    if (!seen.has(term)) {
      seen.add(term);
      ordered.push(term);
    }
  };

  for (const indexed of indexTerms) insert(indexed);
  QUOTED_TERM_REGEX.lastIndex = 0;
  let quoted = QUOTED_TERM_REGEX.exec(text);
  while (quoted !== null && ordered.length < MAX_RECALL_TERMS) {
    const phrase = (quoted[1] ?? '').trim();
    if (phrase && !RECALL_STOP_WORDS.has(phrase)) {
      insert(phrase);
    }
    quoted = QUOTED_TERM_REGEX.exec(text);
  }

  ASCII_TERM_REGEX.lastIndex = 0;
  let ascii = ASCII_TERM_REGEX.exec(text);
  while (ascii !== null && ordered.length < MAX_RECALL_TERMS) {
    insert(ascii[0].toLowerCase());
    ascii = ASCII_TERM_REGEX.exec(text);
  }

  CJK_SEGMENT_REGEX.lastIndex = 0;
  let cjk = CJK_SEGMENT_REGEX.exec(text);
  while (cjk !== null && ordered.length < MAX_RECALL_TERMS) {
    const seg = cjk[0];
    const lengths: number[] = [3, 2];
    for (const n of lengths) {
      if (seg.length < n) continue;
      for (let i = 0; i <= seg.length - n; i++) {
        if (ordered.length >= MAX_RECALL_TERMS) break;
        const gram = seg.slice(i, i + n);
        if (!RECALL_STOP_WORDS.has(gram)) {
          insert(gram);
        }
      }
    }
    cjk = CJK_SEGMENT_REGEX.exec(text);
  }

  return ordered;
}

function cropAroundHit(text: string, lowerTerms: string[], maxLen: number): string {
  if (text.length <= maxLen) return text;
  const lower = text.toLowerCase();
  let earliestHit = -1;
  for (const term of lowerTerms) {
    const pos = lower.indexOf(term);
    if (pos >= 0 && (earliestHit === -1 || pos < earliestHit)) {
      earliestHit = pos;
    }
  }
  if (earliestHit <= Math.floor(maxLen / 2)) {
    return text.slice(0, maxLen);
  }
  const start = Math.min(text.length - maxLen, Math.max(0, earliestHit - Math.floor(maxLen / 3)));
  return (start > 0 ? '…' : '') + text.slice(start, start + maxLen);
}

function extractFocusedSnippet(text: string, terms: string[], maxLen: number = 700): string {
  const trimmed = text.trim();
  if (trimmed.length <= maxLen) return trimmed;
  const lowerTerms = terms.map((t: string): string => t.toLowerCase());
  const paras = trimmed.split(/\r?\n+/).filter((p: string): boolean => p.length > 0);
  if (paras.length <= 1) return cropAroundHit(trimmed, lowerTerms, maxLen);
  let bestIdx = paras.length - 1;
  let bestHits = -1;
  for (let i = 0; i < paras.length; i++) {
    const lower = paras[i].toLowerCase();
    let hits = 0;
    for (const term of lowerTerms) {
      if (lower.indexOf(term) >= 0) hits += 1;
    }
    if (hits >= bestHits) {
      bestHits = hits;
      bestIdx = i;
    }
  }
  const start = Math.max(0, bestIdx - 1);
  const end = Math.min(paras.length, bestIdx + 2);
  return cropAroundHit(paras.slice(start, end).join('\n'), lowerTerms, maxLen);
}

/**
 * 在已被生效压缩跨度覆盖的历史轮次集合中，针对用户当前查询执行关键词边界匹配与 IDF 加权检索，返回 `<recalled_memory>` 原文切片块（无显著命中时返回 `null`）。
 */
export function recallCoveredNativeRounds(trimmedQuery: string, rounds: NativeContextRound[],
  active: NativeResolvedCompaction[]): NativeRecalledMemoryResult | null {
  const covered: CoveredRecallEntry[] = [];
  const coveredIndexes = new Set<number>();
  const allKeywords = new Set<string>();

  for (const item of active) {
    for (const kw of item.span.keywords ?? []) {
      const normalized = recallKey(kw);
      if (normalized.length >= 2 && normalized.length <= 80 && !RECALL_STOP_WORDS.has(normalized)) {
        allKeywords.add(normalized);
      }
    }
    for (let i = item.startRoundIndex; i <= item.endRoundIndex && i < rounds.length; i++) {
      coveredIndexes.add(i);
      const userText = rounds[i].question.content.trim();
      const replyText = assistantContextText(rounds[i].reply).trim();
      covered.push({
        roundNumber: i + 1,
        spanTitle: item.span.title,
        userText: userText,
        replyText: replyText,
        docLower: recallKey(userText + '\n' + replyText),
      });
    }
  }
  if (covered.length === 0) return null;

  const tailParts: string[] = [];
  const alreadyRecalledInTail = new Set<number>();
  for (let i = 0; i < rounds.length; i++) {
    if (!coveredIndexes.has(i)) {
      tailParts.push(rounds[i].question.content);
      tailParts.push(assistantContextText(rounds[i].reply));
      const rec = rounds[i].reply.recalledMemory;
      if (rec && rec.blockText && rec.blockText.length > 0) {
        for (const num of rec.roundNumbers) {
          alreadyRecalledInTail.add(num);
        }
      }
    }
  }
  const tailLower = recallKey(tailParts.join('\n'));
  const sample = recallKey(sampleQueryForRecall(trimmedQuery));
  const indexTerms: string[] = [];
  for (const keyword of allKeywords) {
    if (matchesIndexTerm(sample, keyword) && !matchesIndexTerm(tailLower, keyword)) indexTerms.push(keyword);
  }
  if (!indexTerms.length && !RECALL_INTENT_REGEX.test(trimmedQuery)) return null;
  indexTerms.sort((a: string, b: string): number => b.length - a.length);
  const queryTerms = extractRecallTerms(trimmedQuery, indexTerms);
  if (!queryTerms.length) return null;

  const totalCovered = covered.length;
  const maxDf = Math.max(3, Math.floor(totalCovered * 0.12));
  const usefulTerms: WeightedRecallTerm[] = [];
  const exactTerms = new Set<string>(indexTerms);
  const threshold = totalCovered >= 30 ? 8.0 : 4.2;

  for (const term of queryTerms) {
    const lower = term.toLowerCase();
    let df = 0;
    for (const entry of covered) {
      if (entry.docLower.indexOf(lower) >= 0) df += 1;
    }
    if (df > 0 && (df <= maxDf || exactTerms.has(lower))) {
      const idf = Math.log((totalCovered + 1) / (df + 0.5)) + 0.5;
      const lengthBoost = term.length >= 3 ? 1.5 : 1.0;
      const indexBoost = allKeywords.has(lower) ? 1.6 : 1.0;
      const tailPenalty = tailLower.indexOf(lower) >= 0 ? 0.35 : 1.0;
      const score = idf * lengthBoost * indexBoost * tailPenalty;
      usefulTerms.push({ lower: lower, weight: exactTerms.has(lower) ? Math.max(threshold, score) : score });
    }
  }
  if (usefulTerms.length === 0) return null;

  const scored: ScoredRecallEntry[] = [];
  for (const entry of covered) {
    if (alreadyRecalledInTail.has(entry.roundNumber)) continue;
    let score = 0;
    for (const t of usefulTerms) {
      if (exactTerms.has(t.lower) ? matchesIndexTerm(entry.docLower, t.lower) : entry.docLower.includes(t.lower)) {
        score += t.weight;
      }
    }
    if (score > 0) {
      scored.push({ entry: entry, score: score });
    }
  }

  scored.sort((a: ScoredRecallEntry, b: ScoredRecallEntry): number => b.score - a.score);
  const top: CoveredRecallEntry[] = scored
    .filter((s: ScoredRecallEntry): boolean => s.score >= threshold)
    .slice(0, 2)
    .map((s: ScoredRecallEntry): CoveredRecallEntry => s.entry)
    .sort((a: CoveredRecallEntry, b: CoveredRecallEntry): number => a.roundNumber - b.roundNumber);

  if (top.length === 0) return null;

  const snippets: string[] = top.map((entry: CoveredRecallEntry): string =>
    `[第 ${entry.roundNumber} 轮原始片段 · ${entry.spanTitle}]\n` +
    `用户：${extractFocusedSnippet(entry.userText, queryTerms)}\n` +
    `助手：${extractFocusedSnippet(entry.replyText, queryTerms)}`
  );

  const uniqueTitles: string[] = [];
  const seenTitles = new Set<string>();
  for (const entry of top) {
    if (!seenTitles.has(entry.spanTitle)) {
      seenTitles.add(entry.spanTitle);
      uniqueTitles.push(entry.spanTitle);
    }
  }

  const blockText =
    '<recalled_memory note="以下仅是较早时间点的历史原文切片，仅供核对具体细节；人物当前关系与场景状态请严格以近期对话为准">\n' +
    `${snippets.join('\n\n')}\n` +
    '</recalled_memory>';

  return {
    blockText: blockText,
    roundNumbers: top.map((e: CoveredRecallEntry): number => e.roundNumber),
    spanTitles: uniqueTitles,
  };
}
