/**
 * 模块职责：HarmonyOS 文本转语音（TTS）统一朗读控制器，融合系统原生 `CoreSpeechKit`（支持后台引擎、男女音色发现与离线普通话兜底）与云端流式 PCM 合成播放，并联动系统 `AVSession` 媒体中心实时同步分句字幕。
 * 调用链与依赖：
 * - 上游：由 `NativeChat.ets` 消息朗读按钮触发 `speak()` / `stop()` / `destroy()`；
 * - 下游：协调 `@kit.CoreSpeechKit`（`textToSpeech`）、`./HarmonyCloudSpeech`、`./HarmonySpeechPcm`、`./HarmonySpeechSession`、`./HarmonySpeechLines` 与 `./HarmonySpeechOptions`。
 * 核心约束：
 * 1. 分段与代理对保护：绑定 `context` 时按自然播控短句（`<= 56` 字符）切分以便每句同步 `AVSession` 标题，无 `context` 时按 `1800` 字符（避开高低代理对中间）分块送入系统引擎；
 * 2. 原生音色与后台降级链：优先尝试 `isBackStage: true` 后台引擎，失败回退前台引擎；英语男声（`tide`）仅在 `listVoices` 确认为 `INSTALLED` 时启用，否则依次降级至内置英语女声（`person: 8`）乃至支持中英混读的离线普通话女声（`person: 0`）；
 * 3. 自动模式云端兜底：原生引擎未开始播报前若初始化或朗读失败，且存在可用 `cloudRoute` 时自动无缝切换至 `startCloud()` 流式 PCM 播放。
 */
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { textToSpeech } from '@kit.CoreSpeechKit';
import { HarmonyCloudSpeech, describeHarmonySpeechError } from './HarmonyCloudSpeech';
import { HarmonySpeechLineTimeline, splitHarmonySpeechLines } from './HarmonySpeechLines';
import { HarmonySpeechPcm } from './HarmonySpeechPcm';
import { HarmonySpeechSession } from './HarmonySpeechSession';
import {
  HarmonySpeechError, HarmonySpeechOptions, HarmonySpeechRoute, HarmonySpeechVoice,
  resolveHarmonySpeechRoute, stripHarmonySpeechMarkdown,
} from './HarmonySpeechOptions';

const MAX_TEXT_LENGTH = 1800;
const PLAYBACK_COMPLETE = 1;
const CAPTION_INTERVAL_MS = 450;
const DEFAULT_ENGLISH_PERSON = 8;

/** 单次文本朗读任务的运行时分块队列、当前引擎句柄与字幕定时器状态。 */
interface Playback {
  id: string;
  text: string;
  locale: string;
  voice: HarmonySpeechVoice;
  chunks: string[];
  nextChunk: number;
  requestId: string;
  started: boolean;
  context?: common.UIAbilityContext;
  cloudRoute?: HarmonySpeechRoute;
  cloud?: HarmonyCloudSpeech;
  pcm?: HarmonySpeechPcm;
  captionTimer?: number;
}

/** 按 1800 字符上限切分无媒体会话模式下的长文本（确保不在 UTF-16 高代理项后截断）。 */
function splitText(text: string): string[] {
  const chunks: string[] = [];
  let offset = 0;
  while (offset < text.length) {
    let end = Math.min(offset + MAX_TEXT_LENGTH, text.length);
    const lastUnit = text.charCodeAt(end - 1);
    if (end < text.length && lastUnit >= 0xd800 && lastUnit <= 0xdbff) {
      end--;
    }
    const chunk = text.slice(offset, end);
    if (chunk.trim().length > 0) {
      chunks.push(chunk);
    }
    offset = end;
  }
  return chunks;
}

/**
 * 跨原生引擎与云端流式合成的文本朗读编排器，通过 `emit(id, state, code?)` 回调通知 `playing` / `done` / `error`。
 */
export class HarmonyTextToSpeech {
  private readonly emit: (id: string, state: string, code?: HarmonySpeechError) => void;
  private readonly requestPrefix: string = util.generateRandomUUID(true).replace(/-/g, '');
  private engine?: textToSpeech.TextToSpeechEngine;
  private engineLocale: string = '';
  private engineVoice: HarmonySpeechVoice = 'stella';
  private engineBackground: boolean = false;
  private initializing: boolean = false;
  private requestSequence: number = 0;
  private voiceQuerySequence: number = 0;
  private active?: Playback;
  private readonly media = new HarmonySpeechSession();

  constructor(emit: (id: string, state: string, code?: HarmonySpeechError) => void) {
    this.emit = emit;
  }

