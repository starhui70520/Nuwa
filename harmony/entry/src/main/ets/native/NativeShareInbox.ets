/**
 * 模块职责：管理隔空传送/碰一碰（Knock）收件箱目录与跨端协同（Collaboration）临时媒体文件的生命周期、沙箱路径边界校验与过期垃圾回收。
 * 调用链与依赖：上游由 `EntryAbility` / `NativeChat` 跨设备分享与协同拍照接收流程调用；下游依赖 `@kit.CoreFileKit`（`fileIo`、`fileUri`）、`./NativeAttachmentDrop` 与 `./NativeFileSystem`。
 * 核心约束：
 * 1. 仅由本进程 `newKnockInbox` / `newCollaborationFile` 动态分配并登记在内存 `active` 集合中的路径，才允许被 `incomingFileUri` 豁免为收件箱直属子文件或被 `releaseShareInbox` 立即销毁；外部 `Want` 携带的任意伪造路径无法注册或触发删除。
 * 2. `incomingFileUri` 严格校验解码后的子文件名不含路径分隔符、控制字符、`.` 或 `..`，防止目录穿越。
 * 3. `removeOwned` 删除前必须通过 `fileIo.lstat` 检查并跳过符号链接（`isSymbolicLink()`），`pruneShareInboxes` 仅回收非活跃且 `mtime` 超过 1 小时的合规 UUID 命名条目。
 */
import type { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { localAttachmentUri } from './NativeAttachmentDrop';
import { ensureNativeDirectory } from './NativeFileSystem';

const KNOCK_DIR = 'nuwa-knock-inbox';
const COLLAB_DIR = 'nuwa-collab';
const KNOCK_NAME = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
const COLLAB_NAME = /^collab-[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}\.(?:png|jpg|gif|webp|pdf)$/i;
const active = new Set<string>();

function directory(context: common.UIAbilityContext, knock: boolean): string {
  return (context.cacheDir || context.filesDir) + '/' + (knock ? KNOCK_DIR : COLLAB_DIR);
}

/** 在缓存区创建独立的随机 UUID 碰一碰收件箱目录并登记为当前进程活跃句柄。 */
export async function newKnockInbox(context: common.UIAbilityContext): Promise<string> {
  const path = directory(context, true) + '/' + util.generateRandomUUID(true);
  await ensureNativeDirectory(path);
  active.add(path);
  return path;
}

/** 预分配跨端协同接收媒体文件路径（仅限白名单扩展名 png/jpg/gif/webp/pdf）并登记为活跃句柄。 */
export async function newCollaborationFile(context: common.UIAbilityContext, ext: string): Promise<string> {
  const parent = directory(context, false);
  await ensureNativeDirectory(parent);
  const name = 'collab-' + util.generateRandomUUID(true) + ext;
  if (!COLLAB_NAME.test(name)) throw new Error('Unsupported media');
  const path = parent + '/' + name;
  active.add(path);
  return path;
}

/**
 * 将外部传入的路径或 URI 转换为受信任的本地附件 URI：
 * 若归属当前活跃碰一碰收件箱目录且为单层合法文件名则直接放行，否则委托 `localAttachmentUri` 校验应用沙箱边界。
 */
export function incomingFileUri(value: string, bundle: string, knockDirectory?: string): string {
  if (!value || !bundle) return '';
  if (knockDirectory && active.has(knockDirectory)) {
    try {
      const path = value.startsWith('/') ? value : decodeURIComponent(new fileUri.FileUri(value).path);
      const child = path.slice(knockDirectory.length + 1);
      if (path.startsWith(knockDirectory + '/') && child && child !== '.' && child !== '..' &&
        !/[/\\\u0000-\u001f\u007f]/.test(child)) {
        return fileUri.getUriFromPath(path);
      }
    } catch {
      return '';
    }
  }
  return localAttachmentUri(value, bundle);
}

async function removeOwned(path: string, knock: boolean): Promise<void> {
  try {
    const stat = await fileIo.lstat(path);
    if (stat.isSymbolicLink()) return;
    if (knock && stat.isDirectory()) await fileIo.rmdir(path);
    if (!knock && stat.isFile()) await fileIo.unlink(path);
  } catch {
    // A verified stale entry can be retried on the next launch.
  }
}

/**
 * 释放并物理删除当前进程先前分配的单个收件箱目录或协同临时文件。
 * 仅 `active` 集合内已登记的合法命名条目会被移除，杜绝外部 `Want` 参数诱导任意路径删除。
 */
export async function releaseShareInbox(path?: string): Promise<void> {
  if (!path || !active.delete(path)) return;
  const name = path.slice(path.lastIndexOf('/') + 1);
  if (KNOCK_NAME.test(name)) await removeOwned(path, true);
  if (COLLAB_NAME.test(name)) await removeOwned(path, false);
}

/** 扫描并清理非活跃且修改时间超过 1 小时的陈旧碰一碰收件箱目录与协同临时文件。 */
export async function pruneShareInboxes(context: common.UIAbilityContext): Promise<void> {
  const cutoff = Date.now() - 60 * 60 * 1000;
  for (const knock of [true, false]) {
    const parent = directory(context, knock);
    const names = await fileIo.listFile(parent).catch((): string[] => []);
    for (const name of names) {
      if (!(knock ? KNOCK_NAME : COLLAB_NAME).test(name)) continue;
      const path = parent + '/' + name;
      if (active.has(path)) continue;
      const stat = await fileIo.lstat(path).catch((): fileIo.Stat | undefined => undefined);
      if (stat && stat.mtime * 1000 < cutoff && !active.has(path)) await removeOwned(path, knock);
    }
  }
}
