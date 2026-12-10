import { AbilityConstant, Configuration, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { prepareNativeContinuation, restoreNativeContinuationFromWant } from '../native/NativeContinuity';
import { notifyHarmonyMemoryLevel } from '../native/NativeDevicePerf';
import { parseIncomingShareWant, publishIncomingSharePayload } from '../native/NativeHarmonyShare';

export const NUWA_MAIN_WINDOW_ID_KEY: string = 'nuwa_main_window_id';
export const NUWA_SYSTEM_FONT_SCALE_KEY: string = 'nuwa_system_font_scale';

export default class EntryAbility extends UIAbility {
  private publishSystemFontScale(scale: number | undefined): void {
    const raw = typeof scale === 'number' && Number.isFinite(scale) && scale > 0 ? scale : 1.0;
    const clamped = Math.max(0.80, Math.min(1.45, raw));
    AppStorage.setOrCreate<number>(NUWA_SYSTEM_FONT_SCALE_KEY, clamped);
  }
  private handleWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    if (launchParam.launchReason === AbilityConstant.LaunchReason.CONTINUATION) {
      void restoreNativeContinuationFromWant(this.context, want);
      return;
    }
    void parseIncomingShareWant(want).then((payload) => {
      if (payload) publishIncomingSharePayload(payload);
    }).catch(() => {});
  }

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

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.publishSystemFontScale(this.context.config?.fontSizeScale);
    this.handleWant(want, launchParam);
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    if (newConfig.fontSizeScale !== undefined) {
      this.publishSystemFontScale(newConfig.fontSizeScale);
    }
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.handleWant(want, launchParam);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.loadMainStage(windowStage);
  }

  onWindowStageRestore(windowStage: window.WindowStage): void {
    this.loadMainStage(windowStage);
  }

  async onContinue(wantParam: Record<string, Object>): Promise<AbilityConstant.OnContinueResult> {
    return prepareNativeContinuation(this.context, wantParam);
  }

  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    notifyHarmonyMemoryLevel(level);
  }
}
