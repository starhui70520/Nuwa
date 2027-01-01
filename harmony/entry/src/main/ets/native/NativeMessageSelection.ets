/**
 * 模块职责：为非流式已完结消息按需包裹 HarmonyOS API 26+ 跨段落自由划词选择容器（`SelectionContainer`）。
 * 调用链与依赖：上游由 `NativeMarkdown.ets` 根节点包裹 Markdown 内容主体；下游通过 `import lazy` 按需延迟加载 `@kit.ArkUI` `SelectionContainer`，在低版本系统上保持向后兼容。
 * 核心约束：流式输出期间（`streaming === true`）严禁挂载 `SelectionContainer`，规避 API 26 每帧重排全量后代 `Span` 索引带来的 45-60ms 主线程卡顿；流式结束后自动激活跨段划词复制。
 */
import { deviceInfo } from '@kit.BasicServicesKit';
import lazy { SelectionContainer, SelectionContainerController, SelectionContainerTextJoinStyle } from '@kit.ArkUI';
import type { SelectionContainerAttribute } from '@kit.ArkUI';

// Native selection wins over a long-press context menu on copyable Text. Keep Copy, Select All
// and the system extensions, and pin the entire visible message rather than a single selected word.
function pinItems(items: TextMenuItem[], label: string, pin?: () => void,
  editLabel: string = '', edit?: () => void): TextMenuItem[] {
  const id = TextMenuItemId.of('nuwa_pin_fixed_memory');
  if (pin && !items.some((entry: TextMenuItem): boolean => entry.id.equals(id))) items.unshift({ content: label, id });
  const editId = TextMenuItemId.of('nuwa_edit_reply');
  if (edit && editLabel && !items.some((entry: TextMenuItem): boolean => entry.id.equals(editId))) {
    items.unshift({ content: editLabel, id: editId });
  }
  return items;
}

export function nativeSelectionAction(item: TextMenuItem, pin?: () => void, edit?: () => void,
  controller?: SelectionContainerController): boolean {
  // A Text uses default cleanup. A SelectionContainer also retains its selection
  // across rotation and will reopen the toolbar unless the selection is cleared.
  if (edit && item.id.equals(TextMenuItemId.of('nuwa_edit_reply'))) {
    controller?.clearTextSelection();
    edit();
  } else if (pin && item.id.equals(TextMenuItemId.of('nuwa_pin_fixed_memory'))) {
    controller?.clearTextSelection();
    pin();
  } else {
    return false;
  }
  return !!controller;
}

export function nativePinSelectionMenu(label: string, pin?: () => void,
  editLabel: string = '', edit?: () => void): EditMenuOptions {
  return {
    onCreateMenu: (items: TextMenuItem[]): TextMenuItem[] => pinItems(items, label, pin, editLabel, edit),
    onMenuItemClick: (item: TextMenuItem): boolean => nativeSelectionAction(item, pin, edit),
  };
}

/**
 * 感知流式状态与系统 API 版本的跨段落文本划词选择包装组件。
 */
@Component
export struct NativeMessageSelection {
  @Prop streaming: boolean = false;
  @Prop pinLabel: string = '';
  @Prop editLabel: string = '';
  onPinMemory?: () => void;
  onEditReply?: () => void;
  @BuilderParam content: () => void;
  private controller?: SelectionContainerController;

  private selectionController(): SelectionContainerController {
    if (!this.controller) this.controller = new SelectionContainerController();
    return this.controller;
  }

  build() {
    Column() {
      // HarmonyOS 7.0 (API 26) SelectionContainer re-indexes every descendant Text span on each layout update,
      // causing ~45-60ms main-thread stalls per chunk during long streaming replies on mid/entry SoCs.
      // Activate cross-paragraph SelectionContainer once streaming settles; individual paragraphs remain selectable.
      if (!this.streaming && deviceInfo.apiAvailable('26.0.0')) {
        SelectionContainer({ controller: this.selectionController() }) {
          this.content()
        }
        .width('100%')
        .align(Alignment.TopStart)
        .copyOption(CopyOptions.LocalDevice)
        .editMenuOptions({
          onCreateMenu: (items: TextMenuItem[]): TextMenuItem[] => pinItems(items, this.pinLabel, this.onPinMemory,
            this.editLabel, this.onEditReply),
          onMenuItemClick: (item: TextMenuItem): boolean => nativeSelectionAction(item, this.onPinMemory,
            this.editLabel ? this.onEditReply : undefined, this.controller),
        })
        .textJoinStyle(SelectionContainerTextJoinStyle.NEWLINE)
      } else {
        this.content()
      }
    }
    .width('100%')
  }
}
