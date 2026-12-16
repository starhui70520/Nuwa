import { util } from '@kit.ArkTS';
import { extractNativeWordXmlPlainText } from './NativeBackupZip';
import { nativeArchivedReplyTemplate } from './NativeChatBackup';
import { NativeAttachment } from './NativeChatAttachments';
import { NativeChatClient, NativeChatConfig, NativeChatMessage, NativeModelError } from './NativeChatClient';
import {
  copyCompactionSpan,
  NativeCompactionSpan,
  NativeConversation,
  NativeConversationMessage,
  updateConversationCompactions,
  visibleMessages,
} from './NativeConversation';
import { NativeLocale } from './NativeLocation';

export { extractNativeWordXmlPlainText };

export type NativeConversationScene = 'creative' | 'general';

export interface NativeContextRound {
  roundNumber: number;
  question: NativeConversationMessage;
  reply: NativeConversationMessage;
}

export interface NativeResolvedCompaction {
  span: NativeCompactionSpan;
  startRoundIndex: number;
  endRoundIndex: number;
}

export interface NativeProjectedContextItem {
  kind: 'compaction' | 'round';
  span?: NativeCompactionSpan;
  carriedFiles?: NativeAttachment[];
  round?: NativeContextRound;
}

export interface NativeCompactionTarget {
  rounds: NativeContextRound[];
  startMessageId: string;
  endMessageId: string;
  startRoundNumber: number;
  endRoundNumber: number;
  scene: NativeConversationScene;
  title: string;
  originalTokensEstimate: number;
  previousSummaries: NativeCompactionSpan[];
  strippedPreviousSummaries?: boolean;
}

export interface NativeContextStats {
  totalRounds: number;
  activeCompactions: NativeResolvedCompaction[];
  disabledCompactions: NativeResolvedCompaction[];
  compactedRounds: number;
  uncompactedCount: number;
  uncompactedTokens: number;
  effectiveTokens: number;
  estimatedProjectedTokens: number;
  latestRequestInputTokens?: number;
  latestRequestPredatesCompaction?: boolean;
  retainedTailRounds: number;
  uncoveredGapRounds: number;
  pressure: number;
  canManualCompact: boolean;
  shouldAutoCompact: boolean;
}

export interface NativeRecalledMemoryResult {
  blockText: string;
  roundNumbers: number[];
  spanTitles: string[];
}

export interface NativeCompactionProgress {
  done: number;
  total: number;
}

export type NativeCompactionOutcomeStatus = 'success' | 'partial' | 'empty' | 'busy' | 'aborted' | 'failed';

export interface NativeCompactionOutcome {
  status: NativeCompactionOutcomeStatus;
  succeeded: number;
  failed: number;
  total: number;
  errorCode?: number;
  failureReason?: NativeCompactionFailure;
}

export type NativeCompactionFailure = 'truncated' | 'incomplete' | 'invalid' | 'no_savings' | 'changed' | 'failed';

export interface NativeCompactionBlockResult {
  start: number;
  end: number;
  original: number;
  summary: number;
  result: NativeCompactionFailure | 'accepted' | 'aborted' | 'skipped';
}

class NativeCompactionRejection extends Error {
  readonly reason: NativeCompactionFailure;
  readonly tokens: number;
  constructor(reason: NativeCompactionFailure, tokens: number = 0) {
    super(reason);
    this.reason = reason;
    this.tokens = tokens;
  }
}

export interface NativeCompactionMutationResult {
  spans: NativeCompactionSpan[] | undefined;
  count: number;
}

export interface NativeCompactionSplitPair {
  left: NativeCompactionTarget;
  right: NativeCompactionTarget;
}

interface UncoveredRange {
  start: number;
  end: number;
}

interface ParsedSummaryKeywords {
  summary: string;
  keywords: string[];
}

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

export interface NativeCompactionMessagePair {
  userText: string;
  assistantText: string;
}

interface CarriedAttachmentCandidate {
  spanIndex: number;
  roundIndex: number;
  fileOrder: number;
  priority: number;
  file: NativeAttachment;
}

interface ProjectedSpanHit {
  resolved: NativeResolvedCompaction;
  spanIndex: number;
}

export const PROTECTED_TAIL_ROUNDS: number = 8;
export const AUTO_COMPACT_UNCOMPACTED_ROUNDS: number = 20;
export const AUTO_COMPACT_TOKEN_THRESHOLD: number = 28_000;
export const AUTO_COMPACT_INCREMENTAL_TOKEN_THRESHOLD: number = 24_000;
export const AUTO_COMPACT_EMERGENCY_TOTAL_TOKENS: number = 64_000;
export const PROACTIVE_1M_TOKEN_THRESHOLD: number = 31_000;
export const PROACTIVE_1M_RELEASE_TOKEN_THRESHOLD: number = 27_000;
export const AUTO_MIN_COMPACTABLE_ROUNDS: number = 10;
export const AUTO_EMERGENCY_MIN_COMPACTABLE_ROUNDS: number = 6;
export const MAX_COMPACT_ROUNDS_PER_SPAN: number = 25;
export const MAX_COMPACT_TOKENS_PER_SPAN: number = 26_000;
export const BATCH_MAX_ROUNDS_PER_SPAN: number = 40;
export const BATCH_MAX_TOKENS_PER_SPAN: number = 32_000;
export const MANUAL_MIN_TAIL_ROUNDS: number = 2;
export const MANUAL_MIN_COMPACTABLE_ROUNDS: number = 2;
export const DISPLAY_CONTEXT_WINDOW_TOKENS: number = 1_000_000;
export const BATCH_COMPACT_CONCURRENCY: number = 3;
export const MAX_PREVIOUS_SUMMARIES_IN_PROMPT: number = 3;
export const MAX_HANDOFF_CHARS: number = 36_000;
export const HANDOFF_TAIL_ROUNDS_WITH_MEMORY: number = 4;
export const HANDOFF_TAIL_ROUNDS_NO_MEMORY: number = 6;
export const STALE_USAGE_RATIO_THRESHOLD: number = 0.3;
export const MAX_CARRIED_COMPACTION_DOCS: number = 4;
export const MAX_CARRIED_COMPACTION_IMAGES: number = 6;
export const MAX_CARRIED_PLAIN_TEXT_DOC_BYTES: number = 40 * 1024;
export const MAX_CARRIED_RULE_TEXT_DOC_BYTES: number = 80 * 1024;
export const MAX_CARRIED_RICH_DOC_BYTES: number = 5 * 1024 * 1024;
export const MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE: number = 6_000;
export const MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK: number = 16_000;

const RULE_ATTACHMENT_SIGNAL_REGEX: RegExp =
  /格式|规则|要求|设定|人设|模板|注意事项|禁忌|文风|字数|环境描写|对话|提示词|指令|世界观|角色卡|背景|大纲|禁止|必须|不要|切记|规范|遵守|strict|rule|format|prompt|style|guideline/i;
const RULE_REPLY_ACK_REGEX: RegExp =
  /明白|收到|好的|严格遵守|严格按照|遵循|按照.{0,8}格式|记住|规则|要求|设定|环境描写|已了解/;
const PLAIN_TEXT_DOC_EXTS: Set<string> = new Set<string>([
  'txt', 'md', 'markdown', 'mkd', 'json', 'json5', 'jsonl', 'csv', 'tsv',
  'yaml', 'yml', 'toml', 'ini', 'cfg', 'conf', 'log', 'xml', 'html', 'htm',
  'srt', 'vtt', 'rst', 'adoc', 'org',
]);

const MAX_RECALL_QUERY_SAMPLE_CHARS: number = 800;
const MAX_RECALL_TERMS: number = 96;

const CREATIVE_SCENE_REGEX: RegExp =
  /角色扮演|扮演|人设|世界观|小说|剧情|伏笔|口癖|第一章|第一卷|章节|主控|设定|修仙|穿越|重生|「[^」]{2,}」|『[^』]{2,}』|(?:他|她)[^。\n]{0,12}(?:说道|低声|轻笑|皱眉|冷声|问道)/g;

const KEYWORDS_LINE_REGEX: RegExp = /\n*<!--\s*KEYWORDS\s*[:：]\s*([^\n]*?)\s*-->\s*$/i;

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

const SYSTEM_PROMPT_CREATIVE: string =
  '你是一位专业的小说编辑与剧情档案员，擅长为长篇写作与角色扮演整理高保真、低幻觉的记忆档案。\n' +
  '你必须严格遵守以下规则：\n' +
  '1. 忠实原文：严禁编造、脑补对话中未发生的事件、台词或心理活动。\n' +
  '2. 保留专有名词：所有人名、昵称、地名、组织、招式、道具、特定称呼与角色口癖必须原样保留。\n' +
  '3. 硬性规则零损耗：用户提出的任何格式规范、对话排版、环境/心理描写要求、字数或次数限制、人称视角、写作禁忌及附件中的规则，无论出现在开篇还是对话中途，必须逐条原样保留，严禁省略、合并或模糊概括。\n' +
  '4. 增量不重复（硬性规则除外）：若提供了既有记忆，剧情与状态仅总结本次新增片段，不要重复抄写未变化剧情；但本段出现或重申的任何格式、篇幅、禁忌等硬性写作约束仍须完整保留。\n' +
  '5. 直接输出记忆档案正文，不要输出任何开场白或元解释。';

const SYSTEM_PROMPT_GENERAL: string =
  '你是一位严谨的对话上下文整理助手，擅长为长对话（日常咨询、学习、分析、技术协作等）提炼高保真、低冗余的阶段记忆。\n' +
  '你必须严格遵守以下规则：\n' +
  '1. 忠实原文：严禁编造对话中未出现的结论、数字、参数或事实。\n' +
  '2. 硬性规则零损耗：人名、项目名、文件路径、代码标识、明确的数字/日期、输出格式规范、字数/次数约束及附件里的要求，无论出现在开篇还是中途，必须逐条原样保留。\n' +
  '3. 增量不重复（硬性规范除外）：若提供了既有记忆，仅总结本次新增片段，不要重复抄写未变化内容；但本段出现或重申的输出格式与硬性约束必须完整保留。\n' +
  '4. 高信息密度：删去客套寒暄与重复解释，保留目标、已定结论、关键依据与待办事项。\n' +
  '5. 直接输出整理后的正文，不要输出任何开场白或元解释。';

