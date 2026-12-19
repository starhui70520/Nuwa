/**
 * 模块职责：角色创作工作室（Character Studio）核心领域模型与纯算法引擎，涵盖：
 * 1. 角色卡（`CharacterCard`）、双轨记忆（`CharacterMemoryEntry`）、世界书（`WorldbookEntry`）、创作项目（`CreationGroup`）与会话绑定模型；
 * 2. 微信/LINE 多气泡自然分段与流式未闭合气泡切分器（`splitCharacterChatBubbles` / `splitStreamingCharacterBubbles`）；
 * 3. `< 2ms` 本地三层知识检索引擎（常驻词条/状态 -> 关键词触发 + 1 跳关联扩展 -> IDF 混合补召）与“信息迷雾”（角色视角机密隔离）；
 * 4. 角色单聊与导演统筹多智能体（`<call_character>` XML 协议）系统提示词组装、流式标签隐藏与提前切流判定；
 * 5. 双轨记忆防磨损整理器（不可变历史 `事件/偏好` 防覆写 + 可变 `状态/关系/秘密` 槽位归一化唯一覆写）；
 * 6. 多格式角色卡与项目包编解码器（PNG tEXt/zTXt/iTXt V1/V2/V3、CHARX ZIP V3、SillyTavern JSON/WorldInfo、AI 视觉提取及跨端兼容全量备份与延迟会话绑定重映射）。
 * 调用链与依赖：
 * - 上游：由 `pages/NativeChat.ets`、`NativeCharacterStudioSheets.ets`、`NativeCharacterStudioStorage.ets`、`NativeCharacterVision.ets` 及 `NativeChatBackup.ets` 调用；
 * - 下游：依赖 `@kit.ArkTS`、`@kit.BasicServicesKit`（`zlib`）、`./NativeContextCompaction`（Token 估算）、`./NativeConversation` 与 `./NativeStudioProjectImport`。
 * 核心约束：
 * 1. 纯不可变快照演进：所有 `*InSnapshot` 辅助函数均返回全新浅拷贝快照引用，确保 ArkUI `@Prop` / `@Watch` 变更检测可靠触发；
 * 2. 信息迷雾硬隔离：`retrieveLocalKnowledge` 传入 `forCharacter` 时，严禁召回 `visibilityScope === 'director'` 或未授权给该角色的 `'specific'` 词条，命中触发词但被隔离的词条仅记入 `blockedSecretTitles` 供检索沙盒诊断；
 * 3. 防解压炸弹与严格 ArkTS 兼容：PNG 块与 CHARX `card.json` 解压上限 `4 MiB`，CHARX 头像上限 `8 MiB`；所有 JSON 反序列化均通过 `asRecord`/`readStr` 类型守卫访问，零动态异常抛出。
 */
import {
  alternateId, characterBody, importedCharacter, loreBody, mergeStudioProject
} from './NativeStudioProjectImport';
import { NativeConversationSummary } from './NativeConversation';
import { zlib } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { estimateNativeTextTokens } from './NativeContextCompaction';

/** 世界书词条激活方式：常驻注入、关键词触发或仅导演手动检索。 */
export type LoreActivationMode = 'always' | 'keyword' | 'manual';
/** 世界书词条对角色的可见性范围（信息迷雾权限）：全员公开、仅指定角色知情或仅导演主会话机密。 */
export type LoreVisibilityScope = 'all' | 'specific' | 'director';
/** 聊天会话绑定的工作室运行模式：角色 1v1 单聊或导演统筹多角色创作会话。 */
export type SessionRoleMode = 'character_chat' | 'creation_session';
/** 创作会话中单次子角色独立演绎调用的执行状态。 */
export type CharacterCallStatus = 'streaming' | 'done' | 'error';

/** 无自定义图片头像时的内置渐变徽章预设规格。 */
export interface CharacterAvatarPresetSpec {
  key: string;
  badgeGlyph: string;
  startColor: string;
  endColor: string;
  labelZh: string;
}

export const CHARACTER_AVATAR_PRESETS: CharacterAvatarPresetSpec[] = [
  { key: 'ink_sword', badgeGlyph: '侠', startColor: '#1E293B', endColor: '#334155', labelZh: '玄墨侠影' },
  { key: 'jade_herb', badgeGlyph: '药', startColor: '#0F766E', endColor: '#14B8A6', labelZh: '青囊药香' },
  { key: 'crimson_crown', badgeGlyph: '焰', startColor: '#991B1B', endColor: '#DC2626', labelZh: '赤焰长歌' },
  { key: 'moon_scholar', badgeGlyph: '月', startColor: '#312E81', endColor: '#6366F1', labelZh: '月华清辉' },
  { key: 'cyber_neon', badgeGlyph: '电', startColor: '#1D4ED8', endColor: '#06B6D4', labelZh: '霓虹骇客' },
  { key: 'amber_detective', badgeGlyph: '探', startColor: '#92400E', endColor: '#D97706', labelZh: '迷雾探案' },
  { key: 'sakura_muse', badgeGlyph: '樱', startColor: '#9D174D', endColor: '#EC4899', labelZh: '落樱幻梦' },
  { key: 'star_oracle', badgeGlyph: '星', startColor: '#4C1D95', endColor: '#8B5CF6', labelZh: '星穹秘语' },
];

/** 根据预设键名查找内置渐变头像规格，未命中时回退至首项默认预设（`ink_sword`）。 */
export function resolveAvatarPreset(key?: string): CharacterAvatarPresetSpec {
  const clean = (key ?? '').trim();
  for (let i = 0; i < CHARACTER_AVATAR_PRESETS.length; i++) {
    if (CHARACTER_AVATAR_PRESETS[i].key === clean) {
      return CHARACTER_AVATAR_PRESETS[i];
    }
  }
  return CHARACTER_AVATAR_PRESETS[0];
}

export const MEMORY_DEFAULT_CATEGORY = '事件';
export const MEMORY_CATEGORIES: string[] = ['事件', '关系', '状态', '秘密', '偏好'];

/** 角色单条长期记忆或动态状态槽位记录。 */
export interface CharacterMemoryEntry {
  id: string;
  characterId: string;
  content: string;
  keywords: string[];
  category: string;
  slotKey: string;
  isPinned: boolean;
  sourceSessionId?: string;
  createdAt: number;
  updatedAt: number;
}

/** 判断记忆条目是否属于允许按槽位原地更新的可变状态类别（`状态` / `关系` / `秘密` 或显式携带 `slotKey`）。 */
export function isMutableMemoryCategory(entry: CharacterMemoryEntry): boolean {
  return entry.category === '状态' || entry.category === '关系' || entry.category === '秘密' ||
    entry.slotKey.trim().length > 0;
}

/** 角色卡完整实体定义（包含人设、开场白、头像及专属双轨记忆库）。 */
export interface CharacterCard {
  id: string;
  name: string;
  aliases: string[];
  avatarPreset: string;
  avatarUri?: string;
  personality: string;
  persona: string;
  openingGreeting: string;
  memories: CharacterMemoryEntry[];
  createdAt: number;
  updatedAt: number;
}

/** 合并角色卡的 `personality` 与 `persona` 非空段落为统一设定文本。 */
export function combinedCharacterPersona(card: CharacterCard): string {
  const parts: string[] = [];
  const p1 = card.personality.trim();
  const p2 = card.persona.trim();
  if (p1.length > 0) parts.push(p1);
  if (p2.length > 0) parts.push(p2);
  return parts.join('\n\n');
}

/** 创作项目世界书单条设定词条结构。 */
export interface WorldbookEntry {
  id: string;
  groupId: string;
  title: string;
  category: string;
  content: string;
  keywords: string[];
  activationMode: LoreActivationMode;
  visibilityScope: LoreVisibilityScope;
  allowedCharacterIds: string[];
  priority: number;
  enabled: boolean;
  createdAt: number;
  updatedAt: number;
}

/** 依据信息迷雾可见性规则判定指定角色是否有权知晓该世界书词条。 */
export function isLoreVisibleToCharacter(entry: WorldbookEntry, characterId: string): boolean {
  if (entry.visibilityScope === 'all') return true;
  if (entry.visibilityScope === 'specific') {
    return entry.allowedCharacterIds.indexOf(characterId) >= 0;
  }
  return false;
}

/** 多角色创作项目（企划分组）实体，关联参演角色列表与专属世界书。 */
export interface CreationGroup {
  id: string;
  name: string;
  description: string;
  characterIds: string[];
  createdAt: number;
  updatedAt: number;
}

/** 聊天会话 ID 与角色单聊或创作项目的绑定关系（跨包导入时保留 `sourceSessionId` 与 `sessionCreatedAt` 以支持延迟匹配）。 */
export interface SessionCreationBinding {
  sessionId: string;
  mode: SessionRoleMode;
  // Only imported links carry these fields. Local bindings always stay on their own branch.
  sourceSessionId?: string;
  sessionCreatedAt?: number;
  groupId?: string;
  characterId?: string;
  createdAt: number;
}

/** 导演主会话通过 `<call_character>` 唤起子角色独立演绎的单次审计与 UI 展示记录。 */
export interface CharacterInvocationRecord {
  id: string;
  sessionId: string;
  assistantMessageId: string;
  characterId: string;
  characterName: string;
  avatarPreset: string;
  avatarUri?: string;
  injectedKnowledge: string;
  promptToCharacter: string;
  characterReply: string;
  recalledMemoriesUsed: number;
  triggeredLoreTitles: string[];
  status: CharacterCallStatus;
  elapsedMs?: number;
  seqOrder: number;
  createdAt: number;
}

/** 本地三层知识检索引擎的单轮召回结果（含各层命中词条、角色记忆及被信息迷雾拦截的机密标题）。 */
export interface KnowledgeRetrievalResult {
  pinnedLore: WorldbookEntry[];
  triggeredLore: WorldbookEntry[];
  ftsRecalledLore: WorldbookEntry[];
  pinnedMemories: CharacterMemoryEntry[];
  activeStateMemories: CharacterMemoryEntry[];
  recalledMemories: CharacterMemoryEntry[];
  blockedSecretTitles: string[];
}

/** 统计知识检索结果中命中的世界书词条与角色记忆总条数。 */
export function retrievalTotalHitCount(res: KnowledgeRetrievalResult): number {
  return res.pinnedLore.length + res.triggeredLore.length + res.ftsRecalledLore.length +
    res.pinnedMemories.length + res.activeStateMemories.length + res.recalledMemories.length;
}

/** 提取本次知识检索命中的所有去重世界书词条标题列表。 */
export function retrievalMatchedLoreTitles(res: KnowledgeRetrievalResult): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  const all: WorldbookEntry[] = [...res.pinnedLore, ...res.triggeredLore, ...res.ftsRecalledLore];
  for (let i = 0; i < all.length; i++) {
    const title = all[i].title;
    if (!seen.has(title)) {
      seen.add(title);
      out.push(title);
    }
  }
  return out;
}

export interface StudioAvatarAsset {
  characterId: string;
  ext: string;
  data: string;
}

export interface StudioPackagePayload {
  bindings?: SessionCreationBinding[];
  avatars?: StudioAvatarAsset[];
  group?: CreationGroup;
  groups: CreationGroup[];
  characters: CharacterCard[];
  worldbook: WorldbookEntry[];
  sourceFormat: string;
}

export type ImportedCharacterSourceKind =
  'PNG 角色卡 (V3)' | 'PNG 角色卡 (V2)' | 'PNG 角色卡 (V1)' | 'CHARX 角色卡 (V3)' | 'JSON 角色卡' | 'AI 识图提取';

export interface ImportedCharacterDraft {
  name: string;
  aliases: string[];
  persona: string;
  openingGreeting: string;
  alternateGreetings: string[];
  embeddedWorldbook: WorldbookEntry[];
  worldbookName: string;
  creatorNotes: string;
  avatarImageBytes?: Uint8Array;
  avatarExt: string;
  sourceKind: ImportedCharacterSourceKind;
}

export interface ParsedCharacterCall {
  characterName: string;
  injectedKnowledge: string;
  promptToCharacter: string;
}

export interface ExtractedCharacterCallsResult {
  preText: string;
  calls: ParsedCharacterCall[];
}

export interface StreamingCharacterBubbles {
  committedBubbles: string[];
  activeBubble?: string;
  showTypingIndicator: boolean;
}

export interface PromptPair {
  system: string;
  user: string;
}

/** 角色创作工作室持久化的顶层完整状态快照（`version: 1`）。 */
export interface CharacterStudioSnapshot {
  version: number;
  characters: CharacterCard[];
  creationGroups: CreationGroup[];
  worldbookEntries: WorldbookEntry[];
  bindings: SessionCreationBinding[];
  invocations: CharacterInvocationRecord[];
}

/** 构造空的角色创作工作室初始快照。 */
export function createEmptyStudioSnapshot(): CharacterStudioSnapshot {
  return {
    version: 1,
    characters: [],
    creationGroups: [],
    worldbookEntries: [],
    bindings: [],
    invocations: [],
  };
}

/** 生成工作室实体唯一 ID（优先系统随机 UUID，异常时回退时间戳+随机基 36 字符串）。 */
export function generateStudioId(): string {
  try {
    const u = util.generateRandomUUID(true);
    if (u && u.length > 0) return u;
  } catch {
    // Fallback below
  }
  return `st_${Date.now().toString(36)}_${Math.floor(Math.random() * 1e9).toString(36)}`;
}

// ============================================================================
// 1. Multi-Bubble LINE/WeChat Partitioner & Style Override Detector
// ============================================================================

const EXPLICIT_STYLE_OVERRIDE_REGEX =
  /(字数|字以上|字以内|字左右|动作描写|心理描写|环境描写|神态描写|括号描写|星号|旁白|小说体|小说风格|小说笔法|剧本|细腻描写|回复格式|输出格式|书信体|文言|古风长文|详细展开|写长一点|写一段剧情|演一段)/i;
const NARRATION_CUE_REGEX = /(\*[^*\n]{2,60}\*|[（(][^（）()\n]{4,60}[）)])/;
const MARKDOWN_STRUCTURAL_LINE_REGEX = /^\s*(#{1,6}\s|[-*+]\s|\d+\.\s|>\s|\|.*\||---+|===+|\*\*\*+)/;

/** 检测角色人设或用户最新发言是否显式要求了长文、小说笔法、动作心理旁白或特定篇幅格式（命中时解除默认短句口语约束）。 */
export function hasExplicitStyleOrFormatOverride(persona: string, latestUserMessage: string = ''): boolean {
  if (EXPLICIT_STYLE_OVERRIDE_REGEX.test(persona)) return true;
  const trimmedUser = latestUserMessage.trim();
  if (trimmedUser.length === 0) return false;
  if (EXPLICIT_STYLE_OVERRIDE_REGEX.test(trimmedUser)) return true;
  if (trimmedUser.length >= 120) return true;
  if (NARRATION_CUE_REGEX.test(trimmedUser)) return true;
  return false;
}

/** 将角色完整回复按围栏代码块完整性、空行段落与 2~5 行非结构化短句切分为独立聊天气泡列表。 */
export function splitCharacterChatBubbles(text: string): string[] {
  const normalized = text.replace(/\r\n/g, '\n').replace(/\r/g, '\n').trim();
  if (normalized.length === 0) return [];

  const rawChunks: string[] = [];
  let cur = '';
  let inCodeFence = false;
  const lines = normalized.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const trimmed = line.trim();
    if (trimmed.startsWith('```')) {
      if (!inCodeFence) {
        if (cur.trim().length > 0) {
          rawChunks.push(cur.trim());
          cur = '';
        }
        inCodeFence = true;
        cur += line + '\n';
      } else {
        cur += line;
        rawChunks.push(cur.trim());
        cur = '';
        inCodeFence = false;
      }
      continue;
    }
    if (inCodeFence) {
      cur += line + '\n';
      continue;
    }
    if (trimmed.length === 0) {
      if (cur.trim().length > 0) {
        rawChunks.push(cur.trim());
        cur = '';
      }
    } else {
      if (cur.length > 0) cur += '\n';
      cur += line;
    }
  }
  if (cur.trim().length > 0) {
    rawChunks.push(cur.trim());
  }

  const bubbles: string[] = [];
  for (let i = 0; i < rawChunks.length; i++) {
    const chunk = rawChunks[i];
    if (chunk.startsWith('```')) {
      bubbles.push(chunk);
      continue;
    }
    const rawSub = chunk.split('\n');
    const subLines: string[] = [];
    for (let j = 0; j < rawSub.length; j++) {
      const s = rawSub[j].trim();
      if (s.length > 0) subLines.push(s);
    }
    let canSplitShort = subLines.length >= 2 && subLines.length <= 5;
    if (canSplitShort) {
      for (let j = 0; j < subLines.length; j++) {
        if (subLines[j].length > 80 || MARKDOWN_STRUCTURAL_LINE_REGEX.test(subLines[j])) {
          canSplitShort = false;
          break;
        }
      }
    }
    if (canSplitShort) {
      for (let j = 0; j < subLines.length; j++) {
        bubbles.push(subLines[j]);
      }
    } else {
      bubbles.push(chunk);
    }
  }
  return bubbles.filter((b: string): boolean => b.trim().length > 0);
}

interface CharacterFenceScan {
  inFence: boolean;
  openOffset: number;
}

