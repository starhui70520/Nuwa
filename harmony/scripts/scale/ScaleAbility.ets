/**
 * 模块职责：标准长对话规模基准测试（20 ~ 3,000 会话 x 100 条消息，以及 10 万/30 万纯目录元数据 `listing` 模式）的隔离 `EntryAbility`，对标 Android `SearchIndexStressEmulatorTest`。
 * 调用链与依赖：由 `harmony/scripts/scale/stage.mjs` 拷贝为仓库外无签名隔离包 `com.rankchord.nuwascale` 的 `EntryAbility.ets`，由 `run.mjs` 启动；下游调用 `NativeChatStorage`、`NativeSearchIndexStore`、`NativeHistorySearch`、`NativeSidebarDirectory` 与 `NativeSidebarHistory`。
 * 核心约束：
 * 1. 仅允许在 `com.rankchord.nuwascale` 隔离包名下运行；造数时将稀有信标（Emoji、全角字母、跨距词、中缀英文数字）埋入最旧会话（`sample-0` / `sample-1`），检验海量近似干扰项之后的精确召回与懒加载水合。
 * 2. 全程以 50ms 定时器监测主线程最大单步停顿（`maxTickGapMs`）与进程 PSS 内存，确保大目录分组、搜索与中途取消不阻塞 UI 线程。
 */
import { common, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { hidebug } from '@kit.PerformanceAnalysisKit';
import { NativeChatStorage } from '../native/NativeChatStorage';
import { NativeConversation, NativeConversationGroup, NativeConversationMessage, NativeConversationState, groupConversations,
  unloadedConversation, visibleMessages } from '../native/NativeConversation';
import { groupLargeSidebar } from '../native/NativeSidebarDirectory';
import { NativeSearchIndexStore } from '../native/NativeSearchIndex';
import { hydrateSearchPage, searchHistory } from '../native/NativeHistorySearch';
import type { NativeSearchHit } from '../native/NativeSearchText';
import { isHarmonyLowPerfDevice } from '../native/NativeDevicePerf';
import { createSidebarRows, createSidebarSections, filterLargeSidebar, SIDEBAR_HISTORY_PAGE_SIZE } from '../native/NativeSidebarHistory';

const SHAPE = 100;
const BASE = 1730000000000;
const TAG = 'NuwaScale';
const TEST_ID = 'com.rankchord.nuwascale';
export const NUWA_MAIN_WINDOW_ID_KEY: string = 'nuwa_main_window_id';
export const NUWA_SYSTEM_FONT_SCALE_KEY: string = 'nuwa_system_font_scale';

function log(message: string): void {
  hilog.info(0x0000, TAG, '%{public}s', message);
}

function waitForUI(): Promise<void> {
  return new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 1); });
}

function requireValue(condition: boolean, reason: string): void {
  if (!condition) throw new Error(reason);
}

/** 构造第 `index` 个含 100 条交替问答消息及特定全文检索信标的测试会话。 */
function sessionAt(index: number): NativeConversation {
  const id = 'sample-' + index;
  const stamp = BASE + index * 1000;
  const messages: NativeConversationMessage[] = [];
  for (let i = 0; i < SHAPE; i++) {
    const round = Math.floor(i / 2) + 1;
    let body = '写第' + round + '章';
    if ((i % 2) === 1) {
      body = '第' + round + '章正文，风吹过青石街道，人物继续推进主线剧情。林黛，隔了很远才出现黛玉。';
      if (i === 3) body += ' DeepSeekTrace' + index + 'X 流星';
      if (i === 1 && index === 0) body += ' 大观园里林黛玉葬花，稀有信标 🧭 ＡＢＣ。';
      if (i === 1 && index === 1) body += ' 输入核对alpha39beta测试 保留独立格式';
    }
    const message: NativeConversationMessage = {
      id: id + '-' + i,
      parentId: i === 0 ? null : id + '-' + (i - 1),
      createdAt: stamp + i,
      role: i % 2 === 0 ? 'user' : 'assistant',
      content: body,
      reasoning: '',
    };
    if (i + 1 < SHAPE) message.selectedChildId = id + '-' + (i + 1);
    messages.push(message);
  }
  return {
    id: id,
    title: '写作记录 第' + index + '册',
    createdAt: stamp, updatedAt: stamp + SHAPE, messages: messages, rootMessageId: id + '-0',
  };
}

/** 统计测试期间底层会话快照加载次数的存储子类。 */
class ProbeStorage extends NativeChatStorage {
  reads: number = 0;

