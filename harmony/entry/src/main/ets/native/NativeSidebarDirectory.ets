import { compareHistoryOrder, groupConversations, NativeConversation, NativeConversationGroup } from './NativeConversation';
import type { SessionCreationBinding } from './NativeCharacterStudio';
import { yieldNativeTurn } from './NativeDevicePerf';

export const SIDEBAR_SYNC_LIMIT = 8192;
const RUN = 2048;

export interface NativeSidebarDirectory {
  plain: NativeConversation[];
  projects: Map<string, NativeConversation[]>;
  searchableProjects: NativeConversation[];
}

// Index project membership once per history revision. Rendering a project row or searching its title
// must not rescan the entire history. Character and project sessions stay out of plain-chat results.
export function partitionSidebarSessions(sessions: NativeConversation[],
  bindings: SessionCreationBinding[]): NativeSidebarDirectory {
  const projects = new Map<string, NativeConversation[]>();
  const searchableProjects: NativeConversation[] = [];
  if (!bindings.length) return { plain: sessions, projects, searchableProjects };
  const groups = new Map<string, string>();
  for (const binding of bindings) {
    groups.set(binding.sessionId, binding.mode === 'creation_session' ? binding.groupId ?? '' : '');
  }
  const plain: NativeConversation[] = [];
  for (let i = 0; i < sessions.length; i++) {
    const session = sessions[i];
    const groupId = groups.get(session.id);
    if (groupId === undefined) {
      plain.push(session);
    } else if (groupId) {
      const rows = projects.get(groupId);
      if (rows) rows.push(session);
      else projects.set(groupId, [session]);
      searchableProjects.push(session);
    }
  }
  return { plain, projects, searchableProjects };
}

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
