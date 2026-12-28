/**
 * 模块职责：实现首次启动或退出登录后的原生欢迎引导与多渠道鉴权配置页（支持 RankChord 账号登录、DeepSeek 官方账号 OAuth、DeepSeek API Key、第三方 OpenAI/Anthropic/Gemini 兼容接口及已保存凭据一键恢复）。
 * 调用链与依赖：
 * - 上游由聊天主页在未选择有效鉴权通道时挂载 `NativeOnboarding`，设置页亦复用 `nativeCredentialError` 格式化密钥校验错误；
 * - 下游依赖 `NativeSettings.ets`、`NativeCredentialBoundary.ets`、`NativeApiCredential.ets`、`NativeRankChordLogin.ets`、`NativeImmersiveUI.ets` 与 `NativeLocation.ets`。
 * 核心约束：
 * 1. 端点变更即时擦除输入密钥：`editEndpoint` 在检测到协议或 Base URL 发生实质变化时立即清空输入框内的 `apiKey`，防止将用户刚粘贴的密钥误发往新切换的预设网关。
 * 2. 异步验证一致性复核：`verifyNativeApiCredential` 返回后再次比对当前子视图、密钥与端点未被并发改动，通过后才触发 `onConnect` 并立即擦除组件内存中的明文 `apiKey`。
 */
import { NativeProviderMark } from './NativeProviderMark';
import { LengthMetrics } from '@kit.ArkUI';
import { NATIVE_PROVIDER_PRESETS, NativeApiProtocol, NativeAuthMode, NativeProviderPreset, personalNativeKey } from './NativeSettings';
import { sameNativeEndpoint } from './NativeCredentialBoundary';
import { allowsKeylessNativeApi, NativeApiCredential, verifyNativeApiCredential } from './NativeApiCredential';
import { NATIVE_CARD_CLICK_EFFECT, triggerNativeHaptic } from './NativeImmersiveUI';
import { NativeLocale } from './NativeLocation';
import { NativeRankChordSession } from './NativeRankChordAccount';
import { NativeRankChordLoginForm } from './NativeRankChordLogin';

/** 欢迎引导页内部的子视图路由状态。 */
export type NativeOnboardingView = 'home' | 'rankchord-account' | 'deepseek-key' | 'third-party' | 'methods' | 'saved';
const DEEPSEEK_BASE = 'https://api.deepseek.com';
const GEMINI_BASE = 'https://generativelanguage.googleapis.com';
const GEMINI_DEFAULT_MODEL = 'gemini-flash-latest';

/** 将底层 API 凭据在线验证抛出的错误消息映射为对用户友好的双语提示文本。 */
export function nativeCredentialError(error: Error, locale: NativeLocale): string {
  const english = locale === 'en-US';
  const message = error.message ?? '';
  switch (message) {
    case 'API Key 无效，请检查后重试':
      return english ? 'Invalid API Key. Please check it and try again.' : message;
    case '网络异常，请检查你的网络状况':
      return english ? 'Network Error. Please check your network status.' : message;
    case '请输入有效的 API 地址':
      return english ? 'Verification failed: Enter a valid API Base URL.' : '校验失败：' + message;
    case '请输入不含账号、密码或片段的 HTTP 或 HTTPS 地址':
      return english ? 'Verification failed: Enter an HTTP or HTTPS address without credentials or a fragment.' : '校验失败：' + message;
    case '请输入 API Key；仅局域网 OpenAI 兼容地址可留空':
      return english ? 'Verification failed: Enter an API Key or use a local OpenAI-compatible endpoint.' : '校验失败：' + message;
    case '使用 API Key 时，地址必须为 HTTPS':
      return english ? 'Verification failed: An API Key requires an HTTPS address.' : '校验失败：' + message;
    case 'API Key 中不能包含换行':
      return english ? 'Verification failed: The API Key cannot contain line breaks.' : '校验失败：' + message;
    case '请输入模型名称':
      return english ? 'Verification failed: Enter a model name.' : '校验失败：' + message;
    default:
      return english ? 'Verification failed' + (message ? ': ' + message.replace(/^校验失败：/, '') : '.') :
        message.startsWith('校验失败：') ? message : '校验失败' + (message ? '：' + message : '，请重试');
  }
}

