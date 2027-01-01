/**
 * 模块职责：HarmonyOS 长对话上下文记忆压缩（Context Compaction）核心算法、状态统计、投影组装、跨会话交接（Handoff）与并发摘要执行器，并提供整会话/多会话/自选轮次的 Markdown 导出格式化（含深度思考与发送时间导出选项）。
 * 调用链与依赖：
 * - 上游由聊天请求编排器（`NativeReplyStream.ets` 等）、记忆管理面板（`NativeContextMemorySheet.ets`）及会话导出/新建衔接流程调用；
 * - 下游依赖 `NativeChatClient.ets`（发起无思考/无联网的模型摘要请求）、`NativeConversation.ets`、`NativeContextRecall.ets`（被覆盖历史按需召回）、`NativeCompactionRecovery.ets`（错误分类与二分拆块决策）、`NativeDocumentExcerpt.ets` 与 `NativeBackupZip.ets`。
 * 核心约束：
 * 1. 非破坏性投影：所有压缩跨度（`NativeCompactionSpan`）仅存储于 `session.compactions`，绝不篡改或删除原始消息树节点；禁用记忆即可无损恢复原文上下文。
 * 2. 尾部保护与硬性规则保真：自动压缩固定保护末尾 `PROTECTED_TAIL_ROUNDS`（8 轮）不压缩；从被压缩轮次中按规则信号优先级携带最多 4 份文档与 6 张图片（预留最早规则图槽位）随 `<context_memory>` 透传。
 * 3. 并发提交一致性：`NativeCompactionCommitGuard` 在压缩启动时快照当前可见分支与既有记忆版本；若用户在后台压缩期间切换分支、编辑消息或修改记忆，拒绝过期摘要落盘。
 * 4. Token 估算校准：针对中文 BPE 分词器校准（CJK 0.65 / 其他 0.3 tokens/char），防止 <32K 会话过早误触发 1M 长窗口路由；若包装后的压缩摘要未实现净节省则抛出 `no_savings` 拒绝采纳。
 */
import { util } from '@kit.ArkTS';
import { extractNativeWordXmlPlainText } from './NativeBackupZip';
import { importedAttachmentContentVersion, nativeArchivedReplyTemplate } from './NativeChatBackup';
import { NativeAttachment, NativeDocumentTextReadResult } from './NativeChatAttachments';
import { NativeChatClient, NativeModelError } from './NativeChatClient';
import type { NativeChatConfig, NativeChatMessage } from './NativeChatClient';
import {
  copyCompactionSpan,
  copyMessage,
  NativeCompactionSpan,
  NativeConversation,
  NativeConversationMessage,
  updateConversationCompactions,
  usableNativeReplyText,
  visibleMessages,
} from './NativeConversation';
import { NativeLocale } from './NativeLocation';
import { assistantContextText, recallCoveredNativeRounds } from './NativeContextRecall';
import { boundedNativeExcerpt } from './NativeDocumentExcerpt';
import { NativeDocumentRequest, nativeDeclinedDocumentRound, nativeDocumentComparison, nativeDocumentOptOut,
  requestedNativeDocument } from './NativeDocumentRecall';
import { NativeCompactionRejection, nativeCompactionRecovery, nativeUncoveredRoundRanges } from './NativeCompactionRecovery';
import type { NativeCompactionBlockResult, NativeCompactionFailure } from './NativeCompactionRecovery';

export type { NativeCompactionBlockResult, NativeCompactionFailure };
export { nativeUncoveredRoundRanges };

export { extractNativeWordXmlPlainText, assistantContextText };

/** 会话场景分类：`creative`（小说创作/角色扮演）与 `general`（通用问答/技术协作），决定压缩系统提示词与结构模板。 */
export type NativeConversationScene = 'creative' | 'general';

/** 由一问（`user`）一答（可用 `assistant` 回复）配对组成的单个有效上下文轮次（1-based 编号）。 */
export interface NativeContextRound {
  roundNumber: number;
  question: NativeConversationMessage;
  reply: NativeConversationMessage;
}

/** 已对齐到当前可见分支轮次下标区间 `[startRoundIndex, endRoundIndex]` 的解析态压缩跨度。 */
export interface NativeResolvedCompaction {
  span: NativeCompactionSpan;
  startRoundIndex: number;
  endRoundIndex: number;
}

/** 发送给模型的投影上下文单元：可以是替代多轮原文的 `compaction` 记忆块（含随附规则附件），或未压缩的原始 `round`。 */
export interface NativeProjectedContextItem {
  kind: 'compaction' | 'round';
  span?: NativeCompactionSpan;
  carriedFiles?: NativeAttachment[];
  anchorFiles?: NativeAttachment[];
  requestedAnchor?: boolean;
  round?: NativeContextRound;
}

/** 待执行模型摘要的单个分块压缩任务目标描述。 */
export interface NativeCompactionTarget {
  sessionId?: string;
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

/** 当前会话分支的上下文容量、压缩覆盖率、Token 压力与自动/手动压缩可执行性统计快照。 */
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

/** 从已压缩轮次中按关键词/意图检索召回的局部原文切片结果。 */
export interface NativeRecalledMemoryResult {
  blockText: string;
  roundNumbers: number[];
  spanTitles: string[];
}

/** 批量压缩任务进度通知载荷（已完成分块数 / 总分块数）。 */
export interface NativeCompactionProgress {
  done: number;
  total: number;
}

/** 压缩任务整体结束状态枚举。 */
export type NativeCompactionOutcomeStatus = 'success' | 'partial' | 'empty' | 'busy' | 'aborted' | 'failed';

/** 批量或自动压缩运行完成后的汇总结果报告。 */
export interface NativeCompactionOutcome {
  status: NativeCompactionOutcomeStatus;
  succeeded: number;
  failed: number;
  skipped: number;
  uncovered: NativeCompactionBlockResult[];
  total: number;
  errorCode?: number;
  failureReason?: NativeCompactionFailure;
}

interface NativeEligibleRuleDoc {
  file: NativeAttachment;
  text: string;
  contentVersion: string;
}

interface NativeCompactionWork {
  target: NativeCompactionTarget;
  rejectedBytes?: number;
  sentBytes?: number;
  /** 摘要被验收前仅暂存于本任务内的完整规则候选原文；只有 `onSpanCompleted` 成功后才写入全局锚定缓存。 */
  eligibleRuleTexts?: Map<string, NativeEligibleRuleDoc>;
}

/** 压缩跨度集合增删改操作的结果包装（更新后的跨度数组与实际变更条数）。 */
export interface NativeCompactionMutationResult {
  spans: NativeCompactionSpan[] | undefined;
  count: number;
}

/** 超限压缩目标二分拆分后的左右子目标对。 */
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
  docTypes?: Record<string, string>;
}

/** 注入模型请求消息列表时的伪造历史问答对（`<context_memory>` 用户块 + 助手确认回复）。 */
export interface NativeCompactionMessagePair {
  userText: string;
  assistantText: string;
}

interface CarriedAttachmentCandidate {
  spanIndex: number;
  roundIndex: number;
  fileOrder: number;
  firstRound: number;
  firstOrder: number;
  firstId: string;
  priority: number;
  file: NativeAttachment;
}

/** The camera roll and request builder need the same admitted source positions.
 * Alternatives contain only verified copies of an already selected image. */
