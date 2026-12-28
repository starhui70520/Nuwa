/**
 * 模块职责：HarmonyOS 聊天多模态附件全生命周期管理器（`NativeChatAttachments`），涵盖系统文档选择器/拖拽/剪贴板导入、魔数与分辨率安全嗅探、AVIF 软件首帧预览回退、EXIF 方向校正与大图转码、本地内联文本/DOCX/Gemini 二进制提取以及限流并发 Files API 上传。
 * 调用链与依赖：
 * - 上游：由 `pages/NativeChat.ets`、`NativeChatBackup.ets`、`NativeCharacterVision.ets` 及历史归档压缩流程调用；
 * - 下游：依赖 `@kit.CoreFileKit`（`fileIo`、`fileUri`、`picker`）、`@kit.ImageKit`、`@kit.NetworkKit`、`@kit.ArkData`（`uniformTypeDescriptor`）、`./NativeAvifPreview`、`./NativeBackupFiles`、`./NativeBackupZip`、`./NativeAnthropicApi` 与 `./NativeFeedbackService`。
 * 核心约束：
 * 1. 容量与并发硬边界：单会话附件上限 `50` 个（`NATIVE_ATTACHMENT_MAX_COUNT`）；图片与版式文档最大 `64 MiB`，普通 `user_data` 文件 `32 MiB`，RankAI 渠道文件 `50 MiB` 且视觉图片重编码后 `<= 20 MiB`；内联纯文本上限 `200 KiB`（含 NUL 字节即拒），Gemini 内联 PDF/音视频上限 `18 MiB`；
 * 2. 内存峰值隔离：所有上传前图片解码/旋转/缩放（长边 `<= 4096px`、总像素 `<= 32MP`）通过模块级单槽 `imageConversionQueue` 严格串行化，网络上传通过最大并发 `3`（`MAX_ACTIVE_UPLOADS`）的工作队列限流，且同目标配置的同附件并发 `upload()` 自动复用在途 Promise；
 * 3. 原子拷贝与并发篡改检测：`copyOriginal` 先写 `.tmp` 并 `fsync` 再 `rename`，拷贝完约定大小后额外试读 1 字节确认源文件在复制期间未发生追加变化；临时 `.tmp`/`.upload` 文件超 10 分钟由 `pruneStaleTemps` 回收。
 */
import { resolveNativeAnthropicEndpoint, resolveNativeAnthropicMode, setOfficialAnthropicHeaders } from './NativeAnthropicApi';
import { common } from '@kit.AbilityKit';
import { uniformTypeDescriptor } from '@kit.ArkData';
import { url, util } from '@kit.ArkTS';
import { zlib } from '@kit.BasicServicesKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { http } from '@kit.NetworkKit';
import { existingNativeAvifPreview, NATIVE_AVIF_PREVIEW_SUFFIX, writeNativeAvifPreview } from './NativeAvifPreview';
import { ensureBackupSpace, withBackupInput } from './NativeBackupFiles';
import type { NativeChatConfig } from './NativeChatClient';
import { boundedNativeExcerpt } from './NativeDocumentExcerpt';
import {
  decodeNativePlainTextStrict,
  detectNativeUtf16WithoutBom,
  hasNativeBinaryMagic,
  isNativePlainTextUploadCandidate,
  MAX_NATIVE_PLAIN_TEXT_NORMALIZE_BYTES,
  normalizeNativePlainTextForUpload,
} from './NativePlainTextCodec';
import { extractDocxPlainTextFromZipResult, NativeBackupZipInput } from './NativeBackupZip';
import type { NativeClipboardAttachments } from './NativeAttachmentClipboard';
import { recordNativeFeedbackLog } from './NativeFeedbackService';
import { ensureNativeDirectory } from './NativeFileSystem';

/** 聊天消息或草稿中持有的单个本地/远端附件元数据实体。 */
export interface NativeAttachment {
  id: string;
  name: string;
  size: number;
  isImage: boolean;
  mimeType: string;
  purpose: string | null;
  createdAt: number;
  serverId: string | null;
  serverBinding?: string;
  archiveId?: string;
  nativeAvifPreview?: boolean;
  excludeFromMemory?: boolean;
  local: boolean;
}

/** 服务端返回的用户历史上传文件数量或存储容量超限配额信息。 */
export interface NativeAttachmentQuota {
  kind: 'count' | 'storage';
  limit: string;
}

type NativeAttachmentValidationKind = 'format' | 'size' | 'vision' | 'count' | 'unreadable';

/** 附件导入或上传前本地静态校验失败的结构化异常（格式不支持、体积超限、视觉超限、数量超限或文件不可读）。 */
export class NativeAttachmentValidationError extends Error {
  readonly kind: NativeAttachmentValidationKind;
  readonly limit: number;

  constructor(kind: NativeAttachmentValidationKind, limit: number = 0) {
    super(limit > 0 ? `${kind}: ${limit}` : kind);
    this.kind = kind;
    this.limit = limit;
  }
}

/** Files API 网络上传阶段失败的结构化异常（携带是否可重试、HTTP 状态码、内容拒收、配额耗尽与端点不支持标记）。 */
export class NativeAttachmentUploadError extends Error {
  readonly retryable: boolean;
  readonly status?: number;
  readonly contentRejected: boolean;
  readonly quota?: NativeAttachmentQuota;
  readonly filesEndpointUnsupported: boolean;

  constructor(detail: string, retryable: boolean, status?: number, contentRejected: boolean = false,
    quota?: NativeAttachmentQuota, filesEndpointUnsupported: boolean = false) {
    super(detail);
    this.retryable = retryable;
    this.status = status;
    this.contentRejected = contentRejected;
    this.quota = quota;
    this.filesEndpointUnsupported = filesEndpointUnsupported;
  }
}

function attachmentQuota(result: string): NativeAttachmentQuota | undefined {
  const message = result.slice(0, 8192);
  const count = /User file count limit exceeded.*?limit (\d+)/i.exec(message);
  if (count) return { kind: 'count', limit: count[1] };
  const storage = /User storage quota exceeded.*?limit (\d+(?:\.\d+)?) GB/i.exec(message);
  return storage ? { kind: 'storage', limit: storage[1] } : undefined;
}

function rejectedAttachmentContents(result: string): boolean {
  const message = result.slice(0, 8192);
  return /unsupported_file_type|unsupported file format|You have uploaded an (unsupported|invalid) (file|image)|The image is too large to process|password-protected|Failed to recognize the file|empty_file|uploaded file is empty|invalid_file_type|unsupported_media_type/i.test(message);
}

interface UploadErrorDetail {
  message?: string;
}

interface UploadErrorPayload {
  error?: UploadErrorDetail;
  message?: string;
}

function extractUploadErrorMessage(raw: string): string {
  const trimmed = raw.trim();
  if (!trimmed) return '';
  try {
    const parsed = JSON.parse(trimmed) as UploadErrorPayload;
    const candidate = parsed?.error?.message ?? parsed?.message ?? '';
    if (typeof candidate === 'string' && candidate.trim()) {
      return candidate.replace(/[\r\n\t]+/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 200);
    }
  } catch {
    // Non-JSON response body: keep sanitized plain snippet.
  }
  return trimmed.replace(/[\r\n\t]+/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 200);
}

function formatUploadHttpError(status: number, serverMessage: string, contentRejected: boolean,
  quota?: NativeAttachmentQuota): string {
  if (quota?.kind === 'count') {
    return '上传失败：已上传文件数达到上限（' + quota.limit + ' 个），请清理历史文件后重试';
  }
  if (quota?.kind === 'storage') {
    return '上传失败：已上传文件占用空间达到上限（' + quota.limit + 'GB），请清理历史文件后重试';
  }
  if (contentRejected) {
    return serverMessage ? '上传失败：服务端无法解析该文件（' + serverMessage + '）' : '上传失败：服务端无法解析该文件';
  }
  if (status === 401) return '上传失败：API Key 无效或已过期（HTTP 401）';
  if (status === 402) return '上传失败：账户余额不足（HTTP 402）';
  if (status === 413) {
    return serverMessage ? '上传失败：文件体积超过服务端限制（HTTP 413）：' + serverMessage :
      '上传失败：文件体积超过服务端限制（HTTP 413）';
  }
  if (status === 429) return '上传失败：请求过于频繁（HTTP 429），请稍后再试';
  if (status >= 500) return '上传失败：服务器繁忙（HTTP ' + status.toString() + '），请稍后再试';
  return serverMessage ? '上传失败（HTTP ' + status.toString() + '）：' + serverMessage :
    '上传失败（HTTP ' + status.toString() + '）';
}

interface UploadFile {
  localPath: string;
  mimeType: string;
  name: string;
  temporary: boolean;
}

interface UploadData {
  id?: string;
}

interface AttachmentTransfer {
  config: NativeChatConfig;
  canceled: boolean;
  request?: http.HttpRequest;
  result?: Promise<string>;
}

interface AttachmentJob {
  run: () => Promise<string>;
  resolve: (serverId: string) => void;
  reject: (error: Error) => void;
}

const DIRECTORY = 'nuwa-attachments';

