/** A compact, scrollable session editor. Mutable drafts never touch the session until Save. */
import {
  NativeFixedAction, NativeFixedHandler, NativeFixedMemory, nativeFixedLength, nativeFixedText,
  NATIVE_FIXED_COUNT_LIMIT, NATIVE_FIXED_TEXT_LIMIT, NATIVE_FIXED_TOTAL_LIMIT,
} from './NativeFixedMemory';
import { NativeLocale } from './NativeLocation';

@Component
export struct NativeFixedMemoryPanel {
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop fontScale: number = 1;
  @Prop sessionId: string = '';
  @Prop items: NativeFixedMemory[] = [];
  @Prop automatic: boolean = false;
  @Prop extracting: boolean = false;
  onCommit: NativeFixedHandler =
    (_sid: string, _action: NativeFixedAction, _item?: NativeFixedMemory, _text?: string): boolean => false;
  onAuto: (enabled: boolean) => Promise<void> = async (_enabled: boolean): Promise<void> => {};
  onExtract: (sid: string) => void = (_sid: string): void => {};
  @State private editing: boolean = false;
  @State private draft: string = '';
  @State private waiting: boolean = false;
  private original?: NativeFixedMemory;
  private draftSession: string = '';

  private label(zh: string, en: string): string {
    return this.locale === 'en-US' ? en : zh;
  }

  private scaled(size: number): number {
    return size * this.fontScale;
  }

  private kind(item: NativeFixedMemory): string {
    if (item.kind === 'rule') return this.label('附件规则', 'Attachment rules');
    if (item.kind === 'message') return this.label('消息', 'Message');
    if (item.kind === 'summary') return this.label('阶段摘要', 'Summary');
    return this.label('手动添加', 'Manual');
  }

  private edit(item?: NativeFixedMemory): void {
    this.original = item;
    this.draftSession = this.sessionId;
    this.draft = item?.text ?? '';
    this.editing = true;
  }

  private closeEditor(): void {
    this.draft = '';
    this.original = undefined;
    this.editing = false;
  }

  private async remove(item: NativeFixedMemory): Promise<void> {
    const sid = this.sessionId;
    const result = await this.getUIContext().getPromptAction().showDialog({
      title: this.label('移除这条固定记忆？', 'Remove this fixed memory?'),
      message: item.kind === 'rule' ?
        this.label('原附件会保留，同一组附件不会再次自动提炼。', 'Originals stay in the chat. This batch will not be extracted again automatically.') :
        this.label('之后的回复将不再带入这条记忆。原消息和摘要不受影响。', 'Future replies will omit this memory. Source messages and summaries are unchanged.'),
      buttons: [
        { text: this.label('取消', 'Cancel'), color: '#727987' },
        { text: this.label('移除', 'Remove'), color: '#D13142' },
      ],
    }).catch(() => undefined);
    if (result?.index === 1 && sid === this.sessionId) this.onCommit(sid, 'remove', item);
  }

  @Builder
  private editor() {
    Scroll() {
      Column({ space: 12 }) {
        Text(this.original ? this.label('编辑固定记忆', 'Edit fixed memory') : this.label('添加固定记忆', 'Add fixed memory'))
          .fontSize(this.scaled(16)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
        TextArea({ text: this.draft, placeholder: this.label('输入每轮都要遵守的约定…', 'What should apply to every reply?') })
          .id('nuwa-fixed-editor')
          .width('100%').constraintSize({ minHeight: 120, maxHeight: 250 })
          .fontSize(this.scaled(15)).lineHeight(this.scaled(23)).borderRadius(14).padding(14)
          .fontColor($r('app.color.native_chat_primary')).placeholderColor($r('app.color.native_chat_caption'))
          .backgroundColor($r('app.color.native_chat_surface')).caretColor($r('app.color.native_chat_blue_text'))
          .maxLength(NATIVE_FIXED_TEXT_LIMIT)
          .onChange((value: string): void => { this.draft = value; })
        Text(this.draft.length + ' / ' + NATIVE_FIXED_TEXT_LIMIT)
          .width('100%').textAlign(TextAlign.End).fontSize(this.scaled(12)).fontColor($r('app.color.native_chat_secondary'))
        Row({ space: 12 }) {
          Button(this.label('取消', 'Cancel'), { type: ButtonType.Capsule })
            .height(40).layoutWeight(1).fontSize(this.scaled(14))
            .fontColor($r('app.color.native_chat_primary')).backgroundColor($r('app.color.native_chat_surface'))
            .onClick((): void => { this.closeEditor(); })
          Button(this.label('保存', 'Save'), { type: ButtonType.Capsule })
            .id('nuwa-fixed-save').height(40).layoutWeight(1).fontSize(this.scaled(14))
            .fontColor(Color.White).backgroundColor($r('app.color.native_chat_blue'))
            .enabled(!!nativeFixedText(this.draft) && this.draft.length <= NATIVE_FIXED_TEXT_LIMIT)
            .onClick((): void => {
              if (this.onCommit(this.draftSession, 'save', this.original, this.draft)) this.closeEditor();
            })
        }.width('100%')
      }.width('100%').alignItems(HorizontalAlign.Start).padding({ left: 16, right: 16, top: 8, bottom: 28 })
    }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto)
  }

