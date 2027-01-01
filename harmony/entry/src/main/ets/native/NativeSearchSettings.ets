import type { NativeLocale } from './NativeLocation';
import {
  emptyNativeSearchProfiles, NATIVE_SEARCH_PROVIDERS, nativeSearchEndpoint, nativeSearchLabel,
  NativeSearchProfiles, NativeSearchProvider, validNativeSearchKey,
} from './NativeSearchTools';

@Component
export struct NativeSearchSettings {
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop fontScale: number = 1;
  @Prop profiles: NativeSearchProfiles = emptyNativeSearchProfiles();
  @Prop unavailable: boolean = false;
  @State private selected: NativeSearchProvider = 'native';
  @State private endpoint: string = '';
  @State private newKey: string = '';
  @State private busy: boolean = false;
  @State private error: string = '';
  onApply: (provider: NativeSearchProvider, customEndpoint: string, newKey: string,
    forget: boolean) => Promise<void> = async () => {};

  aboutToAppear(): void {
    this.selected = this.profiles.selected;
    this.endpoint = this.profiles.customEndpoint;
  }

  aboutToDisappear(): void {
    this.newKey = '';
  }

  private label(zh: string, en: string): string {
    return this.locale === 'en-US' ? en : zh;
  }

  private configured(provider: NativeSearchProvider): boolean {
    return provider !== 'native' && this.profiles.configured.includes(provider);
  }

  private savedKey(): boolean {
    return this.selected === 'custom' ? this.profiles.customHasKey && this.endpoint.trim() === this.profiles.customEndpoint :
      this.configured(this.selected);
  }

  private async apply(forget: boolean): Promise<void> {
    if (this.busy) return;
    const provider = this.selected;
    this.error = '';
    if (!forget && provider !== 'native') {
      if (!nativeSearchEndpoint(provider, this.endpoint)) {
        this.error = this.label('请输入完整的 HTTPS 搜索地址，地址中请勿包含密钥或账号。',
          'Enter a full HTTPS search URL without a key or account credentials.');
        return;
      }
      if ((!!this.newKey.trim() || !this.savedKey()) && !validNativeSearchKey(this.newKey.trim(), provider)) {
        this.error = this.label('请输入有效的搜索 API Key。', 'Enter a valid search API key.');
        return;
      }
    }
    this.busy = true;
    try {
      await this.onApply(provider, this.endpoint.trim(), this.newKey.trim(), forget);
      this.newKey = '';
    } catch (error) {
      this.error = (error as Error).message === 'size' ?
        this.label('地址和密钥过长，无法安全保存。', 'The URL and key are too long to store securely.') :
        this.label('无法保存搜索设置，请解锁设备后重试。', 'Could not save search settings. Unlock your device and try again.');
    } finally {
      this.busy = false;
    }
  }

  @Builder
  private note(value: string) {
    Text(value).width('100%').fontSize(13 * this.fontScale).lineHeight(20 * this.fontScale)
      .fontColor($r('app.color.native_chat_secondary')).padding({ left: 8, right: 8 })
  }

