/**
 * 模块职责：在删除单条或批量会话前，以低内存开销执行两遍引用扫描，精确判定哪些本地附件与备份图片不再被任何保留会话或草稿引用而可物理删除。
 * 调用链与依赖：上游由聊天历史删除流程（单删、批删）在提交存储变更前调用；下游依赖 `NativeBackupFiles.ets`、`NativeChatAttachments.ets`、`NativeConversation.ets` 与 `NativeDevicePerf.ets`。
 * 核心约束：
 * 1. 仅持有附件 ID 而不驻留全文：流式按需加载未打开会话并在扫描完单条后立即释放正文引用，避免在删除大库时在堆内存中复制整套会话库。
 * 2. 损坏行保守保留原则：若未被删除的会话中存在 `unreadable` 损坏快照（或无法完整解析归档图片清单），无法证明任何物理文件未被引用，立即清空待删候选集以防误删有效附件。
 */
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { backupImageDirectory, checkedBackupImageIds } from './NativeBackupFiles';
import { chatAttachmentDirectory, NativeAttachment } from './NativeChatAttachments';
import { NativeConversation } from './NativeConversation';
import { yieldNativeTurn } from './NativeDevicePerf';

const FILE_NOT_FOUND = 13900002;

/** 会话删除前的物理附件与归档侧车图片引用扫描结果。 */
export interface NativeDeletionReferences {
  candidates: Map<string, NativeAttachment>;
  retained: Set<string>;
  releasedImages: Set<string>;
  checkCurrent: () => boolean;
}

async function hasLocalFiles(path: string): Promise<boolean> {
  try {
    return (await fileIo.listFile(path, { listNum: 1 })).length > 0;
  } catch (error) {
    if ((error as BusinessError).code !== FILE_NOT_FOUND) throw error as Error;
    return false;
  }
}

/**
 * 两遍扫描待删会话、保留会话与草稿中的附件/备份图片引用（第一遍收集待删会话持有的候选资源，第二遍剔除仍被保留会话引用的共享资源）。
 */
// Hold attachment IDs only. Loading every body here used to keep a second copy of
// the entire library alive until the delete, draft save and cleanup had finished.
export async function collectDeletionReferences(context: common.UIAbilityContext, rows: NativeConversation[],
  deleted: Set<string>, drafts: Map<string, NativeAttachment[]>,
  loadBody: (id: string) => Promise<NativeConversation>, checkCurrent: () => boolean,
  prunedFiles: NativeAttachment[] = []): Promise<NativeDeletionReferences> {
  const candidates = new Map<string, NativeAttachment>();
  const retained = new Set<string>();
  const releasedImages = new Set<string>();
  const result: NativeDeletionReferences = { candidates, retained, releasedImages, checkCurrent };
  const keep = (file: NativeAttachment, remove: boolean): void => {
    if (remove) {
      if (file.local) candidates.set(file.id, file);
    } else {
      retained.add(file.id);
    }
  };
  // A pruned branch is no longer in rows. Check its files against all retained rows.
  for (const file of prunedFiles) keep(file, true);
  drafts.forEach((files: NativeAttachment[], id: string): void => {
    for (const file of files) keep(file, deleted.has(id));
  });
  const filesOnDisk = prunedFiles.length > 0 || await hasLocalFiles(chatAttachmentDirectory(context)) ||
    await hasLocalFiles(backupImageDirectory(context));
  let tick = Date.now();
  for (let pass = 0; pass < 2; pass++) {
    if (pass === 1 && !candidates.size && !releasedImages.size) break;
    const remove = pass === 0;
    for (let i = 0; i < rows.length; i++) {
      if (i % 512 === 511 && Date.now() - tick >= 16) {
        await yieldNativeTurn();
        tick = Date.now();
      }
      const row = rows[i];
      if (deleted.has(row.id) !== remove) continue;
      if (row.unreadable) {
        // A known damaged row can be deleted explicitly. If retained, none of the
        // physical files can be proven unused, so err on the side of preservation.
        if (!remove) {
          candidates.clear();
          releasedImages.clear();
          return result;
        }
        continue;
      }
      if (row.unloaded && !filesOnDisk) continue;
      if (!checkCurrent()) throw new Error('History changed during attachment scan');
      const body = row.unloaded ? await loadBody(row.id) : row;
      if (!body || body.unloaded || body.unreadable || body.id !== row.id) {
        throw new Error('Missing attachment references');
      }
      for (const message of body.messages) {
        for (const file of message.files ?? []) {
          if (remove || candidates.has(file.id)) keep(file, remove);
        }
      }
      if (!remove && !releasedImages.size) continue;
      const ids = checkedBackupImageIds(body.archiveJson);
      if (!ids && !remove) releasedImages.clear();
      for (const id of ids ?? []) {
        if (remove) releasedImages.add(id);
        else releasedImages.delete(id);
      }
    }
  }
  if (!checkCurrent()) throw new Error('History changed during attachment scan');
  return result;
}
