/**
 * 模块职责：面向 HarmonyOS ArkTS 的安全、流式、有界内存 ZIP 容器读写引擎与 DOCX（`word/document.xml`）纯文本摘要提取器。
 * 调用链与依赖：
 * - 上游：由 `NativeChatBackup.ets`、`NativeBackupFiles.ets`、`NativeBackupIndex.ets`、`NativeBackupOutput.ets`、`NativeChatAttachments.ets`（DOCX 附件解析）及 `HistoryMigration.ets` 调用；
 * - 下游：依赖 `@kit.BasicServicesKit`（`zlib` 原始 DEFLATE 解压）、`@kit.ArkTS`（UTF-8 编解码）、`./NativeDevicePerf`（`yieldNativeTurn`）与 `./NativeDocumentExcerpt`。
 * 核心约束：
 * 1. 防 ZIP 炸弹与目录欺骗：单卷归档与累计展开大小上限 `< 4 GiB`（仅支持条目数突破 65535 的 Count-only ZIP64，拒绝 64 位偏移/成员尺寸与多卷包），最多 `500,000` 条目，中央目录上限 `64 MiB`，路径总字节上限 `32 MiB`，单条目内存读取上限 `64 MiB`；严格校验中央目录与本地文件头一致性、Data Descriptor 及解压后实际字节数与四表加速 CRC32；
 * 2. 路径穿越与编码防护：`backupPath` 强制 NFC 归一化，拒绝空路径、盘符、反斜杠、NUL、`.` / `..` 段、符号链接属性以及未置 UTF-8 标志却含非 ASCII 字节的条目名；
 * 3. 容错与诊断：`probeBackupHeader` 识别 0 字节空文件、过期下载产生的 HTML 错误页、RAR/7z、前置 SFX/包装头（256KiB 内扫描 `PK\x03\x04`）；仅当尾部 EOCD 缺失（且非中央目录校验失败）时对不超过 4096 条目的小型传统 ZIP32 启用顺序本地头恢复扫描；
 * 4. 恒定内存写入：`NativeBackupZipWriter` 采用 STORED + Data Descriptor 模式流式写出，一旦某条目写入中途抛错则永久封死 `ended = true`，严禁封尾发布残缺归档。
 */
import { boundedNativeExcerpt } from './NativeDocumentExcerpt';
import { util } from '@kit.ArkTS';
import { zlib } from '@kit.BasicServicesKit';
import { yieldNativeTurn } from './NativeDevicePerf';

/** 备份输入文件首部魔数与文本特征嗅探分类结果。 */
export type BackupHeaderKind = 'empty' | 'zip' | 'zip_with_preamble' | 'json' | 'html' | 'rar' | '7z' | 'unknown';

/** 备份文件头部探测结果，包含类型、总字节数、前 8 字节十六进制魔数与首个 `PK\x03\x04` 偏移。 */
export interface BackupHeaderProbe {
  kind: BackupHeaderKind;
  sizeBytes: number;
  magicHex: string;
  zipStartOffset: number;
}

/** 内存态完整 ZIP 条目（名称 + 解压后字节数组）。 */
export interface NativeBackupZipEntry {
  name: string;
  data: Uint8Array;
}

/** 支持按偏移量与长度随机异步读取的备份字节源抽象。 */
export interface NativeBackupZipInput {
  size: number;
  read: (offset: number, length: number) => Promise<Uint8Array>;
}

/** 流式遍历时的单个 ZIP 文件条目句柄，调用 `consume` 触发边解压边校验 CRC32 的分块消费。 */
export interface NativeBackupZipStreamEntry {
  name: string;
  size: number;
  crc: number;
  consume: (write: (chunk: Uint8Array) => Promise<void>) => Promise<void>;
}

interface DirectoryEntry {
  name: string;
  nameBytes: Uint8Array;
  flags: number;
  method: number;
  crc: number;
  compressedSize: number;
  size: number;
  offset: number;
}

interface FallbackDirectory {
  entries: DirectoryEntry[];
  offset: number;
}

interface DirectoryBounds {
  count: number;
  start: number;
  size: number;
  prefix: number;
}

interface DirectoryRecord {
  entry: DirectoryEntry;
  next: number;
  fingerprint: number;
}

/** 流式 ZIP 条目访问回调签名。 */
export type NativeZipVisitor = (entry: NativeBackupZipStreamEntry) => Promise<void>;

/** 已完成目录索引的 ZIP 读取器句柄（`complete === false` 表示由缺失尾部 EOCD 的本地头回退恢复）。 */
export interface NativeBackupZipReader {
  complete: boolean;
  count: number;
  read: (visit: NativeZipVisitor) => Promise<void>;
}

/** 目录预检器：在读取载荷前审视条目名与大小，返回 `true` 可将该条目调度至优先批次（如先读元数据/索引）。 */
export type NativeZipInspector = (name: string, size: number) => boolean;

const ZIP64_SIZE = 0xffffffff;
const ZIP64_COUNT = 0xffff;
const ZIP64_END = 0x06064b50;
const ZIP64_LOCATOR = 0x07064b50;
const ZIP64_TAIL_LENGTH = 56 + 20;
const MAX_END_RECORD_BYTES = 22 + 0xffff;
const MAX_ARCHIVE_ENTRIES = 500_000;
const MAX_DIRECTORY_BYTES = 64 * 1024 * 1024;
const MAX_NAME_BYTES = 32 * 1024 * 1024;
// A missing central directory is salvageable only for small legacy ZIP32 exports.
const MAX_RECOVERY_ENTRIES = 4096;
export const MAX_BACKUP_BYTES = 64 * 1024 * 1024;
export const MAX_BACKUP_ENTRY_BYTES = 64 * 1024 * 1024;
// Count-only ZIP64. No multi-volume archives, 64-bit member lengths or 64-bit offsets.
export const MAX_FILE_BACKUP_BYTES = ZIP64_SIZE - 1;
const CHUNK_BYTES = 256 * 1024;
const INFLATE_INPUT_CHUNK_BYTES = 64 * 1024;
const LOCAL_HEADER_PREFETCH_EXTRA = 64;
const EMPTY_ARRAY_BUFFER = new ArrayBuffer(0);
// A JSON escape can occupy six bytes per UTF-16 code unit.
const TEXT_CHUNK_CHARS = 32 * 1024;
const LOCAL_HEADER = 0x04034b50;
const CENTRAL_HEADER = 0x02014b50;
const END_HEADER = 0x06054b50;
const DESCRIPTOR_HEADER = 0x08074b50;
const UTF8_FLAG = 0x800;
const DESCRIPTOR_FLAG = 8;
const STORED = 0;
const DEFLATE = 8;

const CRC_TABLE0 = new Uint32Array(256);
const CRC_TABLE1 = new Uint32Array(256);
const CRC_TABLE2 = new Uint32Array(256);
const CRC_TABLE3 = new Uint32Array(256);
for (let index = 0; index < 256; index++) {
  let value = index;
  for (let bit = 0; bit < 8; bit++) {
    value = (value >>> 1) ^ ((value & 1) ? 0xedb88320 : 0);
  }
  CRC_TABLE0[index] = value >>> 0;
}
for (let index = 0; index < 256; index++) {
  const t1 = (CRC_TABLE0[index] >>> 8) ^ CRC_TABLE0[CRC_TABLE0[index] & 0xff];
  const t2 = (t1 >>> 8) ^ CRC_TABLE0[t1 & 0xff];
  const t3 = (t2 >>> 8) ^ CRC_TABLE0[t2 & 0xff];
  CRC_TABLE1[index] = t1 >>> 0;
  CRC_TABLE2[index] = t2 >>> 0;
  CRC_TABLE3[index] = t3 >>> 0;
}

/** 基于 Slicing-by-4 查表法的增量 CRC32 累加器。 */
function accumulateCrc(crc: number, data: Uint8Array): number {
  let c = crc;
  let i = 0;
  const end4 = data.length - 3;
  while (i < end4) {
    c ^= data[i] | (data[i + 1] << 8) | (data[i + 2] << 16) | (data[i + 3] << 24);
    c = CRC_TABLE3[c & 0xff] ^ CRC_TABLE2[(c >>> 8) & 0xff] ^
      CRC_TABLE1[(c >>> 16) & 0xff] ^ CRC_TABLE0[c >>> 24];
    i += 4;
  }
  while (i < data.length) {
    c = (c >>> 8) ^ CRC_TABLE0[(c ^ data[i++]) & 0xff];
  }
  return c;
}

