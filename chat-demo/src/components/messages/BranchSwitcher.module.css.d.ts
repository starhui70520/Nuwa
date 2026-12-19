/**
 * @file BranchSwitcher.module.css.d.ts
 * @description `BranchSwitcher.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`BranchSwitcher.tsx` 消息多版本分支切换器。
 * - 下游依赖：对应同目录下的 `BranchSwitcher.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 声明分支切换外层容器 `switcher`、翻转左箭头 `previous` 与页码计数 `count` 只读类名。
 */
/** 消息分支版本切换器 CSS Modules 类名映射表 */
declare const styles: {
  readonly "switcher": string;
  readonly "previous": string;
  readonly "count": string;
};
export = styles;