export function emptyNativeContextStats(): NativeContextStats {
  return {
    totalRounds: 0,
    activeCompactions: [],
    disabledCompactions: [],
    compactedRounds: 0,
    uncompactedCount: 0,
    uncompactedTokens: 0,
    effectiveTokens: 0,
    estimatedProjectedTokens: 0,
    retainedTailRounds: 0,
    uncoveredGapRounds: 0,
    pressure: 0,
    canManualCompact: false,
    shouldAutoCompact: false,
  };
}

// Diagnostics deliberately accept only derived counts. Do not serialize message,
// attachment or compaction objects into the feedback store.
export function nativeContextDiagnostics(stats: NativeContextStats): string {
  const input = stats.latestRequestInputTokens;
  const source = input === undefined ? 'unreported' : (stats.latestRequestPredatesCompaction ? 'previous' : 'current');
  return `P=${stats.estimatedProjectedTokens} U=${input ?? 'unknown'} usage=${source} display=local` +
    ` covered=${stats.compactedRounds} gaps=${stats.uncoveredGapRounds} tail=${stats.retainedTailRounds}`;
}

export function nativeRequestDiagnostics(messages: NativeChatMessage[]): string {
  let files = 0;
  let images = 0;
  let uploaded = 0;
  for (const message of messages) {
    for (const ref of message.files ?? []) {
      files++;
      if (ref.isImage) images++;
      if (ref.serverId) uploaded++;
    }
  }
  return `files=${files} images=${images} references=${uploaded} inline=${files - uploaded} expanded=unknown`;
}

export function nativeContextStatusColor(pressure: number, autoCompactOn: boolean = false): string {
  if (pressure >= 0.9) return '#EF4444';
  if (pressure >= 0.75) return '#F97316';
  if (pressure >= 0.5) return '#EAB308';
  if (autoCompactOn) return '#2563EB';
  return '#22C55E';
}

const TOKEN_ESTIMATE_CACHE_LIMIT = 256;
const tokenEstimateCache: Map<string, number> = new Map<string, number>();

export function clearNativeTokenEstimateCache(): void {
  tokenEstimateCache.clear();
}

function fastTokenTextHash(text: string): number {
  let hash = 2166136261;
  const len = text.length;
  // Sample all chars for short/medium strings, stride-sample huge chapters while keeping exact length+endpoints in key.
  const step = len > 4096 ? Math.floor(len / 2048) : 1;
  for (let i = 0; i < len; i += step) {
    hash = Math.imul(hash ^ text.charCodeAt(i), 16777619);
  }
  return hash >>> 0;
}

export function estimateNativeTextTokens(text: string): number {
  if (!text) return 0;
  const cacheKey = text.length >= 64
    ? `${text.length}:${fastTokenTextHash(text)}:${text.charCodeAt(0)}:${text.charCodeAt(text.length - 1)}`
    : '';
  if (cacheKey) {
    const cached = tokenEstimateCache.get(cacheKey);
    if (cached !== undefined) {
      tokenEstimateCache.delete(cacheKey);
      tokenEstimateCache.set(cacheKey, cached);
      return cached;
    }
  }
  let cjk = 0;
  let other = 0;
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if ((code >= 0x4E00 && code <= 0x9FFF) ||
      (code >= 0x3400 && code <= 0x4DBF) ||
      (code >= 0x3000 && code <= 0x303F) ||
      (code >= 0xFF00 && code <= 0xFFEF)) {
      cjk += 1;
    } else {
      other += 1;
    }
  }
  // Calibrated to DeepSeek's Chinese BPE tokenizer (~0.6-0.65 tokens/char) so <32K chats never jump to 1M prematurely.
  const est = Math.max(1, Math.ceil(cjk * 0.65 + other * 0.3));
  if (cacheKey) {
    tokenEstimateCache.set(cacheKey, est);
    if (tokenEstimateCache.size > TOKEN_ESTIMATE_CACHE_LIMIT) {
      const oldest = tokenEstimateCache.keys().next();
      if (!oldest.done) tokenEstimateCache.delete(oldest.value);
    }
  }
  return est;
}

export function assistantContextText(message: NativeConversationMessage): string {
  const offset = message.toolTimeline?.answerOffset ?? 0;
  return offset > 0 && offset <= message.content.length ? message.content.slice(offset) : message.content;
}

export function estimateNativeRoundTokens(round: NativeContextRound): number {
  return estimateNativeTextTokens(round.question.content) +
    estimateNativeTextTokens(assistantContextText(round.reply)) + 16;
}

export function formatNativeTokens(tokens: number): string {
  if (tokens >= 1_000_000) {
    return `${(tokens / 1_000_000).toFixed(2)}M`;
  }
  if (tokens >= 1_000) {
    return `${(tokens / 1_000).toFixed(1)}k`;
  }
  return tokens.toString();
}

export function usableNativeContextReply(session: NativeConversation | undefined,
  message: NativeConversationMessage | undefined): boolean {
  if (!message || message.role !== 'assistant' || !message.content.trim() || message.stopReason === 'refusal') {
    return false;
  }
  if (message.status !== 'done' && message.status !== 'stopped') {
    return false;
  }
  if (session && nativeArchivedReplyTemplate(session, message.id) !== undefined) {
    return false;
  }
  return true;
}

export function extractNativeContextRounds(session: NativeConversation | undefined,
  pathOverride?: NativeConversationMessage[]): NativeContextRound[] {
  if (!session) return [];
  const path = pathOverride ?? visibleMessages(session);
  const rounds: NativeContextRound[] = [];
  let i = 0;
  while (i + 1 < path.length) {
    const q = path[i];
    const r = path[i + 1];
    if (q.role === 'user' && usableNativeContextReply(session, r)) {
      rounds.push({
        roundNumber: rounds.length + 1,
        question: q,
        reply: r,
      });
      i += 2;
    } else {
      i += 1;
    }
  }
  return rounds;
}

function scoreCreativeSample(sample: NativeContextRound[]): number {
  let score = 0;
  const headCount = Math.min(sample.length, 6);
  for (let i = 0; i < headCount; i++) {
    const text = `${sample[i].question.content}\n${assistantContextText(sample[i].reply)}`;
    CREATIVE_SCENE_REGEX.lastIndex = 0;
    let match = CREATIVE_SCENE_REGEX.exec(text);
    while (match !== null) {
      score += 1;
      if (score >= 3) return score;
      match = CREATIVE_SCENE_REGEX.exec(text);
    }
  }
  if (sample.length > headCount) {
    const tailStart = Math.max(headCount, sample.length - 4);
    for (let i = tailStart; i < sample.length; i++) {
      const text = `${sample[i].question.content}\n${assistantContextText(sample[i].reply)}`;
      CREATIVE_SCENE_REGEX.lastIndex = 0;
      let match = CREATIVE_SCENE_REGEX.exec(text);
      while (match !== null) {
        score += 1;
        if (score >= 3) return score;
        match = CREATIVE_SCENE_REGEX.exec(text);
      }
    }
  }
  return score;
}

export function detectNativeConversationScene(
  rounds: NativeContextRound[],
  sessionRounds?: NativeContextRound[],
  activeCompactions?: NativeResolvedCompaction[]
): NativeConversationScene {
  if (scoreCreativeSample(rounds) >= 3) return 'creative';
  if (activeCompactions && activeCompactions.some((item: NativeResolvedCompaction): boolean =>
    item.span.title.indexOf('剧情记忆') >= 0)) {
    return 'creative';
  }
  if (sessionRounds && sessionRounds !== rounds && scoreCreativeSample(sessionRounds) >= 3) {
    return 'creative';
  }
  return 'general';
}

// Archives may contain estimates made with a different tokenizer. Normalize only the
// resolved view, keeping the user's original summary and stored metadata untouched.
function resolveNativeSpan(span: NativeCompactionSpan, rounds: NativeContextRound[],
  start: number, end: number): NativeResolvedCompaction {
  const resolved = copyCompactionSpan(span);
  resolved.coveredRounds = end - start + 1;
  resolved.originalTokensEstimate = 0;
  for (let i = start; i <= end; i++) resolved.originalTokensEstimate += estimateNativeRoundTokens(rounds[i]);
  resolved.summaryTokensEstimate = estimateNativeTextTokens(span.summary.trim());
  return { span: resolved, startRoundIndex: start, endRoundIndex: end };
}

export function resolveActiveNativeCompactions(rounds: NativeContextRound[],
  compactions: NativeCompactionSpan[] | undefined): NativeResolvedCompaction[] {
  if (!compactions || compactions.length === 0 || rounds.length === 0) return [];
  const userIndexById = new Map<string, number>();
  const replyIndexById = new Map<string, number>();
  for (let i = 0; i < rounds.length; i++) {
    userIndexById.set(rounds[i].question.id, i);
    replyIndexById.set(rounds[i].reply.id, i);
  }
  const matched: NativeResolvedCompaction[] = [];
  for (const span of compactions) {
    if (span.disabled === true || !span.summary.trim()) continue;
    const startIdx = userIndexById.get(span.startMessageId);
    const endIdx = replyIndexById.get(span.endMessageId);
    if (startIdx !== undefined && endIdx !== undefined && startIdx <= endIdx) {
      matched.push(resolveNativeSpan(span, rounds, startIdx, endIdx));
    }
  }
  if (matched.length <= 1) return matched;
  matched.sort((lhs: NativeResolvedCompaction, rhs: NativeResolvedCompaction): number => {
    if (lhs.startRoundIndex !== rhs.startRoundIndex) {
      return lhs.startRoundIndex - rhs.startRoundIndex;
    }
    const lenL = lhs.endRoundIndex - lhs.startRoundIndex;
    const lenR = rhs.endRoundIndex - rhs.startRoundIndex;
    if (lenL !== lenR) {
      return lenR - lenL;
    }
    return rhs.span.updatedAt - lhs.span.updatedAt;
  });
  const active: NativeResolvedCompaction[] = [];
  let coveredUntil = -1;
  for (const item of matched) {
    if (item.startRoundIndex > coveredUntil) {
      active.push(item);
      coveredUntil = item.endRoundIndex;
    }
  }
  return active;
}

