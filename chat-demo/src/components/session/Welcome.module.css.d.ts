/**
 * @file Welcome.module.css.d.ts
 * @description `Welcome.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`Welcome.tsx` 新对话欢迎首页组件。
 * - 下游依赖：对应同目录下的 `Welcome.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 声明首页外层容器 `container`、主体区 `welcome`、品牌问候栏 `greeting` 与 Logo `welcomeLogo` 只读类名。
 */
/** 新建对话欢迎页 CSS Modules 类名映射表 */
declare const styles: {
  readonly "container": string;
  readonly "welcome": string;
  readonly "greeting": string;
  readonly "welcomeLogo": string;
};
export = styles;
