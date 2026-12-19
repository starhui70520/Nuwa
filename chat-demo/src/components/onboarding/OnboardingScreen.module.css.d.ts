/**
 * @file OnboardingScreen.module.css.d.ts
 * @description `OnboardingScreen.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`OnboardingScreen.tsx` 初始鉴权与接入方式引导全屏页。
 * - 下游依赖：对应同目录下的 `OnboardingScreen.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 声明全屏引导容器、顶栏导航、品牌主视觉区、胶囊主次按钮及 API 配置表单字段只读类名。
 */
/** 初始鉴权引导页 CSS Modules 类名映射表 */
declare const styles: {
  readonly "screen": string;
  readonly "topBar": string;
  readonly "topAction": string;
  readonly "hero": string;
  readonly "heroLogo": string;
  readonly "heroTitle": string;
  readonly "bottom": string;
  readonly "pillButton": string;
  readonly "pillPrimary": string;
  readonly "formGroup": string;
  readonly "field": string;
  readonly "fieldLabel": string;
  readonly "inputPill": string;
  readonly "rowBetween": string;
  readonly "helperLink": string;
  readonly "errorText": string;
  readonly "footerNote": string;
};
export = styles;
