/**
 * 模块职责：备份包超大会话索引文件（如 30 万条会话约 50MiB JSON 数组）的流式增量状态机解析器。
 * 调用链与依赖：
 * - 上游：由 `NativeChatBackup.ets`（导入校验会话列表与消息数）调用，`MAX_ROW_CHARS` 亦供 `NativeBackupOutput.ets` 写入限长复用；
 * - 下游：依赖 `@kit.ArkTS`（`TextDecoder` 流式 UTF-8 解码）、`./NativeBackupZip` 与 `./NativeDevicePerf`（`yieldNativeTurn` 帧时间片让出）。
 * 核心约束：
 * 1. 低内存占用：不一次性构造完整 JSON 字符串或对象数组，按顶层数组元素逐对象切片 `JSON.parse`，仅保留 `Map<conversationId, message_count>`；
 * 2. 防内存炸弹阈值：单条索引 JSON 上限 `1 MiB`（`MAX_ROW_CHARS`），单 ID 长度上限 `65535`，所有会话 ID 累计字符上限 `32 MiB`（`MAX_ID_CHARS`），且解析完成后的总行数必须精确等于 `expected` 声明值；
 * 3. UI 响应性：流式消费期间每 `16ms` 调用 `yieldNativeTurn()` 让出事件循环，避免海量索引导入卡死主线程。
 */
import { util } from '@kit.ArkTS';
import { NativeBackupZipStreamEntry } from './NativeBackupZip';
import { yieldNativeTurn } from './NativeDevicePerf';

/** 备份索引文件中单行会话消息计数记录的最小结构。 */
interface CountRow {
  id: string;
  message_count: number;
}

/** 单条会话索引 JSON 对象的最大字符数上限（1 MiB）。 */
export const MAX_ROW_CHARS = 1024 * 1024;
const MAX_ID_CHARS = 32 * 1024 * 1024;
const START = 0;
const FIRST = 1;
const NEXT = 2;
const AFTER_ROW = 3;
const END = 4;

/** 抛出统一的备份索引损坏或计数失配异常。 */
function invalidIndex(): never {
  throw new Error('备份索引不完整，或与会话正文不一致。');
}

/**
 * 面向顶层对象数组 `[{...}, {...}]` 的流式括号深度与字符串转义跟踪解析器。
 */
class BackupIndexParser {
  readonly counts = new Map<string, number>();
  private readonly expected: number;
  private state: number = START;
  private depth: number = 0;
  private inString: boolean = false;
  private escaped: boolean = false;
  private carry: string = '';
  private idChars: number = 0;

  constructor(expected: number) {
    this.expected = expected;
  }

  /** 解析单条完整对象文本并校验 ID 唯一性、长度上限与非负安全整数 `message_count`。 */
  private add(text: string): void {
    if (text.length > MAX_ROW_CHARS || this.counts.size >= this.expected) return invalidIndex();
    const row = JSON.parse(text) as CountRow;
    if (typeof row?.id !== 'string' || !row.id || row.id.length > 0xffff ||
      this.counts.has(row.id) || !Number.isSafeInteger(row.message_count) || row.message_count < 0) {
      return invalidIndex();
    }
    this.idChars += row.id.length;
    if (this.idChars > MAX_ID_CHARS) return invalidIndex();
    this.counts.set(row.id, row.message_count);
  }

  /** 推入下一段 UTF-8 解码文本块并驱动顶层数组状态机，跨块未闭合的对象前缀暂存于 `carry`。 */
  push(text: string): void {
    let start = 0;
    for (let i = 0; i < text.length; i++) {
      const ch = text.charCodeAt(i);
      if (this.depth > 0) {
        if (this.escaped) {
          this.escaped = false;
        } else if (this.inString && ch === 92) {
          this.escaped = true;
        } else if (ch === 34) {
          this.inString = !this.inString;
        } else if (!this.inString && ch === 123) {
          this.depth++;
        } else if (!this.inString && ch === 125) {
          this.depth--;
          if (!this.depth) {
            this.add(this.carry + text.slice(start, i + 1));
            this.carry = '';
            this.state = AFTER_ROW;
          }
        }
        continue;
      }
      if (ch === 32 || ch === 9 || ch === 10 || ch === 13) continue;
      if (this.state === START && ch === 91) {
        this.state = FIRST;
      } else if ((this.state === FIRST || this.state === NEXT) && ch === 123) {
        start = i;
        this.depth = 1;
      } else if (this.state === AFTER_ROW && ch === 44) {
        this.state = NEXT;
      } else if ((this.state === FIRST || this.state === AFTER_ROW) && ch === 93) {
        this.state = END;
      } else {
        return invalidIndex();
      }
    }
    if (this.depth) {
      this.carry += text.slice(start);
      if (this.carry.length > MAX_ROW_CHARS) return invalidIndex();
    }
  }

  /** 校验顶层数组已正常闭合且条目总数精确等于预期值，返回 `id -> message_count` 映射表。 */
  finish(): Map<string, number> {
    if (this.state !== END || this.counts.size !== this.expected) return invalidIndex();
    return this.counts;
  }
}

/**
 * 从 ZIP 条目流式读取并解析备份会话索引表，强制启用 UTF-8 `fatal` 校验并在长耗时循环中按 16ms 时间片让出主线程。
 */
export async function readBackupIndex(entry: NativeBackupZipStreamEntry,
  expected: number): Promise<Map<string, number>> {
  const parser = new BackupIndexParser(expected);
  const decoder = util.TextDecoder.create('utf-8', { fatal: true });
  let remaining = entry.size;
  let lastYield = Date.now();
  await entry.consume(async (chunk: Uint8Array): Promise<void> => {
    remaining -= chunk.length;
    if (remaining < 0) return invalidIndex();
    parser.push(decoder.decodeToString(chunk, { stream: remaining > 0 }));
    if (Date.now() - lastYield >= 16) {
      await yieldNativeTurn();
      lastYield = Date.now();
    }
  });
  if (remaining !== 0) return invalidIndex();
  return parser.finish();
}
