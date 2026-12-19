/**
 * 模块职责：HarmonyOS `entry` 主 HAP 模块的 Hvigor 构建脚本，挂载 HAP 编译、C++ NAPI（`libnuwa_avif`）交叉编译与资源打包任务。
 * 调用链与依赖：上游由工程根级 `harmony/hvigorfile.ts` 统一调度；下游根据 `build-profile.json5` 与 `module.json5` 编译 `src/main/ets`、`src/main/cpp` 及 `rawfile`。
 * 核心约束：必须维持 `hapTasks` 系统任务绑定结构，确保 ArkTS 静态检查、CMake 原生库产物与 HAP 签名流程一致。
 */
import { hapTasks } from '@ohos/hvigor-ohos-plugin';

/** 导出 `entry` 主 HAP 模块的 Hvigor 构建系统与自定义插件列表。 */
export default {
  system: hapTasks,
  plugins: []
}
