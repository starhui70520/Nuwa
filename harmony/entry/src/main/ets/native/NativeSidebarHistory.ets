/**
 * 模块职责：管理侧边栏历史对话列表的同步/大目录异步过滤、首屏标题快捷置顶、渐进式前缀游标推进、扁平渲染行转换及防抖搜索调度。
 * 调用链与依赖：上游由 `NativeChat` 与侧边栏组件调用；下游依赖 `./NativeConversation`、`./NativeDevicePerf` 及 `./NativeSearchText`。
 * 核心约束：
 * 1. 大目录搜索期间先通过 `firstSidebarTitles` 提取最多 `SIDEBAR_FIRST_SCREEN`（12）条标题命中并固定于顶部，随后 `filterLargeSidebar` 与 `NativeSidebarPrefix` 必须利用 `promoted` 集合去重，杜绝同一会话既出现在标题快捷组又重复出现在正文中。
 * 2. `NativeSidebarPrefix.advance` 游标遇到首个尚未决断的会话（`nextPending` 或 `hit.deferred`）必须立即停步，绝不跳过空洞或篡改已发布的前序页面，且达到首屏分页上限（60 条）后即停止推进。
 * 3. `createSidebarRows` 生成的 `key` 使用 `\u001f` 分隔会话 ID、标题、置顶时间与搜索摘要信息，确保 ArkUI `ForEach` 在摘要水合或置顶变更时精准刷新对应行。
 */
import { NativeConversation, NativeConversationGroup } from './NativeConversation';
import { isHarmonyLowPerfDevice, yieldNativeTurn } from './NativeDevicePerf';
import type { NativeSearchHit } from './NativeSearchText';

export const SIDEBAR_HISTORY_PAGE_SIZE = 60;
export const SIDEBAR_FIRST_SCREEN = 12;
const SEARCH_DELAY_MS = 140;
const LOW_PERF_SEARCH_DELAY_MS = 160;

/** 侧边栏单条会话渲染轻量视图模型。 */
export interface NativeSidebarSession {
  id: string;
  title: string;
  pinnedAt?: number;
  searchHit?: NativeSearchHit;
}

/** 侧边栏扁平列表项（分组标题行或具体会话行）。 */
export interface NativeSidebarRow {
  key: string;
  groupKey: string;
  groupLabel: string;
  session?: NativeSidebarSession;
}

/** 侧边栏按时间/类别聚合的粘性头部列表分段模型。 */
export interface NativeSidebarSection {
  key: string;
  label: string;
  headerIndex: number;
  rows: NativeSidebarRow[];
}

/** 去除首尾空白并转为小写，生成侧边栏轻量匹配词。 */
export function normalizeSidebarQuery(value: string): string {
  return value.trim().toLowerCase();
}

function appendSidebarMatches(sessions: NativeConversation[], start: number, end: number, query: string,
  caseless: boolean, untitled: string, hits: Map<string, NativeSearchHit>, matched: NativeConversation[],
  promoted?: Set<string>): void {
  const hasBody = hits.size > 0;
  for (let i = start; i < end; i++) {
    const session = sessions[i];
    if (promoted?.has(session.id)) continue;
    const title = session.title || untitled;
    if ((hasBody && hits.has(session.id)) ||
      (caseless ? title.includes(query) : title.toLowerCase().includes(query))) {
      matched.push(session);
    }
  }
}

/** 在中小型目录上同步过滤出标题或全文索引命中的会话分组。 */
export function filterSidebarGroups(groups: NativeConversationGroup[], query: string, untitled: string,
  hits: Map<string, NativeSearchHit>): NativeConversationGroup[] {
  if (!query) return groups;
  const result: NativeConversationGroup[] = [];
  const caseless = query.toUpperCase() === query;
  for (const group of groups) {
    const matched: NativeConversation[] = [];
    appendSidebarMatches(group.sessions, 0, group.sessions.length, query, caseless, untitled, hits, matched);
    if (matched.length > 0) result.push({ key: group.key, label: group.label, sessions: matched });
  }
  return result;
}

