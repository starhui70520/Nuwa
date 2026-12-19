/**
 * 模块职责：在独立命名空间的无签名模拟器测试包中验证历史库恢复中途强杀回滚（`mutation-hold` -> `mutate`）、全局压缩记忆批量禁用原子回退与提交、以及共享备份图片引用保护删除（`mutation-verify`）。
 * 调用链与依赖：由 `harmony/scripts/scale/stage-archive.mjs`（`trial-<name>` 作用域）注入隔离工程并替换历史目录常量后，交由 `DenseAbility` 调用；下游驱动 `NativeChatStorage`、`NativeBackupFiles`、`NativeContextCompaction` 与 `NativeHistoryDeletion`。
 * 核心约束：
 * 1. `mutation-hold` 在流式写入第 24 条会话与 2 个原始附件后故意挂起等待外部 `aa force-stop` 强杀；随后 `mutate` 重启必须验证未发布快照与暂存附件被事务日志彻底回滚清零。
 * 2. 批量删除 `d-0` 与 `d-1` 时，必须仅回收 `d-0` 独占的附件原件，严格保留被 `d-2` 共同引用的共享图片原件。
 */
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { backupImageDirectory, backupImageIds, backupImagePath, stageBackupBlob } from '../native/NativeBackupFiles';
import { NativeAttachment } from '../native/NativeChatAttachments';
import { NativeChatStorage } from '../native/NativeChatStorage';
import { disableAllNativeCompactionSpans } from '../native/NativeContextCompaction';
import { NativeConversation, NativeConversationState, deleteConversations, updateConversationCompactions } from '../native/NativeConversation';
import { collectDeletionReferences } from '../native/NativeHistoryDeletion';
import { historyFileExists } from '../native/NativeRestoreJournal';

const HISTORY = 'REPLACE_TEST_HISTORY';

function check(ok: boolean, reason: string): void {
  if (!ok) throw new Error(reason);
}

async function original(context: common.UIAbilityContext, allocate?: () => string): Promise<string> {
  return stageBackupBlob(context, 4, (write: (chunk: Uint8Array) => Promise<void>): Promise<void> =>
    write(new Uint8Array([78, 85, 87, 65])), allocate);
}

async function verifyState(context: common.UIAbilityContext, storage: NativeChatStorage,
  state: NativeConversationState, count: number, sample: (i: number) => NativeConversation): Promise<void> {
  const images = await fileIo.listFile(backupImageDirectory(context));
  const files = await fileIo.listFile(context.filesDir + '/' + HISTORY);
  check(state.activeId === null && state.sessions.length === count - 2 && files.length === count - 1 &&
    images.length === 1 && await fileIo.readText(backupImagePath(context, images[0])) === 'NUWA', 'Cleanup mismatch');
  for (let i = 2; i < count; i++) {
    const row = state.sessions[i - 2];
    check(row.id === 'd-' + i && row.unloaded === true, 'Missing metadata');
    const body = await storage.loadConversation(context, row.id, true);
    check(body.compactions?.length === 1 && body.compactions[0].disabled === true &&
      body.messages.length === 2 && body.messages[1].content === sample(i).messages[1].content, 'Body mismatch ' + i);
    if (i === 2) check(backupImageIds(body.archiveJson)[0] === images[0], 'Lost shared file');
  }
}