/** 逐行扫描行首围栏（`^\s*````）状态：代码块内部的“行内三反引号”不改变围栏状态，并记录未闭合围栏的起始偏移。 */
function scanCharacterFence(text: string): CharacterFenceScan {
  let inFence = false;
  let openOffset = -1;
  let offset = 0;
  const lines = text.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const lineStart = offset;
    offset += line.length + 1;
    if (!/^\s*```/.test(line)) continue;
    if (!inFence) {
      inFence = true;
      openOffset = lineStart;
    } else {
      inFence = false;
      openOffset = -1;
    }
  }
  return { inFence: inFence, openOffset: openOffset };
}

/**
 * 在角色流式输出期间将已稳定闭合的前缀切分为 `committedBubbles`，对未换行的短尾段（`<= 85` 字）展示“正在输入”气泡防逐字跳闪。
 * FL-34：① 仅当上一行整行为空白（而不是仅尾随空格）才视为空行段落边界；② 未闭合围栏按行首围栏定位，不被代码内行内三反引号误导；
 * ③ 闭合围栏刚到达（尚无尾换行）时整体提交刚闭合的代码块，不再按最后一个换行切出未闭合残缺代码。
 */
export function splitStreamingCharacterBubbles(text: string, isStreaming: boolean): StreamingCharacterBubbles {
  const normalized = text.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
  if (!isStreaming) {
    return {
      committedBubbles: splitCharacterChatBubbles(normalized),
      activeBubble: undefined,
      showTypingIndicator: false,
    };
  }
  if (normalized.trim().length === 0) {
    return { committedBubbles: [], activeBubble: undefined, showTypingIndicator: true };
  }

  const fenceScan = scanCharacterFence(normalized);
  if (fenceScan.inFence && fenceScan.openOffset >= 0) {
    const beforeFence = fenceScan.openOffset > 0 ? normalized.slice(0, fenceScan.openOffset) : '';
    const activeCode = normalized.slice(fenceScan.openOffset).trimStart();
    return {
      committedBubbles: splitCharacterChatBubbles(beforeFence),
      activeBubble: activeCode,
      showTypingIndicator: false,
    };
  }

  if (normalized.endsWith('\n')) {
    return {
      committedBubbles: splitCharacterChatBubbles(normalized),
      activeBubble: undefined,
      showTypingIndicator: true,
    };
  }

  const lastNl = normalized.lastIndexOf('\n');
  if (lastNl < 0) {
    const trimmed = normalized.trimStart();
    if (trimmed.length <= 85) {
      return { committedBubbles: [], activeBubble: undefined, showTypingIndicator: true };
    }
    return { committedBubbles: [], activeBubble: trimmed, showTypingIndicator: false };
  }

  const prefix = normalized.slice(0, lastNl);
  const tail = normalized.slice(lastNl + 1).trimStart();
  if (/^\s*```/.test(tail)) {
    // 尾行是围栏：若前缀仍处于未闭合围栏内，它就是刚刚到达的闭合围栏——整段代码现已完整，整体提交。
    if (scanCharacterFence(prefix).inFence) {
      return {
        committedBubbles: splitCharacterChatBubbles(normalized),
        activeBubble: undefined,
        showTypingIndicator: true,
      };
    }
    // 尾行是新开启围栏：保留为活动气泡，前缀照常提交。
    return { committedBubbles: splitCharacterChatBubbles(prefix), activeBubble: tail, showTypingIndicator: false };
  }
  // 空行判定必须看“上一行是否整行为空白”；上一行仅尾随空格/制表符不是空行，否则列表/引用/表格会一直藏在输入中状态。
  const prevLineStart = prefix.lastIndexOf('\n');
  const prevLine = prevLineStart >= 0 ? prefix.slice(prevLineStart + 1) : prefix;
  const hasBlankLineBeforeTail = prefix.endsWith('\n') ||
    (prevLineStart >= 0 && prevLine.length > 0 && prevLine.trim().length === 0);
  const tailIsStructural = MARKDOWN_STRUCTURAL_LINE_REGEX.test(tail);
  const committed = splitCharacterChatBubbles(prefix);

  if (!hasBlankLineBeforeTail && tailIsStructural) {
    return {
      committedBubbles: committed,
      activeBubble: tail.length > 0 ? tail : undefined,
      showTypingIndicator: tail.length === 0,
    };
  }

  if (tail.length <= 85) {
    return { committedBubbles: committed, activeBubble: undefined, showTypingIndicator: true };
  }
  return { committedBubbles: committed, activeBubble: tail, showTypingIndicator: false };
}

// ============================================================================
// 2. 3-Tier Local Knowledge Engine (<2ms, Lorebook + IDF + Information Fog)
// ============================================================================