/**
 * 在全文扫描完成前，分片扫描大目录提取前 `SIDEBAR_FIRST_SCREEN` 条标题命中项作为顶部快捷分组，并在整个搜索周期保持位置稳定。
 */
export async function firstSidebarTitles(groups: NativeConversationGroup[], query: string, untitled: string,
  label: string, cancelled: () => boolean,
  yieldTurn: () => Promise<void> = yieldNativeTurn): Promise<NativeConversationGroup | undefined> {
  const matches: NativeConversation[] = [];
  const noBody = new Map<string, NativeSearchHit>();
  const caseless = query.toUpperCase() === query;
  let tick = Date.now();
  for (const group of groups) {
    for (let i = 0; i < group.sessions.length; i += 2048) {
      if (cancelled()) return undefined;
      appendSidebarMatches(group.sessions, i, Math.min(i + 2048, group.sessions.length),
        query, caseless, untitled, noBody, matches);
      if (matches.length >= SIDEBAR_FIRST_SCREEN) break;
      if (Date.now() - tick >= 10) {
        await yieldTurn();
        tick = Date.now();
      }
    }
    if (matches.length >= SIDEBAR_FIRST_SCREEN) break;
  }
  if (cancelled() || !matches.length) return undefined;
  return { key: 'search-titles', label, sessions: matches.slice(0, SIDEBAR_FIRST_SCREEN) };
}

/**
 * 索引后台修复或长耗时兜底扫描期间的渐进式首屏前缀构建器。
 * 维护单向游标，仅推进至首个待决快照（`nextPending` / `deferred`）之前，保持首屏可点击且绝不重复全表重扫。
 */
export class NativeSidebarPrefix {
  private group = 0;
  private offset = 0;
  private count = 0;
  private readonly result: NativeConversationGroup[] = [];
  private readonly promoted = new Set<string>();

  constructor(titleGroup?: NativeConversationGroup) {
    if (!titleGroup) return;
    this.result.push(titleGroup);
    this.count = titleGroup.sessions.length;
    for (const row of titleGroup.sessions) this.promoted.add(row.id);
  }

  /** 向后推进游标收集已确认命中会话直至遇到 `nextPending`、延迟命中或填满首屏分页上限，返回分组深拷贝快照。 */
  async advance(groups: NativeConversationGroup[], nextPending: string, hits: Map<string, NativeSearchHit>,
    query: string, untitled: string, cancelled: () => boolean,
    yieldTurn: () => Promise<void> = yieldNativeTurn): Promise<NativeConversationGroup[] | undefined> {
    const before = this.count;
    let tick = Date.now();
    while (this.group < groups.length && this.count < SIDEBAR_HISTORY_PAGE_SIZE) {
      const current = groups[this.group];
      if (this.offset === current.sessions.length) {
        this.group++;
        this.offset = 0;
        continue;
      }
      const row = current.sessions[this.offset];
      if (row.id === nextPending || cancelled()) break;
      const hit = hits.get(row.id);
      if (hit?.deferred) break;
      if (!this.promoted.has(row.id) && (hit || (row.title || untitled).toLowerCase().includes(query))) {
        if (this.result[this.result.length - 1]?.key !== current.key) {
          this.result.push({ key: current.key, label: current.label, sessions: [] });
        }
        this.result[this.result.length - 1].sessions.push(row);
        this.count++;
      }
      if (++this.offset % 2048 === 0 && Date.now() - tick >= 10) {
        await yieldTurn();
        tick = Date.now();
      }
    }
    if (before === this.count || cancelled()) return undefined;
    return this.result.map((group: NativeConversationGroup): NativeConversationGroup => {
      return { key: group.key, label: group.label, sessions: group.sessions.slice() };
    });
  }
}

