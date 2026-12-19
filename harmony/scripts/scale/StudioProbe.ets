/**
 * 模块职责：在已建好 30 万会话高密度历史库的隔离模拟器测试包中，生成包含 240 个角色、180 个创作项目与 27 万条会话绑定关系（含 13.5 万章超长主项目 `p0`）的工作室基准快照夹具。
 * 调用链与依赖：由 `harmony/scripts/scale/stage-studio.mjs` 拷贝入暂存工程并注入 `EntryAbility` 与 `NativeChat`；下游调用 `NativeCharacterStudio`、`NativeCharacterStudioStorage` 与 `NativeDevicePerf`。
 * 核心约束：
 * 1. 写入前强制核验包名为 `com.rankchord.nuwascale`、30 万历史目录 `index.json` 已存在（>= 40 MiB）且目标工作室快照文件尚不存在，拒绝覆盖既有夹具。
 * 2. 构造 27 万绑定循环中每 2048 条主动 `yieldNativeTurn()` 让出事件循环，保持主线程响应。
 */
import { BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog, hidebug } from '@kit.PerformanceAnalysisKit';
import { createEmptyStudioSnapshot } from '../native/NativeCharacterStudio';
import { NativeCharacterStudioStorage } from '../native/NativeCharacterStudioStorage';
import { yieldNativeTurn } from '../native/NativeDevicePerf';

const COUNT = 300000;
const LINKS = 270000;
const ROLES = 240;
const GROUPS = 180;
const MAJOR = 135000;
const CREATED = 1734105600000;

/** 按会话序号返回工作室基准夹具分配的目标创作项目 ID（前 135,000 章归入超大主项目 `p0`）。 */
export function studioFixtureProject(index: number): string {
  if (index < MAJOR) return 'p0';
  return 'p' + (1 + (index - MAJOR - ROLES) % (GROUPS - 1)).toString();
}

/** 输出附带当前进程 PSS 内存与毫秒时间戳的 `NuwaDense` 工作室基准打点日志。 */
export function traceStudio(message: string): void {
  hilog.info(0x0000, 'NuwaDense', '%{public}s', message + ' pssKiB=' + hidebug.getPss().toString() +
    ' at=' + Date.now().toString());
}

/** 初始化并持久化 240 角色、180 项目与 27 万绑定的合成工作室基准快照。 */
export async function seedStudioFixture(context: common.UIAbilityContext, count: number): Promise<void> {
  const root = context.filesDir;
  if (context.abilityInfo.bundleName !== 'com.rankchord.nuwascale' || count !== COUNT ||
    fileIo.statSync(root + '/nuwa-dense-history/index.json').size < 40 * 1024 * 1024) {
    throw new Error('Expected an existing isolated 300000-session fixture');
  }
  const path = root + '/scale-studio-membership/studio-state.json';
  let exists = false;
  try {
    fileIo.statSync(path);
    exists = true;
  } catch (error) {
    if ((error as BusinessError).code !== 13900002) throw error as Error;
  }
  if (exists) throw new Error('Do not replace a previous studio fixture');
  const store = new NativeCharacterStudioStorage();
  const previous = await store.load(context);
  if (previous.bindings.length || previous.characters.length || previous.creationGroups.length) {
    throw new Error('Expected a new isolated studio snapshot');
  }
  const snapshot = createEmptyStudioSnapshot();
  for (let i = 0; i < ROLES; i++) {
    snapshot.characters.push({
      id: 'c' + i, name: '角色' + i, aliases: [], avatarPreset: 'ink_sword', personality: '',
      persona: '观察员', openingGreeting: '', memories: [], createdAt: CREATED + i, updatedAt: CREATED + i,
    });
  }
  for (let i = 0; i < GROUPS; i++) {
    snapshot.creationGroups.push({
      id: 'p' + i, name: '分卷' + i, description: '', characterIds: [],
      createdAt: CREATED + i, updatedAt: CREATED + i,
    });
  }
  for (let i = 0; i < LINKS; i++) {
    if (i >= MAJOR && i < MAJOR + ROLES) {
      snapshot.bindings.push({
        sessionId: 'd-' + i, characterId: 'c' + (i - MAJOR), mode: 'character_chat', createdAt: CREATED + i,
      });
    } else {
      snapshot.bindings.push({
        sessionId: 'd-' + i, groupId: studioFixtureProject(i), mode: 'creation_session', createdAt: CREATED + i,
      });
    }
    if (i % 2048 === 2047) await yieldNativeTurn();
  }
  const before = Date.now();
  await store.save(context, snapshot);
  traceStudio('studio saved=' + snapshot.bindings.length + ' bytes=' + fileIo.statSync(path).size +
    ' ms=' + (Date.now() - before));
  traceStudio('complete mode=studio-seed sessions=300000 messages=600000 links=270000');
}