const STOP_WORDS: Set<string> = new Set<string>([
  '什么', '怎么', '为什么', '不是', '没有', '可以', '这个', '那个', '一个', '我们', '你们', '他们', '她们',
  '自己', '知道', '觉得', '现在', '时候', '因为', '所以', '但是', '如果', '就是', '还是', '已经', '一下',
  '一点', '这样', '那样', '这里', '那里', '其实', '应该', '需要', '可能', '一定', '非常', '然后', '继续',
]);
const TITLE_STRIP_REGEX = /[【】\[\]《》()（）]/g;
const QUOTED_REGEX = /[「『“"]([^「『“"」』”]{2,16})[」』”"]/g;
const ASCII_REGEX = /[A-Za-z0-9][A-Za-z0-9._-]{1,}/g;
const CJK_REGEX = /[\u4e00-\u9fff]{2,}/g;

function matchesLoreTriggers(entry: WorldbookEntry, scanLower: string): boolean {
  const titleClean = entry.title.replace(TITLE_STRIP_REGEX, ' ').trim().toLowerCase();
  if (titleClean.length >= 2 && titleClean.length <= 16 && titleClean.indexOf(' ') < 0 && scanLower.indexOf(titleClean) >= 0) {
    return true;
  }
  for (let i = 0; i < entry.keywords.length; i++) {
    const clean = entry.keywords[i].trim().toLowerCase();
    if (clean.length >= 2 && scanLower.indexOf(clean) >= 0) {
      return true;
    }
  }
  return false;
}

function extractKnowledgeTerms(rawQuery: string): string[] {
  const sample = rawQuery.length > 600 ? (rawQuery.slice(0, 360) + '\n' + rawQuery.slice(rawQuery.length - 240)) : rawQuery;
  const out: string[] = [];
  const seen = new Set<string>();

  const quotedMatches = sample.match(QUOTED_REGEX);
  if (quotedMatches) {
    for (let i = 0; i < quotedMatches.length; i++) {
      const m = quotedMatches[i];
      const inner = m.slice(1, m.length - 1).trim().toLowerCase();
      if (inner.length >= 2 && inner.length <= 16 && !STOP_WORDS.has(inner) && !seen.has(inner)) {
        seen.add(inner);
        out.push(inner);
      }
    }
  }

  const asciiMatches = sample.match(ASCII_REGEX);
  if (asciiMatches) {
    for (let i = 0; i < asciiMatches.length && out.length < 36; i++) {
      const val = asciiMatches[i].toLowerCase();
      if (!seen.has(val)) {
        seen.add(val);
        out.push(val);
      }
    }
  }

  const cjkMatches = sample.match(CJK_REGEX);
  if (cjkMatches) {
    for (let i = 0; i < cjkMatches.length && out.length < 36; i++) {
      const run = cjkMatches[i];
      for (let len = 3; len >= 2; len--) {
        if (run.length < len) continue;
        for (let pos = 0; pos <= run.length - len && out.length < 36; pos++) {
          const sub = run.slice(pos, pos + len);
          if (!STOP_WORDS.has(sub) && !seen.has(sub)) {
            seen.add(sub);
            out.push(sub);
          }
        }
      }
    }
  }
  return out;
}

interface ScoredItem<T> {
  item: T;
  score: number;
}

function scoreDocumentsByIdf<T>(
  docs: T[],
  terms: string[],
  textOf: (doc: T) => string,
  keywordsOf: (doc: T) => string[],
): ScoredItem<T>[] {
  if (docs.length === 0 || terms.length === 0) return [];
  const m = docs.length;
  const lowerTexts: string[] = [];
  const scores: number[] = [];
  const hitIndices: number[] = [];
  for (let i = 0; i < m; i++) {
    lowerTexts.push(textOf(docs[i]).toLowerCase());
    scores.push(0);
    hitIndices.push(0);
  }
  let anyHit = false;

  for (let t = 0; t < terms.length; t++) {
    const term = terms[t];
    let df = 0;
    for (let i = 0; i < m; i++) {
      if (lowerTexts[i].indexOf(term) >= 0) {
        hitIndices[df++] = i;
      }
    }
    if (df > 0) {
      anyHit = true;
      const idf = Math.log((m + 1.5) / (df + 0.5)) + 0.6;
      const lenMul = term.length >= 3 ? 1.6 : 1.0;
      const weight = idf * lenMul;
      for (let h = 0; h < df; h++) {
        const idx = hitIndices[h];
        const kws = keywordsOf(docs[idx]);
        let kwHit = false;
        for (let k = 0; k < kws.length; k++) {
          if (kws[k].toLowerCase().indexOf(term) >= 0) {
            kwHit = true;
            break;
          }
        }
        scores[idx] += kwHit ? weight * 1.65 : weight;
      }
    }
  }
  if (!anyHit) return [];

  const minScore = m <= 6 ? 1.3 : 1.75;
  const scored: ScoredItem<T>[] = [];
  for (let i = 0; i < m; i++) {
    if (scores[i] >= minScore) {
      scored.push({ item: docs[i], score: scores[i] });
    }
  }
  scored.sort((a: ScoredItem<T>, b: ScoredItem<T>): number => b.score - a.score);
  return scored;
}

/** 汇总指定角色所属全部创作项目中对该角色可见且非手动模式的启用态世界书词条（供角色单聊自动挂载世界观）。 */
export function characterChatLore(snapshot: CharacterStudioSnapshot, characterId: string): WorldbookEntry[] {
  const groups = new Set<string>();
  for (const group of snapshot.creationGroups) {
    if (group.characterIds.includes(characterId)) groups.add(group.id);
  }
  return snapshot.worldbookEntries.filter((entry: WorldbookEntry): boolean =>
    groups.has(entry.groupId) && entry.enabled && entry.activationMode !== 'manual' &&
    isLoreVisibleToCharacter(entry, characterId));
}

/**
 * 在给定的 `maxTokenBudget`（默认 2800 tokens）内执行三层本地知识检索与信息迷雾过滤：
 * Tier 1 常驻高优先级世界书与置顶记忆/最新 8 个状态槽 -> Tier 2 标题/关键词精确触发 + 1 跳关联扩展 -> Tier 3 中文二三元组与英文词项 IDF 补召。
 */
export function retrieveLocalKnowledge(
  queryText: string,
  recentContextText: string,
  groupEntries: WorldbookEntry[],
  forCharacter?: CharacterCard,
  maxTokenBudget: number = 2800,
): KnowledgeRetrievalResult {
  const combinedScanLower = (queryText + '\n' + recentContextText).toLowerCase();
  const enabledEntries = groupEntries.filter((e: WorldbookEntry): boolean => e.enabled);

  const blockedSet = new Set<string>();
  const blockedSecrets: string[] = [];
  const allowedLore: WorldbookEntry[] = [];
  for (let i = 0; i < enabledEntries.length; i++) {
    const entry = enabledEntries[i];
    if (forCharacter !== undefined) {
      if (isLoreVisibleToCharacter(entry, forCharacter.id)) {
        allowedLore.push(entry);
      } else if (matchesLoreTriggers(entry, combinedScanLower) && !blockedSet.has(entry.title)) {
        blockedSet.add(entry.title);
        blockedSecrets.push(entry.title);
      }
    } else {
      allowedLore.push(entry);
    }
  }

  // FL-48：Tier-1 常驻世界书与置顶记忆共享 62% 上限子预算，并为动态召回保留至少 12% 预算；
  // 实时状态槽最多可使用“总预算 - 动态保留”，防止长篇常驻内容吃光配额把最新状态槽全部饿死。
  const tier1Budget = Math.min(maxTokenBudget,
    Math.max(Math.min(400, maxTokenBudget), Math.floor(maxTokenBudget * 62 / 100)));
  const dynamicReserve = Math.min(maxTokenBudget,
    Math.max(Math.min(80, Math.floor(maxTokenBudget / 4)), Math.floor(maxTokenBudget * 12 / 100)));
  const activeStateLimit = Math.max(0, maxTokenBudget - dynamicReserve);
  let usedTokens = 0;
  const pinnedLore: WorldbookEntry[] = [];
  const alwaysEntries = allowedLore
    .filter((e: WorldbookEntry): boolean => e.activationMode === 'always')
    .sort((a: WorldbookEntry, b: WorldbookEntry): number => b.priority - a.priority);
  for (let i = 0; i < alwaysEntries.length; i++) {
    const entry = alwaysEntries[i];
    const tok = estimateNativeTextTokens(entry.title + '\n' + entry.content);
    if (usedTokens + tok <= tier1Budget) {
      pinnedLore.push(entry);
      usedTokens += tok;
    }
  }

  const pinnedMemories: CharacterMemoryEntry[] = [];
  const activeStateMemories: CharacterMemoryEntry[] = [];
  const usedMemIds = new Set<string>();
  if (forCharacter !== undefined) {
    for (let i = 0; i < forCharacter.memories.length; i++) {
      const mem = forCharacter.memories[i];
      if (mem.isPinned && mem.slotKey.trim().length === 0) {
        const tok = estimateNativeTextTokens(mem.content);
        if (usedTokens + tok <= tier1Budget) {
          pinnedMemories.push(mem);
          usedMemIds.add(mem.id);
          usedTokens += tok;
        }
      }
    }
    const stateCandidates = forCharacter.memories
      .filter((m: CharacterMemoryEntry): boolean => m.slotKey.trim().length > 0)
      .sort((a: CharacterMemoryEntry, b: CharacterMemoryEntry): number => b.updatedAt - a.updatedAt)
      .slice(0, 8);
    for (let i = 0; i < stateCandidates.length; i++) {
      const mem = stateCandidates[i];
      const tok = estimateNativeTextTokens(mem.slotKey + ' ' + mem.content);
      if (usedTokens + tok <= activeStateLimit) {
        activeStateMemories.push(mem);
        usedMemIds.add(mem.id);
        usedTokens += tok;
      }
    }
  }

  const usedLoreIds = new Set<string>();
  for (let i = 0; i < pinnedLore.length; i++) usedLoreIds.add(pinnedLore[i].id);

  // Tier 2: Deterministic Lorebook Trigger + 1-hop Associative Expansion
  const triggeredLore: WorldbookEntry[] = [];
  const keywordCandidates = allowedLore
    .filter((e: WorldbookEntry): boolean => !usedLoreIds.has(e.id) && e.activationMode === 'keyword')
    .sort((a: WorldbookEntry, b: WorldbookEntry): number => b.priority - a.priority);

  for (let i = 0; i < keywordCandidates.length; i++) {
    if (usedTokens >= maxTokenBudget - 32) break;
    const entry = keywordCandidates[i];
    if (matchesLoreTriggers(entry, combinedScanLower)) {
      const tok = estimateNativeTextTokens(entry.title + '\n' + entry.content);
      if (usedTokens + tok <= maxTokenBudget) {
        triggeredLore.push(entry);
        usedLoreIds.add(entry.id);
        usedTokens += tok;
      }
    }
  }
  if (triggeredLore.length > 0 && usedTokens < maxTokenBudget - 32) {
    let firstHopText = '';
    for (let i = 0; i < triggeredLore.length; i++) firstHopText += triggeredLore[i].content + '\n';
    const firstHopLower = firstHopText.toLowerCase();
    for (let i = 0; i < keywordCandidates.length; i++) {
      if (usedTokens >= maxTokenBudget - 32) break;
      const entry = keywordCandidates[i];
      if (usedLoreIds.has(entry.id)) continue;
      if (matchesLoreTriggers(entry, firstHopLower)) {
        const tok = estimateNativeTextTokens(entry.title + '\n' + entry.content);
        if (usedTokens + tok <= maxTokenBudget) {
          triggeredLore.push(entry);
          usedLoreIds.add(entry.id);
          usedTokens += tok;
        }
      }
    }
  }

  // Tier 3: IDF Hybrid Retrieval
  const ftsRecalledLore: WorldbookEntry[] = [];
  const recalledMemories: CharacterMemoryEntry[] = [];
  const queryTerms = extractKnowledgeTerms(queryText);

  // FL-48：非置顶角色记忆的关键词直击唤醒不依赖 queryTerms——短追问/停用词（“嗯？”“继续”“为什么？”）时
  // queryTerms 为空，仍必须扫描提问与最近 4 轮对话命中角色记忆关键词，避免记忆召回归零。
  if (queryTerms.length === 0 && forCharacter !== undefined && usedTokens < maxTokenBudget) {
    const directMems = forCharacter.memories.filter((m: CharacterMemoryEntry): boolean => !usedMemIds.has(m.id));
    for (let i = 0; i < directMems.length; i++) {
      const mem = directMems[i];
      let matched = false;
      for (let k = 0; k < mem.keywords.length; k++) {
        const c = mem.keywords[k].trim().toLowerCase();
        if (c.length >= 2 && combinedScanLower.indexOf(c) >= 0) {
          matched = true;
          break;
        }
      }
      if (matched) {
        const tok = estimateNativeTextTokens(mem.content);
        if (usedTokens + tok <= maxTokenBudget) {
          recalledMemories.push(mem);
          usedMemIds.add(mem.id);
          usedTokens += tok;
        }
      }
    }
  }

  if (queryTerms.length > 0 && usedTokens < maxTokenBudget) {
    const remainingLore = allowedLore.filter((e: WorldbookEntry): boolean =>
      !usedLoreIds.has(e.id) && e.activationMode === 'keyword'
    );
    if (remainingLore.length > 0) {
      const rankedLore = scoreDocumentsByIdf<WorldbookEntry>(
        remainingLore,
        queryTerms,
        (e: WorldbookEntry): string => e.title + ' ' + e.keywords.join(' ') + '\n' + e.content,
        (e: WorldbookEntry): string[] => [...e.keywords, e.title],
      );
      const takeLore = Math.min(3, rankedLore.length);
      for (let i = 0; i < takeLore; i++) {
        const entry = rankedLore[i].item;
        const tok = estimateNativeTextTokens(entry.title + '\n' + entry.content);
        if (usedTokens + tok <= maxTokenBudget) {
          ftsRecalledLore.push(entry);
          usedLoreIds.add(entry.id);
          usedTokens += tok;
        }
      }
    }

    if (forCharacter !== undefined) {
      const pendingMems = forCharacter.memories.filter((m: CharacterMemoryEntry): boolean => !usedMemIds.has(m.id));
      for (let i = 0; i < pendingMems.length; i++) {
        const mem = pendingMems[i];
        let matched = false;
        for (let k = 0; k < mem.keywords.length; k++) {
          const c = mem.keywords[k].trim().toLowerCase();
          if (c.length >= 2 && combinedScanLower.indexOf(c) >= 0) {
            matched = true;
            break;
          }
        }
        if (matched) {
          const tok = estimateNativeTextTokens(mem.content);
          if (usedTokens + tok <= maxTokenBudget) {
            recalledMemories.push(mem);
            usedMemIds.add(mem.id);
            usedTokens += tok;
          }
        }
      }
      const leftForIdf = forCharacter.memories.filter((m: CharacterMemoryEntry): boolean => !usedMemIds.has(m.id));
      if (leftForIdf.length > 0) {
        const rankedMems = scoreDocumentsByIdf<CharacterMemoryEntry>(
          leftForIdf,
          queryTerms,
          (m: CharacterMemoryEntry): string => m.keywords.join(' ') + '\n' + m.content,
          (m: CharacterMemoryEntry): string[] => m.keywords,
        );
        const takeMems = Math.min(4, rankedMems.length);
        for (let i = 0; i < takeMems; i++) {
          const mem = rankedMems[i].item;
          const tok = estimateNativeTextTokens(mem.content);
          if (usedTokens + tok <= maxTokenBudget) {
            recalledMemories.push(mem);
            usedMemIds.add(mem.id);
            usedTokens += tok;
          }
        }
      }
    }
  }

  return {
    pinnedLore,
    triggeredLore,
    ftsRecalledLore,
    pinnedMemories,
    activeStateMemories,
    recalledMemories,
    blockedSecretTitles: blockedSecrets,
  };
}

// ============================================================================
// 3. Prompts & Creation Director `<call_character>` Parser
// ============================================================================

/** 组装角色单聊（日常微信口吻 vs 用户覆写文风）或创作会话子智能体（小说演绎口吻）的完整角色系统提示词。 */
export function buildCharacterSystemPrompt(
  character: CharacterCard,
  group: CreationGroup | undefined,
  pinnedLore: WorldbookEntry[],
  pinnedMemories: CharacterMemoryEntry[],
  isSubAgentInvocation: boolean,
  activeStateMemories: CharacterMemoryEntry[] = [],
  latestUserMessage: string = '',
  searchEnabled: boolean = false,
): string {
  let out = `你将严格扮演角色「${character.name}」`;
  if (character.aliases.length > 0) {
    out += `（别名/称呼：${character.aliases.join('、')}）`;
  }
  out += '。\n\n【角色设定与性格】\n';
  const persona = combinedCharacterPersona(character);
  out += (persona.length > 0 ? persona : '贴合角色身份自然表达。') + '\n\n';

  if (group !== undefined) {
    out += `【所属世界/企划：${group.name}】\n`;
    if (group.description.trim().length > 0) {
      out += group.description.trim() + '\n';
    }
    out += '\n';
  }
  if (pinnedLore.length > 0) {
    out += '【常驻世界观法则（角色已知）】\n';
    for (let i = 0; i < pinnedLore.length; i++) {
      out += `- 《${pinnedLore[i].title}》：${pinnedLore[i].content.trim()}\n`;
    }
    out += '\n';
  }
  if (pinnedMemories.length > 0) {
    out += '【角色核心长期底色】\n';
    for (let i = 0; i < pinnedMemories.length; i++) {
      out += `- [${pinnedMemories[i].category}] ${pinnedMemories[i].content.trim()}\n`;
    }
    out += '\n';
  }
  if (activeStateMemories.length > 0) {
    out += '【角色当前实时状态（最新生效，随剧情动态演进）】\n';
    for (let i = 0; i < activeStateMemories.length; i++) {
      const m = activeStateMemories[i];
      const slotTag = m.slotKey.length > 0 ? `「${m.slotKey}」` : '';
      out += `- [${m.category}]${slotTag} ${m.content.trim()}\n`;
    }
    out += '\n';
  }

  out += '【互动与演绎规则】\n';
  if (isSubAgentInvocation) {
    out += `1. 当前你正被创作主会话调用「角色对话接口」：默认以**小说演绎口吻**直接呈现「${character.name}」在当下情境中的真实动作神态、心理直觉与原声台词（精炼鲜活，120～360字左右），供主会话采纳成文；禁止跳出角色以AI、审校口吻拒绝或讨论设定。\n`;
    out += `2. 自然守住角色视角：凡是上方设定、已知背景与记忆中明确写出的内容，均为你亲身知晓的事实，可自然提及与回答；仅对上述未提及的他人隐秘或幕后真相，以「${character.name}」的语气在戏内表示不知情、困惑或反问，切勿跳出角色拒答；公开多人场合切勿脱口说出仅私下知晓的密谋。\n`;
    out += '3. 顺承最新剧情：若最新对话或实时状态明确推动了关系转变、据点迁移、暗号更换或造型/状态变化，直接以最新事实为准，不用已作废的旧状态否认现状。';
  } else {
    const userOverrides = hasExplicitStyleOrFormatOverride(persona, latestUserMessage);
    if (userOverrides) {
      out += `1. 始终以「${character.name}」本人身份自然互动，完全遵从角色设定与用户的文风/篇幅/描写格式要求；如需像聊天一样分多条气泡发送，可直接用空行自然分段。\n`;
      out += '2. 严禁凭空编造你们未曾聊过的回忆或细节，严禁跳出角色以AI、旁白审校或客服口吻拒绝或说教。\n';
    } else {
      out += `1. 默认以**日常活人微信/LINE发消息口吻**互动：始终以「${character.name}」本人第一人称「我」直接和用户对话，像真人随手打字一样自然口语化（默认每次 1～3 句大白话，总共约 15～75 字）。\n`;
      out += '2. 自然分气泡发送：如果想连发 2～3 条短消息，直接用空行分段（每段会显示为一条独立聊天气泡），每条尽量简短自然、不要硬挤在一条长段落里；只需回一句时直接发一条即可。\n';
      out += '3. 禁止 AI 小作文病：不要写「共情+分析+建议+安排吃饭」一条龙情绪闭环，留白让对方往下接话；少用破折号「——」和「至于……」「所以……」等书面连接词，不写 *动作描写* 或第三人称旁白（不要出现「他……」「她……」），绝不凭空编造未聊过的回忆细节，严禁跳出角色自称AI或说教。\n';
      out += '4. 最高优先级让路：以上默认短句与免旁白规则仅在无冲突时生效；一旦角色设定或用户消息明确要求长文、动作描写或特定格式，无条件以角色设定和用户要求为准。\n';
    }
    const nextIdx = userOverrides ? 3 : 5;
    out += `${nextIdx}. 自然守住角色视角：凡是上方设定、已知背景与记忆中明确写出的内容，均为你亲身知晓的事实，可自然提及与回答；仅对上述未提及的剧情隐秘或他人秘密，以「${character.name}」的语气在戏内表示不知情、困惑或反问，切勿跳出角色拒答。\n`;
    out += `${nextIdx + 1}. 顺承最新关系与近况：若最新对话或实时状态明确推动了关系阶段变化（初识/暧昧/恋人/冷战/和好/立场转变）、称呼更换、居住/出差/据点迁移或近况变化，直接以最新事实为准，不用已作废的旧称呼或旧态度否认现状。`;
    if (searchEnabled) {
      out += `\n${nextIdx + 2}. 联网搜索已开启：当对方询问实时新闻、天气、价格、最新资讯或需要核实的现实世界信息时，请主动调用联网搜索工具获取准确信息，再以「${character.name}」的自然口吻告诉对方，切勿因为角色设定而假装不知道或拒绝搜索。`;
    }
  }
  return out;
}

/** 将本轮动态触发的世界书词条、唤醒记忆及导演透传背景封装为 `<character_context_slice>` 上下文前缀（自动脱敏“机密/仅XX知晓”字样防止模型戏外拒答）。 */
export function buildDynamicCharacterKnowledgePrefix(
  retrieval: KnowledgeRetrievalResult,
  injectedDirectorKnowledge: string = '',
): string {
  const dynamicLore: WorldbookEntry[] = [...retrieval.triggeredLore, ...retrieval.ftsRecalledLore];
  const dynamicMems: CharacterMemoryEntry[] = retrieval.recalledMemories;
  const cleanInjected = injectedDirectorKnowledge.trim();
  if (dynamicLore.length === 0 && dynamicMems.length === 0 && cleanInjected.length === 0) return '';

  let out = '<character_context_slice>\n';
  if (cleanInjected.length > 0) {
    out += `【当前场景与主会话透传背景】\n${cleanInjected}\n`;
  }
  if (dynamicLore.length > 0) {
    out += '【你本角色明确知晓的背景事实】\n';
    for (let i = 0; i < dynamicLore.length; i++) {
      const entry = dynamicLore[i];
      const safeCat = (entry.category.indexOf('机密') >= 0 || entry.category.indexOf('秘密') >= 0) ? '已知内情' : entry.category;
      const safeContent = entry.content.trim().replace(/^【仅[^】]{1,30}知晓】\s*/, '');
      out += `- [${safeCat}] ${entry.title}：${safeContent}\n`;
    }
  }
  if (dynamicMems.length > 0) {
    out += '【唤醒的角色相关记忆】\n';
    for (let i = 0; i < dynamicMems.length; i++) {
      out += `- [${dynamicMems[i].category}] ${dynamicMems[i].content.trim()}\n`;
    }
  }
  out += '</character_context_slice>';
  return out;
}

/** 给导演名册附上常驻记忆和最新状态槽原文，单角色预算 250 字；没有可摘录内容时只保留条数。 */
function directorCastMemoryNote(memories: CharacterMemoryEntry[]): string {
  if (memories.length === 0) return '';
  const sorted = memories.slice().sort((a: CharacterMemoryEntry, b: CharacterMemoryEntry): number =>
    (b.updatedAt - a.updatedAt) || (b.createdAt - a.createdAt) || (a.id < b.id ? 1 : a.id > b.id ? -1 : 0));
  const pinned: string[] = [];
  const slots: string[] = [];
  const seen = new Set<string>();
  for (let i = 0; i < sorted.length; i++) {
    const memory = sorted[i];
    const clean = memory.content.replace(/\s+/g, ' ').trim();
    if (!clean) continue;
    const slot = normalizeMemorySlotKey(memory.slotKey);
    if (slot.length > 0) {
      if (!seen.has(slot)) {
        seen.add(slot);
        slots.push(memory.slotKey.trim() + ':' + clean.slice(0, 64));
      }
    } else if (memory.isPinned) {
      pinned.push('[' + memory.category + ']' + clean.slice(0, 72));
    }
  }
  const combined = pinned.concat(slots);
  if (combined.length === 0) return `｜已有记忆 ${memories.length} 条`;
  const budget = 250;
  let note = '';
  for (let i = 0; i < combined.length; i++) {
    const item = combined[i];
    const sep = note.length === 0 ? '' : '；';
    if (note.length + sep.length + item.length > budget) {
      const remaining = budget - note.length - sep.length;
      if (remaining >= 16) note += sep + item.slice(0, remaining - 1) + '…';
      break;
    }
    note += sep + item;
  }
  if (!note) return `｜已有记忆 ${memories.length} 条`;
  return `｜已有记忆 ${memories.length} 条（核心记忆与实时状态：${note}）`;
}

/** 将 `SPECIFIC_CHARACTERS` 词条的授权角色 ID 名单解析为当前出场阵容中的角色姓名，供导演严守信息迷雾。 */
export function describeSpecificLoreAudience(entry: WorldbookEntry, cast: CharacterCard[]): string {
  const names: string[] = [];
  for (let i = 0; i < cast.length; i++) {
    const character = cast[i];
    if (entry.allowedCharacterIds.indexOf(character.id) >= 0 && names.indexOf(character.name) < 0) {
      names.push(character.name);
    }
  }
  if (names.length === 0) return '当前出场阵容均不知情';
  return `仅限角色：${names.join('、')}知情；严禁向其余角色透露`;
}

/** 组装创作项目导演主会话系统提示词，注入世界书常驻大纲、参演角色名册及 `<call_character>` XML 子智能体调用协议。 */
export function buildCreationDirectorSystemPrompt(
  baseSystemPrompt: string,
  group: CreationGroup,
  cast: CharacterCard[],
  pinnedDirectorLore: WorldbookEntry[],
): string {
  let out = '';
  if (baseSystemPrompt.trim().length > 0) {
    out += baseSystemPrompt.trim() + '\n\n';
  }
  out += `你当前处于创作分组「${group.name}」的主控创作会话（导演与叙事统筹 Agent）。\n`;
  if (group.description.trim().length > 0) {
    out += `企划简介：${group.description.trim()}\n`;
  }
  out += '\n';

  if (pinnedDirectorLore.length > 0) {
    out += '【世界书常驻设定与导演大纲】\n';
    for (let i = 0; i < pinnedDirectorLore.length; i++) {
      const lore = pinnedDirectorLore[i];
      const scopeTag = lore.visibilityScope === 'director'
        ? '（仅导演主会话机密，角色不知情）'
        : (lore.visibilityScope === 'specific' ? `（${describeSpecificLoreAudience(lore, cast)}）` : '（公开常识）');
      out += `- 《${lore.title}》${scopeTag}：${lore.content.trim()}\n`;
    }
    out += '\n';
  }

  if (cast.length > 0) {
    out += '【本项目可调用的独立角色对话接口】\n';
    for (let i = 0; i < cast.length; i++) {
      const c = cast[i];
      const aliasNote = c.aliases.length > 0 ? `（别名：${c.aliases.join('/')}）` : '';
      const memNote = directorCastMemoryNote(c.memories);
      out += `- 角色名：「${c.name}」${aliasNote}${memNote}｜设定摘要：${combinedCharacterPersona(c).slice(0, 240)}\n`;
    }
    out += '\n【角色对话接口调用协议（重要）】\n' +
      '当剧情推进、场景描写或用户提问涉及到上述某个（或某几个）角色出场发言、做决策或产生心理/动作反应时（尤其是用户点名或使用 @角色名 时，务必先调用对应角色），请先调用该角色的对话接口获取其本色反应，不要直接越俎代庖替角色编造台词！\n' +
      '调用方式：在输出正文前，先严格按以下 XML 格式输出 1～2 个调用块，并在输出完 `</call_character>` 后立即停止本轮输出，等待系统返回 `<character_response>`：\n' +
      '<call_character name="角色精确名称">\n' +
      '<knowledge>你选择性透露给该角色的当前环境、前情背景与线索（严禁把该角色不知情的「仅导演机密」透传给角色！）</knowledge>\n' +
      '<prompt>当前向该角色抛出的具体情境、对手言行或需要TA回应的问题</prompt>\n' +
      '</call_character>\n\n' +
      '收到系统回传的 `<character_response name="...">...</character_response>` 后，请直接利用并融合该角色的真实台词、神态与态度，输出连贯、高质量的最终正文或回复（此时不要再输出 `<call_character>` 标签）。\n' +
      '若用户仅在进行纯大纲探讨、设定咨询且无需角色出场发言，则无需输出 `<call_character>`，直接正常回复即可。';
  }
  return out;
}

/** 将导演主会话本轮动态召回的世界书词条（附带机密范围警示标签）封装为 `<worldbook_recalled_context>` 前缀。 */
export function buildDirectorTurnKnowledgePrefix(retrieval: KnowledgeRetrievalResult, cast: CharacterCard[] = []): string {
  const dynamicLore: WorldbookEntry[] = [...retrieval.triggeredLore, ...retrieval.ftsRecalledLore];
  if (dynamicLore.length === 0) return '';
  let out = '<worldbook_recalled_context>\n';
  for (let i = 0; i < dynamicLore.length; i++) {
    const lore = dynamicLore[i];
    const scopeNote = lore.visibilityScope === 'director'
      ? ' [导演隐藏机密·勿直接透传给不知情角色]'
      : (lore.visibilityScope === 'specific' ? ` [${describeSpecificLoreAudience(lore, cast)}]` : '');
    out += `- 《${lore.title}》${scopeNote}：${lore.content.trim()}\n`;
  }
  out += '</worldbook_recalled_context>';
  return out;
}

const OPEN_TAG_PREFIX = '<call_character';
const CLOSE_TAG = '</call_character>';
const CALL_BLOCK_REGEX = /<call_character\b([^>]*)>([\s\S]*?)<\/call_character>/gi;
const NAME_ATTR_REGEX = /(?:^|\s)name\s*=\s*(?:"([^"]+)"|'([^']+)'|「([^」]+)」)(?=\s|$)/i;
const KNOWLEDGE_TAG_REGEX = /<knowledge>([\s\S]*?)<\/knowledge>/i;
const PROMPT_TAG_REGEX = /<prompt>([\s\S]*?)<\/prompt>/i;