const SHARED_TEXT_ENCODER = new util.TextEncoder();
const SHARED_TEXT_DECODER = util.TextDecoder.create('utf-8', { fatal: true });

function completeCrc(crc: number): number {
  return (crc ^ 0xffffffff) >>> 0;
}

function crc32(data: Uint8Array): number {
  return completeCrc(accumulateCrc(0xffffffff, data));
}

/** 流式增量 CRC32 与累计字节长度校验器（供旁路索引写回自检等场景使用）。 */
export class NativeBackupChecksum {
  private running: number = 0xffffffff;
  size: number = 0;

  append(chunk: Uint8Array): void {
    this.running = accumulateCrc(this.running, chunk);
    this.size += chunk.length;
  }

  value(): number {
    return completeCrc(this.running);
  }
}

/** 计算单段 `Uint8Array` 的标准无符号 32 位 CRC32 值。 */
export function backupZipChecksum(data: Uint8Array): number {
  return crc32(data);
}

function invalidZip(): never {
  throw new Error('该导出压缩包不完整或已损坏（无法读取尾部目录，常见于下载中断或文件截断）。导出包本身可重复使用，请重新下载完整 ZIP 或使用「一键迁移」。');
}

function toHexByte(b: number): string {
  const digits = '0123456789abcdef';
  return digits.charAt((b >>> 4) & 0x0f) + digits.charAt(b & 0x0f);
}

/** 将头部探测结果格式化为可读诊断摘要字符串（`size=... type=... magic=...`）。 */
export function formatBackupHeaderDiagnostic(probe: BackupHeaderProbe): string {
  return 'size=' + probe.sizeBytes.toString() + ' type=' + probe.kind + ' magic=' + probe.magicHex;
}

/**
 * 探测输入备份流的文件类型与前置偏移：识别空文件、标准 ZIP、RAR、7z、UTF-8 JSON、HTML 错误页，以及 256KiB 范围内带前置字节的内嵌 ZIP。
 */
export async function probeBackupHeader(input: NativeBackupZipInput): Promise<BackupHeaderProbe> {
  const size = Number.isSafeInteger(input.size) && input.size > 0 ? input.size : 0;
  if (size <= 0) {
    return { kind: 'empty', sizeBytes: 0, magicHex: '', zipStartOffset: 0 };
  }
  const headLen = Math.min(size, 512);
  const head = await input.read(0, headLen);
  if (head.length <= 0) {
    return { kind: 'empty', sizeBytes: 0, magicHex: '', zipStartOffset: 0 };
  }
  let magicHex = '';
  const magicCount = Math.min(head.length, 8);
  for (let i = 0; i < magicCount; i++) {
    magicHex += toHexByte(head[i]);
  }
  if (head.length >= 4 && head[0] === 0x50 && head[1] === 0x4b &&
    ((head[2] === 0x03 && head[3] === 0x04) || (head[2] === 0x05 && head[3] === 0x06))) {
    return { kind: 'zip', sizeBytes: size, magicHex: magicHex, zipStartOffset: 0 };
  }
  if (head.length >= 4 && head[0] === 0x52 && head[1] === 0x61 && head[2] === 0x72 && head[3] === 0x21) {
    return { kind: 'rar', sizeBytes: size, magicHex: magicHex, zipStartOffset: 0 };
  }
  if (head.length >= 6 && head[0] === 0x37 && head[1] === 0x7a && head[2] === 0xbc &&
    head[3] === 0xaf && head[4] === 0x27 && head[5] === 0x1c) {
    return { kind: '7z', sizeBytes: size, magicHex: magicHex, zipStartOffset: 0 };
  }

  let idx = 0;
  if (head.length >= 3 && head[0] === 0xef && head[1] === 0xbb && head[2] === 0xbf) {
    idx = 3;
  }
  while (idx < head.length && (head[idx] === 0x20 || head[idx] === 0x09 || head[idx] === 0x0a || head[idx] === 0x0d)) {
    idx++;
  }
  if (idx < head.length) {
    const ch = head[idx];
    if (ch === 0x7b || ch === 0x5b) { // '{' or '['
      return { kind: 'json', sizeBytes: size, magicHex: magicHex, zipStartOffset: 0 };
    }
    if (ch === 0x3c) { // '<'
      const end = Math.min(head.length, idx + 64);
      let snippet = '';
      for (let i = idx; i < end; i++) {
        snippet += String.fromCharCode(head[i]);
      }
      const lower = snippet.toLowerCase();
      if (lower.startsWith('<!doctype') || lower.startsWith('<html') || lower.startsWith('<head') ||
        lower.startsWith('<body') || lower.startsWith('<?xml') || lower.startsWith('<error') ||
        lower.startsWith('<script')) {
        return { kind: 'html', sizeBytes: size, magicHex: magicHex, zipStartOffset: 0 };
      }
    }
  }

  // Scan up to 256 KB for embedded PK\x03\x04 local header (preamble / SFX / wrapper prefix)
  const scanLimit = Math.min(size, 256 * 1024);
  if (scanLimit >= 4) {
    const scanChunk = await input.read(0, scanLimit);
    for (let i = 0; i <= scanChunk.length - 4; i++) {
      if (scanChunk[i] === 0x50 && scanChunk[i + 1] === 0x4b &&
        scanChunk[i + 2] === 0x03 && scanChunk[i + 3] === 0x04) {
        return {
          kind: i === 0 ? 'zip' : 'zip_with_preamble',
          sizeBytes: size,
          magicHex: magicHex,
          zipStartOffset: i,
        };
      }
    }
  }
  return { kind: 'unknown', sizeBytes: size, magicHex: magicHex, zipStartOffset: 0 };
}

/**
 * 当小型传统 ZIP32 归档缺失尾部 EOCD（或尾部跟有超长附加字节）时，按序扫描 `PK\x03\x04` 本地文件头重建目录。
 */
async function scanLocalDirectoryFallback(input: NativeBackupZipInput, startOffset: number,
  limit?: number): Promise<FallbackDirectory> {
  const entries: DirectoryEntry[] = [];
  const names = new Set<string>();
  let cursor = startOffset;
  let central = false;
  let nameBytesTotal = 0;
  let total = 0;
  let lastYieldAt = Date.now();
  while (cursor + 30 <= input.size) {
    if (entries.length > 0 && (entries.length & 0x3f) === 0 && Date.now() - lastYieldAt >= 16) {
      await yieldNativeTurn();
      lastYieldAt = Date.now();
    }
    const header = await checkedRead(input, cursor, 30);
    const view = viewOf(header);
    const signature = view.getUint32(0, true);
    if (signature === CENTRAL_HEADER) {
      central = true;
      break;
    }
    if (signature !== LOCAL_HEADER) return invalidZip();
    const flags = view.getUint16(6, true);
    const method = view.getUint16(8, true);
    const crc = view.getUint32(14, true);
    const compressedSize = view.getUint32(18, true);
    const size = view.getUint32(22, true);
    const nameLen = view.getUint16(26, true);
    const extraLen = view.getUint16(28, true);
    const nameStart = cursor + 30;
    const payloadStart = nameStart + nameLen + extraLen;
    if (entries.length >= MAX_RECOVERY_ENTRIES) return invalidZip();
    nameBytesTotal += nameLen;
    if (nameBytesTotal > MAX_NAME_BYTES) return fileBackupTooLarge();
    if (!nameLen || (flags & ~(UTF8_FLAG | DESCRIPTOR_FLAG | 6)) !== 0 || payloadStart > input.size ||
      (method !== STORED && method !== DEFLATE) || size === ZIP64_SIZE || compressedSize === ZIP64_SIZE ||
      ((flags & DESCRIPTOR_FLAG) !== 0 && compressedSize === 0 && size === 0)) return invalidZip();
    const payloadEnd = payloadStart + compressedSize;
    if (payloadEnd < payloadStart || payloadEnd > input.size) return invalidZip();
    const nameBytes = (await checkedRead(input, nameStart, nameLen)).slice();
    if (!(flags & UTF8_FLAG) && nameBytes.some((byte: number): boolean => byte >= 128)) return invalidZip();
    const name = backupPath(backupText(nameBytes));
    const identity = name.endsWith('/') ? name.slice(0, -1) : name;
    if (names.has(identity) || (method === STORED && compressedSize !== size) ||
      (name.endsWith('/') && size !== 0)) {
      return invalidZip();
    }
    names.add(identity);
    entries.push({
      name: name,
      nameBytes: nameBytes,
      flags: flags,
      method: method,
      crc: crc,
      compressedSize: compressedSize,
      size: size,
      offset: cursor,
    });
    total += size;
    if (total > MAX_FILE_BACKUP_BYTES) return fileBackupTooLarge();
    if (limit !== undefined && total > limit) {
      return tooLarge();
    }
    cursor = payloadEnd;
    if ((flags & DESCRIPTOR_FLAG) !== 0 && cursor + 12 <= input.size) {
      const desc = await checkedRead(input, cursor, Math.min(16, input.size - cursor));
      if (desc.length >= 16 && viewOf(desc).getUint32(0, true) === DESCRIPTOR_HEADER) {
        cursor += 16;
      } else {
        cursor += 12;
      }
    }
  }
  // Only a missing ZIP tail is recoverable. A partial local header or body is
  // never proof that the preceding subset was the complete backup.
  if (!central && cursor !== input.size) return invalidZip();
  return { entries: entries, offset: cursor };
}

