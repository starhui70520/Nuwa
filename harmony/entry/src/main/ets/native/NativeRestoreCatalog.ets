/**
 * 模块职责：流式构建历史恢复暂存目录文件（`index.json.tmp`），按条数或字符阈值分批刷盘并同步计算全文 SHA-256 摘要。
 * 调用链与依赖：上游由 `NativeChatStorage` 在大归档空库流式恢复或大规模目录重写期间实例化；下游依赖 `@kit.CoreFileKit`（`fileIo`）与 `@kit.CryptoArchitectureKit`（`cryptoFramework`）。
 * 核心约束：
 * 1. 本类仅负责生成未发布的私有临时目录文件并返回字节级 SHA-256 摘要；调用方必须在所有会话快照与原始图片落盘同步并回读校验摘要一致后，方可原子重命名发布为正式 `index.json`。
 * 2. 空目录（未写入任何会话行）调用 `seal()` 必须抛出异常并确保文件句柄在 `finally` 中关闭。
 */
import { fileIo } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

type WritePart = (fd: number, text: string, checksum: cryptoFramework.Md) => Promise<void>;

/**
 * 历史目录流式暂存写入器。
 * 缓存序列化后的会话元数据条目，按批次数（`batchSize`）与字符上限（`maxChars`）双阈值增量写入文件并推进 SHA-256 状态。
 */
export class NativeRestoreCatalog {
  readonly path: string;
  private readonly checksum: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
  private readonly writePart: WritePart;
  private readonly header: string;
  private readonly batchSize: number;
  private readonly maxChars: number;
  private file?: fileIo.File;
  private batch: string[] = [];
  private chars: number = 0;

  constructor(path: string, header: string, batchSize: number, maxChars: number, writePart: WritePart) {
    this.path = path;
    this.header = header;
    this.batchSize = batchSize;
    this.maxChars = maxChars;
    this.writePart = writePart;
  }

  /** 追加单条已序列化的目录项 JSON 字符串，达到批次或字符上限时自动触发刷盘。 */
  async append(row: string): Promise<void> {
    this.batch.push(row);
    this.chars += row.length;
    if (this.batch.length >= this.batchSize || this.chars >= this.maxChars) await this.flush();
  }

  private async flush(): Promise<void> {
    if (!this.batch.length) return;
    const prefix = this.file ? ',' : this.header;
    if (!this.file) {
      this.file = await fileIo.open(this.path,
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    }
    const text = prefix + this.batch.join(',');
    this.batch = [];
    this.chars = 0;
    await this.writePart(this.file.fd, text, this.checksum);
  }

  /** 刷入尾批数据、写入目录闭合后缀 `]}` 并执行 `fsync`，返回完整字节流的 SHA-256 摘要并关闭句柄。 */
  async seal(): Promise<Uint8Array> {
    try {
      await this.flush();
      if (!this.file) throw new Error('Empty restore catalog');
      await this.writePart(this.file.fd, ']}', this.checksum);
      await fileIo.fsync(this.file.fd);
      return this.checksum.digestSync().data;
    } finally {
      await this.close();
    }
  }

  /** 幂等清空内存批次缓冲并释放底层文件描述符。 */
  async close(): Promise<void> {
    const file = this.file;
    this.file = undefined;
    this.batch = [];
    if (file) await fileIo.close(file);
  }
}
