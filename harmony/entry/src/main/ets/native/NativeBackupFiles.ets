/**
 * 模块职责：备份与历史迁移底层文件 I/O、磁盘剩余空间探测、聊天历史图片原件（`nuwa-history-images`）暂存落盘与超期孤儿图片清理模块。
 * 调用链与依赖：
 * - 上游：由 `NativeChatBackup.ets`、`NativeBackupOutput.ets`、`HistoryMigration.ets` 及历史图片回收流程调用；
 * - 下游：依赖 `@kit.CoreFileKit`（`fileIo`、`statfs`）、`./NativeAvifPreview`、`./NativeBackupZip` 与 `./NativeFileSystem`。
 * 核心约束：
 * 1. 分块流式读写：所有文件读写按 `256 KiB`（`IO_CHUNK`）分块并在写完后执行 `fsync`，防止大备份包一次性占用 ArkTS 堆内存；注意 `withBackupInput` 内部复用同一 `fd` 的 `lseek` 游标，调用方必须串行 `await` 读取；
 * 2. 图片原件安全约束：`blobId` 严格限定为标准 UUID 格式（防止路径穿越），单张暂存图片上限 `64 MiB`（`MAX_STAGED_IMAGE_BYTES`）；
 * 3. 安全垃圾回收：`checkedBackupImageIds` 严格区分“合法无图归档（返回 `[]`）”与“JSON 损坏无法证明无引用（返回 `undefined`）”，且 `pruneBackupImages` 仅清理修改时间早于 `24 小时`（`PRUNE_AFTER_MS`）的未引用原件及残留 `.tmp` 预览文件，避免误删并发导入中的新图片。
 */
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo, statfs } from '@kit.CoreFileKit';
import { NATIVE_AVIF_PREVIEW_SUFFIX } from './NativeAvifPreview';
import { NativeBackupZipInput, NativeBackupZipStreamEntry } from './NativeBackupZip';
import { ensureNativeDirectory } from './NativeFileSystem';

const IO_CHUNK = 256 * 1024;
const IMAGE_DIRECTORY = 'nuwa-history-images';
const PRUNE_AFTER_MS = 24 * 60 * 60 * 1_000;
const FILE_SYSTEM_FULL = 13900025;
const FREE_SPACE_CACHE_TTL_MS = 8_000;
const FREE_SPACE_RESERVE_BYTES = 16 * 1024 * 1024;
const MAX_STAGED_IMAGE_BYTES = 64 * 1024 * 1024;

let cachedFreeDir: string = '';
let cachedFreeBytes: number = -1;
let cachedFreeAt: number = 0;
const ensuredImageDirs = new Set<string>();

/** 历史归档 JSON 中记录的单张图片原件引用元数据。 */
interface RetainedImage {
  blobId?: string;
  softwareAvifPreview?: boolean;
}

/** 历史归档 JSON 中可能携带物理图片引用的顶层结构。 */
interface RetainedArchive {
  images?: RetainedImage[];
  source?: RetainedImage;
}

/** 备份导入/导出过程中磁盘可用空间不足的专用业务异常。 */
class NativeBackupSpaceError extends Error {
  constructor() {
    super('设备存储空间不足，请清理空间后重试。');
  }
}

/** 判断异常是否由备份空间预检失败或系统文件系统满（`13900025`）引起。 */
export function isBackupSpaceError(error: Error): boolean {
  return error instanceof NativeBackupSpaceError || (error as BusinessError)?.code === FILE_SYSTEM_FULL;
}

/**
 * 预检目标目录所在分区的剩余字节数是否满足 `requiredBytes`；
 * 在 8 秒 TTL 且预留余量充足（`>= 16 MiB`）时走内存扣减快路径以减少高频小文件写入时的 `statfs` 系统调用。
 */
export async function ensureBackupSpace(directory: string, requiredBytes: number): Promise<void> {
  const now = Date.now();
  if (cachedFreeDir === directory && cachedFreeBytes >= 0 && now - cachedFreeAt < FREE_SPACE_CACHE_TTL_MS &&
    cachedFreeBytes - requiredBytes >= FREE_SPACE_RESERVE_BYTES) {
    cachedFreeBytes -= requiredBytes;
    return;
  }
  let available = -1;
  try {
    available = await statfs.getFreeSize(directory);
  } catch {
    // If space cannot be queried, the filesystem still enforces its own write limit.
  }
  if (available >= 0 && requiredBytes + FREE_SPACE_RESERVE_BYTES > available) {
    cachedFreeDir = '';
    cachedFreeBytes = -1;
    throw new NativeBackupSpaceError();
  }
  if (available >= 0) {
    cachedFreeDir = directory;
    cachedFreeBytes = available - requiredBytes;
    cachedFreeAt = now;
  }
}

