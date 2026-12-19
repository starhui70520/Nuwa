/**
 * 模块职责：实现单个创作项目包或纯世界书包向现有工作室快照的无损增量合并（`mergeStudioProject`），以及项目编辑草稿与后台并发导入快照的三路归并（`reconcileStudioProject`）。
 * 调用链与依赖：上游由 `NativeChat` / 创作工作室项目详情页导入入口调用；下游依赖 `@kit.ArkTS`、`@kit.CryptoArchitectureKit`（SHA-256）与 `./NativeCharacterStudio`。
 * 核心约束：
 * 1. 项目级导入严格保持增量无破坏性：当导入角色或世界书条目与本地既有记录发生 ID 冲突但实质内容不同时，基于 `[projectId, originalId, canonicalBody, attempt]` 计算确定性 SHA-256 派生 UUID（`alternateId`），保证同一包重复导入幂等去重且不污染其他项目。
 * 2. 内容等价性比对（`characterBody` / `loreBody`）必须忽略 v1 导入动态生成的时间戳、本地头像路径与临时 ID。
 * 3. 安全可见性边界：携带角色的导入包中，世界书 `allowedCharacterIds` 仅允许重映射包内角色；仅当导入包为纯世界书（`!payload.characters.length`）时才允许引用目标项目既有成员，防止未解析 ID 越权绑定无关本地角色。
 */
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import type {
  CharacterCard, CharacterMemoryEntry, CharacterStudioSnapshot, CreationGroup, StudioPackagePayload, WorldbookEntry
} from './NativeCharacterStudio';

// A project package is additive. Keep the destination and all unrelated
// projects intact, including cards and lore with colliding producer IDs.
export function alternateId(owner: string, id: string, body: string, attempt: number): string {
  try {
    const md = cryptoFramework.createMd('SHA256');
    const bytes = new util.TextEncoder().encodeInto(JSON.stringify([owner, id, body, attempt.toString()]));
    md.updateSync({ data: bytes });
    const digest = md.digestSync().data;
    let hex = '';
    for (let i = 0; i < 16; i++) hex += digest[i].toString(16).padStart(2, '0');
    return hex.slice(0, 8) + '-' + hex.slice(8, 12) + '-8' + hex.slice(13, 16) + '-a' +
      hex.slice(17, 20) + '-' + hex.slice(20);
  } catch {
    throw new Error('无法计算项目包的角色或世界书标识，导入已取消。');
  }
}

// Version 1 generated new dates on each import. Do not use them, local paths
// or transient IDs when comparing the content of an already imported record.
export function characterBody(card: CharacterCard): string {
  const memories = card.memories.map((memory: CharacterMemoryEntry): string =>
    JSON.stringify([memory.category, memory.content, memory.slotKey, JSON.stringify(memory.keywords),
      memory.isPinned ? '1' : '0', memory.sourceSessionId ?? '']));
  // FL-47：导出时 personality/persona 统一序列化为合并设定文本（兼容旧版单字段消费端），判重也使用同一合并口径，
  // 避免 `personality` 被并入 `persona` 后与本地分离字段比对不等而每次重导都克隆角色。
  const persona = [card.personality.trim(), card.persona.trim()].filter((part: string): boolean => part.length > 0).join('\n\n');
  return JSON.stringify([card.name, card.avatarPreset, JSON.stringify(card.aliases), persona,
    card.openingGreeting, JSON.stringify(memories)]);
}

export function loreBody(entry: WorldbookEntry): string {
  return JSON.stringify([entry.groupId, entry.title, entry.category, entry.content, JSON.stringify(entry.keywords),
    entry.activationMode, entry.visibilityScope, JSON.stringify(entry.allowedCharacterIds),
    entry.priority.toString(), entry.enabled ? '1' : '0']);
}

export function importedCharacter(card: CharacterCard, id: string): CharacterCard {
  if (id === card.id) return card;
  const next = JSON.parse(JSON.stringify(card)) as CharacterCard;
  next.id = id;
  for (const memory of next.memories) {
    memory.characterId = id;
    memory.id = alternateId(id, memory.id, 'memory', 0);
  }
  return next;
}

/** 当传入角色卡缺少本地头像而既有同名实体已拥有关联本地头像 URI 时，复用既有本地头像返回新角色卡副本。 */
export function copyCardWithLocalAvatar(card: CharacterCard, existing?: CharacterCard): CharacterCard {
  if (card.avatarUri || !existing?.avatarUri) return card;
  return {
    id: card.id, name: card.name, aliases: card.aliases, avatarPreset: card.avatarPreset,
    avatarUri: existing.avatarUri, personality: card.personality, persona: card.persona,
    openingGreeting: card.openingGreeting, memories: card.memories, createdAt: card.createdAt, updatedAt: card.updatedAt,
  };
}

/**
 * 将单项目包或世界书包增量合并进指定目标项目（`project`），拒绝多项目包与完整工作室备份包（须走全局备份恢复入口）。
 */