/** 在参演角色列表中按“精确姓名 -> 精确别名 -> 唯一子串包含（>=2 字）”三级优先级匹配目标角色卡（歧义时返回 `undefined`）。 */
export function matchCharacterInCast(rawName: string, cast: CharacterCard[]): CharacterCard | undefined {
  let clean = rawName.trim();
  while (clean.length > 0 && (clean.charAt(0) === '「' || clean.charAt(0) === '"' || clean.charAt(0) === '\'')) {
    clean = clean.slice(1);
  }
  while (clean.length > 0 && (clean.charAt(clean.length - 1) === '」' || clean.charAt(clean.length - 1) === '"' || clean.charAt(clean.length - 1) === '\'')) {
    clean = clean.slice(0, clean.length - 1);
  }
  clean = clean.trim();
  if (clean.length === 0 || cast.length === 0) return undefined;
  const lower = clean.toLowerCase();
  const exact = cast.filter((item: CharacterCard): boolean => item.name.trim().toLowerCase() === lower);
  if (exact.length) return exact.length === 1 ? exact[0] : undefined;
  const aliases = cast.filter((item: CharacterCard): boolean => item.aliases.some((alias: string): boolean =>
    alias.trim().toLowerCase() === lower));
  if (aliases.length) return aliases.length === 1 ? aliases[0] : undefined;
  if (lower.length < 2) return undefined;
  const partial = cast.filter((item: CharacterCard): boolean => {
    const name = item.name.trim().toLowerCase();
    return name.length >= 2 && (name.indexOf(lower) >= 0 || lower.indexOf(name) >= 0);
  });
  return partial.length === 1 ? partial[0] : undefined;
}

/** 从导演模型输出中提取所有 `<call_character name="...">` 调用块及其前置可见导语。 */
export function extractCharacterCalls(rawText: string): ExtractedCharacterCallsResult {
  CALL_BLOCK_REGEX.lastIndex = 0;
  let firstMatchIndex = -1;
  const calls: ParsedCharacterCall[] = [];
  let match: RegExpExecArray | null = CALL_BLOCK_REGEX.exec(rawText);
  while (match !== null) {
    if (firstMatchIndex < 0) firstMatchIndex = match.index;
    const attrs = match[1] ?? '';
    const inner = match[2] ?? '';
    const nameMatch = NAME_ATTR_REGEX.exec(attrs);
    const attrName = nameMatch ? (nameMatch[1] ?? nameMatch[2] ?? nameMatch[3] ?? '').trim() : '';
    const knowMatch = KNOWLEDGE_TAG_REGEX.exec(inner);
    const knowledge = knowMatch ? (knowMatch[1] ?? '').trim() : '';
    const promptMatch = PROMPT_TAG_REGEX.exec(inner);
    const prompt = promptMatch ? (promptMatch[1] ?? '').trim() : inner.replace(KNOWLEDGE_TAG_REGEX, '').trim();
    if (attrName.length > 0 && prompt.length > 0) {
      calls.push({ characterName: attrName, injectedKnowledge: knowledge, promptToCharacter: prompt });
    }
    match = CALL_BLOCK_REGEX.exec(rawText);
  }
  if (firstMatchIndex < 0) {
    return { preText: rawText, calls: [] };
  }
  return { preText: rawText.slice(0, firstMatchIndex).trim(), calls };
}

/** 裁剪导演流式输出中已出现或末尾正在拼写一半的 `<call_character` 标签后缀，防止界面闪现原始 XML 控制协议。 */
export function visibleDirectorStreamPrefix(rawStreamed: string): string {
  const lower = rawStreamed.toLowerCase();
  const fullIdx = lower.indexOf(OPEN_TAG_PREFIX);
  if (fullIdx >= 0) {
    return rawStreamed.slice(0, fullIdx).trimEnd();
  }
  const maxCheck = Math.min(OPEN_TAG_PREFIX.length - 1, lower.length);
  for (let len = maxCheck; len >= 1; len--) {
    const tail = lower.slice(lower.length - len);
    if (OPEN_TAG_PREFIX.startsWith(tail)) {
      return rawStreamed.slice(0, rawStreamed.length - len);
    }
  }
  return rawStreamed;
}

/** 检测导演模型在闭合 `</call_character>` 后是否未停笔而继续擅自续写超过 18 字符正文，用于主控流提前截断切入子角色执行。 */
export function shouldCutoverToCharacterExecution(rawStreamed: string): boolean {
  const lower = rawStreamed.toLowerCase();
  const lastClose = lower.lastIndexOf(CLOSE_TAG);
  if (lastClose < 0) return false;
  const afterClose = lower.slice(lastClose + CLOSE_TAG.length);
  if (afterClose.indexOf('<call_') >= 0) return false;
  const trimmedAfter = afterClose.trim();
  if (trimmedAfter.startsWith('<')) {
    if (OPEN_TAG_PREFIX.startsWith(trimmedAfter.slice(0, OPEN_TAG_PREFIX.length))) return false;
  }
  return trimmedAfter.length > 18;
}

// ============================================================================
// 4. Dual-Track Memory Organizer & Anti-Erosion Guard
// ============================================================================

// FL-38：排除“用户/对方”泛称与“关系阶段”复合词，避免把人设关系阶段误归一成 `关系:对用户` 而与真实角色槽冲突。
const TARGET_REL_SLOT_REGEX =
  /(?<![对与和])(?:对|与|和)((?:(?!用户|对方)[\u4e00-\u9fa5A-Za-z0-9]){1,8}?)(?:的)?(?:立场|关系(?!阶段)|态度|阵营)/;
const MECHANICAL_COUNTER_SLOT_REGEX = /(计数|遍数|连胜数|排查进度|背诵进度|打卡次数)/;

/** 将自由文本形式的记忆状态槽位名归一化为标准槽位键（如 `关系:对XX`、`当前关系阶段`、`专属称呼` 等），最长 24 字符。 */
export function normalizeMemorySlotKey(raw: string): string {
  // 统一折叠全角冒号并做 ASCII 小写，保证 `关系：对Alice` / `关系:对alice` / `与Alice的立场` 归入同一槽位键。
  const clean = raw.trim().replace(/[\s「」【】\[\]]+/g, '').replace(/：/g, ':').replace(/[A-Z]/g, (ch: string): string => ch.toLowerCase());
  if (clean.length === 0) return '';
  const relMatch = TARGET_REL_SLOT_REGEX.exec(clean);
  if (relMatch && relMatch[1] && relMatch[1].trim().length > 0 &&
    relMatch[1] !== '用户' && relMatch[1] !== '对方') {
    return '关系:对' + relMatch[1].trim();
  }
  if (clean.indexOf('关系阶段') >= 0 || clean.indexOf('恋爱阶段') >= 0 || clean.indexOf('感情阶段') >= 0) return '当前关系阶段';
  if (clean.indexOf('称呼') >= 0 || clean.indexOf('昵称') >= 0 || clean.indexOf('外号') >= 0) return '专属称呼';
  if (clean.indexOf('居住') >= 0 || clean.indexOf('同居') >= 0 || clean.indexOf('异地') >= 0 || clean.indexOf('见面状态') >= 0) return '当前居住与见面状态';
  if (clean.indexOf('近况') >= 0 || clean.indexOf('工作状态') >= 0 || clean.indexOf('生活状态') >= 0) return '用户当前生活近况';
  if (clean.indexOf('暗号') >= 0) return '当前联络暗号';
  if (clean.indexOf('据点') >= 0 || clean.indexOf('藏身') >= 0 || clean.indexOf('落脚') >= 0) return '当前藏身据点';
  if (clean.indexOf('伪装') >= 0 || clean.indexOf('造型') >= 0 || clean.indexOf('假发') >= 0) return '当前伪装造型';
  if (clean.indexOf('立场') >= 0 || clean.indexOf('阵营') >= 0) return '当前阵营立场';
  return clean.slice(0, 24);
}

/**
 * 判断两个记忆槽位键在归一化后是否指向同一状态槽。
 * FL-62：`关系:对XX` 必须精确相等——`林晚` 与 `林晚秋` 是不同角色，双向子串包含会让两人的关系槽互相覆写。
 */
export function memorySlotsMatch(existingRaw: string, incomingRaw: string): boolean {
  const a = normalizeMemorySlotKey(existingRaw);
  const b = normalizeMemorySlotKey(incomingRaw);
  if (a.length === 0 || b.length === 0) return false;
  return a === b;
}

/** 构造双轨角色记忆自动提炼的系统与用户提示词（标注不可变只读历史并截取最近 8000 字符互动记录）。 */
export function buildMemoryExtractionPrompts(
  character: CharacterCard,
  existingWindow: CharacterMemoryEntry[],
  transcript: string,
): PromptPair {
  let existingList = '（暂无既有记忆）';
  if (existingWindow.length > 0) {
    const lines: string[] = [];
    for (let i = 0; i < existingWindow.length; i++) {
      const m = existingWindow[i];
      const slotNote = m.slotKey.length > 0 ? `·槽位=${m.slotKey}` : '';
      const lockNote = !isMutableMemoryCategory(m) ? '·只读历史' : '';
      lines.push(`[#${i + 1}] (${m.category}${slotNote}${lockNote}) ${m.content}`);
    }
    existingList = lines.join('\n');
  }
  const system = `你是一位极度严谨的角色记忆档案整理员。请从近期互动记录中，为角色「${character.name}」整理需要长期记住的**新增事件或可变状态更新**。\n` +
    '严格规则（务必遵守，防止记忆磨损或新旧冲突）：\n' +
    '1. 【写入门控与必记通道】如果近期互动只是普通赶路、日常寒暄或重复已有设定、没有任何新信息，必须直接返回空数组 `[]`！严禁为机械打卡计数建立任何记忆或槽位。但只要出现改称呼/外号、关系阶段推进、居住/据点迁移、忌口/过敏/宠物/生日/纪念物、情绪雷区、密码/暗号或重要约定，绝不可漏记！\n' +
    '2. 【不可变事件防磨损】`事件`、`偏好` 属于历史档案，严禁对已有「只读历史」条目反复 `update` 改写！只有新关键事件才用 `"action":"add"` 新增，`slot_key` 留空 `""`，`pinned` 设为 `false`。\n' +
    '3. 【可变状态唯一槽位覆写】对于可变事实（`状态` / `关系` / `秘密`），必须指定统一的简短 `slot_key`，使用 `"action":"update"` 并填 `replace_index` 覆写，`pinned` 设为 `false`。\n' +
    `4. 只提取角色「${character.name}」亲身经历或明确知晓的事实，绝不写入场外上帝视角机密。\n` +
    '5. 严格只输出合法的 JSON 数组，不要输出 Markdown 代码块或任何额外解释。';
  const tailTranscript = transcript.length > 8000 ? transcript.slice(transcript.length - 8000) : transcript;
  const user = `【角色名称】${character.name}\n【角色设定摘要】${combinedCharacterPersona(character).slice(0, 320)}\n\n【既有记忆】\n${existingList}\n\n【近期对话/剧情互动片段】\n${tailTranscript}`;
  return { system, user };
}

/**
 * 解析并安全校验模型输出的记忆变更 JSON 数组（单次最多采纳 5 条）：
 * 过滤机械计数槽位，强制拦截对不可变 `事件/偏好` 历史记忆的 `replace_index` 覆写，并对可变槽位执行幂等合并。
 */
/** 跳过散文里的方括号，只解析第一个以对象或空数组开头的顶层 JSON 数组。 */
function extractMemoryMutationArray(raw: string): Object[] {
  for (let i = 0; i < raw.length; i++) {
    if (raw[i] !== '[') continue;
    let j = i + 1;
    while (j < raw.length && raw[j] <= ' ') j++;
    if (raw[j] !== '{' && raw[j] !== ']') continue;
    const end = matchingJsonEnd(raw, i);
    if (end < 0) continue;
    try {
      const parsed = JSON.parse(raw.slice(i, end + 1)) as Object;
      if (Array.isArray(parsed)) return parsed as Object[];
    } catch {
      continue;
    }
  }
  return [];
}

function matchingJsonEnd(raw: string, open: number): number {
  let depth = 0;
  let quote = false;
  let escape = false;
  for (let i = open; i < raw.length; i++) {
    const ch = raw[i];
    if (quote) {
      if (escape) {
        escape = false;
        continue;
      }
      if (ch === '\\') {
        escape = true;
        continue;
      }
      if (ch === '"') quote = false;
      continue;
    }
    if (ch === '"') {
      quote = true;
      continue;
    }
    if (ch === '[' || ch === '{') depth++;
    else if (ch === ']' || ch === '}') {
      depth--;
      if (depth === 0) return i;
    }
  }
  return -1;
}

export function parseMemoryMutationsJson(
  raw: string,
  characterId: string,
  existingMemories: CharacterMemoryEntry[],
  sourceSessionId?: string,
): CharacterMemoryEntry[] {
  const arr = extractMemoryMutationArray(raw);
  if (arr.length === 0) return [];

  const existingContents = new Set<string>();
  for (let i = 0; i < existingMemories.length; i++) {
    existingContents.add(existingMemories[i].content.trim());
  }

  const now = Date.now();
  const out: CharacterMemoryEntry[] = [];
  const usedIds = new Set<string>();
  const limit = Math.min(arr.length, 5);

  for (let i = 0; i < limit; i++) {
    const rec = asRecord(arr[i]);
    if (!rec) continue;
    const content = readStr(rec, 'content');
    if (content.length < 4) continue;
    const action = (readStr(rec, 'action') || 'add').toLowerCase();
    const replaceIdx = readInt(rec, 'replace_index', -1);
    const rawSlot = normalizeMemorySlotKey(readStr(rec, 'slot_key') || readStr(rec, 'slotKey'));
    if (rawSlot.length > 0 && MECHANICAL_COUNTER_SLOT_REGEX.test(rawSlot)) continue;

    let bySlot: CharacterMemoryEntry | undefined = undefined;
    if (rawSlot.length > 0) {
      for (let j = 0; j < existingMemories.length; j++) {
        if (memorySlotsMatch(existingMemories[j].slotKey, rawSlot)) {
          bySlot = existingMemories[j];
          break;
        }
      }
    }
    let byIndex: CharacterMemoryEntry | undefined = undefined;
    if (action === 'update' && replaceIdx >= 1 && replaceIdx <= existingMemories.length) {
      const candidate = existingMemories[replaceIdx - 1];
      if (!isMutableMemoryCategory(candidate)) {
        // Hard anti-erosion guard: NEVER overwrite immutable 事件/偏好 entries via replace_index!
        if (rawSlot.length === 0) continue;
      } else if (rawSlot.length === 0 || memorySlotsMatch(candidate.slotKey, rawSlot)) {
        byIndex = candidate;
      }
    }
    const targetExisting = bySlot ?? byIndex;

    const rawCat = readStr(rec, 'category');
    const category = MEMORY_CATEGORIES.indexOf(rawCat) >= 0
      ? rawCat
      : (targetExisting ? targetExisting.category : MEMORY_DEFAULT_CATEGORY);

    // FL-36：AI 提炼不得覆写用户置顶的常驻核心记忆（即使分类为可变状态），也不得借 update 取消置顶；
    // 任何命中已置顶记忆的变更（含 add 同槽位）一律跳过，防止借新增路径复用旧 ID 覆盖并取消置顶。
    if (targetExisting !== undefined && targetExisting.isPinned) {
      continue;
    }
    if (action === 'update' && targetExisting !== undefined && !isMutableMemoryCategory(targetExisting)) {
      continue;
    }
    if (targetExisting === undefined && existingContents.has(content)) continue;
    if (targetExisting !== undefined && targetExisting.content.trim() === content) continue;

    const kwsRaw = readStrArray(rec, 'keywords');
    const kws = kwsRaw.length > 0
      ? kwsRaw.filter((k: string): boolean => k.length >= 2 && k.length <= 20)
      : (targetExisting ? [...targetExisting.keywords] : []);

    const effectiveSlot = rawSlot.length > 0 ? rawSlot : (targetExisting ? targetExisting.slotKey : '');
    let pinned = false;
    if (effectiveSlot.length > 0) {
      pinned = false;
    } else if (hasKey(rec, 'pinned')) {
      pinned = readBool(rec, 'pinned', false);
    } else {
      pinned = targetExisting ? targetExisting.isPinned : false;
    }

    const entryId = targetExisting ? targetExisting.id : generateStudioId();
    if (usedIds.has(entryId)) continue;
    usedIds.add(entryId);

    out.push({
      id: entryId,
      characterId,
      content,
      keywords: kws,
      category,
      slotKey: effectiveSlot,
      isPinned: pinned,
      sourceSessionId: sourceSessionId ?? (targetExisting ? targetExisting.sourceSessionId : undefined),
      createdAt: targetExisting ? targetExisting.createdAt : (now + i),
      updatedAt: now + i,
    });
  }
  return out;
}