/** 执行恢复中断回滚、保存前代数失效拦截、全库记忆禁用及带共享引用保护的批量删除端到端验证。 */
export async function probeMutation(context: common.UIAbilityContext, storage: NativeChatStorage,
  state: NativeConversationState, mode: string, count: number, sample: (i: number) => NativeConversation,
  report: (line: string) => void): Promise<void> {
  check(context.abilityInfo.bundleName === 'com.rankchord.nuwascale' && count === 1000 &&
    /^scale-trial-[a-z0-9]{1,16}-history$/.test(HISTORY), 'Bad mutation test scope');
  const dir = context.filesDir + '/' + HISTORY;
  if (mode === 'mutation-verify') {
    await verifyState(context, storage, state, count, sample);
    report('verified survivors=998 messages=1996 sharedFiles=1');
    return;
  }
  check(state.sessions.length === 0 && state.activeId === null, 'Expected empty sandbox');
  if (mode === 'mutation-hold') {
    check(!await historyFileExists(dir + '/index.json'), 'Use a fresh trial scope');
  } else {
    const files = await fileIo.listFile(dir);
    check(files.length === 1 && files[0] === 'index.json' &&
      !(await fileIo.listFile(backupImageDirectory(context))).length, 'Interrupted attachments or bodies leaked');
    report('rolled-back rows=0 files=0');
  }
  let owned = '';
  let shared = '';
  const result = await storage.restoreEmptyHistory(context, async (append: (row: NativeConversation) => Promise<void>,
    allocate?: () => string): Promise<number> => {
    if (!allocate) throw new Error('Missing scoped allocation');
    owned = await original(context, allocate);
    shared = await original(context, allocate);
    for (let i = 0; i < count; i++) {
      const row = sample(i);
      row.compactions = [{ id: 'span-' + i, startMessageId: row.messages[0].id, endMessageId: row.messages[1].id,
        coveredRounds: 1, originalTokensEstimate: 18, summaryTokensEstimate: 5, title: '合成', summary: '测试记忆',
        createdAt: row.createdAt, updatedAt: row.updatedAt, source: 'manual' }];
      if (i === 0) row.archiveJson = '{"images":[{"blobId":"' + owned + '"},{"blobId":"' + shared + '"}]}';
      if (i === 2) row.archiveJson = '{"images":[{"blobId":"' + shared + '"}]}';
      await append(row);
      if (i === 23 && mode === 'mutation-hold') {
        check((await fileIo.listFile(dir)).length === 26 &&
          (await fileIo.listFile(backupImageDirectory(context))).length === 2, 'Incomplete staging');
        report('interrupt-window rows=24 originals=2');
        await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 90000); });
        throw new Error('Expected an external force-stop');
      }
    }
    return count;
  });
  check(result.importedCount === count && !result.pendingSync, 'Uncommitted restore');
  const index = await fileIo.readText(dir + '/index.json');
  let visited = 0;
  const update = (row: NativeConversation): NativeConversation => {
    visited++;
    const disabled = disableAllNativeCompactionSpans(row.compactions);
    check(disabled.count === 1, 'Wrong initial memory');
    return updateConversationCompactions(row, disabled.spans);
  };
  let refused = false;
  try {
    await storage.saveConversations(context, result.history, undefined,
      { checkCurrent: (): boolean => visited < count, disableMemory: update });
  } catch (error) {
    refused = (error as Error).message === 'History changed before publication';
  }
  check(refused && visited === count && (await fileIo.listFile(dir)).length === count + 1 &&
    (await fileIo.readText(dir + '/index.json')) === index, 'Stale mutation leaked');
  report('before-rename-rollback rows=' + count + ' indexUnchanged=true');
  visited = 0;
  await storage.saveConversations(context, result.history, undefined,
    { checkCurrent: (): boolean => true, disableMemory: update });
  check(visited === count, 'Incomplete memory update');
  const catalog = storage.searchCatalog(context);
  if (!catalog) throw new Error('Missing catalog');
  const deleted = ['d-0', 'd-1'];
  const refs = await collectDeletionReferences(context, result.history.sessions,
    new Set<string>(deleted), new Map<string, NativeAttachment[]>(),
    (id: string): Promise<NativeConversation> => storage.loadConversation(context, id, true), catalog.current);
  check(refs.releasedImages.size === 1 && refs.releasedImages.has(owned), 'Shared file selected for removal');
  const next = deleteConversations(result.history, deleted);
  await storage.saveConversations(context, next, undefined,
    { checkCurrent: refs.checkCurrent, releasedImages: refs.releasedImages });
  await verifyState(context, storage, next, count, sample);
  report('committed updated=1000 deleted=2 survivors=998 sharedFiles=1');
}
