/**
 * 模块职责：Portal 前端单页应用的浏览器 DOM 挂载入口，注入全局样式表并在 React `StrictMode` 下挂载根组件 `App`。
 * 调用链与依赖：由 `index.html` 的 `<script type="module" src="/src/main.tsx">` 直接加载，下游渲染 `src/App.tsx` 并加载 `src/index.css`。
 * 核心约束：宿主 HTML 必须提供 `#root` 挂载节点；开启 `StrictMode` 以在开发期暴露不安全的副作用与未清理的异步订阅。
 */
import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { App } from './App';
import './index.css';

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <App />
  </StrictMode>
);
