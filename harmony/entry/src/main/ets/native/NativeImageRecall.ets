/**
 * Local bilingual photo lookup. Never send names, retrieval hints or candidates to a ranking service.
 * Ordinals are assigned before exclusions so disabling image #2 cannot turn #3 into #2.
 */
export interface NativePhotoIndex {
  key: string;
  round: number;
  ordinal: number;
  slot: number;
  alias: string;
  caption: string;
  description: string;
  name: string;
  external: boolean;
}

export interface NativePhotoMatch {
  keys: string[];
  ambiguous: boolean;
  focused: boolean;
  declined: boolean;
}

const IMAGE = /图片|图像|照片|相片|截图|插图|原图|立绘|头像|画面|图[里上中]|(?:张|幅|的|哪些|几|所有|发过|看过|对比|比较)图|[这那上前两三四五六七八九\d]一?[张幅]|第\s*[零〇一二两三四五六七八九十百千\d]+\s*[张幅]|\b(?:image|photo|picture|pic|screenshot|photograph)s?\b|\.(?:jpe?g|webp|png|gif|heic|avif)\b/i;
const VISUAL = /(?:耳饰|发色|发型|头发|瞳色|眼睛|眼镜|衣服|衣着|穿着|服装|裙子|外貌|长相|长什么样).{0,16}(?:什么|怎么|哪种|几[个种]|[?？吗])|(?:之前|上次|记得|那位).{0,24}(?:穿|[银白黑棕金红紫蓝粉长短]发)|what .{0,32}(?:wearing|look like)|what colou?r/i;
const MEMORY = /记得|记不记得|回忆|记忆里|(?:之前|以前|上次|先前|刚才).{0,8}(?:发|传|给|看)|\b(?:remember|recall|sent|uploaded)\b/i;
const DECLINE = /(?:不要|别|无需|不用|请勿|禁止|不需要)(?:再|继续|重新)?(?:查看|看|回看|调取|检索|引用|使用|用|读取|回忆|回顾|找|附带|附上|加载|发送|上传|传送|带上|调用|访问|查阅)[^，。！？\n]{0,32}(?:图|照片|相片|附件)|(?:图片|照片|相片|附件)[^，。！？\n]{0,16}(?:不要|别|请勿|禁止)(?:再)?(?:用|使用|查看|发送|上传|附带)|\b(?:do not|don't|never) (?:use|refer to|include|look at|retrieve|send|upload|attach|load|view) .{0,32}(?:image|photo|picture|pic|screenshot|attachment)s?\b/i;
const NEW_ONLY = /(?:生成|画|绘制|制作)(?:一张|一幅|一个)?新?(?:图|照片)|\b(?:generate|draw|create) (?:an? |new ){0,2}(?:image|photo|picture)\b|(?:请|只|仅)(?:只|仅|需|用|要|直接){0,3}(?:回复?|回答|说)\s*["“]?收到|\b(?:only|just) (?:say|reply) ["']?received\b/i;
const ROUND = /第\s*([零〇一二两三四五六七八九十百千\d]{1,9})\s*(?:轮|回合)|\b(?:round|turn)\s*#?\s*(\d{1,9})\b|\b(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|\d{1,9}(?:st|nd|rd|th))\s+(?:round|turn)\b/i;
const ORDER = /第\s*([零〇一二两三四五六七八九十百千\d]{1,9})\s*(?:张|幅|个图)|\b(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|\d{1,9}(?:st|nd|rd|th))\s+(?:image|photo|picture|pic|screenshot)|\b(?:image|photo|picture|pic|screenshot)\s*#?\s*(\d{1,9})\b/i;
const RECENT = /上一?[张幅]|前一[张幅]|(?:最近|最新|最后|刚才|刚刚)(?:发(?:来|过)?|上传)?的?(?:(?:那|一)?[张幅]|图|照片|相片|截图)|最后一[张幅]|\b(?:last|previous|latest|most recent)\s+(?:image|photo|picture|pic|screenshot)/i;
const EARLY = /(?:最早|最初|最开始)(?:发过?)?的?(?:(?:那|一)?[张幅]|图|照片|相片|截图)/;
const COMPARE = /对比|比较|区别|不同|差别|分别|异同|\b(?:compare|contrast|differences?|versus|vs)\b/i;
const PREVIOUS = /之前|以前|先前|上次|刚才|老图|旧图|那张|和.{1,15}(?:图|照)|\b(?:prior|previous|earlier|old|before)\b/i;
const GENERIC = /收到|好的|明白|谢谢|回复|回答|告诉|之前|以前|前面|刚才|刚刚|先前|记得|记不记得|记住|回忆|记忆|曾经|发给|发过|发来|发送|上传|传过|图片|图像|照片|相片|截图|原图|画面|图|内容|文字|数字|号码|编号|写着|写|显示|描述|识别|读出|说说|叫做|叫|名字|对比|比较|分别|区别|不同|差别|一下|什么|怎么|哪些|多少|哪个|上面|里面|上边|留着|身穿|穿着|[请只仅你我要再帮给的是了啊呢吗呀吧都在有和那这张幅中里它个把下看哪还回]/g;
const STOP = new Set<string>('the this that these those image images photo photos picture pictures screenshot screenshots please just only reply answer received remember recall before earlier previously sent uploaded again can could would will you your what where who which how tell read describe show from with for and are was were does did have has had there its about text number numbers code written compare difference differences between named called wearing his her their find'.split(' '));

export function nativeRecallNumber(raw: string): number {
  if (!raw) return 0;
  const en = ['zero', 'first', 'second', 'third', 'fourth', 'fifth', 'sixth', 'seventh', 'eighth', 'ninth', 'tenth'];
  if (en.includes(raw)) return en.indexOf(raw);
  const count = ['zero', 'one', 'two', 'three', 'four', 'five'];
  if (count.includes(raw)) return count.indexOf(raw);
  if (/^\d/.test(raw)) return Number.parseInt(raw, 10);
  let n = 0;
  let d = 0;
  for (let i = 0; i < raw.length; i++) {
    const c = raw[i];
    const unit = c === '十' ? 10 : c === '百' ? 100 : c === '千' ? 1000 : 0;
    if (unit > 0) {
      n += (d || 1) * unit;
      d = 0;
    } else {
      d = d * 10 + Math.max(0, '零一二三四五六七八九'.indexOf(c === '两' ? '二' : c));
    }
  }
  return n + d;
}

function matchedNumber(match: RegExpExecArray): number {
  return nativeRecallNumber(match[1] || match[2] || match[3]);
}

function photoTerms(query: string): string[] {
  const clean = visualText(query).replace(GENERIC, ' ');
  const result = new Set<string>();
  for (const word of clean.match(/[\u3400-\u9fff]+|[a-z0-9]+/g) ?? []) {
    if (/^[\u3400-\u9fff]/.test(word)) {
      for (let i = 0; i + 1 < word.length && result.size < 48; i++) result.add(word.slice(i, i + 2));
    } else if (word.length >= 3 && word.length <= 64 && !STOP.has(word)) result.add(word);
    if (result.size >= 48) break;
  }
  return Array.from(result);
}

function visualText(text: string): string {
  return text.toLowerCase().replace(/([白黑金银灰棕褐红橙黄绿青蓝紫粉])色的?/g, '$1')
    .replace(/头发/g, '发').replace(/衣服/g, '衣').replace(/(?:连衣|长|短)?裙子?/g, '裙')
    .replace(/([长短])([白黑金银灰棕褐红橙黄绿青蓝紫粉])发/g, '$2$1发');
}

function containsLabel(text: string, label: string): boolean {
  let index = text.indexOf(label);
  while (index >= 0 && label.length > 0) {
    const before = text.charAt(index - 1);
    const after = text.charAt(index + label.length);
    if (!(/[a-z0-9]/.test(before) && /^[a-z0-9]/.test(label)) &&
      !(/[a-z0-9]/.test(after) && /[a-z0-9]$/.test(label))) return true;
    index = text.indexOf(label, index + 1);
  }
  return false;
}

export function nativeBatchImageLabels(text: string, count: number): string[] {
  if (count < 2 || count > 32) return [];
  const bounded = text.slice(0, 1536);
  const lead = /(?:分别|依次|按顺序)(?:命名为?|名为|名叫|叫做?|是|取名为?)\s*[:：]?\s*|\b(?:named|called|labelled|labeled) in order\s*[:：]?\s*/i.exec(bounded);
  const names: string[] = [];
  if (lead) {
    const list = bounded.slice(lead.index + lead[0].length).split(/。|\n|，请|, please/)[0];
    const quoted = list.match(/["“‘「『《【][^"”’」』》】\n]{1,64}["”’」』》】]/g);
    const pieces = quoted ? quoted.map((part: string): string => part.slice(1, -1)) : list.split(/\s*(?:、|,|，|和|与|及|以及|\band\b)\s*/i);
    for (const name of pieces) names.push(name.trim());
  } else {
    const slots = /第\s*([零〇一二两三四五六七八九十百千\d]{1,9})\s*[张幅](?:图片|图|照片)?(?:叫做?|是|名为|命名为?)\s*["“「『《【]?([^"”」』》】,，、。\n；;]{1,64})/g;
    let pair = slots.exec(bounded);
    while (pair) {
      const pos = nativeRecallNumber(pair[1]) - 1;
      if (pos < 0 || pos >= count || names[pos]) return [];
      names[pos] = pair[2].trim();
      pair = slots.exec(bounded);
    }
  }
  if (names.length !== count || new Set<string>(names).size !== count) return [];
  for (let i = 0; i < count; i++) if (!names[i] || names[i].length > 64) return [];
  return names;
}

function photoScore(q: string, terms: string[], item: NativePhotoIndex, namesOnly: boolean): number {
  const file = item.name.slice(-256).toLowerCase().split(/[\\/]/).pop() ?? '';
  if (!item.external && file.length > 4 && file.includes('.') && containsLabel(q, file)) return 1000;
  const caption = item.caption.slice(0, 512).toLowerCase();
  const names = [item.alias.trim().toLowerCase()];
  if (!item.external) {
    const label = /(?:命名为?|名叫|名为|叫做?|取名为?|记作|称为|名字是|这(?:张图[片]?|张照片)?是|\b(?:named|called|titled|labelled|labeled)\s+)\s*[:：]?\s*["'“‘「『《【]?([^"'”’」』》】,，。.!！?？:：;；\n]{1,64})/i.exec(caption);
    if (label) names.push(label[1].replace(/的(?:立绘|头像|设定图?|参考图|照片|人物卡|形象|原画|人设图?)$/, ''));
    const quoted = /["“‘「『《【]([^"”’」』》】\n]{1,64})["”’」』》】]/.exec(caption);
    if (quoted) names.push(quoted[1]);
    names.push(caption);
  }
  let best = 0;
  for (const name of names) {
    if (name.length < 2 || name.length > 64 || !containsLabel(q, name)) continue;
    const labelTerms = photoTerms(name);
    if (labelTerms.length > 0 && (!namesOnly || terms.every((t: string): boolean => labelTerms.includes(t)))) {
      best = Math.max(best, 500 + name.length);
    }
  }
  // External notes must be referred to by an explicit alias. Their visual descriptions never leave the source chat.
  if (best > 0 || item.external || namesOnly) return best;
  const stem = file.replace(/\.[^.]+$/, '');
  if (stem.length >= 2 && stem.length <= 64 && /[a-z\u3400-\u9fff]/.test(stem) && containsLabel(q, stem)) return 400 + stem.length;
  let text = visualText(caption + ' ' + item.description.slice(0, 1536));
  text += ' ' + text.replace(/([白黑金银灰棕褐红橙黄绿青蓝紫粉])[长短]发/g, '$1发');
  let matched = 0;
  let number = false;
  for (const term of terms) {
    if (containsLabel(text, term)) {
      matched++;
      if (term.length >= 3 && /\d/.test(term)) number = true;
    }
  }
  if (number) return 200 + matched;
  return matched * 2 >= terms.length && (matched > 1 || terms.length === 1) ? matched : 0;
}

function choosePhoto(q: string, entries: NativePhotoIndex[], comparison: boolean, namesOnly: boolean): NativePhotoMatch {
  const round = ROUND.exec(q);
  const pool = entries.filter((item: NativePhotoIndex): boolean => !item.external && (!round || item.round === matchedNumber(round)));
  const reverse = /倒数第\s*([零〇一二两三四五六七八九十百千\d]{1,9})\s*[张幅]|\b(first|second|third|fourth|fifth|\d+(?:st|nd|rd|th))[ -](?:to[ -])?last\s+(?:image|photo|picture)/i.exec(q);
  const order = ORDER.exec(q) ?? (comparison && !namesOnly ? /\b(first|second|third|fourth|fifth)\b/i.exec(q) : null);
  const single = (item?: NativePhotoIndex): NativePhotoMatch => ({
    keys: item ? [item.key] : [], ambiguous: false, focused: true, declined: false,
  });
  if (reverse) return single(pool[pool.length - matchedNumber(reverse)]);
  if (order) return single(pool.find((item: NativePhotoIndex): boolean =>
    (round ? item.slot : item.ordinal) === matchedNumber(order)));
  if (q.includes('上上张')) return single(pool[pool.length - 2]);
  if (RECENT.test(q)) return single(pool[pool.length - 1]);
  if (EARLY.test(q)) return single(pool[0]);
  if (round && pool.length <= 1) return single(pool[0]);
  const terms = photoTerms(q.replace(ROUND, ' '));
  let score = 0;
  let tied = false;
  let winner: NativePhotoIndex | undefined;
  for (const entry of round ? pool : entries) {
    const value = photoScore(q, terms, entry, namesOnly);
    if (value > score) {
      winner = entry;
      score = value;
      tied = false;
    } else if (value > 0 && value === score) tied = true;
  }
  if (tied) return { keys: [], ambiguous: true, focused: true, declined: false };
  if (winner) return single(winner);
  if (comparison || namesOnly || (terms.length > 0 && !round)) return single();
  if (pool.length > 1) return { keys: [], ambiguous: true, focused: true, declined: false };
  return single(pool[0]);
}

export function nativeHasImageCue(query: string): boolean {
  const text = query.trim().slice(0, 1536);
  return IMAGE.test(text) || VISUAL.test(text);
}

export function nativePhotoRecall(query: string, entries: NativePhotoIndex[], hasUpload: boolean): NativePhotoMatch {
  const q = query.trim().slice(0, 1536).toLowerCase();
  // A refusal anywhere in the original prompt outranks a cue in the bounded search window.
  const decline = DECLINE.test(query);
  const comparing = COMPARE.test(q) || /第.{1,9}[张幅].{0,12}第.{1,9}[张幅]/.test(q);
  const history = MEMORY.test(q) || PREVIOUS.test(q) || comparing || RECENT.test(q) || EARLY.test(q) || ORDER.test(q) || ROUND.test(q);
  const namesOnly = !IMAGE.test(q) && !VISUAL.test(q);
  const none: NativePhotoMatch = { keys: [], ambiguous: false, focused: hasUpload || decline, declined: decline };
  if (decline || NEW_ONLY.test(q) || !q || (hasUpload && !history)) return none;
  if (namesOnly && !MEMORY.test(q) && !comparing && ROUND.exec(q)?.[0] !== q) return none;
  if (/(?:哪些|全部|所有|一共几张)(?:图|照片|相片|截图)|\ball (?:the )?(?:images|photos|pictures)\b/i.test(q)) return none;
  const sep = /和|跟|与|、|以及|\b(?:and|with|against|versus|vs)\b/.exec(q);
  if (comparing && sep) {
    const left = q.slice(0, sep.index);
    let right = q.slice(sep.index + sep[0].length);
    const fresh = /现在发|新发|刚上传|这次发|最新上传|这张|这幅|新图|当前图片|\b(?:this|current|new|just uploaded) (?:image|photo|picture)/i;
    if (hasUpload && fresh.test(left) !== fresh.test(right)) {
      return choosePhoto(fresh.test(left) ? right : left, entries, true, false);
    }
    const shared = ROUND.exec(left);
    if (shared && !ROUND.test(right) && ORDER.test(left) && ORDER.test(right)) right = shared[0] + ' ' + right;
    const a = choosePhoto(left, entries, true, namesOnly);
    const b = choosePhoto(right, entries, true, namesOnly);
    const pair = a.keys.concat(b.keys);
    const ambiguous = a.ambiguous || b.ambiguous || (pair.length === 2 && pair[0] === pair[1]);
    return { keys: !ambiguous && pair.length === 2 ? pair : [], ambiguous, focused: true, declined: false };
  }
  const group = /(最近|最后|最新|刚才|前|最早|这|那|上)\s*([两二三四五六七八九2-9])\s*[张幅]|\b(last|first|previous|latest|most recent)\s+(two|three|four|five|[2-9])\s+(?:images|photos|pictures)/i.exec(q);
  if (group) {
    const n = nativeRecallNumber(group[2] || group[4]);
    const round = ROUND.exec(q);
    const local = entries.filter((entry: NativePhotoIndex): boolean => !entry.external && (!round || entry.round === matchedNumber(round)));
    const result = ['前', '最早', 'first'].includes(group[1] || group[3]) ? local.slice(0, n) : local.slice(-n);
    return { keys: result.length === n ? result.slice(0, 3).map((entry: NativePhotoIndex): string => entry.key) : [],
      ambiguous: false, focused: true, declined: false };
  }
  return choosePhoto(q, entries, false, namesOnly);
}
