/**
 * 模块职责：隔离模拟器大规模归档基准探针，在无账号与网络权限的 `com.rankchord.nuwascale` 测试包内驱动最多 30 万会话的 ZIP64 导出（`export`）、空库流式恢复（`restore`）、中断空库校验（`empty`）与逐行回读复核（`verify`）。
 * 调用链与依赖：由 `harmony/scripts/scale/stage-archive.mjs` 拷贝并按目标作用域（源库或独立恢复命名空间）注入隔离版 `DenseAbility.ets`；下游调用 `NativeChatBackup`、`NativeChatStorage` 与 `NativeHistoryExport`。
 * 核心约束：
 * 1. 运行前强制校验 `bundleName === 'com.rankchord.nuwascale'`，且导出源与恢复目标通过构建期注入的布尔开关严格物理隔离，严禁向源夹具或正式客户端包写入。
 * 2. `verify` 模式必须验证非空库上调用超限归档 `importFromUri` 会在预检回调触发前直接以 `NATIVE_BACKUP_MERGE_TOO_LARGE` 拒绝，绝不触碰既有历史数据。
 */
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { NativeBackupFeed, NativeBackupMergeResult, NativeChatBackup, NATIVE_BACKUP_MERGE_TOO_LARGE } from '../native/NativeChatBackup';
import { NativeChatStorage } from '../native/NativeChatStorage';
import { NativeConversation, NativeConversationState, visibleMessages } from '../native/NativeConversation';
import { prepareHistoryExport } from '../native/NativeHistoryExport';
import { yieldNativeTurn } from '../native/NativeDevicePerf';

const TEST_RESTORE = false;

function checkArchive(ok: boolean, reason: string): void {
  if (!ok) throw new Error(reason);
}

function checkBody(session: NativeConversation, i: number): void {
  const messages = visibleMessages(session);
  checkArchive(messages.length === 2 && messages[0].content === '续写第' + i + '章' &&
    messages[1].content === '风吹过青石街道。Jump' + i + 'x' + (i === 0 ? ' 旧档案 BodyPin 🧭' : ''), 'Body mismatch ' + i);
}

async function checkDirectory(rows: NativeConversation[], count: number): Promise<void> {
  checkArchive(rows.length === count, 'Wrong row count');
  const seen = new Uint8Array(count);
  for (let k = 0; k < count; k++) {
    const row = rows[k];
    const i = Number(row.id.slice(2));
    checkArchive(Number.isSafeInteger(i) && i >= 0 && i < count && row.id === 'd-' + i &&
      seen[i] === 0 && row.unloaded === true &&
      row.title === (i === 0 ? '旧档案 TitlePin' : '短篇 第' + i + '册'), 'Unknown fixture row ' + k);
    seen[i] = 1;
    if (k % 4096 === 4095) await yieldNativeTurn();
  }
}

/** 按 `export` / `restore` / `empty` / `verify` 子模式执行大规模归档端到端探针并通过 `report` 输出进度与耗时指标。 */
export async function probeArchive(context: common.UIAbilityContext, storage: NativeChatStorage,
  state: NativeConversationState, mode: string, count: number, report: (line: string) => void): Promise<void> {
  checkArchive(context.abilityInfo.bundleName === 'com.rankchord.nuwascale', 'Invalid test package');
  const backup = new NativeChatBackup();
  const path = context.filesDir + '/scale-dense-' + count + '.zip';
  const started = Date.now();
  let total = 0;
  if (mode === 'export') {
    checkArchive(!TEST_RESTORE && state.sessions.length >= count, 'Expected dense source');
    const rows = state.sessions.slice(0, count);
    await checkDirectory(rows, count);
    checkArchive(!await fileIo.access(path), 'Archive already exists');
    const plan = prepareHistoryExport(context, storage, rows);
    await backup.exportSessionsToPath(context, plan.sessions, path, 'zh-CN',
      async (id: string): Promise<NativeConversation> => {
        const row = await plan.loadBody(id);
        checkBody(row, Number(row.id.slice(2)));
        total++;
        if (total % 5000 === 0) report('writing rows=' + total + ' ms=' + (Date.now() - started));
        return row;
      }, plan.checkCurrent);
    checkArchive(total === count, 'Incomplete archive');
    report('exported rows=' + total + ' bytes=' + (await fileIo.stat(path)).size + ' ms=' + (Date.now() - started));
  } else if (mode === 'restore') {
    checkArchive(TEST_RESTORE && state.sessions.length === 0 && state.activeId === null, 'Restore must use empty target');
    let verified = false;
    let next = 1000;
    const recovered = await backup.restoreLargeToEmpty(path, context,
      async (feed: NativeBackupFeed): Promise<NativeBackupMergeResult> => {
        checkArchive(verified, 'Restore started before preflight');
        const result = await storage.restoreEmptyHistory(context, feed);
        return { history: result.history, importedCount: result.importedCount, pendingSync: result.pendingSync };
      }, async (): Promise<void> => {
        verified = true;
        report('preflight ms=' + (Date.now() - started));
      }, (sessions: number, images: number): void => {
        if (sessions >= next) {
          report('staging rows=' + sessions + ' images=' + images + ' ms=' + (Date.now() - started));
          next += next < 5000 ? 1000 : 5000;
        }
      });
    if (!recovered || recovered.pendingSync || recovered.importedCount !== count) throw new Error('Incomplete restore');
    await checkDirectory(recovered.history.sessions, count);
    for (const i of [0, Math.floor(count / 2), count - 1]) {
      checkBody(await storage.loadConversation(context, 'd-' + i, true), i);
    }
    report('published rows=' + count + ' ms=' + (Date.now() - started));
  } else if (mode === 'empty') {
    checkArchive(TEST_RESTORE && state.sessions.length === 0 && state.activeId === null &&
      !storage.searchCatalog(context)?.size, 'Interrupted restore leaked a partial library');
    report('recovered empty rows=0');
  } else if (mode === 'verify') {
    checkArchive(TEST_RESTORE, 'Expected restored target');
    await checkDirectory(state.sessions, count);
    let blocked = false;
    let verified = false;
    try {
      await backup.importFromUri(path, context, async (): Promise<void> => { verified = true; });
    } catch (error) {
      blocked = (error as Error).message === NATIVE_BACKUP_MERGE_TOO_LARGE;
    }
    checkArchive(blocked && !verified, 'Large non-empty merge must fail before touching the library');
    report('merge blocked=true');
    for (let i = 0; i < count; i++) {
      checkBody(await storage.loadConversation(context, 'd-' + i, true), i);
      total++;
      if (total % 5000 === 0) report('verifying rows=' + total + ' ms=' + (Date.now() - started));
    }
    report('verified rows=' + total + ' messages=' + total * 2 + ' ms=' + (Date.now() - started));
  } else {
    throw new Error('Unknown archive command');
  }
}
