/**
 * 模块职责：跟踪创作工作室（Character Studio）角色与调用记录引用的本地头像文件代数，安全回收未发布暂存文件、被替换旧头像及冷启动孤立文件。
 * 调用链与依赖：上游由 `NativeCharacterStudioStorage` 在头像保存、快照加载与快照原子发布后调用；下游依赖 `@kit.CoreFileKit` 与 `./NativeCharacterStudio`。
 * 核心约束：
 * 1. 仅匹配工作室目录下严格符合 `avatar_<id>.(png|jpg|jpeg|webp)` 命名规则的文件（`owned()`）才允许被本追踪器删除，绝不误删状态 JSON 或外部 URI。
 * 2. 当快照重命名成功但目录 `fsync` 失败（`synced === false`）时，掉电可能导致文件系统回退至旧快照，此时必须将旧代头像移入 `retained` 保留集而非立即删除，直至下一次同步发布或重启确认后才物理清理。
 * 3. `loaded()` 启动清扫仅删除未被引用、不在暂存/保留集且修改时间超过 10 分钟的陈旧孤立头像，防止误删并发导入中的新头像。
 */
import { fileIo } from '@kit.CoreFileKit';
import type { CharacterStudioSnapshot } from './NativeCharacterStudio';

/** 提取工作室快照中所有角色卡与历史调用记录正在引用的头像 URI 集合。 */
function references(snapshot: CharacterStudioSnapshot): Set<string> {
  const paths = new Set<string>();
  for (const card of snapshot.characters) {
    if (card.avatarUri) paths.add(card.avatarUri);
  }
  for (const invocation of snapshot.invocations) {
    if (invocation.avatarUri) paths.add(invocation.avatarUri);
  }
  return paths;
}

function owned(directory: string, path: string): boolean {
  const prefix = directory + '/';
  return path.startsWith(prefix) && /^avatar_[\w-]+\.(?:png|jpe?g|webp)$/.test(path.slice(prefix.length));
}

/** 工作室本地头像文件三态（当前已发布 `current`、事务暂存 `staged`、待同步保留 `retained`）引用计数与垃圾回收器。 */
export class NativeStudioAvatarFiles {
  private current: Set<string> = new Set<string>();
  private staged: Set<string> = new Set<string>();
  private retained: Set<string> = new Set<string>();

  /** 登记刚写入磁盘但尚未随快照发布的暂存头像路径。 */
  stage(path: string): void {
    this.staged.add(path);
  }

  /** 在快照发布失败或导入中止时回收未被当前或保留代次引用的暂存头像文件。 */
  async abandon(directory: string, path: string): Promise<void> {
    if (!this.staged.delete(path) || this.current.has(path) || this.retained.has(path) || !owned(directory, path)) return;
    await fileIo.unlink(path).catch(() => {});
  }

  /** 用刚加载成功的工作室快照初始化活跃引用集，并清扫超过 10 分钟的孤立陈旧头像文件。 */
  async loaded(directory: string, snapshot: CharacterStudioSnapshot): Promise<void> {
    this.current = references(snapshot);
    const names = await fileIo.listFile(directory).catch((): string[] => []);
    const cutoff = Date.now() - 10 * 60 * 1000;
    for (const name of names) {
      const path = directory + '/' + name;
      if (!owned(directory, path) || this.current.has(path) || this.retained.has(path) || this.staged.has(path)) continue;
      try {
        const stat = await fileIo.stat(path);
        if (stat.isFile() && stat.mtime * 1000 < cutoff) await fileIo.unlink(path);
      } catch {
        // Stale file cleanup cannot invalidate a successfully loaded studio.
      }
    }
  }

  /** 在新快照发布后推进引用代数；仅当目录同步确认完成（`synced === true`）时才物理删除已退役的旧代头像。 */
  async published(directory: string, snapshot: CharacterStudioSnapshot, synced: boolean): Promise<void> {
    const next = references(snapshot);
    for (const path of next) this.staged.delete(path);
    for (const path of this.current) {
      if (!next.has(path) && owned(directory, path)) this.retained.add(path);
    }
    this.current = next;
    // A failed directory sync may revert the rename on power loss. Keep both
    // generations until the next confirmed publication or a verified restart.
    if (!synced) return;
    for (const path of this.retained) {
      if (next.has(path) || this.staged.has(path) || !owned(directory, path)) continue;
      await fileIo.unlink(path).catch(() => {});
    }
    this.retained.clear();
  }
}
