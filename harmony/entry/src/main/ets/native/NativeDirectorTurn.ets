/**
 * 模块职责：编排多角色导演模式（Director Turn）的三阶段回合协议：解析导演 XML `<call_character>` 指令、路由模型、隔离构建单个演员角色的历史上下文，以及将演员独立反馈汇总进入最终合成阶段（Synthesis）。
 * 调用链与依赖：
 * - 上游由 `NativeReplyStream.ets` 在启用角色剧场/导演编排的回复流中调用；
 * - 下游依赖 `NativeCharacterStudio.ets`（角色卡匹配与 XML 标签解析/流式前缀隐藏）、`NativeChatClient.ets`、`NativeConversation.ets` 及 `NativeContextCompaction.ets`。
 * 核心约束：
 * 1. 先全量校验后计费调用：必须校验所有 `<call_character>` 标签完整闭合且全部角色均存在于当前剧组（`cast`）后，才允许发起最多 `MAX_AUTOMATIC_CALLS`（3 个）付费角色子请求。
 * 2. 角色间记忆隔离：每个角色子请求仅能看到自身在该会话已采纳历史轮次中的最近 2 次调用记录（问题限 1600 字符、回答限 2400 字符），严禁跨角色串台泄露其他演员的原始反馈；隐藏的 XML 标签流与展示给用户的可见正文严格分离。
 */
import {
  CharacterCard, CharacterInvocationRecord, extractCharacterCalls, matchCharacterInCast,
  ParsedCharacterCall, visibleDirectorStreamPrefix,
} from './NativeCharacterStudio';
import { NativeChatConfig, NativeChatFileRef, NativeChatMessage } from './NativeChatClient';
import { NativeConversation, NativeConversationMessage, visibleMessages } from './NativeConversation';
import { projectNativeContextItems } from './NativeContextCompaction';

const MAX_AUTOMATIC_CALLS = 3;

