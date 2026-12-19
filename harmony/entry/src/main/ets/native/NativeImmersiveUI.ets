/**
 * 模块职责：集中定义 HarmonyOS 沉浸光感材质（ImmersiveMaterial / HDS 点光源毛玻璃）、响应式物理弹簧曲线、转场动效、按压缩放反馈与系统多级触觉振动（Haptics）。
 * 调用链与依赖：
 * - 上游被整个原生聊天 UI 组件树（导航胶囊、悬浮输入栏、弹窗、抽屉、语音及记忆面板等）引用；
 * - 下游依赖 `@kit.ArkUI`（`curves`、`uiMaterial`）、`@kit.UIDesignKit`（`hdsEffect`）、`@kit.SensorServiceKit`（`vibrator`）与 `NativeDevicePerf.ets`。
 * 核心约束：
 * 1. 多代系统与性能自适应降级：API 26+ 优先启用系统级 GPU `ImmersiveMaterial`；API 20-25 降级为高饱和毛玻璃 `backgroundEffect` + HDS 柔光点光源；`smooth` 流畅档位或低内存设备直接退化为零模糊纯色描边表面以保护帧率。
 * 2. 触觉安全兜底：振动调用优先探测预置触感特效（`isSupportEffectSync`），不支持时回退至毫秒定时短振，模拟器或无马达设备静默忽略异常。
 */
import { curves, uiMaterial } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { vibrator } from '@kit.SensorServiceKit';
import { hdsEffect } from '@kit.UIDesignKit';
import { getEffectiveHarmonyVisualTier, isHarmonyLowPerfDevice } from './NativeDevicePerf';

let cachedImmersiveSupport: boolean | undefined = undefined;
let cachedHdsSupport: boolean | undefined = undefined;
const IMMERSIVE_LOG_DOMAIN = 0x2090;
const IMMERSIVE_LOG_TAG = 'NuwaImmersiveUI';

/** 运行时探测当前系统是否支持 HarmonyOS API 26+ 原生沉浸光感（`ImmersiveMaterial`）材质。 */
export function isImmersiveMaterialAvailable(): boolean {
  if (cachedImmersiveSupport !== undefined) {
    return cachedImmersiveSupport;
  }
  try {
    if (deviceInfo.sdkApiVersion >= 26) {
      cachedImmersiveSupport = uiMaterial.isImmersiveMaterialSupported();
      const level = cachedImmersiveSupport ? uiMaterial.getGlobalMaterialLevel() : -1;
      const info = uiMaterial.getMaterialInfo();
      hilog.info(IMMERSIVE_LOG_DOMAIN, IMMERSIVE_LOG_TAG,
        'sdkApi=%{public}d supported=%{public}s level=%{public}d state=%{public}d type=%{public}d',
        deviceInfo.sdkApiVersion, String(cachedImmersiveSupport), level, info.state, info.type);
      return cachedImmersiveSupport;
    }
  } catch {
    // Fall back cleanly on older HarmonyOS versions or unsupported targets.
  }
  cachedImmersiveSupport = false;
  return false;
}

/** Runtime detection for HarmonyOS 6.0+ (API 20+) HDS point-light & press-glow visual effects. */
function isHdsPointLightAvailable(): boolean {
  if (getEffectiveHarmonyVisualTier() === 'smooth' || isHarmonyLowPerfDevice()) {
    return false;
  }
  if (cachedHdsSupport !== undefined) {
    return cachedHdsSupport;
  }
  try {
    cachedHdsSupport = deviceInfo.sdkApiVersion >= 20;
    return cachedHdsSupport;
  } catch {
    cachedHdsSupport = false;
    return false;
  }
}

function applyHdsGlassLight(instance: CommonAttribute, interactive: boolean): void {
  if (!isHdsPointLightAvailable()) {
    return;
  }
  try {
    const builder = new hdsEffect.HdsEffectBuilder().pointLight({
      sourceType: interactive ? hdsEffect.PointLightSourceType.SOFT : hdsEffect.PointLightSourceType.NONE,
      illuminatedType: interactive
        ? hdsEffect.PointLightIlluminatedType.BORDER_CONTENT
        : hdsEffect.PointLightIlluminatedType.BORDER,
    });
    if (interactive) {
      builder.pressShadow(hdsEffect.PressShadowType.BLEND_GRADIENT);
    }
    instance.visualEffect(builder.buildEffect());
  } catch {
    // Gracefully skip on HarmonyOS 5.x or devices without HDS lighting pipeline.
  }
}

/** 生成符合鸿蒙原生触摸释放手感的通用物理弹簧动画曲线。 */
export function nativeSpringCurve(response: number = 0.30, dampingFraction: number = 0.86): ICurve {
  return curves.responsiveSpringMotion(response, dampingFraction);
}

/** 专为侧边栏抽屉开合与跟手释放调优的平滑物理弹簧曲线。 */
export function nativeDrawerSpringCurve(): ICurve {
  return curves.responsiveSpringMotion(0.35, 0.90);
}

