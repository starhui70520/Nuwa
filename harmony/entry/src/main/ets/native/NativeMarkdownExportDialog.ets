/**
 * 模块职责：提供“Markdown 导出选项”自定义弹窗（`NativeMarkdownExportDialog`），以两行 Toggle 展示“包含深度思考”与“包含消息时间”开关，并提供“导出”/“取消”操作入口。
 * 调用链与依赖：上游由 `pages/NativeChat.ets` 在用户于“导出全部对话”“多选导出”“分享对话”的格式选择中选用 Markdown、以及记忆面板自选轮次 Markdown 导出前通过 `CustomDialogController` 弹出；下游仅依赖 `./NativeLocation`（`NativeLocale`）。
 * 核心约束：
 * 1. 纯受控开关：Toggle 变更即时通过回调上抛给宿主写入设置并持久化（“切换即保存”），组件自身不持有导出选项真值，仅渲染宿主下发的视图模型。
 * 2. 自适应紧凑小屏/分屏模式（`compact`）、字体缩放比例（`fontScale`）与中英双语切换，尺寸、圆角与阴影样式与 `NativeDeleteDialog` / `NativeUpdateDialog` 保持一致。
 */
import { NativeLocale } from './NativeLocation';

/** “Markdown 导出选项”弹窗的响应式视图模型（当前开关状态、双语区域、字号缩放、紧凑布局与尺寸）。 */
export interface NativeMarkdownExportDialogModel {
  includeThinking: boolean;
  includeTimestamps: boolean;
  locale: NativeLocale;
  fontScale: number;
  compact: boolean;
  width: number;
  maxHeight: number;
}

/** Markdown 导出选项自定义弹窗组件。 */
@CustomDialog
export struct NativeMarkdownExportDialog {
  controller?: CustomDialogController;
  @Link model: NativeMarkdownExportDialogModel | null;
  onToggleThinking: (enabled: boolean) => void = (_enabled: boolean) => {};
  onToggleTimestamps: (enabled: boolean) => void = (_enabled: boolean) => {};
  onCancel: () => void = () => {};
  onConfirm: () => void = () => {};

  private label(chinese: string, english: string): string {
    return this.model?.locale === 'en-US' ? english : chinese;
  }

  private scaled(size: number): number {
    return size * (this.model?.fontScale ?? 1);
  }

  @Builder
  private optionRow(title: () => string, subtitle: () => string, isOn: () => boolean,
    action: (enabled: boolean) => void) {
    Row({ space: 12 }) {
      Column({ space: 3 }) {
        Text(title())
          .fontSize(this.scaled(15))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_primary'))
        Text(subtitle())
          .fontSize(this.scaled(12))
          .lineHeight(this.scaled(17))
          .fontColor($r('app.color.native_chat_secondary'))
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Toggle({ type: ToggleType.Switch, isOn: isOn() })
        .selectedColor($r('app.color.native_chat_blue'))
        .accessibilityText(title())
        .onChange((enabled: boolean) => {
          action(enabled);
        })
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 10, bottom: 10 })
    .borderRadius(14)
    .backgroundColor($r('app.color.native_chat_field'))
  }

  build() {
    if (this.model) {
      Scroll() {
        Column({ space: this.model.compact ? 8 : 12 }) {
          Text(this.label('Markdown 导出选项', 'Markdown Export Options')).width('100%')
            .fontSize(this.scaled(this.model.compact ? 14 : 16))
            .lineHeight(this.scaled(this.model.compact ? 20 : 24))
            .fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
          Text(this.label('选项会自动保存，并沿用于之后的导出。', 'Options are saved and reused for later exports.'))
            .width('100%')
            .fontSize(this.scaled(this.model.compact ? 13 : 14))
            .lineHeight(this.scaled(this.model.compact ? 18 : 22))
            .fontColor($r('app.color.native_chat_secondary'))
            .textAlign(TextAlign.Start)

          Column({ space: 8 }) {
            this.optionRow(
              () => this.label('包含深度思考', 'Include deep thinking'),
              () => this.label('保留可折叠的深度思考过程', 'Keep the collapsible deep thinking blocks'),
              () => this.model?.includeThinking === true,
              this.onToggleThinking,
            )
            this.optionRow(
              () => this.label('包含消息时间', 'Include message time'),
              () => this.label('在每条用户消息下附带本地发送时间', 'Add the local send time under each user message'),
              () => this.model?.includeTimestamps === true,
              this.onToggleTimestamps,
            )
          }
          .width('100%')

          Row({ space: 8 }) {
            Button(this.label('取消', 'Cancel'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.NORMAL })
              .defaultFocus(true).height(40).constraintSize({ minWidth: 72 }).padding({ left: 14, right: 14 })
              .fontSize(this.scaled(14)).fontWeight(FontWeight.Normal)
              .backgroundColor(Color.Transparent).fontColor($r('app.color.native_chat_primary'))
              .border({ width: 1, color: $r('app.color.native_chat_stroke') }).onClick(this.onCancel)
            Button(this.label('导出', 'Export'), { type: ButtonType.Capsule })
              .height(40).constraintSize({ minWidth: 72 }).padding({ left: 14, right: 14 })
              .fontSize(this.scaled(14)).fontWeight(FontWeight.Medium)
              .backgroundColor($r('app.color.native_chat_blue')).fontColor(Color.White)
              .onClick(this.onConfirm)
          }
          .width('100%').margin({ top: this.model.compact ? 4 : 8 }).justifyContent(FlexAlign.End)
        }
        .width('100%')
        .padding({
          left: this.model.compact ? 14 : 24, right: this.model.compact ? 14 : 24,
          top: this.model.compact ? 12 : 22, bottom: this.model.compact ? 12 : 22,
        })
      }
      .width(this.model.width).constraintSize({ maxHeight: this.model.maxHeight })
      .scrollBar(BarState.Auto).borderRadius(this.model.compact ? 16 : 24)
      .backgroundColor($r('app.color.native_chat_surface')).backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
      .shadow({ radius: 22, color: '#26000000', offsetY: 9 })
    }
  }
}
