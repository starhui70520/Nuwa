/**
 * 模块职责：会话消息多分支（重新生成/编辑分支）切换时的列表视口滚动锚点保持器。
 * 调用链与依赖：
 * - 上游：由 `NativeChat.ets` 在用户点击分支切换箭头前后读取锚点坐标并触发异步对齐恢复；
 * - 下游：依赖 `@kit.ArkUI`（`UIContext`、`ComponentUtils.getRectangleById`、`Scroller`、`LengthMetrics`）。
 * 核心约束：
 * 1. 懒加载列表高度突变补偿：分支切换会导致当前消息行高度剧烈变化，ArkUI `List` 可能丢弃原先的绝对滚动偏移；`restore()` 以 16ms 帧间隔最多重试 `4` 次（`MAX_LAYOUT_ATTEMPTS`），通过 `scrollToIndex(..., extraOffset)` 将分支控制栏精确对齐回切换前的屏幕纵向 `vp` 坐标（误差 `< 0.5vp` 即收敛停止）；
 * 2. 竞态防护：每次新切换或页面卸载必须先调用 `cancel()` 清理未决定时器，并在每次帧回调中校验 `isCurrent()` 谓词。
 */
import { LengthMetrics, UIContext } from '@kit.ArkUI';

const LAYOUT_FRAME_MS = 16;
const MAX_LAYOUT_ATTEMPTS = 4;

/** 生成指定消息分支切换控制栏的全局唯一组件节点 ID。 */
export function nativeBranchControlsId(messageId: string): string {
  return 'nuwa-branch-controls-' + messageId;
}

/** 查询指定消息分支控制栏当前相对于窗口顶部的 `vp` 纵坐标；若节点尚未挂载或滚出懒加载视口则返回 `undefined`。 */
export function nativeBranchControlsTop(context: UIContext, messageId: string): number | undefined {
  try {
    const area = context.getComponentUtils().getRectangleById(nativeBranchControlsId(messageId));
    if (area.size.height <= 0 || !Number.isFinite(area.windowOffset.y)) return undefined;
    return context.px2vp(area.windowOffset.y);
  } catch {
    // A version can be outside the viewport while the lazy list is replacing it.
    return undefined;
  }
}

/** 分支切换后的多帧渐进式列表滚动位置恢复控制器。 */
export class NativeBranchScrollAnchor {
  private timer: number = -1;

  /** 取消挂起的帧对齐定时器。 */
  cancel(): void {
    if (this.timer >= 0) clearTimeout(this.timer);
    this.timer = -1;
  }

  /**
   * 在布局刷新后的最多 4 个 16ms 帧周期内，持续把 `messageId` 的分支控制栏对齐回目标窗口纵坐标 `top`。
   */
  restore(context: UIContext, scroller: Scroller, messageId: string, listIndex: number, top: number,
    isCurrent: () => boolean): void {
    this.cancel();
    let attempt = 0;
    const align = (): void => {
      this.timer = -1;
      if (!isCurrent()) return;
      const currentTop = nativeBranchControlsTop(context, messageId);
      const row = scroller.getItemRect(listIndex);
      if (currentTop !== undefined && row.height > 0) {
        const distance = currentTop - top;
        if (Math.abs(distance) < 0.5) return;
        // The list can discard its previous absolute scroll offset when this row changes height.
        scroller.scrollToIndex(listIndex, false, ScrollAlign.START, {
          extraOffset: LengthMetrics.vp(distance - row.y),
        });
      } else if (attempt === 0) {
        scroller.scrollToIndex(listIndex, false, ScrollAlign.START);
      }
      if (++attempt < MAX_LAYOUT_ATTEMPTS) this.timer = setTimeout(align, LAYOUT_FRAME_MS);
    };
    this.timer = setTimeout(align, LAYOUT_FRAME_MS);
  }
}
