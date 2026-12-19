/**
 * 模块职责：TTS 朗读长文本的播控字幕分句切分器（`splitHarmonySpeechLines`）与云端原始 PCM 流朗读进度字幕时间轴估算器（`HarmonySpeechLineTimeline`）。
 * 调用链与依赖：
 * - 上游：由 `HarmonyTextToSpeech.ets` 在绑定系统 `AVSession` 媒体播控中心时调用，用于分段朗读及按 450ms 周期推进锁屏/播控栏实时字幕标题；
 * - 下游：无外部模块依赖（纯文本与时间比例计算）。
 * 核心约束：
 * 1. UTF-16 代理对安全与自然停顿切分：优先按句末标点/换行切句，超 52 字符（`LINE_LIMIT`）再按满 16 字符的逗号/顿号/冒号切分，仍超长则回溯空白字符并避开高低代理对中间截断，最后将过短（`< 8` 字符）相邻短句合并（总长 `<= 56`）；
 * 2. 对齐 Android 端发音权重：云端 TTS 仅返回连续 PCM 无逐字时间戳，`HarmonySpeechLineTimeline` 按汉字 `1.0`、全角标点 `0.4`、ASCII 字符 `0.45`、半角标点 `0.35` 估算各句时长占比，流未结束时以 `bufferedSeconds + 0.8s` 动态平滑分母防止字幕提前跳到末尾。
 */
const LINE_LIMIT = 52;
const MIN_CLAUSE_LENGTH = 16;

/** 将超长分句按 `LINE_LIMIT`（52 字符）硬上限拆分，优先在后半段空白处断词并保护 UTF-16 代理对完整性。 */
function appendBoundedLines(lines: string[], text: string): void {
  let start = 0;
  while (start < text.length) {
    let end = Math.min(text.length, start + LINE_LIMIT);
    if (end < text.length) {
      const minimum = start + Math.floor(LINE_LIMIT / 2);
      for (let index = end - 1; index >= minimum; index--) {
        if (/\s/.test(text[index])) {
          end = index + 1;
          break;
        }
      }
      const unit = text.charCodeAt(end - 1);
      if (unit >= 0xd800 && unit <= 0xdbff) end--;
    }
    const line = text.slice(start, end).trim();
    if (line) lines.push(line);
    start = end;
  }
}

/** 将单个超过行长上限的句子按中英文逗号、顿号、冒号切分为自然停顿子句。 */
function appendClauses(lines: string[], sentence: string): void {
  if (sentence.length <= LINE_LIMIT) {
    if (sentence) lines.push(sentence);
    return;
  }
  let start = 0;
  for (let index = 0; index < sentence.length; index++) {
    const character = sentence[index];
    const next = sentence[index + 1] ?? '';
    const canBreak = '，、：'.includes(character) ||
      (',:'.includes(character) && (!next || /\s/.test(next)));
    if (canBreak && index + 1 - start >= MIN_CLAUSE_LENGTH) {
      appendBoundedLines(lines, sentence.slice(start, index + 1).trim());
      start = index + 1;
    }
  }
  appendBoundedLines(lines, sentence.slice(start).trim());
}

/** 将清洗后的纯文本切分为适合系统 TTS 逐句播报及媒体中心单行字幕展示的短句列表。 */
export function splitHarmonySpeechLines(text: string): string[] {
  const clauses: string[] = [];
  let start = 0;
  for (let index = 0; index < text.length; index++) {
    const character = text[index];
    const next = text[index + 1] ?? '';
    if ('。！？；\n'.includes(character) || ('.!?;'.includes(character) && (!next || /\s/.test(next)))) {
      appendClauses(clauses, text.slice(start, index + 1).trim());
      start = index + 1;
    }
  }
  appendClauses(clauses, text.slice(start).trim());
  const lines: string[] = [];
  for (const clause of clauses) {
    const index = lines.length - 1;
    const previous = lines[index];
    if (previous && (previous.length < 8 || clause.length < 8) && previous.length + clause.length + 1 <= 56) {
      const needsSpace = previous.charCodeAt(previous.length - 1) <= 127 && clause.charCodeAt(0) <= 127;
      lines[index] = previous + (needsSpace ? ' ' : '') + clause;
    } else {
      lines.push(clause);
    }
  }
  return lines;
}

/** 估算单行文本的相对发音时间权重单元数（对齐 Android 端中英文字符与标点权重）。 */
function speechUnits(line: string): number {
  let units = 0;
  for (let index = 0; index < line.length; index++) {
    const character = line[index];
    if (line.charCodeAt(index) > 127) {
      units += /[\u3000-\u303f\uff00-\uffef]/.test(character) ? 0.4 : 1;
    } else if (!/\s/.test(character)) {
      units += /[.,!?;:]/.test(character) ? 0.35 : 0.45;
    }
  }
  return Math.max(1, units);
}

/**
 * 基于字符发音权重的云端流式 PCM 朗读字幕时间轴推进器，根据已播放秒数与已缓冲秒数计算当前应高亮的新字幕行。
 */
export class HarmonySpeechLineTimeline {
  private readonly lines: string[];
  private readonly thresholds: number[] = [];
  private readonly estimatedSeconds: number;
  private index: number = 0;

  constructor(lines: string[]) {
    this.lines = lines;
    let total = 0;
    for (const line of lines) {
      this.thresholds.push(total);
      total += speechUnits(line);
    }
    for (let index = 0; index < this.thresholds.length; index++) {
      this.thresholds[index] /= total;
    }
    this.estimatedSeconds = Math.max(1.2, total * 0.24);
  }

  advance(playedSeconds: number, bufferedSeconds: number, streamEnded: boolean): string | undefined {
    const duration = streamEnded ? Math.max(0.5, bufferedSeconds) :
      Math.max(this.estimatedSeconds, bufferedSeconds + 0.8);
    const ratio = Math.min(0.999, Math.max(0, playedSeconds / duration));
    const before = this.index;
    while (this.index + 1 < this.thresholds.length && this.thresholds[this.index + 1] <= ratio) {
      this.index++;
    }
    return this.index > before ? this.lines[this.index] : undefined;
  }
}
