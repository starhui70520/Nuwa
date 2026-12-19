/**
 * 模块职责：大规模备份 ZIP 导出的流式三文件落盘协调器（主 `.part` 数据流 + `.index` 会话索引旁路文件 + `.central` 中央目录旁路文件）。
 * 调用链与依赖：
 * - 上游：由 `NativeChatBackup.ets` 在导出全量原生备份压缩包时调用；
 * - 下游：依赖 `./NativeBackupFiles`（`writeBackupFile` / `withBackupInput`）、`./NativeBackupIndex`（`MAX_ROW_CHARS`）与 `./NativeBackupZip`（`NativeBackupZipWriter` / `NativeBackupChecksum`）。
 * 核心约束：
 * 1. 恒定堆内存峰值：通过 `256 KiB`（`BLOCK`）写缓冲聚合百万级小写入，将中央目录与会话索引分别暂存至同目录旁路文件，绝不在 ArkTS 堆中驻留完整索引或目录树；
 * 2. 端到端校验与原子发布：`.index` 旁路文件写完后重新回读追加进 ZIP，比对字节数与 CRC32 校验和；`.central` 目录同样经 CRC 校验写回尾部并 `fsync`，最后调用 `assertCurrent()` 确认任务未取消后才 `rename` 原子替换目标路径；`finally` 无条件清理所有临时旁路文件。
 */
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { withBackupInput, writeBackupFile } from './NativeBackupFiles';
import { MAX_ROW_CHARS } from './NativeBackupIndex';
import { backupUtf8, NativeBackupChecksum, NativeBackupZipInput, NativeBackupZipWriter } from './NativeBackupZip';

type WriteChunk = (bytes: Uint8Array) => Promise<void>;
type WriteContents = (writer: NativeBackupZipWriter, indexRow: (row: Object) => Promise<void>) => Promise<void>;

const BLOCK = 256 * 1024;

/** 以 256KiB 内存块聚合小粒度写入并刷盘（含末尾余量刷写与底层 `fsync`）。 */
async function bufferedFile(path: string, action: (write: WriteChunk) => Promise<void>): Promise<void> {
  await writeBackupFile(path, true, async (write: WriteChunk): Promise<void> => {
    const buffer = new Uint8Array(BLOCK);
    let used = 0;
    const append = async (bytes: Uint8Array): Promise<void> => {
      let position = 0;
      while (position < bytes.length) {
        if (!used && bytes.length - position >= BLOCK) {
          await write(bytes.subarray(position, position + BLOCK));
          position += BLOCK;
          continue;
        }
        const length = Math.min(bytes.length - position, BLOCK - used);
        buffer.set(bytes.subarray(position, position + length), used);
        used += length;
        position += length;
        if (used === BLOCK) {
          await write(buffer);
          used = 0;
        }
      }
    };
    await action(append);
    if (used) await write(buffer.subarray(0, used));
  });
}

/**
 * 使用同目录临时文件与 `.index` / `.central` 双旁路文件流式生成完整备份 ZIP，校验无误且 `assertCurrent()` 通过后原子重命名为 `path`。
 */
export async function writeBackupOutput(path: string, indexName: string, contents: WriteContents,
  assertCurrent: () => void): Promise<void> {
  const temporary = path + '.' + util.generateRandomUUID(true) + '.part';
  const directory = temporary + '.central';
  const index = temporary + '.index';
  try {
    await bufferedFile(temporary, async (write: WriteChunk): Promise<void> => {
      let writer: NativeBackupZipWriter | undefined;
      await bufferedFile(directory, async (stage: WriteChunk): Promise<void> => {
        const zip = new NativeBackupZipWriter(write, stage);
        writer = zip;
        const digest = new NativeBackupChecksum();
        await bufferedFile(index, async (append: WriteChunk): Promise<void> => {
          let count = 0;
          const put = async (bytes: Uint8Array): Promise<void> => {
            digest.append(bytes);
            await append(bytes);
          };
          await put(Uint8Array.of(91));
          await contents(zip, async (row: Object): Promise<void> => {
            const text = JSON.stringify(row);
            if (text.length > MAX_ROW_CHARS) throw new Error('单个会话的索引信息过长。');
            await put(backupUtf8((count++ === 0 ? '' : ',') + text));
          });
          await put(Uint8Array.of(93));
        });
        await withBackupInput<void>(index, async (source: NativeBackupZipInput): Promise<void> => {
          if (source.size !== digest.size || await zip.add(indexName, source) !== digest.value()) {
            throw new Error('备份会话索引写入校验失败。');
          }
        });
      });
      await withBackupInput<void>(directory, async (source: NativeBackupZipInput): Promise<void> => {
        if (!writer) throw new Error('备份目录尚未生成。');
        await writer.finish(source);
      });
    });
    assertCurrent();
    await fileIo.rename(temporary, path);
  } finally {
    await fileIo.unlink(temporary).catch(() => {});
    await fileIo.unlink(index).catch(() => {});
    await fileIo.unlink(directory).catch(() => {});
  }
}
