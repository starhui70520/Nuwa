import { util } from '@kit.ArkTS';
import { zlib } from '@kit.BasicServicesKit';
import { yieldNativeTurn } from './NativeDevicePerf';

export type BackupHeaderKind = 'empty' | 'zip' | 'zip_with_preamble' | 'json' | 'html' | 'rar' | '7z' | 'unknown';

export interface BackupHeaderProbe {
  kind: BackupHeaderKind;
  sizeBytes: number;
  magicHex: string;
  zipStartOffset: number;
}

export interface NativeBackupZipEntry {
  name: string;
  data: Uint8Array;
}

export interface NativeBackupZipInput {
  size: number;
  read: (offset: number, length: number) => Promise<Uint8Array>;
}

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

interface ZipDirectory {
  entries: DirectoryEntry[];
  offset: number;
}

const ZIP64_SIZE = 0xffffffff;
const ZIP64_COUNT = 0xffff;
const MAX_END_RECORD_BYTES = 22 + 0xffff;
export const MAX_BACKUP_BYTES = 64 * 1024 * 1024;
export const MAX_BACKUP_ENTRY_BYTES = 64 * 1024 * 1024;
// The central directory start and size are independent ZIP32 fields.
export const MAX_FILE_BACKUP_BYTES = 2 * (ZIP64_SIZE - 1) + MAX_END_RECORD_BYTES;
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

export function formatBackupHeaderDiagnostic(probe: BackupHeaderProbe): string {
  return 'size=' + probe.sizeBytes.toString() + ' type=' + probe.kind + ' magic=' + probe.magicHex;
}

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
 * Sequential local-header (`PK\x03\x04`) fallback scanner used when a ZIP archive's tail / EOCD
 * is truncated or followed by >64KB trailing garbage bytes.
 */
async function scanLocalDirectoryFallback(input: NativeBackupZipInput, startOffset: number,
  limit?: number): Promise<ZipDirectory> {
  const entries: DirectoryEntry[] = [];
  const names = new Set<string>();
  let cursor = startOffset;
  let total = 0;
  let lastYieldAt = Date.now();
  while (cursor + 30 <= input.size) {
    if (entries.length > 0 && (entries.length & 0x3f) === 0 && Date.now() - lastYieldAt >= 16) {
      await yieldNativeTurn();
      lastYieldAt = Date.now();
    }
    const header = await input.read(cursor, 30);
    if (header.length < 30) break;
    const view = viewOf(header);
    if (view.getUint32(0, true) !== LOCAL_HEADER) break;
    const flags = view.getUint16(6, true);
    const method = view.getUint16(8, true);
    const crc = view.getUint32(14, true);
    const compressedSize = view.getUint32(18, true);
    const size = view.getUint32(22, true);
    const nameLen = view.getUint16(26, true);
    const extraLen = view.getUint16(28, true);
    const nameStart = cursor + 30;
    const payloadStart = nameStart + nameLen + extraLen;
    if (!nameLen || payloadStart > input.size || (method !== STORED && method !== DEFLATE) ||
      size === ZIP64_SIZE || compressedSize === ZIP64_SIZE) {
      break;
    }
    if ((flags & DESCRIPTOR_FLAG) !== 0 && compressedSize === 0 && size === 0) {
      break;
    }
    const payloadEnd = payloadStart + compressedSize;
    if (payloadEnd < payloadStart || payloadEnd > input.size) {
      break;
    }
    const nameBytes = await input.read(nameStart, nameLen);
    if (nameBytes.length < nameLen) break;
    let name: string;
    try {
      name = backupPath(backupText(nameBytes));
    } catch {
      break;
    }
    const identity = name.endsWith('/') ? name.slice(0, -1) : name;
    if (!names.has(identity) && !(method === STORED && compressedSize !== size)) {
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
      if (limit !== undefined && total > limit) {
        return tooLarge();
      }
    }
    cursor = payloadEnd;
    if ((flags & DESCRIPTOR_FLAG) !== 0 && cursor + 12 <= input.size) {
      const desc = await input.read(cursor, Math.min(16, input.size - cursor));
      if (desc.length >= 16 && viewOf(desc).getUint32(0, true) === DESCRIPTOR_HEADER) {
        cursor += 16;
      } else {
        cursor += 12;
      }
    }
  }
  return { entries: entries, offset: cursor };
}

