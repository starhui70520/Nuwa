import { common } from '@kit.AbilityKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { ensureNativeDirectory } from './NativeFileSystem';
import {
  CharacterStudioSnapshot,
  createEmptyStudioSnapshot,
  generateStudioId,
} from './NativeCharacterStudio';

const STUDIO_DIR_NAME = 'nuwa-character-studio';
const STUDIO_STATE_FILE = 'studio-state.json';
const STUDIO_AVATARS_DIR = 'avatars';

export class NativeCharacterStudioStorage {
  private writeQueue: Promise<void> = Promise.resolve();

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
    const path = this.statePath(context);
    try {
      if (!fileIo.accessSync(path)) {
        return createEmptyStudioSnapshot();
      }
      const stat = fileIo.statSync(path);
      if (stat.size <= 0 || stat.size > 32 * 1024 * 1024) {
        return createEmptyStudioSnapshot();
      }
      const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      try {
        const buf = new ArrayBuffer(stat.size);
        const readLen = fileIo.readSync(file.fd, buf);
        const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
        const text = decoder.decodeToString(new Uint8Array(buf, 0, readLen));
        const parsed = JSON.parse(text) as CharacterStudioSnapshot;
        return {
          version: typeof parsed.version === 'number' ? parsed.version : 1,
          characters: Array.isArray(parsed.characters) ? parsed.characters : [],
          creationGroups: Array.isArray(parsed.creationGroups) ? parsed.creationGroups : [],
          worldbookEntries: Array.isArray(parsed.worldbookEntries) ? parsed.worldbookEntries : [],
          bindings: Array.isArray(parsed.bindings) ? parsed.bindings : [],
          invocations: Array.isArray(parsed.invocations) ? parsed.invocations : [],
        };
      } finally {
        fileIo.closeSync(file);
      }
    } catch {
      return createEmptyStudioSnapshot();
    }
  }

  save(context: common.UIAbilityContext, snapshot: CharacterStudioSnapshot): Promise<void> {
    const json = JSON.stringify(snapshot);
    const dir = this.dirPath(context);
    const target = this.statePath(context);
    const op = async (): Promise<void> => {
      ensureNativeDirectory(dir);
      const tmp = `${target}.tmp`;
      const encoder = new util.TextEncoder();
      const bytes = encoder.encodeInto(json);
      const file = fileIo.openSync(tmp, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(file.fd, bytes.buffer);
        fileIo.fsyncSync(file.fd);
      } finally {
        fileIo.closeSync(file);
      }
      fileIo.renameSync(tmp, target);
    };
    this.writeQueue = this.writeQueue.then(op, op);
    return this.writeQueue;
  }

  async flush(): Promise<void> {
    await this.writeQueue;
  }

  saveAvatarBytes(context: common.UIAbilityContext, bytes: Uint8Array, ext: string = 'png'): string | undefined {
    if (bytes.length === 0) return undefined;
    try {
      const dir = this.avatarsDir(context);
      ensureNativeDirectory(dir);
      const cleanExt = (ext === 'jpg' || ext === 'jpeg' || ext === 'webp' || ext === 'png') ? ext : 'png';
      const target = `${dir}/avatar_${generateStudioId()}.${cleanExt}`;
      const file = fileIo.openSync(target, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        const sliced = bytes.byteOffset === 0 && bytes.byteLength === bytes.buffer.byteLength
          ? bytes.buffer
          : bytes.slice().buffer;
        fileIo.writeSync(file.fd, sliced);
        fileIo.fsyncSync(file.fd);
      } finally {
        fileIo.closeSync(file);
      }
      return target;
    } catch {
      return undefined;
    }
  }

  async readFileBytesFromUri(uri: string, maxBytes: number = 16 * 1024 * 1024): Promise<Uint8Array | undefined> {
    try {
      const file = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
      try {
        const stat = fileIo.statSync(file.fd);
        const size = Math.min(stat.size, maxBytes);
        if (size <= 0) return undefined;
        const buf = new ArrayBuffer(size);
        const readLen = fileIo.readSync(file.fd, buf);
        return new Uint8Array(buf, 0, readLen);
      } finally {
        fileIo.closeSync(file);
      }
    } catch {
      return undefined;
    }
  }

  async exportJsonToPicker(context: common.UIAbilityContext, json: string, suggestedFileName: string): Promise<boolean> {
    const docPicker = new picker.DocumentViewPicker(context);
    const saveOpts = new picker.DocumentSaveOptions();
    saveOpts.newFileNames = [suggestedFileName];
    saveOpts.fileSuffixChoices = ['JSON 文件|.json'];
    const uris = await docPicker.save(saveOpts);
    if (!uris || uris.length === 0) return false;
    const encoder = new util.TextEncoder();
    const bytes = encoder.encodeInto(json);
    const file = fileIo.openSync(uris[0], fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(file.fd, bytes.buffer);
      fileIo.fsyncSync(file.fd);
    } finally {
      fileIo.closeSync(file);
    }
    return true;
  }
}
