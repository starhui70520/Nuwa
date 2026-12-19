/**
 * 模块职责：会话目录 v2 文件的轻量内存快照凭证（`NativeCatalogPayload`），支持在不驻留全量行数据或长开文件句柄的前提下执行 SHA-256 完整性校验与流式头部原子替换。
 * 调用链与依赖：
 * - 上游：由 `NativeChatStorage`（会话选中态/目录头部快速 checkpoint 与失败重试防覆盖）持有并调用；
 * - 下游：依赖 `@kit.CoreFileKit`（`fileIo`）、`@kit.CryptoArchitectureKit`（`SHA256` 摘要）与 `./NativeDevicePerf`（`yieldNativeTurn`）。
 * 核心约束：
 * 1. 防陈旧内存覆盖外部更新：一旦 `replaceHeader` 启动即将 `needsRecheck` 置为 `true`；若快速头部替换失败并回退全量保存，调用方必须先调 `verifyAfterFailure(path)` 校验磁盘原文件的大小、头部字节与整文件 SHA-256 未被篡改；
 * 2. 变长头部无损流式重写：`replaceHeader` 先写入新 UTF-8 头部到临时文件，再边校验原文件 SHA-256 边跳过旧头部长度复制剩余正文并 `fsync`，最后回读验证临时文件且通过 `ino/size/mtime/ctime` 四元组确认原文件在此期间未被并发替换。
 */
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { yieldNativeTurn } from './NativeDevicePerf';

const COPY_BYTES = 512 * 1024;
const encoder = new util.TextEncoder();
type ConsumeCatalogBytes = (part: ArrayBuffer, offset: number) => Promise<void>;

/** 更新流式 SHA-256 摘要并将字节块完整写入目标文件描述符（处理短写）。 */
async function writePart(fd: number, bytes: ArrayBuffer, digest: cryptoFramework.Md): Promise<void> {
  digest.updateSync({ data: new Uint8Array(bytes) });
  let remaining = bytes;
  while (remaining.byteLength > 0) {
    const written = await fileIo.write(fd, remaining).catch((): number => {
      throw new Error('Could not write native conversation history');
    });
    if (written <= 0 || written > remaining.byteLength) throw new Error('Could not write native selection');
    if (written === remaining.byteLength) return;
    remaining = remaining.slice(written);
  }
}

/**
 * 对应单次已校验会话目录文件的不可变头部字节、文件总长与整文件 SHA-256 摘要凭证。
 */
export class NativeCatalogPayload {
  private readonly header: Uint8Array;
  private readonly digest: Uint8Array;
  private readonly size: number;
  private needsRecheck: boolean = false;

  constructor(header: string, size: number, digest: Uint8Array) {
    this.header = encoder.encodeInto(header);
    this.size = size;
    this.digest = digest;
  }

  /**
   * 在快速头部 checkpoint 失败准备回退全量覆写前，重校验磁盘文件是否仍与内存目录快照一致，防止陈旧行数据覆盖更新后的文件。
   */
  async verifyAfterFailure(path: string): Promise<void> {
    if (!this.needsRecheck) return;
    await this.readVerified(path);
    this.needsRecheck = false;
  }

  /** 按 512KiB 分块读取 `path`，校验文件大小、旧头部前缀与全文件 SHA-256，可选将每块数据转发给 `consume` 流式写出。 */
  private async readVerified(path: string, consume?: ConsumeCatalogBytes): Promise<fileIo.Stat> {
    const source = await fileIo.open(path, fileIo.OpenMode.READ_ONLY);
    try {
      const before = await fileIo.stat(source.fd);
      if (before.size !== this.size) throw new Error('Native selection catalog size changed');
      const checksum = cryptoFramework.createMd('SHA256');
      const buffer = new ArrayBuffer(COPY_BYTES);
      let offset = 0;
      let tick = Date.now();
      while (offset < this.size) {
        const length = Math.min(buffer.byteLength, this.size - offset);
        const read = await fileIo.read(source.fd, buffer, { length });
        if (read <= 0 || read > length) throw new Error('Incomplete native selection catalog read');
        const part = read === buffer.byteLength ? buffer : buffer.slice(0, read);
        const bytes = new Uint8Array(part);
        checksum.updateSync({ data: bytes });
        for (let i = 0; i < read && offset + i < this.header.length; i++) {
          if (bytes[i] !== this.header[offset + i]) throw new Error('Native selection header changed');
        }
        if (consume) await consume(part, offset);
        offset += read;
        if (Date.now() - tick >= 12) {
          await yieldNativeTurn();
          tick = Date.now();
        }
      }
      const actual = checksum.digestSync().data;
      if (actual.length !== this.digest.length ||
        !actual.every((byte: number, i: number): boolean => byte === this.digest[i])) {
        throw new Error('Native selection catalog checksum changed');
      }
      return before;
    } finally {
      await fileIo.close(source);
    }
  }

  /**
   * 在不改动原文件的前提下，于 `temporary` 临时路径流式生成替换了新 UTF-8 `header` 的完整目录文件并完成双端哈希与 inode 复核，返回新凭证（原子 `rename` 由上层存储队列执行）。
   */
  async replaceHeader(path: string, temporary: string, header: string): Promise<NativeCatalogPayload> {
    this.needsRecheck = true;
    const next = encoder.encodeInto(header);
    const checksum = cryptoFramework.createMd('SHA256');
    const target = await fileIo.open(temporary,
      fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    let sourceStat: fileIo.Stat;
    try {
      await writePart(target.fd, next.buffer as ArrayBuffer, checksum);
      sourceStat = await this.readVerified(path, async (part: ArrayBuffer, offset: number): Promise<void> => {
        const skip = this.header.length - offset;
        if (skip < part.byteLength) await writePart(target.fd, skip > 0 ? part.slice(skip) : part, checksum);
      });
      await fileIo.fsync(target.fd);
    } finally {
      await fileIo.close(target);
    }
    const result = new NativeCatalogPayload(header, this.size - this.header.length + next.length,
      checksum.digestSync().data);
    await result.readVerified(temporary);
    const current = await fileIo.stat(path);
    if (current.ino !== sourceStat.ino || current.size !== sourceStat.size ||
      current.mtime !== sourceStat.mtime || current.ctime !== sourceStat.ctime) {
      throw new Error('Native selection source replaced');
    }
    this.needsRecheck = false;
    return result;
  }
}
