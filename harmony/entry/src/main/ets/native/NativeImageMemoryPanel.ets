import { NativeImageRow, NativeImageVisibility } from './NativeImageMemory';
import { NativeLocale } from './NativeLocation';

@Component
export struct NativeImageMemoryPanel {
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop fontScale: number = 1;
  @Prop automatic: boolean = false;
  @Prop @Watch('refreshRows') revision: number = 0;
  loadRows: () => Promise<NativeImageRow[]> = async (): Promise<NativeImageRow[]> => [];
  saveRow: (row: NativeImageRow, alias: string, visibility: NativeImageVisibility) => Promise<boolean> =
    async (_row: NativeImageRow, _alias: string, _visibility: NativeImageVisibility): Promise<boolean> => false;
  editOriginal: (row: NativeImageRow, remove: boolean) => Promise<boolean> =
    async (_row: NativeImageRow, _remove: boolean): Promise<boolean> => false;
  describeRow: (row: NativeImageRow) => Promise<void> = async (_row: NativeImageRow): Promise<void> => {};
  setAutomatic: (enabled: boolean) => Promise<void> = async (_enabled: boolean): Promise<void> => {};
  previewRow: (row: NativeImageRow) => void = (_row: NativeImageRow): void => {};

  @State private items: NativeImageRow[] = [];
  @State private selected: string = '';
  @State private alias: string = '';
  @State private mode: NativeImageVisibility = 'session';
  @State private keyword: string = '';
  @State private filter: string = 'all';
  @State private page: number = 0;
  @State private loading: boolean = false;
  @State private failed: boolean = false;
  @State private busy: boolean = false;
  private sequence: number = 0;

  aboutToAppear(): void {
    this.refreshRows();
  }

  aboutToDisappear(): void {
    this.sequence++;
  }

  private text(zh: string, en: string): string {
    return this.locale === 'en-US' ? en : zh;
  }

  private scaled(size: number): number {
    return this.fontScale * size;
  }

  private refreshRows(): void {
    const id = ++this.sequence;
    this.loading = true;
    this.failed = false;
    void this.loadRows().then((items: NativeImageRow[]): void => {
      if (id !== this.sequence) return;
      this.items = items;
      if (!this.selectedItem()) this.selected = '';
      this.page = Math.min(this.page, this.pages() - 1);
      this.loading = false;
    }).catch((): void => {
      if (id !== this.sequence) return;
      this.items = [];
      this.selected = '';
      this.failed = true;
      this.loading = false;
    });
  }

  private selectedItem(): NativeImageRow | undefined {
    return this.items.find((item: NativeImageRow): boolean => item.key === this.selected);
  }

  private filtered(): NativeImageRow[] {
    const query = this.keyword.trim().toLowerCase();
    return this.items.filter((item: NativeImageRow): boolean => {
      if (this.filter === 'shared' && !(item.external || item.visibility === 'user' || item.visibility === 'character')) return false;
      if (this.filter === 'local' && item.external) return false;
      if (this.filter === 'off' && !(item.excluded || item.visibility === 'off')) return false;
      if (this.filter === 'missing' && item.available) return false;
      return !query || [item.alias, item.name, item.caption, item.description, item.inferredLabel,
        item.round.toString()].join(' ').toLowerCase().includes(query);
    });
  }

  private pageItems(): NativeImageRow[] {
    return this.filtered().slice(this.page * 6, this.page * 6 + 6);
  }

  private pages(): number {
    return Math.max(1, Math.ceil(this.filtered().length / 6));
  }

  private label(mode: string): string {
    if (mode === 'all') return this.text('全部', 'All');
    if (mode === 'local') return this.text('本会话', 'This chat');
    if (mode === 'shared') return this.text('共享', 'Shared');
    if (mode === 'missing') return this.text('原图缺失', 'Missing');
    if (mode === 'character') return this.text('同一角色', 'Same character');
    if (mode === 'user') return this.text('我的所有会话', 'All my chats');
    if (mode === 'off') return this.text('已停用', 'Off');
    return this.text('仅当前会话', 'This chat only');
  }

  private rowTitle(row: NativeImageRow): string {
    return row.alias || row.inferredLabel || row.name || this.text('参考图片', 'Reference image');
  }

