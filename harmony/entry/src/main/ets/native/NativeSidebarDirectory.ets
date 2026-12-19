/**
 * 模块职责：构建侧边栏历史对话与创作工作室项目（`CreationGroup`）的分区目录索引，提供支持十万级会话可取消分片归并排序、日期分组与项目章节分页检索能力。
 * 调用链与依赖：上游由 `NativeChat` 页面侧边栏历史刷新与搜索管线调用；下游依赖 `./NativeConversation`、`./NativeCharacterStudio`、`./NativeSearchText` 及 `./NativeDevicePerf`。
 * 核心约束：
 * 1. `partitionSidebarSessions` 按历史版本建立一次性 `sessionId -> binding` 索引：角色对话与项目章节不得混入普通对话列表（`plain`），且当 `bindings` 引用未变时复用 `bySession` 映射避免重复哈希建表。
 * 2. 超过 `SIDEBAR_SYNC_LIMIT`（8192）的大目录排序与分组必须在每 2048 条且耗时 >= 10ms 时让出线程并响应 `cancelled()`，对正向或逆向有序输入保持 O(N) 单趟扫描。
 * 3. 项目列表与展开章节列表分别受 `SIDEBAR_PROJECT_PAGE`（24）和 `SIDEBAR_CHAPTER_PAGE`（12）独立分页约束，防止广泛搜索一次性挂载海量 ArkUI `ForEach` 子节点。
 */
import { compareHistoryOrder, groupConversations, NativeConversation, NativeConversationGroup } from './NativeConversation';
import type { CreationGroup, SessionCreationBinding } from './NativeCharacterStudio';
import type { NativeSearchHit } from './NativeSearchText';
import { yieldNativeTurn } from './NativeDevicePerf';

export const SIDEBAR_SYNC_LIMIT = 8192;
const RUN = 2048;

/** 侧边栏单次历史与工作室绑定版本的预分区目录视图。 */
export interface NativeSidebarDirectory {
  source: NativeConversation[];
  sourceLength: number;
  bindingSource: SessionCreationBinding[];
  bindingCount: number;
  bySession: Map<string, SessionCreationBinding>;
  plain: NativeConversation[];
  projects: Map<string, NativeConversation[]>;
  searchableProjects: NativeConversation[];
}

/**
 * 将全量会话按工作室绑定划分为普通对话（`plain`）与各创作项目章节表（`projects` / `searchableProjects`）。
 * 若输入数组与绑定快照引用均未变化则直接返回上一版目录对象。
 */
export function partitionSidebarSessions(sessions: NativeConversation[],
  bindings: SessionCreationBinding[], previous?: NativeSidebarDirectory): NativeSidebarDirectory {
  // Studio commits replace the binding array. A title, pin or active-session
  // change can reuse membership without retaining an obsolete session object.
  const reuse = previous?.bindingSource === bindings && previous.bindingCount === bindings.length;
  if (reuse && previous && previous.source === sessions && previous.sourceLength === sessions.length) return previous;
  const bySession = reuse && previous ? previous.bySession : new Map<string, SessionCreationBinding>();
  if (!reuse) {
    for (const binding of bindings) {
      // Match the existing first-binding lookup even on a malformed duplicate.
      if (!bySession.has(binding.sessionId)) bySession.set(binding.sessionId, binding);
    }
  }
  const projects = new Map<string, NativeConversation[]>();
  const searchableProjects: NativeConversation[] = [];
  const plain: NativeConversation[] = bindings.length ? [] : sessions;
  const directory: NativeSidebarDirectory = {
    source: sessions, sourceLength: sessions.length, bindingSource: bindings, bindingCount: bindings.length,
    bySession, plain, projects, searchableProjects,
  };
  if (!bindings.length) return directory;
  for (let i = 0; i < sessions.length; i++) {
    const session = sessions[i];
    const binding = bySession.get(session.id);
    if (!binding) {
      plain.push(session);
    } else if (binding.mode === 'creation_session' && binding.groupId) {
      const groupId = binding.groupId;
      const rows = projects.get(groupId);
      if (rows) rows.push(session);
      else projects.set(groupId, [session]);
      searchableProjects.push(session);
    }
  }
  return directory;
}

/** 将创作项目章节会话作为虚拟 `'projects'` 分组附加在普通对话分组末尾，供统一全文检索引擎一并扫描。 */
export function sidebarSearchGroups(groups: NativeConversationGroup[],
  projectSessions: NativeConversation[]): NativeConversationGroup[] {
  if (!projectSessions.length) return groups;
  const project: NativeConversationGroup = { key: 'projects', label: '', sessions: projectSessions };
  return groups.concat([project]);
}

