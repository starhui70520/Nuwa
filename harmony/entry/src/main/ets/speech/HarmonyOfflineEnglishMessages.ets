/**
 * 模块职责：定义主线程 `HarmonyOfflineEnglish` 与后台 `HarmonyOfflineEnglishWorker` 之间的跨线程指令与应答消息契约。
 * 调用链与依赖：被 `HarmonyOfflineEnglish.ets` 与 `workers/HarmonyOfflineEnglishWorker.ets` 双向导入；依赖 `@kit.AbilityKit` 的 `sendableContextManager.SendableContext`。
 * 核心约束：`open` 消息必须通过 `postMessageWithSharedSendable` 传递 `SendableContext`；`audio` 消息中的 `pcm` `ArrayBuffer` 采用 Transferable 转移所有权，发送后主线程不可再读写该缓冲区。
 */
import { sendableContextManager } from '@kit.AbilityKit';

/** 主线程发往离线英语 Worker 的控制或音频数据指令。 */
export interface HarmonyOfflineEnglishCommand {
  type: 'open' | 'audio' | 'finish';
  context?: sendableContextManager.SendableContext;
  pcm?: ArrayBuffer;
}

/** 离线英语 Worker 回传主线程的模型就绪、最终转写文本或错误通知。 */
export interface HarmonyOfflineEnglishReply {
  type: 'opened' | 'result' | 'error';
  text?: string;
}