/**
 * 原生首次启动欢迎页与多模式模型凭据接入组件。
 */
@Component
export struct NativeOnboarding {
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop compact: boolean = false;
  @Prop landscape: boolean = false;
  @Prop fontScale: number = 1;
  @Prop busy: boolean = false;
  @Prop savedApi: boolean = false;
  @Prop savedDeepSeek: boolean = false;
  @Prop savedRankChord: boolean = false;
  @Prop initialUrl: string = DEEPSEEK_BASE;
  @Prop initialModel: string = 'deepseek-chat';
  @Prop initialProtocol: NativeApiProtocol = 'openai';
  @Link view: NativeOnboardingView;
  @State private baseUrl: string = '';
  @State private model: string = '';
  @State private apiKey: string = '';
  @State private protocol: NativeApiProtocol = 'openai';
  @State private verifying: boolean = false;
  @State private failure: string = '';
  onAccount: () => void = () => {};
  onUseSaved: (mode: NativeAuthMode) => void = () => {};
  onRankChordAuthenticated: (session: NativeRankChordSession, isNewUser: boolean) => Promise<void> = async () => {};
  onConnect: (credential: NativeApiCredential) => Promise<void> = async () => {};
  onHelp: () => void = () => {};
  onPlatformKeys: () => void = () => {};
  onOpenLink: (url: string) => void = () => {};
  onToast: (message: string) => void = () => {};

  private text(chinese: string, english: string): string {
    return this.locale === 'zh-CN' ? chinese : english;
  }

  private fontSize(size: number, compactSize: number = size): number {
    // Match the web root's 13px compact base, then apply the selected chat scale.
    return (this.compact ? compactSize * 13 / 16 : size) * this.fontScale;
  }

  private keylessApiAllowed(): boolean {
    return this.view === 'third-party' && allowsKeylessNativeApi(this.baseUrl, this.protocol);
  }

  aboutToAppear(): void {
    this.baseUrl = this.initialUrl;
    this.model = this.initialModel;
    this.protocol = this.initialProtocol;
  }

  private switchView(view: NativeOnboardingView): void {
    if (this.verifying) {
      return;
    }
    this.failure = '';
    this.apiKey = '';
    this.view = view;
  }

  private editEndpoint(value: string, protocol: NativeApiProtocol): void {
    if (this.verifying) return;
    if (!sameNativeEndpoint(this.baseUrl, this.protocol, value, protocol)) this.apiKey = '';
    this.baseUrl = value;
    this.protocol = protocol;
    this.failure = '';
  }

  private async connect(): Promise<void> {
    const view = this.view;
    if (this.busy || (view !== 'third-party' && view !== 'deepseek-key')) return;
    const canUseWithoutKey = this.view === 'third-party' &&
      allowsKeylessNativeApi(this.baseUrl.trim(), this.protocol) && !!this.model.trim();
    if (this.verifying || (!this.apiKey.trim() && !canUseWithoutKey)) {
      return;
    }
    const credential: NativeApiCredential = this.view === 'deepseek-key' ? {
      baseUrl: DEEPSEEK_BASE, model: 'deepseek-flash', protocol: 'anthropic', apiKey: this.apiKey.trim(),
    } : {
      baseUrl: this.baseUrl.trim(), model: this.model.trim(), protocol: this.protocol, apiKey: this.apiKey.trim(),
    };
    this.verifying = true;
    this.failure = '';
    try {
      await verifyNativeApiCredential(credential, personalNativeKey);
      if (this.view !== view || this.busy || this.apiKey.trim() !== credential.apiKey ||
        (view === 'third-party' && (!sameNativeEndpoint(this.baseUrl, this.protocol, credential.baseUrl, credential.protocol) ||
          this.model.trim() !== credential.model))) return;
      await this.onConnect(credential);
      this.apiKey = '';
    } catch (error) {
      this.failure = nativeCredentialError(error as Error, this.locale);
    } finally {
      this.verifying = false;
    }
  }