/** 专为底部半模态面板拖拽回弹与浮层面板调优的物理弹簧曲线。 */
export function nativeSheetSpringCurve(): ICurve {
  return curves.responsiveSpringMotion(0.32, 0.88);
}

/** 悬浮模态对话框与蒙层的弹簧缩放 + 透明度组合转场动效。 */
export function nativeDialogTransition(): TransitionEffect {
  return TransitionEffect.OPACITY
    .combine(TransitionEffect.scale({ x: 0.94, y: 0.94 }))
    .animation({ curve: nativeSpringCurve(0.28, 0.86) });
}

/** 可展开输入栏工具条与底部悬浮横幅的渐隐 + 底部滑入弹簧转场动效。 */
export function nativeFloatingBarTransition(): TransitionEffect {
  return TransitionEffect.OPACITY
    .combine(TransitionEffect.move(TransitionEdge.BOTTOM))
    .animation({ curve: nativeSpringCurve(0.28, 0.88) });
}

/** 右侧滑出抽屉面板（如联网引用信源面板）的边缘滑入弹簧转场动效。 */
export function nativeSideSheetTransition(): TransitionEffect {
  return TransitionEffect.OPACITY
    .combine(TransitionEffect.move(TransitionEdge.END))
    .animation({ curve: nativeSpringCurve(0.32, 0.90) });
}

/** 输入栏动态操作按钮（发送 / 停止 / 语音切换）与胶囊标签的弹性弹出转场动效。 */
export function nativeActionButtonTransition(): TransitionEffect {
  return TransitionEffect.OPACITY
    .combine(TransitionEffect.scale({ x: 0.62, y: 0.62 }))
    .animation({ curve: nativeSpringCurve(0.26, 0.78) });
}

/** 圆形/图标按钮的轻量按压缩放反馈配置（缩放至 0.90）。 */
export const NATIVE_ICON_CLICK_EFFECT: ClickEffect = {
  level: ClickEffectLevel.LIGHT,
  scale: 0.90,
};

/** 胶囊按钮与标签的轻量按压缩放反馈配置（缩放至 0.95）。 */
export const NATIVE_PILL_CLICK_EFFECT: ClickEffect = {
  level: ClickEffectLevel.LIGHT,
  scale: 0.95,
};

/** 列表卡片与大面积可点击区域的微幅按压缩放反馈配置（缩放至 0.97）。 */
export const NATIVE_CARD_CLICK_EFFECT: ClickEffect = {
  level: ClickEffectLevel.LIGHT,
  scale: 0.97,
};

/**
 * 导航标题栏（`BarStyle.STACK`）胶囊控件专用的沉浸光感属性修饰器。
 * 在 API 26+ 激活 RenderService 原生光学折射与高光边缘；在 API 12-25 自动降级为毛玻璃 + HDS 点光源；在 `smooth` 档位退化为纯色平面。
 */
export class ImmersiveGlassCapsuleModifier implements AttributeModifier<CommonAttribute> {
  private readonly interactive: boolean;

  constructor(interactive: boolean = true) {
    this.interactive = interactive;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    if (getEffectiveHarmonyVisualTier() === 'smooth') {
      instance
        .backgroundColor($r('app.color.native_chat_surface'))
        .border({ width: 0.75, color: $r('app.color.native_chat_stroke') });
      return;
    }
    if (isImmersiveMaterialAvailable()) {
      try {
        instance
          .backgroundColor(Color.Transparent)
          .systemMaterial(new uiMaterial.ImmersiveMaterial({
            style: uiMaterial.ImmersiveStyle.THIN,
            applyShadow: true,
            interactive: this.interactive,
            lightEffect: {},
          }));
        return;
      } catch {
        // Fall through to GPU frosted glass fallback.
      }
    }
    const lowPerf = isHarmonyLowPerfDevice();
    instance
      .backgroundColor(Color.Transparent)
      .backgroundEffect({
        radius: lowPerf ? 20 : 36,
        saturation: lowPerf ? 1.25 : 1.5,
        brightness: 1.08,
        color: $r('app.color.native_immersive_composer_tint'),
      })
      .border({ width: 0.75, color: $r('app.color.native_glass_rim') })
      .shadow({ radius: lowPerf ? 8 : 14, color: $r('app.color.native_glass_shadow'), offsetY: lowPerf ? 2 : 3 });
    applyHdsGlassLight(instance, this.interactive);
  }
}

/**
 * 悬浮聊天输入栏（Composer）晶莹毛玻璃底座属性修饰器（按设备性能档位自适应模糊半径与饱和度，并叠加顶部高光渐变与 HDS 交互光效）。
 */
export class ImmersiveComposerModifier implements AttributeModifier<CommonAttribute> {
  private readonly elevated: boolean;