// ============================================================================
// 5. Two-Tier Character Card Codec (PNG V1/V2/V3 + CHARX + JSON + AI Vision)
// ============================================================================

const PNG_SIG: number[] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
const MAX_METADATA_CHUNK_BYTES = 4 * 1024 * 1024;
const MAX_CHARX_AVATAR_BYTES = 8 * 1024 * 1024;
const META_SKIP_TAGS: Set<string> = new Set<string>([
  'sfw', 'nsfw', 'chub', 'tavern', 'sillytavern', 'v1', 'v2', 'v3', 'ccv2', 'ccv3',
  'card', 'character', 'rp', 'roleplay', 'female', 'male', 'oc', 'original',
  '中文', '汉化', '原创', '示例', '角色卡', '酒馆', '纯爱', '剧情', '日常', '现代', '古风',
  '科幻', '奇幻', '玄幻', '恋爱', '乙女', '女性向', '男性向', '全年龄', '清水', 'english', 'chinese',
]);

export function isPngBytes(bytes: Uint8Array): boolean {
  if (bytes.length < PNG_SIG.length) return false;
  for (let i = 0; i < PNG_SIG.length; i++) {
    if (bytes[i] !== PNG_SIG[i]) return false;
  }
  return true;
}

export function isZipBytes(bytes: Uint8Array): boolean {
  return bytes.length >= 4 && bytes[0] === 0x50 && bytes[1] === 0x4B && (bytes[2] === 0x03 || bytes[2] === 0x05);
}

interface PngCardExtraction {
  json: string;
  isCcv3: boolean;
}

async function inflateBounded(compressed: Uint8Array, windowBits: number, maxBytes: number): Promise<Uint8Array | undefined> {
  if (compressed.length === 0 || maxBytes <= 0) return undefined;
  const zip = await zlib.createZip();
  const stream: zlib.ZStream = {};
  if (await zip.inflateInit2(stream, windowBits) !== zlib.ReturnStatus.OK) {
    return undefined;
  }
  try {
    const outChunks: Uint8Array[] = [];
    let total = 0;
    const outBuf = new ArrayBuffer(32768);
    let pending: ArrayBuffer = compressed.byteOffset === 0 && compressed.byteLength === compressed.buffer.byteLength
      ? compressed.buffer as ArrayBuffer
      : compressed.slice().buffer as ArrayBuffer;

    while (true) {
      stream.nextIn = pending;
      stream.availableIn = pending.byteLength;
      stream.nextOut = outBuf;
      stream.availableOut = outBuf.byteLength;
      const rc = await zip.inflate(stream, zlib.CompressFlushMode.NO_FLUSH);
      const st = await zip.getZStream();
      const availIn = st.availableIn ?? 0;
      const availOut = st.availableOut ?? outBuf.byteLength;
      if (rc !== zlib.ReturnStatus.OK && rc !== zlib.ReturnStatus.STREAM_END) {
        return undefined;
      }
      const produced = outBuf.byteLength - availOut;
      if (produced > 0) {
        if (total + produced > maxBytes) return undefined;
        outChunks.push(new Uint8Array(outBuf.slice(0, produced)));
        total += produced;
      }
      if (rc === zlib.ReturnStatus.STREAM_END) break;
      if (total >= maxBytes) return undefined;
      if (produced === 0 && availIn === pending.byteLength) break;
      if (availIn === 0) {
        pending = new ArrayBuffer(0);
      } else if (availIn < pending.byteLength) {
        pending = pending.slice(pending.byteLength - availIn);
      }
    }
    if (total === 0) return undefined;
    const merged = new Uint8Array(total);
    let off = 0;
    for (let i = 0; i < outChunks.length; i++) {
      merged.set(outChunks[i], off);
      off += outChunks[i].length;
    }
    return merged;
  } catch {
    return undefined;
  } finally {
    await zip.inflateEnd(stream).catch((): void => {});
  }
}

function decodeUtf8Bytes(bytes: Uint8Array): string {
  try {
    const dec = util.TextDecoder.create('utf-8', { ignoreBOM: true });
    return dec.decodeToString(bytes);
  } catch {
    let out = '';
    for (let i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
    return out;
  }
}

function decodeLatin1Bytes(bytes: Uint8Array, start: number, end: number): string {
  let out = '';
  for (let i = start; i < end; i++) {
    out += String.fromCharCode(bytes[i]);
  }
  return out;
}

function decodeMaybeBase64Json(raw: string): string | undefined {
  let trimmed = raw.trim();
  if (trimmed.startsWith('\uFEFF')) trimmed = trimmed.slice(1);
  if (trimmed.length === 0) return undefined;
  if (trimmed.startsWith('{')) return trimmed;
  let compact = '';
  for (let i = 0; i < trimmed.length; i++) {
    const ch = trimmed.charAt(i);
    if (ch !== ' ' && ch !== '\n' && ch !== '\r' && ch !== '\t') {
      compact += ch === '-' ? '+' : (ch === '_' ? '/' : ch);
    }
  }
  const rem = compact.length % 4;
  if (rem > 0) {
    for (let p = 0; p < 4 - rem; p++) compact += '=';
  }
  try {
    const helper = new util.Base64Helper();
    const decodedBytes = helper.decodeSync(compact);
    let json = decodeUtf8Bytes(decodedBytes).trim();
    if (json.startsWith('\uFEFF')) json = json.slice(1);
    return json.startsWith('{') ? json : undefined;
  } catch {
    return undefined;
  }
}

interface KeyJsonPair {
  keyword: string;
  json: string;
}

async function parsePngChunk(type: string, payload: Uint8Array): Promise<KeyJsonPair | undefined> {
  let nul1 = -1;
  for (let i = 0; i < payload.length; i++) {
    if (payload[i] === 0) {
      nul1 = i;
      break;
    }
  }
  if (nul1 <= 0) return undefined;
  const keyword = decodeLatin1Bytes(payload, 0, nul1).trim().toLowerCase();
  if (keyword !== 'ccv3' && keyword !== 'chara') return undefined;

  let rawText = '';
  if (type === 'tEXt') {
    if (nul1 >= payload.length - 1) return undefined;
    rawText = decodeLatin1Bytes(payload, nul1 + 1, payload.length);
  } else if (type === 'zTXt') {
    if (nul1 + 2 >= payload.length || payload[nul1 + 1] !== 0) return undefined;
    const inflated = await inflateBounded(payload.subarray(nul1 + 2), 15, MAX_METADATA_CHUNK_BYTES);
    if (!inflated) return undefined;
    rawText = decodeUtf8Bytes(inflated);
  } else if (type === 'iTXt') {
    if (nul1 + 3 >= payload.length) return undefined;
    const compFlag = payload[nul1 + 1];
    const compMethod = payload[nul1 + 2];
    let pos = nul1 + 3;
    while (pos < payload.length && payload[pos] !== 0) pos++;
    if (pos >= payload.length) return undefined;
    pos++;
    while (pos < payload.length && payload[pos] !== 0) pos++;
    if (pos >= payload.length) return undefined;
    pos++;
    if (pos >= payload.length) return undefined;
    if (compFlag === 1) {
      if (compMethod !== 0) return undefined;
      const inflated = await inflateBounded(payload.subarray(pos), 15, MAX_METADATA_CHUNK_BYTES);
      if (!inflated) return undefined;
      rawText = decodeUtf8Bytes(inflated);
    } else {
      rawText = decodeUtf8Bytes(payload.subarray(pos));
    }
  } else {
    return undefined;
  }

  const decoded = decodeMaybeBase64Json(rawText);
  if (!decoded) return undefined;
  return { keyword, json: decoded };
}

/** 扫描 PNG 字节流中的 `tEXt` / `zTXt` / `iTXt` 元数据块，优先提取 `ccv3`（V3）或 `chara`（V2/V1）Base64/JSON 角色卡载荷。 */
export async function extractPngCardJson(bytes: Uint8Array): Promise<PngCardExtraction | undefined> {
  if (!isPngBytes(bytes)) return undefined;
  let ccv3Json: string | undefined = undefined;
  let charaJson: string | undefined = undefined;
  let offset = 8;

  while (offset + 8 <= bytes.length) {
    const length = ((bytes[offset] << 24) >>> 0) + (bytes[offset + 1] << 16) + (bytes[offset + 2] << 8) + bytes[offset + 3];
    const type = String.fromCharCode(bytes[offset + 4], bytes[offset + 5], bytes[offset + 6], bytes[offset + 7]);
    const dataStart = offset + 8;
    const nextOffset = dataStart + length + 4;
    if (nextOffset > bytes.length) break;

    if ((type === 'tEXt' || type === 'iTXt' || type === 'zTXt') && length >= 6 && length <= MAX_METADATA_CHUNK_BYTES) {
      const parsed = await parsePngChunk(type, bytes.subarray(dataStart, dataStart + length));
      if (parsed) {
        if (parsed.keyword === 'ccv3' && ccv3Json === undefined) ccv3Json = parsed.json;
        else if (parsed.keyword === 'chara' && charaJson === undefined) charaJson = parsed.json;
      }
    }
    offset = nextOffset;
    if (type === 'IEND') break;
  }

  if (ccv3Json && ccv3Json.trim().length > 0) return { json: ccv3Json, isCcv3: true };
  if (charaJson && charaJson.trim().length > 0) return { json: charaJson, isCcv3: false };
  return undefined;
}

/** 解析内嵌元数据的 PNG 角色卡字节流，并将原 PNG 字节挂载为草稿头像。 */
export async function parsePngCardBytes(pngBytes: Uint8Array): Promise<ImportedCharacterDraft | undefined> {
  const extracted = await extractPngCardJson(pngBytes);
  if (!extracted) return undefined;
  const draft = parseCharacterCardJson(extracted.json, true, extracted.isCcv3);
  if (!draft) return undefined;
  draft.avatarImageBytes = pngBytes;
  draft.avatarExt = 'png';
  return draft;
}

interface SimpleZipEntry {
  name: string;
  method: number;
  compSize: number;
  localOffset: number;
}

function readU16LE(b: Uint8Array, off: number): number {
  return b[off] | (b[off + 1] << 8);
}

function readU32LE(b: Uint8Array, off: number): number {
  return ((b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24)) >>> 0);
}

/** 解析 `.charx`（Character Card V3 ZIP 容器）字节流，有界提取 `card.json`（<=4MiB）与主图标资产（<=8MiB）。 */
export async function parseCharxBytes(zipBytes: Uint8Array): Promise<ImportedCharacterDraft | undefined> {
  if (!isZipBytes(zipBytes) || zipBytes.length < 22) return undefined;
  const searchMin = Math.max(0, zipBytes.length - 65557);
  let eocd = -1;
  for (let i = zipBytes.length - 22; i >= searchMin; i--) {
    if (zipBytes[i] === 0x50 && zipBytes[i + 1] === 0x4B && zipBytes[i + 2] === 0x05 && zipBytes[i + 3] === 0x06) {
      eocd = i;
      break;
    }
  }
  if (eocd < 0) return undefined;
  const cdCount = Math.min(readU16LE(zipBytes, eocd + 10), 4096);
  const cdSize = readU32LE(zipBytes, eocd + 12);
  const cdOff = readU32LE(zipBytes, eocd + 16);
  if (cdOff + cdSize > zipBytes.length) return undefined;

  const entries: SimpleZipEntry[] = [];
  let pos = cdOff;
  for (let i = 0; i < cdCount; i++) {
    if (pos + 46 > zipBytes.length) break;
    if (zipBytes[pos] !== 0x50 || zipBytes[pos + 1] !== 0x4B || zipBytes[pos + 2] !== 0x01 || zipBytes[pos + 3] !== 0x02) break;
    const method = readU16LE(zipBytes, pos + 10);
    const compSize = readU32LE(zipBytes, pos + 20);
    const nameLen = readU16LE(zipBytes, pos + 28);
    const extraLen = readU16LE(zipBytes, pos + 30);
    const commentLen = readU16LE(zipBytes, pos + 32);
    const localOffset = readU32LE(zipBytes, pos + 42);
    const nameStart = pos + 46;
    if (nameStart + nameLen > zipBytes.length) break;
    const name = decodeUtf8Bytes(zipBytes.subarray(nameStart, nameStart + nameLen));
    if (!name.endsWith('/')) {
      entries.push({ name, method, compSize, localOffset });
    }
    pos = nameStart + nameLen + extraLen + commentLen;
  }

  let cardJson: string | undefined = undefined;
  let iconBytes: Uint8Array | undefined = undefined;
  let iconExt = 'png';

  for (let i = 0; i < entries.length; i++) {
    const e = entries[i];
    const norm = e.name.replace(/\\/g, '/').replace(/^\/+/, '').toLowerCase();
    const isCard = norm === 'card.json' && cardJson === undefined;
    let isIcon = false;
    let ext = '';
    if (!isCard && iconBytes === undefined && norm.startsWith('assets/')) {
      const dotIdx = norm.lastIndexOf('.');
      ext = dotIdx >= 0 ? norm.slice(dotIdx + 1) : '';
      if ((norm.indexOf('/icon/') >= 0 || norm.indexOf('main.') >= 0) &&
        (ext === 'png' || ext === 'jpg' || ext === 'jpeg' || ext === 'webp')) {
        isIcon = true;
      }
    }
    if (!isCard && !isIcon) continue;

    const lo = e.localOffset;
    if (lo + 30 > zipBytes.length || zipBytes[lo] !== 0x50 || zipBytes[lo + 1] !== 0x4B || zipBytes[lo + 2] !== 0x03 || zipBytes[lo + 3] !== 0x04) {
      continue;
    }
    const lnLen = readU16LE(zipBytes, lo + 26);
    const leLen = readU16LE(zipBytes, lo + 28);
    const pStart = lo + 30 + lnLen + leLen;
    const pEnd = pStart + e.compSize;
    if (pEnd > zipBytes.length) continue;
    const rawSlice = zipBytes.subarray(pStart, pEnd);
    const cap = isCard ? MAX_METADATA_CHUNK_BYTES : MAX_CHARX_AVATAR_BYTES;
    let decoded: Uint8Array | undefined = undefined;
    if (e.method === 0) {
      if (rawSlice.length > cap) continue;
      decoded = rawSlice.slice();
    } else if (e.method === 8) {
      decoded = await inflateBounded(rawSlice, -15, cap);
    }
    if (!decoded || decoded.length === 0) continue;
    if (isCard) {
      cardJson = decodeUtf8Bytes(decoded);
    } else if (isIcon) {
      iconBytes = decoded;
      iconExt = ext === 'jpeg' ? 'jpg' : ext;
    }
  }

  if (!cardJson) return undefined;
  const draft = parseCharacterCardJson(cardJson, false, true);
  if (!draft) return undefined;
  draft.sourceKind = 'CHARX 角色卡 (V3)';
  draft.avatarImageBytes = iconBytes;
  draft.avatarExt = iconExt;
  return draft;
}

