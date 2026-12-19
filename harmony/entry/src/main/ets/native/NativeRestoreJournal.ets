/**
 * 模块职责：管理历史对话库恢复与首次初始化/旧版 v1 迁移的预写事务日志（`restore.pending`），接管事务期快照与备份附件的确定性 UUID 命名空间及崩溃回滚清理。
 * 调用链与依赖：上游由 `NativeChatStorage` 在启动恢复检查、首次建库、v1 迁移与空库大归档恢复时调用；下游依赖 `./NativeAvifPreview`、`./NativeBackupFiles`、`./NativeFileSystem` 及 `@kit.CoreFileKit`。
 * 核心约束：
 * 1. 所有事务内新建的会话快照（`session-<prefix><serial>.json`）与附件二进制均共享 28 字符随机 UUID 前缀，外部归档条目无法注入或逃逸该命名空间。
 * 2. 唯一提交发布点是完整 v2 `index.json` 的原子重命名；未发布前崩溃或中断回滚时，仅允许删除匹配本事务前缀的快照、临时预览及 `index.json.tmp`，绝不触碰既有历史数据。
 * 3. `rollback()` 并发删除遇到失败时必须等待当前批次全部 settle 后再向上抛出错误，且保留 `restore.pending` 标记供下次冷启动继续清理。
 */
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { NATIVE_AVIF_PREVIEW_SUFFIX } from './NativeAvifPreview';
import { backupImageDirectory } from './NativeBackupFiles';
import { syncNativeDirectory } from './NativeFileSystem';

const RESTORE_MARKER = 'restore.pending';
const FIRST_WRITE = 'initial:';
const REMOVE_CONCURRENCY = 12;
const MISSING = 13900002;
const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;

/** 判断指定历史路径是否存在；仅吞掉 ENOENT（`13900002`），其余底层 I/O 异常原样抛出以防误判为空库。 */
export async function historyFileExists(path: string): Promise<boolean> {
  try {
    await fileIo.stat(path);
    return true;
  } catch (error) {
    if ((error as BusinessError).code === MISSING) return false;
    throw error as Error;
  }
}

async function unlinkIfExists(path: string): Promise<void> {
  try {
    await fileIo.unlink(path);
  } catch (error) {
    if ((error as BusinessError).code !== MISSING) throw error as Error;
  }
}

/**
 * 历史恢复与首次建库事务日志控制器。
 * 空库恢复需要预先落盘的空目录作为基线；首次保存与 v1 迁移尚无正式目录，通过 `initial:` 前缀标记未提交快照，阻止半截快照被旧版抢救逻辑误纳管。
 */
export class NativeRestoreJournal {
  readonly marker: string;
  readonly record: string;
  readonly initial: boolean;
  private readonly prefix: string;
  private readonly directory: string;
  private readonly images: string;
  private serial: number = 0;
  private wroteBlobs: boolean = false;

  constructor(context: common.UIAbilityContext, directory: string, initial: boolean = false,
    nonce: string = util.generateRandomUUID(true)) {
    if (!UUID.test(nonce)) throw new Error('Invalid history restore marker');
    this.directory = directory;
    this.images = backupImageDirectory(context);
    this.marker = directory + '/' + RESTORE_MARKER;
    this.initial = initial;
    this.record = (initial ? FIRST_WRITE : '') + nonce;
    this.prefix = nonce.slice(0, -8);
  }

  /** 读取历史目录下的 `restore.pending` 标记文件；若存在则还原对应的未完成事务实例。 */
  static async pending(context: common.UIAbilityContext, directory: string): Promise<NativeRestoreJournal | undefined> {
    const marker = directory + '/' + RESTORE_MARKER;
    if (!await historyFileExists(marker)) return undefined;
    const record = await fileIo.readText(marker);
    const initial = record.startsWith(FIRST_WRITE);
    return new NativeRestoreJournal(context, directory, initial, initial ? record.slice(FIRST_WRITE.length) : record);
  }

  private next(): string {
    if (++this.serial > 0xffffffff) throw new Error('History restore exhausted its file IDs');
    return this.prefix + this.serial.toString(16).padStart(8, '0');
  }

