/**
 * 模块职责：隔离规模基准测试包（`com.rankchord.nuwascale`）的无头占位主页面，在后台探针运行期间维持极简静态视图以免 UI 渲染开销干扰存储与 RDB 计时。
 * 调用链与依赖：由 `stage.mjs` / `stage-dense.mjs` 注册进 `main_pages.json` 并由 `ScaleAbility` 或非 UI 模式的 `DenseAbility` 加载。
 * 核心约束：
 * 1. 页面不持有任何业务状态、网络监听或定时动画，保持零额外内存与帧绘制负载。
 */
@Entry
@Component
struct ScalePage {
  build() {
    Column() {
      Text('Nuwa · isolated history benchmark').fontSize(17)
    }.width('100%').height('100%').justifyContent(FlexAlign.Center)
  }
}