function tooLarge(): never {
  throw new Error('暂不支持超过 64 MB 的历史备份。');
}

function fileBackupTooLarge(): never {
  throw new Error('单卷备份或展开数据需小于 4 GiB，最多 50 万个条目，目录和路径总量分别限制为 64 MiB 和 32 MiB。');
}

/** 将内存 `Uint8Array` 包装为零拷贝切片读取的 `NativeBackupZipInput`。 */
export function memoryBackupInput(data: Uint8Array): NativeBackupZipInput {
  return { size: data.byteLength, read: async (offset: number, length: number): Promise<Uint8Array> =>
    data.subarray(offset, offset + length) };
}

function viewOf(bytes: Uint8Array): DataView {
  return new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
}

async function checkedRead(input: NativeBackupZipInput, offset: number, length: number): Promise<Uint8Array> {
  if (offset < 0 || length < 0 || offset + length > input.size) {
    return invalidZip();
  }
  const data = await input.read(offset, length);
  return data.length === length ? data : invalidZip();
}

/** 使用模块级共享 `TextEncoder` 将字符串编码为 UTF-8 字节数组。 */
export function backupUtf8(value: string): Uint8Array {
  return SHARED_TEXT_ENCODER.encodeInto(value);
}

/** 使用模块级 `fatal: true` `TextDecoder` 将 UTF-8 字节严格解码为字符串（遇到非法序列抛错）。 */
export function backupText(bytes: Uint8Array): string {
  return SHARED_TEXT_DECODER.decodeToString(bytes);
}

/** 计算文本分块切分终点（确保不会在 UTF-16 高低代理对中间截断导致编码产生替换字符）。 */
function endOfTextChunk(text: string, start: number): number {
  const end = Math.min(start + TEXT_CHUNK_CHARS, text.length);
  const last = text.charCodeAt(end - 1);
  return end < text.length && last >= 0xd800 && last <= 0xdbff ? end - 1 : end;
}

async function writeBackupText(text: string, write: (chunk: Uint8Array) => Promise<void>,
  escape: boolean = false): Promise<void> {
  let start = 0;
  while (start < text.length) {
    const end = endOfTextChunk(text, start);
    const part = text.slice(start, end);
    await write(SHARED_TEXT_ENCODER.encodeInto(escape ? JSON.stringify(part).slice(1, -1) : part));
    start = end;
  }
}

/**
 * 低峰值内存流式 JSON 序列化器：先用随机 UUID 占位符抽离超过 32K 字符的超长字符串字段，再分块转义写出，避免在 ArkTS 堆中复制双份巨型会话字符串。
 */
export async function writeBackupJson(value: Object, write: (chunk: Uint8Array) => Promise<void>): Promise<void> {
  // Serialize the metadata separately so ArkTS never allocates a second full-size JSON string for long messages.
  const prefix = 'nuwa-' + util.generateRandomUUID(true) + '-';
  const longTexts: string[] = [];
  const json = JSON.stringify(value, (_key: string, item: Object): Object => {
    if (typeof item !== 'string' || item.length <= TEXT_CHUNK_CHARS) return item;
    const marker = prefix + longTexts.length.toString();
    longTexts.push(item);
    return marker;
  });
  let offset = 0;
  for (let index = 0; index < longTexts.length; index++) {
    const marker = '"' + prefix + index.toString() + '"';
    const position = json.indexOf(marker, offset);
    if (position < 0 || json.indexOf(marker, position + marker.length) >= 0) return invalidZip();
    await writeBackupText(json.slice(offset, position), write);
    await write(Uint8Array.of(34));
    await writeBackupText(longTexts[index], write, true);
    await write(Uint8Array.of(34));
    offset = position + marker.length;
  }
  await writeBackupText(json.slice(offset), write);
}

/** 归一化（NFC）并校验 ZIP 内部相对路径。反斜杠先折成斜杠，再拒绝空路径、盘符、NUL、`.` 或 `..`。 */
export function backupPath(value: string): string {
  const name = value.normalize('NFC').replace(/\\/g, '/');
  const trimmed = name.endsWith('/') ? name.slice(0, -1) : name;
  if (!trimmed || /^[A-Za-z]:/.test(trimmed) || trimmed.includes('\0') ||
    trimmed.split('/').some((part: string): boolean => !part || part === '.' || part === '..')) {
    invalidZip();
  }
  return name;
}

function validateExtra(view: DataView, start: number, end: number): void {
  let offset = start;
  while (offset < end) {
    if (offset + 4 > end || view.getUint16(offset, true) === 1) {
      invalidZip();
    }
    offset += 4 + view.getUint16(offset + 2, true);
  }
  if (offset !== end) {
    invalidZip();
  }
}

function locateEnd(view: DataView): number {
  const first = Math.max(0, view.byteLength - MAX_END_RECORD_BYTES);
  for (let i = view.byteLength - 22; i >= first; i--) {
    if (view.getUint32(i, true) === END_HEADER &&
      i + 22 + view.getUint16(i + 20, true) === view.byteLength) {
      return i;
    }
  }
  return -1;
}

// A cheap, bounded window for the many sub-kilobyte local headers in chat archives.
// Directory and local payloads have independent windows. A retained view never aliases
// mutable read buffers because each refill gets a fresh array from the input.
function cachedInput(input: NativeBackupZipInput): NativeBackupZipInput {
  let cachedAt = 0;
  let cached = new Uint8Array(0);
  const read = async (offset: number, length: number): Promise<Uint8Array> => {
    if (length >= CHUNK_BYTES) return checkedRead(input, offset, length);
    if (offset < cachedAt || offset + length > cachedAt + cached.length) {
      cached = await checkedRead(input, offset, Math.min(CHUNK_BYTES, input.size - offset));
      cachedAt = offset;
    }
    return cached.subarray(offset - cachedAt, offset - cachedAt + length);
  };
  return { size: input.size, read: read };
}

function narrowWord(view: DataView, offset: number): number {
  if (view.getUint32(offset + 4, true) !== 0) return fileBackupTooLarge();
  return view.getUint32(offset, true);
}

function validateDirectoryBounds(count: number, start: number, size: number, prefix: number): DirectoryBounds {
  if (count > MAX_ARCHIVE_ENTRIES || size > MAX_DIRECTORY_BYTES || start >= ZIP64_SIZE) {
    return fileBackupTooLarge();
  }
  if (count * 47 > size || start < prefix) return invalidZip();
  return { count: count, start: start, size: size, prefix: prefix };
}

