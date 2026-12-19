/**
 * 模块职责：持久化管理聊天输入栏（Composer）按会话隔离的未发送文本草稿与已选附件列表（`nuwa-native-drafts.json`）。
 * 调用链与依赖：
 * - 上游由聊天主页输入栏防抖保存、冷启动恢复及会话删除清理逻辑调用；
 * - 下游依赖 `@kit.CoreFileKit`（`fileIo` 临时文件写入、`fsync`、原子 `rename` 与父目录 `fsync`）及 `NativeChatAttachments.ets`。
 * 核心约束：
 * 1. 单队列串行与损坏隔离：所有读写通过 `pendingStorage` 串行执行；若磁盘草稿文件 JSON 损坏或版本不匹配，自动将其重命名为 `.corrupt` 隔离并返回空草稿列表，绝不阻塞主界面启动。
 * 2. 容量与编码边界：单个会话草稿最多关联 `MAX_DRAFT_FILES`（50 个）合法附件；按 64K 字符分块并规避 UTF-16 代理对拆裂后落盘，空文本且无附件的条目自动剔除不落盘。
 */
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { NativeAttachment } from './NativeChatAttachments';

const DRAFT_FILE = 'nuwa-native-drafts.json';
const STORAGE_VERSION = 1;
const FILE_NOT_FOUND = 13900002;
const MAX_DRAFT_FILES = 50;
const SNAPSHOT_CHUNK_CHARS = 64 * 1024;
const LOCAL_ATTACHMENT_ID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;

/** 单条持久化的输入栏草稿记录（`sessionId === null` 代表尚未落库的新建空白对话草稿）。 */
export interface NativeStoredDraft {
  sessionId: string | null;
  text: string;
  files: NativeAttachment[];
}

interface NativeDraftDocument {
  version: number;
  drafts: NativeStoredDraft[];
}

let pendingStorage: Promise<void> = Promise.resolve();

function queueStorageOperation<T>(operation: () => Promise<T>): Promise<T> {
  const result = pendingStorage.then<T>(operation);
  pendingStorage = result.then<void, void>(() => {}, () => {});
  return result;
}

function validAttachment(item: NativeAttachment): boolean {
  return !!item && typeof item.id === 'string' && !!item.id && typeof item.name === 'string' &&
    Number.isSafeInteger(item.size) && item.size >= 0 && typeof item.isImage === 'boolean' &&
    typeof item.mimeType === 'string' && (item.purpose === null || item.purpose === 'rich_layout_recognition' ||
    item.purpose === 'user_data') && Number.isFinite(item.createdAt) && item.createdAt >= 0 &&
    item.createdAt <= 8_640_000_000_000_000 && (item.serverId === null || typeof item.serverId === 'string') &&
    (item.serverBinding === undefined || typeof item.serverBinding === 'string') &&
    (item.archiveId === undefined || (typeof item.archiveId === 'string' && !!item.archiveId)) &&
    (item.excludeFromMemory === undefined || typeof item.excludeFromMemory === 'boolean') &&
    (item.nativeAvifPreview === undefined || typeof item.nativeAvifPreview === 'boolean') &&
    typeof item.local === 'boolean' && (!item.local || LOCAL_ATTACHMENT_ID.test(item.id));
}

function storedAttachment(item: NativeAttachment): NativeAttachment {
  return {
    id: item.id, name: item.name, size: item.size, isImage: item.isImage, mimeType: item.mimeType,
    purpose: item.purpose, createdAt: item.createdAt, serverId: item.serverId, serverBinding: item.serverBinding,
    archiveId: item.archiveId, excludeFromMemory: item.excludeFromMemory, nativeAvifPreview: item.nativeAvifPreview, local: item.local,
  };
}

function normalizeDrafts(drafts: NativeStoredDraft[]): NativeStoredDraft[] {
  const normalized: NativeStoredDraft[] = [];
  const sessionIds = new Set<string | null>();
  for (const draft of drafts) {
    if (!draft || (draft.sessionId !== null && (typeof draft.sessionId !== 'string' || !draft.sessionId)) ||
      sessionIds.has(draft.sessionId) || typeof draft.text !== 'string' || !Array.isArray(draft.files) ||
      draft.files.length > MAX_DRAFT_FILES) {
      throw new Error('Invalid native composer draft');
    }
    sessionIds.add(draft.sessionId);
    const fileIds = new Set<string>();
    for (const file of draft.files) {
      if (!validAttachment(file) || fileIds.has(file.id)) {
        throw new Error('Invalid native composer draft attachment');
      }
      fileIds.add(file.id);
    }
    if (draft.text || draft.files.length > 0) {
      normalized.push({ sessionId: draft.sessionId, text: draft.text, files: draft.files.map(storedAttachment) });
    }
  }
  return normalized;
}