  loadConversation(context: common.UIAbilityContext, id: string,
    cached: boolean = false, retainImages: boolean = !cached): Promise<NativeConversation> {
    this.reads++;
    return super.loadConversation(context, id, cached, retainImages);
  }
}

/** 驱动长会话造数、增量建索引、分页打开延迟采样、十类边界检索词校验及纯元数据大目录测试的核心探针类。 */
class Probe {
  private readonly storage: ProbeStorage = new ProbeStorage();
  private readonly index: NativeSearchIndexStore = new NativeSearchIndexStore();
  private heartbeat: number = -1;
  private lastBeat: number = 0;
  private worstGap: number = 0;
  private failures: number = 0;

  private beat(): void {
    const now = Date.now();
    this.worstGap = Math.max(this.worstGap, now - this.lastBeat);
    this.lastBeat = now;
  }

  private progress(label: string): void {
    this.beat();
    const gap = this.worstGap;
    this.worstGap = 0;
    log(label + ' maxTickGapMs=' + gap + ' pssKiB=' + hidebug.getPss().toString());
  }

  private async seed(context: common.UIAbilityContext, state: NativeConversationState, total: number): Promise<void> {
    const start = Date.now();
    const offset = state.sessions.length;
    while (state.sessions.length < total) {
      const first = state.sessions.length;
      const target = Math.min(total, first + 100);
      for (let i = first; i < target; i++) {
        state.sessions.push(sessionAt(i));
        if (i % 20 === 0) await waitForUI();
      }
      state.activeId = state.sessions[state.sessions.length - 1].id;
      await this.storage.saveConversations(context, state);
      for (let i = first; i < target; i++) state.sessions[i] = unloadedConversation(state.sessions[i]);
      if (target % 500 === 0 || target === total) this.progress('saved sessions=' + target);
    }
    this.progress('seed addedSessions=' + (total - offset) + ' ms=' + (Date.now() - start));
  }

  private async indexAll(context: common.UIAbilityContext, state: NativeConversationState): Promise<void> {
    const start = Date.now();
    const existing = await this.index.getIndexedRevisions(context);
    let added = 0;
    for (let i = 0; i < state.sessions.length; i++) {
      const s = state.sessions[i];
      if (existing.get(s.id) === this.storage.snapshotDigest(context, s.id)) continue;
      const full = await this.storage.loadConversation(context, s.id, true);
      await this.index.indexSessionIncremental(context, full, this.storage.committedDigest(full));
      added++;
      if (added === 1) {
        const check = await this.index.getIndexedRevisions(context);
        requireValue(check.get(s.id) === this.storage.snapshotDigest(context, s.id), 'Index unavailable or failed to persist first session');
      }
      if (added % 200 === 0) this.progress('indexing sessions=' + added + ' ms=' + (Date.now() - start));
      if (added % 5 === 0) await waitForUI();
    }
    const after = await this.index.getIndexedRevisions(context);
    requireValue(state.sessions.every((s: NativeConversation): boolean => after.get(s.id) === this.storage.snapshotDigest(context, s.id)),
      'Mismatched index generation');
    this.progress('indexed sessions=' + after.size + ' added=' + added + ' ms=' + (Date.now() - start));
  }

  private async checkLoad(context: common.UIAbilityContext, state: NativeConversationState): Promise<void> {
    const start = Date.now();
    const count = state.sessions.length;
    const groups = groupConversations(state.sessions);
    const rows = createSidebarRows(groups, SIDEBAR_HISTORY_PAGE_SIZE);
    const sections = createSidebarSections(rows);
    const first = sections[0].rows[0].session?.id;
    requireValue(first === 'sample-' + (count - 1), 'Invalid first result');
    const elapsed = Date.now() - start;
    const all = createSidebarRows(groups, count);
    const ids = new Set<string>();
    for (let i = 0; i < all.length; i++) {
      const row = all[i].session;
      if (row) {
        requireValue(row.id === 'sample-' + (count - ids.size - 1), 'Unexpected page order');
        ids.add(row.id);
      }
    }
    requireValue(ids.size === count, 'Missing session rows');
    this.progress('page firstMs=' + elapsed + ' allMs=' + (Date.now() - start) + ' unique=' + ids.size);
    const latencies: number[] = [];
    for (let i = 0; i < 33; i++) {
      const index = i < 3 ? [0, Math.floor(count / 2), count - 1][i] : (i * 131) % count;
      const t = Date.now();
      const full = await this.storage.loadConversation(context, 'sample-' + index, true, true);
      const messages = visibleMessages(full);
      latencies.push(Date.now() - t);
      requireValue(messages.length === SHAPE && messages[SHAPE - 1].id === full.id + '-' + (SHAPE - 1),
        'Snapshot missing messages');
    }
    const cold = latencies[0];
    latencies.sort((a: number, b: number): number => a - b);
    this.progress('open reads=' + latencies.length + ' firstMs=' + cold + ' p50Ms=' + latencies[16] +
      ' p95Ms=' + latencies[31] + ' maxMs=' + latencies[32]);
  }

