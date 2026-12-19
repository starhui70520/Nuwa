/**
 * @file FallbackImage.tsx
 * @description 无样式三态加载兜底图片基础组件（模块职责：封装图片 `loading` 骨架屏、`loaded` 正常呈现与 `error` 失败占位图标的状态切换逻辑，视觉样式完全交由调用方 CSS 类名控制）。
 *
 * 调用链与组件层级：
 * - 上游调用方：`SiteLogo.tsx`（渲染搜索来源站点 Favicon 图标，并以 `url` 作为 `key` 重置三态）。
 * - 下游依赖：React `memo` 与 `useState`（纯受控样式类名注入）。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 加载期间保持 `<img>` 挂载但设为 `display: none`，以便浏览器发起图片请求并在完成后触发 `onLoad` / `onError` 切换至真实图片或 `fallback` 节点；装饰性站点图标默认 `alt=""`。
 * - 状态初始化依赖首次挂载时的 `src`，当上游动态变更 `src` 时需配合 `key={src}` 重置内部 `loadResult` 状态。
 */
import { CSSProperties, ReactNode, memo, useState } from 'react'

/**
 * 带加载兜底的图片：loading 骨架占位 → 成功显示 → 失败展示 fallback 内容。
 * 只提供三态行为，视觉全部由调用方类名决定。
 */
export const FallbackImage = memo(function FallbackImage({
  src,
  fallback,
  className,
  imgClassName,
  skeletonClassName,
  fallbackClassName,
  style,
}: {
  src: string
  /** 加载失败（或 src 为空）时展示的兜底内容 */
  fallback: ReactNode
  /** 容器类名，尺寸 / 圆角 / 背景由调用方定义 */
  className: string
  imgClassName: string
  /** loading 骨架占位层类名 */
  skeletonClassName: string
  /** 兜底内容包裹层类名 */
  fallbackClassName: string
  style: CSSProperties | undefined
}) {
  const [loadResult, setLoadResult] = useState<'loading' | 'error' | 'loaded'>(
    src ? 'loading' : 'error'
  )

  return (
    <div className={className} style={style}>
      {loadResult !== 'error' ? (
        <img
          src={src}
          alt=""
          onLoad={() => setLoadResult('loaded')}
          onError={() => setLoadResult('error')}
          style={{ display: loadResult === 'loaded' ? 'block' : 'none' }}
          className={imgClassName}
        />
      ) : null}
      {loadResult === 'error' ? <div className={fallbackClassName}>{fallback}</div> : null}
      {loadResult === 'loading' ? <div className={skeletonClassName} /> : null}
    </div>
  )
})