  private rowSubtitle(row: NativeImageRow): string {
    const where = row.external ? this.text('来自其他会话', 'From another chat') : row.round > 0 ?
      this.text('第 ' + row.round.toString() + ' 轮 · 第 ' + row.ordinal.toString() + ' 张',
        'Turn ' + row.round.toString() + ' · Image ' + row.ordinal.toString()) : this.text('未完成的对话', 'Unfinished turn');
    const detail = !row.available ? this.label('missing') : row.description ? this.text('已有描述', 'Described') : '';
    return where + ' · ' + this.label(row.excluded ? 'off' : row.visibility) + (detail ? ' · ' + detail : '');
  }

  private allowed(row: NativeImageRow): NativeImageVisibility[] {
    if (row.external) return ['session', 'off'];
    if (!row.file.local || !row.available) return ['session', 'off'];
    return row.characterId ? ['session', 'character', 'user', 'off'] : ['session', 'user', 'off'];
  }

  private canSave(row: NativeImageRow): boolean {
    if (this.busy || row.excluded || !this.allowed(row).includes(this.mode)) return false;
    if ((this.mode === 'user' || this.mode === 'character') && !this.alias.trim()) return false;
    return this.mode !== row.visibility || this.alias.trim() !== row.alias;
  }

  private async submit(row: NativeImageRow, action: string): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    try {
      if (action === 'describe') {
        await this.describeRow(row);
        return;
      }
      const changed = action === 'save' ? await this.saveRow(row, this.alias, this.mode) :
        await this.editOriginal(row, action === 'delete');
      if (changed) {
        this.selected = '';
        this.refreshRows();
      }
    } finally {
      this.busy = false;
    }
  }

  @Builder
  private choice(label: string, active: boolean, click: () => void) {
    Button(label, { type: ButtonType.Capsule })
      .height(34).fontSize(this.scaled(13)).padding({ left: 13, right: 13 })
      .backgroundColor(active ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_field'))
      .fontColor(active ? Color.White : $r('app.color.native_chat_primary'))
      .enabled(!this.busy).onClick(click)
  }

  @Builder
  private thumbnail(row: NativeImageRow, size: number) {
    if (row.available && row.preview) {
      Image(row.preview).objectFit(ImageFit.Cover).width(size).height(size).borderRadius(12)
        .sourceSize({ width: 256, height: 256 }).draggable(false).accessibilityText(this.rowTitle(row))
    } else {
      Image($r('app.media.native_attachment_image')).width(size).height(size).objectFit(ImageFit.Contain)
        .draggable(false).opacity(0.7)
    }
  }

  @Builder
  private options() {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        Text(this.text('自动描述新图片', 'Auto-describe new images'))
          .fontSize(this.scaled(15)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
        Text(this.text('当前账号、渠道和模型的所有会话。每张图可能额外计费。', 'All chats on this account, provider and model. Extra charges may apply.'))
          .fontSize(this.scaled(12)).lineHeight(this.scaled(18)).fontColor($r('app.color.native_chat_secondary'))
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      Toggle({ type: ToggleType.Switch, isOn: this.automatic }).selectedColor($r('app.color.native_chat_blue'))
        .hitTestBehavior(HitTestMode.None).accessibilityLevel('no').focusable(false)
    }.width('100%').padding(16).borderRadius(18).backgroundColor($r('app.color.native_chat_surface'))
    .accessibilityGroup(true).accessibilityChecked(this.automatic)
    .accessibilityText(this.text('自动描述新图片', 'Auto-describe new images'))
    .onClick(async (): Promise<void> => {
      if (this.busy) return;
      this.busy = true;
      try {
        await this.setAutomatic(!this.automatic);
      } finally {
        this.busy = false;
      }
    })
    TextInput({ text: this.keyword, placeholder: this.text('按别名、轮次、文件名或描述查找', 'Search names, turns and descriptions') })
      .width('100%').height(44).borderRadius(15).fontSize(this.scaled(14))
      .backgroundColor($r('app.color.native_chat_surface')).fontColor($r('app.color.native_chat_primary'))
      .placeholderColor($r('app.color.native_chat_caption')).onChange((value: string): void => {
        this.keyword = value;
        this.page = 0;
      })
    Scroll() {
      Row({ space: 8 }) {
        ForEach(['all', 'local', 'shared', 'off', 'missing'], (filter: string) => {
          this.choice(this.label(filter), this.filter === filter, (): void => { this.filter = filter; this.page = 0; })
        }, (filter: string): string => filter)
      }
    }.width('100%').align(Alignment.Start).scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
  }

  @Builder
  private overview() {
    this.options()
    if (this.failed) {
      this.choice(this.text('读取失败，点按重试', 'Could not load. Retry'), false, (): void => this.refreshRows())
    } else if (this.loading) {
      LoadingProgress().width(28).height(28).color($r('app.color.native_chat_blue'))
    } else if (!this.filtered().length) {
      Text(this.items.length ? this.text('没有符合条件的图片', 'No matching photos') :
        this.text('这段对话还没有图片。发图后可直接问「第 3 张图里有什么？」', 'No images yet. Try asking “What’s in the third picture?”'))
        .fontSize(this.scaled(14)).lineHeight(this.scaled(21)).fontColor($r('app.color.native_chat_secondary')).padding(16)
    } else {
      Column() {
        ForEach(this.pageItems(), (item: NativeImageRow, index: number) => {
          if (index > 0) {
            Divider().color($r('app.color.native_chat_stroke')).margin({ left: 72 })
          }
          Row({ space: 12 }) {
            this.thumbnail(item, 46)
            Column({ space: 4 }) {
              Text(this.rowTitle(item)).fontSize(this.scaled(15)).fontWeight(FontWeight.Medium)
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('app.color.native_chat_primary'))
              Text(this.rowSubtitle(item)).fontSize(this.scaled(12)).lineHeight(this.scaled(17))
                .fontColor($r('app.color.native_chat_secondary')).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
            Image($r('app.media.native_chevron_right')).width(16).height(16).opacity(0.65)
          }.width('100%').padding(12).onClick((): void => {
            this.selected = item.key;
            this.mode = item.visibility;
            this.alias = item.alias;
          })
        }, (item: NativeImageRow): string => item.key + '-' + this.revision.toString())
      }.width('100%').borderRadius(18).backgroundColor($r('app.color.native_chat_surface'))
      if (this.pages() > 1) {
        Row() {
          Button(this.text('上一页', 'Previous'), { buttonStyle: ButtonStyleMode.TEXTUAL }).enabled(this.page > 0)
            .onClick((): void => { this.page--; })
          Text((this.page + 1).toString() + ' / ' + this.pages().toString()).fontSize(this.scaled(13))
            .fontColor($r('app.color.native_chat_secondary'))
          Button(this.text('下一页', 'Next'), { buttonStyle: ButtonStyleMode.TEXTUAL }).enabled(this.page + 1 < this.pages())
            .onClick((): void => { this.page++; })
        }.width('100%').justifyContent(FlexAlign.SpaceBetween)
      }
      Text(this.text('点按图片可编辑。图片默认仅当前会话可用。', 'Tap an image to edit. Images stay in this chat by default.'))
        .fontSize(this.scaled(12)).fontColor($r('app.color.native_chat_secondary'))
    }
  }

  @Builder
  private editor(row: NativeImageRow) {
    Column({ space: 14 }) {
      Row({ space: 12 }) {
        this.thumbnail(row, 70)
        Column({ space: 5 }) {
          Text(this.rowTitle(row)).fontSize(this.scaled(16)).fontWeight(FontWeight.Medium)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('app.color.native_chat_primary'))
          Text(this.rowSubtitle(row)).fontSize(this.scaled(12)).fontColor($r('app.color.native_chat_secondary'))
          if (row.available && !row.external) {
            Text(this.text('查看原图', 'View original')).fontSize(this.scaled(13)).fontColor($r('app.color.native_chat_blue_text'))
              .onClick((): void => this.previewRow(row))
          }
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      }.width('100%')
      if (row.excluded) {
        Button(this.text('恢复参与记忆', 'Allow recall')).enabled(!this.busy)
          .onClick((): void => { void this.submit(row, 'restore'); })
      } else {
        if (!row.external && this.mode !== 'off') {
          TextInput({ text: this.alias, placeholder: this.text('图片别名', 'Image name') }).maxLength(64)
            .width('100%').height(44).fontSize(this.scaled(15)).fontColor($r('app.color.native_chat_primary'))
            .backgroundColor($r('app.color.native_chat_field')).onChange((name: string): void => { this.alias = name; })
        }
        Text(this.text('记忆范围', 'Recall in')).fontSize(this.scaled(14)).fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_primary'))
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.allowed(row), (mode: NativeImageVisibility) => {
            Row() {
              this.choice(mode === 'session' && row.external ? this.text('仅原会话', 'Original chat only') : this.label(mode),
                this.mode === mode, (): void => { this.mode = mode; })
            }.margin({ right: 8, bottom: 7 })
          }, (mode: NativeImageVisibility): string => mode)
        }.width('100%')
        Text(this.mode === 'off' ? this.text('清除别名和描述，停止在所有会话中召回，原图仍保留在原会话。', 'Clear its name and description and stop recall. The original stays in its chat.') :
          row.external ? this.text('选「仅原会话」可停止共享。请在原会话修改别名。', 'Choose Original chat only to revoke sharing. Edit its name in the source chat.') :
          this.text('跨会话共享需要别名和明确授权。其他会话只会收到别名和图片。', 'Sharing requires a name and confirmation. Only the name and image are shared.'))
          .fontSize(this.scaled(12)).lineHeight(this.scaled(18)).fontColor($r('app.color.native_chat_secondary'))
        if (!row.external && this.mode !== 'off' && row.visibility !== 'off') {
          if (row.description) {
            Text(this.text('本地描述', 'Local description')).fontSize(this.scaled(14)).fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.native_chat_primary'))
            Text(row.description).fontSize(this.scaled(13)).lineHeight(this.scaled(20)).fontColor($r('app.color.native_chat_secondary'))
          } else if (row.available && row.file.local) {
            Button(this.text('生成图片描述 · 可能计费', 'Describe image · May cost extra'), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .fontSize(this.scaled(13)).enabled(!this.busy).onClick((): void => { void this.submit(row, 'describe'); })
          }
        }
      }
    }.width('100%').padding(16).alignItems(HorizontalAlign.Start).borderRadius(18).backgroundColor($r('app.color.native_chat_surface'))
    if (!row.external) {
      Button(this.text('删除原图', 'Delete original'), { buttonStyle: ButtonStyleMode.TEXTUAL })
        .fontColor($r('app.color.native_chat_error')).enabled(!this.busy).onClick((): void => { void this.submit(row, 'delete'); })
    }
  }

  @Builder
  private editorButtons(row: NativeImageRow) {
    Row({ space: 12 }) {
      Button(this.text('返回', 'Back')).layoutWeight(1).height(44).fontColor($r('app.color.native_chat_primary'))
        .backgroundColor($r('app.color.native_chat_surface')).enabled(!this.busy).onClick((): void => { this.selected = ''; })
      Button(this.mode === 'off' ? this.text('忘记并停用', 'Forget and disable') : this.text('保存', 'Save'))
        .layoutWeight(1).height(44).fontColor(Color.White).enabled(this.canSave(row)).opacity(this.canSave(row) ? 1 : 0.5)
        .backgroundColor(this.mode === 'off' ? $r('app.color.native_chat_error') : $r('app.color.native_chat_blue'))
        .onClick((): void => { void this.submit(row, 'save'); })
    }.width('100%').padding({ left: 16, right: 16, top: 8, bottom: 16 })
  }

  build() {
    Column() {
      Scroll() {
        Column({ space: 12 }) {
          if (this.selectedItem()) {
            this.editor(this.selectedItem()!)
          } else {
            this.overview()
          }
        }.padding({ left: 16, right: 16, top: 8, bottom: 20 }).width('100%').alignItems(HorizontalAlign.Start)
      }.width('100%').layoutWeight(1).scrollBar(BarState.Auto)
      if (this.selectedItem()) {
        this.editorButtons(this.selectedItem()!)
      }
    }.width('100%').layoutWeight(1)
  }
}
