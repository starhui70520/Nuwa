/**
 * 模块职责：高密度（1,000 ~ 300,000 会话 x 2 条短消息）隔离基准测试包 `com.rankchord.nuwascale` 的替换入口 `EntryAbility`，驱动百万级目录构建（`seed`）、RDB FTS4 全量回填（`index`）、分页搜索与跳转核验（`read`）以及离线本地模式真实 `NativeChat` 页面启动（`ui`）。
 * 调用链与依赖：由 `harmony/scripts/scale/stage-dense.mjs`（及派生的 `stage-archive.mjs`/`stage-interaction.mjs`/`stage-studio.mjs`）拷贝为隔离工程的 `EntryAbility.ets`，由宿主机 `run.mjs` 通过 `aa start` 传入参数驱动；下游调用 `NativeChatStorage`、`NativeSearchIndexStore`、`NativeHistorySearch`、`NativeSidebarDirectory` 与 `NativeSidebarHistory`。
 * 核心约束：
 * 1. 仅在 `bundleName === 'com.rankchord.nuwascale'` 下运行，无网络与账号权限；`ui` 模式预设 `http://127.0.0.1:1/v1` 本地无密钥配置以直接跳过引导页挂载真实 `NativeChat`。
 * 2. 运行期间挂载 50ms 心跳采样器持续监控事件循环最大阻塞间隔（`maxGapMs`）、进程 PSS 与 ArkTS VM 堆内存占用，并断言屏幕外懒加载页面零多余快照读取。
 */