export const NATIVE_ATTACHMENT_MAX_COUNT = 50;
const MAX_BYTES = 64 * 1024 * 1024;
const RANKAI_FILE_BYTES = 50 * 1024 * 1024;
const VISION_IMAGE_BYTES = 20 * 1024 * 1024;
const IO_CHUNK = 256 * 1024;
const MAX_ACTIVE_UPLOADS = 3;
// The decoded RGBA surface can use four bytes per pixel. Convert one image at a time.
const MAX_UPLOAD_DECODE_PIXELS = 32 * 1024 * 1024;
export const MAX_UPLOAD_DECODE_SIDE = 65536;
const MAX_IMAGE_UPLOAD_DIMENSION = 4096;
const API_SUPPORTED_UPLOAD_IMAGE_MIMES = ['image/jpeg', 'image/png', 'image/gif', 'image/webp'];
const EXIF_ORIENTATIONS = [
  'top-left', 'top-right', 'bottom-right', 'bottom-left', 'left-top', 'right-top', 'right-bottom', 'left-bottom',
];
const EXIF_ROTATIONS = [0, 0, 0, 180, 0, 270, 90, 90, 270];
const MAX_PREVIEW_SIDE = 8192;
const MAX_PREVIEW_PIXELS = 16 * 1024 * 1024;
const NATIVE_PREVIEW_MIMES = ['image/bmp', 'image/tiff', 'image/avif'];
const ARCHIVE_PREVIEW_MIMES = ['image/png', 'image/jpeg', 'image/gif', 'image/webp', ...NATIVE_PREVIEW_MIMES];
const BINARY_MIME = 'application/octet-stream';
const FILE_TYPES: Set<string> = new Set<string>([
  'wxml wxss wxs axml acss sjs swan ttml ttss qml qss pdf png jpg jpeg svg svgz bmp gif webp ico xbm dib',
  'pjp tif pjpeg avif apng tiff jfif txt md csv tsv html json log dot go h c cpp cxx cc cs java js css jsp',
  'php py py3 asp yaml yml ini conf ts tsx doc docx ppt pptx xls xlsx abap asc ash ampl mod g4 apib apl',
  'dyalog asax ascx ashx asmx aspx axd dats hats sats as adb ada ads agda als apacheconf vhost cls',
  'applescript scpt arc ino asciidoc adoc aj asm a51 inc nasm aug ahk ahkl au3 awk auk gawk mawk nawk bat',
  'cmd befunge bison bb decls bmx bsv boo b bf brs bro cats idc w cake cshtml csx c++ cp h++ hh hpp hxx inl',
  'ipp tcc tpp c-objdump chs clp cmake in cob cbl ccp cobol cpy capnp mss ceylon chpl ch ck cirru clw icl',
  'dcl click clj boot cl2 cljc cljs hl cljscm cljx hic coffee _coffee cjsx cjs cts mjs mts cson iced cfm',
  'cfml cfc lisp asd cl l lsp ny podsl sexp cps coq v cppobjdump c++-objdump c++objdump cpp-objdump',
  'cxx-objdump creole cr feature cu cuh cy pyx pxd pxi d di d-objdump com dm zone arpa darcspatch dpatch',
  'dart diff patch dockerfile djs dylan dyl intr lid E ecl eclxml sch brd epj e ex exs elm el emacs desktop',
  'em emberscript erl es escript hrl xrl yrl fs fsi fsx fx flux f90 f f03 f08 f77 f95 for fpp factor fy',
  'fancypack fan fth 4th forth fr frt ftl g gco gcode gms gap gd gi tst s ms glsl fp frag frg fsh fshader',
  'geo geom glslv gshader shader vert vrx vsh vshader gml kid ebuild eclass po pot glf gp gnu gnuplot plot',
  'plt golo gs gst gsx vark grace gradle gf graphql gv man 1in 1m 1x 3in 3m 3qt 3x me n rno roff groovy grt',
  'gtpl gvy gsp hcl tf hlsl fxh hlsli htm st xht xhtml mustache jinja eex erb deface phtml http haml',
  'handlebars hbs hb hs hsc hx hxsl hy pro dlm ipf cfg prefs properties irclog weechatlog idr lidr ni i7x',
  'iss io ik thy ijs flex jflex geojson lock topojson json5 jsonld jq jsx jade j _js bones es6 jake jsb',
  'jscad jsfl jsm jss njs pac ssjs sublime-build sublime-commands sublime-completions sublime-keymap',
  'sublime-macro sublime-menu sublime-mousemap sublime-project sublime-settings sublime-theme',
  'sublime-workspace sublime_metrics sublime_session xsjs xsjslib jl ipynb krl kicad_pcb kit kt ktm kts lfe',
  'll lol lsl lslp lvproj lasso las lasso8 lasso9 ldml latte lean hlean less lex ly ily m ld lds liquid',
  'lagda litcoffee lhs ls _ls xm x xi lgt logtalk lookml lua fcgi nse pd_lua rbxs wlua mumps m4 mcfunction',
  'mcr mtml muf mak mk mkfile mako mao markdown mkd mkdn mkdown ron mask mathematica cdf ma map mt nb nbp',
  'wl wlt matlab maxpat maxhelp maxproj mxt pat mediawiki wiki moo metal minid druby duby mir mirah mo mms',
  'mmk monkey moon myt ncl nl nsi nsh axs axi nlogo nginxconf nim nimrod ninja nit nix nu numpy numpyw',
  'numsc ml eliom eliomi ml4 mli mll mly objdump mm sj omgrofl opa opal opencl p scad org ox oxh oxo',
  'oxygene oz pwn aw ctp php3 php4 php5 php6 php7 php8 phps phpt pls pck pkb pks plb plsql sql pov pan psc',
  'parrot pasm pir pas dfm dpr lpr pp pl al cgi perl ph plx pm pod psgi t 6pl 6pm nqp p6 p6l p6m pl6 pm6',
  'pkl pig pike pmod pogo pony ps eps ps1 psd1 psm1 pde prolog yap spin proto pub pd pb pbi purs bzl gyp',
  'lmi pyde pyi pyp pyt pyw rpy tac wsgi xpy pytb qbs pri r rd rsx raml rdoc rbbas rbfrm rbmnu rbres rbtbar',
  'rbuistate rhtml rmd rkt rktd rktl scrbl rl raw reb r2 r3 rebol red reds cw rs rsh robot rg rb builder',
  'gemspec god irbrc jbuilder mspec pluginspec podspec rabl rake rbuild rbw rbx ru ruby thor watchr sas',
  'scss smt2 smt sparql rq sqf hqf cql ddl prc tab udf viw db2 ston sage sagews sls sass scala sbt sc scaml',
  'scm sld sps ss sci sce self sh bash bats command ksh tmux tool zsh sh-session shen sl slim smali tpl sp',
  'sma nut stan ML fun sig sml do ado doh ihlp mata matah sthlp styl scd swift sv svh vh toml txl tcl adp',
  'tm tcsh csh tex aux bbx bib cbx dtx ins lbx ltx mkii mkiv mkvi sty toc tea no textile thrift tu ttl twig',
  'upc anim asset meta prefab unity uno uc ur urs vcl vhdl vhd vhf vhi vho vhs vht vhw vala vapi veo vim vb',
  'bas frm frx vba vbhtml vbs volt vue owl webidl x10 xc xml ant ccxml clixml cproject csl csproj ct dita',
  'ditamap ditaval config dotsettings filters fsproj fxml glade grxml iml ivy jelly jsproj kml launch',
  'mdpolicy mxml nproj nuspec odd osm plist props ps1xml psc1 pt rdf rss scxml srdf storyboard stTheme',
  'sublime-snippet targets tmCommand tml tmLanguage tmPreferences tmSnippet tmTheme ui urdf ux vbproj',
  'vcxproj vssettings vxml wsdl wsf wxi wxl x3d xacro xaml xib xlf xliff xmi dist xproj xsd xul zcml',
  'xsp-config metadata xpl xproc xquery xq xql xqm xqy xs xslt xsl xojo_code xojo_menu xojo_report',
  'xojo_script xojo_toolbar xojo_window xtend reek rviz sublime-syntax syntax yang y yacc yy zep zimpl zmpl',
  'zpl ec eh edn fish mu nc ooc rst rest wisp prg prw gitignore gitkeep gitmodules example avifs blp bufr',
  'bw cur dcx dds emf fit fits flc fli ftc ftu gbr grib h5 hdf hif icb icns iim im j2c j2k jp2 jpc jpe jpf',
  'jpx mpeg mpg msp pbm pcd pcx pfm pgm pnm ppm psd pxr qoi ras rgb rgba sgi tga vda vst wmf xpm epub mobi',
].join(' ').split(' '));
const LAYOUT_TYPES: Set<string> = new Set<string>(['pdf', 'doc', 'docx', 'ppt', 'pptx']);
export const MAX_NATIVE_INLINE_TEXT_BYTES: number = 200 * 1024;
const INLINE_TEXT_EXTS: Set<string> = new Set<string>([
  'txt', 'md', 'markdown', 'csv', 'tsv', 'json', 'jsonl', 'yaml', 'yml', 'xml', 'html', 'htm',
  'css', 'scss', 'less', 'js', 'mjs', 'cjs', 'jsx', 'ts', 'tsx', 'py', 'java', 'kt', 'kts',
  'swift', 'c', 'h', 'cc', 'cpp', 'hpp', 'cs', 'go', 'rs', 'rb', 'php', 'sh', 'bash', 'zsh',
  'sql', 'ini', 'conf', 'cfg', 'env', 'log', 'toml', 'tex', 'vue', 'svelte', 'dart', 'ets',
  'gradle', 'properties', 'r', 'lua', 'pl', 'scala', 'groovy',
]);