/** 分片异步过滤超大规模会话分组，排除已在 `titleGroup` 置顶展示的会话 ID，支持中途取消与时间片让出。 */
export async function filterLargeSidebar(groups: NativeConversationGroup[], query: string, untitled: string,
  hits: Map<string, NativeSearchHit>, cancelled: () => boolean,
  titleGroup?: NativeConversationGroup,
  yieldTurn: () => Promise<void> = yieldNativeTurn): Promise<NativeConversationGroup[] | undefined> {
  if (cancelled()) return undefined;
  if (!query) return groups;
  const result: NativeConversationGroup[] = titleGroup ? [titleGroup] : [];
  const promoted = titleGroup ? new Set<string>(titleGroup.sessions.map((s: NativeConversation): string => s.id)) : undefined;
  const caseless = query.toUpperCase() === query;
  let tick = Date.now();
  for (const group of groups) {
    const matched: NativeConversation[] = [];
    const sessions = group.sessions;
    for (let start = 0; start < sessions.length; start += 2048) {
      appendSidebarMatches(sessions, start, Math.min(sessions.length, start + 2048), query, caseless,
        untitled, hits, matched, promoted);
      if (Date.now() - tick >= 10) {
        await yieldTurn();
        if (cancelled()) return undefined;
        tick = Date.now();
      }
    }
    if (matched.length > 0) result.push({ key: group.key, label: group.label, sessions: matched });
  }
  return result;
}

/** 将会话分组截取前 `limit` 条会话并展开为包含分组头与唯一复合 `key` 的扁平渲染行数组。 */
export function createSidebarRows(groups: NativeConversationGroup[], limit: number,
  searchHits?: Map<string, NativeSearchHit>): NativeSidebarRow[] {
  const rows: NativeSidebarRow[] = [];
  let remaining = limit;
  for (const group of groups) {
    if (remaining <= 0) break;
    rows.push({ key: 'group:' + group.key, groupKey: group.key, groupLabel: group.label });
    for (const session of group.sessions.slice(0, remaining)) {
      const hit = searchHits?.get(session.id);
      const hitKey = hit ? `\u001f${hit.roundNum}\u001f${hit.snippet}` : '';
      rows.push({
        key: session.id + '\u001f' + session.title + '\u001f' + (session.pinnedAt ?? 0).toString() + hitKey,
        groupKey: group.key, groupLabel: group.label,
        session: { id: session.id, title: session.title, pinnedAt: session.pinnedAt, searchHit: hit },
      });
      remaining--;
    }
  }
  return rows;
}

/** 将扁平侧边栏行重新归组为带扁平列表头部索引（`headerIndex`）的 `ListItemGroup` 分段数组。 */
export function createSidebarSections(rows: NativeSidebarRow[]): NativeSidebarSection[] {
  const sections: NativeSidebarSection[] = [];
  let section: NativeSidebarSection | undefined;
  rows.forEach((row: NativeSidebarRow, index: number): void => {
    if (row.session) {
      section?.rows.push(row);
    } else {
      section = { key: row.groupKey, label: row.groupLabel, headerIndex: index, rows: [] };
      sections.push(section);
    }
  });
  return sections;
}

/** 计算指定分段及分段内子项（`-1` 代表分段头部）对应的扁平可见行索引。 */
export function visibleSidebarRowIndex(sections: NativeSidebarSection[], sectionIndex: number,
  itemIndex: number = -1): number {
  const section = sections[sectionIndex];
  if (!section || itemIndex < -1 || itemIndex >= section.rows.length) return -1;
  return section.headerIndex + 1 + itemIndex;
}

/** 侧边栏搜索输入防抖调度器：按设备性能档位选择延迟（普通 140ms / 低性能 160ms）并通过递增代数拦截过期回调。 */
export class NativeSidebarSearch {
  private timer: number = -1;
  private generation: number = 0;

  cancel(): void {
    if (this.timer >= 0) clearTimeout(this.timer);
    this.timer = -1;
    this.generation++;
  }

  schedule(run: () => void): void {
    this.cancel();
    const generation = this.generation;
    this.timer = setTimeout((): void => {
      if (generation !== this.generation) return;
      this.timer = -1;
      run();
    }, isHarmonyLowPerfDevice() ? LOW_PERF_SEARCH_DELAY_MS : SEARCH_DELAY_MS);
  }
}
