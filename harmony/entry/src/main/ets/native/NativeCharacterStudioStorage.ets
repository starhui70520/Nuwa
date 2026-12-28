/**
 * 模块职责：角色创作工作室（Character Studio）本地快照（`studio-state.json`）与角色头像文件（`avatars/`）的持久化读写、超大会话绑定表分批解析及 JSON 备份导入导出模块。
 * 调用链与依赖：
 * - 上游：由 `NativeCharacterStudio.ets`、`NativeCharacterStudioSheets.ets`、`NativeChat.ets` 及 `NativeChatBackup.ets` 调用；
 * - 下游：依赖 `@kit.CoreFileKit`（`fileIo`、`picker.DocumentViewPicker`）、`./NativeDevicePerf`（`yieldNativeTurn`）、`./NativeFileSystem`、`./NativeStudioAvatarFiles` 与 `./NativeCharacterStudio`。
 * 核心约束：
 * 1. 先读后写租约与串行队列：必须先成功完成 `load()` 记录 `loadedPath` 后才允许 `save()`，且 `reading` 在途期间拒绝任何 `save()` 请求，防止分批让出事件循环期间陈旧编辑器状态覆盖磁盘原件；所有保存通过 `writeQueue` 串行排队，读写按 256 KiB 异步分块（读每块前 `lseek` 到绝对偏移再无 `offset` 顺序读取，避免依赖 `ReadOptions.offset` 语义差异），经 `.tmp` 写盘、文件 `fsyncSync`、`renameSync` 提交；目录屏障仍由 `syncNativeDirectory` 的异步 `fsync` 单独承担，失败只记 `pendingSync`，不能回滚已换名的快照；
 * 2. 容量边界：状态文件上限 `32 MiB`（`MAX_STUDIO_STATE_BYTES`），单张头像上限 `24 MiB`（`MAX_AVATAR_BYTES`），导出工作室备份包上限 `64 MiB`（`MAX_STUDIO_BACKUP_BYTES`）；
 * 3. 超大绑定数组分片防卡顿：当 `studio-state.json` 超过 `1 MiB` 且拥有海量 `bindings` 时，`readLargeBindings` 先用空 `bindings` 外壳往返校验规范性，再按 `512K` 字符批次切分解析并穿插 `yieldNativeTurn()`；
 * 4. 头像沙箱与生命周期约束：`collectAvatars` 仅允许导出本工作室 `avatars/` 目录下符合 `avatar_<id>.(png|jpg|jpeg|webp)` 命名的文件，通过 `NativeStudioAvatarFiles` 跟踪暂存、发布提交与未引用旧头像回收。
 */
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { yieldNativeTurn } from './NativeDevicePerf';
import { ensureNativeDirectory, syncNativeDirectory } from './NativeFileSystem';
import { NativeStudioAvatarFiles } from './NativeStudioAvatarFiles';
import {
  CharacterCard, CharacterStudioSnapshot, createEmptyStudioSnapshot, generateStudioId, StudioAvatarAsset,
  SessionCreationBinding, StudioPackagePayload,
} from './NativeCharacterStudio';

const STUDIO_DIR_NAME = 'nuwa-character-studio';
const STUDIO_STATE_FILE = 'studio-state.json';
const STUDIO_AVATARS_DIR = 'avatars';
const FILE_NOT_FOUND = 13900002;
export const MAX_STUDIO_STATE_BYTES = 32 * 1024 * 1024;
export const MAX_STUDIO_BACKUP_BYTES = 64 * 1024 * 1024;
export const CHARACTER_CARD_MAX_BYTES = 24 * 1024 * 1024;
const MAX_AVATAR_BYTES = 24 * 1024 * 1024;
const STUDIO_IO_CHUNK = 256 * 1024;