/** 判断附件文件名与体积是否满足纯文本内联注入条件（`<= 200 KiB` 且扩展名在代码/文档白名单内）。 */
export function canInlineNativeTextFile(name: string, size: number): boolean {
  return size > 0 && size <= MAX_NATIVE_INLINE_TEXT_BYTES && INLINE_TEXT_EXTS.has(extension(name));
}

/** 附件文本提取结果；`complete` 仅在原件全文都在读取预算内且未被截断时为 true。 */
export interface NativeDocumentTextReadResult {
  text: string | null;
  complete: boolean;
  contentVersion?: string;
}

/** 标准 Anthropic 兼容代理图片/PDF Base64 内联的请求总字节上限。 */
export const MAX_NATIVE_ANTHROPIC_INLINE_BYTES: number = 18 * 1024 * 1024;
/** 单次请求的内联总预算，和单个文本附件的读取上限分开。 */
export const NATIVE_INLINE_TEXT_BUDGET_BYTES = 1_500_000;
export const NATIVE_INLINE_IMAGE_BUDGET = 16;
export const NATIVE_GEMINI_BINARY_BUDGET_BYTES = 24 * 1024 * 1024;

/**
 * 从随机访问字节源提取附件文本并返回完整性标记：
 * 支持 `<= 12 MiB` 的 `.docx` XML 提取以及普通文本文件的整文件读取/首尾窗口拼接截断（遇到二进制 NUL 字节立即返回 `null`）。
 */
export async function readNativeDocumentTextResult(input: NativeBackupZipInput, item: NativeAttachment,
  maxChars: number = 6_000): Promise<NativeDocumentTextReadResult> {
  const empty: NativeDocumentTextReadResult = { text: null, complete: false };
  const size = input.size;
  if (item.excludeFromMemory || item.isImage || size <= 0 || (item.size > 0 && size !== item.size) ||
    !Number.isSafeInteger(maxChars) || maxChars <= 0) return empty;
  if (extension(item.name) === 'docx') {
    if (size > 12 * 1024 * 1024) return empty;
    const extracted = await extractDocxPlainTextFromZipResult(await input.read(0, size), maxChars);
    return { text: extracted.text, complete: extracted.complete && !!extracted.text };
  }
  const cap = Math.min(MAX_NATIVE_INLINE_TEXT_BYTES, Math.max(4_096, maxChars * 4));
  if (size > cap && !canInlineNativeTextFile(item.name, Math.min(size, MAX_NATIVE_INLINE_TEXT_BYTES))) return empty;
  const split = size > cap;
  const headSize = split ? Math.floor(cap * 0.6) : size;
  const headBytes = await input.read(0, headSize);
  if (headBytes.length !== headSize || hasNativeBinaryMagic(headBytes)) return empty;
  if (!split) {
    const decoded = decodeNativePlainTextStrict(headBytes, true);
    if (!decoded) return empty;
    const trimmed = decoded.trim();
    const text = boundedNativeExcerpt(trimmed, maxChars);
    return { text: text || null, complete: !!text && trimmed.length <= Math.floor(maxChars) };
  }
  const tailSize = cap - headSize;
  const tailBytes = await input.read(size - tailSize, tailSize);
  if (tailBytes.length !== tailSize) return empty;
  const hasUtf16Bom = headBytes.length >= 2 &&
    ((headBytes[0] === 0xff && headBytes[1] === 0xfe) || (headBytes[0] === 0xfe && headBytes[1] === 0xff));
  const utf16Enc = hasUtf16Bom
    ? (headBytes[0] === 0xff ? 'utf-16le' : 'utf-16be')
    : (size % 2 === 0 ? detectNativeUtf16WithoutBom(headBytes) : null);
  let head = '';
  let tail = '';
  if (utf16Enc) {
    const headStart = hasUtf16Bom ? 2 : 0;
    const headEnd = headBytes.length - ((headBytes.length - headStart) % 2);
    const tailStart = tailBytes.length % 2;
    try {
      const dec = util.TextDecoder.create(utf16Enc, { ignoreBOM: true });
      head = dec.decodeToString(headBytes.subarray(headStart, headEnd)).replace(/\uFFFD+$/, '');
      tail = dec.decodeToString(tailBytes.subarray(tailStart)).replace(/^\uFFFD+/, '');
    } catch {
      return empty;
    }
  } else {
    if (headBytes.includes(0) || tailBytes.includes(0)) return empty;
    let validEnd = headBytes.length;
    let back = 0;
    while (validEnd > 0 && back < 4 && (headBytes[validEnd - 1] & 0xc0) === 0x80) {
      validEnd--;
      back++;
    }
    if (validEnd > 0 && (headBytes[validEnd - 1] & 0x80) !== 0) {
      validEnd--;
    }
    const utf8Strict = validEnd > 0 ? decodeNativePlainTextStrict(headBytes.subarray(0, validEnd), false) : null;
    const enc = utf8Strict !== null ? 'utf-8' : 'gb18030';
    try {
      const dec = util.TextDecoder.create(enc, { ignoreBOM: true });
      head = dec.decodeToString(headBytes).replace(/\uFFFD+$/, '');
      tail = dec.decodeToString(tailBytes).replace(/^\uFFFD+/, '');
    } catch {
      return empty;
    }
  }
  if (!head.trim() && !tail.trim()) return empty;
  const text = boundedNativeExcerpt((head + '\n…[中间部分已省略]…\n' + tail).trim(), maxChars);
  return { text: text || null, complete: false };
}

/**
 * 从随机访问字节源提取附件的受限纯文本摘要（供历史归档记忆压缩使用，返回字符串的兼容入口）。
 */
export async function readNativeDocumentText(input: NativeBackupZipInput, item: NativeAttachment,
  maxChars: number = 6_000): Promise<string | null> {
  return (await readNativeDocumentTextResult(input, item, maxChars)).text;
}

function isOpenAIFilesUnsupportedHttp(status: number, rawBody: string): boolean {
  if (status === 404 || status === 405 || status === 501) {
    return true;
  }
  if (status === 400 || status === 422) {
    return /not implemented|unsupported endpoint|unknown endpoint|no route|invalid url|purpose.*(?:not supported|invalid|unknown)/i.test(rawBody);
  }
  return false;
}

function extension(name: string): string {
  const dot = name.lastIndexOf('.');
  return dot > 0 ? name.slice(dot + 1).toLowerCase() : '';
}

/** 返回应用沙箱 `filesDir/nuwa-attachments` 附件私有存储目录路径。 */
export function chatAttachmentDirectory(context: common.UIAbilityContext): string {
  return context.filesDir + '/' + DIRECTORY;
}

/** 校验附件 `id` 为合法 UUID 并拼接沙箱内物理文件路径。 */
function attachmentPath(context: common.UIAbilityContext, item: NativeAttachment): string {
  if (!/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(item.id)) {
    throw new Error('附件标识无效。');
  }
  return chatAttachmentDirectory(context) + '/' + item.id;
}

/** 读取本地非图片附件的真实字节数（针对旧版元数据 `size === 0` 的历史记录回退执行沙箱内 `stat`）。 */
export async function nativeLocalDocumentSize(context: common.UIAbilityContext, item: NativeAttachment): Promise<number> {
  if (!item.local || item.isImage || item.size !== 0) return item.size;
  try {
    const stat = await fileIo.stat(attachmentPath(context, item));
    return stat.isFile() && Number.isSafeInteger(stat.size) && stat.size > 0 ? stat.size : 0;
  } catch {
    return 0;
  }
}

function beginsWith(data: Uint8Array, prefix: number[]): boolean {
  return prefix.every((byte: number, index: number): boolean => data[index] === byte);
}

function sniffMime(data: Uint8Array): string {
  if (beginsWith(data, [0xff, 0xd8, 0xff])) {
    return 'image/jpeg';
  }
  if (beginsWith(data, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) {
    return 'image/png';
  }
  const header = String.fromCharCode(...Array.from(data));
  if (header.startsWith('GIF87a') || header.startsWith('GIF89a')) {
    return 'image/gif';
  }
  if (header.startsWith('RIFF') && header.slice(8, 12) === 'WEBP') {
    return 'image/webp';
  }
  if (header.startsWith('BM')) {
    return 'image/bmp';
  }
  if (beginsWith(data, [0x49, 0x49, 0x2a, 0]) || beginsWith(data, [0x4d, 0x4d, 0, 0x2a])) {
    return 'image/tiff';
  }
  if (header.slice(4, 8) === 'ftyp' && ['avif', 'avis'].includes(header.slice(8, 12))) {
    return 'image/avif';
  }
  return '';
}

/** 基于文件前 16 字节魔数嗅探真实图片 MIME 类型（覆盖 JPEG/PNG/GIF/WebP/BMP/TIFF/AVIF）。 */
export function attachmentUploadImageMime(header: Uint8Array): string {
  return sniffMime(header.subarray(0, 16));
}

function safeDimensions(width: number, height: number): boolean {
  return width > 0 && height > 0 && width <= MAX_PREVIEW_SIDE && height <= MAX_PREVIEW_SIDE &&
    width * height <= MAX_PREVIEW_PIXELS;
}

function safeJpeg(data: Uint8Array, view: DataView): boolean {
  let offset = 2;
  while (offset + 3 < data.length && data[offset] === 0xff) {
    while (offset < data.length && data[offset] === 0xff) {
      offset++;
    }
    const marker = data[offset++];
    if (marker === 0xda || marker === 0xd9 || offset + 2 > data.length) {
      return false;
    }
    const length = view.getUint16(offset);
    if (length < 2 || offset + length > data.length) {
      return false;
    }
    if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc) {
      return length >= 8 && safeDimensions(view.getUint16(offset + 5), view.getUint16(offset + 3));
    }
    offset += length;
  }
  return false;
}