  /** 停止在途朗读，清洗 Markdown 标记并按配置路由至云端流式合成或系统原生分块朗读。 */
  speak(id: string, text: string, locale: string, options?: HarmonySpeechOptions, context?: common.UIAbilityContext): void {
    this.stop();
    const cleaned = stripHarmonySpeechMarkdown(text);
    const chunks = context ? splitHarmonySpeechLines(cleaned) : splitText(cleaned);
    if (!chunks.length) {
      this.emit(id, 'error', 'failed');
      return;
    }
    const mode = options?.engine ?? 'native';
    const cloudRoute = mode === 'native' ? undefined : resolveHarmonySpeechRoute(options, true);
    const playback: Playback = {
      id: id, text: text, locale: locale.toLowerCase().startsWith('en') ? 'en-US' : 'zh-CN',
      voice: options?.voice ?? 'stella', chunks: chunks, nextChunk: 0, requestId: '',
      started: false, context, cloudRoute: cloudRoute,
    };
    this.active = playback;
    if (mode === 'cloud') {
      if (!cloudRoute) {
        this.active = undefined;
        this.emit(id, 'error', 'key-required');
        return;
      }
      void this.startCloud(playback);
    } else {
      this.playNext();
    }
  }

  /** 停止指定（或当前活跃）朗读会话，清理字幕定时器、`AVSession`、云端连接、PCM 渲染器或系统 TTS 队列。 */
  stop(id?: string): void {
    const playback = this.active;
    if (!playback || (id !== undefined && playback.id !== id)) {
      return;
    }
    this.active = undefined;
    if (playback.captionTimer !== undefined) clearInterval(playback.captionTimer);
    if (playback.context) this.media.stop();
    playback.cloud?.cancel();
    playback.pcm?.stop();
    if (!playback.cloud) {
      try {
        this.engine?.stop();
      } catch {
        this.disposeEngine();
      }
    }
  }

  /** 停止播放并彻底销毁缓存的系统 `TextToSpeechEngine` 实例（页面卸载时调用）。 */
  destroy(): void {
    this.stop();
    this.disposeEngine();
  }

  /** 创建系统 TTS 引擎（请求后台模式失败时自动降级为标准前台引擎）。 */
  private async createEngine(language: string, person: number, background: boolean): Promise<textToSpeech.TextToSpeechEngine> {
    if (background) {
      try {
        return await textToSpeech.createEngine({ language, person, online: 1, extraParams: { 'isBackStage': true } });
      } catch {
        // Retry with the system's foreground engine when background playback is unavailable.
      }
    }
    return textToSpeech.createEngine({ language, person, online: 1 });
  }

  /** 异步发现音色、创建系统 TTS 引擎并绑定分块续播监听器，失败时触发多级音色回退或云端兜底。 */
  private async initialize(playback: Playback): Promise<void> {
    this.initializing = true;
    let engine: textToSpeech.TextToSpeechEngine | undefined;
    try {
      if (!canIUse('SystemCapability.AI.TextToSpeech')) {
        throw new Error('System TTS unavailable');
      }
      const person = playback.locale === 'en-US' ?
        (playback.voice === 'tide' ? await this.installedEnglishMalePerson() : DEFAULT_ENGLISH_PERSON) :
        playback.voice === 'tide' ? 21 : 0;
      // stop() can cancel while voice discovery is pending. Do not create an engine for stale speech.
      if (this.active !== playback) return;
      const background = playback.context !== undefined;
      try {
        engine = await this.createEngine(playback.locale, person, background);
      } catch {
        if (this.active !== playback || person === 0 || playback.cloudRoute) {
          throw new Error('Voice unavailable');
        }
        if (playback.locale === 'en-US' && person !== DEFAULT_ENGLISH_PERSON) {
          // English male voices are not part of the documented built-in set. If a discovered
          // installed male voice stops being available, retry the documented Laura female voice.
          try {
            engine = await this.createEngine('en-US', DEFAULT_ENGLISH_PERSON, background);
          } catch {
            if (this.active !== playback) return;
            engine = await this.createEngine('zh-CN', 0, background);
          }
        } else {
          // HarmonyOS 5.0 offers the offline Mandarin voice with English text support.
          engine = await this.createEngine('zh-CN', 0, background);
        }
      }
      if (this.active !== playback) {
        this.shutdown(engine);
        return;
      }
      const listener: textToSpeech.SpeakListener = {
        onStart: (requestId: string, _response: textToSpeech.StartResponse): void => {
          const current = this.active;
          if (current?.requestId === requestId) {
            this.markPlaying(current, current.chunks[current.nextChunk - 1]);
          }
        },
        onComplete: (requestId: string, response: textToSpeech.CompleteResponse): void => {
          if (this.active?.requestId === requestId && response.type === PLAYBACK_COMPLETE) {
            this.playNext();
          }
        },
        onStop: (requestId: string, _response: textToSpeech.StopResponse): void => {
          const current = this.active;
          if (current?.requestId === requestId) {
            this.finish(current, 'done');
          }
        },
        onData: (_requestId: string, _audio: ArrayBuffer, _response: textToSpeech.SynthesisResponse): void => {},
        onError: (requestId: string, _code: number, _message: string): void => {
          const current = this.active;
          if (current?.requestId === requestId) {
            this.fallbackOrFail(current, 'failed');
          }
        },
      };
      engine.setListener(listener);
      this.engine = engine;
      this.engineLocale = playback.locale;
      this.engineVoice = playback.voice;
      this.engineBackground = background;
    } catch {
      this.shutdown(engine);
      this.fallbackOrFail(playback, 'unavailable');
    } finally {
      this.initializing = false;
      this.playNext();
    }
  }

