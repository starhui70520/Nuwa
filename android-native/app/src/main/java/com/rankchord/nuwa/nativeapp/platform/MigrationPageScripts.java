package com.rankchord.nuwa.nativeapp.platform;

/**
 * 模块职责：注入至 DeepSeek 官方网页端（{@code https://chat.deepseek.com}）顶层文档的受控前端自动化与 Blob 分片拉取脚本工厂。
 * 调用链与依赖：仅供 {@link MigrationWebViewActivity} 通过 {@code WebView.evaluateJavascript} 调用，严格配合 {@link MigrationPolicy} 校验源站与分片尺寸。
 * 核心约束：
 * 1. **零 {@code @JavascriptInterface} 暴露原则**：绝不向网页注入任何可被第三方脚本主动调用的原生 Java 桥接对象！所有数据交换均由原生侧持有每次导航随机生成的一次性私密属性名 {@code key}，通过 {@code evaluateJavascript} 单向拉取返回值。
 * 2. 所有脚本首句强制执行 {@code window === window.top && location.origin === 'https://chat.deepseek.com'} 顶层同源门禁，任何子 iframe 或跨域跳转页均立即短路返回 {@code false}。
 * 3. 下载链接认领（{@link #claim}）要求目标 URL 必须在最近 30 秒内由顶层文档真实点击（或临时创建的 Anchor {@code click()}）触发且单次消费即焚，防止隐蔽子框架伪造下载；Blob 读取采用 512 KiB 固定滑窗流式切片转 Base64，避免一次性将数 GB 导出包读入 WebView JS 堆内存。
 */
final class MigrationPageScripts {
    private MigrationPageScripts() {}

    private static final String MAIN = "if(window!==window.top||location.origin!=='"
        + MigrationPolicy.CHAT_ORIGIN + "')return false;";

    /** 生成在顶层聊天页安装单次随机命名空间 {@code window[key]} 及下载链接点击记录钩子的初始化脚本。 */
    static String install(String key) {
        return "(function(){" + MAIN + "const key='" + key + "';" + """
            if (window[key]) return true;
            let candidate = null;
            function remember(link) {
              if (link && link.ownerDocument === document && link.href) {
                candidate = {href:link.href, time:Date.now()};
              }
            }
            document.addEventListener('click',function(event) {
              const el=event.target;
              if (el && typeof el.closest==='function') remember(el.closest('a[href]'));
            },true);
            // Export handlers can create a temporary, detached link. Only the top document owns this hook.
            const click=HTMLAnchorElement.prototype.click;
            HTMLAnchorElement.prototype.click=function() {
              remember(this);
              return click.apply(this,arguments);
            };
            const state={
              notice:'',
              take:function(url) {
                const current=candidate;
                if (!current || current.href!==url || Date.now()-current.time>30000) return false;
                candidate=null;
                return true;
              },
              transfer:null
            };
            Object.defineProperty(window,key,{value:state});
            return true;
            })()
            """;
    }

    private static String evaluate(String key, String body) {
        return "(function(){" + MAIN + "const state=window['" + key + "'];if(!state)return false;" + body + "})()";
    }

    /** 生成清空当前源站 {@code localStorage}、{@code sessionStorage} 与全部 IndexedDB 数据库并刷新回首页的换号脚本。 */
    static String clearSession() {
        return "(function(){" + MAIN + """
            try { localStorage.clear();sessionStorage.clear(); } catch (e) {}
            try {
              if (window.indexedDB && indexedDB.databases) {
                indexedDB.databases().then(function(items) {
                  items.forEach(function(item){if(item&&item.name)indexedDB.deleteDatabase(item.name);});
                }).catch(function(){});
              }
            } catch(e) {}
            setTimeout(function(){location.replace('/');},80);
            return true;
            })()
            """;
    }

