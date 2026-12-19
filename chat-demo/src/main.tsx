/**
 * 模块职责：前端应用浏览器启动入口，按严格时序加载运行时垫片、全局错误日志拦截、KaTeX 公式预热、首帧主题同步并挂载 React 根组件树。
 * 调用链与依赖：作为 `rspack.config.ts` 唯一打包 `entry`，依次执行 `app/polyfills.ts`、`setupErrorLogging()`、`ensureKatex()`、`setupTheme()`，最后在 `#root` 节点渲染 `<ErrorBoundary><App /></ErrorBoundary>`。
 * 核心约束：
 * - `./app/polyfills.js` 必须保持在文件第 1 条 import，确保老旧 WebView 在解析后续模块前已具备 ES2020+ 原型与全局对象；
 * - `setupTheme()` 在 `createRoot(...).render` 之前同步执行，杜绝暗色模式首屏闪白；
 * - `ensureKatex()` 异步预热失败时静默吞掉异常，不得阻塞应用主界面挂载。
 */
import './app/polyfills.js'
import { createRoot } from 'react-dom/client'
import { App } from './app/App.js'
import { ErrorBoundary } from './app/ErrorBoundary.js'
import { setupTheme } from './app/theme.js'
import { setupErrorLogging } from './services/errorLog.js'
import { ensureKatex } from './services/markdown/katex.js'
import './app/theme.css'
import './app/global.css'

setupErrorLogging()
void Promise.resolve(ensureKatex()).catch(() => {})
setupTheme()

createRoot(document.getElementById('root') as HTMLElement).render(
  <ErrorBoundary>
    <App />
  </ErrorBoundary>
)
