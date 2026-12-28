/** 系统负责取景与确认。仅使用当前应用的临时文件，导入结束或用户取消后立即释放。 */
import { common } from '@kit.AbilityKit';
import { camera, cameraPicker } from '@kit.CameraKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { NativeAttachment } from './NativeChatAttachments';

export async function importSystemCameraPhoto(
  context: common.UIAbilityContext,
  consume: (uri: string) => Promise<NativeAttachment[]>
): Promise<NativeAttachment[]> {
  const path = context.cacheDir + '/camera_' + util.generateRandomUUID(true) + '.jpg';
  const file = await fileIo.open(path, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
  try {
    await fileIo.close(file);
    const uri = fileUri.getUriFromPath(path);
    const profile: cameraPicker.PickerProfile = {
      cameraPosition: camera.CameraPosition.CAMERA_POSITION_BACK,
      saveUri: uri,
    };
    const picked = await cameraPicker.pick(context, [cameraPicker.PickerMediaType.PHOTO], profile);
    if (picked && picked.resultCode === -1) return [];
    if (!picked || picked.resultCode !== 0) throw new Error('System camera unavailable');
    // Await the import before finally unlinks the temporary JPEG.
    return await consume(picked.resultUri || uri);
  } finally {
    await fileIo.unlink(path).catch((): void => {});
  }
}
