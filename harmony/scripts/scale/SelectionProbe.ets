/**
 * 模块职责：验证超过 2 MiB 的大历史目录在仅切换当前活跃会话（`activeId`）快速检查点路径下，临时目录字节核验完成后、重命名发布前遭遇进程强杀重启的原子恢复能力。
 * 调用链与依赖：由 `harmony/scripts/scale/stage-archive.mjs`（`switch-<name>` 作用域）连同 `NativeCatalogPayload` 暂停桩一并注入隔离测试包，由 `DenseAbility` 调用；下游依赖 `NativeChatStorage` 与 `NativeRestoreJournal`。
 * 核心约束：
 * 1. 仅允许在 `com.rankchord.nuwascale` 与 `scale-switch-*` 独立历史命名空间内运行（1,000 条超长标题会话使 `index.json` > 2 MiB）。
 * 2. `selection-hold` 在临时目录字节校验通过后挂起等待强杀；后续 `selection-retry` 与 `selection-verify` 必须确认无残留 `index.json.tmp`、全部 1,000 条快照完好且 `activeId` 严格原子切换。
 */
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { flushNativeChatStorage, NativeChatStorage } from '../native/NativeChatStorage';
import { NativeConversation, NativeConversationState } from '../native/NativeConversation';
import { historyFileExists } from '../native/NativeRestoreJournal';

const HISTORY = 'REPLACE_TEST_HISTORY';

function expect(valid: boolean, text: string): void {
  if (!valid) throw new Error(text);
}

function testTitle(i: number): string {
  return '青石街'.repeat(270) + '🧭' + i;
}

/** 按 `selection-hold` / `selection-retry` / `selection-verify` 阶段执行大目录选中项原子切换与断电恢复校验。 */
export async function probeSelection(context: common.UIAbilityContext, storage: NativeChatStorage,
  initial: NativeConversationState, mode: string, count: number, sample: (i: number) => NativeConversation,
  report: (line: string) => void): Promise<void> {
  expect(context.abilityInfo.bundleName === 'com.rankchord.nuwascale' &&
    /^scale-switch-[a-z0-9]{1,16}-history$/.test(HISTORY) && count === 1000, 'Wrong test scope');
  const dir = context.filesDir + '/' + HISTORY;
  const file = dir + '/index.json';
  let state = initial;
  if (mode === 'selection-hold') {
    expect(initial.activeId === null && initial.sessions.length === 0 && !await historyFileExists(file),
      'Use an empty selection fixture');
    for (let i = 0; i < count; i++) {
      const row = sample(i);
      row.title = testTitle(i);
      state.sessions.push(row);
    }
    state.activeId = 'd-0';
    await storage.saveConversations(context, state);
    state = await storage.loadConversations(context, true);
  }
  await flushNativeChatStorage();
  const old = mode === 'selection-verify' ? 'd-999' : 'd-0';
  const next = old === 'd-0' ? 'd-999' : 'd-0';
  expect(state.sessions.length === count && state.activeId === old && (await fileIo.stat(file)).size > 2 * 1024 * 1024 &&
    (await fileIo.listFile(dir)).length === count + 1 && !await historyFileExists(file + '.tmp'), 'Bad checkpoint');
  const proof = storage.searchCatalog(context);
  for (let i = 0; i < count; i++) {
    const id = 'd-' + i;
    const info = state.sessions[i];
    expect(info.id === id && info.unloaded === true && info.title === testTitle(i), 'Bad metadata ' + i);
    const body = await storage.loadConversation(context, id, true);
    const fixture = sample(i);
    expect(body.messages.length === 2 && body.title === info.title &&
      body.messages[0].content === fixture.messages[0].content && body.messages[1].content === fixture.messages[1].content,
      'Bad messages ' + i);
  }
  report('selection-loaded active=' + old + ' verified=' + count + ' messages=' + count * 2);
  AppStorage.setOrCreate<boolean>('nuwa_pause_selection', mode === 'selection-hold');
  await storage.saveConversations(context, { sessions: state.sessions, activeId: next }, []);
  expect(mode !== 'selection-hold' && !!proof && proof.current() &&
    !await historyFileExists(file + '.tmp'), 'Selection not validated');
  const final = await storage.loadConversations(context, true);
  expect(final.activeId === next && final.sessions.length === count, 'Wrong published selection');
  report('selection-committed active=' + next + ' rows=' + count);
}