  private async checkQuery(context: common.UIAbilityContext, groups: NativeConversationGroup[],
    query: string, expected: number, expectedId: string = ''): Promise<void> {
    const started = Date.now();
    let firstMs = -1;
    this.storage.reads = 0;
    const hits = await searchHistory(context, this.storage, this.index, groups, query,
      SIDEBAR_HISTORY_PAGE_SIZE, (): boolean => false, (): void => {
        if (firstMs < 0) firstMs = Date.now() - started;
      });
    const ms = Date.now() - started;
    if (firstMs < 0) firstMs = ms;
    const reads = this.storage.reads;
    let ok = hits.size === expected && (!expectedId || hits.has(expectedId));
    let verified = 0;
    const nextPage: string[] = [];
    hits.forEach((hit: NativeSearchHit, id: string): void => {
      if (hit.deferred) {
        if (nextPage.length < SIDEBAR_HISTORY_PAGE_SIZE) nextPage.push(id);
      } else {
        verified++;
        if (hit.highlightEnd <= hit.highlightStart) ok = false;
      }
      if (hit.sessionId !== id || !hit.messageId || hit.messageId.indexOf(id + '-') !== 0) ok = false;
    });
    if (verified < Math.min(expected, SIDEBAR_HISTORY_PAGE_SIZE)) ok = false;
    if (nextPage.length > 0) {
      const pageStart = Date.now();
      await hydrateSearchPage(context, this.storage, query, hits, nextPage, (): boolean => false);
      const hydrated = nextPage.filter((id: string): boolean => (hits.get(id)?.highlightEnd ?? 0) > 0).length;
      if (hydrated !== nextPage.length) ok = false;
      this.progress('nextPage size=' + nextPage.length + ' verified=' + hydrated + ' ms=' + (Date.now() - pageStart));
    }
    if (!ok) this.failures++;
    this.progress('query=' + query.replace(/ /g, '_') + ' hits=' + hits.size + ' expected=' + expected +
      ' reads=' + reads + ' firstMs=' + firstMs + ' ms=' + ms + ' valid=' + ok);
  }

  private async checkSearch(context: common.UIAbilityContext, state: NativeConversationState): Promise<void> {
    const groups = groupConversations(state.sessions);
    const count = state.sessions.length;
    await this.checkQuery(context, groups, '稀有信标', 1, 'sample-0');
    await this.checkQuery(context, groups, '林黛玉', 1, 'sample-0');
    await this.checkQuery(context, groups, '青石街道', count);
    await this.checkQuery(context, groups, 'DeepSeekTrace' + (count - 1) + 'X', 1, 'sample-' + (count - 1));
    await this.checkQuery(context, groups, 'alpha39', 1, 'sample-1');
    await this.checkQuery(context, groups, '39beta', 1, 'sample-1');
    await this.checkQuery(context, groups, '测试 格式', 1, 'sample-1');
    await this.checkQuery(context, groups, 'abc', 1, 'sample-0');
    await this.checkQuery(context, groups, '🧭', 1, 'sample-0');
    await this.checkQuery(context, groups, '绝不应命中24680', 0);
    const started = Date.now();
    const cancelled = await searchHistory(context, this.storage, this.index, groups, '青石街道', 60,
      (): boolean => true);
    requireValue(cancelled.size === 0, 'Cancelled search returned results');
    this.progress('cancelled ms=' + (Date.now() - started));
  }