async function readDirectoryBounds(input: NativeBackupZipInput, preamble: number): Promise<DirectoryBounds | undefined> {
  const tailOffset = Math.max(0, input.size - MAX_END_RECORD_BYTES - ZIP64_TAIL_LENGTH);
  const tail = viewOf(await checkedRead(input, tailOffset, input.size - tailOffset));
  const end = locateEnd(tail);
  if (end < 0) return undefined;
  const count = tail.getUint16(end + 10, true);
  const size = tail.getUint32(end + 12, true);
  const start = tail.getUint32(end + 16, true);
  if (tail.getUint16(end + 4, true) !== 0 || tail.getUint16(end + 6, true) !== 0 ||
    tail.getUint16(end + 8, true) !== count) return invalidZip();
  const centralEnd = start + size;
  const absoluteEnd = tailOffset + end;
  // Exactly 65,535 entries can also be written as a legacy ZIP32 archive.
  // We still require the declared count to consume the entire directory below.
  if (centralEnd === absoluteEnd || centralEnd + preamble === absoluteEnd) {
    return validateDirectoryBounds(count, absoluteEnd - size, size, absoluteEnd - centralEnd);
  }
  const record = end - ZIP64_TAIL_LENGTH;
  const locator = end - 20;
  if (record < 0 || tail.getUint32(locator, true) !== ZIP64_LOCATOR ||
    tail.getUint32(locator + 4, true) !== 0 || tail.getUint32(locator + 16, true) !== 1 ||
    tail.getUint32(record, true) !== ZIP64_END || narrowWord(tail, record + 4) !== 44 ||
    tail.getUint16(record + 14, true) !== 45 || tail.getUint32(record + 16, true) !== 0 ||
    tail.getUint32(record + 20, true) !== 0) return invalidZip();
  const total = narrowWord(tail, record + 32);
  const bytes = narrowWord(tail, record + 40);
  const offset = narrowWord(tail, record + 48);
  const prefix = tailOffset + record - offset - bytes;
  if ((prefix !== 0 && prefix !== preamble) || narrowWord(tail, locator + 8) !== offset + bytes ||
    narrowWord(tail, record + 24) !== total || (count !== ZIP64_COUNT && count !== total) ||
    (size !== ZIP64_SIZE && size !== bytes) || (start !== ZIP64_SIZE && start !== offset)) return invalidZip();
  return validateDirectoryBounds(total, offset + prefix, bytes, prefix);
}

async function directoryRecord(input: NativeBackupZipInput, bounds: DirectoryBounds,
  cursor: number): Promise<DirectoryRecord> {
  const end = bounds.start + bounds.size;
  if (cursor + 46 > end) return invalidZip();
  const header = await checkedRead(input, cursor, 46);
  const view = viewOf(header);
  if (view.getUint32(0, true) !== CENTRAL_HEADER) return invalidZip();
  const flags = view.getUint16(8, true);
  const method = view.getUint16(10, true);
  const length = view.getUint16(28, true);
  const metadataLength = length + view.getUint16(30, true);
  const next = cursor + 46 + metadataLength + view.getUint16(32, true);
  if (!length || next > end || (flags & ~(UTF8_FLAG | DESCRIPTOR_FLAG | 6)) !== 0 ||
    (method !== STORED && method !== DEFLATE) || view.getUint16(34, true) !== 0 ||
    ((view.getUint32(38, true) >>> 16) & 0xf000) === 0xa000) return invalidZip();
  const metadata = await checkedRead(input, cursor + 46, metadataLength);
  validateExtra(viewOf(metadata), length, metadataLength);
  const nameBytes = metadata.subarray(0, length);
  if (!(flags & UTF8_FLAG) && nameBytes.some((byte: number): boolean => byte >= 128)) return invalidZip();
  const name = backupPath(backupText(nameBytes));
  const entry: DirectoryEntry = {
    name: name, nameBytes: nameBytes, flags: flags, method: method,
    crc: view.getUint32(16, true), compressedSize: view.getUint32(20, true),
    size: view.getUint32(24, true), offset: view.getUint32(42, true) + bounds.prefix,
  };
  if (entry.offset + 30 + length + entry.compressedSize > bounds.start || entry.size === ZIP64_SIZE ||
    entry.compressedSize === ZIP64_SIZE || (method === STORED && entry.compressedSize !== entry.size) ||
    (name.endsWith('/') && entry.size !== 0)) return invalidZip();
  const fingerprint = accumulateCrc(accumulateCrc(0xffffffff, header), metadata) >>> 0;
  return { entry: entry, next: next, fingerprint: fingerprint };
}

/**
 * 紧凑 TypedArray 中央目录索引（每条目仅占 4 个 `uint32` 与 1 字节优先级标记），避免在恢复数十万历史条目时保留庞大的对象图。
 */
class DirectoryIndex {
  readonly positions: Uint32Array;
  readonly locals: Uint32Array;
  readonly fingerprints: Uint32Array;
  readonly order: Uint32Array;
  readonly priority: Uint8Array;
  hasPriority: boolean = false;

  constructor(count: number) {
    this.positions = new Uint32Array(count);
    this.locals = new Uint32Array(count);
    this.fingerprints = new Uint32Array(count);
    this.order = new Uint32Array(count);
    this.priority = new Uint8Array(count);
  }
}

async function indexDirectory(input: NativeBackupZipInput, bounds: DirectoryBounds,
  limit?: number, inspect?: NativeZipInspector): Promise<DirectoryIndex> {
  const positions = new DirectoryIndex(bounds.count);
  const names = new Set<string>();
  let cursor = bounds.start;
  let nameBytes = 0;
  let total = 0;
  let sorted = true;
  let lastYieldAt = Date.now();
  for (let i = 0; i < bounds.count; i++) {
    if ((i & 0xff) === 0 && Date.now() - lastYieldAt >= 16) {
      await yieldNativeTurn();
      lastYieldAt = Date.now();
    }
    const record = await directoryRecord(input, bounds, cursor);
    const entry = record.entry;
    nameBytes += entry.nameBytes.length;
    if (nameBytes > MAX_NAME_BYTES) return fileBackupTooLarge();
    const identity = entry.name.endsWith('/') ? entry.name.slice(0, -1) : entry.name;
    if (names.has(identity)) return invalidZip();
    names.add(identity);
    total += entry.size;
    if (limit !== undefined && total > limit) return tooLarge();
    if (total > MAX_FILE_BACKUP_BYTES) return fileBackupTooLarge();
    if (i > 0 && positions.locals[i - 1] >= entry.offset) sorted = false;
    positions.positions[i] = cursor;
    positions.locals[i] = entry.offset;
    positions.fingerprints[i] = record.fingerprint;
    positions.order[i] = i;
    if (inspect && inspect(entry.name, entry.size)) {
      positions.hasPriority = true;
      positions.priority[i] = 1;
    }
    cursor = record.next;
  }
  if (cursor !== bounds.start + bounds.size) return invalidZip();
  if (!sorted) {
    positions.order.sort((a: number, b: number): number => positions.locals[a] - positions.locals[b]);
    for (let i = 1; i < bounds.count; i++) {
      if (positions.locals[positions.order[i - 1]] === positions.locals[positions.order[i]]) return invalidZip();
    }
  }
  return positions;
}

async function visitIndexed(input: NativeBackupZipInput, bounds: DirectoryBounds, index: DirectoryIndex,
  visit: NativeZipVisitor): Promise<void> {
  const directory = cachedInput(input);
  const payloads = cachedInput(input);
  const output = new ArrayBuffer(CHUNK_BYTES);
  let lastYieldAt = Date.now();
  for (let phase = index.hasPriority ? 1 : 0; phase >= 0; phase--) {
    for (let i = 0; i < bounds.count; i++) {
      const position = index.order[i];
      if (index.priority[position] !== phase) continue;
      if ((i & 0x3f) === 0 && Date.now() - lastYieldAt >= 16) {
        await yieldNativeTurn();
        lastYieldAt = Date.now();
      }
      const record = await directoryRecord(directory, bounds, index.positions[position]);
      if (record.fingerprint !== index.fingerprints[position] ||
        record.entry.offset !== index.locals[position]) return invalidZip();
      const boundary = i + 1 < bounds.count ? index.locals[index.order[i + 1]] : bounds.start;
      await visitEntry(payloads, record.entry, boundary, output, visit);
    }
  }
}