export function resolveDisabledNativeCompactions(rounds: NativeContextRound[],
  compactions: NativeCompactionSpan[] | undefined): NativeResolvedCompaction[] {
  if (!compactions || compactions.length === 0 || rounds.length === 0) return [];
  const userIndexById = new Map<string, number>();
  const replyIndexById = new Map<string, number>();
  for (let i = 0; i < rounds.length; i++) {
    userIndexById.set(rounds[i].question.id, i);
    replyIndexById.set(rounds[i].reply.id, i);
  }
  const disabled: NativeResolvedCompaction[] = [];
  for (const span of compactions) {
    if (span.disabled !== true) continue;
    const startIdx = userIndexById.get(span.startMessageId);
    const endIdx = replyIndexById.get(span.endMessageId);
    if (startIdx !== undefined && endIdx !== undefined && startIdx <= endIdx) {
      disabled.push(resolveNativeSpan(span, rounds, startIdx, endIdx));
    }
  }
  disabled.sort((lhs: NativeResolvedCompaction, rhs: NativeResolvedCompaction): number => {
    if (lhs.startRoundIndex !== rhs.startRoundIndex) {
      return lhs.startRoundIndex - rhs.startRoundIndex;
    }
    return rhs.span.updatedAt - lhs.span.updatedAt;
  });
  return disabled;
}

function attachmentExtensionLower(name: string): string {
  const dot = name.lastIndexOf('.');
  return dot >= 0 && dot < name.length - 1 ? name.slice(dot + 1).toLowerCase() : '';
}

function attachmentDedupKey(file: NativeAttachment): string {
  return file.serverId && file.serverBinding
    ? `server:${file.serverBinding.length}:${file.serverBinding}:${file.serverId}`
    : `attachment:${file.id}`;
}

function isEligibleCarriedNativeDoc(file: NativeAttachment, priority: number): boolean {
  if (!(file.size > 0)) return false;
  const ext = attachmentExtensionLower(file.name);
  if (PLAIN_TEXT_DOC_EXTS.has(ext)) {
    const limit = priority >= 3 ? MAX_CARRIED_RULE_TEXT_DOC_BYTES : MAX_CARRIED_PLAIN_TEXT_DOC_BYTES;
    return file.size <= limit;
  }
  return file.size <= MAX_CARRIED_RICH_DOC_BYTES;
}

export function selectCarriedNativeAttachmentsBySpan(
  rounds: NativeContextRound[],
  active: NativeResolvedCompaction[],
  currentFiles: NativeAttachment[] = []
): Map<number, NativeAttachment[]> {
  const result = new Map<number, NativeAttachment[]>();
  if (active.length === 0 || rounds.length === 0) return result;
  // An uncompressed turn or the pending user message already carries the original.
  const excluded = new Set<string>();
  const exclude = (file: NativeAttachment): void => {
    excluded.add(attachmentDedupKey(file));
    excluded.add(`attachment:${file.id}`);
  };
  for (const file of currentFiles) exclude(file);
  const rawRanges = collectUncoveredRanges(rounds.length, active, rounds.length);
  for (const range of rawRanges) {
    for (let i = range.start; i <= range.end; i++) {
      for (const file of rounds[i].question.files ?? []) exclude(file);
    }
  }
  const selectedKeys = new Map<string, string>();
  const dedupedDocs = new Map<string, CarriedAttachmentCandidate>();
  const dedupedImgs = new Map<string, CarriedAttachmentCandidate>();

  for (let spanIdx = 0; spanIdx < active.length; spanIdx++) {
    const resolved = active[spanIdx];
    const upper = Math.min(resolved.endRoundIndex, rounds.length - 1);
    for (let rIdx = resolved.startRoundIndex; rIdx <= upper; rIdx++) {
      const round = rounds[rIdx];
      const files = round.question.files;
      if (!files || files.length === 0) continue;
      const qTrim = round.question.content.trim();
      const replyHead = assistantContextText(round.reply).trim().slice(0, 320);
      let roundPriority = 1;
      if (RULE_ATTACHMENT_SIGNAL_REGEX.test(qTrim)) {
        roundPriority = 3;
      } else if (rIdx < 3) {
        roundPriority = 2;
      } else if (qTrim.length <= 40 && RULE_REPLY_ACK_REGEX.test(replyHead)) {
        roundPriority = 2;
      }
      for (let fIdx = 0; fIdx < files.length; fIdx++) {
        const f = files[fIdx];
        const filePriority = RULE_ATTACHMENT_SIGNAL_REGEX.test(f.name) ? 3 : roundPriority;
        if (!f.isImage && !isEligibleCarriedNativeDoc(f, filePriority)) continue;
        const boundKey = attachmentDedupKey(f);
        if (excluded.has(boundKey) || excluded.has(`attachment:${f.id}`)) continue;
        const key = selectedKeys.get(f.id) ?? boundKey;
        selectedKeys.set(f.id, key);
        const map = f.isImage ? dedupedImgs : dedupedDocs;
        const prev = map.get(key);
        const mergedPriority = prev !== undefined ? Math.max(prev.priority, filePriority) : filePriority;
        map.set(key, {
          spanIndex: spanIdx,
          roundIndex: rIdx,
          fileOrder: fIdx,
          priority: mergedPriority,
          file: f,
        });
      }
    }
  }

  if (dedupedDocs.size === 0 && dedupedImgs.size === 0) return result;

  const rankCompare = (lhs: CarriedAttachmentCandidate, rhs: CarriedAttachmentCandidate): number => {
    if (lhs.priority !== rhs.priority) return rhs.priority - lhs.priority;
    if (lhs.roundIndex !== rhs.roundIndex) return rhs.roundIndex - lhs.roundIndex;
    return rhs.fileOrder - lhs.fileOrder;
  };

  const docList: CarriedAttachmentCandidate[] = Array.from(dedupedDocs.values()).sort(rankCompare);
  const imgList: CarriedAttachmentCandidate[] = Array.from(dedupedImgs.values()).sort(rankCompare);
  const chosenDocs = docList.slice(0, MAX_CARRIED_COMPACTION_DOCS);
  const chosenImgs = imgList.slice(0, MAX_CARRIED_COMPACTION_IMAGES);

  const buckets = new Map<number, CarriedAttachmentCandidate[]>();
  for (const c of chosenDocs) {
    let arr = buckets.get(c.spanIndex);
    if (!arr) {
      arr = [];
      buckets.set(c.spanIndex, arr);
    }
    arr.push(c);
  }
  for (const c of chosenImgs) {
    let arr = buckets.get(c.spanIndex);
    if (!arr) {
      arr = [];
      buckets.set(c.spanIndex, arr);
    }
    arr.push(c);
  }

  buckets.forEach((list: CarriedAttachmentCandidate[], sIdx: number): void => {
    list.sort((a: CarriedAttachmentCandidate, b: CarriedAttachmentCandidate): number => {
      if (a.roundIndex !== b.roundIndex) return a.roundIndex - b.roundIndex;
      return a.fileOrder - b.fileOrder;
    });
    const ordered: NativeAttachment[] = [];
    for (const c of list) {
      ordered.push(c.file);
    }
    result.set(sIdx, ordered);
  });
  return result;
}

export function shouldReleaseNative1MMode(
  effectiveTokens: number,
  questionTokens: number,
  projectedItems: NativeProjectedContextItem[]
): boolean {
  if (effectiveTokens + questionTokens >= PROACTIVE_1M_RELEASE_TOKEN_THRESHOLD) return false;
  for (const item of projectedItems) {
    if (item.kind === 'compaction' && item.carriedFiles && item.carriedFiles.length > 0) {
      for (const f of item.carriedFiles) {
        if (!f.isImage && f.size > MAX_CARRIED_PLAIN_TEXT_DOC_BYTES) {
          return false;
        }
      }
    }
  }
  return true;
}

export function projectNativeContextItems(session: NativeConversation | undefined,
  pathOverride?: NativeConversationMessage[], currentFiles: NativeAttachment[] = []): NativeProjectedContextItem[] {
  const rounds = extractNativeContextRounds(session, pathOverride);
  const active = resolveActiveNativeCompactions(rounds, session?.compactions);
  if (active.length === 0) {
    return rounds.map((round: NativeContextRound): NativeProjectedContextItem => ({
      kind: 'round',
      round: round,
    }));
  }
  const carriedBySpanIdx = selectCarriedNativeAttachmentsBySpan(rounds, active, currentFiles);
  const byStart = new Map<number, ProjectedSpanHit>();
  for (let sIdx = 0; sIdx < active.length; sIdx++) {
    byStart.set(active[sIdx].startRoundIndex, { resolved: active[sIdx], spanIndex: sIdx });
  }
  const projected: NativeProjectedContextItem[] = [];
  let i = 0;
  while (i < rounds.length) {
    const hit = byStart.get(i);
    if (hit) {
      const carried = carriedBySpanIdx.get(hit.spanIndex);
      projected.push({
        kind: 'compaction',
        span: hit.resolved.span,
        carriedFiles: carried && carried.length > 0 ? carried : undefined,
      });
      i = hit.resolved.endRoundIndex + 1;
    } else {
      projected.push({ kind: 'round', round: rounds[i] });
      i += 1;
    }
  }
  return projected;
}

export function toNativeCompactionMessagePair(
  span: NativeCompactionSpan,
  carriedFiles?: NativeAttachment[]
): NativeCompactionMessagePair {
  const trimmed = span.summary.trim();
  let footer = '以上是此前已整理的对话记忆，请严格遵循其中的设定、事实、约束与上下文状态，自然承接后续对话。';
  if (carriedFiles && carriedFiles.length > 0) {
    const names: string[] = [];
    for (const f of carriedFiles) {
      names.push(f.name);
    }
    footer = `以上是此前已整理的对话记忆，并随本段原样保留了此前发送的规则/参考附件（${names.join('、')}）。请严格遵循记忆与附件中的格式规范、字数/篇幅要求、设定、禁忌与上下文状态，自然承接后续对话。`;
  }
  const userText =
    `<context_memory title="${span.title}" rounds="${span.coveredRounds}">\n` +
    `${trimmed}\n` +
    `</context_memory>\n` +
    footer;
  const assistantText = '已载入此前记忆，我将保持上下文与设定连贯继续。';
  return { userText: userText, assistantText: assistantText };
}

function collectUncoveredRanges(totalRounds: number, active: NativeResolvedCompaction[],
  limitExclusive: number): UncoveredRange[] {
  const limit = Math.max(0, Math.min(totalRounds, limitExclusive));
  if (limit <= 0) return [];
  const ranges: UncoveredRange[] = [];
  let cursor = 0;
  for (const item of active) {
    if (item.startRoundIndex >= limit) break;
    if (item.startRoundIndex > cursor) {
      ranges.push({ start: cursor, end: Math.min(item.startRoundIndex - 1, limit - 1) });
    }
    cursor = Math.max(cursor, item.endRoundIndex + 1);
    if (cursor >= limit) break;
  }
  if (cursor < limit) {
    ranges.push({ start: cursor, end: limit - 1 });
  }
  return ranges;
}

