/**
 * 模块职责：为全量历史导出或选定会话分享准备一致性快照计划（冻结导出成员顺序与索引世代校验器，提供按需正文加载器）。
 * 调用链与依赖：上游由数据设置全量导出与系统分享入口调用，产出的 `NativeHistoryExport` 交由 `NativeChatBackup.ets` 流式打包 ZIP；下游依赖 `NativeChatStorage.ets`、`NativeChatBackup.ets` 与 `NativeConversation.ets`。
 * 核心约束：
 * 1. 按需加载与世代锁：仅冻结有序会话摘要列表而不一次性将所有正文读入内存；每次 `loadBody` 前后均校验目录世代未变更且快照 SHA-256 摘要一致，并发变更时立即以 `NATIVE_BACKUP_EXPORT_CHANGED` 失败关闭。
 * 2. 损坏行策略区分：显式全量导出允许跳过已知 `unreadable` 行并记入 `skipped`；但主动分享（`sharing === true`）或导出中途新发现的读取错误一律严格报错中止。
 */
import { common } from '@kit.AbilityKit';
import { NativeChatStorage } from './NativeChatStorage';
import { NATIVE_BACKUP_EXPORT_CHANGED, NATIVE_BACKUP_UNREADABLE_CONVERSATION } from './NativeChatBackup';
import { NativeConversation } from './NativeConversation';

/** 历史导出一致性上下文：包含待导出会话序列、跳过的已知损坏条数、按需加载回调及目录世代一致性检查回调。 */
export interface NativeHistoryExport {
  sessions: NativeConversation[];
  skipped: number;
  loadBody: (id: string) => Promise<NativeConversation>;
  checkCurrent: () => boolean;
}

function selectedRows(rows: NativeConversation[], ids: string[]): NativeConversation[] {
  const selected = new Set<string>(ids);
  if (ids.length !== selected.size) throw new Error(NATIVE_BACKUP_EXPORT_CHANGED);
  const byId = new Map<string, NativeConversation>();
  for (const row of rows) {
    if (selected.has(row.id)) byId.set(row.id, row);
  }
  const result: NativeConversation[] = [];
  for (const id of ids) {
    const row = byId.get(id);
    if (!row) throw new Error(NATIVE_BACKUP_EXPORT_CHANGED);
    result.push(row);
  }
  return result;
}

/**
 * 校验并冻结待导出或待分享的会话成员列表，绑定当前已提交存储目录世代构造一致性导出计划。
 */
// Freeze the ordered membership, not all bodies. Only already-known damaged rows may
// be skipped on explicit export. Sharing and any read error discovered later fail closed.
export function prepareHistoryExport(context: common.UIAbilityContext, storage: NativeChatStorage,
  rows: NativeConversation[], ids?: string[], sharing: boolean = false): NativeHistoryExport {
  const catalog = storage.searchCatalog(context);
  const checkCurrent = (): boolean => catalog ? catalog.current() : !storage.searchCatalog(context);
  const source = ids ? selectedRows(rows, ids) : rows;
  const sessions: NativeConversation[] = [];
  for (const row of source) {
    if (row.unreadable) {
      if (sharing) throw new Error(NATIVE_BACKUP_UNREADABLE_CONVERSATION);
      continue;
    }
    if (row.unloaded && (!catalog || !catalog.digest(row.id))) throw new Error(NATIVE_BACKUP_EXPORT_CHANGED);
    sessions.push(row);
  }
  if (!sessions.length) throw new Error(NATIVE_BACKUP_UNREADABLE_CONVERSATION);
  const loadBody = async (id: string): Promise<NativeConversation> => {
    if (!catalog || !catalog.current() || !catalog.digest(id)) throw new Error(NATIVE_BACKUP_EXPORT_CHANGED);
    let session: NativeConversation;
    try {
      session = await storage.loadConversation(context, id, true, true);
    } catch {
      throw new Error(NATIVE_BACKUP_UNREADABLE_CONVERSATION);
    }
    if (!catalog.current() || catalog.digest(id) !== storage.committedDigest(session)) {
      throw new Error(NATIVE_BACKUP_EXPORT_CHANGED);
    }
    if (session.id !== id || session.unreadable || session.unloaded) throw new Error(NATIVE_BACKUP_UNREADABLE_CONVERSATION);
    return session;
  };
  return { sessions, skipped: source.length - sessions.length, loadBody, checkCurrent };
}