    /** 生成轮询当前页面自动化通知（{@code waiting}/{@code timeout}）或检测是否已进入无密码框登录态的探测脚本。 */
    static String status(String key) {
        return evaluate(key, """
            if (state.notice) {
              const notice=state.notice;
              state.notice='';
              return notice;
            }
            const p=location.pathname || '';
            if (p.indexOf('sign_in')>=0 || p.indexOf('login')>=0) return '';
            return document.querySelector('textarea') && !document.querySelector('input[type="password"]')
              ? 'logged-in' : '';
            """);
    }

    /** 生成核验并单次消费顶层文档最近 30 秒内点击过的指定下载链接 {@code quotedUrl} 的认领脚本。 */
    static String claim(String key, String quotedUrl) {
        return evaluate(key, "return state.take(" + quotedUrl + ");");
    }

    /** 生成在页面内拉取 {@code blob:} 导出包并初始化 512 KiB 步进 {@code FileReader} 分片传输器的启动脚本。 */
    static String beginBlob(String key, String quotedUrl) {
        return evaluate(key, "const url=" + quotedUrl + ";const limit=" + MigrationPolicy.MAX_BYTES +
            ",slice=" + MigrationPolicy.CHUNK_BYTES + ";" + """
            const job={reply:null,reader:null,advance:null};
            state.transfer=job;
            function fail(){job.reply={type:'error'};}
            fetch(url).then(function(response) {
              if (!response.ok || Number(response.headers.get('Content-Length'))>limit) throw new Error();
              return response.blob();
            }).then(function(blob) {
              const total=blob.size;
              if (total<22 || total>limit || state.transfer!==job) {fail();return;}
              let offset=0;
              job.reply={type:'start',total:total};
              job.advance=function() {
                if (state.transfer!==job) return;
                if (offset===total) {job.reply={type:'end'};return;}
                const end=Math.min(offset+slice,total);
                const reader=new FileReader();
                job.reader=reader;
                reader.onload=function() {
                  if (state.transfer!==job) return;
                  const data=reader.result||'', i=data.indexOf(',');
                  if (i<0) {fail();return;}
                  offset=end;
                  job.reader=null;
                  job.reply={type:'chunk',loaded:end,data:data.slice(i+1)};
                };
                reader.onerror=reader.onabort=fail;
                reader.readAsDataURL(blob.slice(offset,end));
              };
            }).catch(fail);
            return true;
            """);
    }

    /** 生成拉取当前就绪分片（{@code acknowledge=true} 时先推进读取下一块 512 KiB 分片）的状态轮询脚本。 */
    static String pull(String key, boolean acknowledge) {
        return evaluate(key, "const ack=" + acknowledge + ";" + """
            const job=state.transfer;
            if (!job) return false;
            if (ack) {
              if (!job.advance || job.reply || job.reader) return false;
              job.advance();
            }
            const value=job.reply;
            job.reply=null;
            return value;
            """);
    }

    /** 生成中止在途 {@code FileReader} 并释放页面侧 Blob 传输状态引用的清理脚本。 */
    static String disposeBlob(String key) {
        return evaluate(key, """
            const job=state.transfer;
            state.transfer=null;
            if (job && job.reader) job.reader.abort();
            return true;
            """);
    }

