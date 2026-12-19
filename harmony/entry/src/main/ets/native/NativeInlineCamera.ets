/**
 * 模块职责：实现输入栏上方的内嵌实时取景相机卡片（`NativeInlineCameraCard`）及系统全屏相机选择器兜底入口（`pickSystemCameraPhotoUri`）。
 * 调用链与依赖：
 * - 上游由聊天主页输入栏拍照附件入口挂载或调用；
 * - 下游依赖 `@kit.CameraKit`（`camera`、`cameraPicker`）、`@kit.AbilityKit`（相机运行时权限申请与跳转系统设置）、`NativeCameraCapture.ets`（底层会话资源托管、JPEG 拷贝与降采样压缩落盘）及 `NativeImmersiveUI.ets`。
 * 核心约束：
 * 1. 硬件会话生命周期串行化：所有打开与释放相机操作统一经 `cameraTransition` Promise 链与单调递增 `lifecycleToken` 串行排队；页面不可见（`pageVisible === false`）、拍照预览已就绪或组件卸载时立即释放底层 `PhotoSession` 防占用摄像头。
 * 2. 临时文件零残留：无论是系统 `cameraPicker` 取消/抛错，还是内嵌连拍在动画切换前被页面销毁打断，均确保立即删除已创建的沙箱临时 JPEG 文件。
 */
import { abilityAccessCtrl, common, Want } from '@kit.AbilityKit';
import { display } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { camera, cameraPicker } from '@kit.CameraKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import {
  cleanupCapturedCameraPhoto, copyNativeCameraJpeg, NativeCameraResources, NativeCapturedCameraPhoto,
  saveAndDownscaleCapturedJpeg,
} from './NativeCameraCapture';
import { NATIVE_PILL_CLICK_EFFECT, NATIVE_ICON_CLICK_EFFECT, nativeSpringCurve, triggerNativeHaptic } from './NativeImmersiveUI';

export { cleanupCapturedCameraPhoto, NativeCapturedCameraPhoto };

const CAMERA_PERMISSION = 'ohos.permission.CAMERA';

/** 调起系统全屏相机选择器拍摄完成后返回的图片 URI 及待清理沙箱暂存路径。 */
export interface NativePickedSystemPhoto {
  uri: string;
  cleanupPath: string;
}

/**
 * 将居中裁切预览上的归一化触点映射为 CameraKit 对焦坐标。
 * rotation 为设备显示旋转（0/1/2/3 = 0°/90°/180°/270°）；前摄预览为镜像显示，先还原水平方向再参与旋转。
 */
export function mapNativeCameraFocusPoint(normalizedX: number, normalizedY: number,
  rotation: number, useFront: boolean): camera.Point {
  const u = Math.min(1, Math.max(0, normalizedX));
  const v = Math.min(1, Math.max(0, normalizedY));
  const x = useFront ? 1 - u : u;
  const normalizedRotation = ((Math.round(rotation) % 4) + 4) % 4;
  if (normalizedRotation === 1) return { x: x, y: v };
  if (normalizedRotation === 2) return { x: 1 - v, y: x };
  if (normalizedRotation === 3) return { x: 1 - x, y: 1 - v };
  return { x: v, y: 1 - x };
}

/**
 * 调起 HarmonyOS 系统全屏相机选择器（`cameraPicker.pick`）拍摄单张照片，用户取消时自动清理预创建的暂存文件并返回 `null`。
 */