  /** 查询平台已安装（`INSTALLED`）的英语男声音色 `person` 编号，不可用时回退内置英语女声（`8`）。 */
  private async installedEnglishMalePerson(): Promise<number> {
    try {
      const voices = await textToSpeech.listVoices({
        requestId: `${this.requestPrefix}voice${++this.voiceQuerySequence}`,
        online: 1,
        extraParams: { language: 'en-US' },
      });
      for (let index = 0; index < voices.length; index++) {
        const voice = voices[index];
        const language = voice.language.replace('_', '-').toLowerCase();
        if (language === 'en-us' && voice.gender.toLowerCase() === 'male' &&
          voice.status === 'INSTALLED' && Number.isInteger(voice.person) && voice.person > 0) {
          return voice.person;
        }
      }
    } catch {
      // Fall back to the documented English voice when voice discovery is unavailable.
    }
    return DEFAULT_ENGLISH_PERSON;
  }

  /** 推进系统原生 TTS 播放队列：若语种/音色/后台属性变化则重建引擎，所有分块播完后触发 `done`。 */
  private playNext(): void {
    const playback = this.active;
    if (!playback || playback.cloud || this.initializing) {
      return;
    }
    if (this.engine && (this.engineLocale !== playback.locale || this.engineVoice !== playback.voice ||
      this.engineBackground !== (playback.context !== undefined))) {
      this.disposeEngine();
    }
    if (!this.engine) {
      void this.initialize(playback);
      return;
    }
    if (playback.nextChunk === playback.chunks.length) {
      this.finish(playback, 'done');
      return;
    }
    playback.requestId = this.requestPrefix + String(++this.requestSequence);
    const chunk = playback.chunks[playback.nextChunk++];
    try {
      const extraParams: Record<string, Object> = { 'playType': 1 };
      const params: textToSpeech.SpeakParams = { requestId: playback.requestId, extraParams: extraParams };
      this.engine.speak(chunk, params);
    } catch {
      this.fallbackOrFail(playback, 'failed');
    }
  }

  private markPlaying(playback: Playback, line: string = playback.chunks[0]): void {
    if (this.active !== playback) return;
    const artist = playback.locale === 'zh-CN' ? 'Nuwa AI 朗读' : 'Nuwa AI Read Aloud';
    if (!playback.started) {
      playback.started = true;
      if (playback.context) {
        this.media.start(playback.context, playback.id, line, artist, (): void => { this.finish(playback, 'done'); });
      }
      this.emit(playback.id, 'playing');
    } else if (playback.context) {
      this.media.updateTitle(playback.id, line, artist);
    }
  }

  private fallbackOrFail(playback: Playback, code: HarmonySpeechError): void {
    if (this.active !== playback) {
      return;
    }
    this.disposeEngine();
    if (!playback.started && playback.cloudRoute && !playback.cloud) {
      void this.startCloud(playback);
    } else {
      this.finish(playback, 'error', code);
    }
  }

  /** 启动云端 TTS 流式合成与 24kHz PCM 实时回放，并按 450ms 周期根据播放进度推进系统媒体中心字幕。 */
  private async startCloud(playback: Playback): Promise<void> {
    const route = playback.cloudRoute;
    if (!route || !canIUse('SystemCapability.Multimedia.Audio.Renderer')) {
      this.finish(playback, 'error', route ? 'unavailable' : 'key-required');
      return;
    }
    const cloud = new HarmonyCloudSpeech();
    const captions = playback.context && playback.chunks.length > 1 ? new HarmonySpeechLineTimeline(playback.chunks) : undefined;
    let streamEnded = false;
    const pcm: HarmonySpeechPcm = new HarmonySpeechPcm(
      (): void => {
        this.markPlaying(playback);
        if (captions && this.active === playback) {
          playback.captionTimer = setInterval(() => {
            if (this.active !== playback) return;
            const progress = pcm.progress();
            const line = captions.advance(progress.playedSeconds, progress.bufferedSeconds, streamEnded);
            if (line) this.markPlaying(playback, line);
          }, CAPTION_INTERVAL_MS);
        }
      },
      (): void => { this.finish(playback, 'done'); }
    );
    playback.cloud = cloud;
    playback.pcm = pcm;
    try {
      await cloud.synthesize(route, playback.text, playback.voice, (data: ArrayBuffer): Promise<void> => pcm.write(data));
      if (this.active === playback) {
        streamEnded = true;
        await pcm.drain();
        this.finish(playback, 'done');
      }
    } catch (error) {
      this.finish(playback, 'error', describeHarmonySpeechError(error as Object));
    }
  }

  private finish(playback: Playback, state: string, code?: HarmonySpeechError): void {
    if (this.active !== playback) {
      return;
    }
    this.stop(playback.id);
    this.emit(playback.id, state, code);
  }

  private disposeEngine(): void {
    const engine = this.engine;
    this.engine = undefined;
    this.shutdown(engine);
  }

  private shutdown(engine: textToSpeech.TextToSpeechEngine | undefined): void {
    try {
      engine?.shutdown();
    } catch {
      // The system may have already released a disconnected engine.
    }
  }
}