/** 兼容解析 Tavern V1 / V2 / CCv3 及 Nuwa JSON 角色卡结构，自动替换 `{{char}}`/`<BOT>` 占位符并提取内嵌 `character_book` 世界书。 */
export function parseCharacterCardJson(
  rawJson: string,
  fromPng: boolean = false,
  fromCcv3Chunk: boolean = false,
): ImportedCharacterDraft | undefined {
  const cleaned = stripCodeFence(rawJson);
  if (!cleaned.startsWith('{')) return undefined;
  let parsed: Object;
  try {
    parsed = JSON.parse(cleaned) as Object;
  } catch {
    return undefined;
  }
  const root = asRecord(parsed);
  if (!root) return undefined;
  const spec = readStr(root, 'spec').toLowerCase();
  const dataObj = asRecord(root['data']) ?? root;

  const name = readStr(dataObj, 'name') || readStr(root, 'name');
  if (name.length === 0) return undefined;

  const description = readStr(dataObj, 'description') || readStr(root, 'description');
  const personality = readStr(dataObj, 'personality') || readStr(root, 'personality');
  const scenario = readStr(dataObj, 'scenario') || readStr(root, 'scenario');
  const firstMes = readStr(dataObj, 'first_mes') || readStr(dataObj, 'openingGreeting') || readStr(root, 'first_mes');
  const mesExample = readStr(dataObj, 'mes_example') || readStr(root, 'mes_example');
  const systemPrompt = cleanTemplatePlaceholders(readStr(dataObj, 'system_prompt'));
  const postHistory = cleanTemplatePlaceholders(readStr(dataObj, 'post_history_instructions'));
  const creatorNotes = readStr(dataObj, 'creator_notes');
  const nuwaPersona = readStr(dataObj, 'persona');

  let depthPrompt = '';
  const extObj = asRecord(dataObj['extensions']);
  if (extObj) {
    const dpObj = asRecord(extObj['depth_prompt']);
    if (dpObj) depthPrompt = cleanTemplatePlaceholders(readStr(dpObj, 'prompt'));
  }

  const nickname = readStr(dataObj, 'nickname');
  const explicitAliases = readStrArray(dataObj, 'aliases');
  const rawTags = readStrArray(dataObj, 'tags');
  const aliases: string[] = [];
  if (nickname.length > 0 && nickname.toLowerCase() !== name.toLowerCase()) aliases.push(nickname);
  for (let i = 0; i < explicitAliases.length; i++) aliases.push(explicitAliases[i]);
  if (aliases.length === 0) {
    let added = 0;
    for (let i = 0; i < rawTags.length && added < 4; i++) {
      const t = rawTags[i];
      if (t.length >= 2 && t.length <= 12 && t.toLowerCase() !== name.toLowerCase() &&
        !META_SKIP_TAGS.has(t.toLowerCase()) && t.indexOf(':') < 0 && t.indexOf('：') < 0) {
        aliases.push(t);
        added++;
      }
    }
  }
  const uniqueAliases = dedupStrings(aliases).slice(0, 6);
  const altGreetings = readStrArray(dataObj, 'alternate_greetings').map((g: string): string => replaceCharPlaceholder(g, name));

  const sections: string[] = [];
  if (nuwaPersona.length > 0 && description.length === 0) {
    sections.push(nuwaPersona);
  } else {
    if (depthPrompt.length > 0) sections.push('【核心人设锚点】\n' + depthPrompt);
    if (description.length > 0) sections.push(description);
    if (personality.length > 0 && description.indexOf(personality) < 0) sections.push('【性格特征】\n' + personality);
    if (scenario.length > 0 && description.indexOf(scenario) < 0) sections.push('【背景场景】\n' + scenario);
    if (systemPrompt.length > 0) sections.push('【扮演与语言规范】\n' + systemPrompt);
    if (postHistory.length > 0) sections.push('【对话节奏与边界】\n' + postHistory);
    if (mesExample.length > 0 && description.indexOf(mesExample) < 0) sections.push('【对话示例】\n' + mesExample);
  }
  const combinedPersona = sections
    .map((s: string): string => replaceCharPlaceholder(s, name))
    .filter((s: string): boolean => s.trim().length > 0)
    .join('\n\n')
    .trim();

  const bookObj = asRecord(dataObj['character_book']);
  const worldbookName = (bookObj ? readStr(bookObj, 'name') : '') || `${name} · 角色世界书`;
  const embeddedLore = bookObj && hasKey(bookObj, 'entries')
    ? parseSillyTavernEntries(bookObj['entries'], '', Date.now())
    : [];

  let sourceKind: ImportedCharacterSourceKind = 'JSON 角色卡';
  if (fromPng && (fromCcv3Chunk || spec === 'chara_card_v3')) sourceKind = 'PNG 角色卡 (V3)';
  else if (fromPng && (spec === 'chara_card_v2' || hasKey(root, 'data'))) sourceKind = 'PNG 角色卡 (V2)';
  else if (fromPng) sourceKind = 'PNG 角色卡 (V1)';

  return {
    name,
    aliases: uniqueAliases,
    persona: combinedPersona,
    openingGreeting: replaceCharPlaceholder(firstMes, name),
    alternateGreetings: altGreetings,
    embeddedWorldbook: embeddedLore,
    worldbookName,
    creatorNotes,
    avatarExt: 'png',
    sourceKind,
  };
}

/** 构造“AI 识图提取角色卡”多模态视觉系统与用户提示词。 */
export function buildVisionExtractionPrompts(): PromptPair {
  return {
    system: '你是一位专业的角色卡文字整理助手。用户上传了一张包含角色设定信息的图片。\n' +
      '请你准确识别图片中的全部文字与角色特征，整理成结构化 JSON：\n' +
      '1. 忠实保留原图中的姓名、别名/称呼、身份背景、性格特征、说话语气/口癖、外貌特征、人际关系、禁忌/规则与开场白。\n' +
      '2. 如果图片完全不包含任何角色设定文字，请返回 `{"unreadable":true}`。\n' +
      '3. 严格只输出一个合法的 JSON 对象，不要输出 Markdown 代码块，格式如下：\n' +
      '{"name":"角色名称","aliases":["别名1"],"persona":"完整整理后的角色设定","openingGreeting":"开场白（没有则留空字符串）"}',
    user: '请识别这张图片中的角色卡/人设信息，按要求只输出合法 JSON。',
  };
}

/** 解析视觉大模型输出的识图 JSON 文本（兼容中英文键名与代码块包裹，`unreadable: true` 时返回 `undefined`）。 */
export function parseAiVisionCardJson(rawOutput: string): ImportedCharacterDraft | undefined {
  const cleaned = stripCodeFence(rawOutput);
  const first = cleaned.indexOf('{');
  const last = cleaned.lastIndexOf('}');
  if (first < 0 || last <= first) return undefined;
  let parsed: Object;
  try {
    parsed = JSON.parse(cleaned.slice(first, last + 1)) as Object;
  } catch {
    return undefined;
  }
  const obj = asRecord(parsed);
  if (!obj) return undefined;
  if (readBool(obj, 'unreadable', false)) return undefined;

  const name = readStr(obj, 'name') || readStr(obj, '角色名') || readStr(obj, '角色名称');
  let aliases = readStrArray(obj, 'aliases');
  if (aliases.length === 0) {
    const aliasStr = readStr(obj, 'aliases') || readStr(obj, '别名');
    if (aliasStr.length > 0) {
      aliases = aliasStr.split(/[、,，/｜|\s]+/).map((s: string): string => s.trim()).filter((s: string): boolean => s.length > 0);
    }
  }
  aliases = dedupStrings(aliases.filter((a: string): boolean => a.toLowerCase() !== name.toLowerCase())).slice(0, 6);

  const personaMain = readStr(obj, 'persona') || readStr(obj, '设定') || readStr(obj, '角色设定');
  const fallbackParts: string[] = [readStr(obj, 'description'), readStr(obj, 'personality'), readStr(obj, 'scenario')]
    .filter((s: string): boolean => s.length > 0);
  const persona = personaMain || fallbackParts.join('\n\n');
  const greeting = readStr(obj, 'openingGreeting') || readStr(obj, 'opening_greeting') ||
    readStr(obj, 'first_mes') || readStr(obj, '开场白');

  if (name.length === 0 && persona.length === 0) return undefined;
  return {
    name: name || '未命名角色',
    aliases,
    persona,
    openingGreeting: greeting,
    alternateGreetings: [],
    embeddedWorldbook: [],
    worldbookName: '',
    creatorNotes: '',
    avatarExt: 'png',
    sourceKind: 'AI 识图提取',
  };
}

// ============================================================================
// 6. Studio Package & Full Backup Codec (Cross-Platform Wire Compatible!)
// ============================================================================

export const FORMAT_NUWA_V1 = 'nuwa_studio_package_v1';
export const FORMAT_NUWA_FULL_BACKUP_V1 = 'nuwa_studio_full_backup_v1';

interface ExportedMemoryJson {
  id: string;
  createdAt: number;
  updatedAt: number;
  sourceSessionId?: string;
  category: string;
  slotKey?: string;
  content: string;
  keywords: string[];
  isPinned: boolean;
}

interface ExportedCharacterJson {
  id: string;
  createdAt: number;
  updatedAt: number;
  name: string;
  aliases: string[];
  avatarPreset: string;
  /** 与 Android StudioPackageCodec 对齐：personality 与 persona 分离导出，避免单项目重导时按合并文本误判为不同角色。 */
  personality: string;
  persona: string;
  openingGreeting: string;
  memories: ExportedMemoryJson[];
}

interface ExportedGroupJson {
  id: string;
  createdAt: number;
  updatedAt: number;
  name: string;
  description: string;
  characterIds: string[];
}

interface ExportedLoreJson {
  id: string;
  createdAt: number;
  updatedAt: number;
  groupId?: string;
  title: string;
  category: string;
  content: string;
  keywords: string[];
  activationMode: LoreActivationMode;
  visibilityScope: LoreVisibilityScope;
  allowedCharacterIds: string[];
  priority: number;
  enabled: boolean;
}

interface ExportedFullBackupJson {
  format: string;
  version: number;
  avatars: StudioAvatarAsset[];
  bindings: SessionCreationBinding[];
  exportedAt: number;
  groups: ExportedGroupJson[];
  characters: ExportedCharacterJson[];
  worldbook: ExportedLoreJson[];
}

interface ExportedProjectPackageJson {
  format: string;
  version: number;
  avatars: StudioAvatarAsset[];
  exportedAt: number;
  group: ExportedGroupJson;
  characters: ExportedCharacterJson[];
  worldbook: ExportedLoreJson[];
}

function serializeCharacterForExport(c: CharacterCard): ExportedCharacterJson {
  const mems: ExportedMemoryJson[] = c.memories.map((m: CharacterMemoryEntry): ExportedMemoryJson => {
    const obj: ExportedMemoryJson = {
      id: m.id,
      createdAt: m.createdAt,
      updatedAt: m.updatedAt,
      sourceSessionId: m.sourceSessionId,
      category: m.category,
      content: m.content,
      keywords: [...m.keywords],
      isPinned: m.isPinned,
    };
    if (m.slotKey.trim().length > 0) obj.slotKey = m.slotKey;
    return obj;
  });
  return {
    id: c.id,
    createdAt: c.createdAt,
    updatedAt: c.updatedAt,
    name: c.name,
    aliases: [...c.aliases],
    avatarPreset: c.avatarPreset,
    personality: c.personality,
    persona: c.persona,
    openingGreeting: c.openingGreeting,
    memories: mems,
  };
}

/** 将完整工作室快照、角色头像资产与会话创建时间绑定信息序列化为跨端兼容的全量备份 JSON（`nuwa_studio_full_backup_v1` v2）。 */
export function exportAllStudioDataJson(snapshot: CharacterStudioSnapshot,
  avatars: StudioAvatarAsset[] = [], sessions: NativeConversationSummary[] = []): string {
  const sessionTimes = new Map<string, number>();
  for (const session of sessions) sessionTimes.set(session.id, session.createdAt);
  const bindings = snapshot.bindings.map((link: SessionCreationBinding): SessionCreationBinding => ({
    sessionId: sessionTimes.has(link.sessionId) ? link.sessionId : link.sourceSessionId ?? link.sessionId,
    mode: link.mode, groupId: link.groupId, characterId: link.characterId, createdAt: link.createdAt,
    sessionCreatedAt: sessionTimes.get(link.sessionId) ?? link.sessionCreatedAt,
  }));
  const groups: ExportedGroupJson[] = snapshot.creationGroups.map((g: CreationGroup): ExportedGroupJson => ({
    id: g.id,
    createdAt: g.createdAt,
    updatedAt: g.updatedAt,
    name: g.name,
    description: g.description,
    characterIds: [...g.characterIds],
  }));
  const characters: ExportedCharacterJson[] = snapshot.characters.map(serializeCharacterForExport);
  const worldbook: ExportedLoreJson[] = snapshot.worldbookEntries.map((w: WorldbookEntry): ExportedLoreJson => ({
    id: w.id,
    createdAt: w.createdAt,
    updatedAt: w.updatedAt,
    groupId: w.groupId,
    title: w.title,
    category: w.category,
    content: w.content,
    keywords: [...w.keywords],
    activationMode: w.activationMode,
    visibilityScope: w.visibilityScope,
    allowedCharacterIds: [...w.allowedCharacterIds],
    priority: w.priority,
    enabled: w.enabled,
  }));
  const root: ExportedFullBackupJson = {
    format: FORMAT_NUWA_FULL_BACKUP_V1,
    version: 2, avatars, bindings,
    exportedAt: Date.now(),
    groups,
    characters,
    worldbook,
  };
  return JSON.stringify(root);
}

/** 将单个创作项目及其参演角色、世界书与关联头像序列化为独立项目分享包 JSON（`nuwa_studio_package_v1` v2）。 */
export function exportProjectPackageJson(
  group: CreationGroup,
  characters: CharacterCard[],
  worldbook: WorldbookEntry[],
  avatars: StudioAvatarAsset[] = [],
): string {
  const root: ExportedProjectPackageJson = {
    format: FORMAT_NUWA_V1,
    version: 2, avatars,
    exportedAt: Date.now(),
    group: {
      id: group.id,
      createdAt: group.createdAt,
      updatedAt: group.updatedAt,
      name: group.name,
      description: group.description,
      characterIds: [...group.characterIds],
    },
    characters: characters.map(serializeCharacterForExport),
    worldbook: worldbook.map((w: WorldbookEntry): ExportedLoreJson => ({
      id: w.id,
      createdAt: w.createdAt,
      updatedAt: w.updatedAt,
      title: w.title,
      category: w.category,
      content: w.content,
      keywords: [...w.keywords],
      activationMode: w.activationMode,
      visibilityScope: w.visibilityScope,
      allowedCharacterIds: [...w.allowedCharacterIds],
      priority: w.priority,
      enabled: w.enabled,
    })),
  };
  return JSON.stringify(root);
}

/**
 * 多格式自适应导入解析器：自动识别纯世界书数组、SillyTavern World Info、Nuwa 全量工作室备份、Nuwa 单项目包及单张角色卡 JSON，同时拦截误传的聊天历史备份 JSON。
 */
