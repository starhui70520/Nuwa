/**
 * @file AppUpdateModal.module.css.d.ts
 * @description `AppUpdateModal.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`AppUpdateModal.tsx` 应用版本更新提示与下载进度弹窗。
 * - 下游依赖：对应同目录下的 `AppUpdateModal.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 声明更新弹窗主体、版本号元信息、更新日志文本、APK 下载进度条及操作按钮只读类名。
 */
/** 应用更新弹窗 CSS Modules 类名映射表 */
declare const styles: {
  readonly modal: string
  readonly body: string
  readonly meta: string
  readonly notes: string
  readonly progressWrap: string
  readonly progressTrack: string
  readonly progressBar: string
  readonly progressText: string
  readonly actions: string
}
// eslint-disable-next-line import/no-default-export
export default styles
