/**
 * @fileoverview KaTeX 数学与化学公式（mhchem）渲染引擎的单飞（Single-flight）异步懒加载器。
 *
 * 模块职责：
 * - 合并同一时刻挂载的多个公式块对 `katex`、`katex/contrib/mhchem` 与 `katex.min.css` 的并发动态加载请求；
 * - 加载成功后同步缓存实例供 `currentKatex()` 零异步闪烁直出，网络抖动导致加载失败时自动清空 `pending` 允许下次重试。
 *
 * 调用链与依赖：
 * - 上游：Markdown 行内与块级数学公式渲染组件；
 * - 下游：`katex`、`katex/contrib/mhchem`、`katex/dist/katex.min.css`。
 *
 * 核心约束：
 * - 首包绝不静态打包 KaTeX 及其字体样式，仅在对话出现数学公式节点时按需拉取。
 */

/** KaTeX 默认导出渲染模块类型。 */
export type Katex = typeof import('katex').default

/** 同时挂载的公式共享加载任务。失败时释放任务，后续渲染和联网事件可重试。 */
export const createKatexLoader = (load: () => Promise<Katex>) => {
  let loaded: Katex | null = null
  let pending: Promise<Katex> | null = null
  const ensure = (): Katex | Promise<Katex> => {
    if (loaded) {
      return loaded
    }
    pending ??= load()
      .then((value) => (loaded = value))
      .finally(() => {
        pending = null
      })
    return pending
  }
  return { ensure, current: () => loaded }
}

const loader = createKatexLoader(async () => {
  const [module] = await Promise.all([
    import('katex'),
    import('katex/contrib/mhchem'),
    import('katex/dist/katex.min.css'),
  ])
  return module.default
})

/** 确保 KaTeX 引擎与样式已加载（已就绪时同步返回实例，否则返回共享加载 Promise）。 */
export const ensureKatex = loader.ensure
/** 同步读取当前已加载完成的 KaTeX 实例（尚未加载完成时返回 `null`）。 */
export const currentKatex = loader.current