function manualTailKeep(uncompactedCount: number): number {
  return uncompactedCount >= PROTECTED_TAIL_ROUNDS + MANUAL_MIN_COMPACTABLE_ROUNDS
    ? PROTECTED_TAIL_ROUNDS
    : MANUAL_MIN_TAIL_ROUNDS;
}

function recentPreviousSummaries(active: NativeResolvedCompaction[], beforeRoundIndex: number): NativeCompactionSpan[] {
  const preceding: NativeCompactionSpan[] = [];
  for (const item of active) {
    if (item.endRoundIndex < beforeRoundIndex) {
      preceding.push(item.span);
    }
  }
  if (preceding.length <= MAX_PREVIOUS_SUMMARIES_IN_PROMPT) {
    return preceding;
  }
  const kept: NativeCompactionSpan[] = [preceding[0]];
  const tailStart = preceding.length - (MAX_PREVIOUS_SUMMARIES_IN_PROMPT - 1);
  for (let i = tailStart; i < preceding.length; i++) {
    kept.push(preceding[i]);
  }
  return kept;
}

export function resolveNativeRecentPreviousSummaries(
  session: NativeConversation | undefined,
  beforeRoundIndex: number,
  ignoreDisabled: boolean = false
): NativeCompactionSpan[] {
  if (!session) return [];
  const rounds = extractNativeContextRounds(session);
  const spans = ignoreDisabled
    ? (session.compactions ?? []).filter((s: NativeCompactionSpan): boolean => s.disabled !== true)
    : session.compactions;
  const active = resolveActiveNativeCompactions(rounds, spans);
  return recentPreviousSummaries(active, beforeRoundIndex);
}

export function inspectNativeContextStats(session: NativeConversation | undefined,
  pathOverride?: NativeConversationMessage[]): NativeContextStats {
  if (!session) return emptyNativeContextStats();
  const path = pathOverride ?? visibleMessages(session);
  const rounds = extractNativeContextRounds(session, path);
  const active = resolveActiveNativeCompactions(rounds, session.compactions);
  const disabled = resolveDisabledNativeCompactions(rounds, session.compactions);

  const coveredFlags: boolean[] = new Array<boolean>(rounds.length).fill(false);
  let latestCompactionTs = 0;
  let summaryTokens = 0;
  let compactedRounds = 0;

  for (const item of active) {
    summaryTokens += item.span.summaryTokensEstimate;
    compactedRounds += item.span.coveredRounds;
    if (item.span.updatedAt > latestCompactionTs) {
      latestCompactionTs = item.span.updatedAt;
    }
    for (let i = item.startRoundIndex; i <= item.endRoundIndex && i < coveredFlags.length; i++) {
      coveredFlags[i] = true;
    }
  }

  let uncompactedCount = 0;
  let uncompactedTokens = 0;
  for (let i = 0; i < rounds.length; i++) {
    if (!coveredFlags[i]) {
      uncompactedCount += 1;
      uncompactedTokens += estimateNativeRoundTokens(rounds[i]);
    }
  }

  const estimatedProjectedTokens = summaryTokens + uncompactedTokens;
  let compactionCutoffTs = latestCompactionTs;
  if (session.compactionsUpdatedAt !== undefined && session.compactionsUpdatedAt > compactionCutoffTs) {
    compactionCutoffTs = session.compactionsUpdatedAt;
  }

  const inputOf = (message: NativeConversationMessage): number =>
    message.usage?.lastRequestInputTokens ?? message.usage?.inputTokens ?? 0;
  const currentProjection = (message: NativeConversationMessage): boolean => {
    // An automatic compaction can complete after the pending reply was created but
    // before its request was assembled. Only older messages need the timestamp fallback.
    const revision = message.usage?.requestCompactionsUpdatedAt;
    return revision !== undefined ? revision === (session.compactionsUpdatedAt ?? 0) :
      compactionCutoffTs <= 0 || message.createdAt > compactionCutoffTs;
  };

  // A provider can report actual usage even when its answer was refused or interrupted.
  // Show the latest report on this branch; leave routing based on usable history only.
  let latestRequestInputTokens: number | undefined = undefined;
  let latestRequestPredatesCompaction = false;
  for (let i = path.length - 1; i >= 0; i--) {
    if (path[i].role !== 'assistant' || inputOf(path[i]) <= 0) continue;
    latestRequestInputTokens = inputOf(path[i]);
    latestRequestPredatesCompaction = !currentProjection(path[i]);
    break;
  }
  let latestUsageInput: number | undefined = undefined;
  for (let i = rounds.length - 1; i >= 0; i--) {
    const reply = rounds[i].reply;
    const tokens = inputOf(reply);
    if (tokens <= 0) continue;
    const consistentWithProjection = estimatedProjectedTokens === 0 ||
      tokens >= estimatedProjectedTokens * STALE_USAGE_RATIO_THRESHOLD;
    if (currentProjection(reply) && consistentWithProjection) latestUsageInput = tokens;
    break;
  }

  const effectiveTokens = latestUsageInput ?? estimatedProjectedTokens;
  const pressure = Math.min(1.0, estimatedProjectedTokens / DISPLAY_CONTEXT_WINDOW_TOKENS);
  const retainedTailRounds = active.length > 0 ? rounds.length - active[active.length - 1].endRoundIndex - 1 : rounds.length;

  const tailKeep = manualTailKeep(uncompactedCount);
  const protectedStart = Math.max(0, rounds.length - tailKeep);
  const canManualCompact = collectUncoveredRanges(rounds.length, active, protectedStart)
    .some((r: UncoveredRange): boolean => (r.end - r.start + 1) >= MANUAL_MIN_COMPACTABLE_ROUNDS);

  const autoProtectedStart = Math.max(0, rounds.length - PROTECTED_TAIL_ROUNDS);
  const autoRanges = collectUncoveredRanges(rounds.length, active, autoProtectedStart)
    .filter((r: UncoveredRange): boolean => (r.end - r.start + 1) >= MANUAL_MIN_COMPACTABLE_ROUNDS);
  let autoCompactableCount = 0;
  for (const r of autoRanges) {
    autoCompactableCount += (r.end - r.start + 1);
  }
  const autoTokenTriggered = active.length === 0
    ? effectiveTokens >= AUTO_COMPACT_TOKEN_THRESHOLD
    : uncompactedTokens >= AUTO_COMPACT_INCREMENTAL_TOKEN_THRESHOLD;
  const shouldAutoCompact = autoRanges.length > 0 && (
    ((uncompactedCount >= AUTO_COMPACT_UNCOMPACTED_ROUNDS || autoTokenTriggered) &&
      autoCompactableCount >= AUTO_MIN_COMPACTABLE_ROUNDS) ||
    (effectiveTokens >= AUTO_COMPACT_EMERGENCY_TOTAL_TOKENS &&
      autoCompactableCount >= AUTO_EMERGENCY_MIN_COMPACTABLE_ROUNDS)
  );

  return {
    totalRounds: rounds.length,
    activeCompactions: active,
    disabledCompactions: disabled,
    compactedRounds: compactedRounds,
    uncompactedCount: uncompactedCount,
    uncompactedTokens: uncompactedTokens,
    effectiveTokens: effectiveTokens,
    estimatedProjectedTokens: estimatedProjectedTokens,
    latestRequestInputTokens: latestRequestInputTokens,
    latestRequestPredatesCompaction: latestRequestPredatesCompaction,
    retainedTailRounds: retainedTailRounds,
    uncoveredGapRounds: uncompactedCount - retainedTailRounds,
    pressure: pressure,
    canManualCompact: canManualCompact,
    shouldAutoCompact: shouldAutoCompact,
  };
}

function capCompactionSlice(slice: NativeContextRound[], maxRounds: number, maxTokens: number): NativeContextRound[] {
  const capped: NativeContextRound[] = [];
  let tokens = 0;
  for (const round of slice) {
    const roundTokens = estimateNativeRoundTokens(round);
    if (capped.length >= MANUAL_MIN_COMPACTABLE_ROUNDS &&
      (capped.length >= maxRounds || tokens + roundTokens > maxTokens)) {
      break;
    }
    capped.push(round);
    tokens += roundTokens;
  }
  return capped;
}

function buildTarget(rawSlice: NativeContextRound[], startOffset: number, previousSummaries: NativeCompactionSpan[],
  maxRounds: number = MAX_COMPACT_ROUNDS_PER_SPAN, maxTokens: number = MAX_COMPACT_TOKENS_PER_SPAN,
  sessionRounds?: NativeContextRound[], activeCompactions?: NativeResolvedCompaction[]): NativeCompactionTarget {
  const slice = capCompactionSlice(rawSlice, maxRounds, maxTokens);
  const startRoundNumber = startOffset + 1;
  const endRoundNumber = startOffset + slice.length;
  const scene = detectNativeConversationScene(slice, sessionRounds, activeCompactions);
  let originalTokensEstimate = 0;
  for (const r of slice) {
    originalTokensEstimate += estimateNativeRoundTokens(r);
  }
  const title = scene === 'creative'
    ? `第 ${startRoundNumber}–${endRoundNumber} 轮剧情记忆`
    : `第 ${startRoundNumber}–${endRoundNumber} 轮对话记忆`;
  return {
    rounds: slice,
    startMessageId: slice[0].question.id,
    endMessageId: slice[slice.length - 1].reply.id,
    startRoundNumber: startRoundNumber,
    endRoundNumber: endRoundNumber,
    scene: scene,
    title: title,
    originalTokensEstimate: originalTokensEstimate,
    previousSummaries: previousSummaries,
  };
}

export function selectAutoNativeCompactionTarget(session: NativeConversation | undefined): NativeCompactionTarget | null {
  const targets = selectAutoNativeCompactionTargets(session);
  return targets.length > 0 ? targets[0] : null;
}

