/**
 * 模块职责：HarmonyOS NEXT 工程根级 Hvigor 构建编排配置，绑定应用级（App/Pack）构建生命周期任务集。
 * 调用链与依赖：上游由 DevEco Studio 或 `hvigorw` CLI 启动时读取；下游驱动 `harmony/entry/hvigorfile.ts` 等子模块构建流水线，依赖 `@ohos/hvigor-ohos-plugin`。
 * 核心约束：必须保持纯静态配置默认导出（`system: appTasks`），不可在构建配置层引入 HarmonyOS 运行时 Kit。
 */
import { appTasks } from '@ohos/hvigor-ohos-plugin';

/** 导出 HarmonyOS 应用工程根级 Hvigor 任务与插件注册表。 */
export default {
  system: appTasks,
  plugins: []
}
