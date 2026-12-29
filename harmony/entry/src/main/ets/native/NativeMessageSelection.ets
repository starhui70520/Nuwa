/**
 * 模块职责：为非流式已完结消息按需包裹 HarmonyOS API 26+ 跨段落自由划词选择容器（`SelectionContainer`）。
 * 调用链与依赖：上游由 `NativeMarkdown.ets` 根节点包裹 Markdown 内容主体；下游通过 `import lazy` 按需延迟加载 `@kit.ArkUI` `SelectionContainer`，在低版本系统上保持向后兼容。
 * 核心约束：流式输出期间（`streaming === true`）严禁挂载 `SelectionContainer`，规避 API 26 每帧重排全量后代 `Span` 索引带来的 45-60ms 主线程卡顿；流式结束后自动激活跨段划词复制。
 */
import { deviceInfo } from '@kit.BasicServicesKit';
import lazy { SelectionContainer, SelectionContainerTextJoinStyle } from '@kit.ArkUI';
import type { SelectionContainerAttribute } from '@kit.ArkUI';

// Native selection wins over a long-press context menu on copyable Text. Keep Copy, Select All
// and the system extensions, and pin the entire visible message rather than a single selected word.
function pinItems(items: TextMenuItem[], label: string, pin?: () => void): TextMenuItem[] {
  if (!pin) return items;
  const id = TextMenuItemId.of('nuwa_pin_fixed_memory');
  if (!items.some((entry: TextMenuItem): boolean => entry.id.equals(id))) items.unshift({ content: label, id });
  return items;
}

function pinItemClick(item: TextMenuItem, pin?: () => void): boolean {
  if (!pin || !item.id.equals(TextMenuItemId.of('nuwa_pin_fixed_memory'))) return false;
  pin();
  return true;
}

export function nativePinSelectionMenu(label: string, pin?: () => void): EditMenuOptions {
  return {
    onCreateMenu: (items: TextMenuItem[]): TextMenuItem[] => pinItems(items, label, pin),
    onMenuItemClick: (item: TextMenuItem): boolean => pinItemClick(item, pin),
  };
}

/**
 * 感知流式状态与系统 API 版本的跨段落文本划词选择包装组件。
 */
@Component
export struct NativeMessageSelection {
  @Prop streaming: boolean = false;
  @Prop pinLabel: string = '';
  onPinMemory?: () => void;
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
        .editMenuOptions({
          onCreateMenu: (items: TextMenuItem[]): TextMenuItem[] => pinItems(items, this.pinLabel, this.onPinMemory),
          onMenuItemClick: (item: TextMenuItem): boolean => pinItemClick(item, this.onPinMemory),
        })
        .textJoinStyle(SelectionContainerTextJoinStyle.NEWLINE)
      } else {
        this.content()
      }
    }
    .width('100%')
  }
}