export function selectAutoNativeCompactionTargets(session: NativeConversation | undefined): NativeCompactionTarget[] {
  if (!session) return [];
  const stats = inspectNativeContextStats(session);
  if (!stats.shouldAutoCompact) return [];
  const rounds = extractNativeContextRounds(session);
  const active = stats.activeCompactions;
  const protectedStart = Math.max(0, rounds.length - PROTECTED_TAIL_ROUNDS);
  const ranges = collectUncoveredRanges(rounds.length, active, protectedStart)
    .filter((r: UncoveredRange): boolean => (r.end - r.start + 1) >= MANUAL_MIN_COMPACTABLE_ROUNDS);
  if (ranges.length === 0) return [];

  let remainingUncompacted = stats.uncompactedCount;
  let remainingUncompactedTokens = stats.uncompactedTokens;
  let remainingEffectiveTokens = stats.effectiveTokens;
  const targets: NativeCompactionTarget[] = [];

  for (const range of ranges) {
    const rangeSlice = rounds.slice(range.start, range.end + 1);
    let cursor = 0;
    while (cursor < rangeSlice.length) {
      const remaining = rangeSlice.slice(cursor);
      if (remaining.length < MANUAL_MIN_COMPACTABLE_ROUNDS) break;
      const chunkStart = range.start + cursor;
      let target = buildTarget(
        remaining,
        chunkStart,
        recentPreviousSummaries(active, chunkStart),
        MAX_COMPACT_ROUNDS_PER_SPAN,
        MAX_COMPACT_TOKENS_PER_SPAN,
        rounds,
        active
      );
      const leftover = remaining.length - target.rounds.length;
      if (leftover === 1 && target.rounds.length > MANUAL_MIN_COMPACTABLE_ROUNDS) {
        target = buildTarget(
          remaining.slice(0, target.rounds.length - 1),
          chunkStart,
          recentPreviousSummaries(active, chunkStart),
          target.rounds.length - 1,
          MAX_COMPACT_TOKENS_PER_SPAN,
          rounds,
          active
        );
      }
      targets.push(target);
      remainingUncompacted = Math.max(0, remainingUncompacted - target.rounds.length);
      remainingUncompactedTokens = Math.max(0, remainingUncompactedTokens - target.originalTokensEstimate);
      remainingEffectiveTokens = Math.max(0, remainingEffectiveTokens - target.originalTokensEstimate + 900);
      const stillNeedsTokens = remainingUncompactedTokens >= AUTO_COMPACT_INCREMENTAL_TOKEN_THRESHOLD ||
        remainingEffectiveTokens >= AUTO_COMPACT_EMERGENCY_TOTAL_TOKENS;
      if (remainingUncompacted < AUTO_COMPACT_UNCOMPACTED_ROUNDS && !stillNeedsTokens) {
        return targets;
      }
      cursor += target.rounds.length;
    }
  }
  return targets;
}

export function selectBatchNativeCompactionTargets(session: NativeConversation | undefined): NativeCompactionTarget[] {
  if (!session) return [];
  const rounds = extractNativeContextRounds(session);
  const active = resolveActiveNativeCompactions(rounds, session.compactions);
  let coveredCount = 0;
  for (const item of active) {
    coveredCount += (item.endRoundIndex - item.startRoundIndex + 1);
  }
  const uncompactedCount = Math.max(0, rounds.length - coveredCount);
  const tailKeep = manualTailKeep(uncompactedCount);
  const protectedStart = Math.max(0, rounds.length - tailKeep);
  const ranges = collectUncoveredRanges(rounds.length, active, protectedStart);
  if (ranges.length === 0) return [];

  const targets: NativeCompactionTarget[] = [];
  for (const range of ranges) {
    const rangeSlice = rounds.slice(range.start, range.end + 1);
    if (rangeSlice.length < MANUAL_MIN_COMPACTABLE_ROUNDS) continue;
    let cursor = 0;
    while (cursor < rangeSlice.length) {
      const remaining = rangeSlice.slice(cursor);
      if (remaining.length < MANUAL_MIN_COMPACTABLE_ROUNDS) break;
      const chunkStart = range.start + cursor;
      let target = buildTarget(
        remaining,
        chunkStart,
        recentPreviousSummaries(active, chunkStart),
        BATCH_MAX_ROUNDS_PER_SPAN,
        BATCH_MAX_TOKENS_PER_SPAN,
        rounds,
        active
      );
      const leftover = remaining.length - target.rounds.length;
      if (leftover === 1 && target.rounds.length > MANUAL_MIN_COMPACTABLE_ROUNDS) {
        target = buildTarget(
          remaining.slice(0, target.rounds.length - 1),
          chunkStart,
          recentPreviousSummaries(active, chunkStart),
          target.rounds.length - 1,
          BATCH_MAX_TOKENS_PER_SPAN,
          rounds,
          active
        );
      }
      targets.push(target);
      cursor += target.rounds.length;
    }
  }
  return targets;
}

export function splitNativeCompactionTarget(target: NativeCompactionTarget): NativeCompactionSplitPair | null {
  if (target.rounds.length < MANUAL_MIN_COMPACTABLE_ROUNDS * 2) return null;
  const mid = Math.floor(target.rounds.length / 2);
  const startOffset = target.startRoundNumber - 1;
  const left = buildTarget(
    target.rounds.slice(0, mid),
    startOffset,
    target.previousSummaries,
    mid,
    Number.MAX_SAFE_INTEGER
  );
  const right = buildTarget(
    target.rounds.slice(mid),
    startOffset + mid,
    [],
    target.rounds.length - mid,
    Number.MAX_SAFE_INTEGER
  );
  return { left: left, right: right };
}

export function systemPromptForCompactionScene(scene: NativeConversationScene): string {
  return scene === 'creative' ? SYSTEM_PROMPT_CREATIVE : SYSTEM_PROMPT_GENERAL;
}

export function formatTranscriptForNativeCompaction(
  target: NativeCompactionTarget,
  extractedFileTexts?: Map<string, string>
): string {
  const sections: string[] = [];
  if (target.previousSummaries.length > 0) {
    const prevParts: string[] = [];
    for (const s of target.previousSummaries) {
      prevParts.push(`[${s.title}]\n${s.summary}`);
    }
    sections.push(`【既有记忆（仅供参考，请勿重复抄写未变化剧情；若本段重申或补充了硬性格式/写作规则仍须完整记录）】\n${prevParts.join('\n\n')}`);
  }
  const isOpeningBlock = target.startRoundNumber === 1;
  let remainingAttachmentBudget = MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK;
  const roundParts: string[] = [];
  for (let idx = 0; idx < target.rounds.length; idx++) {
    const round = target.rounds[idx];
    const roundNo = target.startRoundNumber + idx;
    const rawUser = round.question.content.trim();
    const attachmentNotes: string[] = [];
    const files = round.question.files ?? [];
    for (const file of files) {
      if (!file.isImage && extractedFileTexts && remainingAttachmentBudget > 256) {
        const extracted = extractedFileTexts.get(file.id)?.trim() ?? '';
        if (extracted) {
          const cap = Math.min(MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE, remainingAttachmentBudget);
          const clamped = extracted.length <= cap ? extracted : `${extracted.slice(0, cap)}\n...[已截断]`;
          remainingAttachmentBudget = Math.max(0, remainingAttachmentBudget - clamped.length);
          attachmentNotes.push(`【附带文档：《${file.name}》内容】\n${clamped}`);
          continue;
        }
      }
      if (file.isImage) {
        attachmentNotes.push(`【附带图片：《${file.name}》（原图已随记忆保留，请结合对话记录其中提及的规则或要点）】`);
      } else {
        attachmentNotes.push(`【附带文档：《${file.name}》（原文件已随记忆保留，请结合对话记录其中提及的规则或要点）】`);
      }
    }
    const userBlocks: string[] = [];
    if (rawUser) userBlocks.push(rawUser);
    if (attachmentNotes.length > 0) userBlocks.push(attachmentNotes.join('\n\n'));
    const userText = userBlocks.length > 0 ? userBlocks.join('\n\n') : '（附件消息）';
    const replyText = assistantContextText(round.reply).trim();
    roundParts.push(`--- 第 ${roundNo} 轮 ---\n【用户】\n${userText}\n\n【助手】\n${replyText}`);
  }
  sections.push(`【本次需要整理的对话片段（第 ${target.startRoundNumber}–${target.endRoundNumber} 轮）】\n${roundParts.join('\n\n')}`);

  if (target.scene === 'creative') {
    const anchorHint = isOpeningBlock
      ? '（完整提炼角色性格、称呼、口癖、文风要求与世界观规则）'
      : '（仅记录本段新增或变更的设定）';
    sections.push(
      '请按以下结构输出整理后的记忆档案（无内容的条目可省略）：\n' +
      '### 0. 硬性格式、篇幅与写作约束（逐条原样保留对话及附件中的对话格式、环境描写、字数/次数限制、视角与禁忌，无论首段或中途补发均禁止省略或改写）\n- ...\n' +
      `### 1. 核心设定与人设锚点${anchorHint}\n- ...\n` +
      '### 2. 剧情脉络\n- ...\n' +
      '### 3. 人物状态与关系变化\n- 角色名：当前位置 / 状态 / 关系变化 / 秘密\n' +
      '### 4. 关键物品、约定与未回收伏笔\n- ...\n' +
      '### 5. 尾声衔接锚点\n- （本片段结束时的精确时间、地点、在场人物与动作）\n\n' +
      '最后另起一行，列出 5–12 个本段最核心的专有名词、人名、地点或道具关键词（用顿号分隔）：\n' +
      '<!-- KEYWORDS: 关键词1、关键词2、关键词3 -->'
    );
  } else {
    const goalHint = isOpeningBlock
      ? '（提炼用户背景、核心需求、格式或风格要求）'
      : '（仅记录本段新增或变更的要求）';
    sections.push(
      '请按以下结构输出整理后的阶段记忆（无内容的条目可省略）：\n' +
      '### 0. 硬性格式、输出规范与约束（逐条原样保留对话及附件中的格式模板、字数/次数限制与禁止项，无论首段或中途补发均禁止省略或改写）\n- ...\n' +
      `### 1. 核心目标与约束偏好${goalHint}\n- ...\n` +
      '### 2. 已确认的结论与关键事实\n- ...\n' +
      '### 3. 重要细节（数据 / 专有名词 / 路径 / 决策依据）\n- ...\n' +
      '### 4. 未决问题与后续衔接点\n- ...\n\n' +
      '最后另起一行，列出 5–12 个本段最核心的专有名词、主题或实体关键词（用顿号分隔）：\n' +
      '<!-- KEYWORDS: 关键词1、关键词2、关键词3 -->'
    );
  }
  return sections.join('\n\n');
}

export function parseNativeSummaryAndKeywords(raw: string): ParsedSummaryKeywords {
  const trimmed = raw.trim();
  const match = KEYWORDS_LINE_REGEX.exec(trimmed);
  if (!match || match.length < 2) {
    return { summary: trimmed, keywords: [] };
  }
  const summary = trimmed.slice(0, match.index).trim();
  const rawKeywords = match[1];
  const pieces = rawKeywords.split(/[、,，/｜|]/);
  const seen = new Set<string>();
  const keywords: string[] = [];
  for (const piece of pieces) {
    const item = piece.trim();
    if (item.length >= 2 && item.length <= 24 && !seen.has(item)) {
      seen.add(item);
      keywords.push(item);
    }
  }
  return { summary: summary, keywords: keywords };
}