export interface NativeCarriedImageOptions {
  origins?: Map<string, string>;
  candidates?: NativeAttachment[];
  alternatives?: Set<string>;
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
export const MAX_PROTECTED_OPENING_RULE_IMAGES: number = 4;
export const MAX_CARRIED_PLAIN_TEXT_DOC_BYTES: number = 40 * 1024;
export const MAX_CARRIED_RULE_TEXT_DOC_BYTES: number = 200 * 1024;
export const MAX_CARRIED_RICH_DOC_BYTES: number = 5 * 1024 * 1024;
export const MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE: number = 6_000;
export const MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK: number = 16_000;
/** 静态规则原文读取与缓存上限（UTF-16 字符）：足以完整容纳 15000 个非空白字符并保留格式空白，同时限制常驻内存。 */
export const MAX_COMPACTION_DOC_SOURCE_CHARS: number = 64_000;
/** 单次投影最多静态锚定的规则原文份数；超出时优先保留最新生效的规则。 */
export const MAX_VERBATIM_RULE_ANCHOR_DOCS: number = 3;
/** 单次投影静态锚定规则原文的总字符预算（按去除首尾空白后的 UTF-16 长度计）。 */
export const MAX_VERBATIM_RULE_ANCHOR_CHARS: number = 16_000;

export const RULE_ATTACHMENT_SIGNAL_REGEX: RegExp =
  /格式|规则|设定|人设|模板|注意事项|禁忌|文风|字数|环境描写|提示词|指令|世界观|角色卡|大纲|禁止|切记|规范|遵守|strict|rule|format|prompt|style|guideline/i;
const DOC_CLASSIFICATION_EXCLUDED_EXTS: Set<string> = new Set<string>(['xlsx', 'xls', 'csv', 'tsv', 'jsonl', 'log']);
const VALID_DOC_CLASSIFICATION: RegExp = /^(?:rule_or_persona|reference|one_off|rule_replace:[^\s"']{1,200})$/;
const MIN_DOC_CLASSIFY_NON_WS_CHARS: number = 50;
const MAX_DOC_CLASSIFY_NON_WS_CHARS: number = 15_000;
const MAX_VERBATIM_DOC_CACHE_ENTRIES: number = 128;
const TRUNCATION_MARKERS: string[] = [
  '…[中间部分已省略]…', '...[中间部分已省略', '...[中间内容已省略', '...[已截断',
];
interface VerbatimRuleDocCacheEntry {
  sessionId: string;
  fileId: string;
  archiveId: string;
  text: string;
  contentVersion: string;
  reliable: boolean;
}

const verbatimRuleDocCache: Map<string, VerbatimRuleDocCacheEntry> = new Map<string, VerbatimRuleDocCacheEntry>();
const RULE_REPLY_ACK_REGEX: RegExp =
  /明白|收到|好的|严格遵守|严格按照|遵循|按照.{0,8}格式|记住|规则|要求|设定|环境描写|已了解/;
const PLAIN_TEXT_DOC_EXTS: Set<string> = new Set<string>([
  'txt', 'md', 'markdown', 'mkd', 'json', 'json5', 'jsonl', 'csv', 'tsv',
  'yaml', 'yml', 'toml', 'ini', 'cfg', 'conf', 'log', 'xml', 'html', 'htm',
  'srt', 'vtt', 'rst', 'adoc', 'org',
]);

const EXPRESSIVE_SCENE_REGEX: RegExp =
  /(?:续写|创作|改写|写一段).{0,18}(?:短篇|散文|独白|对白|校园|都市|人物|故事|叙事|片段)|(?:陪我聊聊|陪陪我|想找人倾诉|能听我说说|需要你安慰|想有人陪)|(?:write|continue).{0,12}(?:short story|fiction|dialogue|scene)/i;
const CREATIVE_SCENE_REGEX: RegExp =
  /角色扮演|扮演|人设|世界观|小说|剧情|伏笔|口癖|第一章|第一卷|章节|主控|设定|修仙|穿越|重生|「[^」]{2,}」|『[^』]{2,}』|(?:他|她)[^。\n]{0,12}(?:说道|低声|轻笑|皱眉|冷声|问道)/g;

const KEYWORDS_LINE_REGEX: RegExp = /\n*<!--\s*KEYWORDS\s*[:：]\s*([^\n]*?)\s*-->\s*$/i;

const SYSTEM_PROMPT_CREATIVE: string =
  '你是一位专业的小说编辑与剧情档案员，擅长为长篇写作与角色扮演整理高保真、低幻觉的记忆档案。\n' +
  '你必须严格遵守以下规则：\n' +
  '1. 忠实原文：严禁编造、脑补对话中未发生的事件、台词或心理活动。\n' +
  '2. 保留专有名词：保留姓名、称呼、代词、地点、组织、道具与口癖。只沿用明确的性别与身份，不按姓名或刻板印象推断。\n' +
  '3. 分清指令与创作意图。明确的格式、字数、视角、禁忌和附件硬性约束原样保留。用自然语言保留语气、情感边界、节奏与示例，不把散文或偏好改写成命令。\n' +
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

/** 构造空会话或未加载会话对应的零值上下文统计对象。 */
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

/**
 * 生成仅包含派生计数的脱敏上下文诊断摘要字符串（供问题反馈日志使用，绝不序列化用户正文或附件名）。
 */
// Diagnostics deliberately accept only derived counts. Do not serialize message,
// attachment or compaction objects into the feedback store.
export function nativeContextDiagnostics(stats: NativeContextStats): string {
  const input = stats.latestRequestInputTokens;
  const source = input === undefined ? 'unreported' : (stats.latestRequestPredatesCompaction ? 'previous' : 'current');
  return `P=${stats.estimatedProjectedTokens} U=${input ?? 'unknown'} usage=${source} display=local` +
    ` covered=${stats.compactedRounds} gaps=${stats.uncoveredGapRounds} tail=${stats.retainedTailRounds}`;
}

/** 生成请求附件引用计数的脱敏诊断字符串。 */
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

/** 根据上下文窗口压力比例与自动压缩开关状态返回状态指示色（十六进制颜色码）。 */
export function nativeContextStatusColor(pressure: number, autoCompactOn: boolean = false): string {
  if (pressure >= 0.9) return '#EF4444';
  if (pressure >= 0.75) return '#F97316';
  if (pressure >= 0.5) return '#EAB308';
  if (autoCompactOn) return '#2563EB';
  return '#22C55E';
}

const TOKEN_ESTIMATE_CACHE_LIMIT = 256;
const tokenEstimateCache: Map<string, number> = new Map<string, number>();

/** 清空本地文本 Token 估算 LRU 缓存（低内存回收时调用）。 */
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

/**
 * 估算给定文本的 BPE Token 数量（针对 DeepSeek 中文分词器校准，并对长文本启用固定容量 FNV-1a 抽样哈希 LRU 缓存）。
 */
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

/** 估算单轮问答（用户问题 + 助手有效正文 + 固定消息帧开销）的 Token 数。 */
export function estimateNativeRoundTokens(round: NativeContextRound): number {
  return estimateNativeTextTokens(round.question.content) +
    estimateNativeTextTokens(assistantContextText(round.reply)) + 16;
}

/** 将 Token 数值格式化为 `1.2k` 或 `1.00M` 等紧凑可读文本。 */
export function formatNativeTokens(tokens: number): string {
  if (tokens >= 1_000_000) {
    return `${(tokens / 1_000_000).toFixed(2)}M`;
  }
  if (tokens >= 1_000) {
    return `${(tokens / 1_000).toFixed(1)}k`;
  }
  return tokens.toString();
}

/** 判定助手消息是否可作为有效历史轮次参与上下文构建（排除空回复与包含归档富媒体模板占位符的回复）。 */
export function usableNativeContextReply(session: NativeConversation | undefined,
  message: NativeConversationMessage | undefined): boolean {
  if (!message || !usableNativeReplyText(message)) return false;
  if (session && nativeArchivedReplyTemplate(session, message.id) !== undefined) {
    return false;
  }
  return true;
}

/** 角色单聊开场白注入包裹前缀/后缀；与旧版仅在最终请求头部拼接的文案保持字节一致，便于模型把开场白视为首轮上下文的一部分。 */
export const NATIVE_OPENING_GREETING_PREFIX: string = '【角色已说出的开场白】\n';
export const NATIVE_OPENING_GREETING_SUFFIX: string = '\n【开场白结束】\n\n';

/**
 * 从当前会话的可见消息路径中提取连续有效的用户-助手问答轮次列表。
 * FL-31：当调用方确认当前是角色单聊并传入可见根开场白 `openingGreeting` 时，将开场白挂载到第 1 个真实用户轮次
 * （返回浅拷贝的问题消息，不改写持久化原文），使压缩转录稿/摘要自然收束开场白，而不是在压缩后盲查首条 user 消息。
 */
export function extractNativeContextRounds(session: NativeConversation | undefined,
  pathOverride?: NativeConversationMessage[], openingGreeting?: NativeConversationMessage,
  currentFiles: NativeAttachment[] = [], query: string = ''): NativeContextRound[] {
  if (!session) return [];
  const path = pathOverride ?? visibleMessages(session);
  const rounds: NativeContextRound[] = [];
  const declined = nativeDeclinedDocumentRound(query);
  const fresh = new Set<string>();
  if (currentFiles.length && !nativeDocumentComparison(query)) {
    // Reusing a bound history reference is not a new file version. Keep the normal
    // bound-ID deduplication path for it, even if its local occurrence has a new UUID.
    const existing = new Set<string>();
    for (const item of path) {
      for (const prior of item.files ?? []) {
        if (!prior.isImage && prior.serverId && prior.serverBinding) existing.add(attachmentDedupKey(prior));
      }
    }
    for (const file of currentFiles) {
      if (!file.isImage && file.name.trim() && !existing.has(attachmentDedupKey(file))) {
        fresh.add(file.name.trim().toLowerCase());
      }
    }
  }
  const opening = openingGreeting && openingGreeting.role === 'assistant' && openingGreeting.parentId === null &&
    usableNativeContextReply(session, openingGreeting) && path.length > 0 && path[0].id === openingGreeting.id ?
    openingGreeting : undefined;
  let i = 0;
  while (i + 1 < path.length) {
    const q = path[i];
    const r = path[i + 1];
    if (q.role === 'user' && usableNativeContextReply(session, r)) {
      let question: NativeConversationMessage = q;
      if (q.files?.length) {
        const once = nativeDocumentOptOut(q.content);
        const denied = declined === 0 || declined === rounds.length + 1;
        if (once || denied || fresh.size) {
          // Keep occurrence IDs for numbering and rule replacement. Only this ephemeral view is masked.
          question = copyMessage(q);
          question.files = q.files.map((file: NativeAttachment): NativeAttachment => {
            if (!once && (file.isImage || (!denied && !fresh.has(file.name.trim().toLowerCase())))) return file;
            return maskedHistoryAttachment(file);
          });
        }
      }
      if (rounds.length === 0 && opening) {
        if (question === q) question = copyMessage(q);
        question.content = NATIVE_OPENING_GREETING_PREFIX + opening.content + NATIVE_OPENING_GREETING_SUFFIX + q.content;
      }
      rounds.push({
        roundNumber: rounds.length + 1,
        question: question,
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
    if (EXPRESSIVE_SCENE_REGEX.test(sample[i].question.content)) return 3;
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
      if (EXPRESSIVE_SCENE_REGEX.test(sample[i].question.content)) return 3;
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

/** 启发式检测目标对话轮次属于小说/角色扮演创作场景（`creative`）还是通用对话场景（`general`）。 */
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

/**
 * 将持久化的压缩跨度绑定到当前分支的轮次索引上，按起点升序、跨度降序与更新时间贪心去重，生成互不重叠的生效压缩跨度列表。
 */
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

/** 解析当前分支上处于已禁用（`disabled === true`）状态的压缩跨度列表，供记忆面板查看或一键恢复。 */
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

/**
 * 从被压缩跨度覆盖的历史轮次中挑选需要随 `<context_memory>` 继续携带的高优先级规则/参考附件（自动排除未压缩轮次或当前待发送消息中已存在的重复附件）。
 */
export function selectCarriedNativeAttachmentsBySpan(
  rounds: NativeContextRound[],
  active: NativeResolvedCompaction[],
  currentFiles: NativeAttachment[] = [],
  blockedIds: Set<string> = new Set<string>(),
  requested?: NativeAttachment,
  images?: NativeCarriedImageOptions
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
  blockedIds.forEach((id: string): void => { excluded.add(`attachment:${id}`); });
  const rawRanges = collectUncoveredRanges(rounds.length, active, rounds.length);
  for (const range of rawRanges) {
    for (let i = range.start; i <= range.end; i++) {
      for (const file of rounds[i].question.files ?? []) exclude(file);
    }
  }
  const selectedKeys = new Map<string, string>();
  const dedupedDocs = new Map<string, CarriedAttachmentCandidate>();
  const dedupedImgs = new Map<string, CarriedAttachmentCandidate>();
  const alternatives = new Map<string, CarriedAttachmentCandidate>();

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
        if (f.excludeFromMemory) continue;
        const docClass = f.isImage ? undefined : lookupNativeSpanDocType(resolved.span.docTypes, f);
        // one_off is a summary model's classification. Only a specific, permitted
        // request can override it, and only for this projection.
        if (docClass === 'one_off' && requested?.id !== f.id) continue;
        const filePriority = docClass === 'rule_or_persona' ||
          (docClass !== undefined && docClass.startsWith('rule_replace:')) ||
          RULE_ATTACHMENT_SIGNAL_REGEX.test(f.name) ? 3 : roundPriority;
        // Only an explicitly requested local original may exceed the automatic carry limit.
        // The page validates it against the current provider before preparing any upload.
        const requestedLocal = requested?.id === f.id && f.local && Number.isSafeInteger(f.size) && f.size > 0;
        if (!f.isImage && !requestedLocal && !isEligibleCarriedNativeDoc(f, filePriority)) continue;
        const boundKey = attachmentDedupKey(f);
        if (excluded.has(boundKey) || excluded.has(`attachment:${f.id}`)) continue;
        const key = selectedKeys.get(f.id) ?? boundKey;
        selectedKeys.set(f.id, key);
        const map = f.isImage ? dedupedImgs : dedupedDocs;
        const prev = map.get(key);
        const mergedPriority = prev !== undefined ? Math.max(prev.priority, filePriority) : filePriority;
        // The latest usable occurrence owns the payload and its span, while the first
        // eligible occurrence determines whether it earned an opening slot.
        const candidate: CarriedAttachmentCandidate = {
          spanIndex: spanIdx,
          roundIndex: rIdx,
          fileOrder: fIdx,
          firstRound: prev?.firstRound ?? rIdx,
          firstOrder: prev?.firstOrder ?? fIdx,
          firstId: prev?.firstId ?? f.id,
          priority: mergedPriority,
          file: f,
        };
        map.set(key, candidate);
        if (f.isImage) {
          images?.candidates?.push(f);
          if (images?.alternatives?.has(f.id)) alternatives.set(f.id, candidate);
        }
      }
    }
  }

  if (dedupedDocs.size === 0 && dedupedImgs.size === 0) return result;

  const rankCompare = (lhs: CarriedAttachmentCandidate, rhs: CarriedAttachmentCandidate): number => {
    if (lhs.priority !== rhs.priority) return rhs.priority - lhs.priority;
    if (lhs.priority >= 3 || rhs.priority >= 3) {
      if (lhs.roundIndex !== rhs.roundIndex) return lhs.roundIndex - rhs.roundIndex;
      return lhs.fileOrder - rhs.fileOrder;
    }
    if (lhs.roundIndex !== rhs.roundIndex) return rhs.roundIndex - lhs.roundIndex;
    return rhs.fileOrder - lhs.fileOrder;
  };

  const docList: CarriedAttachmentCandidate[] = Array.from(dedupedDocs.values()).sort(rankCompare);
  const chosenDocs = docList.slice(0, MAX_CARRIED_COMPACTION_DOCS);
  // Substitute inside the existing budget, after all exclusions and size checks.
  // Prefer to displace a competing copy with the same name. Keep rule originals.
  if (requested && docList.length > chosenDocs.length) {
    const hit = docList.find((c: CarriedAttachmentCandidate): boolean => c.file.id === requested.id);
    if (hit && !chosenDocs.includes(hit)) {
      let replace = -1;
      for (let i = chosenDocs.length - 1; i >= 0; i--) {
        if (chosenDocs[i].priority >= 3) continue;
        if (replace < 0) replace = i;
        if (chosenDocs[i].file.name.toLowerCase() === requested.name.toLowerCase()) {
          replace = i;
          break;
        }
      }
      if (replace >= 0) chosenDocs[replace] = hit;
    }
    // In a partial set a namesake could be mistaken for a requested original,
    // including when the original is already present in the verbatim rule block.
    for (let i = chosenDocs.length - 1; i >= 0; i--) {
      const other = chosenDocs[i];
      if (other !== hit && other.priority < 3 && other.file.name.toLowerCase() === requested.name.toLowerCase()) {
        chosenDocs.splice(i, 1);
      }
    }
  }
  const imgAll: CarriedAttachmentCandidate[] = Array.from(dedupedImgs.values());
  const opening = imgAll.filter((item: CarriedAttachmentCandidate): boolean =>
    item.firstRound < 3 && item.priority >= 2).sort((a: CarriedAttachmentCandidate, b: CarriedAttachmentCandidate): number => {
    if (a.priority !== b.priority) return b.priority - a.priority;
    if (a.firstRound !== b.firstRound) return a.firstRound - b.firstRound;
    return a.firstOrder - b.firstOrder;
  });
  const protectedOpening = opening.slice(0, Math.min(MAX_PROTECTED_OPENING_RULE_IMAGES, MAX_CARRIED_COMPACTION_IMAGES));
  const protectedSet = new Set<CarriedAttachmentCandidate>(protectedOpening);
  const remainingPool = imgAll.filter((item: CarriedAttachmentCandidate): boolean => !protectedSet.has(item)).sort(rankCompare);
  const chosenImgs = protectedOpening.concat(remainingPool.slice(0, Math.max(0, MAX_CARRIED_COMPACTION_IMAGES - protectedOpening.length)));
  for (const c of protectedOpening) images?.origins?.set(c.file.id, c.firstId);
  // These are upload fallbacks within an existing slot. Only one successful copy
  // per content key can be prepared and emitted, in its own original span.
  for (const c of chosenImgs) alternatives.delete(c.file.id);
  for (const c of alternatives.values()) chosenImgs.push(c);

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

function documentExpansionRisk(file: NativeAttachment): boolean {
  return !file.isImage && (file.size <= 0 || !Number.isSafeInteger(file.size) ||
    file.size > MAX_CARRIED_PLAIN_TEXT_DOC_BYTES || !PLAIN_TEXT_DOC_EXTS.has(attachmentExtensionLower(file.name)));
}

/**
 * 判定压缩完成后是否可安全退出主动 1M 长窗口模式（需有效上下文低于释放阈值且无可能在服务端大幅展开的非纯文本文档）。
 */
export function shouldReleaseNative1MMode(
  effectiveTokens: number,
  questionTokens: number,
  projectedItems: NativeProjectedContextItem[],
  currentFiles: NativeAttachment[] = []
): boolean {
  if (effectiveTokens + questionTokens >= PROACTIVE_1M_RELEASE_TOKEN_THRESHOLD ||
    currentFiles.some(documentExpansionRisk)) return false;
  for (const item of projectedItems) {
    const files = item.kind === 'compaction' ? item.carriedFiles : item.round?.question.files;
    for (const file of files ?? []) {
      if (!file.excludeFromMemory && documentExpansionRisk(file)) return false;
    }
  }
  return true;
}

export function lookupNativeSpanDocType(docTypes: Record<string, string> | undefined, file: NativeAttachment): string | undefined {
  if (!docTypes) return undefined;
  const byId = docTypes[file.id];
  if (byId) return byId;
  // Hydration assigns a new local UUID. Retain the archive's original classification.
  if (file.archiveId && docTypes[file.archiveId]) return docTypes[file.archiveId];
  const byKey = docTypes[attachmentDedupKey(file)];
  if (byKey) return byKey;
  return docTypes[file.name];
}

function nonWhitespaceCount(text: string): number {
  let count = 0;
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code !== 9 && code !== 10 && code !== 13 && code !== 32) count++;
  }
  return count;
}

/** 判断文本是否带有摘录截断标记；带标记的文本绝不可当作完整规则原文参与静态锚定。 */
export function hasNativeTruncationMarker(text: string): boolean {
  if (!text) return false;
  for (let i = 0; i < TRUNCATION_MARKERS.length; i++) {
    if (text.indexOf(TRUNCATION_MARKERS[i]) >= 0) return true;
  }
  return false;
}

/** 50 到 15000 个非空白字符、无截断标记且不是表格或日志的文本附件才参与 doc_types 分类。 */
export function isEligibleNativeDocForClassification(file: NativeAttachment, text: string): boolean {
  if (file.isImage || file.excludeFromMemory) return false;
  const ext = attachmentExtensionLower(file.name);
  if (DOC_CLASSIFICATION_EXCLUDED_EXTS.has(ext)) return false;
  if (!text.trim() || hasNativeTruncationMarker(text)) return false;
  const count = nonWhitespaceCount(text);
  return count >= MIN_DOC_CLASSIFY_NON_WS_CHARS && count <= MAX_DOC_CLASSIFY_NON_WS_CHARS;
}

function verbatimRuleDocSyncVersion(session: NativeConversation | undefined, file: NativeAttachment,
  explicitVersion?: string): string {
  if (file.local) return `local-meta:${file.size}:${file.createdAt}`;
  if (session) return importedAttachmentContentVersion(session, file);
  return explicitVersion ?? '';
}

/** 计算进程级规则原文缓存的会话与内容版本隔离键（`sessionId::fileId::archiveId::contentVersion`）。 */
export function verbatimRuleDocCacheKey(
  session: NativeConversation | undefined,
  file: NativeAttachment,
  explicitVersion?: string
): string {
  const sessionId = session?.id ?? '';
  const archiveId = file.archiveId ?? '';
  const version = verbatimRuleDocSyncVersion(session, file, explicitVersion);
  return `${sessionId}::${file.id}::${archiveId}::${version}`;
}

function verbatimRuleDocLookup(session: NativeConversation | undefined, file: NativeAttachment): string | undefined {
  if (!session?.id || !file.id) return undefined;
  return verbatimRuleDocCache.get(verbatimRuleDocCacheKey(session, file))?.text;
}

/** 仅缓存未截断、长度受限且处于合法大小范围的规则原文（按会话、附件标识与内容版本隔离），供投影时挂到静态锚定块。 */
export function cacheNativeCompactionDocText(
  session: NativeConversation | string,
  file: NativeAttachment,
  text: string,
  contentVersion?: string
): void {
  const sessionId = typeof session === 'string' ? session : session.id;
  const cleaned = text.trim();
  if (!sessionId || !file.id || !cleaned) return;
  if (cleaned.length > MAX_COMPACTION_DOC_SOURCE_CHARS) return;
  if (hasNativeTruncationMarker(cleaned)) return;
  const count = nonWhitespaceCount(cleaned);
  if (count < MIN_DOC_CLASSIFY_NON_WS_CHARS || count > MAX_DOC_CLASSIFY_NON_WS_CHARS) return;
  const sessionObj: NativeConversation | undefined = typeof session === 'string' ? undefined : session;
  const syncVersion = verbatimRuleDocSyncVersion(sessionObj, file, contentVersion);
  const archiveId = file.archiveId ?? '';
  const key = `${sessionId}::${file.id}::${archiveId}::${syncVersion}`;
  const entryVersion = contentVersion ?? (!file.local ? syncVersion : '');
  const reliable = entryVersion.length > 0;
  // 同一会话的同一附件若版本变更，先清理旧版本条目避免占满 LRU 配额或残留陈旧内容。
  const staleKeys: string[] = [];
  verbatimRuleDocCache.forEach((entry: VerbatimRuleDocCacheEntry, existingKey: string): void => {
    if (entry.sessionId === sessionId && entry.fileId === file.id && existingKey !== key) {
      staleKeys.push(existingKey);
    }
  });
  for (let i = 0; i < staleKeys.length; i++) verbatimRuleDocCache.delete(staleKeys[i]);
  if (verbatimRuleDocCache.has(key)) verbatimRuleDocCache.delete(key);
  else if (verbatimRuleDocCache.size >= MAX_VERBATIM_DOC_CACHE_ENTRIES) {
    for (const oldest of verbatimRuleDocCache.keys()) {
      verbatimRuleDocCache.delete(oldest);
      break;
    }
  }
  verbatimRuleDocCache.set(key, {
    sessionId: sessionId,
    fileId: file.id,
    archiveId: archiveId,
    text: cleaned,
    contentVersion: entryVersion,
    reliable: reliable,
  });
}

/** 按会话与可选附件标识主动失效规则原文缓存（在原件替换、水合恢复、删除或导入覆盖时调用）。 */
export function invalidateNativeCompactionDocTextCache(sessionId?: string, fileId?: string): void {
  if (!sessionId && !fileId) {
    verbatimRuleDocCache.clear();
    return;
  }
  const toDelete: string[] = [];
  verbatimRuleDocCache.forEach((entry: VerbatimRuleDocCacheEntry, key: string): void => {
    const matchSession = !sessionId || entry.sessionId === sessionId;
    const matchFile = !fileId || entry.fileId === fileId || entry.archiveId === fileId;
    if (matchSession && matchFile) toDelete.push(key);
  });
  for (let i = 0; i < toDelete.length; i++) verbatimRuleDocCache.delete(toDelete[i]);
}

export function clearNativeCompactionDocTextCache(): void {
  verbatimRuleDocCache.clear();
}

function escapeXmlAttr(value: string): string {
  return value.replace(/&/g, '&amp;').replace(/"/g, '&quot;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function escapeContextMemoryClosingTag(value: string): string {
  return value.replace(/<\/\s*context_memory\s*>/gi, '&lt;/context_memory&gt;');
}

function normalizeOralRuleLine(line: string): string {
  return line.trim().replace(/^(?:[-*•]\s+|\d+[.)、]\s+)/, '').replace(/\s+/g, ' ').trim();
}

function deduplicateOralRuleSections(active: NativeResolvedCompaction[], preserveEdits: boolean = false): NativeResolvedCompaction[] {
  if (active.length <= 1) return active;
  const seen = new Set<string>();
  const next: NativeResolvedCompaction[] = [];
  // 从最新活跃段向旧段认领口头规则：相同规则只保留最新段中的首次表述，旧段副本移除；结果仍按时间顺序返回。
  for (let index = active.length - 1; index >= 0; index--) {
    const resolved = active[index];
    const summary = resolved.span.summary;
    if ((preserveEdits && resolved.span.updatedAt > resolved.span.createdAt) || !/(?:^|\n)###\s+0\./.test(summary)) {
      next.push(resolved);
      continue;
    }
    const lines = summary.split('\n');
    const outLines: string[] = [];
    let changed = false;
    let i = 0;
    while (i < lines.length) {
      const line = lines[i];
      if (/^###\s+0\./.test(line.trim())) {
        const heading = line;
        i += 1;
        const keptBody: string[] = [];
        let hadContent = false;
        while (i < lines.length && !/^###\s+/.test(lines[i].trim())) {
          const bodyLine = lines[i];
          const norm = normalizeOralRuleLine(bodyLine);
          if (!norm) {
            if (keptBody.length > 0 && keptBody[keptBody.length - 1] !== '') keptBody.push('');
          } else {
            hadContent = true;
            if (seen.has(norm)) changed = true;
            else {
              seen.add(norm);
              keptBody.push(bodyLine);
            }
          }
          i += 1;
        }
        while (keptBody.length > 0 && keptBody[keptBody.length - 1] === '') keptBody.pop();
        if (!hadContent) outLines.push(heading);
        else if (keptBody.length > 0) {
          outLines.push(heading);
          for (const kept of keptBody) outLines.push(kept);
        } else changed = true;
        continue;
      }
      outLines.push(line);
      i += 1;
    }
    if (!changed) {
      next.push(resolved);
      continue;
    }
    const nextSummary = outLines.join('\n').replace(/\n{3,}/g, '\n\n').trim();
    const span = copyCompactionSpan(resolved.span);
    span.summary = nextSummary;
    next.push({ span: span, startRoundIndex: resolved.startRoundIndex, endRoundIndex: resolved.endRoundIndex });
  }
  next.reverse();
  return next;
}

interface NativeRuleAnchorResolution {
  anchored: Map<string, NativeAttachment>;
  supersededIds: Set<string>;
}

function attachmentMatchesRuleTarget(file: NativeAttachment, target: string): boolean {
  return file.id === target || file.archiveId === target || attachmentDedupKey(file) === target || file.name === target;
}

/**
 * 按时间顺序收集被 `rule_replace:<target>` 明确取代的旧规则附件 ID：
 * 仅标记严格早于替换项（更早活跃段，或同段内更早轮次/文件序号）的具体文件，绝不误杀同内容的新版附件。
 */
export function collectSupersededRuleFileIds(rounds: NativeContextRound[], active: NativeResolvedCompaction[]): Set<string> {
  const superseded = new Set<string>();
  const earlierFiles: NativeAttachment[] = [];
  const markEarlier = (targetValue: string, currentId?: string): void => {
    const target = targetValue.trim();
    if (!target) return;
    for (const earlier of earlierFiles) {
      if (earlier.id !== currentId && attachmentMatchesRuleTarget(earlier, target)) superseded.add(earlier.id);
    }
  };
  for (const resolved of active) {
    const docTypes = resolved.span.docTypes;
    const upper = Math.min(resolved.endRoundIndex, rounds.length - 1);
    if (resolved.startRoundIndex > upper) continue;
    // 正常分类结果按具体附件键映射；无法映射到本段附件的旧式替换值仍视为段首事件，兼容历史记忆。
    const mappedReplaceValues = new Set<string>();
    if (docTypes) {
      for (let rIdx = resolved.startRoundIndex; rIdx <= upper; rIdx++) {
        for (const file of rounds[rIdx].question.files ?? []) {
          const cls = lookupNativeSpanDocType(docTypes, file);
          if (cls && cls.startsWith('rule_replace:')) mappedReplaceValues.add(cls);
        }
      }
      const keys = Object.keys(docTypes);
      for (const key of keys) {
        const cls = docTypes[key];
        if (cls.startsWith('rule_replace:') && !mappedReplaceValues.has(cls)) {
          markEarlier(cls.slice('rule_replace:'.length));
        }
      }
    }
    for (let rIdx = resolved.startRoundIndex; rIdx <= upper; rIdx++) {
      for (const file of rounds[rIdx].question.files ?? []) {
        if (docTypes) {
          const cls = lookupNativeSpanDocType(docTypes, file);
          if (cls && cls.startsWith('rule_replace:')) {
            markEarlier(cls.slice('rule_replace:'.length), file.id);
          }
        }
        earlierFiles.push(file);
      }
    }
  }
  return superseded;
}

function resolveActiveVerbatimRuleDocs(session: NativeConversation | undefined, rounds: NativeContextRound[],
  active: NativeResolvedCompaction[], currentFiles: NativeAttachment[]): NativeRuleAnchorResolution {
  const anchored = new Map<string, NativeAttachment>();
  let anyTypes = false;
  for (const item of active) {
    if (item.span.docTypes && Object.keys(item.span.docTypes).length > 0) anyTypes = true;
  }
  if (!anyTypes) return { anchored: anchored, supersededIds: new Set<string>() };
  const supersededIds = collectSupersededRuleFileIds(rounds, active);
  const covered = new Array<boolean>(rounds.length);
  for (let i = 0; i < rounds.length; i++) covered[i] = false;
  for (const item of active) {
    for (let i = item.startRoundIndex; i <= item.endRoundIndex && i < rounds.length; i++) covered[i] = true;
  }
  const explicitIds = new Set<string>();
  const explicitKeys = new Set<string>();
  for (const file of currentFiles) {
    explicitIds.add(file.id);
    explicitKeys.add(attachmentDedupKey(file));
  }
  for (let index = 0; index < rounds.length; index++) {
    if (covered[index]) continue;
    for (const file of rounds[index].question.files ?? []) {
      explicitIds.add(file.id);
      explicitKeys.add(attachmentDedupKey(file));
    }
  }
  const candidates: NativeAttachment[] = [];
  const candidateIds = new Set<string>();
  for (const resolved of active) {
    const docTypes = resolved.span.docTypes;
    if (!docTypes) continue;
    const upper = Math.min(resolved.endRoundIndex, rounds.length - 1);
    for (let rIdx = resolved.startRoundIndex; rIdx <= upper; rIdx++) {
      for (const file of rounds[rIdx].question.files ?? []) {
        if (file.isImage || file.excludeFromMemory) continue;
        if (explicitIds.has(file.id) || explicitKeys.has(attachmentDedupKey(file))) continue;
        if (supersededIds.has(file.id)) continue;
        const cls = lookupNativeSpanDocType(docTypes, file);
        if (!cls) continue;
        if (cls === 'rule_or_persona' || cls.startsWith('rule_replace:')) {
          if (!candidateIds.has(file.id)) {
            candidateIds.add(file.id);
            candidates.push(file);
          } else {
            // 同一原件在更晚轮次再次出现时按最新出现时间参与预算排序。
            const earlier = candidates.findIndex((item: NativeAttachment): boolean => item.id === file.id);
            if (earlier >= 0) {
              candidates.splice(earlier, 1);
              candidates.push(file);
            }
          }
        }
      }
    }
  }
  // 预算内优先保留最新规则：从最新候选向旧遍历，只完整纳入未超总额且可用的原文；输出保持时间顺序。
  const selected = new Set<string>();
  let selectedCount = 0;
  let selectedChars = 0;
  for (let i = candidates.length - 1; i >= 0 && selectedCount < MAX_VERBATIM_RULE_ANCHOR_DOCS; i--) {
    const file = candidates[i];
    const cached = verbatimRuleDocLookup(session, file);
    if (!cached || !isEligibleNativeDocForClassification(file, cached)) continue;
    if (selectedChars + cached.length > MAX_VERBATIM_RULE_ANCHOR_CHARS) continue;
    selected.add(file.id);
    selectedCount += 1;
    selectedChars += cached.length;
  }
  for (const file of candidates) {
    if (selected.has(file.id)) anchored.set(file.id, file);
  }
  return { anchored: anchored, supersededIds: supersededIds };
}

/** 静态规则原文重读回调：可返回带完整性标记的结果，测试或旧适配器也可直接返回字符串。 */
export type NativeCompactionRuleDocReader =
  (file: NativeAttachment) => Promise<NativeDocumentTextReadResult | string | null>;

interface NativeCompactionRuleProof {
  session: () => NativeConversation | undefined;
  suspended: (text: string) => boolean;
  digest: (file: NativeAttachment, stopped: () => boolean) => Promise<string>;
}

/** 静态规则原文版本探测回调：返回空串时视为缺少可靠版本标识并跳过跨次缓存复用。 */
export type NativeCompactionRuleDocVersionResolver =
  (file: NativeAttachment) => Promise<string>;

/**
 * 发送/投影前异步预热静态锚定缓存：只对活跃压缩跨度中带 `rule_or_persona` / `rule_replace` 分类且本地可读的规则文档补读完整原文。
 * 冷启动进程内缓存为空时也能在首次投影前重建锚定；被截断、超限、读取失败或已由当前轮显式携带的文档不会写入伪原文缓存。
 */
export async function primeNativeCompactionRuleDocCache(
  session: NativeConversation | undefined,
  readAttachmentText: NativeCompactionRuleDocReader,
  pathOverride?: NativeConversationMessage[],
  currentFiles: NativeAttachment[] = [],
  resolveContentVersion?: NativeCompactionRuleDocVersionResolver
): Promise<void> {
  if (!session) return;
  const rawSpans = session.compactions;
  if (!rawSpans || rawSpans.length === 0) return;
  let anyRuleTypes = false;
  for (const span of rawSpans) {
    if (span.disabled === true || !span.docTypes) continue;
    const classes = Object.keys(span.docTypes);
    for (const key of classes) {
      const cls = span.docTypes[key];
      if (cls === 'rule_or_persona' || cls.startsWith('rule_replace:')) {
        anyRuleTypes = true;
        break;
      }
    }
    if (anyRuleTypes) break;
  }
  if (!anyRuleTypes) return;
  const path = pathOverride ?? visibleMessages(session);
  const rounds = extractNativeContextRounds(session, path);
  const rawActive = resolveActiveNativeCompactions(rounds, rawSpans);
  if (rawActive.length === 0) return;
  const active = deduplicateOralRuleSections(rawActive);
  const supersededIds = collectSupersededRuleFileIds(rounds, active);
  const covered = new Array<boolean>(rounds.length);
  for (let i = 0; i < rounds.length; i++) covered[i] = false;
  for (const item of active) {
    for (let i = item.startRoundIndex; i <= item.endRoundIndex && i < rounds.length; i++) covered[i] = true;
  }
  const explicitIds = new Set<string>();
  const explicitKeys = new Set<string>();
  for (const file of currentFiles) {
    explicitIds.add(file.id);
    explicitKeys.add(attachmentDedupKey(file));
  }
  for (let index = 0; index < rounds.length; index++) {
    if (covered[index]) continue;
    for (const file of rounds[index].question.files ?? []) {
      explicitIds.add(file.id);
      explicitKeys.add(attachmentDedupKey(file));
    }
  }
  for (const resolved of active) {
    const docTypes = resolved.span.docTypes;
    if (!docTypes) continue;
    const upper = Math.min(resolved.endRoundIndex, rounds.length - 1);
    for (let rIdx = resolved.startRoundIndex; rIdx <= upper; rIdx++) {
      for (const file of rounds[rIdx].question.files ?? []) {
        if (file.isImage || file.excludeFromMemory) continue;
        if (explicitIds.has(file.id) || explicitKeys.has(attachmentDedupKey(file))) continue;
        if (supersededIds.has(file.id)) continue;
        const cls = lookupNativeSpanDocType(docTypes, file);
        if (!cls || (cls !== 'rule_or_persona' && !cls.startsWith('rule_replace:'))) continue;
        let liveVersion = '';
        if (resolveContentVersion) {
          try {
            liveVersion = await resolveContentVersion(file);
          } catch {
            liveVersion = '';
          }
        } else if (!file.local) {
          liveVersion = importedAttachmentContentVersion(session, file);
        }
        const cacheKey = verbatimRuleDocCacheKey(session, file);
        const existing = verbatimRuleDocCache.get(cacheKey);
        if (existing && existing.reliable && liveVersion && existing.contentVersion === liveVersion) continue;
        try {
          const result = await readAttachmentText(file);
          let text = '';
          let complete = false;
          let resultVersion = '';
          if (typeof result === 'string') {
            text = result.trim();
            complete = !!text && !hasNativeTruncationMarker(text);
          } else if (result) {
            text = (result.text ?? '').trim();
            complete = result.complete === true;
            resultVersion = result.contentVersion ?? '';
          }
          if (complete && text && isEligibleNativeDocForClassification(file, text)) {
            cacheNativeCompactionDocText(session, file, text,
              file.local ? (resultVersion || liveVersion) : (liveVersion || resultVersion));
          } else {
            invalidateNativeCompactionDocTextCache(session.id, file.id);
          }
        } catch {
          // 单个规则原件缺失或读取失败时清理旧缓存并保留常规透传/摘要回退，不阻断发送。
          invalidateNativeCompactionDocTextCache(session.id, file.id);
        }
      }
    }
  }
}

/** Only a pending request may ask for a specific original. Never scan a different session or hidden branch. */
export function resolveNativeDocumentRequest(session: NativeConversation,
  path: NativeConversationMessage[]): NativeDocumentRequest | undefined {
  const prompt = path[path.length - 2];
  if (prompt?.role !== 'user' || !prompt.content) return undefined;
  const rounds = extractNativeContextRounds(session, path.slice(0, -2));
  const request = requestedNativeDocument(prompt.content, rounds, prompt.files ?? []);
  if (!request) return undefined;
  const active = resolveActiveNativeCompactions(rounds, session.compactions);
  const file = request.file;
  if (!file) return request;
  if (!nativeDocumentComparison(prompt.content) && prompt.files?.some((current: NativeAttachment): boolean =>
    !current.isImage && current.name.trim().toLowerCase() === file.name.trim().toLowerCase())) return undefined;
  if (file.excludeFromMemory || collectSupersededRuleFileIds(rounds, active).has(file.id) ||
    nativeDocumentOptOut(rounds[request.round - 1].question.content)) {
    return { round: request.round, ordinal: request.ordinal };
  }
  return active.length || request.singleDocument ? request : undefined;
}

function maskedHistoryAttachment(file: NativeAttachment): NativeAttachment {
  return { id: file.id, name: file.name, size: file.size, isImage: file.isImage, mimeType: file.mimeType,
    purpose: file.purpose, createdAt: file.createdAt, serverId: file.serverId, serverBinding: file.serverBinding,
    archiveId: file.archiveId, local: file.local, nativeAvifPreview: file.nativeAvifPreview, excludeFromMemory: true };
}

// Number documents on the original branch first. Suppress unrelated originals only in the
// request view, retaining attachment positions for retries, exclusions and rule replacement.
function focusSingleNativeDocument(rounds: NativeContextRound[], active: NativeResolvedCompaction[],
  requested: NativeAttachment): void {
  const rules = new Set<string>();
  for (const span of active) {
    if (!span.span.docTypes) continue;
    for (let i = span.startRoundIndex; i <= span.endRoundIndex; i++) {
      for (const file of rounds[i].question.files ?? []) {
        const kind = lookupNativeSpanDocType(span.span.docTypes, file);
        if (kind === 'rule_or_persona' || kind?.startsWith('rule_replace:')) rules.add(file.id);
      }
    }
  }
  for (const round of rounds) {
    const files = round.question.files;
    if (!files?.length || RULE_ATTACHMENT_SIGNAL_REGEX.test(round.question.content)) continue;
    const question = copyMessage(round.question);
    question.files = files.map((file: NativeAttachment): NativeAttachment => {
      if (file.isImage || file.excludeFromMemory || file.id === requested.id || rules.has(file.id) ||
        RULE_ATTACHMENT_SIGNAL_REGEX.test(file.name) || /^(?:audio|video)\//i.test(file.mimeType)) return file;
      return maskedHistoryAttachment(file);
    });
    round.question = question;
  }
}

function anchorBody(session: NativeConversation | undefined, anchored: Map<string, NativeAttachment>,
  request?: NativeDocumentRequest): string {
  const parts: string[] = [];
  anchored.forEach((file: NativeAttachment): void => {
    const text = verbatimRuleDocLookup(session, file) ?? '';
    if (text.trim()) {
      const label = request && request.file?.id === file.id
        ? '【本轮指定文档 · 原对话第' + request.round + '轮 · 第' + request.ordinal + '份】\n' : '';
      parts.push(label + '【《' + file.name + '》原文】\n' + text.trim());
    }
  });
  return parts.join('\n\n');
}

/**
 * 将会话历史投影为模型请求输入序列：生效压缩区间替换为 `compaction` 节点（含随附附件），其余未覆盖轮次保留为 `round` 节点。
 * 未失效规则原文由代码挂到顶部静态锚定块，口头 `### 0.` 只在投影副本上去重。
 */
export function projectNativeContextItems(session: NativeConversation | undefined,
  pathOverride?: NativeConversationMessage[], currentFiles: NativeAttachment[] = [],
  openingGreeting?: NativeConversationMessage, request?: NativeDocumentRequest, query: string = '',
  forRequest: boolean = false, images?: NativeCarriedImageOptions): NativeProjectedContextItem[] {
  const rounds = extractNativeContextRounds(session, pathOverride, openingGreeting, currentFiles, query);
  const rawActive = resolveActiveNativeCompactions(rounds, session?.compactions);
  const active = deduplicateOralRuleSections(rawActive, forRequest);
  if (request?.singleDocument && request.file) focusSingleNativeDocument(rounds, active, request.file);
  if (active.length === 0) {
    return rounds.map((round: NativeContextRound): NativeProjectedContextItem => ({
      kind: 'round',
      round: round,
    }));
  }
  const ruleResolution = resolveActiveVerbatimRuleDocs(session, rounds, active, currentFiles);
  const anchored = ruleResolution.anchored;
  const anchoredIds = new Set<string>();
  anchored.forEach((_file: NativeAttachment, id: string): void => { anchoredIds.add(id); });
  const carriedFiles = currentFiles.slice();
  if (anchoredIds.size > 0) {
    for (const id of anchoredIds) {
      const file = anchored.get(id);
      if (file) carriedFiles.push(file);
    }
  }
  const carriedBySpanIdx = selectCarriedNativeAttachmentsBySpan(rounds, active, carriedFiles,
    ruleResolution.supersededIds, request?.file, images);
  const byStart = new Map<number, ProjectedSpanHit>();
  for (let sIdx = 0; sIdx < active.length; sIdx++) {
    byStart.set(active[sIdx].startRoundIndex, { resolved: active[sIdx], spanIndex: sIdx });
  }
  const projected: NativeProjectedContextItem[] = [];
  const anchor = anchorBody(session, anchored, request);
  if (anchor && active.length > 0) {
    const first = active[0].span;
    const tokens = estimateNativeTextTokens(anchor);
    projected.push({
      kind: 'compaction',
      anchorFiles: Array.from(anchored.values()),
      requestedAnchor: request?.file ? anchored.has(request.file.id) : undefined,
      span: {
        id: 'rule-anchor-' + first.id,
        startMessageId: first.startMessageId,
        endMessageId: first.endMessageId,
        coveredRounds: 0,
        originalTokensEstimate: tokens,
        summaryTokensEstimate: tokens,
        title: '全局规则与设定原文锚定',
        summary: anchor,
        createdAt: first.createdAt,
        updatedAt: first.updatedAt,
        source: first.source,
      },
    });
  }
  let i = 0;
  while (i < rounds.length) {
    const hit = byStart.get(i);
    if (hit) {
      const carried = carriedBySpanIdx.get(hit.spanIndex);
      // 去重后既无正文也无随附附件时仅跳过该记忆节点，仍越过其覆盖区间，绝不把已压缩旧轮次重新投影为原文。
      if (hit.resolved.span.summary.trim() || (carried && carried.length > 0)) {
        projected.push({
          kind: 'compaction',
          span: hit.resolved.span,
          carriedFiles: carried && carried.length > 0 ? carried : undefined,
        });
      }
      i = hit.resolved.endRoundIndex + 1;
    } else {
      projected.push({ kind: 'round', round: rounds[i] });
      i += 1;
    }
  }
  return projected;
}

/** Prune only the synthetic request copy, after preparation confirmed which originals survived. */
export function filterNativeRequestAnchors(session: NativeConversation, projected: NativeProjectedContextItem[],
  request: NativeDocumentRequest | undefined, keep: (file: NativeAttachment) => boolean): void {
  const first = projected[0];
  if (!first?.anchorFiles || !first.span) return;
  const files = first.anchorFiles.filter(keep);
  if (files.length === first.anchorFiles.length) return;
  if (!files.length) {
    projected.shift();
    return;
  }
  const selected = new Map<string, NativeAttachment>();
  for (const file of files) selected.set(file.id, file);
  first.anchorFiles = files;
  first.requestedAnchor = request?.file ? selected.has(request.file.id) : undefined;
  first.span.summary = anchorBody(session, selected, request);
}

function nativeMemoryBlock(span: NativeCompactionSpan): string {
  const safeTitle = escapeXmlAttr(span.title);
  const rounds = span.coveredRounds === 0 ? '' : ' rounds="' + span.coveredRounds + '"';
  return '<context_memory title="' + safeTitle + '"' + rounds + '>\n' +
    escapeContextMemoryClosingTag(span.summary.trim()) + '\n</context_memory>';
}

/** Keep each title, range, and escaped body. Only adjacent plain memory pairs share
 * the boilerplate and acknowledgement. Real turns, originals and rule anchors divide runs. */
export function groupNativeRequestMemories(messages: NativeChatMessage[],
  summaries: Map<number, NativeCompactionSpan>): NativeChatMessage[] {
  if (summaries.size < 2) return messages;
  const result: NativeChatMessage[] = [];
  for (let i = 0; i < messages.length; i++) {
    const blocks: string[] = [];
    while (summaries.has(i) && summaries.has(i + 2)) {
      const span = summaries.get(i);
      if (!span) break;
      blocks.push(nativeMemoryBlock(span));
      i += 2;
    }
    if (blocks.length) messages[i].content = blocks.join('\n\n') + '\n\n' + messages[i].content;
    result.push(messages[i]);
  }
  return result;
}

/** 将单个压缩跨度及随附附件列表包装为标准 `<context_memory>` 用户消息与助手确认应答对。 */
export function toNativeCompactionMessagePair(
  span: NativeCompactionSpan,
  carriedFiles?: NativeAttachment[]
): NativeCompactionMessagePair {
  const isRuleAnchor = span.title === '全局规则与设定原文锚定' && span.coveredRounds === 0;
  let footer = '以上是此前已整理的对话记忆，请严格遵循其中的设定、事实、约束与上下文状态，自然承接后续对话。';
  if (isRuleAnchor) {
    footer = '以上是对话全程生效的全局规则与设定原文，请严格逐条遵循其中的人设、世界观、格式与禁忌要求。';
  } else if (carriedFiles && carriedFiles.length > 0) {
    const names: string[] = [];
    for (const f of carriedFiles) {
      names.push(f.name);
    }
    footer = `以上是此前已整理的对话记忆，并随本段原样保留了此前发送的规则/参考附件（${names.join('、')}）。请严格遵循记忆与附件中的格式规范、字数/篇幅要求、设定、禁忌与上下文状态，自然承接后续对话。`;
  }
  const userText = nativeMemoryBlock(span) + '\n' + footer;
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

/** 获取指定轮次之前最多 `MAX_PREVIOUS_SUMMARIES_IN_PROMPT` 段前序记忆（保留首段锚点 + 最近尾段），用于增量摘要防重复。 */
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

/**
 * 全面统计给定会话分支的轮次分布、已压缩/未压缩 Token、最新服务端真实 Usage 对齐关系、窗口压力及手动/自动压缩触发条件。
 */
export function inspectNativeContextStats(session: NativeConversation | undefined,
  pathOverride?: NativeConversationMessage[], openingGreeting?: NativeConversationMessage): NativeContextStats {
  if (!session) return emptyNativeContextStats();
  const path = pathOverride ?? visibleMessages(session);
  const rounds = extractNativeContextRounds(session, path, openingGreeting);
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

  const dedupedActive = deduplicateOralRuleSections(active);
  const anchoredRuleTokens = estimateNativeTextTokens(
    anchorBody(session, resolveActiveVerbatimRuleDocs(session, rounds, dedupedActive, []).anchored));
  const estimatedProjectedTokens = summaryTokens + anchoredRuleTokens + uncompactedTokens;
  let compactionCutoffTs = latestCompactionTs;
  if (session.compactionsUpdatedAt !== undefined && session.compactionsUpdatedAt > compactionCutoffTs) {
    compactionCutoffTs = session.compactionsUpdatedAt;
  }

  const inputOf = (message: NativeConversationMessage): number =>
    message.usage?.lastRequestInputTokens ?? message.usage?.inputTokens ?? 0;
  const currentProjection = (message: NativeConversationMessage): boolean => {
    if (message.contextMeasurementStale) return false;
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
  sessionRounds?: NativeContextRound[], activeCompactions?: NativeResolvedCompaction[],
  sessionId?: string): NativeCompactionTarget {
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
    sessionId: sessionId,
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

/** 计算使会话回到自动压缩阈值以下所需的最小连续自动压缩分块目标列表。 */
export function selectAutoNativeCompactionTargets(session: NativeConversation | undefined,
  openingGreeting?: NativeConversationMessage, prompt?: NativeConversationMessage): NativeCompactionTarget[] {
  if (!session) return [];
  const stats = inspectNativeContextStats(session, undefined, openingGreeting);
  if (!stats.shouldAutoCompact) return [];
  const rounds = extractNativeContextRounds(session, undefined, openingGreeting);
  // The summary is a separate outbound request. Do not send an old original there
  // before applying this turn's privacy choices to the chat. Retry on the next turn.
  if (prompt?.role === 'user') {
    if (nativeDeclinedDocumentRound(prompt.content) !== undefined) return [];
    if (prompt.files?.length && !nativeDocumentComparison(prompt.content)) {
      const names = new Set<string>();
      for (const item of prompt.files) if (!item.isImage && item.name.trim()) names.add(item.name.trim().toLowerCase());
      if (names.size && rounds.some((round: NativeContextRound): boolean =>
        round.question.files?.some((f: NativeAttachment): boolean =>
          !f.isImage && !f.excludeFromMemory && names.has(f.name.trim().toLowerCase())) === true)) return [];
    }
  }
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
        active,
        session.id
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
          active,
          session.id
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

/** 为用户手动一键整理记忆构建覆盖所有可压缩区间的批量分块目标列表（含短尾块均衡重切分）。 */
export function selectBatchNativeCompactionTargets(session: NativeConversation | undefined,
  openingGreeting?: NativeConversationMessage): NativeCompactionTarget[] {
  if (!session) return [];
  const rounds = extractNativeContextRounds(session, undefined, openingGreeting);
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
        active,
        session.id
      );
      const leftover = remaining.length - target.rounds.length;
      // Do not create a two-turn summary whose wrapper is larger than the
      // original. Rebalance only short final tails, retaining both token caps.
      if (leftover > 0 && leftover < AUTO_EMERGENCY_MIN_COMPACTABLE_ROUNDS &&
        target.rounds.length >= AUTO_EMERGENCY_MIN_COMPACTABLE_ROUNDS) {
        const firstCount = Math.ceil(remaining.length / 2);
        const right = remaining.slice(firstCount);
        if (capCompactionSlice(right, BATCH_MAX_ROUNDS_PER_SPAN, BATCH_MAX_TOKENS_PER_SPAN).length === right.length) {
          target = buildTarget(remaining.slice(0, firstCount), chunkStart, recentPreviousSummaries(active, chunkStart),
            firstCount, BATCH_MAX_TOKENS_PER_SPAN, rounds, active, session.id);
        }
      }
      if (remaining.length - target.rounds.length === 1 && target.rounds.length > MANUAL_MIN_COMPACTABLE_ROUNDS) {
        const firstCount = target.rounds.length - 1;
        target = buildTarget(remaining.slice(0, firstCount), chunkStart, recentPreviousSummaries(active, chunkStart),
          firstCount, BATCH_MAX_TOKENS_PER_SPAN, rounds, active, session.id);
      }
      targets.push(target);
      cursor += target.rounds.length;
    }
  }
  return targets;
}

/** 当分块摘要请求遭遇输入超限（HTTP 413 等）时，将分块按轮次中点二分拆分为左右两个子目标。 */
export function splitNativeCompactionTarget(target: NativeCompactionTarget): NativeCompactionSplitPair | null {
  if (target.rounds.length < MANUAL_MIN_COMPACTABLE_ROUNDS * 2) return null;
  const mid = Math.floor(target.rounds.length / 2);
  const startOffset = target.startRoundNumber - 1;
  const left = buildTarget(
    target.rounds.slice(0, mid),
    startOffset,
    target.previousSummaries,
    mid,
    Number.MAX_SAFE_INTEGER,
    undefined,
    undefined,
    target.sessionId
  );
  const right = buildTarget(
    target.rounds.slice(mid),
    startOffset + mid,
    target.previousSummaries.slice(),
    target.rounds.length - mid,
    Number.MAX_SAFE_INTEGER,
    undefined,
    undefined,
    target.sessionId
  );
  for (const half of [left, right]) {
    half.strippedPreviousSummaries = target.strippedPreviousSummaries;
    half.scene = target.scene;
    half.title = '第 ' + half.startRoundNumber + '–' + half.endRoundNumber +
      (target.scene === 'creative' ? ' 轮剧情记忆' : ' 轮对话记忆');
  }
  return { left: left, right: right };
}

/** 返回对应会话场景（创作剧情 / 通用协作）的压缩系统提示词。 */
export function systemPromptForCompactionScene(scene: NativeConversationScene): string {
  return scene === 'creative' ? SYSTEM_PROMPT_CREATIVE : SYSTEM_PROMPT_GENERAL;
}

/** 将待压缩分块的前序参考记忆、逐轮对话原文、提取出的附件文档摘录及结构化输出指令拼装为模型用户提示词。 */
export function formatTranscriptForNativeCompaction(
  target: NativeCompactionTarget,
  extractedFileTexts?: Map<string, string>,
  repeated?: Set<string>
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
  const docClassifyItems = new Map<string, string>();
  const roundParts: string[] = [];
  for (let idx = 0; idx < target.rounds.length; idx++) {
    const round = target.rounds[idx];
    const roundNo = target.startRoundNumber + idx;
    const rawUser = round.question.content.trim();
    const attachmentNotes: string[] = [];
    const files = round.question.files ?? [];
    for (const file of files) {
      if (file.excludeFromMemory) continue;
      if (!file.isImage && repeated?.has(file.id)) {
        attachmentNotes.push('【重发文档：《' + file.name + '》此前已完整保留，请只记录本轮新增或变更的要求。】');
        continue;
      }
      if (!file.isImage && extractedFileTexts && remainingAttachmentBudget > 256) {
        const extracted = extractedFileTexts.get(file.id)?.trim() ?? '';
        if (extracted) {
          if (isEligibleNativeDocForClassification(file, extracted) && !docClassifyItems.has(file.id)) {
            docClassifyItems.set(file.id, file.name);
          }
          const cap = Math.min(MAX_COMPACTION_ATTACHMENT_CHARS_PER_FILE, remainingAttachmentBudget);
          const clamped = boundedNativeExcerpt(extracted, cap);
          remainingAttachmentBudget = Math.max(0, remainingAttachmentBudget - clamped.length);
          attachmentNotes.push(`【附带文档：《${file.name}》内容】\n${clamped}`);
          continue;
        }
      }
      if (file.isImage) {
        attachmentNotes.push(`【附带图片：《${file.name}》（本次整理未读取图片，只记录对话中明确写出的规则或要点）】`);
      } else {
        attachmentNotes.push(`【附带文档：《${file.name}》（本次整理未读取正文，只记录对话中明确写出的规则或要点）】`);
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

  if (docClassifyItems.size > 0) {
    const prevRuleKeys: string[] = [];
    for (const prev of target.previousSummaries) {
      const types = prev.docTypes;
      if (!types) continue;
      const keys = Object.keys(types);
      for (const key of keys) {
        const value = types[key];
        if ((value === 'rule_or_persona' || value.startsWith('rule_replace:')) && prevRuleKeys.indexOf(key) < 0) {
          prevRuleKeys.push(key);
        }
      }
    }
    const lines: string[] = [];
    docClassifyItems.forEach((name: string, key: string): void => {
      lines.push(`- "${key}": 《${name}》`);
    });
    const replaceHint = prevRuleKeys.length > 0
      ? `；若某新规则文档明确取代此前规则文档（已有键：${prevRuleKeys.join(', ')}），填 "rule_replace:<oldKey>"`
      : '；若明确取代本段内更早的同职责规则文档，填 "rule_replace:<oldKey>"';
    sections.push(
      '【附带文本文档角色判定（必须在输出的第 1 行单独输出紧凑单行 JSON，不加代码块围栏，第 2 行起输出记忆正文）】\n' +
      `待判定文档键列表：\n${lines.join('\n')}\n` +
      '请在第 1 行输出：{"doc_types": {"<key>": "rule_or_persona|rule_replace:<oldKey>|reference|one_off"}}\n' +
      `判定标准：全程生效的人设卡/世界观/格式与写作规则填 "rule_or_persona"${replaceHint}；后续仍需查阅的参考资料填 "reference"；仅单轮一次性处理的素材填 "one_off"。`
    );
  }

  const targetMaxChars: number = Math.min(3200, Math.max(300, Math.floor(target.originalTokensEstimate * 0.55)));
  const lengthBudgetHint: string = `篇幅控制：本段原文约 ${target.originalTokensEstimate} tokens，摘要总篇幅务必精炼且明显短于原文（建议控制在约 ${targetMaxChars} 字以内），切勿逐段照抄原文或重复复述【既有记忆】中未变更的旧内容。\n`;

  if (target.scene === 'creative') {
    const anchorHint = isOpeningBlock
      ? '（完整提炼角色性格、称呼、口癖、文风要求与世界观规则）'
      : '（仅记录本段新增或变更的设定）';
    sections.push(
      lengthBudgetHint +
      '请按以下结构输出整理后的记忆档案（无内容的条目可省略）：\n' +
      '### 0. 明确约束与创作意图（格式、字数、视角与禁忌原样保留。用短段落记录叙述口吻、氛围、情绪和节奏，不把偏好扩写为规则）\n- ...\n' +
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
      lengthBudgetHint +
      '请按以下结构输出整理后的阶段记忆（无内容的条目可省略）：\n' +
      '### 0. 明确约束（原样保留格式模板、字数、次数和禁止项，仅在确有要求时填写，区分建议和强制要求）\n- ...\n' +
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

function stripLeadingDocTypesJson(trimmed: string): ParsedSummaryKeywords {
  let rest = trimmed;
  let candidate = '';
  const fenced = /^```(?:json)?\s*\r?\n(\{[^\r\n]*"doc_types"[^\r\n]*\})\r?\n```\s*(?:\r?\n|$)/i.exec(rest);
  if (fenced && fenced[1]) {
    candidate = fenced[1].trim();
    rest = rest.slice(fenced[0].length).trim();
  } else {
    const newlineIdx = rest.indexOf('\n');
    const firstLine = (newlineIdx >= 0 ? rest.slice(0, newlineIdx) : rest).trim().replace(/^`+|`+$/g, '').trim();
    if (firstLine.startsWith('{') && firstLine.endsWith('}') && firstLine.indexOf('"doc_types"') >= 0) {
      candidate = firstLine;
      rest = newlineIdx >= 0 ? rest.slice(newlineIdx + 1).trim() : '';
    }
  }
  if (!candidate) return { summary: trimmed, keywords: [] };
  try {
    const parsed = JSON.parse(candidate) as Record<string, Object>;
    const rawMap = parsed['doc_types'];
    if (!rawMap || typeof rawMap !== 'object' || Array.isArray(rawMap)) return { summary: trimmed, keywords: [] };
    const docTypes: Record<string, string> = {};
    const keys = Object.keys(rawMap as Record<string, Object>);
    for (const key of keys) {
      const cleanKey = key.trim();
      const value = (rawMap as Record<string, Object>)[key];
      const cleanVal = typeof value === 'string' ? value.trim() : '';
      if (cleanKey && cleanKey.length <= 256 && VALID_DOC_CLASSIFICATION.test(cleanVal)) docTypes[cleanKey] = cleanVal;
    }
    if (Object.keys(docTypes).length === 0) return { summary: rest, keywords: [] };
    return { summary: rest, keywords: [], docTypes: docTypes };
  } catch {
    return { summary: trimmed, keywords: [] };
  }
}

/** 从模型输出剥离首行 doc_types JSON，并解析末尾 `<!-- KEYWORDS: ... -->`。 */
export function parseNativeSummaryAndKeywords(raw: string): ParsedSummaryKeywords {
  const stripped = stripLeadingDocTypesJson(raw.trim());
  const trimmed = stripped.summary;
  const match = KEYWORDS_LINE_REGEX.exec(trimmed);
  if (!match || match.length < 2) {
    return { summary: trimmed, keywords: [], docTypes: stripped.docTypes };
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
  return { summary: summary, keywords: keywords, docTypes: stripped.docTypes };
}

function truncateForHandoff(text: string, maxChars: number): string {
  const cleaned = text.trim();
  if (cleaned.length <= maxChars) return cleaned;
  const headLen = Math.floor(maxChars * 0.45);
  const tailLen = Math.max(100, maxChars - headLen - 16);
  return `${cleaned.slice(0, headLen)}\n…（中间省略）…\n${cleaned.slice(cleaned.length - tailLen)}`;
}

/**
 * 构建“携带记忆开启新对话”的交接提示词（Handoff Text），在 `MAX_HANDOFF_CHARS` 预算内组合首尾阶段记忆与近期未压缩原文。
 */
export function buildNativeSessionHandoffText(session: NativeConversation | undefined,
  openingGreeting?: NativeConversationMessage): string {
  if (!session) return '';
  const rounds = extractNativeContextRounds(session, undefined, openingGreeting);
  const rawActive = resolveActiveNativeCompactions(rounds, session.compactions);
  // FL-28：交接文本与投影保持一致——口头 `### 0.` 规则先去重，避免多跨度重复规则耗光交接预算。
  const active = deduplicateOralRuleSections(rawActive);
  if (rounds.length === 0 && active.length === 0) return '';

  const tailSample = rounds.length > 6 ? rounds.slice(rounds.length - 6) : rounds;
  const scene = detectNativeConversationScene(tailSample);
  const intro = scene === 'creative'
    ? '以下是我从上一个对话整理带过来的核心记忆与近期剧情衔接，请先阅读并严格继承其中的人设、世界观、关系状态与约定，不要编造未发生的内容；确认接收后请简短回应，我们从这里继续：'
    : '以下是我从上一个对话整理带过来的阶段记忆与近期上下文，请先阅读并继承其中的背景、已定结论、约束条件与偏好；确认接收后请简短回应，我们从这里继续：';

  const sections: string[] = [intro];
  let remainingBudget = MAX_HANDOFF_CHARS - intro.length;

  // FL-28：优先注入活跃压缩跨度已锚定的静态规则/人设原文文档（`rule_or_persona` / `rule_replace`），
  // 使新会话继承的不仅是模型摘要，还有逐条生效的规则原文；被替换或超出锚定预算的旧规则不会混入。
  const anchoredRuleText = anchorBody(session, resolveActiveVerbatimRuleDocs(session, rounds, active, []).anchored);
  if (anchoredRuleText) {
    const ruleSection = `## 全局规则与设定原文锚定\n${anchoredRuleText}`;
    sections.push(ruleSection);
    remainingBudget -= ruleSection.length + 2;
  }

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

/** 针对当前用户输入，从被压缩跨度覆盖的早期轮次中检索并召回高相关性的历史原文片段。 */
export function recallNativeRelevantHistory(queryText: string,
  session: NativeConversation | undefined,
  pathOverride?: NativeConversationMessage[],
  openingGreeting?: NativeConversationMessage): NativeRecalledMemoryResult | null {
  const trimmedQuery = queryText.trim();
  if (!trimmedQuery || !session || !session.compactions || session.compactions.length === 0) {
    return null;
  }
  const rounds = extractNativeContextRounds(session, pathOverride, openingGreeting);
  const active = resolveActiveNativeCompactions(rounds, session.compactions);
  if (active.length === 0) return null;

  return recallCoveredNativeRounds(trimmedQuery, rounds, active);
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

/**
 * 并发/异步压缩任务的乐观并发提交守卫。
 * 记录任务启动时的会话 ID、可见消息分支快照与既有压缩版本号；仅在分支与消息未被中途篡改且区间无重叠时才允许提交新生成的 `NativeCompactionSpan`。
 */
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

/** 插入或按相同 ID / 起止消息边界原地更新一条启用态压缩跨度。 */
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

/** 手动编辑指定压缩跨度的摘要正文并重算其摘要 Token 估值。 */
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

/** 软禁用单条指定 ID 的压缩跨度（保留备份以便后续恢复原文后重新启用）。 */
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

/** 一键禁用当前列表中的全部生效压缩跨度。 */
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

/** 一键重新启用当前列表中所有处于 `disabled` 状态的压缩跨度。 */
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

/** Markdown 文档导出选项：是否输出助手深度思考折叠块、是否在用户消息下附带本地发送时间。 */
export interface NativeMarkdownExportOptions {
  includeThinking: boolean;
  includeTimestamps: boolean;
}

/** 返回与既有导出行为完全一致的默认 Markdown 导出选项（包含深度思考、不附带消息时间）。 */
export function defaultNativeMarkdownExportOptions(): NativeMarkdownExportOptions {
  return { includeThinking: true, includeTimestamps: false };
}

/** 两位以内数字左侧补零（月、日、时、分共用）。 */
function padNativeMarkdownTimePart(value: number): string {
  return value < 10 ? `0${value}` : `${value}`;
}

/**
 * 将毫秒时间戳格式化为本地时区 24 小时制的 `YYYY-MM-DD HH:mm`；入参非有限正数（或超出 `Date` 可表示范围）时返回空串，
 * 调用方据此跳过时间行。
 */
export function formatNativeMarkdownExportTime(epochMs: number): string {
  if (!Number.isFinite(epochMs) || epochMs <= 0) return '';
  const date = new Date(epochMs);
  if (Number.isNaN(date.getTime())) return '';
  return `${date.getFullYear()}-${padNativeMarkdownTimePart(date.getMonth() + 1)}-` +
    `${padNativeMarkdownTimePart(date.getDate())} ${padNativeMarkdownTimePart(date.getHours())}:` +
    `${padNativeMarkdownTimePart(date.getMinutes())}`;
}

/** 生成文档头元信息行：`> 导出时间：YYYY-MM-DD HH:mm · 共 N 轮对话`（英文 `> Exported at YYYY-MM-DD HH:mm · N rounds`）。 */
function nativeMarkdownExportHeader(roundCount: number, locale: NativeLocale): string {
  const exportedAt = formatNativeMarkdownExportTime(Date.now());
  return locale === 'en-US'
    ? `> Exported at ${exportedAt} · ${roundCount} rounds`
    : `> 导出时间：${exportedAt} · 共 ${roundCount} 轮对话`;
}

/**
 * 追加用户消息块：`**用户：**` 标签行、可选发送时间行 `*YYYY-MM-DD HH:mm*`、附件名引用行与正文
 * （整会话导出与自选轮次导出共用同一结构）。
 */
function pushNativeMarkdownUserBlock(lines: string[], msg: NativeConversationMessage, locale: NativeLocale,
  options: NativeMarkdownExportOptions): void {
  const isEn = locale === 'en-US';
  lines.push(isEn ? '**User:**' : '**用户：**', '');
  if (options.includeTimestamps) {
    const sentAt = formatNativeMarkdownExportTime(msg.createdAt);
    if (sentAt) {
      lines.push(`*${sentAt}*`, '');
    }
  }
  const files = msg.files ?? [];
  if (files.length > 0) {
    const names: string[] = [];
    for (let f = 0; f < files.length; f++) {
      const name = files[f].name.trim();
      if (name) names.push(name);
    }
    if (names.length > 0) {
      lines.push(isEn ? `> Attachments: ${names.join(', ')}` : `> 附件：${names.join('、')}`, '');
    }
  }
  const qText = msg.content.trim();
  if (qText) {
    lines.push(qText, '');
  } else if (files.length === 0) {
    lines.push(isEn ? '*(Empty)*' : '*（无文本）*', '');
  }
}

/**
 * 追加助手消息块：`**助手：**` 标签行、可选深度思考折叠块（与 Web / Android / iOS 四端统一，固定位于标签行之后、正文之前；
 * `includeThinking === false` 时完全不输出）与回复正文。
 */
function pushNativeMarkdownAssistantBlock(lines: string[], msg: NativeConversationMessage, locale: NativeLocale,
  options: NativeMarkdownExportOptions): void {
  const isEn = locale === 'en-US';
  lines.push(isEn ? '**Assistant:**' : '**助手：**', '');
  if (msg.replyEdit) lines.push(isEn ? '*Edited by user*' : '*用户已编辑*', '');
  const reasoning = (msg.reasoning || '').trim();
  if (!msg.replyEdit && options.includeThinking && reasoning) {
    lines.push('<details>');
    lines.push(isEn ? '<summary>Deep Thinking</summary>' : '<summary>深度思考</summary>');
    lines.push('', reasoning, '', '</details>', '');
  }
  const body = assistantContextText(msg).trim() || msg.content.trim();
  lines.push(body ? body : (isEn ? '*(No response)*' : '*（无正文内容）*'), '');
}

/**
 * 将用户在记忆面板勾选的若干对话轮次导出为双语适配的 Markdown 文本：
 * 结构与整会话导出一致（文档头、`## 第 k 轮` 自 1 重新编号、`**用户：**`、可选时间行、附件名、用户正文、
 * `**助手：**`、可选深度思考折叠块、助手正文），每轮以 `---` 分隔；`options` 缺省时等同于默认导出选项。
 */
export function exportSelectedNativeRoundsMarkdown(session: NativeConversation,
  roundIndices: number[], locale: NativeLocale,
  options: NativeMarkdownExportOptions = defaultNativeMarkdownExportOptions()): string {
  const rounds = extractNativeContextRounds(session);
  const validIndices: number[] = roundIndices
    .filter((idx: number): boolean => idx >= 0 && idx < rounds.length)
    .sort((a: number, b: number): number => a - b);
  const isEn = locale === 'en-US';
  const title = session.title.trim() ? session.title.trim() : (isEn ? 'Untitled Chat' : '未命名对话');
  const lines: string[] = [`# ${title}`, '', nativeMarkdownExportHeader(validIndices.length, locale), ''];
  for (let i = 0; i < validIndices.length; i++) {
    const round = rounds[validIndices[i]];
    lines.push(isEn ? `## Round ${i + 1}` : `## 第 ${i + 1} 轮`, '');
    pushNativeMarkdownUserBlock(lines, round.question, locale, options);
    pushNativeMarkdownAssistantBlock(lines, round.reply, locale, options);
    lines.push('---', '');
  }
  return lines.join('\n').trimEnd() + '\n';
}

/**
 * 将整条会话的可见消息链格式化为可读 Markdown 文档（含标题、导出时间与轮数文档头、轮次、可选发送时间、
 * 附件名称及折叠思考过程）；`options` 缺省时输出 = 既有结构 + 文档头一行。
 */
export function formatNativeSessionAsMarkdown(session: NativeConversation, locale: NativeLocale,
  options: NativeMarkdownExportOptions = defaultNativeMarkdownExportOptions()): string {
  const isEn = locale === 'en-US';
  const title = session.title.trim() ? session.title.trim() : (isEn ? 'Untitled Chat' : '未命名对话');
  const path = visibleMessages(session);
  const lines: string[] = [];
  let roundNum = 0;
  let openRound = false;
  for (let i = 0; i < path.length; i++) {
    const msg = path[i];
    if (msg.role === 'user') {
      roundNum += 1;
      openRound = true;
      lines.push(isEn ? `## Round ${roundNum}` : `## 第 ${roundNum} 轮`, '');
      pushNativeMarkdownUserBlock(lines, msg, locale, options);
    } else if (msg.role === 'assistant') {
      if (!openRound) {
        roundNum += 1;
        lines.push(isEn ? `## Round ${roundNum}` : `## 第 ${roundNum} 轮`, '');
      }
      openRound = false;
      pushNativeMarkdownAssistantBlock(lines, msg, locale, options);
    }
  }
  const documentLines: string[] = [`# ${title}`, '', nativeMarkdownExportHeader(roundNum, locale), ''];
  for (let i = 0; i < lines.length; i++) {
    documentLines.push(lines[i]);
  }
  return documentLines.join('\n').trimEnd() + '\n';
}

/** 将多条会话合并格式化为单份 Markdown 文档（会话间以 `---` 分隔；`options` 透传给每条会话，缺省为默认选项）。 */
export function formatNativeSessionsAsMarkdown(sessions: NativeConversation[], locale: NativeLocale,
  options: NativeMarkdownExportOptions = defaultNativeMarkdownExportOptions()): string {
  const parts: string[] = [];
  for (let i = 0; i < sessions.length; i++) {
    parts.push(formatNativeSessionAsMarkdown(sessions[i], locale, options).trimEnd());
  }
  return parts.length > 0 ? parts.join('\n\n---\n\n') + '\n' : '';
}

/** 根据勾选的轮次下标列表构造一条仅包含所选问答节点的独立派生 `NativeConversation`（用于选段备份导出）。 */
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
      replyEdit: round.reply.replyEdit ? { edited_at: round.reply.replyEdit.edited_at } : undefined,
      content: round.reply.content,
      reasoning: round.reply.replyEdit ? '' : round.reply.reasoning,
      createdAt: round.reply.createdAt,
      parentId: userNode.id,
      selectedChildId: undefined,
      status: round.reply.status,
      model: round.reply.model,
      stopReason: round.reply.stopReason,
      thinking: round.reply.thinking,
      search: round.reply.search,
      searchProvider: round.reply.searchProvider,
      sources: round.reply.sources,
      citations: round.reply.citations,
      toolTimeline: round.reply.replyEdit ? undefined : round.reply.toolTimeline,
      readLinks: round.reply.readLinks,
      prefillBlocks: round.reply.replyEdit ? undefined : round.reply.prefillBlocks,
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

/**
 * 校验模型生成的压缩摘要（检查结束原因非截断、非空且不含残留 `<think>` 标签，并确认包装后相较原轮次确有净 Token 节省），通过后构造 `NativeCompactionSpan`。
 */
export function acceptNativeCompactionSummary(target: NativeCompactionTarget, source: 'auto' | 'manual',
  rawText: string, stopReason: string, ruleDocTexts?: Map<string, string>, repeated?: Set<string>): NativeCompactionSpan {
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
    docTypes: parsed.docTypes,
    createdAt: now,
    updatedAt: now,
    source: source,
  };
  // The model was not asked to classify copies. Do not let a guessed replacement
  // key for one of them revoke the original whose presence permitted the omission.
  if (repeated?.size && span.docTypes) {
    const types: Record<string, string> = {};
    for (const round of target.rounds) {
      for (const file of round.question.files ?? []) {
        if (repeated.has(file.id) || !ruleDocTexts?.has(file.id)) continue;
        const kind = lookupNativeSpanDocType(span.docTypes, file);
        if (kind) types[file.id] = kind;
      }
    }
    span.docTypes = Object.keys(types).length ? types : undefined;
  }
  // Compare the existing prompt wrapper and acknowledgment with the original
  // turns, using the same estimator and per-pair overhead on both sides.
  const carried = selectCarriedNativeAttachmentsBySpan(target.rounds,
    [{ span: span, startRoundIndex: 0, endRoundIndex: target.rounds.length - 1 }]).get(0);
  const pair = toNativeCompactionMessagePair(span, carried);
  // FL-29：本段新被分类为 rule_or_persona / rule_replace 且即将迁入顶部原文锚定的规则文档，会额外占用投影 Token；
  // 与 Android CompactionGuard 对齐，在“压缩后总投影”和“压缩前实际基线”两侧对称计入同一批新锚定文档，避免漏算或误拒。
  let newlyAnchoredRuleTokens = 0;
  if (ruleDocTexts && ruleDocTexts.size > 0 && span.docTypes) {
    const seenFiles = new Set<string>();
    const pickedFiles: string[] = [];
    let pickedChars = 0;
    for (let rIdx = target.rounds.length - 1; rIdx >= 0 && pickedFiles.length < MAX_VERBATIM_RULE_ANCHOR_DOCS; rIdx--) {
      const files = target.rounds[rIdx].question.files ?? [];
      for (let fIdx = files.length - 1; fIdx >= 0 && pickedFiles.length < MAX_VERBATIM_RULE_ANCHOR_DOCS; fIdx--) {
        const file = files[fIdx];
        if (seenFiles.has(file.id) || file.isImage || file.excludeFromMemory) continue;
        seenFiles.add(file.id);
        const cls = lookupNativeSpanDocType(span.docTypes, file);
        if (!cls || (cls !== 'rule_or_persona' && !cls.startsWith('rule_replace:'))) continue;
        const text = ruleDocTexts.get(file.id);
        if (!text || !isEligibleNativeDocForClassification(file, text)) continue;
        if (pickedChars + text.length > MAX_VERBATIM_RULE_ANCHOR_CHARS) continue;
        pickedFiles.push(file.id);
        pickedChars += text.length;
        newlyAnchoredRuleTokens += estimateNativeTextTokens(text);
      }
    }
  }
  const projected = estimateNativeTextTokens(pair.userText) + estimateNativeTextTokens(pair.assistantText) + 16 +
    newlyAnchoredRuleTokens;
  const originalBaseline = target.originalTokensEstimate + newlyAnchoredRuleTokens;
  if (projected >= originalBaseline) throw new NativeCompactionRejection('no_savings', tokens);
  return span;
}

/**
 * 上下文压缩批处理执行器。
 * 支持首块串行锚定 + 后续最高 3 路并发摘要、附件文本异步读取可取消竞争、HTTP 413 自动二分拆块/剥离前序摘要重试，以及限流/故障安全暂停。
 */
export class NativeCompactionRunner {
  private aborted: boolean = false;
  private readonly activeClients: Set<NativeChatClient> = new Set<NativeChatClient>();
  private readonly pending: Set<() => void> = new Set<() => void>();
  private readonly proof?: NativeCompactionRuleProof;

  constructor(proof?: NativeCompactionRuleProof) {
    this.proof = proof;
  }

  // Consult the same full-text projection as chat. An uncompressed tail, a recent
  // summary mentioning a document, or an out-of-budget cached file cannot qualify.
  private earlierRules(target: NativeCompactionTarget): NativeAttachment[] {
    if (!this.proof || target.startRoundNumber <= 1 || !target.rounds.some((r: NativeContextRound): boolean =>
      !!r.question.files?.some((f: NativeAttachment): boolean => !f.isImage && !f.excludeFromMemory))) return [];
    const session = this.proof.session();
    if (!session?.compactions?.length || session.id !== target.sessionId) return [];
    const path = visibleMessages(session);
    const rounds = extractNativeContextRounds(session, path);
    const active = resolveActiveNativeCompactions(rounds, session.compactions);
    const anchors = resolveActiveVerbatimRuleDocs(session, rounds, active, []).anchored;
    const prior: NativeAttachment[] = [];
    let before = false;
    for (let i = path.length - 1; i >= 0 && anchors.size; i--) {
      const q = path[i];
      if (q.role !== 'user') continue;
      if (this.proof.suspended(q.content)) break;
      if (q.id === target.startMessageId) {
        before = true;
        continue;
      }
      if (!before) continue;
      for (const f of q.files ?? []) if (anchors.get(f.id) === f) prior.push(f);
    }
    return prior;
  }

  private async repeatsRule(file: NativeAttachment, text: string, prior: NativeAttachment[],
    stopped: () => boolean): Promise<boolean> {
    const mime = file.mimeType.trim().toLowerCase();
    if (!this.proof || !prior.length || !mime) return false;
    const session = this.proof.session();
    let digest = '';
    for (const anchor of prior) {
      if (anchor.id === file.id || anchor.size !== file.size || anchor.mimeType.trim().toLowerCase() !== mime ||
        verbatimRuleDocLookup(session, anchor) !== text) continue;
      if (!digest) digest = await this.proof.digest(file, stopped);
      if (!digest || stopped()) return false;
      if (digest === await this.proof.digest(anchor, stopped)) return true;
    }
    return false;
  }

  /** 立即中止所有正在运行的摘要 HTTP 客户端并唤醒挂起的附件读取任务。 */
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

  private async summarizeTarget(
    baseConfig: NativeChatConfig,
    work: NativeCompactionWork,
    source: 'auto' | 'manual',
    paused: () => boolean,
    readAttachmentText?: NativeCompactionRuleDocReader,
    isCurrent?: () => boolean
  ): Promise<NativeCompactionSpan | undefined> {
    const target = work.target;
    const repeated = new Set<string>();
    let extractedFileTexts: Map<string, string> | undefined = undefined;
    if (readAttachmentText) {
      const prior = this.earlierRules(target);
      const stopped = (): boolean => this.aborted || paused() || (!!isCurrent && !isCurrent());
      const textMap = new Map<string, string>();
      const ruleTexts = new Map<string, NativeEligibleRuleDoc>();
      work.eligibleRuleTexts = ruleTexts;
      let remainingChars = MAX_COMPACTION_ATTACHMENT_CHARS_PER_CHUNK;
      for (const round of target.rounds) {
        if (remainingChars <= 256) break;
        const files = round.question.files ?? [];
        for (const file of files) {
          if (this.aborted || paused()) return undefined;
          if (isCurrent && !isCurrent()) throw new NativeCompactionRejection('changed');
          if (remainingChars <= 256) break;
          if (file.excludeFromMemory || file.isImage || textMap.has(file.id) || repeated.has(file.id)) continue;
          try {
            let stopRead: () => void = (): void => {};
            const canceled = new Promise<string | null>((resolve): void => {
              stopRead = (): void => { resolve(null); };
            });
            this.pending.add(stopRead);
            let rawText: string | NativeDocumentTextReadResult | null;
            try {
              const pendingRead: Promise<string | NativeDocumentTextReadResult | null> = readAttachmentText(file);
              rawText = await Promise.race([pendingRead, canceled]);
            } finally {
              this.pending.delete(stopRead);
            }
            let text: string | null = null;
            let complete = false;
            let contentVersion = '';
            if (typeof rawText === 'string') {
              text = rawText;
              complete = !!rawText.trim() && !hasNativeTruncationMarker(rawText);
            } else if (rawText) {
              text = rawText.text;
              complete = rawText.complete === true;
              contentVersion = rawText.contentVersion ?? '';
            }
            if (text && text.trim()) {
              const trimmed = text.trim();
              if (complete && isEligibleNativeDocForClassification(file, trimmed)) {
                if (prior.length && await this.repeatsRule(file, trimmed, prior, stopped).catch((): boolean => false)) {
                  repeated.add(file.id);
                  continue;
                }
                // FL-29：此时模型尚未响应/验收，先暂存在任务内；仅当摘要通过验收且成功提交后再写入全局规则原文缓存，
                // 避免失败、截断、被取消或未节省上下文的压缩提前污染后续投影与统计。
                ruleTexts.set(file.id, { file: file, text: trimmed, contentVersion: contentVersion });
              }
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
    if (this.aborted || paused()) return undefined;
    if (isCurrent && !isCurrent()) throw new NativeCompactionRejection('changed');
    let prompt = formatTranscriptForNativeCompaction(target, extractedFileTexts, repeated);
    const encoder = new util.TextEncoder();
    work.sentBytes = encoder.encodeInto(JSON.stringify(prompt)).byteLength;
    // Live prior summaries and attachment excerpts may have grown since the rejected request.
    // A split must actually reduce the serialized input. Never truncate the underlying conversation.
    if (work.rejectedBytes !== undefined && work.sentBytes >= work.rejectedBytes) {
      if (target.previousSummaries.length) {
        target.previousSummaries = [];
        target.strippedPreviousSummaries = true;
        prompt = formatTranscriptForNativeCompaction(target, extractedFileTexts, repeated);
        work.sentBytes = encoder.encodeInto(JSON.stringify(prompt)).byteLength;
      }
      if (work.sentBytes >= work.rejectedBytes) throw new NativeCompactionRejection('too_large');
    }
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
        allowUsageFallback: false,
        requestTitle: false,
      };
      const message: NativeChatMessage = { role: 'user', content: prompt };
      const outcome = await client.send(config, [message], (content: string, _reasoning: string): void => {
        if (content) rawText += content;
      });
      if (this.aborted) return undefined;
      return acceptNativeCompactionSummary(target, source, rawText, outcome.stopReason, extractedFileTexts, repeated);
    } catch (err) {
      if (err instanceof NativeCompactionRejection) throw err;
      if (rawText) throw new NativeCompactionRejection('incomplete', estimateNativeTextTokens(rawText));
      throw err instanceof Error ? err : new Error('compaction_failed');
    } finally {
      this.activeClients.delete(client);
    }
  }

  /**
   * 调度并执行一批压缩目标，支持实时进度回调、单块结果回调与动态获取前序已完成记忆。
   */
  async runTargets(
    baseConfig: NativeChatConfig,
    initialTargets: NativeCompactionTarget[],
    source: 'auto' | 'manual',
    onSpanCompleted: (span: NativeCompactionSpan, target: NativeCompactionTarget) => boolean,
    onProgress?: (progress: NativeCompactionProgress) => void,
    getLivePreviousSummaries?: (beforeRoundIndex: number) => NativeCompactionSpan[],
    readAttachmentText?: NativeCompactionRuleDocReader,
    onBlock?: (result: NativeCompactionBlockResult) => void,
    isCurrent?: () => boolean
  ): Promise<NativeCompactionOutcome> {
    if (initialTargets.length === 0) {
      return { status: 'empty', succeeded: 0, failed: 0, skipped: 0, uncovered: [], total: 0 };
    }
    const queue = initialTargets.map<NativeCompactionWork>((target: NativeCompactionTarget): NativeCompactionWork =>
      ({ target }));
    const uncovered: NativeCompactionBlockResult[] = [];
    let skippedCount = 0;
    let totalCount = queue.length;
    let doneCount = 0;
    let succeeded = 0;
    let failed = 0;
    let stopScheduling = false;
    let firstErrorCode: number | undefined = undefined;
    let firstFailure: NativeCompactionFailure | undefined = undefined;
    const reportBlock = (target: NativeCompactionTarget,
      result: NativeCompactionFailure | 'accepted' | 'aborted' | 'skipped', tokens: number = 0): void => {
      const block: NativeCompactionBlockResult = {
        start: target.startRoundNumber, end: target.endRoundNumber, original: target.originalTokensEstimate,
        summary: tokens, result: result,
      };
      if (result !== 'accepted') uncovered.push(block);
      if (result === 'skipped') skippedCount++;
      onBlock?.(block);
    };

    onProgress?.({ done: 0, total: totalCount });

    const paused = (): boolean => stopScheduling;
    const processOne = async (work: NativeCompactionWork): Promise<void> => {
      const rawTarget = work.target;
      const livePrev = rawTarget.strippedPreviousSummaries === true
        ? rawTarget.previousSummaries
        : (getLivePreviousSummaries ? getLivePreviousSummaries(rawTarget.startRoundNumber - 1) : rawTarget.previousSummaries);
      const previous = livePrev.length || rawTarget.strippedPreviousSummaries ?
        livePrev : rawTarget.previousSummaries;
      const nextTarget: NativeCompactionTarget = {
        sessionId: rawTarget.sessionId,
        rounds: rawTarget.rounds,
        startMessageId: rawTarget.startMessageId,
        endMessageId: rawTarget.endMessageId,
        startRoundNumber: rawTarget.startRoundNumber,
        endRoundNumber: rawTarget.endRoundNumber,
        scene: rawTarget.scene,
        title: rawTarget.title,
        originalTokensEstimate: rawTarget.originalTokensEstimate,
        previousSummaries: previous,
        strippedPreviousSummaries: rawTarget.strippedPreviousSummaries,
      };
      work.target = nextTarget;
      try {
        const span = await this.summarizeTarget(baseConfig, work, source, paused, readAttachmentText, isCurrent);
        if (!span || this.aborted) {
          reportBlock(nextTarget, this.aborted ? 'aborted' : 'skipped');
          return;
        }
        if ((isCurrent && !isCurrent()) || !onSpanCompleted(span, nextTarget)) {
          throw new NativeCompactionRejection('changed', span.summaryTokensEstimate);
        }
        // 验收并成功提交后才写入全局原文缓存，随后投影/统计可立即把新规则文档挂到静态锚定块。
        if (work.eligibleRuleTexts && nextTarget.sessionId) {
          const targetSessionId = nextTarget.sessionId;
          work.eligibleRuleTexts.forEach((doc: NativeEligibleRuleDoc): void => {
            cacheNativeCompactionDocText(targetSessionId, doc.file, doc.text, doc.contentVersion);
          });
        }
        succeeded += 1;
        doneCount += 1;
        reportBlock(nextTarget, 'accepted', span.summaryTokensEstimate);
        onProgress?.({ done: doneCount, total: totalCount });
      } catch (err) {
        if (this.aborted) {
          reportBlock(nextTarget, 'aborted');
          return;
        }
        const status = err instanceof NativeModelError && err.status >= 400 ? err.status : undefined;
        const decision = nativeCompactionRecovery(err instanceof Error ? err : new Error('compaction_failed'));
        if (decision.action === 'resize' && !stopScheduling && work.sentBytes !== undefined) {
          const split = splitNativeCompactionTarget(nextTarget);
          if (split) {
            queue.unshift({ target: split.left, rejectedBytes: work.sentBytes },
              { target: split.right, rejectedBytes: work.sentBytes });
            totalCount += 1;
            onProgress?.({ done: doneCount, total: totalCount });
            return;
          }
          if (nextTarget.previousSummaries.length > 0) {
            const stripped: NativeCompactionTarget = {
              sessionId: nextTarget.sessionId,
              rounds: nextTarget.rounds,
              startMessageId: nextTarget.startMessageId,
              endMessageId: nextTarget.endMessageId,
              startRoundNumber: nextTarget.startRoundNumber,
              endRoundNumber: nextTarget.endRoundNumber,
              scene: nextTarget.scene,
              title: nextTarget.title,
              originalTokensEstimate: nextTarget.originalTokensEstimate,
              previousSummaries: nextTarget.previousSummaries.length > 1 ?
                nextTarget.previousSummaries.slice(0, 1) : [],
              strippedPreviousSummaries: true,
            };
            queue.unshift({ target: stripped, rejectedBytes: work.sentBytes });
            return;
          }
        }
        if (decision.action === 'pause') {
          // Let already dispatched successful requests commit. Pending readers must not start a new one.
          stopScheduling = true;
          this.pending.forEach((wake: () => void): void => wake());
        }
        reportBlock(nextTarget, decision.reason, err instanceof NativeCompactionRejection ? err.tokens : 0);
        failed += 1;
        doneCount += 1;
        if (firstFailure === undefined) {
          firstFailure = decision.reason;
          firstErrorCode = status;
        }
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
      while (!this.aborted && !stopScheduling && queue.length > 0 && queue[0].target.startRoundNumber === 1) {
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

    for (const skipped of queue) reportBlock(skipped.target, this.aborted ? 'aborted' : 'skipped');
    uncovered.sort((a: NativeCompactionBlockResult, b: NativeCompactionBlockResult): number => a.start - b.start);
    if (this.aborted) {
      return { status: 'aborted', succeeded, failed, skipped: skippedCount, uncovered, total: totalCount };
    }
    const finalStatus: NativeCompactionOutcomeStatus =
      succeeded === totalCount ? 'success'
        : (succeeded > 0 ? 'partial' : 'failed');
    return {
      status: finalStatus,
      succeeded: succeeded,
      failed: failed,
      skipped: skippedCount,
      uncovered,
      total: totalCount,
      errorCode: firstErrorCode,
      failureReason: firstFailure,
    };
  }
}