export function importProjectOrWorldbookJson(
  rawJson: string,
  targetGroupId?: string,
): StudioPackagePayload | undefined {
  const cleaned = stripCodeFence(rawJson);
  if (cleaned.length === 0) return undefined;
  let parsed: Object;
  try {
    parsed = JSON.parse(cleaned) as Object;
  } catch {
    return undefined;
  }
  const now = Date.now();

  if (Array.isArray(parsed)) {
    const gid = targetGroupId ?? generateStudioId();
    const entries = parseFlexibleLoreArray(parsed as Object[], gid, now);
    if (entries.length === 0) return undefined;
    // FL-41：全局导入裸数组世界书时未指定目标项目，必须像 SillyTavern 分支一样新建 CreationGroup，
    // 否则词条挂在随机 gid 下却没有任何项目持有，落库后成为永久不可见的孤儿数据。
    const grp: CreationGroup | undefined = targetGroupId === undefined
      ? {
        id: gid,
        name: '导入的世界书项目',
        description: '',
        characterIds: [],
        createdAt: now,
        updatedAt: now,
      }
      : undefined;
    return { group: grp, groups: [], characters: [], worldbook: entries, sourceFormat: 'lore_array' };
  }

  const root = asRecord(parsed);
  if (!root) return undefined;

  // Guard against mistaking chat session backup JSON for Studio JSON
  if (hasKey(root, 'sessions') && !hasKey(root, 'characters') && !hasKey(root, 'worldbook') && !hasKey(root, 'groups')) {
    return undefined;
  }

  // 1. SillyTavern World Info JSON
  if (hasKey(root, 'entries') && !hasKey(root, 'worldbook') && !hasKey(root, 'characters')) {
    const gid = targetGroupId ?? generateStudioId();
    const entries = parseSillyTavernEntries(root['entries'], gid, now);
    if (entries.length === 0) return undefined;
    const grp: CreationGroup | undefined = targetGroupId === undefined
      ? {
        id: gid,
        name: readStr(root, 'name') || '导入的世界书项目',
        description: readStr(root, 'description'),
        characterIds: [],
        createdAt: now,
        updatedAt: now,
      }
      : undefined;
    return { group: grp, groups: [], characters: [], worldbook: entries, sourceFormat: 'sillytavern' };
  }

  // 2. Nuwa Full Backup / Project Package
  const groupObj = asRecord(root['group']);
  const resolvedGroupId = (targetGroupId ?? (groupObj ? readStr(groupObj, 'id') : '')) || generateStudioId();

  const parsedChars: CharacterCard[] = [];
  if (Array.isArray(root['characters'])) {
    const cArr = root['characters'] as Object[];
    for (let i = 0; i < cArr.length; i++) {
      const obj = asRecord(cArr[i]);
      if (!obj) continue;
      const name = readStr(obj, 'name');
      if (name.length === 0) continue;
      const cid = readStr(obj, 'id') || generateStudioId();
      const mems: CharacterMemoryEntry[] = [];
      if (Array.isArray(obj['memories'])) {
        const mArr = obj['memories'] as Object[];
        for (let j = 0; j < mArr.length; j++) {
          const mo = asRecord(mArr[j]);
          if (!mo) continue;
          const mContent = readStr(mo, 'content');
          if (mContent.length === 0) continue;
          mems.push({
            id: readStr(mo, 'id') || generateStudioId(),
            characterId: cid,
            content: mContent,
            keywords: readStrArray(mo, 'keywords'),
            category: readStr(mo, 'category') || MEMORY_DEFAULT_CATEGORY,
            slotKey: readStr(mo, 'slotKey') || readStr(mo, 'slot_key'),
            isPinned: hasKey(mo, 'isPinned') ? readBool(mo, 'isPinned', false) : readBool(mo, 'pinned', false),
            sourceSessionId: readStr(mo, 'sourceSessionId') || undefined,
            // Version 1 exported newest first, without timestamps.
            createdAt: readInt(mo, 'createdAt', now - j),
            updatedAt: readInt(mo, 'updatedAt', now - j),
          });
        }
      }
      parsedChars.push({
        id: cid,
        name,
        aliases: readStrArray(obj, 'aliases'),
        avatarPreset: resolveAvatarPreset(readStr(obj, 'avatarPreset')).key,
        personality: readStr(obj, 'personality'),
        persona: readStr(obj, 'persona'),
        openingGreeting: readStr(obj, 'openingGreeting'),
        memories: mems,
        createdAt: readInt(obj, 'createdAt', now - i),
        updatedAt: readInt(obj, 'updatedAt', now - i),
      });
    }
  }

  const avatars: StudioAvatarAsset[] = [];
  if (Array.isArray(root['avatars'])) {
    for (const asset of root['avatars'] as Object[]) {
      const obj = asRecord(asset);
      if (!obj) throw new Error('Invalid Studio avatar');
      avatars.push({ characterId: readStr(obj, 'characterId'), ext: readStr(obj, 'ext'), data: readStr(obj, 'data') });
    }
  }
  const parsedGroups: CreationGroup[] = [];
  if (Array.isArray(root['groups'])) {
    const gArr = root['groups'] as Object[];
    for (let i = 0; i < gArr.length; i++) {
      const go = asRecord(gArr[i]);
      if (!go) continue;
      parsedGroups.push({
        id: readStr(go, 'id') || generateStudioId(),
        name: readStr(go, 'name') || '导入的创作项目',
        description: readStr(go, 'description'),
        characterIds: dedupStrings(readStrArray(go, 'characterIds')),
        createdAt: readInt(go, 'createdAt', now - i),
        updatedAt: readInt(go, 'updatedAt', now - i),
      });
    }
  }

  if (parsedGroups.length > 0 || readStr(root, 'format') === FORMAT_NUWA_FULL_BACKUP_V1) {
    const bindings: SessionCreationBinding[] = [];
    if (Array.isArray(root['bindings'])) {
      for (const item of root['bindings'] as Object[]) {
        const obj = asRecord(item);
        if (!obj) continue;
        const mode = readStr(obj, 'mode');
        const sessionId = readStr(obj, 'sessionId');
        const characterId = readStr(obj, 'characterId');
        const groupId = readStr(obj, 'groupId');
        if (!sessionId || (mode !== 'character_chat' && mode !== 'creation_session')) continue;
        if (mode === 'character_chat' && !parsedChars.some((card: CharacterCard): boolean => card.id === characterId)) continue;
        if (mode === 'creation_session' && !parsedGroups.some((g: CreationGroup): boolean => g.id === groupId)) continue;
        const sessionTime = readInt(obj, 'sessionCreatedAt', -1);
        bindings.push({
          sessionId, sourceSessionId: sessionId, mode: mode === 'character_chat' ? 'character_chat' : 'creation_session',
          sessionCreatedAt: sessionTime >= 0 ? sessionTime : undefined,
          characterId: mode === 'character_chat' ? characterId : undefined,
          groupId: mode === 'creation_session' ? groupId : undefined, createdAt: readInt(obj, 'createdAt', now),
        });
      }
    }
    const loreWithOwnGroup: WorldbookEntry[] = [];
    if (Array.isArray(root['worldbook'])) {
      const wArr = root['worldbook'] as Object[];
      for (let i = 0; i < wArr.length; i++) {
        const wo = asRecord(wArr[i]);
        if (!wo) continue;
        const gid = readStr(wo, 'groupId') || (parsedGroups.length > 0 ? parsedGroups[0].id : resolvedGroupId);
        const one = parseFlexibleLoreArray([wo], gid, now - i);
        for (let k = 0; k < one.length; k++) loreWithOwnGroup.push(one[k]);
      }
    }
    if (parsedGroups.length > 0 || parsedChars.length > 0 || loreWithOwnGroup.length > 0) {
      return {
        group: parsedGroups.length > 0 ? parsedGroups[0] : undefined,
        groups: parsedGroups,
        characters: parsedChars,
        worldbook: loreWithOwnGroup,
        sourceFormat: 'nuwa_full_backup', avatars, bindings,
      };
    }
  }

  const parsedLore = Array.isArray(root['worldbook'])
    ? parseFlexibleLoreArray(root['worldbook'] as Object[], resolvedGroupId, now)
    : [];

  let parsedGroup: CreationGroup | undefined = undefined;
  if (groupObj) {
    const ids = dedupStrings([...readStrArray(groupObj, 'characterIds'), ...parsedChars.map((c: CharacterCard): string => c.id)]);
    parsedGroup = {
      id: resolvedGroupId,
      name: readStr(groupObj, 'name') || '导入的创作项目',
      description: readStr(groupObj, 'description'),
      characterIds: ids,
      createdAt: readInt(groupObj, 'createdAt', now),
      updatedAt: readInt(groupObj, 'updatedAt', now),
    };
  } else if (targetGroupId === undefined && (parsedChars.length > 0 || parsedLore.length > 0)) {
    parsedGroup = {
      id: resolvedGroupId,
      name: readStr(root, 'name') || '导入的创作项目',
      description: readStr(root, 'description'),
      characterIds: parsedChars.map((c: CharacterCard): string => c.id),
      createdAt: now,
      updatedAt: now,
    };
  }

  if (parsedGroup === undefined && parsedChars.length === 0 && parsedLore.length === 0) {
    const singleCard = parseCharacterCardJson(cleaned);
    if (singleCard) {
      const cid = generateStudioId();
      const card: CharacterCard = {
        id: cid,
        name: singleCard.name,
        aliases: singleCard.aliases,
        avatarPreset: 'ink_sword',
        personality: '',
        persona: singleCard.persona,
        openingGreeting: singleCard.openingGreeting,
        memories: [],
        createdAt: now,
        updatedAt: now,
      };
      const loreWithGroup: WorldbookEntry[] = singleCard.embeddedWorldbook.map((e: WorldbookEntry): WorldbookEntry => ({
        id: e.id,
        groupId: resolvedGroupId,
        title: e.title,
        category: e.category,
        content: e.content,
        keywords: [...e.keywords],
        activationMode: e.activationMode,
        visibilityScope: e.visibilityScope,
        allowedCharacterIds: [...e.allowedCharacterIds],
        priority: e.priority,
        enabled: e.enabled,
        createdAt: e.createdAt,
        updatedAt: e.updatedAt,
      }));
      const grpForCard: CreationGroup | undefined = (targetGroupId === undefined && loreWithGroup.length > 0)
        ? {
          id: resolvedGroupId,
          name: singleCard.worldbookName || `${singleCard.name} · 角色世界书`,
          description: singleCard.creatorNotes.slice(0, 240),
          characterIds: [cid],
          createdAt: now,
          updatedAt: now,
        }
        : undefined;
      return {
        group: grpForCard,
        groups: [],
        characters: [card],
        worldbook: loreWithGroup,
        sourceFormat: 'sillytavern_card',
      };
    }
    return undefined;
  }

  return {
    group: parsedGroup,
    groups: [],
    characters: parsedChars,
    worldbook: parsedLore,
    sourceFormat: 'nuwa', avatars,
  };
}

// ============================================================================
// 7. Immutable Snapshot Mutation Helpers
// ============================================================================

/** 在不可变快照头部插入或按 ID 替换角色卡。 */
export function upsertCharacterInSnapshot(snapshot: CharacterStudioSnapshot, card: CharacterCard): CharacterStudioSnapshot {
  const nextChars: CharacterCard[] = [card];
  for (let i = 0; i < snapshot.characters.length; i++) {
    if (snapshot.characters[i].id !== card.id) nextChars.push(snapshot.characters[i]);
  }
  return {
    version: snapshot.version,
    characters: nextChars,
    creationGroups: snapshot.creationGroups,
    worldbookEntries: snapshot.worldbookEntries,
    bindings: snapshot.bindings,
    invocations: snapshot.invocations,
  };
}

/** 从不可变快照中删除指定角色卡，并级联清理各创作项目参演名单与该角色的单聊会话绑定。 */
export function deleteCharacterInSnapshot(snapshot: CharacterStudioSnapshot, characterId: string): CharacterStudioSnapshot {
  const nextChars = snapshot.characters.filter((c: CharacterCard): boolean => c.id !== characterId);
  const nextGroups = snapshot.creationGroups.map((g: CreationGroup): CreationGroup => ({
    id: g.id,
    name: g.name,
    description: g.description,
    characterIds: g.characterIds.filter((cid: string): boolean => cid !== characterId),
    createdAt: g.createdAt,
    updatedAt: g.updatedAt,
  }));
  const nextBindings = snapshot.bindings.filter((b: SessionCreationBinding): boolean => b.characterId !== characterId);
  return {
    version: snapshot.version,
    characters: nextChars,
    creationGroups: nextGroups,
    worldbookEntries: snapshot.worldbookEntries,
    bindings: nextBindings,
    invocations: snapshot.invocations,
  };
}

/** 在指定角色记忆库中按归一化 `slotKey` 或记忆 `id` 更新/新增记忆，并保持置顶优先、按更新时间倒序排列。 */
export function upsertMemoryInSnapshot(snapshot: CharacterStudioSnapshot, rawMem: CharacterMemoryEntry): CharacterStudioSnapshot {
  const normSlot = normalizeMemorySlotKey(rawMem.slotKey);
  const mem: CharacterMemoryEntry = {
    id: rawMem.id,
    characterId: rawMem.characterId,
    content: rawMem.content.trim(),
    keywords: [...rawMem.keywords],
    category: rawMem.category || MEMORY_DEFAULT_CATEGORY,
    slotKey: normSlot,
    isPinned: normSlot.length > 0 ? false : rawMem.isPinned,
    sourceSessionId: rawMem.sourceSessionId,
    createdAt: rawMem.createdAt,
    updatedAt: rawMem.updatedAt,
  };
  const nextChars = snapshot.characters.map((c: CharacterCard): CharacterCard => {
    if (c.id !== mem.characterId) return c;
    const nextMems: CharacterMemoryEntry[] = [];
    let replaced = false;
    for (let i = 0; i < c.memories.length; i++) {
      const existing = c.memories[i];
      if ((normSlot.length > 0 && memorySlotsMatch(existing.slotKey, normSlot)) || existing.id === mem.id) {
        if (!replaced) {
          const updated: CharacterMemoryEntry = {
            id: existing.id,
            characterId: mem.characterId,
            content: mem.content,
            keywords: mem.keywords,
            category: mem.category,
            slotKey: mem.slotKey,
            isPinned: mem.isPinned,
            sourceSessionId: mem.sourceSessionId,
            createdAt: existing.createdAt,
            updatedAt: mem.updatedAt,
          };
          nextMems.push(updated);
          replaced = true;
        }
      } else {
        nextMems.push(existing);
      }
    }
    if (!replaced) nextMems.unshift(mem);
    nextMems.sort((a: CharacterMemoryEntry, b: CharacterMemoryEntry): number => {
      if (a.isPinned !== b.isPinned) return a.isPinned ? -1 : 1;
      return b.updatedAt - a.updatedAt;
    });
    return {
      id: c.id,
      name: c.name,
      aliases: c.aliases,
      avatarPreset: c.avatarPreset,
      avatarUri: c.avatarUri,
      personality: c.personality,
      persona: c.persona,
      openingGreeting: c.openingGreeting,
      memories: nextMems,
      createdAt: c.createdAt,
      updatedAt: c.updatedAt,
    };
  });
  return {
    version: snapshot.version,
    characters: nextChars,
    creationGroups: snapshot.creationGroups,
    worldbookEntries: snapshot.worldbookEntries,
    bindings: snapshot.bindings,
    invocations: snapshot.invocations,
  };
}

/** 从不可变快照指定角色中删除单条记忆。 */
export function deleteMemoryInSnapshot(snapshot: CharacterStudioSnapshot, characterId: string, memoryId: string): CharacterStudioSnapshot {
  const nextChars = snapshot.characters.map((c: CharacterCard): CharacterCard => {
    if (c.id !== characterId) return c;
    return {
      id: c.id,
      name: c.name,
      aliases: c.aliases,
      avatarPreset: c.avatarPreset,
      avatarUri: c.avatarUri,
      personality: c.personality,
      persona: c.persona,
      openingGreeting: c.openingGreeting,
      memories: c.memories.filter((m: CharacterMemoryEntry): boolean => m.id !== memoryId),
      createdAt: c.createdAt,
      updatedAt: c.updatedAt,
    };
  });
  return {
    version: snapshot.version,
    characters: nextChars,
    creationGroups: snapshot.creationGroups,
    worldbookEntries: snapshot.worldbookEntries,
    bindings: snapshot.bindings,
    invocations: snapshot.invocations,
  };
}

/** 在不可变快照头部插入或按 ID 替换创作项目分组。 */
export function upsertGroupInSnapshot(snapshot: CharacterStudioSnapshot, group: CreationGroup): CharacterStudioSnapshot {
  const nextGroups: CreationGroup[] = [group];
  for (let i = 0; i < snapshot.creationGroups.length; i++) {
    if (snapshot.creationGroups[i].id !== group.id) nextGroups.push(snapshot.creationGroups[i]);
  }
  return {
    version: snapshot.version,
    characters: snapshot.characters,
    creationGroups: nextGroups,
    worldbookEntries: snapshot.worldbookEntries,
    bindings: snapshot.bindings,
    invocations: snapshot.invocations,
  };
}

/** 从不可变快照中删除指定创作项目，并级联清理归属该项目的世界书词条与创作会话绑定。 */
export function deleteGroupInSnapshot(snapshot: CharacterStudioSnapshot, groupId: string): CharacterStudioSnapshot {
  return {
    version: snapshot.version,
    characters: snapshot.characters,
    creationGroups: snapshot.creationGroups.filter((g: CreationGroup): boolean => g.id !== groupId),
    worldbookEntries: snapshot.worldbookEntries.filter((w: WorldbookEntry): boolean => w.groupId !== groupId),
    bindings: snapshot.bindings.filter((b: SessionCreationBinding): boolean => b.groupId !== groupId),
    invocations: snapshot.invocations,
  };
}

/** 在不可变快照中插入或更新世界书词条，并按 `priority` 降序、`updatedAt` 降序重排。 */
export function upsertWorldbookInSnapshot(snapshot: CharacterStudioSnapshot, entry: WorldbookEntry): CharacterStudioSnapshot {
  const nextLore: WorldbookEntry[] = [entry];
  for (let i = 0; i < snapshot.worldbookEntries.length; i++) {
    if (snapshot.worldbookEntries[i].id !== entry.id) nextLore.push(snapshot.worldbookEntries[i]);
  }
  nextLore.sort((a: WorldbookEntry, b: WorldbookEntry): number => {
    if (a.priority !== b.priority) return b.priority - a.priority;
    return b.updatedAt - a.updatedAt;
  });
  return {
    version: snapshot.version,
    characters: snapshot.characters,
    creationGroups: snapshot.creationGroups,
    worldbookEntries: nextLore,
    bindings: snapshot.bindings,
    invocations: snapshot.invocations,
  };
}

/** 从不可变快照中删除指定 ID 的世界书词条。 */
export function deleteWorldbookInSnapshot(snapshot: CharacterStudioSnapshot, entryId: string): CharacterStudioSnapshot {
  return {
    version: snapshot.version,
    characters: snapshot.characters,
    creationGroups: snapshot.creationGroups,
    worldbookEntries: snapshot.worldbookEntries.filter((w: WorldbookEntry): boolean => w.id !== entryId),
    bindings: snapshot.bindings,
    invocations: snapshot.invocations,
  };
}

// Keep an explicit source and a missing timestamp distinct from a local link and
// timestamp zero. Use direct references for the first two dates per source.
function appendStudioBindings(current: SessionCreationBinding[], incoming: SessionCreationBinding[],
  singleGid?: string): SessionCreationBinding[] {
  const links = current.slice();
  const first = new Map<string, SessionCreationBinding>();
  const second = new Map<string, SessionCreationBinding>();
  const additional = new Map<string, Set<number | undefined>>();
  const remember = (source: string, link: SessionCreationBinding): boolean => {
    const prior = first.get(source);
    if (!prior) {
      first.set(source, link);
      return true;
    }
    const time = link.sessionCreatedAt;
    if (prior.sessionCreatedAt === time) return false;
    const next = second.get(source);
    if (!next) {
      second.set(source, link);
      return true;
    }
    if (next.sessionCreatedAt === time) return false;
    // Set compares NaN with itself, whereas strict timestamp matching never did.
    if (time !== undefined && Number.isNaN(time)) return true;
    let dates = additional.get(source);
    if (!dates) {
      dates = new Set<number | undefined>();
      additional.set(source, dates);
    }
    if (dates.has(time)) return false;
    dates.add(time);
    return true;
  };
  for (const link of current) {
    if (link.sourceSessionId !== undefined) remember(link.sourceSessionId, link);
  }
  for (const link of incoming) {
    const source = link.sourceSessionId ?? link.sessionId;
    if (!remember(source, link)) continue;
    links.push({
      sessionId: link.sessionId, sourceSessionId: source, sessionCreatedAt: link.sessionCreatedAt,
      mode: link.mode, characterId: link.characterId, groupId: link.groupId ? singleGid ?? link.groupId : undefined,
      createdAt: link.createdAt,
    });
  }
  return links;
}