/** 按 256 KiB 异步读满 `size` 字节。短读会继续补齐，超过 `limit` 直接拒绝。 */
async function readExactBytes(fd: number, size: number, limit: number): Promise<Uint8Array> {
  if (size <= 0 || size > limit) throw new Error('Invalid Studio file size');
  const output = new Uint8Array(size);
  let copied = 0;
  while (copied < size) {
    const need = Math.min(STUDIO_IO_CHUNK, size - copied);
    const buffer = new ArrayBuffer(need);
    let count = 0;
    try {
      fileIo.lseek(fd, copied);
      count = await fileIo.read(fd, buffer);
    } catch {
      throw new Error('Studio file read failed');
    }
    if (count <= 0) throw new Error('Incomplete Studio file');
    output.set(new Uint8Array(buffer, 0, count), copied);
    copied += count;
    if (copied < size) await yieldNativeTurn();
  }
  return output;
}

/** 按 256 KiB 异步截断写入，再用 `fsyncSync` 把文件内容落盘。短写会从断点继续，失败统一抛错以便上层丢掉临时文件。 */
async function writeStudioBytes(path: string, bytes: Uint8Array, create: boolean): Promise<void> {
  const mode = fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC;
  const file = await fileIo.open(path, create ? mode | fileIo.OpenMode.CREATE : mode);
  try {
    let offset = 0;
    while (offset < bytes.byteLength) {
      const end = Math.min(offset + STUDIO_IO_CHUNK, bytes.byteLength);
      const slice = bytes.subarray(offset, end);
      const content = slice.byteOffset === 0 && slice.byteLength === slice.buffer.byteLength ?
        slice.buffer as ArrayBuffer : slice.slice().buffer as ArrayBuffer;
      const written = await fileIo.write(file.fd, content);
      if (written <= 0) throw new Error('Short write');
      offset += written;
      if (offset < bytes.byteLength) await yieldNativeTurn();
    }
    fileIo.fsyncSync(file.fd);
  } catch {
    throw new Error('Incomplete Studio write');
  } finally {
    await fileIo.close(file);
  }
}

// Keep the existing JSON wire format. Only split a large canonical top-level binding
// array. Metadata, individual batches and noncanonical files all use JSON.parse.
const STUDIO_BINDING_BATCH_CHARS = 512 * 1024;
const STUDIO_METADATA_CHARS = 1024 * 1024;

/**
 * 针对包含超大会话绑定列表的规范化快照 JSON 执行低卡顿分批解析；若非标准顶层布局或字符串内含边界定界符则返回 `undefined` 回退全量 `JSON.parse`。
 */
async function readLargeBindings(raw: string): Promise<CharacterStudioSnapshot | undefined> {
  const key = '"bindings":[';
  const first = raw.indexOf(key);
  const start = first + key.length;
  const end = raw.lastIndexOf('],"invocations":[');
  if (first < 0 || end - start < 2 * STUDIO_BINDING_BATCH_CHARS ||
    raw.length - end + start > STUDIO_METADATA_CHARS) return undefined;

  const shell = raw.slice(0, start) + raw.slice(end);
  try {
    const snapshot = JSON.parse(shell) as CharacterStudioSnapshot;
    // A round trip rejects duplicate keys, escaped aliases and ambiguous nested
    // slots. Only the empty bindings field in this temporary object may be filled.
    if (!snapshot || !Array.isArray(snapshot.bindings) || snapshot.bindings.length !== 0 ||
      shell.indexOf(key) !== first || shell.lastIndexOf(key) !== first || JSON.stringify(snapshot) !== shell) {
      return undefined;
    }
    let offset = start;
    while (offset < end) {
      await yieldNativeTurn();
      const boundary = raw.indexOf('},{', offset + STUDIO_BINDING_BATCH_CHARS);
      const cut = boundary < 0 || boundary >= end ? end : boundary + 1;
      const batch = JSON.parse('[' + raw.slice(offset, cut) + ']') as SessionCreationBinding[];
      for (const binding of batch) snapshot.bindings.push(binding);
      offset = cut + 1;
    }
    await yieldNativeTurn();
    return snapshot;
  } catch (error) {
    // A delimiter inside a string or a nested value can make the tentative
    // split invalid. Discard the whole partial result and try the original JSON.
    if (error instanceof SyntaxError) return undefined;
    throw error as Error;
  }
}

