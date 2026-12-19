/**
 * 模块职责：HarmonyOS 文本朗读（TTS）的系统播控中心会话（`AVSession`）与后台音频长时任务（`AUDIO_PLAYBACK`）协同托管器。
 * 调用链与依赖：
 * - 上游：由 `HarmonyTextToSpeech.ets` 在绑定 `UIAbilityContext` 进行消息朗读时启动、刷新实时字幕标题与停止释放；
 * - 下游：依赖 `@kit.AVSessionKit`、`@kit.BackgroundTasksKit`（`startBackgroundRunning` / `stopBackgroundRunning`）与 `@kit.AbilityKit`（`wantAgent`）。
 * 核心约束：
 * 1. 串行代数防竞态：所有 `AVSession` 创建、元数据更新与销毁均挂载在单条 `pending` Promise 链上串行执行，并通过递增 `generation` 拦截快速切句或立刻 `stop()` 时的过期异步步骤；
 * 2. 播控中心按钮激活与降级容错：必须同时注册 `play` / `pause` / `stop` 监听器以激活系统播控面板的组合播放/暂停按钮；若长时后台任务申请受限失败，静默降级保留前台朗读与媒体控制不中断。
 */
import { common, wantAgent } from '@kit.AbilityKit';
import { avSession } from '@kit.AVSessionKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';

const MAX_TITLE_LENGTH = 80;

/** 压缩空白并按 Unicode 码点安全截断朗读字幕至最多 80 个字符（供锁屏与播控卡片标题展示）。 */
function speechTitle(text: string, fallback: string): string {
  const title = text.replace(/\s+/g, ' ').trim() || fallback;
  const characters = Array.from(title);
  return characters.length <= MAX_TITLE_LENGTH ? title : characters.slice(0, MAX_TITLE_LENGTH - 1).join('').trim() + '…';
}

async function silently(action: () => Promise<void>): Promise<void> {
  try {
    await action();
  } catch {
    // The system can release media resources before the app clears its own state.
  }
}

/**
 * 语音朗读系统媒体会话与后台保活任务控制器。
 */
export class HarmonySpeechSession {
  private pending: Promise<void> = Promise.resolve();
  private generation = 0;
  private session?: avSession.AVSession;
  private backgroundContext?: common.UIAbilityContext;
  private title: string = '';

  /** 创建并激活 `NuwaReadAloud` 音频 `AVSession`，绑定锁屏暂停/停止回调并尽力开启后台音频保活。 */
  start(context: common.UIAbilityContext, id: string, line: string, artist: string, terminal: () => void): void {
    this.title = speechTitle(line, artist);
    const generation = ++this.generation;
    this.pending = this.pending.then(async (): Promise<void> => {
      await this.release();
      if (generation !== this.generation) return;
      try {
        const session = await avSession.createAVSession(context, 'NuwaReadAloud', 'audio');
        this.session = session;
        if (generation !== this.generation) return;
        const playing: avSession.AVPlaybackState = { state: avSession.PlaybackState.PLAYBACK_STATE_PLAY, speed: 1 };
        const stop = (): void => { if (generation === this.generation) terminal(); };
        // HarmonyOS enables its combined button when both handlers exist. Play is idempotent while speaking.
        session.on('play', (): void => {
          if (generation === this.generation) void silently((): Promise<void> => session.setAVPlaybackState(playing));
        });
        session.on('pause', stop);
        session.on('stop', stop);
        await session.setAVMetadata({ assetId: id, title: this.title, artist });
        if (generation !== this.generation) return;
        await session.setAVPlaybackState(playing);
        if (generation !== this.generation) return;
        await session.activate();
      } catch {
        await this.release();
        return;
      }
      if (generation !== this.generation) return;
      try {
        const launch = await wantAgent.getWantAgent({
          wants: [{ bundleName: context.abilityInfo.bundleName, abilityName: context.abilityInfo.name }],
          actionType: wantAgent.OperationType.START_ABILITY,
          requestCode: 0,
          wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
        });
        if (generation !== this.generation) return;
        const session = this.session;
        if (session) await silently((): Promise<void> => session.setLaunchAbility(launch));
        if (generation !== this.generation) return;
        await backgroundTaskManager.startBackgroundRunning(context, backgroundTaskManager.BackgroundMode.AUDIO_PLAYBACK, launch);
        this.backgroundContext = context;
      } catch {
        // Foreground read-aloud and its own media controls remain available without a continuous task.
      }
    });
  }

  /** 在朗读推进到新分句时异步更新系统播控面板展示的当前字幕标题（相同标题自动去重跳过）。 */
  updateTitle(id: string, line: string, artist: string): void {
    const title = speechTitle(line, artist);
    if (this.title === title) return;
    this.title = title;
    const generation = this.generation;
    this.pending = this.pending.then(async (): Promise<void> => {
      const session = this.session;
      if (generation === this.generation && this.title === title && session) {
        await silently((): Promise<void> => session.setAVMetadata({ assetId: id, title, artist }));
      }
    });
  }

  /** 递增代数使在途启动操作失效，并排队注销 `AVSession` 与后台长时任务。 */
  stop(): void {
    this.generation++;
    this.title = '';
    this.pending = this.pending.then((): Promise<void> => this.release());
  }

  private async release(): Promise<void> {
    const session = this.session;
    const context = this.backgroundContext;
    this.session = undefined;
    this.backgroundContext = undefined;
    if (session) {
      await silently((): Promise<void> => session.setAVPlaybackState({ state: avSession.PlaybackState.PLAYBACK_STATE_STOP, speed: 0 }));
      await silently((): Promise<void> => session.deactivate());
      await silently((): Promise<void> => session.destroy());
    }
    if (context) await silently((): Promise<void> => backgroundTaskManager.stopBackgroundRunning(context));
  }
}