  build() {
    Column({ space: 12 }) {
      if (this.unavailable) {
        this.note(this.label('无法读取本机搜索设置。请解锁设备并重新选择搜索服务。',
          'Search settings are unavailable. Unlock your device and reselect a provider.'))
      }
      this.note(this.label('在输入框旁开启「智能搜索」即可使用。角色聊天默认关闭，切换会话后需重新开启。',
        'Turn on Search in the composer. Character chats start with Search off each time you switch chats.'))
      Column() {
        ForEach(NATIVE_SEARCH_PROVIDERS, (provider: NativeSearchProvider) => {
          Button({ type: ButtonType.Normal }) {
            Row({ space: 8 }) {
              Text(nativeSearchLabel(provider, this.locale === 'en-US'))
                .layoutWeight(1).textAlign(TextAlign.Start).fontSize(15 * this.fontScale)
                .fontColor($r('app.color.native_chat_primary'))
              if (provider === this.profiles.selected && !this.unavailable) {
                Text(this.label('使用中', 'In use')).fontSize(12 * this.fontScale)
                  .fontColor($r('app.color.native_chat_blue_text'))
              } else if (this.configured(provider)) {
                Text(this.label('已配置', 'Configured')).fontSize(12 * this.fontScale)
                  .fontColor($r('app.color.native_chat_secondary'))
              }
              Text(provider === this.selected ? '✓' : '').width(20).fontSize(18 * this.fontScale)
                .fontColor($r('app.color.native_chat_blue_text'))
            }.width('100%')
          }.width('100%').height(48 * this.fontScale).padding({ left: 16, right: 12 })
          .accessibilityText(nativeSearchLabel(provider, this.locale === 'en-US') +
            (this.selected === provider ? this.label('，已选中', ', selected') : ''))
          .backgroundColor(this.selected === provider ? $r('app.color.native_chat_selected') : Color.Transparent)
          .onClick((): void => {
            if (this.selected !== provider) {
              this.selected = provider;
              this.newKey = '';
              this.endpoint = this.profiles.customEndpoint;
              this.error = '';
            }
          })
        }, (provider: NativeSearchProvider): string => provider)
      }.width('100%').borderRadius(16).clip(true).backgroundColor($r('app.color.native_chat_surface'))
      if (this.selected === 'native') {
        this.note(this.label('使用当前模型渠道提供的联网能力。可用性和计费方式取决于该渠道。',
          'Uses web search from the current model channel. Availability and charges depend on that channel.'))
      } else {
        this.note(this.label('开启后，仅将本轮输入的文字（1 至 400 个字符）发送给所选搜索服务，不含历史、附件或角色设定。结果会提供给模型，搜索服务可能额外收费。',
          'Only your current text (1–400 characters) goes to the search service. History, files and character profiles stay out of the query. Results go to the model. Search may cost extra.'))
        if (this.selected === 'custom') {
          TextInput({ text: this.endpoint, placeholder: 'https://example.com/search' })
            .type(InputType.URL).enableAutoFill(false).fontSize(14 * this.fontScale)
            .backgroundColor($r('app.color.native_chat_surface')).height(46)
            .onChange((text: string): void => { this.endpoint = text; this.newKey = ''; })
          this.note(this.label('使用 HTTPS POST，发送 query 和 max_results（5）。返回 results 数组，每条包含 title、url、snippet。更改地址后需重新填写密钥。',
            'Use HTTPS POST with query and max_results (5). Return results with title, url and snippet. Enter a new key if the URL changes.'))
        } else {
          this.note(nativeSearchEndpoint(this.selected))
        }
        TextInput({ text: this.newKey, placeholder: this.savedKey() ?
          this.label('已保存密钥，留空不变', 'Key saved. Leave blank to keep it') :
          this.selected === 'custom' ? this.label('Bearer API Key（可选）', 'Bearer API key (optional)') : 'API Key' })
          .type(InputType.Password).showPasswordIcon(false).enableAutoFill(false).copyOption(CopyOptions.None)
          .fontSize(14 * this.fontScale).backgroundColor($r('app.color.native_chat_surface')).height(46)
          .onChange((text: string): void => { this.newKey = text; })
        this.note(this.label('密钥仅保存在本机安全存储中，不随聊天备份导出。退出全部账号会清除搜索设置。',
          'Keys stay in secure device storage and are excluded from chat backups. Signing out of all accounts clears search settings.'))
      }
      if (this.error) {
        Text(this.error).fontSize(13 * this.fontScale).fontColor($r('app.color.native_chat_error')).width('100%')
      }
      Button(this.label('保存并使用', 'Save and use')).width('100%').height(44).fontSize(15 * this.fontScale)
        .backgroundColor($r('app.color.native_chat_blue')).fontColor(Color.White)
        .onClick((): void => { void this.apply(false); })
      if (this.configured(this.selected)) {
        Button(this.label('删除此服务的配置', 'Remove provider settings'), { buttonStyle: ButtonStyleMode.TEXTUAL })
          .fontSize(14 * this.fontScale).fontColor($r('app.color.native_chat_error'))
          .onClick((): void => { void this.apply(true); })
      }
    }.width('100%').enabled(!this.busy)
  }
}