/** 严格校验工作室快照版本号（`version === 1`）及角色卡、记忆槽、群组、世界书条目、绑定与调用记录的结构完整性。 */
function validateSnapshot(snapshot: CharacterStudioSnapshot): void {
  if (!snapshot || snapshot.version !== 1 || !Array.isArray(snapshot.characters) ||
    !Array.isArray(snapshot.creationGroups) || !Array.isArray(snapshot.worldbookEntries) ||
    !Array.isArray(snapshot.bindings) || !Array.isArray(snapshot.invocations)) {
    throw new Error('Invalid Studio snapshot');
  }
  for (const card of snapshot.characters) {
    if (!card || !card.id || !Array.isArray(card.memories) || !Array.isArray(card.aliases) ||
      typeof card.name !== 'string' || typeof card.persona !== 'string' || typeof card.personality !== 'string' ||
      typeof card.openingGreeting !== 'string' || (card.avatarUri !== undefined && typeof card.avatarUri !== 'string')) {
      throw new Error('Invalid Studio card');
    }
    for (const memory of card.memories) {
      if (!memory || !memory.id || !Array.isArray(memory.keywords) ||
        typeof memory.content !== 'string' || typeof memory.slotKey !== 'string' ||
        typeof memory.category !== 'string' || !Number.isFinite(memory.updatedAt)) throw new Error('Invalid Studio memory');
    }
  }
  for (const group of snapshot.creationGroups) {
    if (!group || !group.id || !Array.isArray(group.characterIds) ||
      typeof group.name !== 'string' || typeof group.description !== 'string') throw new Error('Invalid Studio group');
  }
  for (const entry of snapshot.worldbookEntries) {
    if (!entry || !entry.id || !Array.isArray(entry.keywords) ||
      !Array.isArray(entry.allowedCharacterIds) || typeof entry.title !== 'string' ||
      typeof entry.content !== 'string') throw new Error('Invalid Studio lore');
  }
  for (const binding of snapshot.bindings) {
    if (!binding || !binding.sessionId || (binding.mode !== 'character_chat' && binding.mode !== 'creation_session')) {
      throw new Error('Invalid Studio binding');
    }
  }
  for (const rec of snapshot.invocations) {
    if (!rec || !rec.id || !rec.sessionId) throw new Error('Invalid Studio invocation');
  }
}

/**
 * 角色创作工作室本地文件存储引擎，管理 `studio-state.json` 读写锁、原子落盘与角色头像资产目录。
 */
export class NativeCharacterStudioStorage {
  private writeQueue: Promise<void> = Promise.resolve();
  private readonly avatars = new NativeStudioAvatarFiles();
  pendingSync: boolean = false;
  private loadedPath: string = '';
  private readingPath: string = '';
  private reading?: Promise<CharacterStudioSnapshot>;

  private dirPath(context: common.UIAbilityContext): string {
    return `${context.filesDir}/${STUDIO_DIR_NAME}`;
  }

  private statePath(context: common.UIAbilityContext): string {
    return `${this.dirPath(context)}/${STUDIO_STATE_FILE}`;
  }

  private avatarsDir(context: common.UIAbilityContext): string {
    return `${this.dirPath(context)}/${STUDIO_AVATARS_DIR}`;
  }

  /** 加载工作室状态快照（合并同路径并发读取请求；若文件尚不存在则初始化空快照并授予保存权限）。 */
  async load(context: common.UIAbilityContext): Promise<CharacterStudioSnapshot> {
    const path = this.statePath(context);
    if (this.reading) {
      if (this.readingPath !== path) throw new Error('Another Studio is loading');
      return this.reading;
    }
    this.readingPath = path;
    this.reading = this.loadSnapshot(path, this.avatarsDir(context));
    try {
      return await this.reading;
    } finally {
      this.reading = undefined;
      this.readingPath = '';
    }
  }

