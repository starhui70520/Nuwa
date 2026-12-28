// The whale is blue on white. Preserve its eye and anti-aliased outline for the black Harness mark.
// ArkUI's matrix uses 0..1 offsets, unlike the 0..255 offsets in Android's LoginMethodPicker.
const HARNESS_GAIN = 255 / (255 - 77);
const HARNESS_OFFSET = -77 / (255 - 77);
const HARNESS_INK: number[] = [
  HARNESS_GAIN, 0, 0, 0, HARNESS_OFFSET,
  HARNESS_GAIN, 0, 0, 0, HARNESS_OFFSET,
  HARNESS_GAIN, 0, 0, 0, HARNESS_OFFSET,
  0, 0, 0, 1, 0,
];

@Component
export struct NativeProviderMark {
  @Prop kind: string = 'api-key';
  @Prop markSize: number = 44;

  build() {
    Stack() {
      if (this.kind === 'rankai-free') {
        Image($r('app.media.native_rankchord_tile')).width(this.markSize).height(this.markSize)
          .objectFit(ImageFit.Contain).draggable(false)
      } else if (this.kind === 'deepseek-account') {
        Image($r('app.media.native_deepseek_logo')).width(this.markSize).height(this.markSize)
          .colorFilter(HARNESS_INK).objectFit(ImageFit.Contain).draggable(false)
      } else if (this.kind === 'deepseek-key') {
        Image($r('app.media.native_deepseek_logo')).width(this.markSize).height(this.markSize)
          .objectFit(ImageFit.Contain).draggable(false)
      } else {
        Image($r('app.media.native_api_link')).width(this.markSize * 38 / 44).height(this.markSize * 38 / 44)
          .objectFit(ImageFit.Contain).draggable(false)
      }
    }.width(this.markSize).height(this.markSize)
    .backgroundColor(this.kind === 'rankai-free' ? Color.Transparent : Color.White)
    .borderRadius(this.kind === 'rankai-free' ? this.markSize * 14 / 64 : this.markSize * 0.36)
    .clip(true).accessibilityLevel('no')
  }
}
