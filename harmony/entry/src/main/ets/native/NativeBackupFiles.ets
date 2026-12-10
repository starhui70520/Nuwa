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

interface RetainedImage {
  blobId?: string;
  softwareAvifPreview?: boolean;
}

interface RetainedArchive {
  images?: RetainedImage[];
  source?: RetainedImage;
}

class NativeBackupSpaceError extends Error {
  constructor() {
    super('设备存储空间不足，请清理空间后重试。');
  }
}

export function isBackupSpaceError(error: Error): boolean {
  return error instanceof NativeBackupSpaceError || (error as BusinessError)?.code === FILE_SYSTEM_FULL;
}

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
  if (available >= 0 && requiredBytes > available) {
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

function validBlobId(id: string): boolean {
  return /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(id);
}

function imageDirectory(context: common.UIAbilityContext): string {
  return context.filesDir + '/' + IMAGE_DIRECTORY;
}

export function backupImagePath(context: common.UIAbilityContext, id: string): string {
  if (!validBlobId(id)) {
    throw new Error('备份中的图片原件标识无效。');
  }
  return imageDirectory(context) + '/' + id;
}

export function backupAvifPreviewPath(context: common.UIAbilityContext, id: string): string {
  return backupImagePath(context, id) + NATIVE_AVIF_PREVIEW_SUFFIX;
}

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

export async function copyBackupFile(from: string, to: string): Promise<void> {
  await withBackupInput<void>(from, async (input: NativeBackupZipInput): Promise<void> => {
    await writeBackupFile(to, false, async (write: (chunk: Uint8Array) => Promise<void>): Promise<void> => {
      for (let offset = 0; offset < input.size; offset += IO_CHUNK) {
        await write(await input.read(offset, Math.min(IO_CHUNK, input.size - offset)));
      }
    });
  });
}

export interface StagedBackupImage {
  id: string;
  header: Uint8Array;
}

export async function stageBackupImage(context: common.UIAbilityContext,
  entry: NativeBackupZipStreamEntry): Promise<string> {
  return stageBackupBlob(context, entry.size, (write: (chunk: Uint8Array) => Promise<void>): Promise<void> =>
    entry.consume(write));
}

export async function stageBackupImageWithHeader(context: common.UIAbilityContext,
  entry: NativeBackupZipStreamEntry, headerLimit: number = 64 * 1024): Promise<StagedBackupImage> {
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
    }));
  return { id, header: captured === cap ? header : header.subarray(0, captured) };
}

export async function stageBackupBlob(context: common.UIAbilityContext, size: number,
  action: (write: (chunk: Uint8Array) => Promise<void>) => Promise<void>): Promise<string> {
  await ensureBackupSpace(context.filesDir, size);
  const id = util.generateRandomUUID(true);
  const dir = imageDirectory(context);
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

export async function removeBackupImage(context: common.UIAbilityContext, id: string): Promise<void> {
  await fileIo.unlink(backupImagePath(context, id)).catch(() => {});
  await fileIo.unlink(backupAvifPreviewPath(context, id)).catch(() => {});
}

export function backupImageIds(archiveJson?: string, softwareAvifPreviews?: Set<string>): string[] {
  if (!archiveJson || !archiveJson.includes('"blobId":')) {
    return [];
  }
  let archive: RetainedArchive;
  try {
    archive = JSON.parse(archiveJson) as RetainedArchive;
  } catch {
    return [];
  }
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

export async function pruneBackupImages(context: common.UIAbilityContext, retained: Set<string>): Promise<void> {
  const directory = imageDirectory(context);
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