  @Builder
  private action(label: () => string, primary: boolean, enabled: () => boolean, click: () => void) {
    Button(label(), { type: ButtonType.Capsule })
      .width('100%').height(this.compact ? 36 : 50).fontSize(this.fontSize(15, 13)).fontWeight(FontWeight.Medium)
      .fontColor(primary ? Color.White : $r('app.color.native_chat_primary'))
      .backgroundColor(primary ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_bg'))
      .border({ width: 1, color: primary ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_stroke') })
      .clickEffect(NATIVE_CARD_CLICK_EFFECT).hoverEffect(HoverEffect.Highlight)
      .enabled(enabled()).onClick(() => {
        triggerNativeHaptic('light');
        click();
      })
  }

  @Builder
  private field(label: () => string, value: () => string, hint: () => string, input: InputType,
    change: (value: string) => void) {
    Column({ space: 6 }) {
      Text(label()).fontSize(this.fontSize(12)).lineHeight(16)
        .fontColor($r('app.color.native_chat_secondary')).padding({ left: 6 })
      TextInput({ text: value(), placeholder: hint() })
        .width('100%').height(this.compact ? 40 : 48).type(input).fontSize(this.fontSize(15)).borderRadius(15)
        .border({ width: 1, color: $r('app.color.native_chat_stroke') })
        .backgroundColor($r('app.color.native_chat_sidebar')).fontColor($r('app.color.native_chat_primary'))
        .placeholderColor($r('app.color.native_chat_caption'))
        .padding({ left: this.compact ? 12 : 16, right: this.compact ? 12 : 16 })
        .showPasswordIcon(false).enabled(!this.verifying).onChange(change)
        .enterKeyType(EnterKeyType.Done)
        .onSubmit(() => { if (input === InputType.Password) void this.connect(); })
    }
    .width('100%').alignItems(HorizontalAlign.Start)
  }

  private savedCount(): number {
    return (this.savedRankChord ? 1 : 0) + (this.savedDeepSeek ? 1 : 0) + (this.savedApi ? 1 : 0);
  }

  private mainActionTitle(): string {
    if (this.savedCount() === 0) return this.text('使用 RankChord 登录', 'Sign in with RankChord');
    if (this.savedCount() > 1) return this.text('选择已保存的登录方式', 'Choose a saved login');
    const label = this.savedRankChord ? 'RankChord' : this.savedDeepSeek ? 'DeepSeek Harness' : this.text('自定义 API', 'Custom API');
    return this.text('继续使用 ', 'Continue with ') + label;
  }

  private mainAction(): void {
    if (this.savedCount() === 0) this.switchView('rankchord-account');
    else if (this.savedCount() > 1) this.switchView('saved');
    else this.onUseSaved(this.savedRankChord ? 'rankai-free' : this.savedDeepSeek ? 'deepseek-account' : 'api-key');
  }

  @Builder
  private loginHome() {
    Button({ type: ButtonType.Capsule }) {
      Row({ space: 8 }) {
        if (!this.savedCount() || (this.savedCount() === 1 && this.savedRankChord)) {
          Image($r('app.media.native_rankchord_mark')).width(22).height(22).fillColor(Color.White).draggable(false)
        }
        Text(this.mainActionTitle()).fontSize(this.fontSize(16, 15)).fontWeight(FontWeight.Medium)
          .fontColor(Color.White).minFontSize(12).maxFontSize(this.fontSize(16, 15)).maxLines(1).flexShrink(1)
        if (this.savedCount() === 0) {
          Text(this.text('推荐', 'Recommended')).fontSize(this.fontSize(11, 11)).fontColor(Color.White)
            .padding({ left: 6, right: 6, top: 3, bottom: 3 }).backgroundColor('#32FFFFFF').borderRadius(6)
        }
      }.alignItems(VerticalAlign.Center).justifyContent(FlexAlign.Center)
    }
    .width('100%').height(this.compact ? 42 : 54).backgroundColor($r('app.color.native_chat_blue'))
    .enabled(!this.busy).clickEffect(NATIVE_CARD_CLICK_EFFECT).onClick((): void => this.mainAction())
    this.action(() => this.savedCount() > 0 ? this.text('其他登录方式', 'Other sign-in options') :
      this.text('DeepSeek 或自定义 API', 'DeepSeek or a custom API'), false,
      () => !this.busy, () => { this.switchView('methods'); })
  }

  @Builder
  private loginOption(name: string, caption: string, kind: string, tap: () => void, recommended: boolean = false) {
    Row({ space: 12 }) {
      NativeProviderMark({ kind: kind, markSize: this.compact ? 38 : 44 })
      Column({ space: 4 }) {
        Row({ space: 6 }) {
          Text(name).fontWeight(FontWeight.Medium).fontSize(this.fontSize(16, 15))
            .fontColor($r('app.color.native_chat_primary')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
          if (recommended) {
            Text(this.text('推荐', 'Recommended')).fontSize(this.fontSize(11, 10)).fontColor($r('app.color.native_chat_blue_text'))
              .backgroundColor($r('app.color.native_chat_selected')).padding({ left: 6, right: 6, top: 2, bottom: 2 }).borderRadius(6)
          }
        }
        Text(caption).fontSize(this.fontSize(13, 13)).fontColor($r('app.color.native_chat_secondary')).maxLines(2)
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      Image($r('app.media.native_chevron_right')).width(16).height(16).opacity(0.6).draggable(false)
    }.width('100%').padding({ top: 14, bottom: 14, left: 14, right: 14 }).borderRadius(18)
      .backgroundColor($r('app.color.native_chat_sidebar')).enabled(!this.busy).onClick(tap)
  }

  @Builder
  private loginOptions() {
    if (this.view === 'saved') {
      if (this.savedRankChord) {
        this.loginOption('RankChord', this.text('使用已登录的账号', 'Use the signed-in account'),
          'rankai-free', (): void => this.onUseSaved('rankai-free'), true)
      }
      if (this.savedDeepSeek) {
        this.loginOption('DeepSeek Harness', this.text('使用已登录的账号', 'Use the signed-in account'),
          'deepseek-account', (): void => this.onUseSaved('deepseek-account'))
      }
      if (this.savedApi) {
        this.loginOption(this.text('自定义 API', 'Custom API'), this.text('使用已保存的密钥', 'Use the saved key'),
          'api-key', (): void => this.onUseSaved('api-key'))
      }
    } else {
      if (this.savedCount() > 0) {
        this.loginOption('RankChord', this.text('邮箱验证码或密码登录', 'Email code or password'),
          'rankai-free', (): void => this.switchView('rankchord-account'), true)
      }
      this.loginOption('DeepSeek Harness', this.text('使用 DeepSeek 账号登录', 'Sign in with your DeepSeek account'),
        'deepseek-account', this.onAccount)
      this.loginOption('DeepSeek API', this.text('粘贴 API Key', 'Paste your API key'),
        'deepseek-key', (): void => this.switchView('deepseek-key'))
      this.loginOption(this.text('自定义 API', 'Custom API'), this.text('填写服务地址、模型和密钥', 'Set the endpoint, model and key'),
        'api-key', (): void => this.switchView('third-party'))
    }
  }

  @Builder
  private form() {
    Column({ space: this.compact ? 8 : 10 }) {
      if (this.view === 'third-party') {
        Column({ space: 6 }) {
          Text(this.text('服务商预设', 'Provider presets'))
            .width('100%')
            .fontSize(this.fontSize(12))
            .fontColor($r('app.color.native_chat_secondary'))
            .padding({ left: 6 })
          Scroll() {
            Row({ space: 6 }) {
              ForEach(NATIVE_PROVIDER_PRESETS, (preset: NativeProviderPreset) => {
                Button(this.locale === 'en-US' ? preset.nameEn : preset.nameZh, { type: ButtonType.Capsule })
                  .height(30)
                  .padding({ left: 10, right: 10 })
                  .fontSize(this.fontSize(12))
                  .fontColor(this.protocol === preset.protocol && this.baseUrl.trim() === preset.baseUrl
                    ? $r('app.color.native_chat_blue_text')
                    : $r('app.color.native_chat_primary'))
                  .backgroundColor(this.protocol === preset.protocol && this.baseUrl.trim() === preset.baseUrl
                    ? $r('app.color.native_chat_selected')
                    : $r('app.color.native_chat_field'))
                  .border({
                    width: 0.75,
                    color: this.protocol === preset.protocol && this.baseUrl.trim() === preset.baseUrl
                      ? $r('app.color.native_chat_blue')
                      : $r('app.color.native_chat_stroke'),
                  })
                  .enabled(!this.verifying)
                  .onClick(() => {
                    triggerNativeHaptic('selection');
                    this.editEndpoint(preset.baseUrl, preset.protocol);
                    this.model = preset.defaultModel;
                    this.failure = '';
                  })
              }, (preset: NativeProviderPreset): string => preset.id)
            }
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .width('100%')
        }
        .width('100%')
        Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center,
          space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(6) } }) {
          Text(this.text('接口协议', 'API Protocol')).fontSize(this.fontSize(12))
            .fontColor($r('app.color.native_chat_secondary'))
          Select([{ value: this.text('OpenAI 兼容', 'OpenAI Compatible') },
            { value: this.text('Anthropic 兼容', 'Anthropic Compatible') },
            { value: 'Google Gemini' }])
            .font({ size: this.fontSize(14) })
            .optionFont({ size: this.fontSize(14) })
            .selectedOptionFont({ size: this.fontSize(14) })
            .selected(this.protocol === 'anthropic' ? 1 : (this.protocol === 'gemini' ? 2 : 0))
            .value(this.protocol === 'anthropic' ? this.text('Anthropic 兼容', 'Anthropic Compatible') :
              (this.protocol === 'gemini' ? 'Google Gemini' : this.text('OpenAI 兼容', 'OpenAI Compatible')))
            .enabled(!this.verifying)
            .onSelect((index: number) => {
              const next: NativeApiProtocol = index === 1 ? 'anthropic' : (index === 2 ? 'gemini' : 'openai');
              this.editEndpoint(this.baseUrl, next);
              const base = this.baseUrl.trim().toLowerCase();
              const model = this.model.trim();
              if (next === 'gemini') {
                if (!base || base.includes('api.deepseek.com')) {
                  this.editEndpoint(GEMINI_BASE, next);
                }
                if (!model || model === 'deepseek-chat' || model === 'deepseek-flash') {
                  this.model = GEMINI_DEFAULT_MODEL;
                }
              } else {
                if (base.includes('generativelanguage.googleapis.com')) {
                  this.editEndpoint(DEEPSEEK_BASE, next);
                }
                if (next === 'anthropic' && (!base || base.includes('api.deepseek.com') || base.includes('generativelanguage.googleapis.com')) &&
                  (!model || model === 'deepseek-chat' || model.startsWith('gemini-'))) {
                  this.model = 'deepseek-flash';
                } else if (next === 'openai' && model.startsWith('gemini-')) {
                  this.model = 'deepseek-chat';
                }
              }
            })
        }
        .width('100%').padding({ left: 6 })
        this.field(() => this.text('API 地址 (Base URL)', 'API Base URL'), () => this.baseUrl,
          () => this.protocol === 'gemini'
            ? this.text('例如 https://generativelanguage.googleapis.com 或自定义反代地址',
              'e.g. https://generativelanguage.googleapis.com or custom proxy')
            : this.text('例如 https://api.deepseek.com 或 https://api.openai.com/v1',
              'e.g. https://api.deepseek.com or https://api.openai.com/v1'), InputType.URL,
          (value: string) => { this.editEndpoint(value, this.protocol); })
        this.field(() => this.text('模型名称', 'Model Name'), () => this.model,
          () => this.protocol === 'gemini'
            ? this.text('例如 gemini-flash-latest、gemini-pro-latest',
              'e.g. gemini-flash-latest, gemini-pro-latest')
            : this.text('例如 deepseek-chat、deepseek-reasoner、gpt-4o',
              'e.g. deepseek-chat, deepseek-reasoner, gpt-4o'), InputType.Normal,
          (value: string) => { this.model = value; })
      }
      this.field(() => this.keylessApiAllowed() ? this.text('API Key（可选）', 'API Key (optional)') : 'API Key',
        () => this.apiKey,
        () => this.keylessApiAllowed()
          ? this.text('局域网地址可不填 API Key', 'Optional for local network endpoints')
          : this.text('请输入 API Key', 'Enter API Key'),
        InputType.Password,
        (value: string) => { this.apiKey = value; })
      if (this.failure) {
        Text(this.failure).fontSize(this.fontSize(12)).fontColor($r('app.color.native_chat_error')).textAlign(TextAlign.Center)
      }
      this.action(() => this.verifying ? this.text('正在验证...', 'Verifying...') : this.text('验证并继续', 'Verify & Continue'), true,
        () => !this.verifying && (!!this.apiKey.trim() ||
          (this.keylessApiAllowed() && !!this.baseUrl.trim() && !!this.model.trim())), () => { void this.connect(); })
      if (this.view === 'deepseek-key') {
        Button(this.text('前往开放平台获取 API Key', 'Get API Key from DeepSeek Platform'),
          { buttonStyle: ButtonStyleMode.TEXTUAL })
          .fontSize(this.fontSize(12)).fontColor($r('app.color.native_chat_blue_text')).onClick(this.onPlatformKeys)
      }
    }
    .width('100%')
  }

  @Builder
  private wordmark() {
    Image($r('app.media.native_welcome_logo')).width(this.landscape ? 78 : this.compact ? 60 : 94).height(this.landscape ? 78 : this.compact ? 60 : 94)
      .borderRadius(this.landscape ? 20 : this.compact ? 15 : 24).shadow({ radius: 22, color: '#193D84C8', offsetY: 8 })
      .draggable(false).accessibilityText('Nuwa')
    Image($r('app.media.native_nuwa_lumen')).width(this.landscape ? 96 : this.compact ? 82 : 114).aspectRatio(2559 / 789)
      .objectFit(ImageFit.Contain).draggable(false).accessibilityText('Nuwa')
  }

  @Builder
  private heading() {
    Text(this.view === 'rankchord-account' ? this.text('登录 RankChord', 'Sign in to RankChord') :
      this.view === 'third-party' ? this.text('自定义 API', 'Custom API') : this.view === 'deepseek-key' ?
      'DeepSeek API' : this.view === 'saved' ? this.text('已保存的登录方式', 'Saved logins') :
      this.text('选择登录方式', 'Sign-in options'))
      .fontWeight(FontWeight.Bold).fontSize(this.fontSize(22, 20)).fontColor($r('app.color.native_chat_primary'))
      .textAlign(TextAlign.Center).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
  }

  @Builder
  private actions() {
    if (this.view === 'home') {
      this.loginHome()
    } else if (this.view === 'methods' || this.view === 'saved') {
      this.loginOptions()
    } else if (this.view === 'rankchord-account') {
      NativeRankChordLoginForm({
        locale: this.locale,
        compact: this.compact,
        fontScale: this.fontScale,
        onAuthenticated: (session: NativeRankChordSession, isNewUser: boolean): Promise<void> =>
          this.onRankChordAuthenticated(session, isNewUser),
        onOpenLink: (target: string): void => { this.onOpenLink(target); },
        onToast: (message: string): void => { this.onToast(message); },
      })
    } else {
      this.form()
    }
    Text(this.text('凭据与历史对话仅保存在本地设备',
      'Credentials and chat history are stored locally on your device'))
      .width('100%').fontSize(this.fontSize(12, 11)).lineHeight(this.compact ? 14 : 18).textAlign(TextAlign.Center)
      .fontColor($r('app.color.native_chat_action')).padding({ top: this.compact ? 0 : 8 })
  }

  build() {
    Column() {
      Row() {
        if (this.view !== 'home') {
          Button(this.text('← 返回', '← Back'), { buttonStyle: ButtonStyleMode.TEXTUAL })
            .height(this.compact ? 24 : 36).fontSize(this.fontSize(14, 12))
            .padding({ left: this.compact ? 4 : 8, right: this.compact ? 4 : 8 })
            .fontColor($r('app.color.native_chat_action')).onClick(() => {
              this.switchView(this.view === 'third-party' || this.view === 'deepseek-key' ? 'methods' : 'home');
            })
        }
        Blank().layoutWeight(1)
        Button(this.text('帮助', 'Help'), { buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(this.compact ? 24 : 36).fontSize(this.fontSize(14, 12))
          .padding({ left: this.compact ? 4 : 8, right: this.compact ? 4 : 8 })
          .fontColor($r('app.color.native_chat_action')).onClick(this.onHelp)
      }
      .width('100%').height(this.compact ? 24 : 36)
      Scroll() {
        if (this.landscape) {
          Row({ space: 24 }) {
            Column({ space: 12 }) {
              if (this.view === 'home') {
                this.wordmark()
              } else {
                this.heading()
              }
            }
            .layoutWeight(0.84).justifyContent(FlexAlign.Center)
            Column({ space: this.compact ? 8 : 12 }) {
              this.actions()
            }
            .layoutWeight(1).constraintSize({ maxWidth: this.view === 'home' ? 352 : 460 })
          }
          .width('100%').constraintSize({ maxWidth: 800, minHeight: '100%' })
          .alignItems(VerticalAlign.Center).justifyContent(FlexAlign.Center)
          .padding({ top: 4, bottom: 8 })
        } else {
          Column() {
            Column({ space: this.compact ? 8 : 16 }) {
              if (this.view === 'home') {
                this.wordmark()
              } else {
                this.heading()
              }
            }
            .width('100%').layoutWeight(this.compact || this.view !== 'home' ? 0 : 1)
            .constraintSize({ minHeight: this.view !== 'home' ? (this.compact ? 54 : 80) : this.compact ? 118 : 215 })
            .justifyContent(FlexAlign.Center).padding({ top: 8, bottom: this.view === 'home' ? 24 : 12 })
            Column({ space: this.compact ? 8 : 12 }) {
              this.actions()
            }
            .width('100%').constraintSize({ maxWidth: this.view === 'home' ? 360 : 460 })
          }
          .width('100%').constraintSize({ minHeight: this.compact ? undefined : '100%' })
        }
      }
      .layoutWeight(1).width('100%').align(Alignment.Top).scrollBar(BarState.Off)
    }
    .width('100%').height('100%').padding({ top: this.compact ? 8 : 16,
      left: this.compact ? 12 : 24, right: this.compact ? 12 : 24, bottom: this.compact ? 16 : 24 })
    .backgroundColor($r('app.color.native_chat_bg'))
  }
}