  private async checkDirectory(count: number): Promise<void> {
    // A separate high-cardinality metadata scenario. No bodies or files are fabricated in this mode.
    const items: NativeConversation[] = [];
    const start = Date.now();
    for (let i = 0; i < count; i++) {
      const stamp = BASE + i * 60000;
      items.push(unloadedConversation({
        id: 'row-' + i, title: i === 0 ? '唯一标题锚点' : '写作记录 ' + i, createdAt: stamp, updatedAt: stamp,
      }));
      if (i % 1000 === 999) await waitForUI();
    }
    this.progress('metadata rows=' + items.length + ' ms=' + (Date.now() - start));
    const groupStart = Date.now();
    const groups = await groupLargeSidebar(items, (): boolean => false);
    if (!groups) throw new Error('Directory unexpectedly cancelled');
    const groupedAt = Date.now();
    const first = createSidebarRows(groups, SIDEBAR_HISTORY_PAGE_SIZE);
    const firstAt = Date.now();
    const second = createSidebarRows(groups, SIDEBAR_HISTORY_PAGE_SIZE * 2);
    const ids = second.filter(row => row.session !== undefined).map(row => row.session?.id ?? '');
    requireValue(ids.length === 120 && first[1].session?.id === ids[0] &&
      ids.every((id: string, i: number): boolean => id === 'row-' + (count - i - 1)), 'Unstable metadata paging');
    this.progress('directory groups=' + groups.length + ' groupMs=' + (groupedAt - groupStart) +
      ' firstMs=' + (firstAt - groupedAt) + ' top=' + ids.length + ' valid=true');
    await waitForUI();
    const times: number[] = [];
    for (let i = 0; i < 5; i++) {
      const before = Date.now();
      const filtered = await filterLargeSidebar(groups, '唯一标题锚点', '', new Map<string, NativeSearchHit>(),
        (): boolean => false);
      if (!filtered) throw new Error('Title search unexpectedly cancelled');
      times.push(Date.now() - before);
      requireValue(filtered.length === 1 && filtered[0].sessions.length === 1 &&
        filtered[0].sessions[0].id === 'row-0', 'Tail title missing');
      await waitForUI();
    }
    times.sort((a: number, b: number): number => a - b);
    this.progress('tailTitle iterations=5 p50Ms=' + times[2] + ' maxMs=' + times[4] + ' valid=true');
    this.progress('complete sessions=' + count + ' messages=0 failures=0 ms=' + (Date.now() - start));
  }

  async run(context: common.UIAbilityContext, mode: string, count: number): Promise<void> {
    requireValue(context.abilityInfo.bundleName === TEST_ID, 'Wrong package');
    requireValue(['seed', 'resume', 'read', 'listing'].includes(mode), 'Unexpected benchmark request');
    const listing = mode === 'listing';
    requireValue(listing ? [100000, 300000].includes(count) : [20, 100, 1000, 3000].includes(count),
      'Unsupported dataset');
    this.lastBeat = Date.now();
    this.heartbeat = setInterval((): void => { this.beat(); }, 50);
    const start = Date.now();
    try {
      log('start mode=' + mode + ' sessions=' + count + ' low=' + isHarmonyLowPerfDevice() +
        ' memKiB=' + hidebug.getSystemMemInfo().totalMem.toString());
      if (listing) {
        await this.checkDirectory(count);
        return;
      }
      let state = await this.storage.loadConversations(context, true);
      this.progress('summaries sessions=' + state.sessions.length + ' ms=' + (Date.now() - start));
      if (mode === 'seed') {
        await this.seed(context, state, count);
        state = await this.storage.loadConversations(context, true);
      }
      requireValue(state.sessions.length === count, 'Unexpected dataset size');
      await this.checkLoad(context, state);
      if (mode !== 'read') await this.indexAll(context, state);
      await this.checkSearch(context, state);
      this.progress('complete sessions=' + count + ' messages=' + (count * SHAPE) +
        ' failures=' + this.failures + ' ms=' + (Date.now() - start));
    } finally {
      clearInterval(this.heartbeat);
    }
  }
}

/** 标准规模基准测试 Ability 入口，挂载 `pages/ScalePage` 后异步启动 `Probe`。 */
export default class EntryAbility extends UIAbility {
  private count: number = 20;
  private mode: string = 'read';

  onCreate(want: Want): void {
    this.mode = String(want.parameters?.['mode'] ?? 'read');
    this.count = Number(want.parameters?.['count'] ?? 20);
  }

  onWindowStageCreate(stage: window.WindowStage): void {
    stage.loadContent('pages/ScalePage', (err): void => {
      if (err.code) {
        log('failed stage code=' + err.code);
        return;
      }
      new Probe().run(this.context, this.mode, this.count).catch((err: Error): void => {
        log('failed message=' + err.message + ' stack=' + err.stack);
      });
    });
  }
}