async function quarantineCorruptDrafts(path: string): Promise<void> {
  const backupPath = `${path}.corrupt`;
  await fileIo.unlink(backupPath).catch(() => {});
  await fileIo.rename(path, backupPath).catch(async () => {
    await fileIo.unlink(path).catch(() => {});
  });
}

function salvageDrafts(drafts: NativeStoredDraft[]): NativeStoredDraft[] {
  const sessionIds = new Set<string | null>();
  const normalized: NativeStoredDraft[] = [];
  for (const draft of drafts) {
    if (!draft || (draft.sessionId !== null && (typeof draft.sessionId !== 'string' || !draft.sessionId)) ||
      typeof draft.text !== 'string' || !Array.isArray(draft.files) || sessionIds.has(draft.sessionId)) {
      continue;
    }
    sessionIds.add(draft.sessionId);
    const fileIds = new Set<string>();
    const validFiles: NativeAttachment[] = [];
    for (const file of draft.files) {
      if (validFiles.length >= MAX_DRAFT_FILES) break;
      if (!validAttachment(file) || fileIds.has(file.id)) {
        continue;
      }
      fileIds.add(file.id);
      validFiles.push(storedAttachment(file));
    }
    if (draft.text || validFiles.length > 0) {
      normalized.push({ sessionId: draft.sessionId, text: draft.text, files: validFiles });
    }
  }
  return normalized;
}

async function readDrafts(path: string): Promise<NativeStoredDraft[]> {
  let raw: string;
  try {
    raw = await fileIo.readText(path);
  } catch (error) {
    if ((error as BusinessError).code === FILE_NOT_FOUND) {
      return [];
    }
    throw error as Error;
  }
  try {
    const document = JSON.parse(raw) as NativeDraftDocument;
    if (!document || document.version !== STORAGE_VERSION || !Array.isArray(document.drafts)) {
      await quarantineCorruptDrafts(path);
      return [];
    }
    return salvageDrafts(document.drafts);
  } catch {
    await quarantineCorruptDrafts(path);
    return [];
  }
}

async function syncParentDirectory(path: string): Promise<void> {
  const slash = path.lastIndexOf('/');
  if (slash <= 0) return;
  try {
    const dir = await fileIo.open(path.slice(0, slash), fileIo.OpenMode.READ_ONLY | fileIo.OpenMode.DIR);
    try {
      await fileIo.fsync(dir.fd);
    } finally {
      await fileIo.close(dir);
    }
  } catch {
    // Best-effort directory fsync.
  }
}

async function writeDrafts(path: string, snapshot: string): Promise<void> {
  const temporaryPath = `${path}.tmp`;
  try {
    const file = await fileIo.open(temporaryPath,
      fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      const encoder = new util.TextEncoder();
      let start = 0;
      while (start < snapshot.length) {
        let end = Math.min(snapshot.length, start + SNAPSHOT_CHUNK_CHARS);
        const last = snapshot.charCodeAt(end - 1);
        if (end < snapshot.length && last >= 0xd800 && last <= 0xdbff) {
          end--;
        }
        const encoded = encoder.encodeInto(snapshot.slice(start, end));
        let remaining = encoded.buffer.slice(encoded.byteOffset, encoded.byteOffset + encoded.byteLength) as ArrayBuffer;
        while (remaining.byteLength > 0) {
          const written = await fileIo.write(file.fd, remaining);
          if (written <= 0) {
            throw new Error('Could not write native composer drafts');
          }
          remaining = remaining.slice(written);
        }
        start = end;
      }
      await fileIo.fsync(file.fd);
    } finally {
      await fileIo.close(file);
    }
    await fileIo.rename(temporaryPath, path);
    await syncParentDirectory(path);
  } catch (error) {
    await fileIo.unlink(temporaryPath).catch(() => {});
    throw error as Error;
  }
}

/** 等待当前已入队的所有输入栏草稿文件读写操作全部落盘完成。 */
export function flushNativeDraftStorage(): Promise<void> {
  return pendingStorage;
}

/**
 * 原生输入栏草稿持久化存储门面。
 */
export class NativeDraftStorage {
  /** 从沙箱读取并抢救性过滤所有有效的会话草稿列表。 */
  load(context: common.UIAbilityContext): Promise<NativeStoredDraft[]> {
    const path = `${context.filesDir}/${DRAFT_FILE}`;
    return queueStorageOperation(() => readDrafts(path));
  }

  /** 强校验并原子覆盖保存当前全部非空输入栏草稿快照。 */
  async save(context: common.UIAbilityContext, drafts: NativeStoredDraft[]): Promise<void> {
    const path = `${context.filesDir}/${DRAFT_FILE}`;
    const document: NativeDraftDocument = { version: STORAGE_VERSION, drafts: normalizeDrafts(drafts) };
    const snapshot = JSON.stringify(document);
    return queueStorageOperation(() => writeDrafts(path, snapshot));
  }
}