function safeWebP(data: Uint8Array, view: DataView): boolean {
  if (data.length < 25) {
    return false;
  }
  const type = String.fromCharCode(...Array.from(data.subarray(12, 16)));
  if (type === 'VP8L' && data[20] === 0x2f) {
    const size = view.getUint32(21, true);
    return safeDimensions((size & 0x3fff) + 1, ((size >>> 14) & 0x3fff) + 1);
  }
  if (data.length < 30) {
    return false;
  }
  if (type === 'VP8X') {
    const width = view.getUint16(24, true) + data[26] * 65_536 + 1;
    const height = view.getUint16(27, true) + data[29] * 65_536 + 1;
    return safeDimensions(width, height);
  }
  return type === 'VP8 ' && data[23] === 0x9d && data[24] === 1 && data[25] === 0x2a &&
    safeDimensions(view.getUint16(26, true) & 0x3fff, view.getUint16(28, true) & 0x3fff);
}

/** 解析 JPEG/PNG/GIF/WebP 头部帧尺寸并校验在预览安全阈值（单边 `<= 8192`、总像素 `<= 16MP`）内，返回安全光栅 MIME。 */
export function attachmentRasterMime(data: Uint8Array): string {
  const mime = sniffMime(data.subarray(0, 16));
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  switch (mime) {
    case 'image/jpeg':
      return safeJpeg(data, view) ? mime : '';
    case 'image/png':
      return data.length >= 24 && view.getUint32(12) === 0x49484452 &&
        safeDimensions(view.getUint32(16), view.getUint32(20)) ? mime : '';
    case 'image/gif':
      return data.length >= 10 && safeDimensions(view.getUint16(6, true), view.getUint16(8, true)) ? mime : '';
    case 'image/webp':
      return safeWebP(data, view) ? mime : '';
    default:
      return '';
  }
}

/** 判断给定 MIME 是否属于聊天归档支持缩略图预览的光栅/扩展图像格式。 */
export function isArchiveRasterPreviewMime(mime: string): boolean {
  return ARCHIVE_PREVIEW_MIMES.includes(mime);
}

/**
 * 结合头部字节与系统 `ImageSource` 硬件解码探针判断本地图像文件是否可由系统 `Image` 组件直接安全渲染（针对部分设备仅支持 AVIF 元数据读取却无像素解码器的情况试解 1x1 像素验证）。
 */
export async function fileAttachmentRasterMime(path: string, header: Uint8Array): Promise<string> {
  const raster = attachmentRasterMime(header);
  if (raster) return raster;

  const mime = attachmentUploadImageMime(header);
  if (!NATIVE_PREVIEW_MIMES.includes(mime)) return '';
  let source: image.ImageSource | undefined;
  try {
    // Ask the device decoder for dimensions before showing less common archive formats.
    source = image.createImageSource(path);
    const size = (await source.getImageInfo()).size;
    if (!safeDimensions(size.width, size.height)) return '';
    if (mime === 'image/avif') {
      // Some devices can read AVIF metadata but lack the decoder needed for pixel output.
      const sample = await source.createPixelMap({ desiredSize: { width: 1, height: 1 } });
      await sample.release().catch(() => {});
    }
    return mime;
  } catch {
    return '';
  } finally {
    await source?.release().catch(() => {});
  }
}

async function avifDecodePath(originalPath: string): Promise<string> {
  const existing = existingNativeAvifPreview(originalPath);
  if (existing) return existing;
  try {
    const header = await withBackupInput<Uint8Array>(originalPath, (file: NativeBackupZipInput): Promise<Uint8Array> =>
      file.read(0, Math.min(16, file.size)));
    if (attachmentUploadImageMime(header) !== 'image/avif') return '';
    if (await fileAttachmentRasterMime(originalPath, header)) return originalPath;
    const preview = originalPath + NATIVE_AVIF_PREVIEW_SUFFIX;
    return await writeNativeAvifPreview(originalPath, preview) ? preview : '';
  } catch {
    return '';
  }
}

function extensionMime(ext: string): string {
  switch (ext) {
    case 'apng':
    case 'png': return 'image/png';
    case 'jpg':
    case 'jpeg':
    case 'jfif':
    case 'pjp':
    case 'pjpeg': return 'image/jpeg';
    case 'gif': return 'image/gif';
    case 'webp': return 'image/webp';
    case 'svg':
    case 'svgz': return 'image/svg+xml';
    case 'bmp':
    case 'dib': return 'image/bmp';
    case 'tif':
    case 'tiff': return 'image/tiff';
    case 'avif': return 'image/avif';
    case 'ico': return 'image/x-icon';
    case 'pdf': return 'application/pdf';
    default:
      try {
        const type = uniformTypeDescriptor.getUniformDataTypeByFilenameExtension('.' + ext);
        return uniformTypeDescriptor.getTypeDescriptor(type).mimeTypes[0] ?? BINARY_MIME;
      } catch {
        return BINARY_MIME;
      }
  }
}

/** 根据文件名扩展名推导标准 MIME 类型（内置常见图像/PDF 映射并回退查询系统 UTD 类型库）。 */
export function attachmentMime(name: string): string {
  return extensionMime(extension(name));
}

/** 根据是否为图片及是否为版式文档（PDF/Office）计算 Files API 上传所需的 `purpose` 字段。 */
export function attachmentPurpose(name: string, isImage: boolean): string | null {
  return isImage ? null : (LAYOUT_TYPES.has(extension(name)) ? 'rich_layout_recognition' : 'user_data');
}

/** 判断当前会话配置是否直连 RankAI 官方网关（适用 50MiB 文件与 20MiB 视觉图片专属阈值）。 */
export function usesRankAIFileLimit(config?: NativeChatConfig): boolean {
  if (!config || config.accountToken || config.protocol === 'gemini') return false;
  try {
    const endpoint = url.URL.parseURL(config.baseUrl.trim());
    return endpoint.origin.toLowerCase() === 'https://api.rankai.rankchord.com' &&
      !endpoint.username && !endpoint.password && !endpoint.search && !endpoint.hash;
  } catch {
    return false;
  }
}

/** 计算指定附件在当前渠道配置下允许的最大原始字节数。 */
export function nativeAttachmentByteLimit(name: string, isImage: boolean, config?: NativeChatConfig): number {
  if (isImage) return MAX_BYTES;
  if (usesRankAIFileLimit(config)) return RANKAI_FILE_BYTES;
  return attachmentPurpose(name, false) === 'user_data' ? MAX_BYTES / 2 : MAX_BYTES;
}

/** 校验附件字节大小非空且未超出对应渠道与用途的体积上限，违例时抛出 `NativeAttachmentValidationError`。 */
export function validateNativeAttachmentBytes(name: string, isImage: boolean, size: number, config?: NativeChatConfig): void {
  if (!Number.isSafeInteger(size) || size <= 0) throw new NativeAttachmentValidationError('unreadable');
  const limit = nativeAttachmentByteLimit(name, isImage, config);
  if (size > limit) throw new NativeAttachmentValidationError('size', limit / (1024 * 1024));
}

const MAX_NATIVE_GEMINI_INLINE_BINARY_BYTES = 18 * 1024 * 1024;

/** 判断非图片附件是否支持以 Base64 `inlineData` 直接内联发送至 Gemini（仅限 `<= 18 MiB` 的 PDF、音频与视频）。 */
export function canInlineNativeGeminiBinaryFile(mimeType: string, size: number): boolean {
  if (size <= 0 || size > MAX_NATIVE_GEMINI_INLINE_BINARY_BYTES) {
    return false;
  }
  const lower = mimeType.trim().toLowerCase();
  return lower === 'application/pdf' || lower.startsWith('audio/') || lower.startsWith('video/');
}

/** 判断非图片附件是否为可按 Anthropic 标准 `document` Base64 块内联的 PDF（以 MIME 或扩展名识别）。 */
export function isNativeAnthropicPdfAttachment(name: string, mimeType?: string): boolean {
  return (mimeType ?? '').trim().toLowerCase() === 'application/pdf' || extension(name) === 'pdf';
}

/**
 * 判断附件是否可由标准 Anthropic 兼容代理直接内联：图片与 PDF 走 Base64 内容块，白名单纯文本/代码走内联文本；
 * 单文件体积超过 18 MiB 的二进制或超过 200 KiB 的文本不在此列，需由 Files API 或明确错误处理。
 */
export function canInlineNativeStandardAnthropicFile(name: string, isImage: boolean, mimeType: string,
  size: number): boolean {
  if (!Number.isSafeInteger(size) || size <= 0) return false;
  if (isImage) return size <= MAX_NATIVE_ANTHROPIC_INLINE_BYTES;
  if (isNativeAnthropicPdfAttachment(name, mimeType)) return size <= MAX_NATIVE_ANTHROPIC_INLINE_BYTES;
  return canInlineNativeTextFile(name, size);
}

