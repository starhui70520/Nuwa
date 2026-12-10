import { deviceInfo } from '@kit.BasicServicesKit';
import lazy { SelectionContainer, SelectionContainerTextJoinStyle } from '@kit.ArkUI';
import type { SelectionContainerAttribute } from '@kit.ArkUI';

@Component
export struct NativeMessageSelection {
  @Prop streaming: boolean = false;
  @BuilderParam content: () => void;

  build() {
    Column() {
      // HarmonyOS 7.0 (API 26) SelectionContainer re-indexes every descendant Text span on each layout update,
      // causing ~45-60ms main-thread stalls per chunk during long streaming replies on mid/entry SoCs.
      // Activate cross-paragraph SelectionContainer once streaming settles; individual paragraphs remain selectable.
      if (!this.streaming && deviceInfo.apiAvailable('26.0.0')) {
        SelectionContainer() {
          this.content()
        }
        .width('100%')
        .align(Alignment.TopStart)
        .copyOption(CopyOptions.LocalDevice)
        .textJoinStyle(SelectionContainerTextJoinStyle.NEWLINE)
      } else {
        this.content()
      }
    }
    .width('100%')
  }
}