/** 将解析后的工作室项目包或全量备份合并进当前快照（保持原有导出顺序、保留本地已有自定义头像并解析导入会话绑定）。 */
export function importStudioPayloadIntoSnapshot(
  snapshot: CharacterStudioSnapshot,
  payload: StudioPackagePayload,
  overrideGroupId?: string,
  sessions: NativeConversationSummary[] = [],
): CharacterStudioSnapshot {
  const targetId = overrideGroupId ?? (payload.sourceFormat === 'nuwa' ? payload.group?.id : undefined);
  if (targetId && (payload.group || payload.characters.length || payload.worldbook.length || payload.groups.length)) {
    const project = snapshot.creationGroups.find((item: CreationGroup): boolean => item.id === targetId);
    if (project) return mergeStudioProject(snapshot, project, payload);
    if (overrideGroupId) throw new Error('目标项目不存在，请重新选择项目。');
  }
  let cur = snapshot;
  // FL-47：全量备份与新项目导入（未经 mergeStudioProject 的路径）同样执行 ID 冲突检测与确定性重映射：
  // 与本地实体同 ID 但内容不同的角色、项目、世界书绝不盲目覆写本地原数据，而是派生新 ID 后增量并入；
  // 同 ID 且内容等价的重复导入保持幂等并保留本地头像关联。
  const localCharacters = new Map<string, CharacterCard>();
  for (const item of snapshot.characters) localCharacters.set(item.id, item);
  const characterRemap = new Map<string, string>();
  const addedCharacters: CharacterCard[] = [];
  for (const source of payload.characters) {
    if (characterRemap.has(source.id)) throw new Error('项目包包含重复角色标识。');
    const body = characterBody(source);
    let id = source.id;
    let existing = localCharacters.get(id);
    let suffix = 0;
    while ((existing && characterBody(existing) !== body) ||
      (existing === undefined && addedCharacters.some((item: CharacterCard): boolean => item.id === id))) {
      id = alternateId('studio-import-character', source.id, body, suffix++);
      existing = localCharacters.get(id);
    }
    characterRemap.set(source.id, id);
    if (existing) continue;
    const created = importedCharacter(source, id);
    localCharacters.set(id, created);
    addedCharacters.push(created);
  }
  // The upsert helpers prepend. Replay in reverse to retain the exported order.
  for (let i = addedCharacters.length - 1; i >= 0; i--) {
    cur = upsertCharacterInSnapshot(cur, addedCharacters[i]);
  }
  const allGroups: CreationGroup[] = [];
  if (payload.group !== undefined) allGroups.push(payload.group);
  for (let i = 0; i < payload.groups.length; i++) {
    const g = payload.groups[i];
    if (!allGroups.some((x: CreationGroup): boolean => x.id === g.id)) allGroups.push(g);
  }
  const groupBody = (g: CreationGroup): string => JSON.stringify([g.name, g.description, g.characterIds]);
  const localGroups = new Map<string, CreationGroup>();
  for (const item of snapshot.creationGroups) localGroups.set(item.id, item);
  const groupRemap = new Map<string, string>();
  const addedGroups: CreationGroup[] = [];
  for (const source of allGroups) {
    const mappedCharacterIds: string[] = [];
    for (const sourceId of source.characterIds) {
      const mapped = payload.characters.length > 0 ? characterRemap.get(sourceId) : (characterRemap.get(sourceId) ?? sourceId);
      if (mapped && mappedCharacterIds.indexOf(mapped) < 0) mappedCharacterIds.push(mapped);
    }
    const candidate: CreationGroup = {
      id: source.id, name: source.name, description: source.description, characterIds: mappedCharacterIds,
      createdAt: source.createdAt, updatedAt: source.updatedAt,
    };
    const body = groupBody(candidate);
    let id = source.id;
    let existing = localGroups.get(id);
    let suffix = 0;
    while ((existing && groupBody(existing) !== body) ||
      (existing === undefined && addedGroups.some((item: CreationGroup): boolean => item.id === id))) {
      id = alternateId('studio-import-group', source.id, body, suffix++);
      existing = localGroups.get(id);
    }
    groupRemap.set(source.id, id);
    candidate.id = id;
    if (existing) continue;
    localGroups.set(id, candidate);
    addedGroups.push(candidate);
  }
  for (let i = addedGroups.length - 1; i >= 0; i--) {
    cur = upsertGroupInSnapshot(cur, addedGroups[i]);
  }
  const singleGid: string | undefined = allGroups.length <= 1
    ? (overrideGroupId ?? (allGroups.length > 0 ? (groupRemap.get(allGroups[0].id) ?? allGroups[0].id) : undefined))
    : undefined;
  const localLore = new Map<string, WorldbookEntry>();
  for (const item of snapshot.worldbookEntries) localLore.set(item.id, item);
  const addedLore: WorldbookEntry[] = [];
  for (const original of payload.worldbook) {
    const mappedAllowed: string[] = [];
    for (const sourceId of original.allowedCharacterIds) {
      const mapped = payload.characters.length > 0 ? characterRemap.get(sourceId) : (characterRemap.get(sourceId) ?? sourceId);
      if (mapped && mappedAllowed.indexOf(mapped) < 0) mappedAllowed.push(mapped);
    }
    const mappedGroupId = singleGid !== undefined ? singleGid : (groupRemap.get(original.groupId) ?? original.groupId);
    let w: WorldbookEntry = {
      id: original.id, groupId: mappedGroupId, title: original.title, category: original.category,
      content: original.content, keywords: original.keywords, activationMode: original.activationMode,
      visibilityScope: original.visibilityScope, allowedCharacterIds: mappedAllowed, priority: original.priority,
      enabled: original.enabled, createdAt: original.createdAt, updatedAt: original.updatedAt,
    };
    let existing = localLore.get(w.id);
    let suffix = 0;
    const body = loreBody(w);
    while ((existing && loreBody(existing) !== body) ||
      (existing === undefined && addedLore.some((item: WorldbookEntry): boolean => item.id === w.id))) {
      w = {
        id: alternateId('studio-import-lore', original.id, body, suffix++), groupId: mappedGroupId, title: original.title,
        category: original.category, content: original.content, keywords: original.keywords,
        activationMode: original.activationMode, visibilityScope: original.visibilityScope,
        allowedCharacterIds: mappedAllowed, priority: original.priority, enabled: original.enabled,
        createdAt: original.createdAt, updatedAt: original.updatedAt,
      };
      existing = localLore.get(w.id);
    }
    if (existing) continue;
    localLore.set(w.id, w);
    addedLore.push(w);
  }
  for (let i = addedLore.length - 1; i >= 0; i--) {
    cur = upsertWorldbookInSnapshot(cur, addedLore[i]);
  }
  if (payload.bindings?.length) {
    const mappedBindings: SessionCreationBinding[] = payload.bindings.map((link: SessionCreationBinding): SessionCreationBinding => ({
      sessionId: link.sessionId,
      sourceSessionId: link.sourceSessionId,
      sessionCreatedAt: link.sessionCreatedAt,
      mode: link.mode,
      characterId: link.characterId ? (characterRemap.get(link.characterId) ?? link.characterId) : undefined,
      groupId: link.groupId ? (singleGid ?? groupRemap.get(link.groupId) ?? link.groupId) : undefined,
      createdAt: link.createdAt,
    }));
    const links = appendStudioBindings(cur.bindings, mappedBindings, singleGid);
    cur = resolveStudioBindings({
      version: cur.version, characters: cur.characters, creationGroups: cur.creationGroups,
      worldbookEntries: cur.worldbookEntries, invocations: cur.invocations, bindings: links,
    }, sessions);
  }
  return cur;
}

// Most archive IDs have one or two candidates. Store their references directly
// instead of allocating one array or timestamp map for every imported ID.
// A null result means "ambiguous": even a matching local ID must not be used.
function matchingStudioBranch(time: number | undefined, first: NativeConversationSummary,
  second: NativeConversationSummary | undefined,
  further: Map<number, NativeConversationSummary | null> | undefined): NativeConversationSummary | null | undefined {
  if (time === undefined) return second ? null : first;
  if (Number.isNaN(time)) return undefined;
  let match = further?.get(time);
  if (first.createdAt === time) {
    if (match !== undefined) return null;
    match = first;
  }
  if (second && second.createdAt === time) {
    if (match !== undefined) return null;
    match = second;
  }
  return match;
}

/**
 * 将跨包导入的工作室会话绑定（`sourceSessionId` + `sessionCreatedAt`）与当前会话列表重映射对齐：
 * 支持工作室 JSON 与聊天 ZIP 任意先后导入，对尚未到达或存在 ID 冲突的挂起链接分配 `pending-*` 占位会话 ID 以防串绑本地同名会话。
 */
export function resolveStudioBindings(snapshot: CharacterStudioSnapshot,
  sessions: NativeConversationSummary[]): CharacterStudioSnapshot {
  // Only imported links need remapping. Purely local studios keep their
  // original object identity without allocating a second full history map.
  if (!snapshot.bindings.some((link: SessionCreationBinding): boolean => !!link.sourceSessionId)) return snapshot;
  const first = new Map<string, NativeConversationSummary>();
  const second = new Map<string, NativeConversationSummary>();
  const further = new Map<string, Map<number, NativeConversationSummary | null>>();
  for (const session of sessions) {
    const source = session.archiveSessionId;
    if (!source || source === session.id) continue;
    if (!first.has(source)) {
      first.set(source, session);
    } else if (!second.has(source)) {
      second.set(source, session);
    } else {
      let dates = further.get(source);
      if (!dates) {
        dates = new Map<number, NativeConversationSummary | null>();
        further.set(source, dates);
      }
      const key = session.createdAt;
      dates.set(key, dates.has(key) ? null : session);
    }
  }
  // Only unmatched or ambiguous sources need the full local catalog.
  let byId: Map<string, NativeConversationSummary> | undefined = undefined;
  // First local wins even when it occurs after the incoming link. A null entry
  // reserves an imported target without making it eligible for local coalescing.
  const reserved = new Map<string, SessionCreationBinding | null>();
  for (const link of snapshot.bindings) {
    if (!link.sourceSessionId && !reserved.has(link.sessionId)) reserved.set(link.sessionId, link);
  }
  let changed = false;
  const bindings: SessionCreationBinding[] = [];
  for (const link of snapshot.bindings) {
    const source = link.sourceSessionId;
    if (!source) {
      bindings.push(link);
      continue;
    }
    const candidate = first.get(source);
    const branch = candidate ?
      matchingStudioBranch(link.sessionCreatedAt, candidate, second.get(source), further.get(source)) : undefined;
    let target = branch ?? undefined;
    if (!target) {
      if (!byId) {
        byId = new Map<string, NativeConversationSummary>();
        for (const row of sessions) byId.set(row.id, row);
      }
      const local = byId.get(source);
      if (branch !== null && local && (link.sessionCreatedAt === undefined || local.createdAt === link.sessionCreatedAt)) {
        target = local;
      }
    }
    let id = target?.id ?? link.sessionId;
    const existing = reserved.get(id);
    if (target && existing && existing.mode === link.mode &&
      existing.characterId === link.characterId && existing.groupId === link.groupId) {
      changed = true;
      continue;
    }
    if (existing !== undefined || (!target && byId?.has(id))) id = 'pending-' + generateStudioId();
    if (!reserved.has(id)) reserved.set(id, null);
    if (id === link.sessionId) {
      bindings.push(link);
    } else {
      changed = true;
      bindings.push({ sessionId: id, sourceSessionId: source, sessionCreatedAt: link.sessionCreatedAt,
        mode: link.mode, characterId: link.characterId, groupId: link.groupId, createdAt: link.createdAt });
    }
  }
  if (!changed) return snapshot;
  return { version: snapshot.version, characters: snapshot.characters, creationGroups: snapshot.creationGroups,
    worldbookEntries: snapshot.worldbookEntries, bindings, invocations: snapshot.invocations };
}

// ============================================================================
// 8. Strict ArkTS Safe JSON & String Helpers
// ============================================================================

function asRecord(val: Object | undefined | null): Record<string, Object> | undefined {
  if (val === undefined || val === null || typeof val !== 'object' || Array.isArray(val)) return undefined;
  return val as Record<string, Object>;
}

function hasKey(rec: Record<string, Object>, key: string): boolean {
  return Object.keys(rec).indexOf(key) >= 0;
}

function readStr(rec: Record<string, Object>, key: string): string {
  const v = rec[key];
  return typeof v === 'string' ? v.trim() : '';
}

function readBool(rec: Record<string, Object>, key: string, fallback: boolean): boolean {
  const v = rec[key];
  return typeof v === 'boolean' ? v : fallback;
}

function readInt(rec: Record<string, Object>, key: string, fallback: number): number {
  const v = rec[key];
  return typeof v === 'number' && Number.isFinite(v) ? Math.floor(v) : fallback;
}

function readStrArray(rec: Record<string, Object>, key: string): string[] {
  const v = rec[key];
  if (!Array.isArray(v)) return [];
  const arr = v as Object[];
  const out: string[] = [];
  for (let i = 0; i < arr.length; i++) {
    if (typeof arr[i] === 'string') {
      const s = (arr[i] as string).trim();
      if (s.length > 0) out.push(s);
    }
  }
  return dedupStrings(out);
}

function dedupStrings(list: string[]): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (let i = 0; i < list.length; i++) {
    if (!seen.has(list[i])) {
      seen.add(list[i]);
      out.push(list[i]);
    }
  }
  return out;
}

function parseActivationMode(raw: string): LoreActivationMode {
  if (raw === 'always' || raw === 'manual' || raw === 'keyword') return raw;
  return 'keyword';
}

function parseVisibilityScope(raw: string): LoreVisibilityScope {
  if (raw === 'all' || raw === 'specific' || raw === 'director') return raw;
  return 'all';
}

function parseFlexibleLoreArray(arr: Object[], groupId: string, now: number): WorldbookEntry[] {
  const out: WorldbookEntry[] = [];
  for (let i = 0; i < arr.length; i++) {
    const obj = asRecord(arr[i]);
    if (!obj) continue;
    const content = readStr(obj, 'content');
    if (content.length === 0) continue;
    const title = readStr(obj, 'title') || readStr(obj, 'comment') || `设定词条 ${i + 1}`;
    const kws = dedupStrings([...readStrArray(obj, 'keywords'), ...readStrArray(obj, 'key'), ...readStrArray(obj, 'keys')]);
    let activation: LoreActivationMode = 'keyword';
    if (hasKey(obj, 'activationMode')) {
      activation = parseActivationMode(readStr(obj, 'activationMode'));
    } else if (readBool(obj, 'constant', false)) {
      activation = 'always';
    }
    const visibility = parseVisibilityScope(readStr(obj, 'visibilityScope'));
    const enabled = hasKey(obj, 'enabled') ? readBool(obj, 'enabled', true) : !readBool(obj, 'disable', false);
    const prio = Math.min(100, Math.max(0, readInt(obj, 'priority', readInt(obj, 'order', 60))));
    out.push({
      id: readStr(obj, 'id') || generateStudioId(),
      groupId,
      title,
      category: readStr(obj, 'category') || '设定',
      content,
      keywords: kws,
      activationMode: activation,
      visibilityScope: visibility,
      allowedCharacterIds: readStrArray(obj, 'allowedCharacterIds'),
      priority: prio,
      enabled,
      createdAt: readInt(obj, 'createdAt', now + i),
      updatedAt: readInt(obj, 'updatedAt', now + i),
    });
  }
  return out;
}

function parseSillyTavernEntries(raw: Object | undefined, groupId: string, now: number): WorldbookEntry[] {
  const items: Record<string, Object>[] = [];
  if (Array.isArray(raw)) {
    const arr = raw as Object[];
    for (let i = 0; i < arr.length; i++) {
      const r = asRecord(arr[i]);
      if (r) items.push(r);
    }
  } else {
    const dict = asRecord(raw);
    if (dict) {
      const keys = Object.keys(dict).sort();
      for (let i = 0; i < keys.length; i++) {
        const r = asRecord(dict[keys[i]]);
        if (r) items.push(r);
      }
    }
  }
  const out: WorldbookEntry[] = [];
  for (let i = 0; i < items.length; i++) {
    const obj = items[i];
    const content = readStr(obj, 'content');
    if (content.length === 0) continue;
    const keys = dedupStrings([...readStrArray(obj, 'key'), ...readStrArray(obj, 'keys'), ...readStrArray(obj, 'keysecondary'), ...readStrArray(obj, 'secondary_keys')]);
    const title = readStr(obj, 'comment') || readStr(obj, 'title') || readStr(obj, 'name') || (keys.length > 0 ? keys[0] : `词条 ${i + 1}`);
    const constant = readBool(obj, 'constant', false);
    const enabled = hasKey(obj, 'enabled') ? readBool(obj, 'enabled', true) : !readBool(obj, 'disable', false);
    const order = Math.min(100, Math.max(0, readInt(obj, 'order', readInt(obj, 'priority', readInt(obj, 'insertion_order', 60)))));
    out.push({
      id: generateStudioId(),
      groupId,
      title,
      category: constant ? '常驻法则' : '世界书',
      content,
      keywords: keys,
      // FL-62：SillyTavern 中未填关键词且非常驻（constant=false）的普通词条不应被迫全量常驻塞爆提示词，
      // 归为手动引用（manual），仅在用户主动引用或显式开启时使用。
      activationMode: constant ? 'always' : (keys.length === 0 ? 'manual' : 'keyword'),
      visibilityScope: 'all',
      allowedCharacterIds: [],
      priority: order,
      enabled,
      createdAt: now + i,
      updatedAt: now + i,
    });
  }
  return out;
}

function cleanTemplatePlaceholders(raw: string): string {
  let s = raw.trim();
  if (s.startsWith('{{original}}')) s = s.slice(12).trim();
  if (s.startsWith('{{ORIGINAL}}')) s = s.slice(12).trim();
  return s;
}

function replaceCharPlaceholder(text: string, charName: string): string {
  if (text.length === 0 || charName.length === 0) return text;
  return text.replace(/\{\{char\}\}/gi, charName).replace(/<BOT>/gi, charName);
}

function stripCodeFence(raw: string): string {
  let s = raw.trim();
  if (s.startsWith('\uFEFF')) s = s.slice(1);
  if (!s.startsWith('```')) return s;
  const nl = s.indexOf('\n');
  const body = nl >= 0 ? s.slice(nl + 1) : s.slice(3);
  const endFence = body.lastIndexOf('```');
  return (endFence >= 0 ? body.slice(0, endFence) : body).trim();
}
