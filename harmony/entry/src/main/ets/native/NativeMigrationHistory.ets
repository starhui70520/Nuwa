/**
 * 模块职责：编排已下载的 DeepSeek 导出 ZIP 包向本机原生会话库的合并或空库大文件流式恢复（`migrateDownloadedHistory`），并在内存合并前校验磁盘容量上限与目录世代一致性。
 * 调用链与依赖：上游由一键迁移下载完成处理器与挂起迁移恢复流程（`NativePendingMigration.ets`）调用；下游依赖 `NativeChatBackup.ets`、`NativeChatStorage.ets` 与 `NativeConversation.ets`。
 * 核心约束：
 * 1. 空库流式直写优先：当本机会话库为空时优先走 `restoreLargeToEmpty` + `restoreEmptyHistory` 流式导入，突破内存全量合并上限。
 * 2. 非空库内存预检与世代保护：非空库合并前必须先通过 `mergeLoadFits` 确认现有会话数与总字节数在合并限额内，按需加载全部 `unloaded` 正文并在保存前通过 `checkCurrent` 二次确认目录世代未被并发修改；仅在写盘与 `fsync` 完整确认（`!pendingSync`）后才返回导入条数以允许上层删除源 ZIP。
 */
import { common } from '@kit.AbilityKit';
import {
  backupMergeByteLimit, backupMergeSessionLimit, commitChatBackup, NativeBackupFeed, NativeBackupMergeResult,
  NativeChatBackup, NATIVE_BACKUP_MERGE_TOO_LARGE,
} from './NativeChatBackup';
import { NativeChatStorage } from './NativeChatStorage';
import { NativeConversation, NativeConversationState } from './NativeConversation';

/**
 * 在内存合并限额与目录世代锁保护下，将现有会话列表中所有 `unloaded` 摘要行完整读取为已校验的会话正文映射表。
 */
// Ordinary merges compare full bodies. Enforce the low-memory limits before the first
// read and stop if the catalog changes. A failed read must not become an empty chat.
export async function loadVerifiedMergeBodies(context: common.UIAbilityContext, storage: NativeChatStorage,
  rows: NativeConversation[]): Promise<Map<string, NativeConversation>> {
  const bodies = new Map<string, NativeConversation>();
  if (rows.length > backupMergeSessionLimit()) throw new Error(NATIVE_BACKUP_MERGE_TOO_LARGE);
  if (!rows.some((row: NativeConversation): boolean => row.unloaded === true)) return bodies;
  const catalog = storage.searchCatalog(context);
  if (!catalog || !await storage.mergeLoadFits(context, backupMergeSessionLimit(), backupMergeByteLimit())) {
    throw new Error(NATIVE_BACKUP_MERGE_TOO_LARGE);
  }
  for (const row of rows) {
    if (!row.unloaded) continue;
    if (!catalog.current()) throw new Error('Conversation library changed during merge');
    const body = await storage.loadConversation(context, row.id, true, true);
    if (body.id !== row.id || body.unreadable || body.unloaded) throw new Error('Cannot read conversation for merge');
    bodies.set(row.id, body);
  }
  if (!catalog.current()) throw new Error('Conversation library changed during merge');
  return bodies;
}

function committedCount(result: NativeBackupMergeResult): number {
  if (result.pendingSync) throw new Error('对话索引已更新，但暂未确认写盘。请保留备份并重试。');
  return result.importedCount;
}

/**
 * 将网页迁移下载落盘的 ZIP 导出包导入并持久化合并至本机存储，返回已确认落盘的导入会话数。
 */
// The web migration route uses the same archive limits as the picker. The caller
// removes the downloaded file only after this function returns a committed count.
export async function migrateDownloadedHistory(context: common.UIAbilityContext, path: string,
  storage: NativeChatStorage, backup: NativeChatBackup): Promise<number> {
  if ((storage.searchCatalog(context)?.size ?? 0) > backupMergeSessionLimit()) {
    throw new Error(NATIVE_BACKUP_MERGE_TOO_LARGE);
  }
  const history = await storage.loadConversations(context, true);
  if (!history.sessions.length) {
    const restored = await backup.restoreLargeToEmpty(path, context,
      async (feed: NativeBackupFeed): Promise<NativeBackupMergeResult> => {
        const result = await storage.restoreEmptyHistory(context, feed);
        return { history: result.history, importedCount: result.importedCount, pendingSync: result.pendingSync };
      });
    if (restored) return committedCount(restored);
  }
  const catalog = storage.searchCatalog(context);
  const bodies = await loadVerifiedMergeBodies(context, storage, history.sessions);
  for (let i = 0; i < history.sessions.length; i++) {
    const row = history.sessions[i];
    const body = bodies.get(row.id);
    if (body) history.sessions[i] = body;
  }
  const current = (): boolean => catalog ? catalog.current() : !storage.searchCatalog(context);
  if (!current()) throw new Error('Conversation library changed during migration');
  const sessions = await backup.importFromUri(path, context);
  const merged = await commitChatBackup(context, history, sessions,
    (state: NativeConversationState): Promise<void> => storage.saveConversations(context, state, undefined,
      { checkCurrent: current }));
  return committedCount(merged);
}