/** FL-58：对子角色文本/姓名做 XML 实体转义，防止 `<call_character>`、`<character_response>` 等控制标签注入 Pass 2 协议边界。 */
export function escapeDirectorXmlText(value: string): string {
  return value.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

export function escapeDirectorXmlAttr(value: string): string {
  return escapeDirectorXmlText(value).replace(/"/g, '&quot;').replace(/'/g, '&#39;');
}

/**
 * 将单个演员的独立反馈封装为 Pass 2 合成阶段使用的 `<character_response>` 块。
 * 演员输出中的任何控制/递归标签都会被实体转义为纯文本，模型只能将其视为台词内容，无法伪造新的导演指令或提前闭合协议块。
 */
export function buildDirectorCharacterResponseBlock(name: string, reply: string): string {
  const safeName = escapeDirectorXmlAttr(name.trim());
  const safeReply = escapeDirectorXmlText(reply.trim());
  return `<character_response name="${safeName}">\n${safeReply}\n</character_response>`;
}

/** 单个已匹配到具体角色卡（`actor`）的导演调用计划项。 */
export interface NativeDirectorCall {
  actor: CharacterCard;
  call: ParsedCharacterCall;
}

/** 导演首轮输出解析结果：包含待执行的演员调用列表、超出上限被省略的数量、前置可见文本及校验错误类型。 */
export interface NativeDirectorPlan {
  calls: NativeDirectorCall[];
  omitted: number;
  preText: string;
  error?: 'incomplete' | 'unknown';
}

/**
 * 解析并校验导演阶段完整输出中的 `<call_character>` 调用计划（标签未闭合返回 `'incomplete'`，角色不存在返回 `'unknown'`，超出 3 个自动截断执行数量）。
 */
export function planNativeDirectorCalls(raw: string, cast: CharacterCard[]): NativeDirectorPlan {
  const parsed = extractCharacterCalls(raw);
  const starts = raw.match(/<call_character\b/gi)?.length ?? 0;
  const ends = raw.match(/<\/call_character>/gi)?.length ?? 0;
  if (starts !== ends || parsed.calls.length !== starts) {
    return { calls: [], omitted: 0, preText: '', error: 'incomplete' };
  }
  // Validate the entire response before any paid character call. The cap limits
  // execution only. A fourth complete tag does not make the first three invalid.
  const calls: NativeDirectorCall[] = [];
  for (const call of parsed.calls) {
    const actor = matchCharacterInCast(call.characterName, cast);
    if (!actor) return { calls: [], omitted: 0, preText: '', error: 'unknown' };
    if (calls.length < MAX_AUTOMATIC_CALLS) calls.push({ actor, call });
  }
  return { calls, omitted: starts - calls.length, preText: parsed.preText };
}

/**
 * 为导演规划阶段选择合适模型：当使用官方 DeepSeek API Key 且配置为 `deepseek-reasoner` 时自动切换为 `deepseek-chat` 以降低延迟并稳定 XML 输出。
 */
export function nativeDirectorModel(config: NativeChatConfig): string {
  return !config.accountToken && (config.protocol === 'openai' || !config.protocol) &&
    /^https:\/\/api\.deepseek\.com(?::443)?(?:\/|$)/i.test(config.baseUrl.trim()) &&
    config.model.trim().toLowerCase() === 'deepseek-reasoner' ? 'deepseek-chat' : config.model;
}

/**
 * 为特定被调用角色（`characterId`）构建独立上下文消息序列：仅回填当前可见且已完成分支上属于该角色自身的最近 2 次历史演绎问答，最后附上本轮导演提示词。
 */
export function nativeDirectorActorMessages(session: NativeConversation, history: NativeConversationMessage[],
  invocations: CharacterInvocationRecord[], characterId: string, prompt: string): NativeChatMessage[] {
  const accepted = new Map<string, number>();
  const eligible = new Set<string>(history.map((message: NativeConversationMessage): string => message.id));
  for (const item of projectNativeContextItems(session, visibleMessages(session).slice(0, -2))) {
    const answer = item.kind === 'round' ? item.round?.reply : undefined;
    if (answer && eligible.has(answer.id) && answer.status === 'done' && !answer.failure &&
      (!answer.stopReason || answer.stopReason === 'end_turn')) accepted.set(answer.id, accepted.size);
  }
  const records = invocations.filter((record: CharacterInvocationRecord): boolean =>
    record.sessionId === session.id && record.characterId === characterId && record.status === 'done' &&
    accepted.has(record.assistantMessageId) && !!record.promptToCharacter.trim() && !!record.characterReply.trim());
  records.sort((left: CharacterInvocationRecord, right: CharacterInvocationRecord): number =>
    (accepted.get(left.assistantMessageId) ?? 0) - (accepted.get(right.assistantMessageId) ?? 0) ||
    left.seqOrder - right.seqOrder);
  const messages: NativeChatMessage[] = [];
  for (const record of records.slice(-2)) {
    messages.push({ role: 'user', content: record.promptToCharacter.slice(0, 1600) });
    messages.push({ role: 'assistant', content: record.characterReply.slice(0, 2400) });
  }
  messages.push({ role: 'user', content: prompt });
  return messages;
}

/**
 * 单轮导演编排状态容器：在规划阶段隐藏流式 `<call_character>` XML 标签，进入合成阶段（`synthesize`）后拼接演员真实反馈并直接追加最终叙事正文。
 */
// Keeps the hidden XML stream separate from the visible transcript. Only the
// final synthesis receives actor responses, never another character.
export class NativeDirectorTurn {
  raw: string;
  prepared: Map<string, NativeChatFileRef> | null = null;
  imageCap?: number;
  private followup: NativeChatMessage[] = [];
  hasSynthesisText: boolean = false;

  constructor(initial: string) {
    this.raw = initial;
  }

  isSynthesis(): boolean {
    return this.followup.length > 0;
  }

  append(content: string, delta: string): string {
    if (this.isSynthesis()) {
      if (delta.trim()) this.hasSynthesisText = true;
      return content + delta;
    }
    this.raw += delta;
    return visibleDirectorStreamPrefix(this.raw);
  }

  synthesize(responses: string[]): void {
    this.followup = [
      { role: 'assistant', content: this.raw },
      { role: 'user', content: '系统已收到上述角色的独立反馈：\n\n' + responses.join('\n\n') +
        '\n\n请立刻基于这些真实角色表现，融合场景与叙事节奏，直接输出最终正文（严禁再次输出 <call_character> 标签）。' },
    ];
  }

  messages(base: NativeChatMessage[]): NativeChatMessage[] {
    return this.isSynthesis() ? [...base, ...this.followup] : base;
  }
}
