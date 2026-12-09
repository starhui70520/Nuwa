import { abilityAccessCtrl, common, Want } from '@kit.AbilityKit';
import { display } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { camera, cameraPicker } from '@kit.CameraKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { NATIVE_BUTTON_CLICK_EFFECT, NATIVE_ICON_CLICK_EFFECT, nativeSpringCurve, triggerNativeHaptic } from './NativeImmersiveUI';

const CAMERA_PERMISSION = 'ohos.permission.CAMERA';
const MAX_CAPTURE_DIMENSION = 2560;

export interface NativeCapturedCameraPhoto {
  id: string;
  filePath: string;
  previewUri: string;
}

export async function cleanupCapturedCameraPhoto(photo: NativeCapturedCameraPhoto | null): Promise<void> {
  if (!photo || !photo.filePath) {
    return;
  }
  await fileIo.unlink(photo.filePath).catch((): void => {});
}

export interface NativePickedSystemPhoto {
  uri: string;
  cleanupPath: string;
}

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

async function saveAndDownscaleCapturedJpeg(
  context: common.UIAbilityContext,
  rawBuffer: ArrayBuffer
): Promise<NativeCapturedCameraPhoto | null> {
  if (!rawBuffer || rawBuffer.byteLength <= 0) {
    return null;
  }
  const stamp = Date.now().toString() + '_' + Math.floor(Math.random() * 100000).toString();
  const rawPath = context.cacheDir + '/inline_raw_' + stamp + '.jpg';
  const finalPath = context.cacheDir + '/camera_' + stamp + '.jpg';

  const rawFile = await fileIo.open(
    rawPath,
    fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC
  );
  try {
    let remaining = rawBuffer;
    while (remaining.byteLength > 0) {
      const written = await fileIo.write(rawFile.fd, remaining);
      if (written <= 0) {
        break;
      }
      remaining = remaining.slice(written);
    }
    await fileIo.fsync(rawFile.fd);
  } finally {
    await fileIo.close(rawFile);
  }

  let source: image.ImageSource | undefined;
  let pixels: image.PixelMap | undefined;
  let packer: image.ImagePacker | undefined;
  try {
    source = image.createImageSource(rawPath);
    const info = await source.getImageInfo();
    const w = info.size.width;
    const h = info.size.height;
    if (w > 0 && h > 0 && Math.max(w, h) > MAX_CAPTURE_DIMENSION) {
      const scale = MAX_CAPTURE_DIMENSION / Math.max(w, h);
      const targetSize: image.Size = {
        width: Math.max(1, Math.floor(w * scale)),
        height: Math.max(1, Math.floor(h * scale)),
      };
      const decodeOpts: image.DecodingOptions = { desiredSize: targetSize };
      pixels = await source.createPixelMap(decodeOpts);
      packer = image.createImagePacker();
      const outFile = await fileIo.open(
        finalPath,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC
      );
      try {
        const packOpts: image.PackingOption = { format: 'image/jpeg', quality: 86 };
        await packer.packToFile(pixels, outFile.fd, packOpts);
        await fileIo.fsync(outFile.fd);
      } finally {
        await fileIo.close(outFile);
      }
      await fileIo.unlink(rawPath).catch((): void => {});
      return {
        id: stamp,
        filePath: finalPath,
        previewUri: fileUri.getUriFromPath(finalPath),
      };
    }
  } catch {
    await fileIo.unlink(finalPath).catch((): void => {});
  } finally {
    await pixels?.release().catch((): void => {});
    await source?.release().catch((): void => {});
    await packer?.release().catch((): void => {});
  }

  // Fallback: keep raw JPEG file directly when already <= MAX_CAPTURE_DIMENSION
  try {
    await fileIo.rename(rawPath, finalPath);
    return {
      id: stamp,
      filePath: finalPath,
      previewUri: fileUri.getUriFromPath(finalPath),
    };
  } catch {
    return {
      id: stamp,
      filePath: rawPath,
      previewUri: fileUri.getUriFromPath(rawPath),
    };
  }
}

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
  private cameraManager?: camera.CameraManager;
  private cameraInput?: camera.CameraInput;
  private previewOutput?: camera.PreviewOutput;
  private photoOutput?: camera.PhotoOutput;
  private photoSession?: camera.PhotoSession;
  private lifecycleToken: number = 0;
  private focusHideTimer: number = -1;

  aboutToAppear(): void {
    void this.requestPermissionAndStart();
  }

  aboutToDisappear(): void {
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

  private async startCameraSession(): Promise<void> {
    if (this.permissionState !== 'authorized' || !this.surfaceId || this.capturedPhoto !== null || !this.pageVisible) {
      return;
    }
    const token = ++this.lifecycleToken;
    await this.releaseCameraSession(false);
    if (token !== this.lifecycleToken) {
      return;
    }

    try {
      const context = this.hostContext();
      const manager = camera.getCameraManager(context);
      this.cameraManager = manager;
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
      let isLandscapeDisplay = false;
      try {
        const rot = display.getDefaultDisplaySync().rotation;
        isLandscapeDisplay = (rot === 1 || rot === 3);
      } catch {
        isLandscapeDisplay = this.viewportWidth > this.viewportHeight;
      }
      this.previewAspectWH = isLandscapeDisplay
        ? (longSide / Math.max(1, shortSide))
        : (shortSide / Math.max(1, longSide));

      const input = manager.createCameraInput(device);
      await input.open();
      if (token !== this.lifecycleToken) {
        await input.close().catch((): void => {});
        return;
      }

      const previewOut = manager.createPreviewOutput(previewProfile, this.surfaceId);
      const photoOut = manager.createPhotoOutput(photoProfile);
      this.registerPhotoCallback(photoOut);

      const session = manager.createSession(camera.SceneMode.NORMAL_PHOTO) as camera.PhotoSession;
      session.beginConfig();
      session.addInput(input);
      session.addOutput(previewOut);
      session.addOutput(photoOut);
      await session.commitConfig();
      await session.start();

      if (token !== this.lifecycleToken) {
        await session.stop().catch((): void => {});
        await input.close().catch((): void => {});
        await previewOut.release().catch((): void => {});
        await photoOut.release().catch((): void => {});
        await session.release().catch((): void => {});
        return;
      }

      this.cameraInput = input;
      this.previewOutput = previewOut;
      this.photoOutput = photoOut;
      this.photoSession = session;

      this.configureFocusAndFlash(session);
    } catch {
      if (token === this.lifecycleToken) {
        this.permissionState = 'unavailable';
      }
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

  private registerPhotoCallback(photoOut: camera.PhotoOutput): void {
    photoOut.on('photoAvailable', (err: BusinessError, photo: camera.Photo): void => {
      if (err || !photo) {
        this.isCapturing = false;
        return;
      }
      const mainImg: image.Image = photo.main;
      if (!mainImg) {
        void photo.release().catch((): void => {});
        this.isCapturing = false;
        return;
      }
      mainImg.getComponent(image.ComponentType.JPEG, (compErr: BusinessError, comp: image.Component): void => {
        const buffer: ArrayBuffer | undefined = (!compErr && comp && comp.byteBuffer)
          ? comp.byteBuffer.slice(0)
          : undefined;
        void mainImg.release().catch((): void => {});
        void photo.release().catch((): void => {});
        if (!buffer || buffer.byteLength <= 0) {
          this.isCapturing = false;
          return;
        }
        const ctx = this.hostContext();
        void saveAndDownscaleCapturedJpeg(ctx, buffer).then((saved: NativeCapturedCameraPhoto | null): void => {
          this.isCapturing = false;
          if (saved) {
            this.getUIContext().animateTo({ curve: nativeSpringCurve(0.24, 0.86) }, () => {
              this.capturedPhoto = saved;
            });
            void this.releaseCameraSession();
          }
        });
      });
    });
  }

  private async releaseCameraSession(bumpToken: boolean = true): Promise<void> {
    if (bumpToken) {
      this.lifecycleToken++;
    }
    const session = this.photoSession;
    const input = this.cameraInput;
    const previewOut = this.previewOutput;
    const photoOut = this.photoOutput;
    this.photoSession = undefined;
    this.cameraInput = undefined;
    this.previewOutput = undefined;
    this.photoOutput = undefined;

    if (photoOut) {
      try {
        photoOut.off('photoAvailable');
      } catch {
        // Ignore listener removal errors.
      }
    }
    if (session) {
      await session.stop().catch((): void => {});
    }
    if (input) {
      await input.close().catch((): void => {});
    }
    if (previewOut) {
      await previewOut.release().catch((): void => {});
    }
    if (photoOut) {
      await photoOut.release().catch((): void => {});
    }
    if (session) {
      await session.release().catch((): void => {});
    }
  }

  private triggerShutter(): void {
    const photoOut = this.photoOutput;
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
        if (err) {
          this.isCapturing = false;
        }
      });
    } catch {
      this.isCapturing = false;
    }
  }

  private handleTapToFocus(localX: number, localY: number): void {
    const session = this.photoSession;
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
      const normPoint: camera.Point = {
        x: Math.min(1, Math.max(0, localY / h)),
        y: Math.min(1, Math.max(0, 1 - localX / w)),
      };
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
            if (this.photoSession) {
              this.applyFlashMode(this.photoSession, this.flashModeIndex);
            }
          })
      }
      MenuItem({ content: this.text('使用全屏系统相机', 'Full-Screen System Camera') })
        .onClick(() => {
          triggerNativeHaptic('light');
          const front = this.useFrontCamera;
          void this.releaseCameraSession().then((): void => {
            this.onOpenSystemCamera(front);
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
          .clickEffect(NATIVE_BUTTON_CLICK_EFFECT)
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
            .clickEffect(NATIVE_BUTTON_CLICK_EFFECT)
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
            .clickEffect(NATIVE_BUTTON_CLICK_EFFECT)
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
          .clickEffect(NATIVE_BUTTON_CLICK_EFFECT)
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
          .clickEffect(NATIVE_BUTTON_CLICK_EFFECT)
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
          .clickEffect(NATIVE_BUTTON_CLICK_EFFECT)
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