function truncateForHandoff(text: string, maxChars: number): string {
  const cleaned = text.trim();
  if (cleaned.length <= maxChars) return cleaned;
  const headLen = Math.floor(maxChars * 0.45);
  const tailLen = Math.max(100, maxChars - headLen - 16);
  return `${cleaned.slice(0, headLen)}\n…（中间省略）…\n${cleaned.slice(cleaned.length - tailLen)}`;
}

export function buildNativeSessionHandoffText(session: NativeConversation | undefined): string {
  if (!session) return '';
  const rounds = extractNativeContextRounds(session);
  const active = resolveActiveNativeCompactions(rounds, session.compactions);
  if (rounds.length === 0 && active.length === 0) return '';

  const tailSample = rounds.length > 6 ? rounds.slice(rounds.length - 6) : rounds;
  const scene = detectNativeConversationScene(tailSample);
  const intro = scene === 'creative'
    ? '以下是我从上一个对话整理带过来的核心记忆与近期剧情衔接，请先阅读并严格继承其中的人设、世界观、关系状态与约定，不要编造未发生的内容；确认接收后请简短回应，我们从这里继续：'
    : '以下是我从上一个对话整理带过来的阶段记忆与近期上下文，请先阅读并继承其中的背景、已定结论、约束条件与偏好；确认接收后请简短回应，我们从这里继续：';

  const sections: string[] = [intro];
  let remainingBudget = MAX_HANDOFF_CHARS - intro.length;

  const coveredSet = new Set<number>();
  for (const item of active) {
    for (let i = item.startRoundIndex; i <= item.endRoundIndex; i++) {
      coveredSet.add(i);
    }
  }
  const uncompactedIndices: number[] = [];
  for (let i = 0; i < rounds.length; i++) {
    if (!coveredSet.has(i)) uncompactedIndices.push(i);
  }
  const tailLimit = active.length === 0 ? HANDOFF_TAIL_ROUNDS_NO_MEMORY : HANDOFF_TAIL_ROUNDS_WITH_MEMORY;
  const allIndices: number[] = [];
  for (let i = 0; i < rounds.length; i++) allIndices.push(i);
  const sourceIndices = uncompactedIndices.length === 0 ? allIndices : uncompactedIndices;
  const tailIndices = sourceIndices.length > tailLimit
    ? sourceIndices.slice(sourceIndices.length - tailLimit)
    : sourceIndices;
  const maxMsgChars = active.length === 0 ? 1500 : 1200;

  let tailSection = '';
  if (tailIndices.length > 0) {
    const tailParts: string[] = [];
    for (const idx of tailIndices) {
      const round = rounds[idx];
      const rawUser = round.question.content.trim();
      const userText = truncateForHandoff(rawUser ? rawUser : '（附件消息）', maxMsgChars);
      const replyText = truncateForHandoff(assistantContextText(round.reply), maxMsgChars);
      tailParts.push(`--- 第 ${idx + 1} 轮 ---\n【用户】${userText}\n【助手】${replyText}`);
    }
    tailSection = `## 近期原文衔接\n${tailParts.join('\n\n')}`;
    remainingBudget = Math.max(4000, remainingBudget - tailSection.length - 64);
  }

  if (active.length > 0) {
    const formattedSpans: string[] = active.map((item: NativeResolvedCompaction): string =>
      `### ${item.span.title}\n${item.span.summary.trim()}`);
    let totalChars = 0;
    for (const block of formattedSpans) {
      totalChars += block.length + 2;
    }
    let memoryBody = '';
    if (totalChars <= remainingBudget) {
      memoryBody = formattedSpans.join('\n\n');
    } else {
      const pickedTail: string[] = [];
      const firstBlock = formattedSpans[0];
      let used = firstBlock.length + 64;
      if (formattedSpans.length > 1) {
        for (let i = formattedSpans.length - 1; i >= 1; i--) {
          const block = formattedSpans[i];
          if (used + block.length + 2 > remainingBudget && pickedTail.length > 0) {
            break;
          }
          pickedTail.unshift(block);
          used += block.length + 2;
        }
      }
      const omittedCount = Math.max(0, formattedSpans.length - 1 - pickedTail.length);
      const parts: string[] = [firstBlock];
      if (omittedCount > 0) {
        parts.push(`（中间已省略 ${omittedCount} 段较早阶段记忆，如需完整细节可随时回原对话查阅）`);
      }
      for (const block of pickedTail) {
        parts.push(block);
      }
      memoryBody = parts.join('\n\n');
    }
    sections.push(`## 已整理阶段记忆（共 ${active.length} 段）\n${memoryBody}`);
  }

  if (tailSection) {
    sections.push(tailSection);
  }

  return sections.join('\n\n');
}

function sampleQueryForRecall(text: string): string {
  if (text.length <= MAX_RECALL_QUERY_SAMPLE_CHARS) return text;
  const headCount = 500;
  const tailCount = MAX_RECALL_QUERY_SAMPLE_CHARS - headCount;
  return `${text.slice(0, headCount)}\n${text.slice(text.length - tailCount)}`;
}