/** 校验图片原件 `blobId` 是否为严格的 UUID v4/标准 36 字符十六进制格式，防止文件名为相对路径段。 */
function validBlobId(id: string): boolean {
  return /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(id);
}

/** 返回应用私有 `filesDir` 下存放历史图片原件的根目录路径。 */
export function backupImageDirectory(context: common.UIAbilityContext): string {
  return context.filesDir + '/' + IMAGE_DIRECTORY;
}

/** 校验 `id` 并拼接历史图片原件在沙箱内的完整文件路径。 */
export function backupImagePath(context: common.UIAbilityContext, id: string): string {
  if (!validBlobId(id)) {
    throw new Error('备份中的图片原件标识无效。');
  }
  return backupImageDirectory(context) + '/' + id;
}

/** 返回指定历史图片 `id` 对应的 AVIF 软件解码首帧 PNG 预览文件路径。 */
export function backupAvifPreviewPath(context: common.UIAbilityContext, id: string): string {
  return backupImagePath(context, id) + NATIVE_AVIF_PREVIEW_SUFFIX;
}

/** 从已打开文件描述符 `fd` 的指定偏移量精确读取 `length` 字节（按 256KiB 分块循环补齐短读，遇提前 EOF 抛错）。 */
async function readExactly(fd: number, offset: number, length: number): Promise<Uint8Array> {
  if (length === 0) {
    return new Uint8Array(0);
  }
  fileIo.lseek(fd, offset);
  if (length <= IO_CHUNK) {
    const buffer = new ArrayBuffer(length);
    const first = await fileIo.read(fd, buffer);
    if (first === length) {
      return new Uint8Array(buffer);
    }
    if (first <= 0) {
      throw new Error('备份数据读取未完成。');
    }
    const output = new Uint8Array(buffer);
    let copied = first;
    while (copied < length) {
      const rest = new ArrayBuffer(length - copied);
      const count = await fileIo.read(fd, rest);
      if (count <= 0) {
        throw new Error('备份数据读取未完成。');
      }
      output.set(new Uint8Array(rest, 0, count), copied);
      copied += count;
    }
    return output;
  }
  const output = new Uint8Array(length);
  let copied = 0;
  const chunk = new ArrayBuffer(IO_CHUNK);
  while (copied < length) {
    const need = Math.min(IO_CHUNK, length - copied);
    const target = need === IO_CHUNK ? chunk : new ArrayBuffer(need);
    const count = await fileIo.read(fd, target);
    if (count <= 0) {
      throw new Error('备份数据读取未完成。');
    }
    output.set(new Uint8Array(target, 0, count), copied);
    copied += count;
  }
  return output;
}

/**
 * 以只读模式打开备份文件 URI，构造随机访问 `NativeBackupZipInput` 交给 `action` 消费，并在 `finally` 中确保关闭文件句柄。
 */
export async function withBackupInput<T>(uri: string, action: (input: NativeBackupZipInput) => Promise<T>): Promise<T> {
  const file = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
  try {
    const stat = await fileIo.stat(file.fd);
    if (!stat.isFile() || !Number.isSafeInteger(stat.size) || stat.size < 0) {
      throw new Error('无法读取此备份文件。');
    }
    return await action({
      size: stat.size,
      read: (offset: number, length: number): Promise<Uint8Array> => readExactly(file.fd, offset, length),
    });
  } finally {
    await fileIo.close(file);
  }
}