import { AbilityConstant, common, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { preferences } from '@kit.ArkData';
import { hilog, hidebug } from '@kit.PerformanceAnalysisKit';
import { NativeChatStorage } from '../native/NativeChatStorage';
import { NativeConversation, NativeConversationGroup, NativeConversationState, selectConversation, unloadedConversation,
  upsertConversation, visibleMessages } from '../native/NativeConversation';
import { groupLargeSidebar } from '../native/NativeSidebarDirectory';
import { NativeSearchIndexStore } from '../native/NativeSearchIndex';
import { backfillSearchIndex, hydrateSearchPage, searchHistory } from '../native/NativeHistorySearch';
import type { NativeSearchHit } from '../native/NativeSearchText';
import { createSidebarRows, createSidebarSections, filterLargeSidebar, SIDEBAR_HISTORY_PAGE_SIZE } from '../native/NativeSidebarHistory';
import { isHarmonyLowPerfDevice, notifyHarmonyMemoryLevel, yieldNativeTurn } from '../native/NativeDevicePerf';

const TEST_ID = 'com.rankchord.nuwascale';
const PAGE = SIDEBAR_HISTORY_PAGE_SIZE;
export const NUWA_MAIN_WINDOW_ID_KEY: string = 'nuwa_main_window_id';
export const NUWA_SYSTEM_FONT_SCALE_KEY: string = 'nuwa_system_font_scale';

function log(message: string): void {
  hilog.info(0x0000, 'NuwaDense', '%{public}s', message);
}

function check(ok: boolean, reason: string): void {
  if (!ok) throw new Error(reason);
}

function sample(i: number): NativeConversation {
  const id = 'd-' + i;
  const created = 1730000000000 + i * 1000;
  const title = i === 0 ? '旧档案 TitlePin' : '短篇 第' + i + '册';
  const text = '风吹过青石街道。Jump' + i + 'x' + (i === 0 ? ' 旧档案 BodyPin 🧭' : '');
  return {
    id, title, createdAt: created, updatedAt: created + 1, rootMessageId: id + '-q',
    messages: [
      { id: id + '-q', parentId: null, selectedChildId: id + '-a', createdAt: created,
        role: 'user', content: '续写第' + i + '章', reasoning: '' },
      { id: id + '-a', parentId: id + '-q', createdAt: created + 1,
        role: 'assistant', content: text, reasoning: '', status: 'done' },
    ],
  };
}

/** 包装 `NativeChatStorage` 以统计单次查询或翻页期间实际触发的会话快照磁盘读取次数。 */
class ProbeStorage extends NativeChatStorage {
  reads: number = 0;

  loadConversation(context: common.UIAbilityContext, id: string,
    cached: boolean = false, retainImages: boolean = !cached): Promise<NativeConversation> {
    this.reads++;
    return super.loadConversation(context, id, cached, retainImages);
  }
}

/** 执行高密度短会话造数、全文索引构建及侧边栏分组/检索/跳转校验的核心探针执行器。 */
class DenseProbe {
  private storage: ProbeStorage = new ProbeStorage();
  private index: NativeSearchIndexStore = new NativeSearchIndexStore();
  private lastBeat: number = 0;
  private maxGap: number = 0;

  private tick(): void {
    const now = Date.now();
    this.maxGap = Math.max(this.maxGap, now - this.lastBeat);
    this.lastBeat = now;
  }

  private report(line: string): void {
    this.tick();
    const vm = hidebug.getAppVMMemoryInfo();
    log(line + ' maxGapMs=' + this.maxGap + ' pssKiB=' + hidebug.getPss().toString() +
      ' heapUsedKiB=' + vm.heapUsed.toString() + ' heapLimitKiB=' + hidebug.getAppMemoryLimit().vmHeapLimit.toString());
    this.maxGap = 0;
  }

  private async seed(context: common.UIAbilityContext, state: NativeConversationState, target: number): Promise<void> {
    const started = Date.now();
    const previous = state.sessions.length;
    check(previous <= target, 'Existing data exceeds target');
    for (let i = 0; i < previous; i++) {
      check(state.sessions[i].id === 'd-' + i && state.sessions[i].unloaded === true, 'Unexpected fixture data');
      if (i % 2048 === 2047) await yieldNativeTurn();
    }
    while (state.sessions.length < target) {
      const from = state.sessions.length;
      const end = Math.min(target, from + 10000);
      for (let i = from; i < end; i++) {
        state.sessions.push(sample(i));
        if (i % 512 === 511) await yieldNativeTurn();
      }
      state.activeId = 'd-' + (end - 1);
      const before = Date.now();
      await this.storage.saveConversations(context, state);
      for (let i = from; i < end; i++) {
        const item = state.sessions[i];
        check(this.storage.snapshotDigest(context, item.id) === this.storage.committedDigest(item) &&
          this.storage.committedDigest(item).length === 64, 'Published snapshot lost');
        state.sessions[i] = unloadedConversation(item);
        if (i % 512 === 511) await yieldNativeTurn();
      }
      this.report('written total=' + end + ' added=' + (end - from) + ' ms=' + (Date.now() - before));
    }
    this.report('seeded total=' + target + ' added=' + (target - previous) + ' ms=' + (Date.now() - started));
  }

  private async indexAll(context: common.UIAbilityContext, state: NativeConversationState): Promise<void> {
    const before = Date.now();
    let added = 0;
    const sessions = state.sessions;
    await backfillSearchIndex(context, this.storage, this.index, sessions, {
      cancelled: (): boolean => false,
      paused: (): boolean => false,
      delayMs: (): number => 1,
      progress: (count: number): void => {
        added = count;
        if (count === 20 || count === 100 || count % 1000 === 0) {
          this.report('indexing added=' + count + ' ms=' + (Date.now() - before));
        }
      },
    });
    const after = await this.index.getIndexedRevisions(context);
    for (let i = 0; i < sessions.length; i++) {
      const id = sessions[i].id;
      check(after.get(id) === this.storage.snapshotDigest(context, id), 'Mismatched search revision ' + id);
      if (i % 2048 === 2047) await yieldNativeTurn();
    }
    this.report('indexed total=' + after.size + ' added=' + added + ' ms=' + (Date.now() - before));
    check(after.size === sessions.length, 'Unexpected index cardinality');
  }

  private async jump(context: common.UIAbilityContext, state: NativeConversationState, id: string,
    messageId: string | null): Promise<number> {
    const started = Date.now();
    const selected = selectConversation(state, id);
    const body = await this.storage.loadConversation(context, id, true, true);
    const current = upsertConversation(selected, body);
    const opened = current.sessions.find((s: NativeConversation): boolean => s.id === current.activeId);
    if (!opened || opened.id !== id) throw new Error('Selected a different conversation');
    const messages = visibleMessages(opened);
    const item = Number(id.slice(2));
    check(messages.length === 2 && messages[0].content === '续写第' + item + '章' &&
      messages[1].content === sample(item).messages[1].content &&
      (!messageId || messages[1].id === messageId), 'Selected another conversation or branch');
    return Date.now() - started;
  }

  private async query(context: common.UIAbilityContext, state: NativeConversationState,
    groups: NativeConversationGroup[], query: string, expected: number, expectedId: string): Promise<void> {
    this.storage.reads = 0;
    const started = Date.now();
    let first = -1;
    const hits = await searchHistory(context, this.storage, this.index, groups, query, PAGE,
      (): boolean => false, (): void => {
        if (first < 0) first = Date.now() - started;
      });
    const elapsed = Date.now() - started;
    if (first < 0) first = elapsed;
    const reads = this.storage.reads;
    check(hits.size === expected && (!expectedId || hits.has(expectedId)), 'Unexpected search hits ' + query +
      ' got=' + hits.size + ' expected=' + expected);
    const filtered = await filterLargeSidebar(groups, query, '', hits, (): boolean => false);
    if (!filtered) throw new Error('Unexpected cancellation');
    const rows = createSidebarRows(filtered, PAGE * 2, hits);
    const sections = createSidebarSections(rows);
    const top = sections.length > 0 ? sections[0].rows[0]?.session : undefined;
    const pageMs = Date.now() - started;
    let jumpMs = -1;
    if (expected > 0) {
      if (!top?.searchHit || top.searchHit.deferred || top.searchHit.highlightEnd <= top.searchHit.highlightStart) {
        throw new Error('Invalid first preview');
      }
      check(top.id === expectedId, 'Wrong first result ordering');
      jumpMs = await this.jump(context, state, top.id, top.searchHit.messageId);
    } else {
      check(rows.length === 0, 'False positive in filtered list');
    }
    if (expected > PAGE) {
      let cursor = state.sessions.length;
      for (const group of filtered) {
        for (let i = 0; i < group.sessions.length; i++) {
          const id = 'd-' + (--cursor);
          check(group.sessions[i].id === id && hits.get(id)?.messageId === id + '-a',
            'Missing or displaced result ' + id);
          if (i % 2048 === 2047) await yieldNativeTurn();
        }
      }
      check(cursor === 0, 'Missing sessions in filtered list');
      const pageIds = rows.filter(row => !!row.session).slice(PAGE).map(row => row.session?.id ?? '');
      const second = Date.now();
      await hydrateSearchPage(context, this.storage, query, hits, pageIds, (): boolean => false);
      check(pageIds.length === PAGE && pageIds.every((id: string): boolean =>
        (hits.get(id)?.highlightEnd ?? 0) > 0), 'Second page has missing previews');
      this.report('page2 verified=' + pageIds.length + ' ms=' + (Date.now() - second));
    }
    const expectedReads = query === 'titlepin' ? 0 : Math.min(expected, PAGE);
    check(reads === expectedReads, 'Unexpected offscreen reads ' + reads);
    this.report('query=' + query + ' hits=' + hits.size + ' reads=' + reads + ' firstMs=' + first +
      ' previewMs=' + elapsed + ' pageMs=' + pageMs + ' jumpMs=' + jumpMs + ' valid=true');
    hits.clear();
  }

  private async read(context: common.UIAbilityContext, state: NativeConversationState): Promise<void> {
    const count = state.sessions.length;
    const started = Date.now();
    const groups = await groupLargeSidebar(state.sessions, (): boolean => false);
    if (!groups) throw new Error('Grouping cancelled');
    const rows = createSidebarRows(groups, PAGE);
    const sections = createSidebarSections(rows);
    const top = sections[0].rows[0].session?.id;
    check(top === 'd-' + (count - 1), 'Incorrect first page order');
    this.report('list size=' + rows.filter(row => !!row.session).length + ' ms=' + (Date.now() - started));
    const titleStart = Date.now();
    const titles = await filterLargeSidebar(groups, 'titlepin', '', new Map<string, NativeSearchHit>(),
      (): boolean => false);
    check(titles?.length === 1 && titles[0].sessions.length === 1 && titles[0].sessions[0].id === 'd-0',
      'Missing last title');
    this.report('title ms=' + (Date.now() - titleStart));
    for (const i of [0, Math.floor(count / 2), count - 1]) {
      const ms = await this.jump(context, state, 'd-' + i, 'd-' + i + '-a');
      this.report('open index=' + i + ' ms=' + ms);
      await yieldNativeTurn();
    }
    await this.query(context, state, groups, 'titlepin', 1, 'd-0');
    await this.query(context, state, groups, 'bodypin', 1, 'd-0');
    await this.query(context, state, groups, 'jump' + (count - 1) + 'x', 1, 'd-' + (count - 1));
    await this.query(context, state, groups, '未创建条目', 0, '');
    await this.query(context, state, groups, '青石街道', count, 'd-' + (count - 1));
  }

  async run(context: common.UIAbilityContext, mode: string, count: number): Promise<void> {
    check(context.abilityInfo.bundleName === TEST_ID, 'Invalid test package');
    check([1000, 30000, 100000, 300000].includes(count), 'Unsupported scale');
    this.lastBeat = Date.now();
    const timer = setInterval((): void => { this.tick(); }, 50);
    const started = Date.now();
    try {
      log('start mode=' + mode + ' sessions=' + count + ' low=' + isHarmonyLowPerfDevice());
      const state = await this.storage.loadConversations(context, true);
      this.report('summaries sessions=' + state.sessions.length + ' ms=' + (Date.now() - started));
      if (mode === 'seed') {
        await this.seed(context, state, count);
      } else {
        check(state.sessions.length === count, 'Existing fixture mismatch');
        if (mode === 'index') await this.indexAll(context, state);
        else if (mode === 'read') await this.read(context, state);
        else throw new Error('Unknown action');
      }
      this.report('complete mode=' + mode + ' sessions=' + count + ' messages=' + count * 2 +
        ' ms=' + (Date.now() - started));
    } finally {
      clearInterval(timer);
    }
  }
}

/** 隔离高密度基准测试 Ability 入口，根据 `Want` 参数路由至无头 `ScalePage` 探针或真实 `NativeChat` 界面。 */
export default class EntryAbility extends UIAbility {
  private count: number = 0;
  private mode: string = '';

  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    notifyHarmonyMemoryLevel(level);
  }

  onCreate(want: Want): void {
    const requested = String(want.parameters?.['mode'] ?? '');
    this.mode = requested.startsWith('dense-') ? requested.slice(6) : '';
    this.count = Number(want.parameters?.['count'] ?? 0);
  }

  private async openClient(stage: window.WindowStage): Promise<void> {
    // Use the client's built-in local OpenAI mode. The fixture has no network permission or API key.
    try {
      const prefs = await preferences.getPreferences(this.context, 'nuwa_native_settings');
      await prefs.put('baseUrl', 'http://127.0.0.1:1/v1');
      await prefs.put('protocol', 'openai');
      await prefs.put('model', 'nuwa-local-fixture');
      await prefs.put('locale', 'zh-CN');
      await prefs.put('migrationPromptHandled', true);
      await prefs.flush();
      const mainWindow = await stage.getMainWindow();
      await mainWindow.setWindowKeepScreenOn(true);
      AppStorage.setOrCreate<number>(NUWA_MAIN_WINDOW_ID_KEY, mainWindow.getWindowProperties().id);
      AppStorage.setOrCreate<number>(NUWA_SYSTEM_FONT_SCALE_KEY, 1);
      await stage.loadContent('pages/NativeChat');
    } catch {
      throw new Error('Native chat page did not open');
    }
    log('ui loaded');
  }

  onWindowStageCreate(stage: window.WindowStage): void {
    if (this.context.abilityInfo.bundleName !== TEST_ID) return;
    if (!['seed', 'index', 'read', 'ui'].includes(this.mode) || ![1000, 30000, 100000, 300000].includes(this.count)) {
      log('failed expected a dense benchmark request');
      return;
    }
    if (this.mode === 'ui') {
      void this.openClient(stage).catch((e: Error): void => { log('failed ui=' + e.message); });
      return;
    }
    stage.loadContent('pages/ScalePage', (err): void => {
      if (err.code) {
        log('failed stage code=' + err.code);
        return;
      }
      new DenseProbe().run(this.context, this.mode, this.count).catch((e: Error): void => {
        log('failed message=' + e.message + ' stack=' + e.stack);
      });
    });
  }
}