/** 按 Base64 DataURL 的实际载荷长度计算解码后的原始字节数（用于内联请求总预算计量）。 */
export function nativeDataUrlByteLength(dataUrl: string): number {
  const comma = dataUrl.indexOf(',');
  if (comma < 0) return 0;
  const payload = dataUrl.slice(comma + 1).trim();
  if (!payload) return 0;
  const padding = payload.endsWith('==') ? 2 : payload.endsWith('=') ? 1 : 0;
  const bytes = Math.floor(payload.length * 3 / 4) - padding;
  return bytes > 0 ? bytes : 0;
}

/** 根据当前模型渠道配置推导对应的 Files API 上传端点 URL（强制 HTTPS 且不含查询串或锚点）。 */
export function nativeFilesEndpoint(config: NativeChatConfig): string {
  if (config.accountToken?.trim()) {
    return resolveNativeAnthropicEndpoint(config.baseUrl, 'files', config.accountToken, config.authMode);
  }
  let resolved: url.URL;
  try {
    resolved = url.URL.parseURL(config.baseUrl.trim());
  } catch {
    throw new Error('请输入有效的附件服务地址。');
  }
  if (resolved.protocol !== 'https:' || !resolved.hostname || resolved.username || resolved.password ||
    resolved.hash || resolved.search) {
    throw new Error('附件服务地址必须使用 HTTPS 且不包含凭据、查询或片段。');
  }
  if (config.protocol === 'anthropic') {
    return resolveNativeAnthropicEndpoint(config.baseUrl, 'files', config.accountToken, config.authMode);
  }
  const trimmedPath = resolved.pathname.replace(/\/+$/, '');
  if (config.protocol === 'gemini') {
    const basePath = trimmedPath.replace(/\/(?:anthropic(?:\/v1(?:\/(?:messages|files))?)?|v1)$/i, '');
    resolved.pathname = basePath + '/anthropic/v1/files';
    return resolved.href;
  }
  if (trimmedPath.endsWith('/chat/completions')) {
    resolved.pathname = trimmedPath.slice(0, -'/chat/completions'.length) + '/files';
  } else if (!trimmedPath) {
    resolved.pathname = '/v1/files';
  } else if (!trimmedPath.endsWith('/files')) {
    resolved.pathname = trimmedPath + '/files';
  }
  return resolved.href;
}

function sameDestination(first: NativeChatConfig, second: NativeChatConfig): boolean {
  const account = first.accountToken?.trim() ?? '';
  if (account || second.accountToken?.trim()) {
    return account === (second.accountToken?.trim() ?? '');
  }
  return first.protocol === second.protocol && first.baseUrl.trim() === second.baseUrl.trim() &&
    first.apiKey.trim() === second.apiKey.trim();
}

async function writeChunk(fd: number, bytes: ArrayBuffer): Promise<void> {
  let remaining = bytes;
  while (remaining.byteLength > 0) {
    const written = await fileIo.write(fd, remaining);
    if (written <= 0) {
      throw new Error('附件写入未完成。');
    }
    remaining = remaining.slice(written);
  }
}