/** 将 `Uint8Array` 全量按 256KiB 分块写入文件描述符 `fd`，兼容子视图偏移并处理短写。 */
async function writeBytes(fd: number, bytes: Uint8Array): Promise<void> {
  if (bytes.length === 0) {
    return;
  }
  if (bytes.byteOffset === 0 && bytes.length <= IO_CHUNK) {
    const written = await fileIo.write(fd, bytes.buffer as ArrayBuffer, { length: bytes.byteLength });
    if (written <= 0) {
      throw new Error('备份数据写入未完成。');
    }
    if (written >= bytes.length) {
      return;
    }
    let offset = written;
    while (offset < bytes.length) {
      const content = bytes.buffer.slice(offset, bytes.length) as ArrayBuffer;
      const more = await fileIo.write(fd, content);
      if (more <= 0) {
        throw new Error('备份数据写入未完成。');
      }
      offset += more;
    }
    return;
  }
  let offset = 0;
  while (offset < bytes.length) {
    const end = Math.min(offset + IO_CHUNK, bytes.length);
    const start = bytes.byteOffset + offset;
    const content = bytes.buffer.slice(start, start + end - offset) as ArrayBuffer;
    const written = await fileIo.write(fd, content);
    if (written <= 0) {
      throw new Error('备份数据写入未完成。');
    }
    offset += written;
  }
}

/**
 * 以截断写模式（可选创建）打开目标 URI，执行流式写入回调后强制 `fsync` 落盘并在 `finally` 中关闭句柄。
 */
export async function writeBackupFile(uri: string, create: boolean,
  action: (write: (chunk: Uint8Array) => Promise<void>) => Promise<void>): Promise<void> {
  const flags = fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC | (create ? fileIo.OpenMode.CREATE : 0);
  const file = await fileIo.open(uri, flags);
  try {
    await action((chunk: Uint8Array): Promise<void> => writeBytes(file.fd, chunk));
    await fileIo.fsync(file.fd);
  } finally {
    await fileIo.close(file);
  }
}

/** 按 256KiB 分块将本地备份临时文件流式复制到已创建的目标导出 URI（含 `fsync`）。 */
export async function copyBackupFile(from: string, to: string): Promise<void> {
  await withBackupInput<void>(from, async (input: NativeBackupZipInput): Promise<void> => {
    await writeBackupFile(to, false, async (write: (chunk: Uint8Array) => Promise<void>): Promise<void> => {
      for (let offset = 0; offset < input.size; offset += IO_CHUNK) {
        await write(await input.read(offset, Math.min(IO_CHUNK, input.size - offset)));
      }
    });
  });
}

/** 暂存落盘后的备份图片原件标识与前导头部字节切片（用于嗅探 MIME 与图像尺寸）。 */
export interface StagedBackupImage {
  id: string;
  header: Uint8Array;
}

/** 将 ZIP 流式图片条目直接暂存写入 `nuwa-history-images` 目录并返回分配的 UUID `blobId`。 */
export async function stageBackupImage(context: common.UIAbilityContext,
  entry: NativeBackupZipStreamEntry): Promise<string> {
  return stageBackupBlob(context, entry.size, (write: (chunk: Uint8Array) => Promise<void>): Promise<void> =>
    entry.consume(write));
}

/**
 * 在校验单图不超过 64MiB 的前提下，边流式落盘 ZIP 图片条目边截取前 `headerLimit`（默认 64KiB）字节供格式探测。
 */
export async function stageBackupImageWithHeader(context: common.UIAbilityContext,
  entry: NativeBackupZipStreamEntry, headerLimit: number = 64 * 1024,
  allocateId?: () => string): Promise<StagedBackupImage> {
  if (!Number.isSafeInteger(entry.size) || entry.size < 0 || entry.size > MAX_STAGED_IMAGE_BYTES) {
    throw new Error('备份中的单个图片原件超过 64 MB 上限。');
  }
  const cap = Math.min(entry.size, headerLimit);
  const header = new Uint8Array(cap);
  let captured = 0;
  const id = await stageBackupBlob(context, entry.size, (write: (chunk: Uint8Array) => Promise<void>): Promise<void> =>
    entry.consume(async (chunk: Uint8Array): Promise<void> => {
      if (captured < cap) {
        const take = Math.min(cap - captured, chunk.length);
        header.set(chunk.subarray(0, take), captured);
        captured += take;
      }
      await write(chunk);
    }), allocateId);
  return { id, header: captured === cap ? header : header.subarray(0, captured) };
}

/**
 * 预检磁盘空间、确保图片目录存在并将二进制流写入新分配的 `blobId` 文件；若中途失败则自动删除半成品文件并失效目录缓存。
 */