export function mergeStudioProject(snapshot: CharacterStudioSnapshot, project: CreationGroup,
  payload: StudioPackagePayload): CharacterStudioSnapshot {
  if (payload.groups.length > 1 || payload.sourceFormat === 'nuwa_full_backup') {
    throw new Error('请从工作室备份导入入口恢复完整备份。');
  }
  const byId = new Map<string, CharacterCard>();
  for (const card of snapshot.characters) byId.set(card.id, card);
  const remap = new Map<string, string>();
  const members = project.characterIds.slice();
  const newCards: CharacterCard[] = [];
  for (const card of payload.characters) {
    if (remap.has(card.id)) throw new Error('项目包包含重复角色标识。');
    const body = characterBody(card);
    let id = card.id;
    let suffix = 0;
    let existing = byId.get(id);
    while (existing && characterBody(existing) !== body) {
      id = alternateId(project.id, card.id, body, suffix++);
      existing = byId.get(id);
    }
    remap.set(card.id, id);
    if (!existing) {
      const created = importedCharacter(card, id);
      byId.set(id, created);
      newCards.push(created);
    } else if (!existing.avatarUri && card.avatarUri) {
      byId.set(id, copyCardWithLocalAvatar(existing, card));
    }
  }
  const cast = new Set<string>(members);
  // FL-44：`characterIds == []` 约定为“全库开放阵容”。向开放阵容项目合入角色时保持空数组（开放），
  // 绝不能把空数组改为 `[newId]` 而将项目悄悄变成单人受限阵容，导致其余角色全部消失。
  const openRoster = project.characterIds.length === 0;
  if (openRoster) {
    for (const card of snapshot.characters) cast.add(card.id);
    for (const id of Array.from(remap.values())) cast.add(id);
  } else {
    for (const source of [...(payload.group?.characterIds ?? []), ...Array.from(remap.keys())]) {
      const id = remap.get(source);
      if (id && !cast.has(id)) {
        cast.add(id);
        members.push(id);
      }
    }
  }
  const entries = new Map<string, WorldbookEntry>();
  for (const w of snapshot.worldbookEntries) entries.set(w.id, w);
  const added: WorldbookEntry[] = [];
  for (const original of payload.worldbook) {
    const w = JSON.parse(JSON.stringify(original)) as WorldbookEntry;
    w.groupId = project.id;
    w.allowedCharacterIds = [];
    for (const source of original.allowedCharacterIds) {
      // A lore-only import may reference the existing cast. An unresolved ID
      // in a package with cards cannot grant access to an unrelated local card.
      const id = remap.get(source) ?? (!payload.characters.length && cast.has(source) ? source : '');
      if (id && !w.allowedCharacterIds.includes(id)) w.allowedCharacterIds.push(id);
    }
    const body = loreBody(w);
    let suffix = 0;
    let existing = entries.get(w.id);
    while (existing && loreBody(existing) !== body) {
      w.id = alternateId(project.id, original.id, body, suffix++);
      existing = entries.get(w.id);
    }
    if (existing) continue;
    entries.set(w.id, w);
    added.push(w);
  }
  const groups = snapshot.creationGroups.map((item: CreationGroup): CreationGroup => {
    if (item.id !== project.id || members.length === item.characterIds.length) return item;
    return { id: item.id, name: item.name, description: item.description, characterIds: members,
      createdAt: item.createdAt, updatedAt: item.updatedAt };
  });
  const retained = snapshot.characters.map((card: CharacterCard): CharacterCard => byId.get(card.id) ?? card);
  return {
    version: snapshot.version, characters: [...newCards, ...retained], creationGroups: groups,
    worldbookEntries: [...added, ...snapshot.worldbookEntries], bindings: snapshot.bindings,
    invocations: snapshot.invocations,
  };
}

/**
 * 将用户在项目编辑面板中的未保存草稿（`draft`）相对于打开时基线（`baseline`）的增删改，三路重放至最新已提交项目状态（`latest`）之上，确保后台刚导入的新角色不会被未刷新的表单草稿抹除。
 */
export function reconcileStudioProject(draft: CreationGroup, baseline: CreationGroup | undefined,
  latest: CreationGroup | undefined): CreationGroup {
  if (!baseline || !latest || baseline.id !== draft.id || latest.id !== draft.id) return draft;
  // Replay unsaved local edits over the latest membership. A just imported actor
  // must survive even if the UI has not processed the snapshot notification yet.
  const before = new Set<string>(baseline.characterIds);
  const selected = new Set<string>(draft.characterIds);
  const ids = latest.characterIds.filter((id: string): boolean => !before.has(id) || selected.has(id));
  for (const id of draft.characterIds) {
    if (!before.has(id) && !ids.includes(id)) ids.push(id);
  }
  return {
    id: latest.id, name: draft.name === baseline.name ? latest.name : draft.name,
    description: draft.description === baseline.description ? latest.description : draft.description,
    characterIds: ids, createdAt: latest.createdAt, updatedAt: Math.max(draft.updatedAt, latest.updatedAt),
  };
}
