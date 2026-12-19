/**
 * 模块职责：Portal 前端单页应用（RankChord 官网、Nuwa 下载页与统一管理控制台）的 Vite 构建与本地开发代理配置。
 * 调用链与依赖：由 `pnpm run dev:client` 与 `pnpm run build:client` 加载；集成 `@vitejs/plugin-react` 与 `@tailwindcss/vite`，并将构建产物输出至 `dist/client` 供生产环境 Express 静态托管。
 * 核心约束：
 *   1. 构建目录约束：`outDir` 必须固定为 `dist/client`，与 `server/index.ts` 生产模式下 `path.resolve(__dirname, '../client')` 静态资源目录严格对齐。
 *   2. 开发跨域代理：本地开发时前端运行在 5173 端口，所有 `/api` 前缀请求统一代理至本地 3100 端口的 Express 后端并开启 `changeOrigin`，保持与生产同源部署一致的相对路径调用契约。
 */
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import tailwindcss from '@tailwindcss/vite';

/** Vite 客户端构建与开发服务器配置导出 */
export default defineConfig({
  plugins: [react(), tailwindcss()],
  build: {
    outDir: 'dist/client',
    emptyOutDir: true
  },
  server: {
    port: 5173,
    proxy: {
      '/api': {
        target: 'http://localhost:3100',
        changeOrigin: true
      }
    }
  }
});