async function verifyDescriptor(input: NativeBackupZipInput, entry: DirectoryEntry, dataEnd: number,
  boundary: number): Promise<void> {
  if (dataEnd + 12 > boundary) {
    invalidZip();
  }
  const view = viewOf(await checkedRead(input, dataEnd, Math.min(16, boundary - dataEnd)));
  const hasSignature = view.getUint32(0, true) === DESCRIPTOR_HEADER;
  const first = hasSignature ? 4 : 0;
  if (first + 12 > view.byteLength || view.getUint32(first, true) !== entry.crc ||
    view.getUint32(first + 4, true) !== entry.compressedSize || view.getUint32(first + 8, true) !== entry.size) {
    invalidZip();
  }
}

async function localData(input: NativeBackupZipInput, entry: DirectoryEntry, boundary: number): Promise<number> {
  if (entry.offset + 30 > boundary) {
    return invalidZip();
  }
  const prefetchLen = Math.min(boundary - entry.offset, 30 + entry.nameBytes.length + LOCAL_HEADER_PREFETCH_EXTRA);
  const head = await checkedRead(input, entry.offset, prefetchLen);
  const view = viewOf(head);
  const nameStart = entry.offset + 30;
  const nameLength = view.getUint16(26, true);
  const extraLength = view.getUint16(28, true);
  const start = nameStart + nameLength + extraLength;
  const end = start + entry.compressedSize;
  if (end > boundary || view.getUint32(0, true) !== LOCAL_HEADER ||
    view.getUint16(6, true) !== entry.flags || view.getUint16(8, true) !== entry.method ||
    nameLength !== entry.nameBytes.length) {
    return invalidZip();
  }
  const metaLen = nameLength + extraLength;
  const metadata = 30 + metaLen <= head.length ?
    head.subarray(30, 30 + metaLen) : await checkedRead(input, nameStart, metaLen);
  for (let i = 0; i < entry.nameBytes.length; i++) {
    if (entry.nameBytes[i] !== metadata[i]) {
      return invalidZip();
    }
  }
  if (extraLength > 0) {
    validateExtra(viewOf(metadata), nameLength, metadata.length);
  }
  const descriptor = (entry.flags & DESCRIPTOR_FLAG) !== 0;
  const crc = view.getUint32(14, true);
  const compressed = view.getUint32(18, true);
  const size = view.getUint32(22, true);
  if ((crc !== entry.crc && (!descriptor || crc !== 0)) ||
    (compressed !== entry.compressedSize && (!descriptor || compressed !== 0)) ||
    (size !== entry.size && (!descriptor || size !== 0))) {
    return invalidZip();
  }
  if (descriptor) {
    await verifyDescriptor(input, entry, end, boundary);
  }
  return start;
}

/** 使用 `@kit.BasicServicesKit` `zlib`（`-15` raw deflate 窗口）流式解压条目数据至共享 256KiB 输出缓冲区，严格校验输出总长度与流结束状态。 */
async function inflateRaw(input: NativeBackupZipInput, offset: number, entry: DirectoryEntry,
  write: (chunk: Uint8Array) => Promise<void>, output: ArrayBuffer): Promise<void> {
  const zip = await zlib.createZip();
  const stream: zlib.ZStream = {};
  if (await zip.inflateInit2(stream, -15) !== zlib.ReturnStatus.OK) {
    return invalidZip();
  }
  try {
    let pending: ArrayBuffer = EMPTY_ARRAY_BUFFER;
    let cursor = 0;
    let written = 0;
    let lastYieldAt = Date.now();
    while (true) {
      if (pending.byteLength === 0 && cursor < entry.compressedSize) {
        const chunk = await checkedRead(input, offset + cursor,
          Math.min(INFLATE_INPUT_CHUNK_BYTES, entry.compressedSize - cursor));
        pending = chunk.byteOffset === 0 && chunk.byteLength === chunk.buffer.byteLength ?
          chunk.buffer as ArrayBuffer : chunk.slice().buffer as ArrayBuffer;
        cursor += chunk.byteLength;
      }
      stream.nextIn = pending;
      stream.availableIn = pending.byteLength;
      stream.nextOut = output;
      stream.availableOut = output.byteLength;
      const result = await zip.inflate(stream, zlib.CompressFlushMode.NO_FLUSH);
      const state = await zip.getZStream();
      const availableIn = state.availableIn;
      const availableOut = state.availableOut;
      if ((result !== zlib.ReturnStatus.OK && result !== zlib.ReturnStatus.STREAM_END) ||
        availableIn === undefined || availableOut === undefined || !Number.isSafeInteger(availableIn) ||
        !Number.isSafeInteger(availableOut) || availableIn < 0 || availableIn > pending.byteLength ||
        availableOut < 0 || availableOut > output.byteLength) {
        return invalidZip();
      }
      const length = output.byteLength - availableOut;
      written += length;
      if (written > entry.size || (result === zlib.ReturnStatus.STREAM_END && written !== entry.size)) {
        return invalidZip();
      }
      if (length) {
        // 复用共享输出缓冲区避免逐条目分配 256KB Native ArrayBuffer；消费方在 await write 返回前完成读取或拷贝。
        await write(new Uint8Array(output, 0, length));
      }
      if (result === zlib.ReturnStatus.STREAM_END) {
        if (availableIn !== 0 || cursor !== entry.compressedSize) return invalidZip();
        return;
      }
      if (!length && availableIn === pending.byteLength) {
        return invalidZip();
      }
      // The runtime maintains the zlib state. Carry only the unconsumed input into the next call.
      if (availableIn === 0) {
        pending = EMPTY_ARRAY_BUFFER;
      } else if (availableIn < pending.byteLength) {
        pending = pending.slice(pending.byteLength - availableIn);
      }
      if (Date.now() - lastYieldAt >= 20) {
        await yieldNativeTurn();
        lastYieldAt = Date.now();
      }
    }
  } finally {
    await zip.inflateEnd(stream).catch(() => {});
  }
}

/** 将不超过 64MiB 的内存 ZIP 字节数组一次性解压并校验为条目数组。 */
export async function readBackupZip(data: Uint8Array): Promise<NativeBackupZipEntry[]> {
  if (data.length > MAX_BACKUP_BYTES) {
    return tooLarge();
  }
  const result: NativeBackupZipEntry[] = [];
  await readBackupZipEntries(memoryBackupInput(data), async (entry: NativeBackupZipStreamEntry): Promise<void> => {
    result.push({ name: entry.name, data: await readBackupZipEntry(entry) });
  }, MAX_BACKUP_BYTES);
  return result;
}

/** 将单个流式 ZIP 条目（上限 64MiB）完整读入内存 `Uint8Array` 并完成 CRC32 校验。 */
export async function readBackupZipEntry(entry: NativeBackupZipStreamEntry): Promise<Uint8Array> {
  if (!Number.isSafeInteger(entry.size) || entry.size < 0) {
    return invalidZip();
  }
  if (entry.size > MAX_BACKUP_ENTRY_BYTES) {
    throw new Error('单个备份条目超过 64 MB 的内存读取上限。');
  }
  let data: Uint8Array | undefined;
  let offset = 0;
  await entry.consume(async (chunk: Uint8Array): Promise<void> => {
    if (offset + chunk.length > entry.size) {
      return invalidZip();
    }
    if (offset === 0 && chunk.length === entry.size) {
      data = chunk.slice();
    } else {
      data = data ?? new Uint8Array(entry.size);
      data.set(chunk, offset);
    }
    offset += chunk.length;
  });
  if (offset !== entry.size) {
    return invalidZip();
  }
  return data ?? new Uint8Array(0);
}

/** 流式消费指定字节长度的数据源并按严格 UTF-8 解码拼接为字符串（受 `maxBytes` 上限保护）。 */
export async function readBackupText(size: number,
  consume: (write: (chunk: Uint8Array) => Promise<void>) => Promise<void>,
  maxBytes: number = MAX_BACKUP_ENTRY_BYTES): Promise<string> {
  if (!Number.isSafeInteger(size) || size < 0) {
    return invalidZip();
  }
  if (size > maxBytes) {
    throw new Error('单个备份条目超过 64 MB 的内存读取上限。');
  }
  const decoder = util.TextDecoder.create('utf-8', { fatal: true });
  const parts: string[] = [];
  let remaining = size;
  let totalRead = 0;
  await consume(async (chunk: Uint8Array): Promise<void> => {
    totalRead += chunk.length;
    if (totalRead > maxBytes) {
      throw new Error('单个备份条目超过 64 MB 的内存读取上限。');
    }
    remaining -= chunk.length;
    if (remaining < 0) return invalidZip();
    parts.push(decoder.decodeToString(chunk, { stream: remaining > 0 }));
  });
  if (remaining !== 0) return invalidZip();
  return parts.join('');
}