function extractRecallTerms(rawText: string): string[] {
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

export function recallNativeRelevantHistory(queryText: string,
  session: NativeConversation | undefined,
  pathOverride?: NativeConversationMessage[]): NativeRecalledMemoryResult | null {
  const trimmedQuery = queryText.trim();
  if (!trimmedQuery || !session || !session.compactions || session.compactions.length === 0) {
    return null;
  }
  const rounds = extractNativeContextRounds(session, pathOverride);
  const active = resolveActiveNativeCompactions(rounds, session.compactions);
  if (active.length === 0) return null;

  const covered: CoveredRecallEntry[] = [];
  const coveredIndexes = new Set<number>();
  const allKeywords = new Set<string>();

  for (const item of active) {
    for (const kw of item.span.keywords ?? []) {
      allKeywords.add(kw.toLowerCase());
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
        docLower: `${userText}\n${replyText}`.toLowerCase(),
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
  const tailLower = tailParts.join('\n').toLowerCase();
  const hasIntent = RECALL_INTENT_REGEX.test(trimmedQuery);
  const queryTerms = extractRecallTerms(trimmedQuery);
  if (queryTerms.length === 0) return null;

  const hitIndexKeyword = queryTerms.some((term: string): boolean => {
    const lower = term.toLowerCase();
    return allKeywords.has(lower) && tailLower.indexOf(lower) < 0;
  });
  if (!hasIntent && !hitIndexKeyword) return null;

  const totalCovered = covered.length;
  const maxDf = Math.max(3, Math.floor(totalCovered * 0.12));
  const usefulTerms: WeightedRecallTerm[] = [];

  for (const term of queryTerms) {
    const lower = term.toLowerCase();
    let df = 0;
    for (const entry of covered) {
      if (entry.docLower.indexOf(lower) >= 0) df += 1;
    }
    if (df > 0 && df <= maxDf) {
      const idf = Math.log((totalCovered + 1) / (df + 0.5)) + 0.5;
      const lengthBoost = term.length >= 3 ? 1.5 : 1.0;
      const indexBoost = allKeywords.has(lower) ? 1.6 : 1.0;
      const tailPenalty = tailLower.indexOf(lower) >= 0 ? 0.35 : 1.0;
      usefulTerms.push({ lower: lower, weight: idf * lengthBoost * indexBoost * tailPenalty });
    }
  }
  if (usefulTerms.length === 0) return null;

  const scored: ScoredRecallEntry[] = [];
  for (const entry of covered) {
    if (alreadyRecalledInTail.has(entry.roundNumber)) continue;
    let score = 0;
    for (const t of usefulTerms) {
      if (entry.docLower.indexOf(t.lower) >= 0) score += t.weight;
    }
    if (score > 0) {
      scored.push({ entry: entry, score: score });
    }
  }

  scored.sort((a: ScoredRecallEntry, b: ScoredRecallEntry): number => b.score - a.score);
  const threshold = totalCovered >= 30 ? 8.0 : 4.2;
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

interface NativeCompactionMessageSnapshot {
  id: string;
  role: string;
  status?: string;
  stopReason?: string;
  content: string;
  offset: number;
  attachments: string;
}

// A batch owns only its own successful writes. Switching versions, editing or
// restoring a memory, or replacing an original while a model is running invalidates
// the outstanding work. Retain immutable strings without serializing whole chapters.
export class NativeCompactionCommitGuard {
  private readonly sessionId: string;
  private readonly path: NativeCompactionMessageSnapshot[];
  private revision: number;
  private snapshots: string;
  private readonly replaced: Set<string> = new Set<string>();

  constructor(session: NativeConversation) {
    this.sessionId = session.id;
    this.revision = session.compactionsUpdatedAt ?? 0;
    this.snapshots = JSON.stringify(session.compactions ?? []);
    this.path = visibleMessages(session).map((message: NativeConversationMessage): NativeCompactionMessageSnapshot => ({
      id: message.id, role: message.role, status: message.status, stopReason: message.stopReason,
      content: message.content, offset: message.toolTimeline?.answerOffset ?? 0,
      attachments: JSON.stringify(message.files ?? []),
    }));
  }

  matches(session: NativeConversation): boolean {
    if (session.id !== this.sessionId || session.unloaded || session.unreadable ||
      (session.compactionsUpdatedAt ?? 0) !== this.revision ||
      JSON.stringify(session.compactions ?? []) !== this.snapshots) return false;
    const path = visibleMessages(session);
    if (path.length !== this.path.length) return false;
    for (let i = 0; i < path.length; i++) {
      const message = path[i];
      const expected = this.path[i];
      if (message.id !== expected.id || message.role !== expected.role || message.status !== expected.status ||
        message.stopReason !== expected.stopReason || message.content !== expected.content ||
        (message.toolTimeline?.answerOffset ?? 0) !== expected.offset ||
        JSON.stringify(message.files ?? []) !== expected.attachments) return false;
    }
    return true;
  }

  commit(session: NativeConversation, span: NativeCompactionSpan, target: NativeCompactionTarget,
    replaceRestored: boolean): NativeConversation | undefined {
    if (!this.matches(session) || target.startMessageId !== span.startMessageId ||
      target.endMessageId !== span.endMessageId) return undefined;
    const rounds = extractNativeContextRounds(session);
    const start = target.startRoundNumber - 1;
    const end = target.endRoundNumber - 1;
    if (rounds[start]?.question.id !== span.startMessageId || rounds[end]?.reply.id !== span.endMessageId ||
      resolveActiveNativeCompactions(rounds, session.compactions).some((item: NativeResolvedCompaction): boolean =>
        item.startRoundIndex <= end && item.endRoundIndex >= start)) return undefined;
    if (replaceRestored) {
      for (let i = start; i <= end; i++) this.replaced.add(rounds[i].question.id);
    }
    const coveredBackups = new Set<string>();
    if (replaceRestored) {
      for (const item of resolveDisabledNativeCompactions(rounds, session.compactions)) {
        let covered = true;
        for (let i = item.startRoundIndex; i <= item.endRoundIndex; i++) {
          if (!this.replaced.has(rounds[i].question.id)) {
            covered = false;
            break;
          }
        }
        if (covered) coveredBackups.add(item.span.id);
      }
    }
    const remaining = session.compactions?.filter((item: NativeCompactionSpan): boolean =>
      item.disabled !== true || !coveredBackups.has(item.id));
    const next = updateConversationCompactions(session, upsertNativeCompactionSpan(span, remaining));
    this.revision = next.compactionsUpdatedAt ?? 0;
    this.snapshots = JSON.stringify(next.compactions ?? []);
    return next;
  }
}

export function upsertNativeCompactionSpan(span: NativeCompactionSpan,
  existing: NativeCompactionSpan[] | undefined,
  purgeDisabled: boolean = false): NativeCompactionSpan[] {
  const list: NativeCompactionSpan[] = [];
  for (const item of existing ?? []) {
    if (purgeDisabled && item.disabled === true && item.startMessageId === span.startMessageId &&
      item.endMessageId === span.endMessageId) continue;
    list.push(copyCompactionSpan(item));
  }
  const clean = copyCompactionSpan(span);
  clean.disabled = undefined;
  const idx = list.findIndex((s: NativeCompactionSpan): boolean =>
    s.id === clean.id || (s.disabled !== true && s.startMessageId === clean.startMessageId &&
      s.endMessageId === clean.endMessageId));
  if (idx >= 0) {
    list[idx] = clean;
  } else {
    list.push(clean);
  }
  return list;
}

export function updateNativeCompactionSummary(spanId: string, newSummary: string,
  existing: NativeCompactionSpan[] | undefined): NativeCompactionMutationResult {
  if (!existing || existing.length === 0) return { spans: existing, count: 0 };
  const trimmed = newSummary.trim();
  if (!trimmed) return { spans: existing, count: 0 };
  let count = 0;
  const next: NativeCompactionSpan[] = existing.map((item: NativeCompactionSpan): NativeCompactionSpan => {
    if (item.id !== spanId) return copyCompactionSpan(item);
    const updated = copyCompactionSpan(item);
    updated.summary = trimmed;
    updated.summaryTokensEstimate = estimateNativeTextTokens(trimmed);
    updated.updatedAt = Date.now();
    count += 1;
    return updated;
  });
  return { spans: next, count: count };
}

export function disableNativeCompactionSpan(spanId: string,
  existing: NativeCompactionSpan[] | undefined): NativeCompactionMutationResult {
  if (!existing || existing.length === 0) return { spans: existing, count: 0 };
  let count = 0;
  const next: NativeCompactionSpan[] = existing.map((item: NativeCompactionSpan): NativeCompactionSpan => {
    const cloned = copyCompactionSpan(item);
    if (cloned.id === spanId && cloned.disabled !== true) {
      cloned.disabled = true;
      count += 1;
    }
    return cloned;
  });
  return { spans: next, count: count };
}

export function disableAllNativeCompactionSpans(
  existing: NativeCompactionSpan[] | undefined): NativeCompactionMutationResult {
  if (!existing || existing.length === 0) return { spans: existing, count: 0 };
  let count = 0;
  const next: NativeCompactionSpan[] = existing.map((item: NativeCompactionSpan): NativeCompactionSpan => {
    const cloned = copyCompactionSpan(item);
    if (cloned.disabled !== true) {
      cloned.disabled = true;
      count += 1;
    }
    return cloned;
  });
  return { spans: next, count: count };
}

export function enableDisabledNativeCompactionSpans(
  existing: NativeCompactionSpan[] | undefined): NativeCompactionMutationResult {
  if (!existing || existing.length === 0) return { spans: existing, count: 0 };
  let count = 0;
  const next: NativeCompactionSpan[] = existing.map((item: NativeCompactionSpan): NativeCompactionSpan => {
    const cloned = copyCompactionSpan(item);
    if (cloned.disabled === true) {
      cloned.disabled = undefined;
      count += 1;
    }
    return cloned;
  });
  return { spans: next, count: count };
}

export function exportSelectedNativeRoundsMarkdown(session: NativeConversation,
  roundIndices: number[], locale: NativeLocale): string {
  const rounds = extractNativeContextRounds(session);
  const validIndices: number[] = roundIndices
    .filter((idx: number): boolean => idx >= 0 && idx < rounds.length)
    .sort((a: number, b: number): number => a - b);
  const isEn = locale === 'en-US';
  const title = session.title.trim() ? session.title.trim() : (isEn ? 'Untitled Chat' : '未命名对话');
  const lines: string[] = [`# ${title}`, ''];
  for (const idx of validIndices) {
    const round = rounds[idx];
    lines.push(isEn ? `## Round ${idx + 1}` : `## 第 ${idx + 1} 轮`, '');
    lines.push(isEn ? '### User' : '### 用户');
    const qText = round.question.content.trim();
    lines.push(qText ? qText : (isEn ? '*(Attachment)*' : '*（附件）*'), '');
    lines.push(isEn ? '### Assistant' : '### 助手');
    lines.push(assistantContextText(round.reply).trim(), '');
  }
  return lines.join('\n');
}

export function buildFilteredConversationForRounds(session: NativeConversation,
  roundIndices: number[], locale: NativeLocale): NativeConversation | null {
  const rounds = extractNativeContextRounds(session);
  const validIndices: number[] = roundIndices
    .filter((idx: number): boolean => idx >= 0 && idx < rounds.length)
    .sort((a: number, b: number): number => a - b);
  if (validIndices.length === 0) return null;

  const pickedMessages: NativeConversationMessage[] = [];
  for (let i = 0; i < validIndices.length; i++) {
    const round = rounds[validIndices[i]];
    const prevReplyId: string | null = pickedMessages.length > 0
      ? pickedMessages[pickedMessages.length - 1].id
      : null;
    const userNode: NativeConversationMessage = {
      id: round.question.id,
      role: 'user',
      content: round.question.content,
      reasoning: round.question.reasoning,
      createdAt: round.question.createdAt,
      parentId: prevReplyId,
      selectedChildId: round.reply.id,
      files: round.question.files,
    };
    if (pickedMessages.length > 0) {
      pickedMessages[pickedMessages.length - 1].selectedChildId = userNode.id;
    }
    const replyNode: NativeConversationMessage = {
      id: round.reply.id,
      role: 'assistant',
      content: round.reply.content,
      reasoning: round.reply.reasoning,
      createdAt: round.reply.createdAt,
      parentId: userNode.id,
      selectedChildId: undefined,
      status: round.reply.status,
      model: round.reply.model,
      stopReason: round.reply.stopReason,
      thinking: round.reply.thinking,
      search: round.reply.search,
      sources: round.reply.sources,
      citations: round.reply.citations,
      toolTimeline: round.reply.toolTimeline,
      readLinks: round.reply.readLinks,
      prefillBlocks: round.reply.prefillBlocks,
    };
    pickedMessages.push(userNode, replyNode);
  }

  const isEn = locale === 'en-US';
  const baseTitle = session.title.trim() ? session.title.trim() : (isEn ? 'Chat' : '对话');
  const exportTitle = validIndices.length === rounds.length
    ? baseTitle
    : (isEn ? `${baseTitle} (${validIndices.length} rounds)` : `${baseTitle}（选段 ${validIndices.length} 轮）`);

  return {
    id: util.generateRandomUUID(true),
    title: exportTitle,
    createdAt: session.createdAt,
    updatedAt: Date.now(),
    rootMessageId: pickedMessages[0].id,
    messages: pickedMessages,
    archiveJson: session.archiveJson,
    archiveSessionId: session.archiveSessionId,
  };
}

export function acceptNativeCompactionSummary(target: NativeCompactionTarget, source: 'auto' | 'manual',
  rawText: string, stopReason: string): NativeCompactionSpan {
  const parsed = parseNativeSummaryAndKeywords(rawText);
  const tokens = estimateNativeTextTokens(parsed.summary);
  if (stopReason === 'max_tokens') throw new NativeCompactionRejection('truncated', tokens);
  if (stopReason !== 'end_turn') throw new NativeCompactionRejection('incomplete', tokens);
  const body = parsed.summary.replace(/<!--[\s\S]*?-->/g, '').trim();
  if (!/[\p{L}\p{N}]/u.test(body) || /<!--\s*KEYWORDS\s*[:：]/i.test(body) || /<think>/i.test(body)) {
    throw new NativeCompactionRejection('invalid', tokens);
  }
  const now = Date.now();
  const span: NativeCompactionSpan = {
    id: util.generateRandomUUID(true),
    startMessageId: target.startMessageId,
    endMessageId: target.endMessageId,
    coveredRounds: target.rounds.length,
    originalTokensEstimate: target.originalTokensEstimate,
    summaryTokensEstimate: tokens,
    title: target.title,
    summary: parsed.summary,
    keywords: parsed.keywords.length > 0 ? parsed.keywords : undefined,
    createdAt: now,
    updatedAt: now,
    source: source,
  };
  // Compare the existing prompt wrapper and acknowledgment with the original
  // turns, using the same estimator and per-pair overhead on both sides.
  const carried = selectCarriedNativeAttachmentsBySpan(target.rounds,
    [{ span: span, startRoundIndex: 0, endRoundIndex: target.rounds.length - 1 }]).get(0);
  const pair = toNativeCompactionMessagePair(span, carried);
  const projected = estimateNativeTextTokens(pair.userText) + estimateNativeTextTokens(pair.assistantText) + 16;
  if (projected >= target.originalTokensEstimate) throw new NativeCompactionRejection('no_savings', tokens);
  return span;
}

export class NativeCompactionRunner {
  private aborted: boolean = false;
  private readonly activeClients: Set<NativeChatClient> = new Set<NativeChatClient>();
  private readonly pending: Set<() => void> = new Set<() => void>();

  abort(): void {
    this.aborted = true;
    this.activeClients.forEach((client: NativeChatClient): void => {
      client.cancel();
    });
    this.activeClients.clear();
    this.pending.forEach((wake: () => void): void => wake());
    this.pending.clear();
  }

  isAborted(): boolean {
    return this.aborted;
  }

  private sleepMs(ms: number): Promise<void> {
    if (ms <= 0 || this.aborted) return Promise.resolve();
    return new Promise<void>((resolve): void => {
      const wake = (): void => {
        clearTimeout(timer);
        this.pending.delete(wake);
        resolve();
      };
      const timer = setTimeout(wake, ms);
      this.pending.add(wake);
    });
  }

  private async summarizeTarget(
    baseConfig: NativeChatConfig,
    target: NativeCompactionTarget,
    source: 'auto' | 'manual',
    readAttachmentText?: (file: NativeAttachment) => Promise<string | null>,
    isCurrent?: () => boolean
  ): Promise<NativeCompactionSpan> {
    let extractedFileTexts: Map<string, string> | undefined = undefined;
    if (readAttachmentText) {
      const textMap = new Map<string, string>();
      let remainingChars = MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK;
      for (const round of target.rounds) {
        if (remainingChars <= 256) break;
        const files = round.question.files ?? [];
        for (const file of files) {
          if (this.aborted) throw new Error('aborted');
          if (remainingChars <= 256) break;
          if (file.isImage || textMap.has(file.id)) continue;
          try {
            let stopRead: () => void = (): void => {};
            const canceled = new Promise<string | null>((resolve): void => {
              stopRead = (): void => { resolve(null); };
            });
            this.pending.add(stopRead);
            let text: string | null;
            try {
              text = await Promise.race([readAttachmentText(file), canceled]);
            } finally {
              this.pending.delete(stopRead);
            }
            if (text && text.trim()) {
              const trimmed = text.trim();
              textMap.set(file.id, trimmed);
              remainingChars = Math.max(0, remainingChars - Math.min(trimmed.length, MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE));
            }
          } catch {
            // Never let a single unreadable attachment abort compaction.
          }
        }
      }
      if (textMap.size > 0) {
        extractedFileTexts = textMap;
      }
    }
    if (this.aborted) throw new Error('aborted');
    const promptContent = formatTranscriptForNativeCompaction(target, extractedFileTexts);
    let lastErr: Error | undefined = undefined;
    for (let attempt = 0; attempt < 3; attempt++) {
      if (this.aborted) {
        throw new Error('aborted');
      }
      if (isCurrent && !isCurrent()) throw new NativeCompactionRejection('changed');
      const client = new NativeChatClient();
      this.activeClients.add(client);
      let rawText = '';
      try {
        const config: NativeChatConfig = {
          baseUrl: baseConfig.baseUrl,
          apiKey: baseConfig.apiKey,
          model: baseConfig.model,
          protocol: baseConfig.protocol,
          accountToken: baseConfig.accountToken,
          system: systemPromptForCompactionScene(target.scene),
          thinking: false,
          openAIIncludeThinking: true,
          search: false,
          omitExtended: true,
          requestTitle: false,
        };
        const promptMsg: NativeChatMessage = {
          role: 'user',
          content: promptContent,
        };
        const outcome = await client.send(config, [promptMsg], (content: string, _reasoning: string): void => {
          if (content) {
            rawText += content;
          }
        });
        if (this.aborted) {
          throw new Error('aborted');
        }
        return acceptNativeCompactionSummary(target, source, rawText, outcome.stopReason);
      } catch (err) {
        lastErr = err instanceof Error ? err : new Error('compaction_failed');
        if (this.aborted || err instanceof NativeCompactionRejection) throw lastErr;
        if (rawText || (err instanceof NativeModelError && (err.receivedContent ||
          err.kind === 'interrupted' || err.kind === 'protocol'))) {
          throw new NativeCompactionRejection('incomplete', estimateNativeTextTokens(rawText));
        }
        const status = err instanceof NativeModelError ? err.status : undefined;
        const nonRetryable = status === 400 || status === 401 || status === 402 || status === 413 ||
          (err instanceof NativeModelError && err.inputLimit);
        if (nonRetryable || attempt >= 2) {
          throw lastErr;
        }
        const delayMs = status === 429
          ? (attempt === 0 ? 2500 : 5000)
          : (attempt === 0 ? 1500 : 3500);
        await this.sleepMs(delayMs);
      } finally {
        this.activeClients.delete(client);
      }
    }
    throw lastErr ?? new Error('compaction_failed');
  }

  async runTargets(
    baseConfig: NativeChatConfig,
    initialTargets: NativeCompactionTarget[],
    source: 'auto' | 'manual',
    onSpanCompleted: (span: NativeCompactionSpan, target: NativeCompactionTarget) => boolean,
    onProgress?: (progress: NativeCompactionProgress) => void,
    getLivePreviousSummaries?: (beforeRoundIndex: number) => NativeCompactionSpan[],
    readAttachmentText?: (file: NativeAttachment) => Promise<string | null>,
    onBlock?: (result: NativeCompactionBlockResult) => void,
    isCurrent?: () => boolean
  ): Promise<NativeCompactionOutcome> {
    if (initialTargets.length === 0) {
      return { status: 'empty', succeeded: 0, failed: 0, total: 0 };
    }
    const queue: NativeCompactionTarget[] = initialTargets.slice();
    let totalCount = queue.length;
    let doneCount = 0;
    let succeeded = 0;
    let failed = 0;
    let stopScheduling = false;
    let firstErrorCode: number | undefined = undefined;
    let firstFailure: NativeCompactionFailure | undefined = undefined;
    const reportBlock = (target: NativeCompactionTarget,
      result: NativeCompactionFailure | 'accepted' | 'aborted' | 'skipped', tokens: number = 0): void => {
      onBlock?.({ start: target.startRoundNumber, end: target.endRoundNumber, original: target.originalTokensEstimate,
        summary: tokens, result: result });
    };

    onProgress?.({ done: 0, total: totalCount });

    const processOne = async (rawTarget: NativeCompactionTarget): Promise<void> => {
      const livePrev = rawTarget.strippedPreviousSummaries === true
        ? []
        : (getLivePreviousSummaries ? getLivePreviousSummaries(rawTarget.startRoundNumber - 1) : rawTarget.previousSummaries);
      const nextTarget: NativeCompactionTarget = {
        rounds: rawTarget.rounds,
        startMessageId: rawTarget.startMessageId,
        endMessageId: rawTarget.endMessageId,
        startRoundNumber: rawTarget.startRoundNumber,
        endRoundNumber: rawTarget.endRoundNumber,
        scene: rawTarget.scene,
        title: rawTarget.title,
        originalTokensEstimate: rawTarget.originalTokensEstimate,
        previousSummaries: livePrev,
        strippedPreviousSummaries: rawTarget.strippedPreviousSummaries,
      };
      try {
        const span = await this.summarizeTarget(baseConfig, nextTarget, source, readAttachmentText, isCurrent);
        if (this.aborted) {
          reportBlock(nextTarget, 'aborted');
          return;
        }
        if (!onSpanCompleted(span, nextTarget)) throw new NativeCompactionRejection('changed', span.summaryTokensEstimate);
        succeeded += 1;
        doneCount += 1;
        reportBlock(nextTarget, 'accepted', span.summaryTokensEstimate);
        onProgress?.({ done: doneCount, total: totalCount });
      } catch (err) {
        if (this.aborted) {
          reportBlock(nextTarget, 'aborted');
          return;
        }
        const status = err instanceof NativeModelError ? err.status : undefined;
        const isPayloadTooLarge = status === 400 || status === 413 ||
          (err instanceof NativeModelError && err.inputLimit);
        if (isPayloadTooLarge) {
          const split = splitNativeCompactionTarget(nextTarget);
          if (split) {
            queue.unshift(split.left, split.right);
            totalCount += 1;
            onProgress?.({ done: doneCount, total: totalCount });
            return;
          }
          if (nextTarget.strippedPreviousSummaries !== true && nextTarget.previousSummaries.length > 0) {
            const stripped: NativeCompactionTarget = {
              rounds: nextTarget.rounds,
              startMessageId: nextTarget.startMessageId,
              endMessageId: nextTarget.endMessageId,
              startRoundNumber: nextTarget.startRoundNumber,
              endRoundNumber: nextTarget.endRoundNumber,
              scene: nextTarget.scene,
              title: nextTarget.title,
              originalTokensEstimate: nextTarget.originalTokensEstimate,
              previousSummaries: [],
              strippedPreviousSummaries: true,
            };
            queue.unshift(stripped);
            return;
          }
        }
        const reason: NativeCompactionFailure = err instanceof NativeCompactionRejection ? err.reason : 'failed';
        if (status === 401 || status === 402 || reason === 'changed') {
          stopScheduling = true;
        }
        reportBlock(nextTarget, reason, err instanceof NativeCompactionRejection ? err.tokens : 0);
        failed += 1;
        doneCount += 1;
        if (firstErrorCode === undefined && status !== undefined) {
          firstErrorCode = status;
        }
        if (firstFailure === undefined) firstFailure = reason;
        onProgress?.({ done: doneCount, total: totalCount });
      }
    };

    const worker = async (): Promise<void> => {
      while (!this.aborted && !stopScheduling) {
        const nextTarget = queue.shift();
        if (!nextTarget) break;
        await processOne(nextTarget);
      }
    };

    if (initialTargets.length <= 3) {
      await worker();
    } else {
      while (!this.aborted && !stopScheduling && queue.length > 0 && queue[0].startRoundNumber === 1) {
        const opening = queue.shift();
        if (!opening) break;
        await processOne(opening);
        if (succeeded > 0) break;
      }
      if (!this.aborted && !stopScheduling && queue.length > 0) {
        const workerCount = Math.min(BATCH_COMPACT_CONCURRENCY, Math.max(1, queue.length));
        const workers: Promise<void>[] = [];
        for (let i = 0; i < workerCount; i++) {
          workers.push(worker());
        }
        await Promise.all(workers);
      }
    }

    for (const skipped of queue) reportBlock(skipped, this.aborted ? 'aborted' : 'skipped');
    if (this.aborted) {
      return { status: 'aborted', succeeded: succeeded, failed: failed, total: totalCount };
    }
    const finalStatus: NativeCompactionOutcomeStatus =
      succeeded > 0 && failed === 0 ? 'success'
        : (succeeded > 0 ? 'partial' : 'failed');
    return {
      status: finalStatus,
      succeeded: succeeded,
      failed: failed,
      total: totalCount,
      errorCode: firstErrorCode,
      failureReason: firstFailure,
    };
  }
}