  /** 分配归属当前事务命名空间的下一个会话快照文件名。 */
  allocateSnapshot(): string {
    return 'session-' + this.next() + '.json';
  }

  /** 分配归属当前事务命名空间的下一个备份附件 Blob ID（首次建库事务禁止暂存附件）。 */
  allocateBlob(): string {
    if (this.initial) throw new Error('History initialization cannot stage backup files');
    this.wroteBlobs = true;
    return this.next();
  }

  private async blobFiles(): Promise<string[]> {
    if (this.initial) return [];
    try {
      return await fileIo.listFile(this.images, { filter: { displayName: [this.prefix + '*'] } });
    } catch (error) {
      if ((error as BusinessError).code === MISSING) return [];
      throw error as Error;
    }
  }

  private async snapshots(): Promise<string[]> {
    return fileIo.listFile(this.directory, { filter: { displayName: ['session-' + this.prefix + '*'] } });
  }

  /** 校验当前随机 UUID 前缀在历史目录与备份图片目录中均未被占用，防止极端碰撞覆盖既有文件。 */
  async checkUnused(): Promise<void> {
    if ((await this.snapshots()).some((name: string): boolean => name.startsWith('session-' + this.prefix)) ||
      (await this.blobFiles()).some((name: string): boolean => name.startsWith(this.prefix))) {
      throw new Error('History restore file ID conflict');
    }
  }

  /** 按写入范围依次刷盘同步备份图片目录、应用文件根目录与历史目录元数据。 */
  async syncFiles(filesDir: string): Promise<void> {
    if (this.wroteBlobs) {
      await syncNativeDirectory(this.images);
      await syncNativeDirectory(filesDir);
    }
    await syncNativeDirectory(this.directory);
  }

  /** 删除 `restore.pending` 标记并同步历史目录，完成事务闭环。 */
  async finish(): Promise<void> {
    await unlinkIfExists(this.marker);
    await syncNativeDirectory(this.directory);
  }

  /**
   * 回滚并清理当前事务前缀名下的所有未发布附件、AVIF 预览衍生文件、会话快照及临时目录文件。
   * 仅本事务确定性命名空间内的合法文件名可被删除，清理全部成功后才移除 `restore.pending` 标记。
   */
  async rollback(): Promise<void> {
    let removedBlob = false;
    for (const name of await this.blobFiles()) {
      const id = name.slice(0, 36);
      if (!id.startsWith(this.prefix) || !UUID.test(id)) continue;
      const tail = name.slice(36);
      const previewTmp = tail.startsWith(NATIVE_AVIF_PREVIEW_SUFFIX + '.') && tail.endsWith('.tmp') &&
        UUID.test(tail.slice(NATIVE_AVIF_PREVIEW_SUFFIX.length + 1, -4));
      if (tail && tail !== NATIVE_AVIF_PREVIEW_SUFFIX && !previewTmp) continue;
      await unlinkIfExists(this.images + '/' + name);
      removedBlob = true;
    }
    if (removedBlob) await syncNativeDirectory(this.images);
    // Settle even failed batches before returning control to a retry. A failed
    // cleanup leaves the marker in place for the next startup.
    const batch: Promise<void>[] = [];
    let failure: Error | undefined = undefined;
    for (const name of await this.snapshots()) {
      if (!name.startsWith('session-' + this.prefix) || !UUID.test(name.slice(8, 44))) continue;
      const tail = name.slice(44);
      if (tail !== '.json' && tail !== '.json.tmp') continue;
      batch.push(unlinkIfExists(this.directory + '/' + name).catch((error: Error): void => {
        if (!failure) failure = error;
      }));
      if (batch.length >= REMOVE_CONCURRENCY) {
        await Promise.all(batch.splice(0, batch.length));
        if (failure) throw failure as Error;
      }
    }
    if (batch.length) await Promise.all(batch);
    if (failure) throw failure as Error;
    await unlinkIfExists(this.directory + '/index.json.tmp');
    await syncNativeDirectory(this.directory);
    await this.finish();
  }
}