/** 流式解压并严格 UTF-8 解码单个 ZIP 文本条目。 */
export async function readBackupZipText(entry: NativeBackupZipStreamEntry,
  maxBytes: number = MAX_BACKUP_ENTRY_BYTES): Promise<string> {
  return readBackupText(entry.size, entry.consume, maxBytes);
}

/**
 * 打开并预索引备份 ZIP 归档：校验文件头部特征、解析 EOCD / Count-only ZIP64 中央目录（或在仅缺失尾部时回退本地头恢复），返回可按优先级顺序流式遍历的读取器。
 */
export async function openBackupZip(input: NativeBackupZipInput, limit?: number,
  inspect?: NativeZipInspector, knownHeader?: BackupHeaderProbe): Promise<NativeBackupZipReader> {
  const probe = knownHeader ?? await probeBackupHeader(input);
  if (probe.kind === 'empty') {
    throw new Error('所选文件为空（0 字节），可能尚未从云盘或微信完整下载到本地。导出包本身可重复使用，请完整下载后再导入。');
  }
  if (probe.kind === 'html') {
    throw new Error('所选文件实际是网页或错误提示页（常见于 DeepSeek 导出链接过期后被浏览器存为 .zip）。导出包本身可重复使用，请重新下载完整 ZIP 或使用「一键迁移」。');
  }
  if (probe.kind === 'rar' || probe.kind === '7z') {
    throw new Error('暂不支持 RAR / 7z 压缩包，请导入原始 .zip 导出包，或解压后直接导入里面的 JSON 备份文件。');
  }
  if (!Number.isSafeInteger(input.size) || input.size < 22) {
    return invalidZip();
  }
  if (input.size > MAX_FILE_BACKUP_BYTES) {
    return fileBackupTooLarge();
  }
  if (limit !== undefined && input.size > limit) {
    return tooLarge();
  }
  const bounds = await readDirectoryBounds(input, probe.zipStartOffset);
  if (bounds) {
    const index = await indexDirectory(cachedInput(input), bounds, limit, inspect);
    return {
      complete: true, count: bounds.count,
      read: (visit: NativeZipVisitor): Promise<void> => visitIndexed(input, bounds, index, visit),
    };
  }
  // Missing tails can be recovered for small legacy archives. Never fall back when
  // the actual directory, its bounds, or its ZIP64 locator failed verification.
  if (probe.kind !== 'zip' && probe.kind !== 'zip_with_preamble') return invalidZip();
  const source = cachedInput(input);
  const recovery = await scanLocalDirectoryFallback(source, probe.zipStartOffset, limit);
  if (!recovery.entries.length) return invalidZip();
  for (const item of recovery.entries) inspect?.(item.name, item.size);
  const read = async (visit: NativeZipVisitor): Promise<void> => {
    const output = new ArrayBuffer(CHUNK_BYTES);
    for (let i = 0; i < recovery.entries.length; i++) {
      const boundary = recovery.entries[i + 1]?.offset ?? recovery.offset;
      await visitEntry(source, recovery.entries[i], boundary, output, visit);
    }
  };
  return { complete: false, count: recovery.entries.length, read: read };
}

/** 打开备份 ZIP 并按本地文件顺序依次访问所有非目录条目（即使访问者未消费某条目也会自动排空以完成整包 CRC32 校验）。 */
export async function readBackupZipEntries(input: NativeBackupZipInput,
  visit: NativeZipVisitor, limit?: number): Promise<void> {
  const archive = await openBackupZip(input, limit);
  await archive.read(visit);
}

async function visitEntry(input: NativeBackupZipInput, entry: DirectoryEntry, boundary: number,
  sharedInflateOutput: ArrayBuffer, visit: NativeZipVisitor): Promise<void> {
  const offset = await localData(input, entry, boundary);
  let started = false;
  let consumed = false;
  const consume = async (write: (chunk: Uint8Array) => Promise<void>): Promise<void> => {
    if (started) {
      return invalidZip();
    }
    started = true;
    let crc = 0xffffffff;
    const append = async (chunk: Uint8Array): Promise<void> => {
      crc = accumulateCrc(crc, chunk);
      await write(chunk);
    };
    if (entry.method === STORED) {
      for (let cursor = 0; cursor < entry.size; cursor += CHUNK_BYTES) {
        const chunk = await checkedRead(input, offset + cursor, Math.min(CHUNK_BYTES, entry.size - cursor));
        await append(chunk);
      }
    } else {
      await inflateRaw(input, offset, entry, append, sharedInflateOutput);
    }
    if (completeCrc(crc) !== entry.crc) {
      return invalidZip();
    }
    consumed = true;
  };
  if (!entry.name.endsWith('/')) {
    await visit({ name: entry.name, size: entry.size, crc: entry.crc, consume: consume });
  }
  if (!consumed) {
    await consume(async (): Promise<void> => {});
  }
}

interface WrittenEntry {
  name: Uint8Array;
  size: number;
  crc: number;
  offset: number;
}

type WriteBackupChunk = (chunk: Uint8Array) => Promise<void>;

function storedLocalHeader(name: Uint8Array): Uint8Array {
  const bytes = new Uint8Array(30 + name.length);
  const view = viewOf(bytes);
  view.setUint32(0, LOCAL_HEADER, true);
  view.setUint16(4, 20, true);
  view.setUint16(6, UTF8_FLAG | DESCRIPTOR_FLAG, true);
  view.setUint16(12, 0x21, true);
  view.setUint16(26, name.length, true);
  bytes.set(name, 30);
  return bytes;
}

function storedDescriptor(size: number, crc: number): Uint8Array {
  const bytes = new Uint8Array(16);
  const view = viewOf(bytes);
  view.setUint32(0, DESCRIPTOR_HEADER, true);
  view.setUint32(4, crc, true);
  view.setUint32(8, size, true);
  view.setUint32(12, size, true);
  return bytes;
}

function storedCentralHeader(entry: WrittenEntry): Uint8Array {
  const bytes = new Uint8Array(46 + entry.name.length);
  const view = viewOf(bytes);
  view.setUint32(0, CENTRAL_HEADER, true);
  view.setUint16(4, 20, true);
  view.setUint16(6, 20, true);
  view.setUint16(8, UTF8_FLAG | DESCRIPTOR_FLAG, true);
  view.setUint16(14, 0x21, true);
  view.setUint32(16, entry.crc, true);
  view.setUint32(20, entry.size, true);
  view.setUint32(24, entry.size, true);
  view.setUint16(28, entry.name.length, true);
  view.setUint32(42, entry.offset, true);
  bytes.set(entry.name, 46);
  return bytes;
}

function endLength(count: number): number {
  return count < ZIP64_COUNT ? 22 : 22 + ZIP64_TAIL_LENGTH;
}

function archiveEnd(count: number, directorySize: number, offset: number): Uint8Array {
  const bytes = new Uint8Array(endLength(count));
  const view = viewOf(bytes);
  const end = bytes.length - 22;
  if (end !== 0) {
    // All high words remain zero. Local headers and descriptors retain their
    // 32-bit shape. Standard readers only need the wider member count.
    view.setUint32(0, ZIP64_END, true);
    view.setUint32(4, 44, true);
    view.setUint16(12, 45, true);
    view.setUint16(14, 45, true);
    view.setUint32(24, count, true);
    view.setUint32(32, count, true);
    view.setUint32(40, directorySize, true);
    view.setUint32(48, offset, true);
    view.setUint32(56, ZIP64_LOCATOR, true);
    view.setUint32(64, offset + directorySize, true);
    view.setUint32(72, 1, true);
  }
  view.setUint32(end, END_HEADER, true);
  view.setUint16(end + 8, Math.min(count, ZIP64_COUNT), true);
  view.setUint16(end + 10, Math.min(count, ZIP64_COUNT), true);
  view.setUint32(end + 12, directorySize, true);
  view.setUint32(end + 16, offset, true);
  return bytes;
}

/**
 * 流式 STORED 模式 ZIP 归档写出器：支持将中央目录暂存到外部旁路流（大规模备份）或内存分块数组（小型归档），条目数达到 65535 时自动写出 Count-only ZIP64 尾记录。
 */
