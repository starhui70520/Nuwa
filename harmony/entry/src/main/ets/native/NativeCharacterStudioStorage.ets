import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { ensureNativeDirectory } from './NativeFileSystem';
import {
  CharacterCard, CharacterStudioSnapshot, createEmptyStudioSnapshot, generateStudioId, StudioAvatarAsset,
  StudioPackagePayload,
} from './NativeCharacterStudio';

const STUDIO_DIR_NAME = 'nuwa-character-studio';
const STUDIO_STATE_FILE = 'studio-state.json';
const STUDIO_AVATARS_DIR = 'avatars';
const FILE_NOT_FOUND = 13900002;
export const MAX_STUDIO_STATE_BYTES = 32 * 1024 * 1024;
export const MAX_STUDIO_BACKUP_BYTES = 64 * 1024 * 1024;
const MAX_AVATAR_BYTES = 24 * 1024 * 1024;

function readExactBytes(fd: number, size: number, limit: number): Uint8Array {
  if (size <= 0 || size > limit) throw new Error('Invalid Studio file size');
  const buf = new ArrayBuffer(size);
  let read: number;
  try {
    read = fileIo.readSync(fd, buf);
  } catch {
    throw new Error('Studio file read failed');
  }
  if (read !== size) throw new Error('Incomplete Studio file');
  return new Uint8Array(buf);
}

function writeStudioBytes(path: string, bytes: Uint8Array, create: boolean): void {
  const mode = fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC;
  try {
    const file = fileIo.openSync(path, create ? mode | fileIo.OpenMode.CREATE : mode);
    try {
      const buffer = bytes.byteOffset === 0 && bytes.byteLength === bytes.buffer.byteLength ?
        bytes.buffer : bytes.slice().buffer;
      if (fileIo.writeSync(file.fd, buffer) !== bytes.byteLength) throw new Error('Short write');
      fileIo.fsyncSync(file.fd);
    } finally {
      fileIo.closeSync(file);
    }
  } catch {
    // A close or flush failure means the whole staged file must be discarded.
    throw new Error('Incomplete Studio write');
  }
}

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

export class NativeCharacterStudioStorage {
  private writeQueue: Promise<void> = Promise.resolve();
  private loadedPath: string = '';

  private dirPath(context: common.UIAbilityContext): string {
    return `${context.filesDir}/${STUDIO_DIR_NAME}`;
  }

  private statePath(context: common.UIAbilityContext): string {
    return `${this.dirPath(context)}/${STUDIO_STATE_FILE}`;
  }

  private avatarsDir(context: common.UIAbilityContext): string {
    return `${this.dirPath(context)}/${STUDIO_AVATARS_DIR}`;
  }

  async load(context: common.UIAbilityContext): Promise<CharacterStudioSnapshot> {
    await this.writeQueue.catch(() => {});
    const path = this.statePath(context);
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
        bytes = readExactBytes(file.fd, size, MAX_STUDIO_STATE_BYTES);
      } finally {
        fileIo.closeSync(file);
      }
    } catch {
      // A failed close must not grant write access to a snapshot the caller never received.
      throw new Error('Studio snapshot read failed');
    }
    const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true, fatal: true });
    const snapshot = JSON.parse(decoder.decodeToString(bytes)) as CharacterStudioSnapshot;
    validateSnapshot(snapshot);
    this.loadedPath = path;
    return snapshot;
  }

  save(context: common.UIAbilityContext, snapshot: CharacterStudioSnapshot): Promise<void> {
    const dir = this.dirPath(context);
    const target = this.statePath(context);
    const op = async (): Promise<void> => {
      if (this.loadedPath !== target) throw new Error('Studio must be read successfully before saving');
      validateSnapshot(snapshot);
      const bytes = new util.TextEncoder().encodeInto(JSON.stringify(snapshot));
      if (bytes.byteLength > MAX_STUDIO_STATE_BYTES) throw new Error('STUDIO_SIZE_LIMIT');
      await ensureNativeDirectory(dir);
      const tmp = `${target}.tmp`;
      try {
        writeStudioBytes(tmp, bytes, true);
        fileIo.renameSync(tmp, target);
      } catch (error) {
        await fileIo.unlink(tmp).catch(() => {});
        throw error as Error;
      }
    };
    this.writeQueue = this.writeQueue.then(op, op);
    return this.writeQueue;
  }

  async flush(): Promise<void> {
    await this.writeQueue;
  }

  async saveAvatarBytes(context: common.UIAbilityContext, bytes: Uint8Array, ext: string = 'png'): Promise<string> {
    if (bytes.length === 0 || bytes.length > MAX_AVATAR_BYTES) throw new Error('Invalid Studio avatar size');
    const dir = this.avatarsDir(context);
    await ensureNativeDirectory(dir);
    const cleanExt = (ext === 'jpg' || ext === 'jpeg' || ext === 'webp' || ext === 'png') ? ext : 'png';
    const target = `${dir}/avatar_${generateStudioId()}.${cleanExt}`;
    try {
      writeStudioBytes(target, bytes, true);
      return target;
    } catch (error) {
      await fileIo.unlink(target).catch(() => {});
      throw error as Error;
    }
  }

  async readFileBytesFromUri(uri: string, maxBytes: number = 16 * 1024 * 1024): Promise<Uint8Array | undefined> {
    try {
      const file = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
      try {
        return readExactBytes(file.fd, fileIo.statSync(file.fd).size, maxBytes);
      } finally {
        fileIo.closeSync(file);
      }
    } catch {
      return undefined;
    }
  }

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

  async exportJsonToPicker(context: common.UIAbilityContext, json: string, suggestedFileName: string): Promise<boolean> {
    const bytes = new util.TextEncoder().encodeInto(json);
    if (bytes.byteLength > MAX_STUDIO_BACKUP_BYTES) throw new Error('工作室备份超过 64 MiB，请分项目导出');
    const docPicker = new picker.DocumentViewPicker(context);
    const saveOpts = new picker.DocumentSaveOptions();
    saveOpts.newFileNames = [suggestedFileName];
    saveOpts.fileSuffixChoices = ['JSON 文件|.json'];
    const uris = await docPicker.save(saveOpts);
    if (!uris || uris.length === 0) return false;
    writeStudioBytes(uris[0], bytes, false);
    return true;
  }
}
