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

  build() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Button(this.label('取消', 'Cancel'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .fontSize(14 * this.fontScale).fontColor($r('app.color.native_chat_secondary')).height(38)
          .padding({ left: 4, right: 4 }).onClick((): void => {
            this.getUIContext().getFocusController().clearFocus();
            this.onClose();
          })
        Text(this.preview ? this.label('回复原文', 'Original reply') : this.label('编辑回复', 'Edit reply'))
          .fontColor($r('app.color.native_chat_primary')).fontWeight(FontWeight.Medium)
          .fontSize(17 * this.fontScale).textAlign(TextAlign.Center).layoutWeight(1)
        Button(this.preview ? this.label('恢复原文', 'Restore') : this.label('保存', 'Save'), { type: ButtonType.Capsule })
          .height(38).padding({ left: 14, right: 14 }).backgroundColor($r('app.color.native_chat_blue'))
          .fontColor(Color.White).fontSize(14 * this.fontScale).enabled(this.canSave())
          .onClick((): void => {
            if (!this.canSave()) return;
            this.getUIContext().getFocusController().clearFocus();
            this.onSave(this.preview ? this.original : this.draft);
          })
      }
      .width('100%')
      Scroll() {
        Text(this.guidance).width('100%').fontSize(13 * this.fontScale).lineHeight(20 * this.fontScale)
          .fontColor($r('app.color.native_chat_secondary'))
      }
      .width('100%').constraintSize({ maxHeight: '26%' })
      if (this.preview) {
        Scroll() {
          Text(this.original).width('100%').fontSize(16 * this.fontScale).lineHeight(24 * this.fontScale)
            .fontColor($r('app.color.native_chat_primary')).copyOption(CopyOptions.LocalDevice)
        }
        .width('100%').layoutWeight(1).align(Alignment.TopStart).padding(14).borderRadius(14)
        .backgroundColor($r('app.color.native_chat_field'))
      } else {
        TextArea({ text: this.draft })
          .width('100%').layoutWeight(1).padding(14).borderRadius(14)
          .fontSize(16 * this.fontScale).lineHeight(24 * this.fontScale)
          .fontColor($r('app.color.native_chat_primary')).backgroundColor($r('app.color.native_chat_field'))
          .accessibilityText(this.label('回复正文', 'Reply text'))
          .onChange((value: string, preview?: PreviewText): void => {
            this.composing = !!preview?.value;
            this.draft = value;
          })
      }
      Row({ space: 8 }) {
        if (this.original && !this.readOnly) {
          Button(this.preview ? this.label('返回编辑', 'Back to edit') : this.label('查看原文', 'View original'),
            { buttonStyle: ButtonStyleMode.TEXTUAL })
            .padding({ left: 0, right: 4 }).height(32).fontSize(14 * this.fontScale)
            .fontColor($r('app.color.native_chat_blue_text'))
            .onClick((): void => { this.preview = !this.preview; })
        }
        Blank().layoutWeight(1)
        if (!this.preview) {
          Text(this.draft.length + ' / ' + NATIVE_REPLY_EDIT_LIMIT)
            .fontColor(validNativeReplyBody(this.draft) ? $r('app.color.native_chat_secondary') : $r('app.color.native_chat_error'))
            .fontSize(12 * this.fontScale)
        }
      }
      .width('100%')
      if (!this.preview && !validNativeReplyBody(this.draft)) {
        Text(this.label('请填写非空正文，最多 32768 个字符，不含思考标签。',
          'Enter up to 32,768 characters of reply text without reasoning tags.'))
          .fontSize(13 * this.fontScale).fontColor($r('app.color.native_chat_error'))
      }
    }
    .width('100%').height('100%').padding({ top: 18, bottom: 20, left: 18, right: 18 })
    .backgroundColor($r('app.color.native_chat_sidebar'))
  }
}