    /** 生成自动打开侧边栏/个人栏 -> 系统设置 -> 数据管理 -> 触发导出/重新导出/点击下载的 DOM 辅助自动化状态机脚本（显式排除“删除/Delete”高危按钮）。 */
    static String automate(String key, boolean manualTrigger, boolean forceReExport) {
        String resetJs = manualTrigger
            ? "if (window.__dsappAutoExportTimer) { clearInterval(window.__dsappAutoExportTimer); window.__dsappAutoExportTimer = null; } window.__dsappAutoExportRunning = false;"
            : "";
        String js = ""
            + resetJs
            + "if (window.__dsappAutoExportRunning) return;"
            + "window.__dsappAutoExportRunning = true;"
            + "var triggerClick = function(el) {"
            + "  if (!el) return false;"
            + "  var target = (el.closest && el.closest('button, [role=\"button\"], [role=\"menuitem\"], [role=\"tab\"], [tabindex=\"0\"], a')) || el;"
            + "  if (!target || typeof target.click !== 'function') return false;"
            + "  try { target.scrollIntoView({ block: 'nearest', inline: 'center' }); } catch (e) {}"
            + "  target.click();"
            + "  return true;"
            + "};"
            + "var findVisibleByText = function(patterns, excludeDanger) {"
            + "  var nodes = Array.from(document.querySelectorAll('button, [role=\"button\"], [role=\"menuitem\"], [role=\"tab\"], [tabindex=\"0\"], a, li, div, span'));"
            + "  var best = null;"
            + "  var bestLen = 999;"
            + "  var bestArea = 999999999;"
            + "  for (var i = 0; i < nodes.length; i++) {"
            + "    var el = nodes[i];"
            + "    var rect = el.getBoundingClientRect();"
            + "    if (rect.width <= 0 || rect.height <= 0) continue;"
            + "    var text = (el.innerText || '').trim();"
            + "    if (!text || text.length > 32) continue;"
            + "    if (excludeDanger && /^(删除|Delete)$/i.test(text)) continue;"
            + "    for (var j = 0; j < patterns.length; j++) {"
            + "      if (patterns[j].test(text)) {"
            + "        var area = rect.width * rect.height;"
            + "        if (text.length < bestLen || (text.length === bestLen && area < bestArea)) {"
            + "          best = el;"
            + "          bestLen = text.length;"
            + "          bestArea = area;"
            + "        }"
            + "        break;"
            + "      }"
            + "    }"
            + "  }"
            + "  return best;"
            + "};"
            + "var clickHamburger = function() {"
            + "  var els = Array.from(document.querySelectorAll('[tabindex=\"0\"], button, [role=\"button\"], div'));"
            + "  var best = null;"
            + "  var bestArea = 999999;"
            + "  for (var i = 0; i < els.length; i++) {"
            + "    var el = els[i];"
            + "    var r = el.getBoundingClientRect();"
            + "    if (r.width >= 20 && r.width <= 72 && r.height >= 20 && r.height <= 72 && r.left >= 0 && r.left < 80 && r.top >= 0 && r.top < 110 && el.querySelector('svg')) {"
            + "      var area = r.width * r.height;"
            + "      if (area < bestArea) { best = el; bestArea = area; }"
            + "    }"
            + "  }"
            + "  return triggerClick(best);"
            + "};"
            + "var clickProfileBar = function() {"
            + "  var els = Array.from(document.querySelectorAll('[tabindex=\"0\"], button, [role=\"button\"]'));"
            + "  for (var i = 0; i < els.length; i++) {"
            + "    var el = els[i];"
            + "    if (el.tagName === 'A') continue;"
            + "    var r = el.getBoundingClientRect();"
            + "    if (r.width >= 120 && r.width <= 340 && r.height >= 32 && r.height <= 80 && r.left >= 0 && r.left < 80 && r.bottom > window.innerHeight - 90) {"
            + "      return triggerClick(el);"
            + "    }"
            + "  }"
            + "  return false;"
            + "};"
            + "var ticks = 0;"
            + "var exportClicked = false;"
            + "var reExportPhase = " + (forceReExport ? "'need_click'" : "'done'") + ";"
            + "var reExportWaitTicks = 0;"
            + "var lastSection = '';"
            + "var lastAction = '';"
            + "var lastActionTick = -10;"
            + "var timer = setInterval(function() {"
            + "  try {"
            + "    ticks++;"
            + "    var maxTicks = exportClicked ? 260 : 30;"
            + "    if (ticks > maxTicks) {"
            + "      clearInterval(timer);"
            + "      window.__dsappAutoExportTimer = null;"
            + "      window.__dsappAutoExportRunning = false;"
            + "      state.notice='timeout';"
            + "      return;"
            + "    }"
            + "    var confirmBtn = findVisibleByText([/^(确认重新导出|确认导出|Confirm (re-?)?export)$/i], true);"
            + "    if (!confirmBtn && exportClicked) {"
            + "      var modal = document.querySelector('[role=dialog],dialog[open]');"
            + "      if (modal && /导出|export/i.test(modal.innerText || '')) {"
            + "        var candidate = findVisibleByText([/^(确认|确定|Confirm)$/i], true);"
            + "        if (candidate && modal.contains(candidate)) confirmBtn = candidate;"
            + "      }"
            + "    }"
            + "    if (exportClicked && confirmBtn && triggerClick(confirmBtn)) {"
            + "      return;"
            + "    }"
            + "    if (lastSection === 'data' || findVisibleByText([/导出所有历史对话|Export all/i], true)) {"
            + "      if (reExportPhase === 'need_click') {"
            + "        var reExpBtn = findVisibleByText([/^(重新导出|再次导出|Re-?export|Export again)$/i], true);"
            + "        if (reExpBtn && triggerClick(reExpBtn)) {"
            + "          reExportPhase = 'wait_start';"
            + "          reExportWaitTicks = 0;"
            + "          exportClicked = true;"
            + "          state.notice='waiting';"
            + "          return;"
            + "        }"
            + "        var hasOldDl = !!findVisibleByText([/^(下载|Download)$/i], true);"
            + "        if (!hasOldDl || ++reExportWaitTicks >= 4) {"
            + "          reExportPhase = 'done';"
            + "        } else {"
            + "          return;"
            + "        }"
            + "      }"
            + "      if (reExportPhase === 'wait_start') {"
            + "        var oldDlStillThere = !!findVisibleByText([/^(下载|Download)$/i], true);"
            + "        if (!oldDlStillThere || ++reExportWaitTicks >= 12) {"
            + "          reExportPhase = 'done';"
            + "        }"
            + "        return;"
            + "      }"
            + "      var dlBtn = findVisibleByText([/^(下载|Download)$/i], true);"
            + "      if (dlBtn && triggerClick(dlBtn)) {"
            + "        clearInterval(timer);"
            + "        window.__dsappAutoExportTimer = null;"
            + "        window.__dsappAutoExportRunning = false;"
            + "        return;"
            + "      }"
            + "      if (!exportClicked) {"
            + "        var expBtn = findVisibleByText([/^(导出数据|导出|Export Data|Export)$/i], true);"
            + "        if (expBtn && triggerClick(expBtn)) {"
            + "          exportClicked = true;"
            + "          state.notice='waiting';"
            + "          return;"
            + "        }"
            + "      }"
            + "      return;"
            + "    }"
            + "    if (findVisibleByText([/^(通用设置|账号管理|General|Account)$/i], true) || findVisibleByText([/^(数据管理|Data Controls|Data management|Data)$/i], true)) {"
            + "      var dataTab = findVisibleByText([/^(数据管理|Data Controls|Data management|Data)$/i], true);"
            + "      if (dataTab && triggerClick(dataTab)) {"
            + "        lastSection = 'data';"
            + "        return;"
            + "      }"
            + "    }"
            + "    var settingsItem = findVisibleByText([/^(系统设置|Settings)$/i], true);"
            + "    if (settingsItem && triggerClick(settingsItem)) {"
            + "      return;"
            + "    }"
            + "    if (findVisibleByText([/^(开启新对话|New chat)$/i], true)) {"
            + "      if (lastAction !== 'profile' || ticks - lastActionTick >= 3) {"
            + "        if (clickProfileBar()) {"
            + "          lastAction = 'profile';"
            + "          lastActionTick = ticks;"
            + "        }"
            + "      }"
            + "      return;"
            + "    }"
            + "    if (lastAction !== 'hamburger' || ticks - lastActionTick >= 3) {"
            + "      if (clickHamburger()) {"
            + "        lastAction = 'hamburger';"
            + "        lastActionTick = ticks;"
            + "      }"
            + "    }"
            + "  } catch (err) {}"
            + "}, 700);"
            + "window.__dsappAutoExportTimer = timer;"
            + "return true;";
        return evaluate(key, js);
    }
}
