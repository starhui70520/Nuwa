/**
 * Resolve a single explicit reference on the visible path. Number occurrences before
 * filtering so a disabled document can never redirect an ordinal to the next one.
 * Matching uses local metadata only. No persistent index or cross-session lookup.
 */
import type { NativeAttachment } from './NativeChatAttachments';
import type { NativeContextRound } from './NativeContextCompaction';
import { nativeRecallNumber } from './NativeImageRecall';

export interface NativeDocumentRequest {
  file?: NativeAttachment;
  round: number;
  ordinal: number;
  ambiguous?: boolean;
  singleDocument?: boolean;
}

const ROUND = /第\s*([零〇一二两三四五六七八九十百千\d]{1,9})\s*(?:轮|回合)|\b(?:round|turn)\s*#?\s*(\d{1,9})\b/i;
const ORDER = /第\s*([零〇一二两三四五六七八九十百千\d]{1,9})\s*(?:份|个)\s*(?:文档|文件|附件|txt|docx|pdf)|\b(?:document|file)\s*#?\s*(\d{1,9})\b/i;
const FIRST = /(?:最早|最初|最开始)(?:上传|发过?)?的?(?:[「“《"][^」”》"]{1,64}[」”》"])?(?:那|一)?(?:份|个)?\s*(?:文档|文件|附件|txt|docx|pdf)|\bfirst (?:document|file)\b/i;
const EXT = /\b(txt|docx|pdf)\b/i;
const DOC = /文档|文件|\b(?:document|file)\b/i;
const ONLY_READ = /(?:^|[，,。；;！？?!\n])\s*(?:本次|这次|本轮|现在)?\s*(?:请你?|麻烦你?|你)?\s*(?:只|仅仅?)(?:查看|查阅|阅读|读取|回看|看|读)([^，,。；;！？?!\n]{1,256})/;
const NO_GUESS = /[，,。；;！？?!\n]\s*(?:禁止|不要|请勿|不得|不许|别)(?:再)?(?:根据|依据|基于|凭|参照)[^，,。；;！？?!\n]{0,128}(?:猜测|推测|臆测|猜|推断)\s*(?=[，,。；;！？?!\n]|$)/g;
const UNSUPPORTED_ORDER = /(?:倒数第|从后往前第|从末尾数第)\s*[零〇一二两三四五六七八九十百千\d]{1,9}\s*份|第\s*[零〇一二两三四五六七八九十百千\d]{1,9}\s*(?:份|个)?\s*(?:与|和|、|以及|跟|到|至)\s*第\s*[零〇一二两三四五六七八九十百千\d]{1,9}\s*份/;
const COUNT = /(?:哪些|几份|多少|所有|全部|数量).{0,8}(?:文件|文档|附件|txt|docx|pdf)|(?:文件|文档|附件).{0,4}(?:数量|清单|列表)|\b(?:all|how many) (?:documents|files)\b/i;
const IGNORE = /(?:不要|不用|无需|不需要|请勿|禁止|别)(?:再|重新|继续)?(?:回看|看|读|调取|调用|检索|引用|使用|用|回忆|回顾|查|找|提取|带入)|另存为|保存为|转换[成为]|转为|生成|新建|创建|导出|\b(?:do not|don't|never|save as|convert to|create|generate)\b/i;
const LABEL = /(?:名(?:称|字)(?:是|为)|命名为?|取名为?|名叫|名为|叫做?|记作|\b(?:named|called)\s+)\s*[:：]?\s*[「“《"]?([^」”》",，。.!！?？:：;；\n]{2,64})/i;
const DECLINE = /(?:不要|别|无需|不用|请勿|禁止|不需要)(?:再|继续|重新)?(?:查看|看|回看|调取|检索|引用|使用|用|读|回忆|回顾|找|附带|附上|加载|发送|上传|传送|带上|调用|访问|查阅|带入)[^，。！？\n]{0,40}(?:文档|文件|附件|txt|docx|pdf)|(?:第\s*[零〇一二两三四五六七八九十百千\d]{1,9}\s*(?:轮|回合)[^，。！？\n]{0,20})?(?:文档|文件|附件|txt|docx|pdf)[^，。！？\n]{0,16}(?:不要|别|请勿|禁止)(?:再)?(?:用|使用|查看|读取|发送|上传|附带)|\b(?:do not|don't|never) (?:use|refer to|include|read|send|upload|attach|load|view) .{0,32}(?:document|file|attachment|pdf|txt|docx)s?\b/i;

// A zero applies to all old documents. An explicit turn can exclude just that turn.
export function nativeDeclinedDocumentRound(text: string): number | undefined {
  const denied = DECLINE.exec(text);
  if (!denied) return undefined;
  const turn = ROUND.exec(denied[0]);
  if (!turn || DECLINE.test(text.slice(denied.index + denied[0].length))) return 0;
  return nativeRecallNumber(turn[1] || turn[2]);
}

export function nativeDocumentComparison(text: string): boolean {
  return /对比|比较|区别|差别|异同|\b(?:compare|contrast|versus|vs)\b/i.test(text) &&
    /文档|文件|附件|两份|txt|docx|pdf|\b(?:documents?|files?|attachments?)\b/i.test(text);
}

/** An explicit user restriction outranks both inferred classification and later lookup. */
export function nativeDocumentOptOut(text: string): boolean {
  return /(?:仅限?|只限?)(?:在|供|用于)?(?:本轮|本次|这次|这一轮|本回合|当前轮)|(?:不要|不许|不用|不准|不得|无需|别|勿|禁止|拒绝)(?:再|继续|将它|把它)?(?:记住|记忆|保留|留存|保存|存档|收存|纳入记忆|加入记忆|带入后续|用于后续)|(?:以后|后续|下次).{0,8}(?:不要|别|勿|禁止)(?:再)?(?:提|看|回看|使用|引用|读)|\b(?:(?:do not|don't|never)\s+(?:remember|keep|store|retain|save|reuse)|(?:this|one) (?:turn|message|request) only)\b/i.test(text);
}

function containsName(text: string, name: string): boolean {
  const pos = text.indexOf(name);
  if (pos < 0 || !name) return false;
  // Avoid a short CJK filename matching the suffix of a different filename.
  if (name.includes('.') && /[\u3400-\u9fff]/.test(text.charAt(pos - 1)) &&
    !/[的份个轮看读查阅用是为叫]/.test(text.charAt(pos - 1))) return false;
  // A suffix such as a.txt inside data.txt does not name a separate file.
  return !(/[a-z0-9_.-]/.test(text.charAt(pos - 1)) && /^[a-z0-9_.-]/.test(name)) &&
    !(/[a-z0-9_-]/.test(text.charAt(pos + name.length)) && /[a-z0-9]$/.test(name));
}

function refersToDocument(q: string, name: string, ext: string, caption: string): boolean {
  if (containsName(q, name)) return true;
  if (ext && q.includes('.' + ext)) return false;
  // Accept a distinctive name next to its type, including numbered filenames.
  const stem = name.slice(0, name.lastIndexOf('.'));
  for (const word of stem.split(/[\s_.\-\d]+/)) {
    if (word.length >= 2 && (containsName(q, word + ' ' + ext) || q.includes('「' + word + '」'))) return true;
  }
  const alias = LABEL.exec(caption.slice(0, 512))?.[1]?.trim().toLowerCase() ?? '';
  return alias.length >= 2 && containsName(q, alias);
}

export function requestedNativeDocument(query: string, rounds: NativeContextRound[],
  currentFiles: NativeAttachment[]): NativeDocumentRequest | undefined {
  const text = query.trim().slice(0, 1536).toLowerCase();
  const read = ONLY_READ.exec(text);
  const onlyRead = !!read && (EXT.test(read[1]) || DOC.test(read[1]) || ORDER.test(read[1]));
  // A prohibition on guessing from a different turn does not request that turn.
  // Permissions still inspect the full original prompt, including any explicit refusal.
  const q = onlyRead ? text.replace(NO_GUESS, ' ') : text;
  const ext = EXT.exec(q);
  const order = ORDER.exec(q);
  const unsupported = UNSUPPORTED_ORDER.test(q);
  if ((!ext && !order && !unsupported && !DOC.test(q)) || IGNORE.test(q) || COUNT.test(q) || nativeDocumentOptOut(query) ||
    nativeDeclinedDocumentRound(query) !== undefined) return undefined;
  if (unsupported && rounds.some((r: NativeContextRound): boolean =>
    r.question.files?.some((f: NativeAttachment): boolean => !f.isImage) === true)) {
    return { round: 0, ordinal: 0, ambiguous: true };
  }
  const turn = ROUND.exec(q);
  const first = FIRST.test(q);
  const round = turn ? nativeRecallNumber(turn[1] || turn[2]) : 0;
  const number = order ? nativeRecallNumber(order[1] || order[2]) : first ? 1 : 0;
  if (!turn && !order && !first && !ext) return undefined;
  if (!turn && !first && currentFiles.some((f: NativeAttachment): boolean => !f.isImage)) return undefined;
  // Never interpret a reverse or coordinated ordinal as one forward ordinal.
  if (order && (/倒数第|从后往前|从末尾/.test(q) ||
    ORDER.test(q.replace(ORDER, '')))) return { round: 0, ordinal: 0, ambiguous: true };
  if ((turn && ROUND.test(q.replace(ROUND, ''))) || (ext && EXT.test(q.replace(EXT, '')))) return undefined;

  const matches: NativeDocumentRequest[] = [];
  const named: NativeDocumentRequest[] = [];
  let ordinal = 0;
  for (const row of rounds) {
    const docs = (row.question.files ?? []).filter((file: NativeAttachment): boolean =>
      !file.isImage && !/^(?:audio|video)\//i.test(file.mimeType));
    for (const file of docs) {
      ordinal++;
      const name = file.name.trim().toLowerCase();
      const dot = name.lastIndexOf('.');
      if (ext && (dot < 0 || name.slice(dot + 1) !== ext[1])) continue;
      const hit: NativeDocumentRequest = { file, round: row.roundNumber, ordinal };
      matches.push(hit);
      if (ext && dot > 0 && refersToDocument(q, name, ext[1], docs.length === 1 ? row.question.content : '')) {
        named.push(hit);
      }
    }
  }
  const explicitName = !!ext && (q.charAt(ext.index - 1) === '.' ||
    /[「“《"][^」”》"]{1,64}[」”》"]\s*(?:那份|的|图片和|图片与|图片及)?\s*$/.test(q.slice(0, ext.index)));
  if (!turn && !order && !first && !named.length &&
    (!explicitName || !/之前|历史|回看|查阅|再看|原文|记得|之前上传|previous|recall/.test(q))) return undefined;
  const preferred = named.length || explicitName ? named : matches;
  const pool = turn ? preferred.filter((item: NativeDocumentRequest): boolean => item.round === round) : preferred;
  const missing: NativeDocumentRequest = { round, ordinal: number };
  const selected = order || first ? pool[number - 1] : pool.length === 1 ? pool[0] : undefined;
  if (selected) {
    if ((order || onlyRead) && !nativeDocumentComparison(query)) selected.singleDocument = true;
    return selected;
  }
  missing.ambiguous = !order && !first && pool.length > 1;
  return missing;
}