export class NativeBackupZipWriter {
  private readonly names = new Set<string>();
  private readonly write: WriteBackupChunk;
  private readonly stageDirectory?: WriteBackupChunk;
  private readonly blocks: Uint8Array[] = [];
  private offset: number = 0;
  private directorySize: number = 0;
  private directoryCrc: number = 0xffffffff;
  private ended: boolean = false;

  constructor(write: WriteBackupChunk, stageDirectory?: WriteBackupChunk) {
    this.write = write;
    this.stageDirectory = stageDirectory;
  }

  private async remember(header: Uint8Array): Promise<void> {
    if (this.stageDirectory) {
      this.directoryCrc = accumulateCrc(this.directoryCrc, header);
      await this.stageDirectory(header);
      return;
    }
    // Small callers can stay in memory without a graph of per-entry objects.
    let copied = 0;
    while (copied < header.length) {
      const offset = (this.directorySize + copied) % CHUNK_BYTES;
      if (offset === 0) this.blocks.push(new Uint8Array(CHUNK_BYTES));
      const length = Math.min(CHUNK_BYTES - offset, header.length - copied);
      this.blocks[this.blocks.length - 1].set(header.subarray(copied, copied + length), offset);
      copied += length;
    }
  }

  async add(path: string, input: NativeBackupZipInput): Promise<number> {
    if (!Number.isSafeInteger(input.size) || input.size < 0) {
      return invalidZip();
    }
    return this.addEntry(path, input.size, async (append: WriteBackupChunk): Promise<void> => {
      for (let cursor = 0; cursor < input.size; cursor += CHUNK_BYTES) {
        const size = Math.min(CHUNK_BYTES, input.size - cursor);
        await append(await checkedRead(input, cursor, size));
      }
    });
  }

  async addJson(path: string, value: Object, maxBytes: number = MAX_BACKUP_ENTRY_BYTES): Promise<number> {
    let written = 0;
    return this.addEntry(path, 0, (append: WriteBackupChunk): Promise<void> =>
      writeBackupJson(value, async (bytes: Uint8Array): Promise<void> => {
        written += bytes.length;
        if (written > maxBytes) throw new Error('单个备份条目超过 64 MB 的内存读取上限。');
        await append(bytes);
      }));
  }

  private async addEntry(path: string, minimumSize: number,
    writePayload: (append: WriteBackupChunk) => Promise<void>): Promise<number> {
    const name = backupPath(path);
    const encoded = backupUtf8(name);
    if (this.ended || this.names.has(name) || name.endsWith('/') || encoded.length > 0xffff ||
      backupText(encoded) !== name) {
      return invalidZip();
    }
    const directorySize = this.directorySize + 46 + encoded.length;
    const overhead = 30 + encoded.length + 16; // Local header and data descriptor.
    const count = this.names.size + 1;
    const maxPayloadSize = MAX_FILE_BACKUP_BYTES - this.offset - overhead - directorySize - endLength(count);
    if (directorySize > MAX_DIRECTORY_BYTES || directorySize - count * 46 > MAX_NAME_BYTES ||
      minimumSize > maxPayloadSize || count > MAX_ARCHIVE_ENTRIES) return fileBackupTooLarge();
    // Once any write starts, a failed append permanently seals the archive.
    // It must never be possible to finish and publish a partial member.
    this.ended = true;
    await this.write(storedLocalHeader(encoded));
    let crc = 0xffffffff;
    let size = 0;
    await writePayload(async (chunk: Uint8Array): Promise<void> => {
      size += chunk.length;
      if (size > maxPayloadSize) {
        return fileBackupTooLarge();
      }
      crc = accumulateCrc(crc, chunk);
      await this.write(chunk);
    });
    const checksum = completeCrc(crc);
    await this.write(storedDescriptor(size, checksum));
    await this.remember(storedCentralHeader({ name: encoded, size: size, crc: checksum, offset: this.offset }));
    this.offset += overhead + size;
    this.directorySize = directorySize;
    this.names.add(name);
    this.ended = false;
    return checksum;
  }

  async finish(directory?: NativeBackupZipInput): Promise<void> {
    if (this.ended || !!directory !== !!this.stageDirectory) return invalidZip();
    this.ended = true;
    const count = this.names.size;
    this.names.clear();
    if (directory) {
      if (directory.size !== this.directorySize) return invalidZip();
      let crc = 0xffffffff;
      for (let offset = 0; offset < directory.size; offset += CHUNK_BYTES) {
        const bytes = await checkedRead(directory, offset, Math.min(CHUNK_BYTES, directory.size - offset));
        crc = accumulateCrc(crc, bytes);
        await this.write(bytes);
      }
      if (crc !== this.directoryCrc) return invalidZip();
    } else {
      let remaining = this.directorySize;
      for (const block of this.blocks) {
        await this.write(block.subarray(0, Math.min(CHUNK_BYTES, remaining)));
        remaining -= block.length;
      }
      this.blocks.length = 0;
    }
    await this.write(archiveEnd(count, this.directorySize, this.offset));
  }
}

/** 在内存中直接同步打包小型 STORED 模式 ZIP 字节数组（总大小上限 64MiB）。 */
export function writeBackupZip(entries: NativeBackupZipEntry[]): Uint8Array {
  const names = new Set<string>();
  let localSize = 0;
  let directorySize = 0;
  if (entries.length > MAX_ARCHIVE_ENTRIES) return fileBackupTooLarge();
  for (const entry of entries) {
    const name = backupPath(entry.name);
    const bytes = backupUtf8(name);
    if (names.has(name) || name.endsWith('/') || bytes.length > 0xffff || backupText(bytes) !== name) {
      return invalidZip();
    }
    names.add(name);
    localSize += 30 + bytes.length + entry.data.length;
    directorySize += 46 + bytes.length;
    if (localSize + directorySize > MAX_BACKUP_BYTES) return tooLarge();
  }
  names.clear();
  if (directorySize - 46 * entries.length > MAX_NAME_BYTES) return fileBackupTooLarge();
  const size = localSize + directorySize + endLength(entries.length);
  if (size > MAX_BACKUP_BYTES) return tooLarge();
  const output = new Uint8Array(size);
  const view = new DataView(output.buffer);
  let local = 0;
  let central = localSize;
  for (const entry of entries) {
    const name = backupUtf8(backupPath(entry.name));
    const length = entry.data.length;
    const crc = crc32(entry.data);
    view.setUint32(local, LOCAL_HEADER, true);
    view.setUint16(local + 4, 20, true);
    view.setUint16(local + 6, UTF8_FLAG, true);
    view.setUint16(local + 12, 0x21, true);
    view.setUint32(local + 14, crc, true);
    view.setUint32(local + 18, length, true);
    view.setUint32(local + 22, length, true);
    view.setUint16(local + 26, name.length, true);
    output.set(name, local + 30);
    output.set(entry.data, local + 30 + name.length);
    view.setUint32(central, CENTRAL_HEADER, true);
    view.setUint16(central + 4, 20, true);
    view.setUint16(central + 6, 20, true);
    view.setUint16(central + 8, UTF8_FLAG, true);
    view.setUint16(central + 14, 0x21, true);
    view.setUint32(central + 16, crc, true);
    view.setUint32(central + 20, length, true);
    view.setUint32(central + 24, length, true);
    view.setUint16(central + 28, name.length, true);
    view.setUint32(central + 42, local, true);
    output.set(name, central + 46);
    local += 30 + name.length + length;
    central += 46 + name.length;
  }
  output.set(archiveEnd(entries.length, directorySize, localSize), central);
  return output;
}

function matchesAsciiWordTag(xml: string, idx: number, pattern: string): boolean {
  const pLen = pattern.length;
  if (idx + pLen > xml.length) return false;
  for (let k = 0; k < pLen; k++) {
    let code = xml.charCodeAt(idx + k);
    if (code >= 65 && code <= 90) code += 32;
    if (code !== pattern.charCodeAt(k)) return false;
  }
  return true;
}

/** DOCX 纯文本提取结果：`complete` 仅在全文 XML 未裁剪且所有文本都落入 `maxChars` 时才是 true。 */
export interface NativeDocxPlainTextResult {
  text: string | null;
  complete: boolean;
}