  @Builder
  private options() {
    Column({ space: 12 }) {
      Row({ space: 12 }) {
        Column({ space: 4 }) {
          Text(this.label('自动提炼规则', 'Auto-extract rules'))
            .fontSize(this.scaled(15)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
          Text(this.label('本账号、渠道和模型下，新图文会额外请求一次，可能消耗额度。',
            'One extra request per new batch on this account, provider and model. Charges may apply.'))
            .fontSize(this.scaled(12)).lineHeight(this.scaled(18)).fontColor($r('app.color.native_chat_secondary'))
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        Toggle({ type: ToggleType.Switch, isOn: this.automatic }).selectedColor($r('app.color.native_chat_blue'))
          .hitTestBehavior(HitTestMode.None).accessibilityLevel('no').focusable(false)
      }.width('100%').id('nuwa-fixed-auto').accessibilityGroup(true)
      .accessibilityText(this.label('自动提炼规则', 'Auto-extract rules') +
        (this.automatic ? this.label('，已开启', ', on') : this.label('，已关闭', ', off')))
      .onClick(async (): Promise<void> => {
        if (this.waiting) return;
        this.waiting = true;
        try { await this.onAuto(!this.automatic); } finally { this.waiting = false; }
      })
      Divider().color($r('app.color.native_chat_stroke'))
      Button(this.extracting ? this.label('正在提炼…', 'Extracting…') : this.label('提炼已有规则', 'Extract existing rules'),
        { type: ButtonType.Capsule })
        .id('nuwa-fixed-extract').height(38).width('100%').fontSize(this.scaled(14))
        .fontColor($r('app.color.native_chat_blue_text')).backgroundColor($r('app.color.native_chat_selected'))
        .enabled(!this.extracting && !this.waiting)
        .onClick((): void => { this.onExtract(this.sessionId); })
    }.width('100%').padding(14).borderRadius(16).backgroundColor($r('app.color.native_chat_surface'))
  }

  @Builder
  private card(item: NativeFixedMemory) {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Text(this.kind(item) + (item.edited && item.kind !== 'manual' ? this.label(' · 已编辑', ' · Edited') : ''))
          .layoutWeight(1).fontSize(this.scaled(13)).fontWeight(FontWeight.Medium)
          .fontColor(item.enabled ? $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_secondary'))
        Toggle({ type: ToggleType.Switch, isOn: item.enabled }).selectedColor($r('app.color.native_chat_blue'))
          .hitTestBehavior(HitTestMode.None).accessibilityLevel('no').focusable(false)
      }.width('100%').accessibilityGroup(true)
      .accessibilityText(this.kind(item) + (item.enabled ? this.label('，已开启，', ', on, ') :
        this.label('，已关闭，', ', off, ')) + item.text.slice(0, 40))
      .onClick((): void => { this.onCommit(this.sessionId, 'toggle', item); })
      Text(item.text).width('100%').fontSize(this.scaled(14)).lineHeight(this.scaled(21))
        .fontColor(item.enabled ? $r('app.color.native_chat_primary') : $r('app.color.native_chat_secondary'))
        .maxLines(5).textOverflow({ overflow: TextOverflow.Ellipsis }).onClick((): void => { this.edit(item); })
      Row({ space: 10 }) {
        Button(this.label('编辑', 'Edit'), { type: ButtonType.Capsule })
          .height(34).fontSize(this.scaled(13)).fontColor($r('app.color.native_chat_primary'))
          .backgroundColor($r('app.color.native_chat_field')).onClick((): void => { this.edit(item); })
        Button(this.label('移除', 'Remove'), { type: ButtonType.Capsule })
          .height(34).fontSize(this.scaled(13)).fontColor($r('app.color.native_chat_error'))
          .backgroundColor('#14EF4444').onClick((): void => { void this.remove(item); })
      }.width('100%').justifyContent(FlexAlign.End)
    }.width('100%').padding(14).borderRadius(16).backgroundColor($r('app.color.native_chat_surface'))
  }

  build() {
    if (this.editing) {
      this.editor()
    } else {
      Scroll() {
        Column({ space: 12 }) {
          Text(this.label('仅此会话使用，每轮都会发送给模型。用户后续修改和本轮要求优先。长按消息或阶段摘要也可固定。',
            'Sent to the model with every turn in this chat. Later changes and the current request take priority. Long-press a message or summary to pin it.'))
            .width('100%').fontSize(this.scaled(13)).lineHeight(this.scaled(19)).fontColor($r('app.color.native_chat_secondary'))
          Row({ space: 8 }) {
            Text(this.items.length + ' / ' + NATIVE_FIXED_COUNT_LIMIT + '  ·  ' + nativeFixedLength(this.items) +
              ' / ' + NATIVE_FIXED_TOTAL_LIMIT + this.label(' 字', ' chars'))
              .layoutWeight(1).fontSize(this.scaled(12)).fontColor($r('app.color.native_chat_secondary'))
            Button(this.label('添加', 'Add'), { type: ButtonType.Capsule })
              .id('nuwa-fixed-add').height(36).fontSize(this.scaled(14))
              .fontColor(Color.White).backgroundColor($r('app.color.native_chat_blue'))
              .enabled(this.items.length < NATIVE_FIXED_COUNT_LIMIT).onClick((): void => { this.edit(); })
          }.width('100%')
          this.options()
          if (!this.items.length) {
            Text(this.label('还没有固定记忆', 'No fixed memories yet'))
              .width('100%').textAlign(TextAlign.Center).fontSize(this.scaled(14))
              .fontColor($r('app.color.native_chat_secondary')).padding(18)
          }
          ForEach(this.items, (item: NativeFixedMemory) => {
            this.card(item)
          }, (item: NativeFixedMemory): string => item.id + ':' + item.updatedAt)
        }.width('100%').padding({ left: 16, right: 16, top: 8, bottom: 24 }).alignItems(HorizontalAlign.Start)
      }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto)
    }
  }
}
