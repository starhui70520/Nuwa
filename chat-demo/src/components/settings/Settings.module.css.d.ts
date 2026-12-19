/**
 * @file Settings.module.css.d.ts
 * @description `Settings.module.css` 的 TypeScript CSS Modules 类型声明文件。
 *
 * 调用链与组件层级：
 * - 上游调用方：`SettingsDialog.tsx` 与 `ApiKeyField.tsx`。
 * - 下游依赖：对应同目录下的 `Settings.module.css` 样式表类名映射。
 *
 * 核心交互与无障碍/渲染状态约束：
 * - 声明设置弹窗/底部抽屉头部、分组卡片行、内联选择器约束、API Key 掩码与输入框、导入/删除确认弹窗及开关滑块只读类名。
 */
/** 全局设置中心 CSS Modules 类名映射表 */
declare const styles: {
  readonly "dialog": string;
  readonly "dialogMain": string;
  readonly "sheetHeader": string;
  readonly "headerButton": string;
  readonly "headerSpacer": string;
  readonly "sheetTitle": string;
  readonly "content": string;
  readonly "groupTitle": string;
  readonly "groupFooter": string;
  readonly "groupCard": string;
  readonly "cardGap": string;
  readonly "signOutCard": string;
  readonly "groupRow": string;
  readonly "groupRowButton": string;
  readonly "rowIcon": string;
  readonly "rowLabel": string;
  readonly "rowValue": string;
  readonly "rowChevron": string;
  readonly "locationGroupRow": string;
  readonly "inlineLocation": string;
  readonly "inlineSelectClamp": string;
  readonly "cell": string;
  readonly "row": string;
  readonly "text": string;
  readonly "label": string;
  readonly "labelWithBadge": string;
  readonly "limitedBadge": string;
  readonly "apiKeyActions": string;
  readonly "uploadButton": string;
  readonly "description": string;
  readonly "error": string;
  readonly "apiKey": string;
  readonly "apiKeySaved": string;
  readonly "apiKeyInput": string;
  readonly "apiKeyMask": string;
  readonly "divider": string;
  readonly "confirm": string;
  readonly "cellButton": string;
  readonly "actionGroup": string;
  readonly "mobileConfirm": string;
  readonly "importConfirm": string;
  readonly "importConfirmText": string;
  readonly "deleteConfirm": string;
  readonly "deleteActions": string;
  readonly "switchTrack": string;
  readonly "switchTrackOn": string;
  readonly "switchThumb": string;
};
export = styles;