// Ordered imports and their reverse need one linear pass. In a mixed archive only sort small runs,
// then merge stably in bounded turns so even a large unsorted restore remains cancellable.
async function orderLargeHistory(input: NativeConversation[],
  cancelled: () => boolean): Promise<NativeConversation[] | undefined> {
  let forward = true;
  let reverse = true;
  let tick = Date.now();
  for (let i = 1; i < input.length && (forward || reverse); i++) {
    const delta = compareHistoryOrder(input[i - 1], input[i]);
    if (delta > 0) forward = false;
    if (delta <= 0) reverse = false;
    if (i % RUN === 0 && Date.now() - tick >= 10) {
      await yieldNativeTurn();
      if (cancelled()) return undefined;
      tick = Date.now();
    }
  }
  if (forward) return input;
  if (reverse) return input.slice().reverse();
  let src: NativeConversation[] = [];
  for (let start = 0; start < input.length; start += RUN) {
    const run = input.slice(start, start + RUN).sort(compareHistoryOrder);
    for (let i = 0; i < run.length; i++) src.push(run[i]);
    if (Date.now() - tick >= 10) {
      await yieldNativeTurn();
      if (cancelled()) return undefined;
      tick = Date.now();
    }
  }
  let dest: NativeConversation[] = [];
  for (let width = RUN; width < input.length; width *= 2) {
    for (let start = 0; start < input.length; start += width * 2) {
      const mid = Math.min(start + width, input.length);
      const end = Math.min(mid + width, input.length);
      let left = start;
      let right = mid;
      for (let i = start; i < end; i++) {
        if (right === end || (left < mid && compareHistoryOrder(src[left], src[right]) <= 0)) {
          dest[i] = src[left++];
        } else {
          dest[i] = src[right++];
        }
        if (i % RUN === 0 && Date.now() - tick >= 10) {
          await yieldNativeTurn();
          if (cancelled()) return undefined;
          tick = Date.now();
        }
      }
    }
    const temp = src;
    src = dest;
    dest = temp;
  }
  return src;
}

/** 在可取消的分片异步步进中对大规模普通会话执行排序并合并相邻同名时间分组。 */
export async function groupLargeSidebar(sessions: NativeConversation[], cancelled: () => boolean,
  now: number = Date.now()): Promise<NativeConversationGroup[] | undefined> {
  if (cancelled()) return undefined;
  const ordered = await orderLargeHistory(sessions, cancelled);
  if (!ordered || cancelled()) return undefined;
  const groups: NativeConversationGroup[] = [];
  let tick = Date.now();
  for (let i = 0; i < ordered.length; i += RUN) {
    const batch = groupConversations(ordered.slice(i, i + RUN), now);
    for (const group of batch) {
      const last = groups[groups.length - 1];
      if (last && last.key === group.key) {
        for (let j = 0; j < group.sessions.length; j++) last.sessions.push(group.sessions[j]);
      } else {
        groups.push(group);
      }
    }
    if (Date.now() - tick >= 10) {
      await yieldNativeTurn();
      if (cancelled()) return undefined;
      tick = Date.now();
    }
  }
  return groups;
}

// Bound the eager ArkUI ForEach children, including a broad search that expands
// every matching project. Group and chapter pages are independent.
export const SIDEBAR_PROJECT_PAGE = 24;
export const SIDEBAR_CHAPTER_PAGE = 12;

/** 侧边栏创作项目搜索过滤结果：包含命中的项目列表与各项目下可见章节子集。 */
export interface NativeSidebarProjectMatches {
  source: CreationGroup[];
  groups: CreationGroup[];
  chapters: Map<string, NativeConversation[]>;
}

/**
 * 异步匹配侧边栏创作项目与章节：
 * 若项目名称或简介直接命中搜索词则展示该项目全部章节；否则仅保留正文（`hits`）或章节标题命中的章节，并维持原始顺序。
 */
export async function matchSidebarProjects(groups: CreationGroup[], projects: Map<string, NativeConversation[]>,
  query: string, hits: Map<string, NativeSearchHit> | undefined, cancelled: () => boolean,
  yieldTurn: () => Promise<void>): Promise<NativeSidebarProjectMatches | undefined> {
  const selected: CreationGroup[] = [];
  const chapters = new Map<string, NativeConversation[]>();
  let tick = Date.now();
  let visited = 0;
  for (const group of groups) {
    if (cancelled()) return undefined;
    const rows = projects.get(group.id) ?? [];
    const all = group.name.toLowerCase().includes(query) || group.description.toLowerCase().includes(query);
    const matching: NativeConversation[] = all ? rows : [];
    if (!all) {
      for (const row of rows) {
        if (hits?.has(row.id) || row.title.toLowerCase().includes(query)) matching.push(row);
        if (++visited % 256 === 0 && Date.now() - tick >= 10) {
          await yieldTurn();
          if (cancelled()) return undefined;
          tick = Date.now();
        }
      }
    }
    if (all || matching.length) {
      selected.push(group);
      chapters.set(group.id, matching);
    }
    if (++visited % 256 === 0 && Date.now() - tick >= 10) {
      await yieldTurn();
      tick = Date.now();
    }
  }
  return cancelled() ? undefined : { source: groups, groups: selected, chapters };
}

/** 将请求的项目或章节分页页码钳制在 `[0, totalPages - 1]` 合法区间内。 */
export function sidebarProjectPage(requested: number, count: number, size: number): number {
  return Math.max(0, Math.min(requested, Math.ceil(count / size) - 1));
}