export async function pickSystemCameraPhotoUri(
  context: common.UIAbilityContext,
  useFront: boolean = false
): Promise<NativePickedSystemPhoto | null> {
  const stagedPath = context.cacheDir + '/picker_' + Date.now().toString() + '.jpg';
  const stagedFile = await fileIo.open(
    stagedPath,
    fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC
  );
  await fileIo.close(stagedFile);
  const stagedUri = fileUri.getUriFromPath(stagedPath);

  const profile: cameraPicker.PickerProfile = {
    cameraPosition: useFront
      ? camera.CameraPosition.CAMERA_POSITION_FRONT
      : camera.CameraPosition.CAMERA_POSITION_BACK,
    saveUri: stagedUri,
  };
  try {
    const result: cameraPicker.PickerResult = await cameraPicker.pick(
      context,
      [cameraPicker.PickerMediaType.PHOTO],
      profile
    );
    if (result && result.resultCode === 0) {
      return {
        uri: result.resultUri || stagedUri,
        cleanupPath: stagedPath,
      };
    }
  } catch (err) {
    await fileIo.unlink(stagedPath).catch((): void => {});
    throw err as Error;
  }
  await fileIo.unlink(stagedPath).catch((): void => {});
  return null;
}

/**
 * 内嵌实时取景相机卡片组件：支持前后镜头切换、闪光灯三档切换、点击对焦、快门闪白反馈、拍后确认/重拍、下滑手势关闭及无权限/不支持时的系统相机降级。
 */
@Component
export struct NativeInlineCameraCard {
  @Prop locale: string = 'zh_CN';
  @Prop viewportHeight: number = 800;
  @Prop viewportWidth: number = 390;
  @Prop @Watch('onPageVisibleChanged') pageVisible: boolean = true;
  @Link capturedPhoto: NativeCapturedCameraPhoto | null;

  onUsePhoto: (photo: NativeCapturedCameraPhoto) => void = () => {};
  onClose: () => void = () => {};
  onOpenSystemCamera: (useFront: boolean) => void = () => {};

  @State private permissionState: 'checking' | 'authorized' | 'denied' | 'unavailable' = 'checking';
  @State private useFrontCamera: boolean = false;
  @State private hasMultipleCameras: boolean = false;
  @State private hasFlashHardware: boolean = false;
  @State private flashModeIndex: number = 0; // 0: off, 1: auto, 2: on
  @State private isCapturing: boolean = false;
  @State private shutterFlash: boolean = false;
  @State private dragOffsetY: number = 0;
  @State private cardWidthVp: number = 360;
  @State private previewAspectWH: number = 0.75; // portrait width / height ratio (e.g. 3 / 4)
  @State private focusPointX: number = -1;
  @State private focusPointY: number = -1;

  private readonly xComponentController: XComponentController = new XComponentController();
  private surfaceId: string = '';
  private activeCamera?: NativeCameraResources;
  private displayRotation: number = 0;
  private cameraTransition: Promise<void> = Promise.resolve();
  private mounted: boolean = false;
  private lifecycleToken: number = 0;
  private focusHideTimer: number = -1;

  aboutToAppear(): void {
    this.mounted = true;
    void this.requestPermissionAndStart();
  }

  aboutToDisappear(): void {
    this.mounted = false;
    if (this.focusHideTimer >= 0) {
      clearTimeout(this.focusHideTimer);
      this.focusHideTimer = -1;
    }
    void this.releaseCameraSession();
  }

  private onPageVisibleChanged(): void {
    if (!this.pageVisible) {
      void this.releaseCameraSession();
    } else if (this.permissionState === 'authorized' && this.surfaceId && this.capturedPhoto === null) {
      void this.startCameraSession();
    }
  }

  private isEnglish(): boolean {
    return this.locale.toLowerCase().startsWith('en');
  }

  private text(zh: string, en: string): string {
    return this.isEnglish() ? en : zh;
  }

