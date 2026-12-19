/**
 * 模块职责：Web 与跨端 WebView 前端资源的 Rspack 构建与本地开发服务器配置。
 * 调用链与依赖：被 `@rspack/cli`（构建/开发启动）与测试/打包脚本调用；打包入口为 `./src/main.tsx`，产物输出至 `./dist`。
 * 核心约束：
 * - 目标兼容性覆盖 `chrome >= 58`（含 Android 7 旧版系统 WebView）与 `safari >= 15`，SWC 转译目标锁定 `es2015`；
 * - `publicPath: 'auto'` 结合 `scriptLoading: 'defer'` 保证在 HTTP 托管与 Capacitor/离线 `file://` 协议下异步 chunk、字体均可按相对路径加载；
 * - `lazyCompilation: false` 防止开发模式下首次异步加载 Prism 代码高亮或 KaTeX 公式时触发页面重刷丢失会话状态；
 * - 构建期通过 `DefinePlugin` 注入 `__API_ORIGIN__` 与 HTML `application-version` 元标签。
 */
import { readFileSync } from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { defineConfig } from '@rspack/cli'
import { rspack, type Configuration } from '@rspack/core'

const dev = process.env.NODE_ENV !== 'production'
const targets = ['chrome >= 58', 'edge >= 88', 'safari >= 15', 'firefox >= 90']
const root = path.dirname(fileURLToPath(import.meta.url))
const { version } = JSON.parse(
  readFileSync(new URL('./package.json', import.meta.url), 'utf8')
) as { version: string }

const cssLoader = {
  loader: 'builtin:lightningcss-loader',
  options: { targets },
}

/** Rspack 构建工厂的可注入配置项。 */
type ConfigOptions = {
  /** 公开 API 的地址，注入为 __API_ORIGIN__ */
  apiOrigin?: string
  /** 开发服务器配置，支持本地接口代理 */
  devServer?: Configuration['devServer']
}

/**
 * 创建构建配置，支持自定义 API 地址和开发服务器选项。
 * @param options 可选的公开 API 源地址与 devServer 覆盖项
 * @returns 完整的 Rspack Configuration 对象
 */
export const createConfig = ({
  apiOrigin = 'https://api.deepseek.com',
  devServer,
}: ConfigOptions = {}): Configuration => ({
  mode: dev ? 'development' : 'production',
  target: ['web', 'es2017'],
  entry: './src/main.tsx',
  output: {
    path: path.resolve(root, 'dist'),
    // 运行时按当前脚本地址推导资源路径，file:// 下异步 chunk、字体都按相对位置加载
    publicPath: 'auto',
    filename: 'static/js/[name].[contenthash:8].js',
    chunkFilename: 'static/js/async/[name].[contenthash:8].js',
    cssFilename: 'static/css/[name].[contenthash:8].css',
    cssChunkFilename: 'static/css/async/[name].[contenthash:8].css',
    assetModuleFilename: 'static/media/[name].[contenthash:8][ext]',
    clean: true,
  },
  devtool: dev ? 'cheap-module-source-map' : false,
  // 开发模式预编译异步模块，保持首次加载代码高亮和公式时的页面状态
  lazyCompilation: false,
  resolve: {
    extensions: ['.tsx', '.ts', '.js'],
    // 将 .js 导入路径解析到同名 .ts、.tsx 或 .js 文件
    extensionAlias: { '.js': ['.ts', '.tsx', '.js'] },
  },
  module: {
    // CSS Modules 使用默认导出：`import styles from './x.module.css'`
    parser: { 'css/module': { namedExports: false } },
    generator: { 'css/module': { localIdentName: '[local]-[hash:6]' } },
    rules: [
      { test: /\.module\.css$/, type: 'css/module', use: [cssLoader] },
      { test: /\.css$/, exclude: /\.module\.css$/, type: 'css', use: [cssLoader] },
      {
        test: /\.(j|t)sx?$/,
        exclude: /[\\/]node_modules[\\/]/,
        loader: 'builtin:swc-loader',
        options: {
          jsc: {
            target: 'es2015',
            parser: { syntax: 'typescript', tsx: true },
            transform: { react: { runtime: 'automatic', development: dev } },
            externalHelpers: true,
          },
        },
        type: 'javascript/auto',
      },
      {
        test: /\.m?js$/,
        resourceQuery: { not: [/source/] },
        include: /[\\/]node_modules[\\/]/,
        exclude: /[\\/]node_modules[\\/](@swc[\\/]helpers|core-js)[\\/]/,
        loader: 'builtin:swc-loader',
        options: {
          jsc: {
            target: 'es2015',
            parser: { syntax: 'ecmascript' },
          },
        },
        type: 'javascript/auto',
      },
      { test: /mermaid\.min\.js$/, resourceQuery: /source/, type: 'asset/source' },
      { test: /\.(woff2?|ttf|png|svg|ico)$/, type: 'asset/resource' },
    ],
  },
  plugins: [
    // 经典 defer 脚本支持 file:// 页面的资源加载
    new rspack.HtmlRspackPlugin({
      template: './src/index.html',
      favicon: './src/assets/logo.png',
      scriptLoading: 'defer',
      meta: { 'application-version': version },
    }),
    new rspack.DefinePlugin({ __API_ORIGIN__: JSON.stringify(apiOrigin) }),
    new rspack.CopyRspackPlugin({
      patterns: [{ from: path.resolve(root, 'LICENSE'), to: 'LICENSE', toType: 'file' }],
    }),
  ],
  performance: { hints: false },
  devServer: {
    port: 8090,
    historyApiFallback: true,
    proxy: [
      {
        context: ['/auth-api'],
        target: 'https://platform.deepseek.com',
        changeOrigin: true,
      },
    ],
    ...devServer,
  },
})

// eslint-disable-next-line import/no-default-export
export default defineConfig(createConfig())