export async function stageBackupBlob(context: common.UIAbilityContext, size: number,
  action: (write: (chunk: Uint8Array) => Promise<void>) => Promise<void>,
  allocateId?: () => string): Promise<string> {
  await ensureBackupSpace(context.filesDir, size);
  const id = allocateId ? allocateId() : util.generateRandomUUID(true);
  const dir = backupImageDirectory(context);
  if (!ensuredImageDirs.has(dir)) {
    await ensureNativeDirectory(dir);
    ensuredImageDirs.add(dir);
  }
  const path = backupImagePath(context, id);
  try {
    await writeBackupFile(path, true, action);
    return id;
  } catch (error) {
    ensuredImageDirs.delete(dir);
    await fileIo.unlink(path).catch(() => {});
    throw error as Error;
  }
}

/** 幂等删除指定 `blobId` 的历史图片原件及其关联的 `.avif-preview.png` 预览图。 */
export async function removeBackupImage(context: common.UIAbilityContext, id: string): Promise<void> {
  await fileIo.unlink(backupImagePath(context, id)).catch(() => {});
  await fileIo.unlink(backupAvifPreviewPath(context, id)).catch(() => {});
}

/** 快速提取消息归档 JSON 中引用的所有合法 `blobId`（不含 `blobId` 字面量且无 Unicode 转义时零解析跳过）。 */
export function backupImageIds(archiveJson?: string, softwareAvifPreviews?: Set<string>): string[] {
  if (!archiveJson || (!archiveJson.includes('"blobId"') && !archiveJson.includes('\\u'))) return [];
  return checkedBackupImageIds(archiveJson, softwareAvifPreviews) ?? [];
}

/**
 * 严格解析消息归档 JSON 中的图片引用列表：
 * 返回 `string[]` 表示确切引用集合；若 JSON 损坏或结构异常则返回 `undefined`，提示回收器切勿将物理原件当作无引用误删。
 */
export function checkedBackupImageIds(archiveJson?: string, softwareAvifPreviews?: Set<string>): string[] | undefined {
  if (!archiveJson) return [];
  let archive: RetainedArchive;
  try {
    archive = JSON.parse(archiveJson) as RetainedArchive;
  } catch {
    return undefined;
  }
  if (!archive || typeof archive !== 'object' || Array.isArray(archive) ||
    (archive.images !== undefined && !Array.isArray(archive.images)) ||
    (archive.source !== undefined && (!archive.source || typeof archive.source !== 'object'))) return undefined;
  const ids: string[] = [];
  if (typeof archive.source?.blobId === 'string' && validBlobId(archive.source.blobId)) {
    ids.push(archive.source.blobId);
  }
  if (Array.isArray(archive.images)) {
    for (const image of archive.images) {
      if (typeof image?.blobId === 'string' && validBlobId(image.blobId)) {
        ids.push(image.blobId);
        if (image.softwareAvifPreview === true) softwareAvifPreviews?.add(image.blobId);
      }
    }
  }
  return ids;
}

/**
 * 扫描历史图片目录并清理不在 `retained` 保留集内且最后修改时间超过 24 小时的孤儿原件、预览图与残留 `.tmp` 文件。
 */
export async function pruneBackupImages(context: common.UIAbilityContext, retained: Set<string>): Promise<void> {
  const directory = backupImageDirectory(context);
  const names = await fileIo.listFile(directory).catch((): string[] => []);
  const cutoff = Date.now() - PRUNE_AFTER_MS;
  for (const name of names) {
    const id = name.split('.')[0];
    if (!validBlobId(id)) continue;
    const suffix = name.slice(id.length);
    const temporary = suffix.startsWith(NATIVE_AVIF_PREVIEW_SUFFIX + '.') && suffix.endsWith('.tmp') &&
      validBlobId(suffix.slice(NATIVE_AVIF_PREVIEW_SUFFIX.length + 1, -4));
    if ((!temporary && retained.has(id)) || (suffix && suffix !== NATIVE_AVIF_PREVIEW_SUFFIX && !temporary)) {
      continue;
    }
    const path = directory + '/' + name;
    const stat = await fileIo.stat(path).catch((): fileIo.Stat | undefined => undefined);
    if (stat && stat.mtime * 1_000 < cutoff) {
      if (suffix) await fileIo.unlink(path).catch(() => {});
      else await removeBackupImage(context, id);
    }
  }
}
