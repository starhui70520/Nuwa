/**
 * 模块职责：管理一键迁移下载到沙箱的 ZIP 导出包的两阶段崩溃安全暂存生命周期（`.part` 下载中 -> ZIP 头尾魔数与 `fsync` 校验 -> `.zip` 待导入标记 -> 导入成功物理清理）。
 * 调用链与依赖：上游由迁移下载器（写入 `nativeMigrationDownloadPath` 并调用 `completeNativeMigrationDownload`）及主界面恢复/重试导入逻辑（`consumePendingNativeMigration` / `discardPendingNativeMigration`）调用；下游依赖 `@kit.CoreFileKit` `fileIo` 与 `NativeBackupZip.ets`。
 * 核心约束：
 * 1. 完整性双端魔数校验：`completeNativeMigrationDownload` 必须同时验证字节数精确匹配、体积未超 ZIP32 上限、首部 4 字节本地文件头签名（`0x04034b50`）以及尾部 64 KiB 窗口内的中央目录结束记录签名（EOCD `0x06054b50`），`fsync` 后才原子重命名为正式待导入文件。
 * 2. 互斥消费锁：通过 `activeImports` 集合防止同一待导入包被重复并发合并，且在导入期间禁止调用 `discardPendingNativeMigration` 删除正在读取的源文件。
 */
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { MAX_FILE_BACKUP_BYTES } from './NativeBackupZip';

const COMPLETED_MIGRATION_ZIP = 'nuwa-native-migration.zip';
const FILE_NOT_FOUND = 13900002;
const activeImports = new Set<string>();
/** 迁移下载包超出 ZIP32 容量上限时的统一中文错误文案。 */
export const NATIVE_MIGRATION_SIZE_ERROR = '导出包超出 ZIP32 格式容量，无法导入';

function completedPath(context: common.UIAbilityContext): string {
  return `${context.filesDir}/${COMPLETED_MIGRATION_ZIP}`;
}

/** 获取迁移导出包下载过程中的临时 `.part` 文件路径（未完成校验前对导入器不可见）。 */
export function nativeMigrationDownloadPath(context: common.UIAbilityContext): string {
  return `${completedPath(context)}.part`;
}

/** 检查本地沙箱是否存在已下载校验完成但尚未合并入库的待处理迁移 ZIP 包。 */
export function hasPendingNativeMigration(context: common.UIAbilityContext): boolean {
  try {
    return fileIo.statSync(completedPath(context)).isFile();
  } catch {
    return false;
  }
}

function unlinkIfPresent(path: string): void {
  try {
    fileIo.unlinkSync(path);
  } catch (error) {
    if ((error as BusinessError).code !== FILE_NOT_FOUND) {
      throw error as Error;
    }
  }
}

/** 清理中断或失败遗留的 `.part` 未完成迁移下载文件。 */
export function discardIncompleteNativeMigration(context: common.UIAbilityContext): void {
  unlinkIfPresent(nativeMigrationDownloadPath(context));
}

/** 放弃并物理删除已就绪但用户选择不再重试的待导入迁移 ZIP 包（若正在导入中则抛错拒绝）。 */
export function discardPendingNativeMigration(context: common.UIAbilityContext): void {
  const path = completedPath(context);
  if (activeImports.has(path)) {
    throw new Error('正在导入导出包，请稍候');
  }
  unlinkIfPresent(path);
}

/**
 * 校验 `.part` 下载文件的字节大小、ZIP 首部魔数与尾部 EOCD 索引，刷盘后原子发布为正式待导入包。
 */
export async function completeNativeMigrationDownload(context: common.UIAbilityContext,
  receivedBytes: number): Promise<void> {
  if (hasPendingNativeMigration(context)) {
    throw new Error('已有待导入的导出包，请先重试或放弃');
  }
  const part = nativeMigrationDownloadPath(context);
  const file = await fileIo.open(part, fileIo.OpenMode.READ_WRITE);
  try {
    const stat = await fileIo.stat(file.fd);
    if (!stat.isFile() || stat.size < 4 || (receivedBytes > 0 && stat.size !== receivedBytes)) {
      throw new Error('导出包下载未完成，请重新下载');
    }
    if (stat.size > MAX_FILE_BACKUP_BYTES) {
      throw new Error(NATIVE_MIGRATION_SIZE_ERROR);
    }
    const header = new ArrayBuffer(4);
    if (await fileIo.read(file.fd, header) !== header.byteLength ||
      new DataView(header).getUint32(0, true) !== 0x04034b50) {
      throw new Error('导出的文件不是有效的 ZIP 文件');
    }
    const tailLen = Math.min(stat.size, 65558);
    const tailBuf = new ArrayBuffer(tailLen);
    const tailRead = await fileIo.read(file.fd, tailBuf, { offset: stat.size - tailLen });
    const tailBytes = new Uint8Array(tailBuf, 0, Math.max(0, tailRead));
    let hasEocd = false;
    for (let i = tailBytes.length - 22; i >= 0; i--) {
      if (tailBytes[i] === 0x50 && tailBytes[i + 1] === 0x4b &&
        tailBytes[i + 2] === 0x05 && tailBytes[i + 3] === 0x06) {
        hasEocd = true;
        break;
      }
    }
    if (!hasEocd) {
      throw new Error('导出包下载不完整（缺少 ZIP 结尾索引），请重新下载');
    }
    await fileIo.fsync(file.fd);
  } finally {
    await fileIo.close(file);
  }
  // The completed name is also the recovery marker. A partial file stays invisible to the importer.
  await fileIo.rename(part, completedPath(context));
}

/**
 * 互斥消费待导入的迁移归档文件：调用注入的 `merge` 合并落库，仅在 `merge` 成功返回后才删除源 ZIP（失败则保留文件供下次启动或手动重试）。
 */
export async function consumePendingNativeMigration(context: common.UIAbilityContext,
  merge: (path: string) => Promise<number>): Promise<number | null> {
  const path = completedPath(context);
  if (!hasPendingNativeMigration(context) || activeImports.has(path)) {
    return null;
  }
  activeImports.add(path);
  try {
    const count = await merge(path);
    unlinkIfPresent(path);
    return count;
  } finally {
    activeImports.delete(path);
  }
}