  private hostContext(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private cardHeightVp(): number {
    const target = Math.round(this.viewportHeight * 0.43);
    return Math.min(376, Math.max(284, target));
  }

  private surfaceWidthVp(): number {
    const cardW = Math.max(240, this.cardWidthVp);
    const cardH = this.cardHeightVp();
    const cardAspect = cardW / cardH;
    if (this.previewAspectWH >= cardAspect) {
      return Math.ceil(cardH * this.previewAspectWH);
    }
    return cardW;
  }

  private surfaceHeightVp(): number {
    const cardW = Math.max(240, this.cardWidthVp);
    const cardH = this.cardHeightVp();
    const cardAspect = cardW / cardH;
    if (this.previewAspectWH >= cardAspect) {
      return cardH;
    }
    return Math.ceil(cardW / Math.max(0.25, this.previewAspectWH));
  }

  private async requestPermissionAndStart(): Promise<void> {
    if (!canIUse('SystemCapability.Multimedia.Camera.Core')) {
      this.permissionState = 'unavailable';
      return;
    }
    const context = this.hostContext();
    try {
      const result = await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(
        context,
        [CAMERA_PERMISSION]
      );
      if (!this.mounted) return;
      if (result.authResults.length > 0 &&
        result.authResults[0] === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        this.permissionState = 'authorized';
        if (this.surfaceId && !this.capturedPhoto) {
          await this.startCameraSession();
        }
      } else {
        this.permissionState = 'denied';
      }
    } catch {
      this.permissionState = 'denied';
    }
  }

  private selectCameraDevice(manager: camera.CameraManager, wantFront: boolean): camera.CameraDevice | undefined {
    const devices: Array<camera.CameraDevice> = manager.getSupportedCameras();
    if (!devices || devices.length === 0) {
      return undefined;
    }
    let hasBack = false;
    let hasFront = false;
    for (let i = 0; i < devices.length; i++) {
      if (devices[i].cameraPosition === camera.CameraPosition.CAMERA_POSITION_BACK) {
        hasBack = true;
      } else if (devices[i].cameraPosition === camera.CameraPosition.CAMERA_POSITION_FRONT) {
        hasFront = true;
      }
    }
    this.hasMultipleCameras = hasBack && hasFront;
    const targetPos = wantFront
      ? camera.CameraPosition.CAMERA_POSITION_FRONT
      : camera.CameraPosition.CAMERA_POSITION_BACK;
    for (let i = 0; i < devices.length; i++) {
      if (devices[i].cameraPosition === targetPos) {
        return devices[i];
      }
    }
    return devices[0];
  }

  private selectPreviewProfile(profiles: Array<camera.Profile>): camera.Profile | undefined {
    if (!profiles || profiles.length === 0) {
      return undefined;
    }
    let best = profiles[0];
    let bestScore = Number.MAX_SAFE_INTEGER;
    for (let i = 0; i < profiles.length; i++) {
      const p = profiles[i];
      const longSide = Math.max(p.size.width, p.size.height);
      const shortSide = Math.min(p.size.width, p.size.height);
      if (longSide < 640 || shortSide < 480) {
        continue;
      }
      const ratioDiff = Math.abs((longSide / shortSide) - (4 / 3));
      const sizeDiff = Math.abs(longSide - 1440) / 1440;
      const score = ratioDiff * 3 + sizeDiff;
      if (score < bestScore) {
        bestScore = score;
        best = p;
      }
    }
    return best;
  }

  private selectPhotoProfile(profiles: Array<camera.Profile>): camera.Profile | undefined {
    if (!profiles || profiles.length === 0) {
      return undefined;
    }
    let best: camera.Profile | undefined;
    let bestDiff = Number.MAX_SAFE_INTEGER;
    for (let i = 0; i < profiles.length; i++) {
      const p = profiles[i];
      if (p.format !== camera.CameraFormat.CAMERA_FORMAT_JPEG) {
        continue;
      }
      const longSide = Math.max(p.size.width, p.size.height);
      const diff = Math.abs(longSide - 2048);
      if (diff < bestDiff) {
        bestDiff = diff;
        best = p;
      }
    }
    return best ?? profiles[0];
  }

  private startCameraSession(): Promise<void> {
    if (!this.mounted || this.permissionState !== 'authorized' || !this.surfaceId || this.capturedPhoto || !this.pageVisible) {
      return Promise.resolve();
    }
    const token = ++this.lifecycleToken;
    this.isCapturing = false;
    this.cameraTransition = this.cameraTransition.then(() => this.openCameraSession(token));
    return this.cameraTransition;
  }

  private async openCameraSession(token: number): Promise<void> {
    if (token !== this.lifecycleToken) return;
    await this.closeActiveCamera();
    if (token !== this.lifecycleToken) return;
    const candidate = new NativeCameraResources();
    try {
      const context = this.hostContext();
      const manager = camera.getCameraManager(context);
      const device = this.selectCameraDevice(manager, this.useFrontCamera);
      if (!device) {
        this.permissionState = 'unavailable';
        return;
      }
      this.useFrontCamera = (device.cameraPosition === camera.CameraPosition.CAMERA_POSITION_FRONT);

      const capability = manager.getSupportedOutputCapability(device, camera.SceneMode.NORMAL_PHOTO);
      const previewProfile = this.selectPreviewProfile(capability.previewProfiles);
      const photoProfile = this.selectPhotoProfile(capability.photoProfiles);
      if (!previewProfile || !photoProfile) {
        this.permissionState = 'unavailable';
        return;
      }

      const longSide = Math.max(previewProfile.size.width, previewProfile.size.height);
      const shortSide = Math.min(previewProfile.size.width, previewProfile.size.height);
      let rotation = 0;
      try {
        rotation = display.getDefaultDisplaySync().rotation;
      } catch {
        rotation = this.viewportWidth > this.viewportHeight ? 1 : 0;
      }
      this.displayRotation = rotation;
      const isLandscapeDisplay = (rotation === 1 || rotation === 3);
      this.previewAspectWH = isLandscapeDisplay
        ? (longSide / Math.max(1, shortSide))
        : (shortSide / Math.max(1, longSide));

      await candidate.start(manager, device, previewProfile, photoProfile, this.surfaceId,
        (photoOut: camera.PhotoOutput): void => {
          photoOut.on('photoAvailable', (err: BusinessError, photo: camera.Photo): void => {
            void this.receiveCapture(token, err, photo);
          });
        }, (): boolean => token === this.lifecycleToken);
      if (token !== this.lifecycleToken || !candidate.session) return;
      this.configureFocusAndFlash(candidate.session);
      this.activeCamera = candidate;
    } catch {
      if (token === this.lifecycleToken) this.permissionState = 'unavailable';
    } finally {
      if (this.activeCamera !== candidate) await candidate.release();
    }
  }

  private configureFocusAndFlash(session: camera.PhotoSession): void {
    try {
      if (session.isFocusModeSupported(camera.FocusMode.FOCUS_MODE_CONTINUOUS_AUTO)) {
        session.setFocusMode(camera.FocusMode.FOCUS_MODE_CONTINUOUS_AUTO);
      }
    } catch {
      // Ignore on fixed-focus lenses.
    }

    try {
      const flashAvail = session.hasFlash();
      this.hasFlashHardware = flashAvail;
      if (flashAvail) {
        this.applyFlashMode(session, this.flashModeIndex);
      } else {
        this.flashModeIndex = 0;
      }
    } catch {
      this.hasFlashHardware = false;
      this.flashModeIndex = 0;
    }
  }

  private applyFlashMode(session: camera.PhotoSession, index: number): void {
    const desired = index === 1
      ? camera.FlashMode.FLASH_MODE_AUTO
      : index === 2
        ? camera.FlashMode.FLASH_MODE_OPEN
        : camera.FlashMode.FLASH_MODE_CLOSE;
    try {
      if (session.hasFlash() && session.isFlashModeSupported(desired)) {
        session.setFlashMode(desired);
      }
    } catch {
      // Ignore unsupported flash state transition.
    }
  }

  private async receiveCapture(token: number, err: BusinessError, photo?: camera.Photo): Promise<void> {
    const current = (): boolean => this.mounted && this.pageVisible && token === this.lifecycleToken;
    let saved: NativeCapturedCameraPhoto | null = null;
    try {
      if (!photo) return;
      const buffer = await copyNativeCameraJpeg(photo, !err && current());
      if (!buffer || !current()) return;
      saved = await saveAndDownscaleCapturedJpeg(this.hostContext(), buffer);
      if (!saved || !current() || this.capturedPhoto) return;
      const accepted = saved;
      let presented = false;
      this.getUIContext().animateTo({ curve: nativeSpringCurve(0.24, 0.86) }, () => {
        if (!current()) return;
        this.capturedPhoto = accepted;
        presented = true;
      });
      if (!presented) return;
      saved = null;
      void this.releaseCameraSession();
    } catch {
      if (current()) {
        try {
          this.getUIContext().getPromptAction().showToast({
            message: this.text('照片保存失败，请检查存储空间后重试', 'Unable to save photo. Check storage and retry.'),
          });
        } catch {}
      }
    } finally {
      if (current()) this.isCapturing = false;
      if (saved) await cleanupCapturedCameraPhoto(saved);
    }
  }

  private async closeActiveCamera(): Promise<void> {
    const current = this.activeCamera;
    this.activeCamera = undefined;
    await current?.release();
  }

  private releaseCameraSession(): Promise<void> {
    ++this.lifecycleToken;
    this.isCapturing = false;
    this.cameraTransition = this.cameraTransition.then(() => this.closeActiveCamera());
    return this.cameraTransition;
  }

  private triggerShutter(): void {
    const token = this.lifecycleToken;
    const photoOut = this.activeCamera?.photo;
    if (!photoOut || this.isCapturing) {
      return;
    }
    this.isCapturing = true;
    triggerNativeHaptic('medium');
    this.shutterFlash = true;
    setTimeout((): void => {
      this.shutterFlash = false;
    }, 115);

    try {
      let displayDegree = 0;
      try {
        displayDegree = display.getDefaultDisplaySync().rotation * 90;
      } catch {
        displayDegree = 0;
      }
      const rotation = photoOut.getPhotoRotation(displayDegree);
      const mirror = this.useFrontCamera && photoOut.isMirrorSupported();
      const setting: camera.PhotoCaptureSetting = {
        quality: camera.QualityLevel.QUALITY_LEVEL_HIGH,
        rotation: rotation,
        mirror: mirror,
      };
      photoOut.capture(setting, (err: BusinessError): void => {
        if (err && token === this.lifecycleToken) {
          this.isCapturing = false;
        }
      });
    } catch {
      this.isCapturing = false;
    }
  }

  private handleTapToFocus(localX: number, localY: number): void {
    const session = this.activeCamera?.session;
    if (!session) {
      return;
    }
    const w = Math.max(1, this.cardWidthVp);
    const h = Math.max(1, this.cardHeightVp());
    this.focusPointX = localX;
    this.focusPointY = localY;
    if (this.focusHideTimer >= 0) {
      clearTimeout(this.focusHideTimer);
    }
    this.focusHideTimer = setTimeout((): void => {
      this.focusPointX = -1;
      this.focusPointY = -1;
      this.focusHideTimer = -1;
    }, 850);

    try {
      // XComponent 等比居中并可能被卡片裁切，先把卡片触点换回到完整预览的归一化坐标。
      const surfaceW = Math.max(1, this.surfaceWidthVp());
      const surfaceH = Math.max(1, this.surfaceHeightVp());
      const previewX = (localX + (surfaceW - w) / 2) / surfaceW;
      const previewY = (localY + (surfaceH - h) / 2) / surfaceH;
      const normPoint = mapNativeCameraFocusPoint(previewX, previewY, this.displayRotation, this.useFrontCamera);
      session.setFocusPoint(normPoint);
    } catch {
      // Ignore if lens does not support point focus.
    }
  }

  private openAppPermissionSettings(): void {
    const context = this.hostContext();
    const want: Want = {
      bundleName: 'com.huawei.hmos.settings',
      abilityName: 'com.huawei.hmos.settings.MainAbility',
      uri: 'application_info_entry',
      parameters: {
        pushParams: context.abilityInfo.bundleName,
      },
    };
    void context.startAbility(want).catch((): void => {});
  }

  private flashLabel(): string {
    if (this.flashModeIndex === 1) {
      return this.text('闪光灯：自动', 'Flash: Auto');
    }
    if (this.flashModeIndex === 2) {
      return this.text('闪光灯：已开启', 'Flash: On');
    }
    return this.text('闪光灯：已关闭', 'Flash: Off');
  }

  @Builder
  private cameraOptionsMenu() {
    Menu() {
      if (this.hasMultipleCameras) {
        MenuItem({
          content: this.useFrontCamera
            ? this.text('切换后置镜头', 'Switch to Back Camera')
            : this.text('切换前置镜头', 'Switch to Front Camera'),
        })
          .onClick(() => {
            triggerNativeHaptic('light');
            this.useFrontCamera = !this.useFrontCamera;
            void this.startCameraSession();
          })
      }
      if (this.hasFlashHardware) {
        MenuItem({ content: this.flashLabel() })
          .onClick(() => {
            triggerNativeHaptic('selection');
            this.flashModeIndex = (this.flashModeIndex + 1) % 3;
            if (this.activeCamera?.session) {
              this.applyFlashMode(this.activeCamera.session, this.flashModeIndex);
            }
          })
      }
      MenuItem({ content: this.text('使用全屏系统相机', 'Full-Screen System Camera') })
        .onClick(() => {
          triggerNativeHaptic('light');
          const front = this.useFrontCamera;
          void this.releaseCameraSession().then((): void => {
            if (this.mounted && this.pageVisible) this.onOpenSystemCamera(front);
          });
        })
    }
  }

  @Builder
  private liveViewfinderLayer() {
    if (this.permissionState === 'authorized') {
      Stack({ alignContent: Alignment.Center }) {
        XComponent({
          id: 'nuwaInlineCameraSurface',
          type: XComponentType.SURFACE,
          controller: this.xComponentController,
        })
          .width(this.surfaceWidthVp())
          .height(this.surfaceHeightVp())
          .onLoad(() => {
            this.surfaceId = this.xComponentController.getXComponentSurfaceId();
            if (this.permissionState === 'authorized' && !this.capturedPhoto) {
              void this.startCameraSession();
            }
          })

        if (this.focusPointX >= 0 && this.focusPointY >= 0) {
          Row()
            .width(52)
            .height(52)
            .borderRadius(8)
            .border({ width: 1.5, color: '#E6FFFFFF' })
            .position({ x: this.focusPointX - 26, y: this.focusPointY - 26 })
            .hitTestBehavior(HitTestMode.None)
        }

        // Bottom-center iconic Shutter button (74vp outer frosted ring + 58vp solid white inner circle)
        Column() {
          Blank()
          Button({ type: ButtonType.Circle }) {
            Stack({ alignContent: Alignment.Center }) {
              Circle()
                .width(74)
                .height(74)
                .fill('#47FFFFFF')
                .stroke('#85FFFFFF')
                .strokeWidth(1.5)
              Circle()
                .width(58)
                .height(58)
                .fill(Color.White)
                .shadow({ radius: 6, offsetY: 2, color: '#29000000' })
            }
          }
          .width(74)
          .height(74)
          .padding(0)
          .backgroundColor(Color.Transparent)
          .shadow({ radius: 14, offsetY: 4, color: '#3D000000' })
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .enabled(!this.isCapturing)
          .accessibilityText(this.text('拍照', 'Take photo'))
          .onClick(() => {
            this.triggerShutter();
          })
          .margin({ bottom: 20 })
        }
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.Transparent)
      }
      .width('100%')
      .height('100%')
      .clip(true)
      .onClick((event: ClickEvent) => {
        this.handleTapToFocus(event.x, event.y);
      })
    } else if (this.permissionState === 'checking') {
      Column({ space: 12 }) {
        LoadingProgress().width(26).height(26).color(Color.White)
        Text(this.text('正在启动相机…', 'Starting camera…'))
          .fontSize(13.5)
          .fontColor('#BFFFFFFF')
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
    } else if (this.permissionState === 'denied') {
      Column({ space: 14 }) {
        SymbolGlyph($r('sys.symbol.camera'))
          .fontSize(28)
          .fontColor(['#D9FFFFFF'])
        Text(this.text('需要相机权限以在此处实时取景拍照', 'Allow camera access to take photos inline'))
          .fontSize(14.5)
          .fontColor('#E0FFFFFF')
          .textAlign(TextAlign.Center)
          .padding({ left: 28, right: 28 })
        Row({ space: 10 }) {
          Button(this.text('前往设置开启', 'Open Settings'), { type: ButtonType.Capsule })
            .height(38)
            .padding({ left: 18, right: 18 })
            .fontSize(13.5)
            .fontWeight(FontWeight.Medium)
            .fontColor('#141413')
            .backgroundColor(Color.White)
            .clickEffect(NATIVE_PILL_CLICK_EFFECT)
            .onClick(() => {
              this.openAppPermissionSettings();
            })
          Button(this.text('使用系统相机', 'System Camera'), { type: ButtonType.Capsule })
            .height(38)
            .padding({ left: 16, right: 16 })
            .fontSize(13.5)
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
            .backgroundColor('#A8211B18')
            .border({ width: 0.75, color: '#29FFFFFF' })
            .clickEffect(NATIVE_PILL_CLICK_EFFECT)
            .onClick(() => {
              this.onOpenSystemCamera(false);
            })
        }
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
    } else {
      Column({ space: 14 }) {
        SymbolGlyph($r('sys.symbol.camera'))
          .fontSize(28)
          .fontColor(['#D9FFFFFF'])
        Text(this.text('当前设备暂不支持内嵌取景，可使用系统相机拍照', 'Inline preview unavailable. Use system camera instead.'))
          .fontSize(14.5)
          .fontColor('#E0FFFFFF')
          .textAlign(TextAlign.Center)
          .padding({ left: 28, right: 28 })
        Button(this.text('打开系统相机', 'Open System Camera'), { type: ButtonType.Capsule })
          .height(40)
          .padding({ left: 20, right: 20 })
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor('#141413')
          .backgroundColor(Color.White)
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .onClick(() => {
            this.onOpenSystemCamera(false);
          })
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
    }
  }

  @Builder
  private capturedReviewLayer(captured: NativeCapturedCameraPhoto) {
    Stack({ alignContent: Alignment.Bottom }) {
      Image(captured.previewUri)
        .width('100%')
        .height('100%')
        .objectFit(ImageFit.Cover)
        .draggable(false)

      // Bottom legibility gradient
      Row()
        .width('100%')
        .height(96)
        .linearGradient({
          angle: 180,
          colors: [['#00000000', 0.0], ['#57000000', 1.0]],
        })
        .hitTestBehavior(HitTestMode.None)

      Row() {
        Button(this.text('重拍', 'Retake'), { type: ButtonType.Capsule })
          .height(46)
          .padding({ left: 24, right: 24 })
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .backgroundColor('#B8291F1A')
          .border({ width: 0.75, color: '#24FFFFFF' })
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .onClick(() => {
            triggerNativeHaptic('light');
            const old = this.capturedPhoto;
            this.getUIContext().animateTo({ curve: nativeSpringCurve(0.22, 0.86) }, () => {
              this.capturedPhoto = null;
            });
            void cleanupCapturedCameraPhoto(old);
            void this.startCameraSession();
          })

        Blank()

        Button(this.text('使用照片', 'Use Photo'), { type: ButtonType.Capsule })
          .height(46)
          .padding({ left: 24, right: 24 })
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor('#141413')
          .backgroundColor(Color.White)
          .shadow({ radius: 16, offsetY: 4, color: '#33000000' })
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .onClick(() => {
            triggerNativeHaptic('light');
            this.onUsePhoto(captured);
          })
      }
      .width('100%')
      .padding({ left: 20, right: 20, bottom: 18 })
    }
    .width('100%')
    .height('100%')
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      if (this.capturedPhoto !== null) {
        this.capturedReviewLayer(this.capturedPhoto)
      } else {
        this.liveViewfinderLayer()
      }

      if (this.shutterFlash) {
        Row()
          .width('100%')
          .height('100%')
          .backgroundColor('#8CFFFFFF')
          .hitTestBehavior(HitTestMode.None)
      }

      // Top-center translucent white grab handle (supports swipe-down to dismiss)
      Row() {
        Row()
          .width(38)
          .height(4.5)
          .borderRadius(3)
          .backgroundColor('#DCFFFFFF')
          .shadow({ radius: 3, offsetY: 1, color: '#40000000' })
      }
      .padding({ top: 10, bottom: 22, left: 44, right: 44 })
      .gesture(
        PanGesture({ direction: PanDirection.Vertical, distance: 5 })
          .onActionUpdate((event: GestureEvent) => {
            this.dragOffsetY = event.offsetY > 0 ? event.offsetY * 0.78 : 0;
          })
          .onActionEnd((event: GestureEvent) => {
            if (event.offsetY > 72 || event.velocityY > 420) {
              triggerNativeHaptic('light');
              this.dragOffsetY = 0;
              void this.releaseCameraSession();
              this.onClose();
            } else {
              this.getUIContext().animateTo({ curve: nativeSpringCurve(0.26, 0.82) }, () => {
                this.dragOffsetY = 0;
              });
            }
          })
          .onActionCancel(() => {
            this.dragOffsetY = 0;
          })
      )

      // Top-left (✕) and Top-right (⋯) circular smoked controls
      Row() {
        Button({ type: ButtonType.Circle }) {
          Image($r('app.media.native_close'))
            .width(15)
            .height(15)
            .colorFilter([
              0, 0, 0, 0, 1,
              0, 0, 0, 0, 1,
              0, 0, 0, 0, 1,
              0, 0, 0, 1, 0,
            ])
            .draggable(false)
        }
        .width(38)
        .height(38)
        .padding(0)
        .backgroundColor('#A8211B18')
        .border({ width: 0.5, color: '#1FFFFFFF' })
        .clickEffect(NATIVE_ICON_CLICK_EFFECT)
        .accessibilityText(this.text('关闭相机', 'Close camera'))
        .onClick(() => {
          triggerNativeHaptic('light');
          void this.releaseCameraSession();
          this.onClose();
        })

        Blank()

        if (this.capturedPhoto === null && this.permissionState === 'authorized') {
          Button({ type: ButtonType.Circle }) {
            Row({ space: 3.5 }) {
              Circle().width(3.6).height(3.6).fill(Color.White)
              Circle().width(3.6).height(3.6).fill(Color.White)
              Circle().width(3.6).height(3.6).fill(Color.White)
            }
          }
          .width(38)
          .height(38)
          .padding(0)
          .backgroundColor('#A8211B18')
          .border({ width: 0.5, color: '#1FFFFFFF' })
          .clickEffect(NATIVE_ICON_CLICK_EFFECT)
          .accessibilityText(this.text('相机更多选项', 'Camera options'))
          .bindMenu(this.cameraOptionsMenu(), {
            placement: Placement.BottomRight,
            borderRadius: 16,
          })
        }
      }
      .width('100%')
      .padding({ top: 14, left: 14, right: 14 })
      .hitTestBehavior(HitTestMode.Transparent)
    }
    .width('100%')
    .height(this.cardHeightVp())
    .backgroundColor(Color.Black)
    .borderRadius(28)
    .clip(true)
    .border({ width: 0.75, color: '#24FFFFFF' })
    .shadow({ radius: 22, offsetY: 8, color: '#33000000' })
    .translate({ y: Math.max(0, this.dragOffsetY) })
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      const w = Number(newArea.width);
      if (Number.isFinite(w) && w > 120) {
        this.cardWidthVp = w;
      }
    })
  }
}
