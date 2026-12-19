/**
 * 模块职责：封装幂等目录创建、目录描述符 `fsync` 持久化屏障及“索引已原子发布但同步屏障失败”专用异常类型。
 * 调用链与依赖：上游由 `NativeChatStorage.ets`、`NativeHarmonyShare.ets`、`NativeMathPictureFiles.ets` 等存储与导出模块调用；下游依赖 `@kit.CoreFileKit` `fileIo`。
 * 核心约束：
 * 1. 幂等且防非目录冲突：`ensureNativeDirectory` 捕获 `13900015`（已存在）后必须再次 `stat` 确认目标确系目录而非同名普通文件。
 * 2. 崩溃一致性区分：一旦 `rename` 完成即代表新索引对外可见，此后若目录 `fsync` 失败必须抛出 `NativeHistoryPublishedError` 阻止上层误删已生效的新快照。
 */
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';

const FILE_ALREADY_EXISTS = 13900015;

/** 递归确保目标目录存在；若路径已被同名非目录文件占用则原样抛出异常。 */
export async function ensureNativeDirectory(path: string): Promise<void> {
  try {
    await fileIo.mkdir(path, true);
  } catch (error) {
    if ((error as BusinessError).code !== FILE_ALREADY_EXISTS) throw error as Error;
    const existing = await fileIo.stat(path).catch(() => undefined);
    if (!existing?.isDirectory()) throw error as Error;
  }
}

/**
 * 专用错误类型：表示原子重命名已令新会话索引可见，仅随后的目录 `fsync` 持久化屏障报错（调用方不得执行回滚清理）。
 */
// An atomic rename has made the new index visible. Only the durability barrier failed.
export class NativeHistoryPublishedError extends Error {
  constructor(message: string = '对话索引已更新，但暂未确认写盘。请保留备份并重试。') {
    super(message);
  }
}

/** 以只读目录模式打开指定目录并执行 `fsync`，确保目录项重命名或新建元数据落盘。 */
export async function syncNativeDirectory(path: string): Promise<void> {
  const directory = await fileIo.open(path, fileIo.OpenMode.READ_ONLY | fileIo.OpenMode.DIR);
  try {
    await fileIo.fsync(directory.fd);
  } finally {
    await fileIo.close(directory);
  }
}