async function copyOriginal(source: fileIo.File, destination: string, size: number, header: ArrayBuffer): Promise<void> {
  const tempPath = `${destination}.tmp`;
  const target = await fileIo.open(tempPath,
    fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
  try {
    try {
      await writeChunk(target.fd, header);
      let copied = header.byteLength;
      while (copied < size) {
        const chunk = new ArrayBuffer(Math.min(IO_CHUNK, size - copied));
        const read = await fileIo.read(source.fd, chunk);
        if (read <= 0) {
          throw new Error('附件读取未完成。');
        }
        await writeChunk(target.fd, read === chunk.byteLength ? chunk : chunk.slice(0, read));
        copied += read;
      }
      if (await fileIo.read(source.fd, new ArrayBuffer(1)) !== 0) {
        throw new Error('附件内容在复制期间发生变化，请重新选择。');
      }
      await fileIo.fsync(target.fd);
    } finally {
      await fileIo.close(target);
    }
    await fileIo.rename(tempPath, destination);
  } catch (error) {
    await fileIo.unlink(tempPath).catch(() => {});
    throw error as Error;
  }
}

function rejectCanceled(transfer: AttachmentTransfer): void {
  if (transfer.canceled) {
    throw new Error('附件上传已取消。');
  }
}

let imageConversionQueue: Promise<void> = Promise.resolve();

function queueImageConversion(file: UploadFile, transfer: AttachmentTransfer, removeMetadata: boolean = false): Promise<UploadFile> {
  const conversion = imageConversionQueue.then(async (): Promise<UploadFile> => {
    rejectCanceled(transfer);
    const cached = file.mimeType === 'image/avif' ? existingNativeAvifPreview(file.localPath) : '';
    // Preserve the original. RankAI expands the processed image for vision and
    // has a separate limit from the file picker and regular document uploads.
    const repack = removeMetadata || (usesRankAIFileLimit(transfer.config) && (await fileIo.stat(file.localPath)).size > VISION_IMAGE_BYTES);
    const converted = await convertImage(file, cached || file.localPath, repack);
    if (converted.temporary || cached || file.mimeType !== 'image/avif') return converted;
    rejectCanceled(transfer);
    const preview = file.localPath + NATIVE_AVIF_PREVIEW_SUFFIX;
    if (!await writeNativeAvifPreview(file.localPath, preview)) return file;
    rejectCanceled(transfer);
    return convertImage(file, preview, repack);
  });
  imageConversionQueue = conversion.then((): void => {}, (): void => {});
  return conversion;
}

/** 读取图像源的 EXIF / TIFF 方向标签（返回值 `1..8`，缺省或不支持时回退为 `1`）。 */
export async function uploadOrientation(source: image.ImageSource, mimeType: string): Promise<number> {
  if (mimeType === 'image/tiff') {
    try {
      const metadata = await source.readImageMetadata(['TiffOrientation']);
      const orientation = metadata.tiffMetadata?.orientation ?? 1;
      if (orientation >= 5 && orientation <= 8) {
        // The TIFF codec has already applied the flips, leaving only an axis swap for these tags.
        return orientation % 2 ? 5 : 7;
      }
    } catch {
      // The TIFF metadata reader is available only on newer image runtimes.
    }
    return 1;
  }
  try {
    const tag = await source.getImageProperty(image.PropertyKey.ORIENTATION, { defaultValue: '' });
    const value = tag.trim().toLowerCase();
    const numeric = Number(value);
    if (Number.isInteger(numeric) && numeric >= 1 && numeric <= 8) return numeric;
    const named = EXIF_ORIENTATIONS.indexOf(value) + 1;
    if (named) return named;
  } catch {
    // The older EXIF API has limited codec support.
  }
  return 1;
}

/** 按 EXIF 方向标签对可编辑 `PixelMap` 原地执行镜像翻转与顺时针旋转校正（若解码器已自动交换宽高则跳过防二次旋转）。 */
export async function orientUploadPixels(pixels: image.PixelMap, original: image.Size, orientation: number): Promise<void> {
  const rotation = EXIF_ROTATIONS[orientation] ?? 0;
  if ((rotation === 90 || rotation === 270) && original.width !== original.height) {
    const decoded = (await pixels.getImageInfo()).size;
    if (decoded.width === original.height && decoded.height === original.width) return;
  }
  const horizontal = orientation === 2 || orientation === 5 || orientation === 7;
  const vertical = orientation === 4;
  if (horizontal || vertical) await pixels.flip(horizontal, vertical);
  if (rotation) await pixels.rotate(rotation);
}

async function convertImage(file: UploadFile, sourcePath: string, repack: boolean): Promise<UploadFile> {
  const path = file.localPath + '.' + util.generateRandomUUID(true) + '.upload';
  let source: image.ImageSource | undefined;
  let pixels: image.PixelMap | undefined;
  let packer: image.ImagePacker | undefined;
  try {
    source = image.createImageSource(sourcePath);
    const size = (await source.getImageInfo()).size;
    if (!Number.isSafeInteger(size.width) || !Number.isSafeInteger(size.height) ||
      size.width < 1 || size.height < 1 || Math.max(size.width, size.height) > MAX_UPLOAD_DECODE_SIDE) {
      return file;
    }
    const formatSupported = API_SUPPORTED_UPLOAD_IMAGE_MIMES.includes(file.mimeType);
    const needsResize = size.width > MAX_IMAGE_UPLOAD_DIMENSION || size.height > MAX_IMAGE_UPLOAD_DIMENSION;
    if (formatSupported && !needsResize && !repack) {
      return file;
    }
    const scale = needsResize ? MAX_IMAGE_UPLOAD_DIMENSION / Math.max(size.width, size.height) : 1;
    const targetW = Math.max(1, Math.floor(size.width * scale));
    const targetH = Math.max(1, Math.floor(size.height * scale));
    if (targetW * targetH > MAX_UPLOAD_DECODE_PIXELS) {
      return file;
    }
    const orientation = sourcePath === file.localPath ? await uploadOrientation(source, file.mimeType) : 1;
    const decodingOptions: image.DecodingOptions = needsResize
      ? { editable: orientation > 1, desiredSize: { width: targetW, height: targetH } }
      : { editable: orientation > 1 };
    pixels = await source.createPixelMap(decodingOptions);
    if (orientation > 1) await orientUploadPixels(pixels, { width: targetW, height: targetH }, orientation);
    packer = image.createImagePacker();
    const out = await fileIo.open(path, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      await packer.packToFile(pixels, out.fd, { format: 'image/jpeg', quality: 92 });
    } finally {
      await fileIo.close(out);
    }
    const encodedSize = (await fileIo.stat(path)).size;
    if (!encodedSize || encodedSize > MAX_BYTES) {
      throw new Error('图片转换大小无效。');
    }
    const dot = file.name.lastIndexOf('.');
    return {
      localPath: path, mimeType: 'image/jpeg', name: (dot > 0 ? file.name.slice(0, dot) : file.name) + '.jpg',
      temporary: true,
    };
  } catch {
    await fileIo.unlink(path).catch(() => {});
    return file;
  } finally {
    await pixels?.release().catch(() => {});
    await source?.release().catch(() => {});
    await packer?.release().catch(() => {});
  }
}

/**
 * 聊天附件存储、预览、内联编码与并发上传调度管理器。
 */
export class NativeChatAttachments {
  private readonly transfers: Map<string, AttachmentTransfer> = new Map<string, AttachmentTransfer>();
  private readonly jobs: AttachmentJob[] = [];
  private active = 0;

  /** 拉起系统文档选择器（限制剩余可选数量）并将用户所选文件原子导入应用附件目录。 */
  async pick(context: common.UIAbilityContext, existingCount: number, config?: NativeChatConfig): Promise<NativeAttachment[]> {
    if (existingCount >= NATIVE_ATTACHMENT_MAX_COUNT) {
      throw new NativeAttachmentValidationError('count', NATIVE_ATTACHMENT_MAX_COUNT);
    }
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = NATIVE_ATTACHMENT_MAX_COUNT - existingCount;
    const uris = await new picker.DocumentViewPicker(context).select(options);
    return this.importUris(context, uris, existingCount, config);
  }

  /** 批量将外部文件 URI 列表（如拖拽、系统分享或相机照片）导入为本地附件，任一失败时全量回滚清理已拷贝项。 */
  async importUris(context: common.UIAbilityContext, uris: string[], existingCount: number,
    config?: NativeChatConfig): Promise<NativeAttachment[]> {
    return this.importAttachments(context, uris, [], existingCount, config);
  }

  /** 将系统剪贴板提取出的文件 URI 与内存 `PixelMap` 位图统一导入为本地附件。 */
  async importClipboard(context: common.UIAbilityContext, clipboard: NativeClipboardAttachments,
    existingCount: number, config?: NativeChatConfig): Promise<NativeAttachment[]> {
    return this.importAttachments(context, clipboard.uris, clipboard.pixelMaps, existingCount, config);
  }

  private async importAttachments(context: common.UIAbilityContext, uris: string[], pixelMaps: image.PixelMap[],
    existingCount: number, config?: NativeChatConfig): Promise<NativeAttachment[]> {
    const count = uris.length + pixelMaps.length;
    if (count + existingCount > NATIVE_ATTACHMENT_MAX_COUNT) {
      throw new NativeAttachmentValidationError('count', NATIVE_ATTACHMENT_MAX_COUNT);
    }
    if (count === 0) {
      return [];
    }
    await ensureNativeDirectory(chatAttachmentDirectory(context));
    const attachments: NativeAttachment[] = [];
    try {
      for (const uri of uris) {
        attachments.push(await this.saveSelected(context, uri, config));
      }
      for (const bitmap of pixelMaps) {
        attachments.push(await this.saveClipboardImage(context, bitmap));
      }
      return attachments;
    } catch (error) {
      await Promise.all(attachments.map((item: NativeAttachment): Promise<void> =>
        this.remove(context, item).catch(() => {})));
      throw error as Error;
    }
  }

  private async saveClipboardImage(context: common.UIAbilityContext, bitmap: image.PixelMap): Promise<NativeAttachment> {
    const rawSize = bitmap.getPixelBytesNumber();
    if (!Number.isSafeInteger(rawSize) || rawSize <= 0) {
      throw new Error('无法读取剪贴板图片。');
    }
    const path = context.cacheDir + '/clipboard-' + util.generateRandomUUID(true) + '.png';
    let packer: image.ImagePacker | undefined;
    try {
      packer = image.createImagePacker();
      const staged = await fileIo.open(path, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      try {
        await packer.packToFile(bitmap, staged.fd, { format: 'image/png', quality: 100 });
      } finally {
        await fileIo.close(staged);
      }
      const item = await this.saveSelected(context, path);
      item.name = 'clipboard.png';
      return item;
    } finally {
      await fileIo.unlink(path).catch(() => {});
      await packer?.release().catch(() => {});
    }
  }

  private async saveSelected(context: common.UIAbilityContext, uri: string, config?: NativeChatConfig): Promise<NativeAttachment> {
    const source = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
    try {
      const name = source.name;
      const ext = extension(name);
      if (!FILE_TYPES.has(ext)) {
        throw new NativeAttachmentValidationError('format');
      }
      const stat = await fileIo.stat(source.fd);
      if (!stat.isFile() || stat.size < 0) {
        throw new NativeAttachmentValidationError('unreadable');
      }
      const header = new ArrayBuffer(Math.min(16, stat.size));
      let length = 0;
      if (header.byteLength > 0) {
        length = await fileIo.read(source.fd, header);
      }
      const sniffed = sniffMime(new Uint8Array(header, 0, length));
      const mimeType = sniffed || extensionMime(ext);
      const isImage = mimeType.startsWith('image/');
      const purpose = attachmentPurpose(name, isImage);
      validateNativeAttachmentBytes(name, isImage, stat.size, config);
      const attachment: NativeAttachment = {
        id: util.generateRandomUUID(true), name: name, size: stat.size, isImage: isImage, mimeType: mimeType,
        purpose: purpose, createdAt: Date.now(), serverId: null, local: true,
      };
      const path = attachmentPath(context, attachment);
      try {
        await copyOriginal(source, path, stat.size, header.slice(0, length));
      } catch (error) {
        await fileIo.unlink(path).catch(() => {});
        throw error as Error;
      }
      if (mimeType === 'image/avif' && await avifDecodePath(path) === path) {
        attachment.nativeAvifPreview = true;
      }
      return attachment;
    } finally {
      await fileIo.close(source);
    }
  }

  originalPath(context: common.UIAbilityContext, item: NativeAttachment): string {
    return item.local ? attachmentPath(context, item) : '';
  }

  originalUri(context: common.UIAbilityContext, item: NativeAttachment): string {
    const path = this.originalPath(context, item);
    return path ? fileUri.getUriFromPath(path) : '';
  }

  previewUri(context: common.UIAbilityContext, item: NativeAttachment): string {
    if (!item.local) return '';
    if (item.mimeType !== 'image/avif' || item.nativeAvifPreview) return this.originalUri(context, item);
    const preview = existingNativeAvifPreview(attachmentPath(context, item));
    return preview ? fileUri.getUriFromPath(preview) : '';
  }

  async resolveAvifPreview(context: common.UIAbilityContext, item: NativeAttachment): Promise<string> {
    const preview = await avifDecodePath(attachmentPath(context, item));
    return preview ? fileUri.getUriFromPath(preview) : '';
  }

  /** 从备份归档流式恢复附件原件至本地附件目录（支持可选 CRC32 完整性校验与空间预检）。 */
  async storeOriginal(context: common.UIAbilityContext, item: NativeAttachment, source: NativeBackupZipInput,
    mimeType: string, expectedChecksum?: number): Promise<NativeAttachment> {
    if (!Number.isSafeInteger(source.size) || source.size <= 0) {
      throw new Error('本地附件大小无效。');
    }
    await ensureBackupSpace(context.filesDir, source.size);
    const stored: NativeAttachment = {
      id: util.generateRandomUUID(true),
      archiveId: item.archiveId ?? item.id,
      excludeFromMemory: item.excludeFromMemory,
      name: item.name,
      size: source.size,
      isImage: item.isImage,
      mimeType: mimeType,
      purpose: item.purpose,
      createdAt: item.createdAt,
      serverId: null,
      local: true,
    };
    const crc = expectedChecksum === undefined ? undefined : await zlib.createChecksum();
    await ensureNativeDirectory(chatAttachmentDirectory(context));
    const path = attachmentPath(context, stored);
    const tempPath = `${path}.tmp`;
    const target = await fileIo.open(tempPath, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      try {
        let checksum = 0;
        for (let offset = 0; offset < source.size; offset += IO_CHUNK) {
          const length = Math.min(IO_CHUNK, source.size - offset);
          const chunk = await source.read(offset, length);
          if (chunk.byteLength !== length) {
            throw new Error('附件原件读取未完成。');
          }
          const bytes = chunk.buffer.slice(chunk.byteOffset, chunk.byteOffset + length) as ArrayBuffer;
          if (crc) checksum = (await crc.crc32(checksum, bytes)) >>> 0;
          await writeChunk(target.fd, bytes);
        }
        if (expectedChecksum !== undefined && checksum !== expectedChecksum) {
          throw new Error('附件原件校验失败。');
        }
        await fileIo.fsync(target.fd);
      } finally {
        await fileIo.close(target);
      }
      await fileIo.rename(tempPath, path);
    } catch (error) {
      await fileIo.unlink(tempPath).catch(() => {});
      await fileIo.unlink(path).catch(() => {});
      throw error as Error;
    }
    return stored;
  }

  /** 扫描附件目录并清理超过 10 分钟未完成的残留 `.tmp` 与 `.upload` 临时文件。 */
  async pruneStaleTemps(context: common.UIAbilityContext): Promise<void> {
    const dir = chatAttachmentDirectory(context);
    const names = await fileIo.listFile(dir).catch((): string[] => []);
    const cutoff = Date.now() - 10 * 60 * 1000;
    for (const name of names) {
      if (!name.endsWith('.tmp') && !name.endsWith('.upload')) continue;
      const full = dir + '/' + name;
      try {
        const stat = await fileIo.stat(full);
        if (stat.mtime * 1000 < cutoff) {
          await fileIo.unlink(full).catch(() => {});
        }
      } catch {
        // Ignore racing removal
      }
    }
  }

  /** 分块读取本地附件的完整原始字节数组（校验磁盘实际大小与元数据一致且不超过 64MiB）。 */
  async readOriginal(context: common.UIAbilityContext, item: NativeAttachment): Promise<Uint8Array | null> {
    if (!item.local) {
      return null;
    }
    const file = await fileIo.open(attachmentPath(context, item), fileIo.OpenMode.READ_ONLY);
    try {
      if (item.size > MAX_BYTES || (await fileIo.stat(file.fd)).size !== item.size) {
        throw new Error('本地附件大小无效。');
      }
      const result = new Uint8Array(item.size);
      let offset = 0;
      while (offset < result.length) {
        const chunk = new ArrayBuffer(Math.min(IO_CHUNK, result.length - offset));
        const read = await fileIo.read(file.fd, chunk);
        if (read <= 0) {
          throw new Error('本地附件读取未完成。');
        }
        result.set(new Uint8Array(chunk, 0, read), offset);
        offset += read;
      }
      return result;
    } finally {
      await fileIo.close(file);
    }
  }

  /** 将满足内联白名单的纯文本附件读取并包裹为 `<attached_file name="...">...</attached_file>` XML 文本块。 */
  async readInlineText(context: common.UIAbilityContext, item: NativeAttachment): Promise<string | null> {
    if (!item.local || item.isImage || !canInlineNativeTextFile(item.name, item.size)) {
      return null;
    }
    try {
      const bytes = await this.readOriginal(context, item);
      if (!bytes || bytes.length === 0 || bytes.length > MAX_NATIVE_INLINE_TEXT_BYTES) {
        return null;
      }
      const text = decodeNativePlainTextStrict(bytes, true);
      if (!text) {
        return null;
      }
      const safeName = item.name.replace(/["\r\n<>]/g, '_');
      return `<attached_file name="${safeName}">\n${text}\n</attached_file>`;
    } catch {
      return null;
    }
  }

  /** 获取本地附件在磁盘上的内容版本标识（`local:<size>:<mtime>`）；文件不可读或缺少有效 mtime 时返回空串。 */
  async localAttachmentContentVersion(context: common.UIAbilityContext, item: NativeAttachment): Promise<string> {
    if (!item.local) return '';
    try {
      const stat = await fileIo.stat(attachmentPath(context, item));
      if (!Number.isSafeInteger(stat.size) || stat.size <= 0) return '';
      if (typeof stat.mtime === 'number' && Number.isFinite(stat.mtime)) {
        return `local:${stat.size}:${stat.mtime}`;
      }
      return '';
    } catch {
      return '';
    }
  }

  /** 为对话记忆压缩提取本地文档附件文本并返回完整性标记（尊重 `excludeFromMemory` 排除开关）。 */
  async readTextForCompactionDetailed(
    context: common.UIAbilityContext,
    item: NativeAttachment,
    maxChars: number = 6_000
  ): Promise<NativeDocumentTextReadResult> {
    const empty: NativeDocumentTextReadResult = { text: null, complete: false };
    if (!item.local || item.isImage || item.excludeFromMemory || !Number.isSafeInteger(maxChars) || maxChars <= 0) {
      return empty;
    }
    try {
      const path = attachmentPath(context, item);
      let version = '';
      const stat = await fileIo.stat(path);
      if (Number.isSafeInteger(stat.size) && stat.size > 0 &&
        typeof stat.mtime === 'number' && Number.isFinite(stat.mtime)) {
        version = `local:${stat.size}:${stat.mtime}`;
      }
      const result = await withBackupInput<NativeDocumentTextReadResult>(path,
        (input: NativeBackupZipInput): Promise<NativeDocumentTextReadResult> =>
          readNativeDocumentTextResult(input, item, maxChars));
      if (version && result.text !== null) result.contentVersion = version;
      return result;
    } catch {
      return empty;
    }
  }

  /** 为对话记忆压缩提取本地文档附件的有界纯文本摘要（返回字符串的兼容入口）。 */
  async readTextForCompaction(
    context: common.UIAbilityContext,
    item: NativeAttachment,
    maxChars: number = 6_000
  ): Promise<string | null> {
    return (await this.readTextForCompactionDetailed(context, item, maxChars)).text;
  }

  /** 将本地 PDF 原始字节编码为 `data:application/pdf;base64,...`，供标准 Anthropic 兼容代理 `document` 内联块使用。 */
  async encodeStandardAnthropicPdfDataUrl(context: common.UIAbilityContext,
    item: NativeAttachment): Promise<string | null> {
    if (!item.local || item.isImage || item.size <= 0 ||
      item.size > MAX_NATIVE_ANTHROPIC_INLINE_BYTES ||
      !isNativeAnthropicPdfAttachment(item.name, item.mimeType)) {
      return null;
    }
    try {
      const bytes = await this.readOriginal(context, item);
      if (!bytes || bytes.length === 0 || bytes.length > MAX_NATIVE_ANTHROPIC_INLINE_BYTES) return null;
      const encoded = new util.Base64Helper().encodeToStringSync(bytes);
      return 'data:application/pdf;base64,' + encoded;
    } catch {
      return null;
    }
  }

  /** 将不超过 18MiB 的本地 PDF/音频/视频附件编码为 Base64 DataURL（供 Gemini 多模态内联传输）。 */
  async encodeBinaryDataUrl(context: common.UIAbilityContext, item: NativeAttachment): Promise<string | null> {
    const mime = item.mimeType || attachmentMime(item.name);
    if (!item.local || item.isImage || !canInlineNativeGeminiBinaryFile(mime, item.size)) {
      return null;
    }
    try {
      const bytes = await this.readOriginal(context, item);
      if (!bytes || bytes.length === 0 || bytes.length > MAX_NATIVE_GEMINI_INLINE_BINARY_BYTES) {
        return null;
      }
      const encoded = new util.Base64Helper().encodeToStringSync(bytes);
      return `data:${mime};base64,${encoded}`;
    } catch {
      return null;
    }
  }

  /** 经单槽图像转换队列将本地图片校正旋转/缩放（`<= 20 MiB`）后编码为 Base64 DataURL（供无 Files API 的多模态端点内联发送）。 */
  async encodeImageDataUrl(context: common.UIAbilityContext, item: NativeAttachment,
    config?: NativeChatConfig, removeMetadata: boolean = false): Promise<string | null> {
    if (!item.local || !item.isImage) {
      return null;
    }
    const dummyConfig: NativeChatConfig = { baseUrl: '', apiKey: '', model: '' };
    const transfer: AttachmentTransfer = { config: config ?? dummyConfig, canceled: false };
    let file: UploadFile = {
      localPath: attachmentPath(context, item),
      mimeType: item.mimeType || 'image/jpeg',
      name: item.name,
      temporary: false,
    };
    try {
      file = await queueImageConversion(file, transfer, removeMetadata);
      // Repacking through PixelMap removes location and other EXIF. Never silently fall back
      // to the unmodified file for cross-chat sharing if the image decoder failed.
      if (removeMetadata && !file.temporary) return null;
      const handle = await fileIo.open(file.localPath, fileIo.OpenMode.READ_ONLY);
      try {
        const size = (await fileIo.stat(handle.fd)).size;
        if (size <= 0 || size > VISION_IMAGE_BYTES) {
          return null;
        }
        const bytes = new Uint8Array(size);
        let offset = 0;
        while (offset < size) {
          const chunk = new ArrayBuffer(Math.min(IO_CHUNK, size - offset));
          const read = await fileIo.read(handle.fd, chunk);
          if (read <= 0) {
            return null;
          }
          bytes.set(new Uint8Array(chunk, 0, read), offset);
          offset += read;
        }
        const mime = file.mimeType || 'image/jpeg';
        const encoded = new util.Base64Helper().encodeToStringSync(bytes);
        return `data:${mime};base64,${encoded}`;
      } finally {
        await fileIo.close(handle);
      }
    } catch {
      return null;
    } finally {
      if (file.temporary) {
        await fileIo.unlink(file.localPath).catch(() => {});
      }
    }
  }

  /** 取消在途上传并删除本地附件原件及其关联的 `.avif-preview.png` 预览图。 */
  async remove(context: common.UIAbilityContext, item: NativeAttachment): Promise<void> {
    this.cancelUpload(item.id);
    if (item.local) {
      const path = attachmentPath(context, item);
      try {
        await fileIo.unlink(path);
      } finally {
        if (item.mimeType === 'image/avif') await fileIo.unlink(path + NATIVE_AVIF_PREVIEW_SUFFIX).catch(() => {});
      }
    }
  }

  /** 将本地附件投递至最大 3 并发的上传队列上传至目标渠道 Files API（相同目标的在途任务自动复用）。 */
  upload(context: common.UIAbilityContext, config: NativeChatConfig, item: NativeAttachment): Promise<string> {
    if (!item.local) {
      return Promise.reject(new NativeAttachmentUploadError('找不到附件原件。', false));
    }
    try {
      validateNativeAttachmentBytes(item.name, item.isImage, item.size, config);
    } catch (error) {
      return Promise.reject(error as Error);
    }
    const previous = this.transfers.get(item.id);
    if (previous?.result && !previous.canceled && sameDestination(previous.config, config)) {
      return previous.result;
    }
    this.cancelUpload(item.id);
    const transfer: AttachmentTransfer = { config: config, canceled: false };
    this.transfers.set(item.id, transfer);
    const result = new Promise<string>((resolve, reject) => {
      this.jobs.push({
        run: async (): Promise<string> => {
          try {
            return await this.uploadSelected(context, config, item, transfer);
          } finally {
            if (this.transfers.get(item.id) === transfer) {
              this.transfers.delete(item.id);
            }
          }
        },
        resolve: resolve,
        reject: reject,
      });
      this.runUploads();
    });
    transfer.result = result;
    return result;
  }

  /** 中止指定附件 ID 的在途网络上传请求并标记任务已取消。 */
  cancelUpload(id: string): void {
    const transfer = this.transfers.get(id);
    if (transfer) {
      transfer.canceled = true;
      transfer.request?.destroy();
      transfer.request = undefined;
    }
  }

  private runUploads(): void {
    while (this.active < MAX_ACTIVE_UPLOADS && this.jobs.length > 0) {
      const job = this.jobs.shift();
      if (!job) {
        return;
      }
      this.active++;
      void job.run().then(job.resolve, job.reject).finally(() => {
        this.active--;
        this.runUploads();
      });
    }
  }

  private async uploadSelected(context: common.UIAbilityContext, config: NativeChatConfig, item: NativeAttachment,
    transfer: AttachmentTransfer): Promise<string> {
    rejectCanceled(transfer);
    const account = config.accountToken?.trim() ?? '';
    const apiKey = config.apiKey.trim();
    const isOpenAI = !account && (config.protocol === 'openai' || !config.protocol);
    if (!account && !apiKey) {
      throw new NativeAttachmentUploadError('请先登录 DeepSeek 账号或配置 API Key。', false);
    }
    if (/[\r\n]/.test(account || apiKey)) {
      throw new NativeAttachmentUploadError('凭据不能包含换行。', false);
    }
    const endpoint = nativeFilesEndpoint(config);
    let file: UploadFile = {
      localPath: attachmentPath(context, item),
      mimeType: item.mimeType || BINARY_MIME,
      name: item.name.replace(/[\u0000-\u001f\u007f\\/"]/g, '_'),
      temporary: false,
    };
    if (item.isImage) {
      file = await queueImageConversion(file, transfer);
    }
    let normalizedTempPath: string | undefined;
    try {
      rejectCanceled(transfer);
      const actual = (await fileIo.stat(file.localPath)).size;
      validateNativeAttachmentBytes(item.name, item.isImage, actual, config);
      if (item.isImage && usesRankAIFileLimit(config) && actual > VISION_IMAGE_BYTES) {
        throw new NativeAttachmentValidationError('vision', VISION_IMAGE_BYTES / (1024 * 1024));
      }
      if (!file.temporary && actual !== item.size) throw new NativeAttachmentValidationError('unreadable');
      rejectCanceled(transfer);
      const anthropicMode = !account && config.protocol === 'anthropic'
        ? resolveNativeAnthropicMode(config.baseUrl, config.accountToken, config.authMode) : '';
      const official = anthropicMode === 'official';
      const standardProxy = anthropicMode === 'standard_proxy';
      const effectivePurpose = official ? null : isOpenAI ? (item.purpose ?? 'user_data') : item.purpose;
      const header: Record<string, string> = {
        'content-type': 'multipart/form-data', 'accept': 'application/json',
      };
      if (isOpenAI) {
        header['authorization'] = 'Bearer ' + apiKey;
      } else {
        header['anthropic-beta'] = 'files-api-2025-04-14';
        if (account) {
          header['x-dsh-auth-token'] = account;
        } else if (official || standardProxy) {
          setOfficialAnthropicHeaders(header, apiKey);
        } else {
          header['x-api-key'] = apiKey;
        }
      }

      const sendAttempt = async (uploadPath: string, uploadMime: string): Promise<string> => {
        const fields: http.MultiFormData[] = [];
        // OpenAI / DeepSeek Files API 要求 purpose 必填且必须排在 file 之前（图片用 user_data）
        if (effectivePurpose) {
          fields.push({ name: 'purpose', contentType: 'text/plain', data: effectivePurpose });
        }
        fields.push({ name: 'file', contentType: uploadMime, remoteFileName: file.name, filePath: uploadPath });
        const request = http.createHttp();
        transfer.request = request;
        try {
          const response = await request.request(endpoint, {
            method: http.RequestMethod.POST, header: header, multiFormDataList: fields,
            expectDataType: http.HttpDataType.STRING, usingCache: false, maxRedirects: 0,
            connectTimeout: 15000, readTimeout: 300000,
          });
          rejectCanceled(transfer);
          const status = response.responseCode;
          if (status < 200 || status >= 300) {
            const rawBody = typeof response.result === 'string' ? response.result : '';
            const serverMessage = extractUploadErrorMessage(rawBody);
            const contentRejected = status === 415 ||
              ((status === 400 || status === 422) && !!rawBody && rejectedAttachmentContents(rawBody));
            const endpointUnsupported = !contentRejected && (isOpenAI || standardProxy) &&
              isOpenAIFilesUnsupportedHttp(status, rawBody);
            const quota = status === 400 && rawBody ? attachmentQuota(rawBody) : undefined;
            const detail = endpointUnsupported
              ? (standardProxy ? '当前 Anthropic 兼容接口不支持文件上传，仅支持图片、PDF 及 200KB 以内的纯文本/代码文件' :
                '当前接口暂不支持文件上传解析，请使用支持 Files API 的接口（如 DeepSeek 官方 / RankAI）或切换为 Anthropic 兼容协议')
              : formatUploadHttpError(status, serverMessage, contentRejected, quota);
            void recordNativeFeedbackLog(context, 'error', 'api.upload',
              'POST /files -> HTTP ' + status.toString(),
              endpointUnsupported ? 'unsupported' : contentRejected ? 'rejected' : quota ? 'quota' : 'http');
            throw new NativeAttachmentUploadError(detail,
              !endpointUnsupported && (status === 429 || status >= 500),
              status >= 100 && status <= 599 ? status : undefined,
              contentRejected, quota, endpointUnsupported);
          }
          let payload: UploadData;
          try {
            payload = JSON.parse(typeof response.result === 'string' ? response.result : '') as UploadData;
          } catch {
            throw new NativeAttachmentUploadError('附件服务返回的响应格式无效。', !isOpenAI, undefined, false, undefined, isOpenAI);
          }
          if (typeof payload?.id !== 'string' || !payload.id.trim()) {
            throw new NativeAttachmentUploadError('附件服务未返回文件 ID。', !isOpenAI, undefined, false, undefined, isOpenAI);
          }
          return payload.id.trim();
        } finally {
          request.destroy();
          if (transfer.request === request) {
            transfer.request = undefined;
          }
        }
      };

      try {
        return await sendAttempt(file.localPath, file.mimeType);
      } catch (firstError) {
        if (firstError instanceof NativeAttachmentUploadError && firstError.contentRejected &&
          !item.isImage && actual <= MAX_NATIVE_PLAIN_TEXT_NORMALIZE_BYTES &&
          isNativePlainTextUploadCandidate(item.name, file.mimeType, INLINE_TEXT_EXTS)) {
          rejectCanceled(transfer);
          const rawBytes = await this.readOriginal(context, item);
          const normalized = rawBytes
            ? normalizeNativePlainTextForUpload(rawBytes, item.name, file.mimeType, INLINE_TEXT_EXTS)
            : null;
          if (normalized) {
            rejectCanceled(transfer);
            const tempPath = file.localPath + '.utf8.' + util.generateRandomUUID() + '.upload';
            const handle = await fileIo.open(tempPath, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY);
            try {
              const slice = normalized.buffer.slice(normalized.byteOffset, normalized.byteOffset + normalized.byteLength);
              await fileIo.write(handle.fd, slice);
              await fileIo.fsync(handle.fd);
            } finally {
              await fileIo.close(handle);
            }
            normalizedTempPath = tempPath;
            return await sendAttempt(tempPath, 'text/plain; charset=utf-8');
          }
        }
        throw firstError as Error;
      }
    } catch (error) {
      rejectCanceled(transfer);
      if (!(error instanceof NativeAttachmentUploadError)) {
        void recordNativeFeedbackLog(context, 'error', 'api.upload', 'POST /files failed',
          error instanceof NativeAttachmentValidationError ? error.kind : 'transport');
      }
      throw error as Error;
    } finally {
      transfer.request?.destroy();
      transfer.request = undefined;
      if (normalizedTempPath) {
        await fileIo.unlink(normalizedTempPath).catch(() => {});
      }
      if (file.temporary) {
        await fileIo.unlink(file.localPath).catch(() => {});
      }
    }
  }
}