  /** 等待在途写入完成后从磁盘读取、解码、校验快照并通知头像管理器建立基线。 */
  private async loadSnapshot(path: string, directory: string): Promise<CharacterStudioSnapshot> {
    await this.writeQueue.catch(() => {});
    this.loadedPath = '';
    let size: number;
    try {
      size = fileIo.statSync(path).size;
    } catch (error) {
      if ((error as BusinessError).code !== FILE_NOT_FOUND) throw error as Error;
      this.loadedPath = path;
      return createEmptyStudioSnapshot();
    }
    let bytes: Uint8Array;
    try {
      const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      try {
        bytes = await readExactBytes(file.fd, size, MAX_STUDIO_STATE_BYTES);
      } finally {
        fileIo.closeSync(file);
      }
    } catch {
      // A failed close must not grant write access to a snapshot the caller never received.
      throw new Error('Studio snapshot read failed');
    }
    const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true, fatal: true });
    const raw = decoder.decodeToString(bytes);
    const large = raw.length > 2 * STUDIO_BINDING_BATCH_CHARS ? await readLargeBindings(raw) : undefined;
    const snapshot = large ?? JSON.parse(raw) as CharacterStudioSnapshot;
    validateSnapshot(snapshot);
    await this.avatars.loaded(directory, snapshot);
    this.loadedPath = path;
    return snapshot;
  }

  /** 将校验通过的工作室快照投递到串行写队列，经 `.tmp` 原子替换落盘并触发已废弃头像清理。 */
  save(context: common.UIAbilityContext, snapshot: CharacterStudioSnapshot): Promise<void> {
    const dir = this.dirPath(context);
    const target = this.statePath(context);
    // Reads may yield between batches. A stale editor must never overwrite the
    // original during this window, even when an older load once succeeded.
    if (this.reading) return Promise.reject(new Error('Studio is still loading'));
    const op = async (): Promise<void> => {
      if (this.loadedPath !== target) throw new Error('Studio must be read successfully before saving');
      validateSnapshot(snapshot);
      const bytes = new util.TextEncoder().encodeInto(JSON.stringify(snapshot));
      if (bytes.byteLength > MAX_STUDIO_STATE_BYTES) throw new Error('STUDIO_SIZE_LIMIT');
      await ensureNativeDirectory(dir);
      const tmp = `${target}.tmp`;
      try {
        await writeStudioBytes(tmp, bytes, true);
        fileIo.renameSync(tmp, target);
      } catch (error) {
        await fileIo.unlink(tmp).catch(() => {});
        throw error as Error;
      }
      this.pendingSync = false;
      try {
        await syncNativeDirectory(dir);
      } catch {
        this.pendingSync = true;
      }
      // A committed state must never appear to have failed just because old
      // thumbnails could not be removed.
      await this.avatars.published(this.avatarsDir(context), snapshot, !this.pendingSync).catch(() => {});
    };
    this.writeQueue = this.writeQueue.then(op, op);
    return this.writeQueue;
  }

  /** 等待当前队列中所有挂起的工作室状态写入任务完成。 */
  async flush(): Promise<void> {
    await this.writeQueue;
  }

  /** 丢弃并删除编辑期间暂存但最终未保存引用的角色头像文件。 */
  async discardAvatar(context: common.UIAbilityContext, path: string): Promise<void> {
    await this.writeQueue.catch(() => {});
    await this.avatars.abandon(this.avatarsDir(context), path);
  }

  /** 将角色头像字节流（上限 24MiB）写入工作室 `avatars/` 目录并登记为暂存状态，返回本地绝对路径。 */
  async saveAvatarBytes(context: common.UIAbilityContext, bytes: Uint8Array, ext: string = 'png'): Promise<string> {
    if (bytes.length === 0 || bytes.length > MAX_AVATAR_BYTES) throw new Error('Invalid Studio avatar size');
    const dir = this.avatarsDir(context);
    await ensureNativeDirectory(dir);
    const cleanExt = (ext === 'jpg' || ext === 'jpeg' || ext === 'webp' || ext === 'png') ? ext : 'png';
    const target = `${dir}/avatar_${generateStudioId()}.${cleanExt}`;
    try {
      await writeStudioBytes(target, bytes, true);
      await syncNativeDirectory(dir);
      this.avatars.stage(target);
      return target;
    } catch (error) {
      await fileIo.unlink(target).catch(() => {});
      throw error as Error;
    }
  }

  /** 从指定文件 URI 或路径同步读取不超过 `maxBytes`（默认 16MiB）的完整字节，失败时返回 `undefined`。 */
  async readFileBytesFromUri(uri: string, maxBytes: number = 16 * 1024 * 1024): Promise<Uint8Array | undefined> {
    try {
      const file = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
      try {
        return await readExactBytes(file.fd, fileIo.statSync(file.fd).size, maxBytes);
      } finally {
        fileIo.closeSync(file);
      }
    } catch {
      return undefined;
    }
  }

  /** 收集指定角色卡集合引用的工作室内部头像文件并编码为 Base64 资产列表（累计上限 64MiB）。 */
  async collectAvatars(context: common.UIAbilityContext, cards: CharacterCard[]): Promise<StudioAvatarAsset[]> {
    const assets: StudioAvatarAsset[] = [];
    const prefix = this.avatarsDir(context) + '/';
    const base64 = new util.Base64Helper();
    let total = 0;
    for (const card of cards) {
      const uri = card.avatarUri;
      if (!uri) continue;
      const name = uri.slice(prefix.length);
      if (!uri.startsWith(prefix) || !/^avatar_[\w-]+\.(png|jpe?g|webp)$/.test(name)) {
        throw new Error('无法导出非工作室目录中的头像');
      }
      const bytes = await this.readFileBytesFromUri(uri, MAX_AVATAR_BYTES);
      if (!bytes) throw new Error('无法读取角色头像，请重新选择头像后再备份');
      total += Math.ceil(bytes.length / 3) * 4;
      if (total > MAX_STUDIO_BACKUP_BYTES) throw new Error('工作室备份超过 64 MiB，请分项目导出');
      assets.push({ characterId: card.id, ext: name.slice(name.lastIndexOf('.') + 1), data: base64.encodeToStringSync(bytes) });
    }
    return assets;
  }

  /** 将导入工作室包中的 Base64 头像资产解码写回本地 `avatars/` 目录，并回填至对应角色卡的 `avatarUri`。 */
  async restoreAvatars(context: common.UIAbilityContext, payload: StudioPackagePayload, staged: string[]): Promise<void> {
    const base64 = new util.Base64Helper();
    for (const asset of payload.avatars ?? []) {
      const card = payload.characters.find((entry: CharacterCard): boolean => entry.id === asset.characterId);
      if (!card || card.avatarUri || !/^(png|jpe?g|webp)$/.test(asset.ext) ||
        !asset.data.length || asset.data.length > Math.ceil(MAX_AVATAR_BYTES / 3) * 4) {
        throw new Error('工作室备份中的头像无效');
      }
      const bytes = base64.decodeSync(asset.data);
      const path = await this.saveAvatarBytes(context, bytes, asset.ext);
      staged.push(path);
      card.avatarUri = path;
    }
  }

  /** 拉起系统文档保存选择器（`DocumentViewPicker`）将工作室 JSON 备份导出到用户指定位置；用户取消时返回 `false`。 */
  async exportJsonToPicker(context: common.UIAbilityContext, json: string, suggestedFileName: string): Promise<boolean> {
    const bytes = new util.TextEncoder().encodeInto(json);
    if (bytes.byteLength > MAX_STUDIO_BACKUP_BYTES) throw new Error('工作室备份超过 64 MiB，请分项目导出');
    const docPicker = new picker.DocumentViewPicker(context);
    const saveOpts = new picker.DocumentSaveOptions();
    saveOpts.newFileNames = [suggestedFileName];
    saveOpts.fileSuffixChoices = ['JSON 文件|.json'];
    const uris = await docPicker.save(saveOpts);
    if (!uris || uris.length === 0) return false;
    await writeStudioBytes(uris[0], bytes, false);
    return true;
  }
}
