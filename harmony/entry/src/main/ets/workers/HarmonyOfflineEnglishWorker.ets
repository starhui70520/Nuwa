/**
 * 模块职责：基于 `sherpa_onnx` Zipformer 流式 Transducer 模型的 HarmonyOS 离线英语语音识别（ASR）后台 Worker 线程。
 * 调用链与依赖：
 * - 上游：由主线程 `HarmonyOfflineEnglish.ets` 创建 `ThreadWorker` 并通过 `HarmonyOfflineEnglishCommand` 消息协议（`open` / `audio` / `finish`）驱动；
 * - 下游：依赖 `sherpa_onnx`（`OnlineRecognizer` / `OnlineStream`）、`@kit.AbilityKit`（`sendableContextManager` 读取 `rawfile/en-model/*`）与 `HarmonySpeechWav.ets`（16kHz 采样率常量）。
 * 核心约束：
 * 1. 单会话单次生命周期：每个 Worker 实例服务一次离线录音会话，`finish` 或发生异常后立即释放 `stream` 与 `recognizer` 引用；
 * 2. PCM 格式与尾部填充：输入音频须为 16kHz 单声道 16-bit 小端有符号 PCM，归一化到 `[-1, 1]` 浮点波形后增量解码；`finish` 时追加 `0.5s`（8000 采样点）静音帧以冲刷 Zipformer 编码器前瞻上下文，避免吞掉句尾单词。
 */
import { sendableContextManager } from '@kit.AbilityKit';
import { MessageEvents, worker } from '@kit.ArkTS';
import { OnlineModelConfig, OnlineRecognizer, OnlineRecognizerConfig, OnlineStream } from 'sherpa_onnx';
import { HarmonyOfflineEnglishCommand, HarmonyOfflineEnglishReply } from '../speech/HarmonyOfflineEnglishMessages';
import { HARMONY_ASR_SAMPLE_RATE } from '../speech/HarmonySpeechWav';

const port = worker.workerPort;
let recognizer: OnlineRecognizer | undefined;
let stream: OnlineStream | undefined;
let hasAudio = false;

/** 向宿主主线程发送离线英语识别状态或结果消息。 */
function reply(message: HarmonyOfflineEnglishReply): void {
  port.postMessage(message);
}

/** 从跨线程 SendableContext 还原 `resourceManager`，加载内置 int8 Zipformer 英语模型并初始化识别流。 */
function open(context: sendableContextManager.SendableContext): void {
  const manager = sendableContextManager.convertToUIAbilityContext(context).resourceManager;
  const model = new OnlineModelConfig();
  model.transducer.encoder = 'en-model/encoder-epoch-99-avg-1.int8.onnx';
  model.transducer.decoder = 'en-model/decoder-epoch-99-avg-1.onnx';
  model.transducer.joiner = 'en-model/joiner-epoch-99-avg-1.onnx';
  model.tokens = 'en-model/tokens.txt';
  model.modelType = 'zipformer';
  model.numThreads = 2;

  const config = new OnlineRecognizerConfig();
  config.modelConfig = model;
  recognizer = new OnlineRecognizer(config, manager);
  stream = recognizer.createStream();
  reply({ type: 'opened' });
}

/** 循环推进 Sherpa-ONNX 流式解码器直至当前已缓冲音频帧全部消费完毕。 */
function decodePending(model: OnlineRecognizer, utterance: OnlineStream): void {
  while (model.isReady(utterance)) {
    model.decode(utterance);
  }
}

/** 将 16-bit LE PCM `ArrayBuffer` 转换为归一化 `Float32Array` 喂入识别流并推进增量解码。 */
function appendAudio(model: OnlineRecognizer, utterance: OnlineStream, data: ArrayBuffer): void {
  const samples = new Float32Array(Math.floor(data.byteLength / 2));
  const pcm = new DataView(data);
  for (let index = 0; index < samples.length; index++) {
    samples[index] = pcm.getInt16(index * 2, true) / 32768;
  }
  if (samples.length > 0) {
    utterance.acceptWaveform({ samples: samples, sampleRate: HARMONY_ASR_SAMPLE_RATE });
    hasAudio = true;
    decodePending(model, utterance);
  }
}

/** 注入 0.5 秒尾部静音冲刷编码器前瞻窗口、标记输入结束并回传最终转写文本。 */
function finish(model: OnlineRecognizer, utterance: OnlineStream): void {
  let text = '';
  if (hasAudio) {
    // Pad the encoder lookahead so the last spoken words are decoded.
    utterance.acceptWaveform({ samples: new Float32Array(HARMONY_ASR_SAMPLE_RATE / 2), sampleRate: HARMONY_ASR_SAMPLE_RATE });
    utterance.inputFinished();
    decodePending(model, utterance);
    text = model.getResult(utterance).text.trim();
  }
  stream = undefined;
  recognizer = undefined;
  reply({ type: 'result', text: text });
}

port.onmessage = (event: MessageEvents): void => {
  const command = event.data as HarmonyOfflineEnglishCommand;
  try {
    if (command.type === 'open' && command.context) {
      open(command.context);
    } else if (command.type === 'audio' && command.pcm && recognizer && stream) {
      appendAudio(recognizer, stream, command.pcm);
    } else if (command.type === 'finish' && recognizer && stream) {
      finish(recognizer, stream);
    }
  } catch {
    stream = undefined;
    recognizer = undefined;
    reply({ type: 'error' });
  }
};

port.onmessageerror = (): void => { reply({ type: 'error' }); };
