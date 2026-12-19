/**
 * @file ContextStatus.module.css.d.ts
 * @description `ContextStatus.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`ContextStatus.tsx`（含顶栏四色环形指示器、`SessionSettingsModal` 会话设置弹窗与 `SelectiveRoundsExportModal` 轮次导出弹窗）。
 * - 下游依赖：对应同目录下的 `ContextStatus.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 声明绿/黄/橙/红四级上下文水位圆环与进度条、开关滑块、压缩记忆列表、轮次多选导出及二次确认弹窗只读类名。
 */
/** 会话上下文水位与记忆管理组件 CSS Modules 类名映射表 */
declare const styles: {
  readonly trigger: string
  readonly ring: string
  readonly ringSpinning: string
  readonly ringTrack: string
  readonly ringFill: string
  readonly levelGreen: string
  readonly levelYellow: string
  readonly levelOrange: string
  readonly levelRed: string
  readonly modal: string
  readonly modalMain: string
  readonly overview: string
  readonly tokenLine: string
  readonly barTrack: string
  readonly barFill: string
  readonly barGreen: string
  readonly barYellow: string
  readonly barOrange: string
  readonly barRed: string
  readonly subMeta: string
  readonly divider: string
  readonly settingRow: string
  readonly settingText: string
  readonly settingTitle: string
  readonly settingDesc: string
  readonly switchTrack: string
  readonly switchTrackOn: string
  readonly switchThumb: string
  readonly sectionTitle: string
  readonly emptyState: string
  readonly memoryList: string
  readonly memoryItem: string
  readonly memoryHeader: string
  readonly memoryTitleWrap: string
  readonly memoryTitle: string
  readonly editedDot: string
  readonly memoryMeta: string
  readonly memoryBody: string
  readonly keywordsRow: string
  readonly keywordChip: string
  readonly summaryText: string
  readonly editor: string
  readonly itemActions: string
  readonly btn: string
  readonly btnPrimary: string
  readonly btnGhostDanger: string
  readonly modalFooter: string
  readonly footerHint: string
  readonly quickRow: string
  readonly quickInfo: string
  readonly quickBlock: string
  readonly quickTitle: string
  readonly quickDesc: string
  readonly btnIcon: string
  readonly sectionHeaderRow: string
  readonly selectExportToolbar: string
  readonly selectExportActions: string
  readonly formatTabs: string
  readonly formatTab: string
  readonly formatTabActive: string
  readonly roundList: string
  readonly roundItem: string
  readonly roundItemSelected: string
  readonly roundCheck: string
  readonly roundCheckSelected: string
  readonly roundContent: string
  readonly roundMeta: string
  readonly roundPreview: string
  readonly roundReplyPreview: string
  readonly exportFooterBtns: string
  readonly quickActions: string
  readonly btnDanger: string
  readonly undoBanner: string
  readonly undoBannerText: string
  readonly confirmBody: string
}
export = styles
