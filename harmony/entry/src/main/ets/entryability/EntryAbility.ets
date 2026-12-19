/**
 * 模块职责：HarmonyOS 主入口 `UIAbility`（`EntryAbility`），负责主窗口加载 `pages/NativeChat`、系统字号缩放同步、跨端流转（Continuation）接续、系统分享 Want 接收、内存告警转发以及退后台/销毁时的持久化兜底刷盘。
 * 调用链与依赖：
 * - 上游：由 HarmonyOS AbilityKit 系统框架按 Stage 模型生命周期回调驱动；
 * - 下游：加载 `pages/NativeChat`，并桥接 `NativeChatStorage`、`NativeDraftStorage`、`NativeContinuity`、`NativeDevicePerf` 与 `NativeHarmonyShare`，通过 `AppStorage` 向全局 UI 发布窗口 ID 与字号倍率。
 * 核心约束：
 * 1. 系统字号缩放倍率必须钳制在 `[0.80, 1.45]` 区间写入 `AppStorage`，防止极端系统字号破坏聊天布局；
 * 2. `onBackground` 通过 `backgroundTaskManager.requestSuspendDelay` 申请短时任务保障 SQLite/文件持久化刷盘，必须在超时回调或 `finally` 中幂等取消 `delayId`，且对受限宿主降级为尽力刷盘；
 * 3. `onDestroy` 采用 2000ms 超时竞速（`Promise.race`）包裹全量持久化与草稿刷盘，防止阻塞进程退出超时。
 */
import { AbilityConstant, Configuration, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { flushAllNativePersistence } from '../native/NativeChatStorage';
import { flushNativeDraftStorage } from '../native/NativeDraftStorage';
import { prepareNativeContinuation, restoreNativeContinuationFromWant } from '../native/NativeContinuity';
import { notifyHarmonyMemoryLevel } from '../native/NativeDevicePerf';
import { parseIncomingShareWant, publishIncomingSharePayload } from '../native/NativeHarmonyShare';

/** `AppStorage` 中保存当前主窗口数值 ID 的全局键名，供拖拽、键盘避让与窗口尺寸监听读取。 */
export const NUWA_MAIN_WINDOW_ID_KEY: string = 'nuwa_main_window_id';
/** `AppStorage` 中保存钳制后系统字号缩放倍率的全局键名。 */
export const NUWA_SYSTEM_FONT_SCALE_KEY: string = 'nuwa_system_font_scale';

/**
 * Nuwa HarmonyOS 客户端主入口 UIAbility，统筹窗口生命周期、跨设备接续、分享接入与状态落盘。
 */
export default class EntryAbility extends UIAbility {
  /**
   * 校验并将系统字号缩放比例钳制在 `[0.80, 1.45]` 范围内后写入 `AppStorage`。
   * @param scale 系统配置上报的原始 `fontSizeScale`，非法或未定义时回退为 `1.0`。
   */
  private publishSystemFontScale(scale: number | undefined): void {
    const raw = typeof scale === 'number' && Number.isFinite(scale) && scale > 0 ? scale : 1.0;
    const clamped = Math.max(0.80, Math.min(1.45, raw));
    AppStorage.setOrCreate<number>(NUWA_SYSTEM_FONT_SCALE_KEY, clamped);
  }

  /**
   * 分发冷启动或热重入 `Want`：若为跨端流转（`CONTINUATION`）则恢复接续快照，否则尝试解析外部系统分享载荷并发布到会话层。
   */
  private handleWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    if (launchParam.launchReason === AbilityConstant.LaunchReason.CONTINUATION) {
      void restoreNativeContinuationFromWant(this.context, want);
      return;
    }
    void parseIncomingShareWant(want, this.context.abilityInfo.bundleName).then((payload) => {
      if (payload) publishIncomingSharePayload(payload);
    }).catch(() => {});
  }

  /**
   * 提取主窗口 ID 写入 `AppStorage` 并挂载主聊天路由页面 `pages/NativeChat`。
   */
  private loadMainStage(windowStage: window.WindowStage): void {
    windowStage.getMainWindow().then((mainWindow: window.Window): void => {
      try {
        const props = mainWindow.getWindowProperties();
        if (props?.id > 0) {
          AppStorage.setOrCreate<number>(NUWA_MAIN_WINDOW_ID_KEY, props.id);
        }
      } catch {
        // Ignore window property errors on restricted hosts.
      }
    }).catch(() => {});

    windowStage.loadContent('pages/NativeChat', (err) => {
      if (err.code) {
        return;
      }
    });
  }

  /** Ability 冷启动回调：同步初始系统字号缩放并处理启动 `Want`。 */
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.publishSystemFontScale(this.context.config?.fontSizeScale);
    this.handleWant(want, launchParam);
  }

  /** 系统环境配置变更回调：实时响应系统字体大小倍率调整。 */
  onConfigurationUpdate(newConfig: Configuration): void {
    if (newConfig.fontSizeScale !== undefined) {
      this.publishSystemFontScale(newConfig.fontSizeScale);
    }
  }

  /** 单例 Ability 已运行时收到新 `Want`（如再次系统分享或流转唤醒）时的回调。 */
  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.handleWant(want, launchParam);
  }

  /** 窗口舞台首次创建时挂载主聊天界面。 */
  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.loadMainStage(windowStage);
  }

  /** 跨端流转或状态恢复重建窗口舞台时挂载主聊天界面。 */
  onWindowStageRestore(windowStage: window.WindowStage): void {
    this.loadMainStage(windowStage);
  }

  /** 跨端流转源端打包回调：序列化当前会话与草稿状态写入 `wantParam`。 */
  async onContinue(wantParam: Record<string, Object>): Promise<AbilityConstant.OnContinueResult> {
    return prepareNativeContinuation(this.context, wantParam);
  }

  /** 系统内存压力等级回调：通知 `NativeDevicePerf` 收缩缓存（如图片/AST 缓存）。 */
  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    notifyHarmonyMemoryLevel(level);
  }

  /**
   * 应用切入后台回调：申请系统短时挂起延迟任务（`NuwaPersistenceFlush`），并行刷写聊天持久化与输入草稿。
   */
  onBackground(): void {
    let delayId = -1;
    try {
      const info: backgroundTaskManager.DelaySuspendInfo = backgroundTaskManager.requestSuspendDelay(
        'NuwaPersistenceFlush',
        (): void => {
          if (delayId >= 0) {
            const id = delayId;
            delayId = -1;
            try { backgroundTaskManager.cancelSuspendDelay(id); } catch {}
          }
        }
      );
      delayId = info.requestId;
    } catch {
      // Proceed with best-effort flush even if transient task is unavailable.
    }
    void Promise.allSettled([flushAllNativePersistence(), flushNativeDraftStorage()]).finally((): void => {
      if (delayId >= 0) {
        const id = delayId;
        delayId = -1;
        try { backgroundTaskManager.cancelSuspendDelay(id); } catch {}
      }
    });
  }

  /**
   * Ability 销毁前兜底刷盘：最多等待 2000ms 完成会话数据库与草稿落盘。
   */
  async onDestroy(): Promise<void> {
    const flush = Promise.allSettled([flushAllNativePersistence(), flushNativeDraftStorage()]);
    const timeout = new Promise<void>((resolve: () => void): void => {
      setTimeout((): void => { resolve(); }, 2000);
    });
    await Promise.race([flush, timeout]);
  }
}