function tooLarge(): never {
  throw new Error('暂不支持超过 64 MB 的历史备份。');
}

function fileBackupTooLarge(): never {
  throw new Error('备份超出 ZIP32 格式上限，暂不支持 ZIP64。');
}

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

export function backupUtf8(value: string): Uint8Array {
  return SHARED_TEXT_ENCODER.encodeInto(value);
}

export function backupText(bytes: Uint8Array): string {
  return SHARED_TEXT_DECODER.decodeToString(bytes);
}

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

export function backupPath(value: string): string {
  const name = value.normalize('NFC');
  const trimmed = name.endsWith('/') ? name.slice(0, -1) : name;
  if (!trimmed || /^[A-Za-z]:/.test(trimmed) || trimmed.includes('\\') || trimmed.includes('\0') ||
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
  return invalidZip();
}

async function readDirectory(input: NativeBackupZipInput, limit?: number): Promise<ZipDirectory> {
  const tailOffset = Math.max(0, input.size - MAX_END_RECORD_BYTES);
  const tail = viewOf(await checkedRead(input, tailOffset, input.size - tailOffset));
  const end = locateEnd(tail);
  const count = tail.getUint16(end + 10, true);
  const size = tail.getUint32(end + 12, true);
  const start = tail.getUint32(end + 16, true);
  if (tail.getUint16(end + 4, true) !== 0 || tail.getUint16(end + 6, true) !== 0 ||
    tail.getUint16(end + 8, true) !== count || count === ZIP64_COUNT || size === ZIP64_SIZE ||
    start === ZIP64_SIZE || start + size !== tailOffset + end) {
    return invalidZip();
  }
  let cachedAt = 0;
  let cached = new Uint8Array(0);
  const read = async (offset: number, length: number): Promise<Uint8Array> => {
    if (offset + length > cachedAt + cached.length) {
      cached = await checkedRead(input, start + offset, Math.min(CHUNK_BYTES, size - offset));
      cachedAt = offset;
    }
    return cached.subarray(offset - cachedAt, offset - cachedAt + length);
  };
  const entries: DirectoryEntry[] = [];
  const names = new Set<string>();
  let total = 0;
  let offset = 0;
  let lastYieldAt = Date.now();
  for (let i = 0; i < count; i++) {
    if ((i & 0xff) === 0 && i > 0 && Date.now() - lastYieldAt >= 16) {
      await yieldNativeTurn();
      lastYieldAt = Date.now();
    }
    if (offset + 46 > size) {
      return invalidZip();
    }
    const view = viewOf(await read(offset, 46));
    if (view.getUint32(0, true) !== CENTRAL_HEADER) {
      return invalidZip();
    }
    const flags = view.getUint16(8, true);
    const method = view.getUint16(10, true);
    const length = view.getUint16(28, true);
    const nameStart = offset + 46;
    const metadataLength = length + view.getUint16(30, true);
    const next = nameStart + metadataLength + view.getUint16(32, true);
    if (!length || next > size || (flags & ~(UTF8_FLAG | DESCRIPTOR_FLAG | 6)) !== 0 ||
      (method !== STORED && method !== DEFLATE) || view.getUint16(34, true) !== 0 ||
      ((view.getUint32(38, true) >>> 16) & 0xf000) === 0xa000) {
      return invalidZip();
    }
    const metadata = await read(nameStart, metadataLength);
    validateExtra(viewOf(metadata), length, metadataLength);
    const nameBytes = metadata.slice(0, length);
    if (!(flags & UTF8_FLAG) && nameBytes.some((byte: number): boolean => byte >= 128)) {
      return invalidZip();
    }
    const name = backupPath(backupText(nameBytes));
    const entry: DirectoryEntry = {
      name: name,
      nameBytes: nameBytes,
      flags: flags,
      method: method,
      crc: view.getUint32(16, true),
      compressedSize: view.getUint32(20, true),
      size: view.getUint32(24, true),
      offset: view.getUint32(42, true),
    };
    const identity = name.endsWith('/') ? name.slice(0, -1) : name;
    if (names.has(identity) || entry.offset + 30 > start || entry.size === ZIP64_SIZE ||
      entry.compressedSize === ZIP64_SIZE ||
      (method === STORED && entry.compressedSize !== entry.size) || (name.endsWith('/') && entry.size !== 0)) {
      return invalidZip();
    }
    names.add(identity);
    entries.push(entry);
    total += entry.size;
    if (limit !== undefined && total > limit) {
      return tooLarge();
    }
    offset = next;
  }
  if (offset !== size) {
    return invalidZip();
  }
  entries.sort((a: DirectoryEntry, b: DirectoryEntry): number => a.offset - b.offset);
  return { entries: entries, offset: start };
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

export async function readBackupZipText(entry: NativeBackupZipStreamEntry,
  maxBytes: number = MAX_BACKUP_ENTRY_BYTES): Promise<string> {
  return readBackupText(entry.size, entry.consume, maxBytes);
}
export async function readBackupZipEntries(input: NativeBackupZipInput,
  visit: (entry: NativeBackupZipStreamEntry) => Promise<void>, limit?: number): Promise<void> {
  const probe = await probeBackupHeader(input);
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
  let directory: ZipDirectory;
  if (probe.kind === 'zip_with_preamble') {
    directory = await scanLocalDirectoryFallback(input, probe.zipStartOffset, limit);
    if (directory.entries.length === 0) {
      return invalidZip();
    }
  } else {
    try {
      directory = await readDirectory(input, limit);
    } catch (dirErr) {
      if (probe.kind === 'zip') {
        const salvaged = await scanLocalDirectoryFallback(input, 0, limit);
        if (salvaged.entries.length > 0) {
          directory = salvaged;
        } else {
          throw dirErr as Error;
        }
      } else {
        throw dirErr as Error;
      }
    }
  }
  const sharedInflateOutput = new ArrayBuffer(CHUNK_BYTES);
  for (let i = 0; i < directory.entries.length; i++) {
    const entry = directory.entries[i];
    const boundary = directory.entries[i + 1]?.offset ?? directory.offset;
    const offset = await localData(input, entry, boundary);
    let consumed = false;
    const consume = async (write: (chunk: Uint8Array) => Promise<void>): Promise<void> => {
      if (consumed) {
        return invalidZip();
      }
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

export class NativeBackupZipWriter {
  private readonly entries: WrittenEntry[] = [];
  private readonly names = new Set<string>();
  private readonly write: (chunk: Uint8Array) => Promise<void>;
  private offset: number = 0;
  private directorySize: number = 0;
  private ended: boolean = false;

  constructor(write: (chunk: Uint8Array) => Promise<void>) {
    this.write = write;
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

  async addJson(path: string, value: Object): Promise<number> {
    return this.addEntry(path, 0, (append: WriteBackupChunk): Promise<void> => writeBackupJson(value, append));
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
    const maxPayloadSize = ZIP64_SIZE - this.offset - overhead;
    if (directorySize >= ZIP64_SIZE || minimumSize >= maxPayloadSize ||
      this.entries.length + 1 >= ZIP64_COUNT) {
      return fileBackupTooLarge();
    }
    await this.write(storedLocalHeader(encoded));
    let crc = 0xffffffff;
    let size = 0;
    await writePayload(async (chunk: Uint8Array): Promise<void> => {
      size += chunk.length;
      if (size >= maxPayloadSize) {
        return fileBackupTooLarge();
      }
      crc = accumulateCrc(crc, chunk);
      await this.write(chunk);
    });
    const checksum = completeCrc(crc);
    await this.write(storedDescriptor(size, checksum));
    this.entries.push({ name: encoded, size: size, crc: checksum, offset: this.offset });
    this.offset += overhead + size;
    this.directorySize = directorySize;
    this.names.add(name);
    return checksum;
  }

  async finish(): Promise<void> {
    if (this.ended) {
      return invalidZip();
    }
    this.ended = true;
    for (const entry of this.entries) {
      await this.write(storedCentralHeader(entry));
    }
    const bytes = new Uint8Array(22);
    const view = viewOf(bytes);
    view.setUint32(0, END_HEADER, true);
    view.setUint16(8, this.entries.length, true);
    view.setUint16(10, this.entries.length, true);
    view.setUint32(12, this.directorySize, true);
    view.setUint32(16, this.offset, true);
    await this.write(bytes);
  }
}

export function writeBackupZip(entries: NativeBackupZipEntry[]): Uint8Array {
  const names = new Set<string>();
  let localSize = 0;
  let directorySize = 0;
  const paths = entries.map((entry: NativeBackupZipEntry): Uint8Array => {
    const name = backupPath(entry.name);
    const bytes = backupUtf8(name);
    if (names.has(name) || name.endsWith('/') || bytes.length > 0xffff || backupText(bytes) !== name) {
      return invalidZip();
    }
    names.add(name);
    localSize += 30 + bytes.length + entry.data.length;
    directorySize += 46 + bytes.length;
    return bytes;
  });
  const size = localSize + directorySize + 22;
  if (size > MAX_BACKUP_BYTES || entries.length >= ZIP64_COUNT) {
    return tooLarge();
  }
  const output = new Uint8Array(size);
  const view = new DataView(output.buffer);
  let local = 0;
  let central = localSize;
  entries.forEach((entry: NativeBackupZipEntry, index: number): void => {
    const name = paths[index];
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
  });
  view.setUint32(central, END_HEADER, true);
  view.setUint16(central + 8, entries.length, true);
  view.setUint16(central + 10, entries.length, true);
  view.setUint32(central + 12, directorySize, true);
  view.setUint32(central + 16, localSize, true);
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

/**
 * Single-pass O(N) early-exit Word XML plain-text extractor (strict ArkTS, zero bracket string indexing).
 */
export function extractNativeWordXmlPlainText(xml: string, maxChars: number = 6_000): string | null {
  if (!xml || maxChars <= 0) return null;
  const parts: string[] = [];
  let outLen = 0;
  let consecutiveNewlines = 0;
  let truncated = false;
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
    if (outLen >= maxChars) {
      truncated = true;
      break;
    }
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
      const maxEnd = Math.min(len, i + (maxChars - outLen));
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
  if (!cleaned) return null;
  return truncated ? `${cleaned}\n...[已截断]` : cleaned;
}

export async function extractDocxPlainTextFromZipBytes(
  zipBytes: Uint8Array,
  maxChars: number = 6_000
): Promise<string | null> {
  if (!zipBytes || zipBytes.length < 30 || maxChars <= 0) return null;
  try {
    const entries = await readBackupZip(zipBytes);
    for (const entry of entries) {
      const normalized = entry.name.replace(/\\/g, '/').replace(/^\/+/, '').toLowerCase();
      if (normalized === 'word/document.xml') {
        const capped = entry.data.length > 512 * 1024 ? entry.data.subarray(0, 512 * 1024) : entry.data;
        const xml = util.TextDecoder.create('utf-8', { ignoreBOM: true }).decodeToString(capped);
        return extractNativeWordXmlPlainText(xml, maxChars);
      }
    }
  } catch {
    return null;
  }
  return null;
}
