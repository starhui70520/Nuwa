/**
 * 模块职责：Capacitor 跨端原生容器构建与运行时配置（Android / iOS WebView 宿主入口）。
 * 调用链与依赖：供 `@capacitor/cli` 在 `cap sync` / `cap copy` 阶段读取，将 Rspack 构建产物 `dist` 打包进原生工程。
 * 核心约束：
 * - `appId` 必须与 Android `applicationId` 及 iOS Bundle Identifier 保持严格一致（`com.rankchord.nuwa`）；
 * - `SystemBars.initialViewportFitValueHint = 'cover'` 确保全面屏安全区与沉浸式状态栏首帧无跳变。
 */
import type { CapacitorConfig } from '@capacitor/cli';

/** Nuwa 客户端 Capacitor 原生宿主全局配置对象。 */
const config: CapacitorConfig = {
  appId: 'com.rankchord.nuwa',
  appName: 'Nuwa',
  webDir: 'dist',
  plugins: {
    SystemBars: {
      initialViewportFitValueHint: 'cover',
    },
  },
};

export default config;
