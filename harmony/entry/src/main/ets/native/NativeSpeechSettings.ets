/**
 * 模块职责：设置页中的语音朗读音色（海星/暗潮）与语音识别/合成引擎（自动/设备原生/云端）配置区块组件，并按当前云端能力动态呈现隐私数据流向说明。
 * 调用链与依赖：上游由 `NativeSettingsSheet` 设置抽屉嵌入；下游依赖 `../speech/HarmonySpeechOptions`、`./NativeIconTint` 及 `./NativeLocation`。
 * 核心约束：
 * 1. 当云端识别与云端合成均未配置可用时（`!canSelectEngine()`），隐藏引擎下拉选择器并固定显示“设备原生”，避免暴露无效云端选项。
 * 2. 底部隐私与回退提示（`hint()`）必须如实区分纯端侧离线英文听写、英文男声缺失时的系统默认音色回退，以及云端模式下的录音/朗读文本外发边界。
 */
import { HarmonySpeechEngine, HarmonySpeechVoice } from '../speech/HarmonySpeechOptions';
import { nativeIconTint } from './NativeIconTint';
import { NativeLocale } from './NativeLocation';

/** 语音朗读音色与端云语音引擎选择卡片组件。 */
@Component
export struct NativeSpeechSettings {
  @Prop fontScale: number = 1;
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop engine: HarmonySpeechEngine = 'auto';
  @Prop voice: HarmonySpeechVoice = 'stella';
  @Prop cloudRecognition: boolean = false;
  @Prop cloudSynthesis: boolean = false;
  onEngine: (engine: HarmonySpeechEngine) => void = (_engine: HarmonySpeechEngine) => {};
  onVoice: (voice: HarmonySpeechVoice) => void = (_voice: HarmonySpeechVoice) => {};

  private label(chinese: string, english: string): string {
    return this.locale === 'en-US' ? english : chinese;
  }

  private canSelectEngine(): boolean {
    return this.cloudRecognition || this.cloudSynthesis;
  }

  private hint(): string {
    if (this.engine === 'native' && this.locale === 'en-US' && this.voice === 'tide') {
      return this.label('如果设备未安装英文男声音色，将尝试使用系统默认英文音色。',
        'If no English male system voice is installed, read-aloud tries the system’s default English voice.');
    }
    if (this.engine === 'native' || !this.canSelectEngine()) {
      return this.label('在设备上进行语音输入和朗读，支持离线英文听写。',
        'Uses on-device speech and supports offline English dictation.');
    }
    if (!this.cloudSynthesis) {
      return this.label('语音识别可能将录音发送给配置的服务，朗读在设备上完成。',
        'Dictation may send recordings to the configured service. Read-aloud runs on the device.');
    }
    if (this.engine === 'cloud') {
      return this.label('云端语音会将录音或朗读文本发送给配置的语音服务。',
        'Cloud speech sends recordings or read-aloud text to the configured speech service.');
    }
    return this.label('自动选择设备或云端语音，使用云端时会发送录音或朗读文本。',
      'Uses on-device or cloud speech automatically. The cloud service receives recordings or read-aloud text when used.');
  }

  build() {
    Column({ space: 10 }) {
      Column() {
        Row({ space: 12 }) {
          Image($r('app.media.native_settings_speech')).width(20).height(20)
            .colorFilter(nativeIconTint($r('app.color.native_chat_primary'))).draggable(false).accessibilityLevel('no')
          Text(this.label('朗读音色', 'Read-aloud voice')).layoutWeight(1).fontSize(15 * this.fontScale)
            .fontColor($r('app.color.native_chat_primary'))
          Select([{ value: this.label('海星（女声）', 'Stella (female)') },
            { value: this.label('暗潮（男声）', 'Tide (male)') }])
            .selected(this.voice === 'tide' ? 1 : 0)
            .value(this.voice === 'tide' ? this.label('暗潮（男声）', 'Tide (male)') :
              this.label('海星（女声）', 'Stella (female)'))
            .font({ size: 14 * this.fontScale })
            .optionFont({ size: 14 * this.fontScale })
            .selectedOptionFont({ size: 14 * this.fontScale })
            .accessibilityText(this.label('朗读音色', 'Read-aloud voice'))
            .onSelect((index: number) => { this.onVoice(index === 1 ? 'tide' : 'stella'); })
        }
        .width('100%').constraintSize({ minHeight: 50 }).padding({ left: 16, right: 16, top: 4, bottom: 4 })
        Divider().color($r('app.color.native_chat_stroke'))
        Row({ space: 12 }) {
          Image($r('app.media.native_voice')).width(20).height(20)
            .colorFilter(nativeIconTint($r('app.color.native_chat_primary'))).draggable(false).accessibilityLevel('no')
          Text(this.label('语音引擎', 'Speech engine')).layoutWeight(1).fontSize(15 * this.fontScale)
            .fontColor($r('app.color.native_chat_primary'))
          if (this.canSelectEngine()) {
            Select([{ value: this.label('自动', 'Auto') }, { value: this.label('设备原生', 'On-device') },
              { value: this.label('云端', 'Cloud') }])
              .selected(this.engine === 'native' ? 1 : this.engine === 'cloud' ? 2 : 0)
              .value(this.engine === 'native' ? this.label('设备原生', 'On-device') :
                this.engine === 'cloud' ? this.label('云端', 'Cloud') : this.label('自动', 'Auto'))
              .font({ size: 14 * this.fontScale })
              .optionFont({ size: 14 * this.fontScale })
              .selectedOptionFont({ size: 14 * this.fontScale })
              .accessibilityText(this.label('语音引擎', 'Speech engine'))
              .onSelect((index: number) => { this.onEngine(index === 1 ? 'native' : index === 2 ? 'cloud' : 'auto'); })
          } else {
            Text(this.label('设备原生', 'On-device')).fontSize(13 * this.fontScale).fontColor($r('app.color.native_chat_secondary'))
          }
        }
        .width('100%').constraintSize({ minHeight: 50 }).padding({ left: 16, right: 16, top: 4, bottom: 4 })
      }
      .width('100%').borderRadius(16).clip(true).backgroundColor($r('app.color.native_chat_surface'))
      Text(this.hint()).width('100%').fontSize(12 * this.fontScale).fontColor($r('app.color.native_chat_secondary')).padding({ left: 9 })
    }
    .width('100%')
  }
}