  constructor(elevated: boolean = true) {
    this.elevated = elevated;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    if (getEffectiveHarmonyVisualTier() === 'smooth') {
      instance
        .backgroundColor($r('app.color.native_chat_surface'));
      return;
    }
    const lowPerf = isHarmonyLowPerfDevice();
    instance
      .backgroundColor(Color.Transparent)
      .backgroundEffect({
        radius: lowPerf ? (this.elevated ? 22 : 18) : (this.elevated ? 44 : 32),
        saturation: lowPerf ? 1.3 : 1.6,
        brightness: 1.1,
        color: $r('app.color.native_immersive_composer_tint'),
      })
      .linearGradient({
        direction: GradientDirection.Bottom,
        colors: [
          [$r('app.color.native_glass_sheen'), 0.0],
          ['#00FFFFFF', 0.35],
        ],
      });
    applyHdsGlassLight(instance, true);
  }
}

/**
 * 导航栏外部（如半模态面板返回/关闭圆形按钮）使用的悬浮玻璃控件属性修饰器。
 */
export class ImmersiveGlassControlModifier implements AttributeModifier<CommonAttribute> {
  applyNormalAttribute(instance: CommonAttribute): void {
    if (getEffectiveHarmonyVisualTier() === 'smooth') {
      instance
        .backgroundColor($r('app.color.native_chat_surface'))
        .border({ width: 0.75, color: $r('app.color.native_chat_stroke') });
      return;
    }
    const lowPerf = isHarmonyLowPerfDevice();
    instance
      .backgroundColor(Color.Transparent)
      .backgroundEffect({
        radius: lowPerf ? 16 : 24,
        saturation: lowPerf ? 1.2 : 1.35,
        brightness: 1.02,
        color: $r('app.color.native_chat_glass'),
      })
      .border({ width: 0.75, color: $r('app.color.native_glass_rim') })
      .shadow({ radius: lowPerf ? 6 : 10, offsetY: 2, color: $r('app.color.native_glass_shadow') });
    applyHdsGlassLight(instance, false);
  }
}

/**
 * 悬浮模态弹窗与操作菜单使用的厚毛玻璃表面属性修饰器。
 */
export class ImmersiveSurfaceModifier implements AttributeModifier<CommonAttribute> {
  applyNormalAttribute(instance: CommonAttribute): void {
    if (getEffectiveHarmonyVisualTier() === 'smooth') {
      instance
        .backgroundColor($r('app.color.native_chat_surface'))
        .border({ width: 0.85, color: $r('app.color.native_chat_stroke') });
      return;
    }
    const lowPerf = isHarmonyLowPerfDevice();
    instance
      .backgroundColor(Color.Transparent)
      .backgroundEffect({
        radius: lowPerf ? 24 : 48,
        saturation: lowPerf ? 1.25 : 1.5,
        brightness: 1.08,
        color: $r('app.color.native_immersive_composer_tint'),
      })
      .border({ width: 0.85, color: $r('app.color.native_glass_rim') })
      .shadow({ radius: lowPerf ? 12 : 24, offsetY: lowPerf ? 4 : 8, color: '#2E000000' });
    applyHdsGlassLight(instance, false);
  }
}

/** 原生触觉反馈语义强度枚举。 */
export type NativeHapticStyle = 'light' | 'medium' | 'selection' | 'success' | 'warning';

let nativeHapticEnabled: boolean = true;

/** 设置全局触觉振动反馈开关。 */
export function setNativeHapticEnabled(enabled: boolean): void {
  nativeHapticEnabled = enabled;
}

/** 查询全局触觉振动反馈当前是否启用。 */
export function isNativeHapticEnabled(): boolean {
  return nativeHapticEnabled;
}

function resolveHapticCandidates(style: NativeHapticStyle): string[] {
  switch (style) {
    case 'medium':
      return ['haptic.effect.hard', 'haptic.effect.soft'];
    case 'selection':
      return ['haptic.effect.sharp', 'haptic.clock.timer', 'haptic.effect.soft'];
    case 'success':
      return ['haptic.notice.success', 'haptic.effect.soft'];
    case 'warning':
      return ['haptic.notice.warning', 'haptic.effect.hard', 'haptic.effect.soft'];
    default:
      return ['haptic.effect.soft'];
  }
}

/** 触发与鸿蒙系统原生触控质感一致的细腻触觉振动反馈。 */
export function triggerNativeHaptic(style: NativeHapticStyle = 'light'): void {
  if (!nativeHapticEnabled) {
    return;
  }
  try {
    const candidates = resolveHapticCandidates(style);
    for (let i = 0; i < candidates.length; i++) {
      const effectId = candidates[i];
      if (vibrator.isSupportEffectSync(effectId)) {
        void vibrator.startVibration(
          { type: 'preset', effectId: effectId, count: 1 },
          { id: 0, usage: 'touch' }
        ).catch(() => {});
        return;
      }
    }
    const duration = style === 'warning' ? 18 : style === 'medium' ? 14 : style === 'success' ? 10 : 7;
    void vibrator.startVibration(
      { type: 'time', duration },
      { id: 0, usage: 'touch' }
    ).catch(() => {});
  } catch {
    // Ignore on simulators or devices without vibrator hardware.
  }
}