function extractNativeWordXmlPlainTextDetailed(xml: string, maxChars: number): NativeDocxPlainTextResult {
  if (!xml || !Number.isSafeInteger(maxChars) || maxChars <= 0) return { text: null, complete: false };
  const parts: string[] = [];
  let outLen = 0;
  let consecutiveNewlines = 0;
  const len = xml.length;
  let i = 0;

  const pushNewline = (): void => {
    if (outLen === 0 || consecutiveNewlines >= 2) return;
    parts.push('\n');
    outLen += 1;
    consecutiveNewlines += 1;
  };

  const pushText = (chunk: string): void => {
    if (!chunk) return;
    parts.push(chunk);
    outLen += chunk.length;
    consecutiveNewlines = 0;
  };

  while (i < len) {
    const code = xml.charCodeAt(i);
    if (code === 60) {
      const closeIdx = xml.indexOf('>', i + 1);
      if (closeIdx < 0) break;
      const tagStart = i + 1;
      const tagLen = closeIdx - tagStart;
      if (tagLen >= 3) {
        const c0 = xml.charCodeAt(tagStart);
        if (c0 === 47) {
          const afterWp = tagStart + 4 < len ? xml.charCodeAt(tagStart + 4) : 0;
          const afterWtr = tagStart + 5 < len ? xml.charCodeAt(tagStart + 5) : 0;
          if ((tagLen >= 4 && matchesAsciiWordTag(xml, tagStart + 1, 'w:p') &&
            (tagLen === 4 || afterWp === 32 || afterWp === 9)) ||
            (tagLen >= 5 && matchesAsciiWordTag(xml, tagStart + 1, 'w:tr') &&
              (tagLen === 5 || afterWtr === 32 || afterWtr === 9))) {
            pushNewline();
          }
        } else if (c0 === 119 || c0 === 87) {
          const after4 = tagStart + 4 < len ? xml.charCodeAt(tagStart + 4) : 0;
          const after5 = tagStart + 5 < len ? xml.charCodeAt(tagStart + 5) : 0;
          if (tagLen >= 4 &&
            (matchesAsciiWordTag(xml, tagStart, 'w:br') || matchesAsciiWordTag(xml, tagStart, 'w:cr')) &&
            (tagLen === 4 || after4 === 32 || after4 === 47 || after4 === 9)) {
            pushNewline();
          } else if (tagLen >= 5 && matchesAsciiWordTag(xml, tagStart, 'w:tab') &&
            (tagLen === 5 || after5 === 32 || after5 === 47 || after5 === 9)) {
            pushText('\t');
          }
        }
      }
      i = closeIdx + 1;
    } else if (code === 38) {
      const semi = xml.indexOf(';', i + 1);
      if (semi > i + 1 && semi - i <= 12) {
        const ent = xml.slice(i + 1, semi);
        if (ent === 'amp') {
          pushText('&');
          i = semi + 1;
        } else if (ent === 'lt') {
          pushText('<');
          i = semi + 1;
        } else if (ent === 'gt') {
          pushText('>');
          i = semi + 1;
        } else if (ent === 'quot') {
          pushText('"');
          i = semi + 1;
        } else if (ent === 'apos') {
          pushText("'");
          i = semi + 1;
        } else {
          let cp = -1;
          if (ent.startsWith('#x') || ent.startsWith('#X')) {
            cp = parseInt(ent.slice(2), 16);
          } else if (ent.startsWith('#')) {
            cp = parseInt(ent.slice(1), 10);
          }
          if (!Number.isNaN(cp) && cp > 0 && cp <= 0x10FFFF) {
            pushText(String.fromCodePoint(cp));
            i = semi + 1;
          } else {
            pushText('&');
            i += 1;
          }
        }
      } else {
        pushText('&');
        i += 1;
      }
    } else if (code === 13) {
      i += 1;
    } else if (code === 10) {
      pushNewline();
      i += 1;
    } else {
      let end = i + 1;
      const maxEnd = len;
      while (end < maxEnd) {
        const nextCode = xml.charCodeAt(end);
        if (nextCode === 60 || nextCode === 38 || nextCode === 13 || nextCode === 10) break;
        end += 1;
      }
      pushText(xml.slice(i, end));
      i = end;
    }
  }

  const cleaned = parts.join('').trim();
  if (!cleaned) return { text: null, complete: false };
  const limit = Math.floor(maxChars);
  return { text: boundedNativeExcerpt(cleaned, maxChars), complete: cleaned.length <= limit };
}

/**
 * 单遍 O(N) WordprocessingML（`word/document.xml`）纯文本提取器（严格兼容 ArkTS 语法，还原段落/表格行换行、制表符与 XML 实体并裁剪至 `maxChars`）。
 */
export function extractNativeWordXmlPlainText(xml: string, maxChars: number = 6_000): string | null {
  return extractNativeWordXmlPlainTextDetailed(xml, maxChars).text;
}

/**
 * 从内存 `.docx` ZIP 字节流中校验所有成员 CRC32 并提取 `word/document.xml` 纯文本摘要；
 * 当 XML 超过 `512 KiB` 时仅保留首尾各 `256 KiB` 窗口拼接提取，防止超长文档撑爆内存。
 */
export async function extractDocxPlainTextFromZipResult(
  zipBytes: Uint8Array,
  maxChars: number = 6_000
): Promise<NativeDocxPlainTextResult> {
  const empty: NativeDocxPlainTextResult = { text: null, complete: false };
  if (!zipBytes || zipBytes.length < 30 || !Number.isSafeInteger(maxChars) || maxChars <= 0) return empty;
  try {
    // Continue consuming every entry for CRC verification. Keep a 512 KiB
    // window across both ends even if a DOCX expands into megabytes of XML.
    let excerpt: string | null = null;
    let complete = false;
    await readBackupZipEntries(memoryBackupInput(zipBytes), async (entry: NativeBackupZipStreamEntry): Promise<void> => {
      if (excerpt || entry.name.toLowerCase() !== 'word/document.xml') return;
      const clipped = entry.size > 512 * 1024;
      const start = new Uint8Array(clipped ? 256 * 1024 : entry.size);
      const end = new Uint8Array(clipped ? 256 * 1024 : 0);
      const tailOffset = entry.size - end.length;
      let used = 0;
      await entry.consume(async (chunk: Uint8Array): Promise<void> => {
        if (used < start.length) start.set(chunk.subarray(0, Math.min(start.length - used, chunk.length)), used);
        if (used + chunk.length > tailOffset) {
          end.set(chunk.subarray(Math.max(0, tailOffset - used)), Math.max(0, used - tailOffset));
        }
        used += chunk.length;
      });
      const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
      const xml = decoder.decodeToString(start).replace(/\uFFFD+$/, '');
      const headResult = extractNativeWordXmlPlainTextDetailed(xml, maxChars);
      const headText = headResult.text ?? '';
      if (!clipped) {
        excerpt = headText || null;
        complete = !!excerpt && headResult.complete;
        return;
      }
      const tail = decoder.decodeToString(end).replace(/^\uFFFD+/, '');
      // Discard a partial opening tag and trailing package whitespace.
      const closing = tail.lastIndexOf('</w:t>');
      const from = tail.indexOf('>') >= 0 && tail.indexOf('>') < tail.indexOf('<') ? tail.indexOf('>') + 1 : 0;
      const tailText = closing < 0 ? '' : extractNativeWordXmlPlainTextDetailed(tail.slice(from, closing), maxChars).text ?? '';
      const combined = headText && tailText ? headText + '\n…[中间部分已省略]…\n' + tailText : headText || tailText;
      excerpt = combined ? boundedNativeExcerpt(combined, maxChars) : null;
      complete = false;
    }, MAX_BACKUP_BYTES);
    return { text: excerpt, complete: complete && !!excerpt };
  } catch {
    return empty;
  }
  return empty;
}

/**
 * 从内存 `.docx` ZIP 字节流中校验所有成员 CRC32 并提取 `word/document.xml` 纯文本摘要（返回字符串的兼容入口）。
 */
export async function extractDocxPlainTextFromZipBytes(
  zipBytes: Uint8Array,
  maxChars: number = 6_000
): Promise<string | null> {
  return (await extractDocxPlainTextFromZipResult(zipBytes, maxChars)).text;
}
