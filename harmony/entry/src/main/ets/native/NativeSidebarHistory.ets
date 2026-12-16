import { NativeConversation, NativeConversationGroup } from './NativeConversation';
import { isHarmonyLowPerfDevice, yieldNativeTurn } from './NativeDevicePerf';
import type { NativeSearchHit } from './NativeSearchText';

export const SIDEBAR_HISTORY_PAGE_SIZE = 60;
const SEARCH_DELAY_MS = 140;
const LOW_PERF_SEARCH_DELAY_MS = 160;

export interface NativeSidebarSession {
  id: string;
  title: string;
  pinnedAt?: number;
  searchHit?: NativeSearchHit;
}

export interface NativeSidebarRow {
  key: string;
  groupKey: string;
  groupLabel: string;
  session?: NativeSidebarSession;
}

export interface NativeSidebarSection {
  key: string;
  label: string;
  headerIndex: number;
  rows: NativeSidebarRow[];
}

export function normalizeSidebarQuery(value: string): string {
  return value.trim().toLowerCase();
}

function appendSidebarMatches(sessions: NativeConversation[], start: number, end: number, query: string,
  caseless: boolean, untitled: string, hits: Map<string, NativeSearchHit>, matched: NativeConversation[]): void {
  const hasBody = hits.size > 0;
  for (let i = start; i < end; i++) {
    const session = sessions[i];
    const title = session.title || untitled;
    if ((hasBody && hits.has(session.id)) ||
      (caseless ? title.includes(query) : title.toLowerCase().includes(query))) {
      matched.push(session);
    }
  }
}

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

export async function filterLargeSidebar(groups: NativeConversationGroup[], query: string, untitled: string,
  hits: Map<string, NativeSearchHit>, cancelled: () => boolean): Promise<NativeConversationGroup[] | undefined> {
  if (cancelled()) return undefined;
  if (!query) return groups;
  const result: NativeConversationGroup[] = [];
  const caseless = query.toUpperCase() === query;
  let tick = Date.now();
  for (const group of groups) {
    const matched: NativeConversation[] = [];
    const sessions = group.sessions;
    for (let start = 0; start < sessions.length; start += 2048) {
      appendSidebarMatches(sessions, start, Math.min(sessions.length, start + 2048), query, caseless,
        untitled, hits, matched);
      if (Date.now() - tick >= 10) {
        await yieldNativeTurn();
        if (cancelled()) return undefined;
        tick = Date.now();
      }
    }
    if (matched.length > 0) result.push({ key: group.key, label: group.label, sessions: matched });
  }
  return result;
}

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

export function visibleSidebarRowIndex(sections: NativeSidebarSection[], sectionIndex: number,
  itemIndex: number = -1): number {
  const section = sections[sectionIndex];
  if (!section || itemIndex < -1 || itemIndex >= section.rows.length) return -1;
  return section.headerIndex + 1 + itemIndex;
}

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
