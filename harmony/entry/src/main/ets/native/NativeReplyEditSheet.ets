import { NATIVE_REPLY_EDIT_LIMIT, validNativeReplyBody } from './NativeConversation';
import type { NativeLocale } from './NativeLocation';

/** The text area owns its draft. Dismissal never touches the composer or sends a turn. */
@Component
export struct NativeReplyEditSheet {
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop fontScale: number = 1;
  @Prop initial: string = '';
  @Prop original: string = '';
  @Prop showOriginal: boolean = false;
  @Prop guidance: string = '';
  @Prop readOnly: boolean = false;
  @State private draft: string = '';
  @State private preview: boolean = false;
  @State private composing: boolean = false;
  @State private compact: boolean = false;
  @State private tight: boolean = false;
  @State private sideActions: boolean = false;
  onSave: (value: string) => void = () => {};
  onClose: () => void = () => {};

  aboutToAppear(): void {
    this.draft = this.initial;
    this.preview = this.showOriginal && !!this.original;
  }

  private label(zh: string, en: string): string {
    return this.locale === 'en-US' ? en : zh;
  }

  private canSave(): boolean {
    return !this.readOnly && (this.preview ? !!this.original :
      !this.composing && this.draft !== this.initial && validNativeReplyBody(this.draft));
  }

  private resizeEditor(width: number, height: number): void {
    if (height <= 0 || width <= 0) return;
    this.compact = height < 360;
    this.tight = height < 224;
    this.sideActions = this.tight && width >= (this.original ? 460 : 360);
  }

  @Builder
  private cancelButton() {
    Button(this.label('取消', 'Cancel'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
      .fontSize(14 * this.fontScale).fontColor($r('app.color.native_chat_secondary')).height(38)
      .padding({ left: 4, right: 4 }).onClick((): void => {
        this.getUIContext().getFocusController().clearFocus();
        this.onClose();
      })
  }

  @Builder
  private saveButton() {
    Button(this.preview ? this.label('恢复原文', 'Restore') : this.label('保存', 'Save'), { type: ButtonType.Capsule })
      .height(38).padding({ left: 14, right: 14 }).backgroundColor($r('app.color.native_chat_blue'))
      .fontColor(Color.White).fontSize(14 * this.fontScale).enabled(this.canSave())
      .onClick((): void => {
        if (!this.canSave()) return;
        this.getUIContext().getFocusController().clearFocus();
        this.onSave(this.preview ? this.original : this.draft);
      })
  }

  @Builder
  private originalButton() {
    if (this.original && !this.readOnly) {
      Button(this.preview ? this.label('返回编辑', 'Back to edit') : this.label('查看原文', 'View original'),
        { buttonStyle: ButtonStyleMode.TEXTUAL })
        .padding({ left: 0, right: 4 }).height(32).fontSize(14 * this.fontScale)
        .fontColor($r('app.color.native_chat_blue_text'))
        .onClick((): void => { this.preview = !this.preview; })
    }
  }

  build() {
    Column({ space: this.compact ? 4 : 12 }) {
      if (!this.sideActions) {
        Row({ space: 8 }) {
          this.cancelButton()
          Text(this.preview ? this.label('回复原文', 'Original reply') : this.label('编辑回复', 'Edit reply'))
            .fontColor($r('app.color.native_chat_primary')).fontWeight(FontWeight.Medium)
            .fontSize(17 * this.fontScale).textAlign(TextAlign.Center).layoutWeight(1)
          this.saveButton()
        }
        .width('100%')
      }
      if (!this.tight || this.readOnly) {
        Scroll() {
          Text(this.guidance).width('100%').fontSize(13 * this.fontScale).lineHeight(20 * this.fontScale)
            .fontColor($r('app.color.native_chat_secondary'))
        }
        .width('100%').constraintSize({ maxHeight: this.compact ? '20%' : '26%' })
      }
      // Only the controls move. Keep the same TextArea, selection and in-progress IME text.
      Row({ space: 8 }) {
        if (this.preview) {
          Scroll() {
            Text(this.original).width('100%').fontSize(16 * this.fontScale).lineHeight(24 * this.fontScale)
              .fontColor($r('app.color.native_chat_primary')).copyOption(CopyOptions.LocalDevice)
          }
          .layoutWeight(1).height('100%').align(Alignment.TopStart).padding(this.compact ? 8 : 14).borderRadius(14)
          .backgroundColor($r('app.color.native_chat_field'))
        } else {
          TextArea({ text: this.draft })
            .layoutWeight(1).height('100%').padding(this.compact ? 8 : 14).borderRadius(14)
            .fontSize(16 * this.fontScale).lineHeight((this.tight ? 21 : 24) * this.fontScale)
            .fontColor($r('app.color.native_chat_primary')).backgroundColor($r('app.color.native_chat_field'))
            .accessibilityText(this.label('回复正文', 'Reply text'))
            .onChange((value: string, preview?: PreviewText): void => {
              this.composing = !!preview?.value;
              this.draft = value;
            })
        }
        if (this.sideActions) {
          this.originalButton()
          this.cancelButton()
          this.saveButton()
        }
      }
      .width('100%').layoutWeight(1)
      if (!this.sideActions) {
        Row({ space: 8 }) {
          this.originalButton()
          Blank().layoutWeight(1)
          if (!this.preview) {
            Text(this.draft.length + ' / ' + NATIVE_REPLY_EDIT_LIMIT)
              .fontColor(validNativeReplyBody(this.draft) ? $r('app.color.native_chat_secondary') : $r('app.color.native_chat_error'))
              .fontSize(12 * this.fontScale)
          }
        }
        .width('100%')
      }
      if (!this.preview && !validNativeReplyBody(this.draft)) {
        Text(this.label('请填写非空正文，最多 32768 个字符，不含思考标签。',
          'Enter up to 32,768 characters of reply text without reasoning tags.'))
          .fontSize(13 * this.fontScale).fontColor($r('app.color.native_chat_error'))
      }
    }
    .width('100%').height('100%')
    .padding(this.compact ? 8 : { top: 18, bottom: 20, left: 18, right: 18 })
    .onAreaChange((_old: Area, area: Area): void => { this.resizeEditor(Number(area.width), Number(area.height)); })
    .backgroundColor($r('app.color.native_chat_sidebar'))
  }
}
