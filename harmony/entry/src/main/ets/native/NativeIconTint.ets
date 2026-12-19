/**
 * 模块职责：将 ArkUI `ResourceColor` 转换为 `Image.colorFilter` 所需的 4x5 RGBA 颜色置换矩阵，实现单色纯白/Alpha 图标的动态主题着色。
 * 调用链与依赖：上游由 `NativeDocumentCard.ets`、`NativeMessageCopyButton.ets` 等图标渲染组件调用；下游依赖 `@kit.ArkUI` `ColorMetrics`。
 * 核心约束：输出长度为 20 的行优先浮点矩阵，忽略源像素 RGB 分量、仅按源像素 Alpha 乘目标颜色透明度并叠加目标 RGB 偏移。
 */
import { ColorMetrics } from '@kit.ArkUI';

/**
 * 根据给定的 `ResourceColor` 构造 4x5 颜色滤镜数组，供 `Image().colorFilter(...)` 着色使用。
 */
export function nativeIconTint(color: ResourceColor): number[] {
  const tint = ColorMetrics.resourceColor(color);
  return [
    0, 0, 0, 0, tint.red / 255,
    0, 0, 0, 0, tint.green / 255,
    0, 0, 0, 0, tint.blue / 255,
    0, 0, 0, tint.alpha / 255, 0,
  ];
}
