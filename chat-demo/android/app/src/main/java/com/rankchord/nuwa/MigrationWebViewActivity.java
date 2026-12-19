package com.rankchord.nuwa;

import android.annotation.SuppressLint;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.graphics.Color;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Base64;
import android.util.Log;
import android.view.Gravity;
import android.view.ViewGroup;
import android.webkit.CookieManager;
import android.webkit.DownloadListener;
import android.webkit.JavascriptInterface;
import android.webkit.URLUtil;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebStorage;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.Locale;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;

/**
 * 模块职责：DeepSeek 官方网页版（chat.deepseek.com）历史对话一键自动导出与下载接管 Activity。
 * 调用链与依赖：上游由 {@link DeepSeekMigrationPlugin#openExportBrowser} 携带 clearSession / forceReExport 参数启动；
 * 页面登录后自动注入 DOM 引导脚本点击「设置 -> 数据管理 -> 导出/重新导出 -> 下载」，拦截 HTTP/HTTPS 与 blob: 下载流，
 * 校验 ZIP 魔数与目录完整性后通过 {@link PendingMigrationExports#publish} 原子入队，返回 {@link MainActivity} 供前端消费导入。
 * 核心约束：
 * 1. HTTP 下载支持 HTTP Range 断点续传（最多 3 次尝试，416 越界自动清零重下），且仅在 *.deepseek.com 域名下附带 Cookie 与 Referer；
 * 2. 所有下载产物必须同时通过 PK\x03\x04 魔数检查（isZipMagic）与 ZipFile 中央目录可读性校验（isZipComplete）才允许入队；
 * 3. finishWithFile 通过实例级 synchronized 与 completed 标志保证单次 Activity 生命周期最多发布一份导出包，并发竞败分片立即自删；
 * 4. 换号或 clearSession 时同步清理 WebView 缓存、WebStorage、Cookie 及页面 localStorage/sessionStorage/IndexedDB，避免串号导出。
 */
public class MigrationWebViewActivity extends Activity {
    private static final String TAG = "DSAPP_MIGRATION";
    public static final String PREFS_NAME = "dsapp_migration";
    public static final String KEY_PENDING_PATH = "pending_path";
    public static final String KEY_PENDING_NAME = "pending_name";
    public static final String EXTRA_FILE_PATH = "filePath";
    public static final String EXTRA_FILE_NAME = "fileName";
    public static final String EXTRA_CLEAR_SESSION = "clear_session";
    public static final String EXTRA_FORCE_RE_EXPORT = "force_re_export";
    private static final String TARGET_URL = "https://chat.deepseek.com/";

    private WebView webView;
    private TextView guideView;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private volatile boolean completed = false;
    private volatile boolean autoExportTriggered = false;
    private volatile boolean pendingStorageClear = false;
    private volatile boolean forceReExport = false;

    private final Runnable loginPollTask = new Runnable() {
        @Override
        public void run() {
            if (completed || autoExportTriggered || webView == null) {
                return;
            }
            if (!pendingStorageClear) {
                checkLoginState();
            }
            mainHandler.postDelayed(this, 1200);
        }
    };

    /** 初始化顶部引导操作栏（换号/自动导出/关闭）与配置了 JS 桥及下载拦截器的内嵌 WebView。 */
    @SuppressLint("SetJavaScriptEnabled")
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setLayoutParams(new ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT
        ));

        LinearLayout banner = new LinearLayout(this);
        banner.setOrientation(LinearLayout.HORIZONTAL);
        banner.setGravity(Gravity.CENTER_VERTICAL);
        banner.setBackgroundColor(Color.parseColor("#1D4ED8"));
        int padH = dp(12);
        int padV = dp(8);
        banner.setPadding(padH, padV, padH, padV);

        guideView = new TextView(this);
        guideView.setText("请先登录 DeepSeek 账号，登录成功后将自动辅助导出");
        guideView.setTextColor(Color.WHITE);
        guideView.setTextSize(12.5f);
        LinearLayout.LayoutParams guideParams = new LinearLayout.LayoutParams(
            0,
            ViewGroup.LayoutParams.WRAP_CONTENT,
            1f
        );
        banner.addView(guideView, guideParams);

        Button switchBtn = new Button(this);
        switchBtn.setText("换号");
        switchBtn.setTextColor(Color.WHITE);
        switchBtn.setTextSize(12.5f);
        switchBtn.setBackgroundColor(Color.TRANSPARENT);
        switchBtn.setOnClickListener(v -> switchAccount());
        banner.addView(switchBtn);

        Button autoBtn = new Button(this);
        autoBtn.setText("自动导出");
        autoBtn.setTextColor(Color.WHITE);
        autoBtn.setTextSize(12.5f);
        autoBtn.setBackgroundColor(Color.TRANSPARENT);
        autoBtn.setOnClickListener(v -> runAutoExportScript(true));
        banner.addView(autoBtn);

        Button closeBtn = new Button(this);
        closeBtn.setText("关闭");
        closeBtn.setTextColor(Color.WHITE);
        closeBtn.setTextSize(12.5f);
        closeBtn.setBackgroundColor(Color.TRANSPARENT);
        closeBtn.setOnClickListener(v -> {
            setResult(RESULT_CANCELED);
            finish();
        });
        banner.addView(closeBtn);

        root.addView(banner, new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ));

        webView = new WebView(this);
        WebView.setWebContentsDebuggingEnabled(
            (getApplicationInfo().flags & ApplicationInfo.FLAG_DEBUGGABLE) != 0
        );
        WebSettings settings = webView.getSettings();
        settings.setJavaScriptEnabled(true);
        settings.setDomStorageEnabled(true);
        settings.setDatabaseEnabled(true);
        settings.setAllowFileAccess(false);
        settings.setMixedContentMode(WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE);

        CookieManager cookieManager = CookieManager.getInstance();
        cookieManager.setAcceptCookie(true);
        cookieManager.setAcceptThirdPartyCookies(webView, true);

        webView.addJavascriptInterface(new MigrationJsBridge(), "AndroidMigrationBridge");
        webView.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                if (request == null || !request.isForMainFrame()) {
                    return false;
                }
                return handleTopLevelNavigation(view, request.getUrl());
            }

            @Override
            @SuppressWarnings("deprecation")
            public boolean shouldOverrideUrlLoading(WebView view, String url) {
                return handleTopLevelNavigation(view, url != null ? Uri.parse(url) : null);
            }

            @Override
            public void onPageFinished(WebView view, String url) {
                super.onPageFinished(view, url);
                if (pendingStorageClear && isTrustedChatUrl(url)) {
                    pendingStorageClear = false;
                    view.evaluateJavascript(
                        "(function(){"
                            + "try{localStorage.clear();sessionStorage.clear();}catch(e){}"
                            + "try{if(window.indexedDB&&indexedDB.databases){indexedDB.databases().then(function(ds){ds.forEach(function(d){if(d&&d.name)indexedDB.deleteDatabase(d.name);});}).catch(function(){});}}catch(e){}"
                            + "setTimeout(function(){location.replace('" + TARGET_URL + "');},80);"
                            + "})()",
                        null
                    );
                    return;
                }
                if (!autoExportTriggered && isTrustedChatUrl(url)) {
                    checkLoginState();
                }
            }

            @Override
            public void doUpdateVisitedHistory(WebView view, String url, boolean isReload) {
                super.doUpdateVisitedHistory(view, url, isReload);
                if (!pendingStorageClear && !autoExportTriggered && isTrustedChatUrl(url)) {
                    checkLoginState();
                }
            }
        });
        webView.setWebChromeClient(new WebChromeClient());
        webView.setDownloadListener(new ExportDownloadListener());

        root.addView(webView, new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            0,
            1f
        ));

        setContentView(root);
        boolean clearSession = getIntent().getBooleanExtra(EXTRA_CLEAR_SESSION, false);
        forceReExport = getIntent().getBooleanExtra(EXTRA_FORCE_RE_EXPORT, false);
        if (clearSession) {
            guideView.setText("已清除上次登录状态，请登录要导入的 DeepSeek 账号");
            clearDeepSeekSession(() -> {
                if (webView != null && !completed) {
                    webView.loadUrl(TARGET_URL);
                    mainHandler.postDelayed(loginPollTask, 1500);
                }
            });
        } else {
            webView.loadUrl(TARGET_URL);
            mainHandler.postDelayed(loginPollTask, 1500);
        }
    }

    /** 清理当前 DeepSeek 登录会话并重新加载登录页，允许用户切换其他账号导出历史。 */
    private void switchAccount() {
        if (webView == null || completed) {
            return;
        }
        autoExportTriggered = false;
        forceReExport = false;
        mainHandler.removeCallbacks(loginPollTask);
        guideView.setText("正在切换账号，请登录新的 DeepSeek 账号");
        webView.evaluateJavascript(
            "try{localStorage.clear();sessionStorage.clear();}catch(e){}",
            value -> clearDeepSeekSession(() -> {
                if (webView != null && !completed) {
                    webView.loadUrl(TARGET_URL);
                    mainHandler.postDelayed(loginPollTask, 1500);
                }
            })
        );
    }

    /** 清空 WebView 缓存、chat.deepseek.com 域下 WebStorage 与全局 Cookie，并在完成后回调主线程继续导航。 */
    private void clearDeepSeekSession(Runnable afterClear) {
        pendingStorageClear = true;
        if (webView != null) {
            webView.clearCache(true);
        }
        WebStorage webStorage = WebStorage.getInstance();
        webStorage.deleteOrigin("https://chat.deepseek.com");
        webStorage.deleteOrigin(TARGET_URL);
        CookieManager cookieManager = CookieManager.getInstance();
        cookieManager.removeAllCookies(ignored -> {
            cookieManager.flush();
            mainHandler.post(afterClear);
        });
    }

    /** 轮询检测页面是否已进入 chat.deepseek.com 已登录主对话态（存在输入框且无密码框），命中后回调 JS 桥触发自动导出。 */
    private void checkLoginState() {
        if (webView == null || autoExportTriggered || completed || pendingStorageClear) {
            return;
        }
        String js = "(function(){"
            + "if (location.hostname !== 'chat.deepseek.com') return;"
            + "var p = location.pathname || '';"
            + "if (p.indexOf('sign_in') >= 0 || p.indexOf('login') >= 0) return;"
            + "var hasInput = !!document.querySelector('textarea');"
            + "var hasPassInput = !!document.querySelector('input[type=\"password\"]');"
            + "if (hasInput && !hasPassInput) {"
            + "  window.AndroidMigrationBridge.onLoggedIn();"
            + "}"
            + "})();";
        webView.evaluateJavascript(js, null);
    }

    /**
     * 向页面注入定时器状态机脚本，自动依次打开侧边栏/个人资料栏、系统设置、数据管理标签页，
     * 并根据 forceReExport 参数处理「重新导出 -> 确认 -> 等待生成 -> 下载」全链路点击（刻意排除删除等危险按钮）。
     */
    private void runAutoExportScript(boolean manualTrigger) {
        if (webView == null || completed) {
            return;
        }
        if (manualTrigger) {
            guideView.setText("正在尝试自动点击导出，请稍候...");
        }
        String resetJs = manualTrigger
            ? "if (window.__dsappAutoExportTimer) { clearInterval(window.__dsappAutoExportTimer); window.__dsappAutoExportTimer = null; } window.__dsappAutoExportRunning = false;"
            : "";
        String js = "(function(){"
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
            + "      window.AndroidMigrationBridge.onAutoExportTimeout();"
            + "      return;"
            + "    }"
            + "    var confirmBtn = findVisibleByText([/^(确认重新导出|确认导出|确认|确定|Confirm)$/i], true);"
            + "    if (confirmBtn && triggerClick(confirmBtn)) {"
            + "      window.AndroidMigrationBridge.onStep('Clicked Confirm');"
            + "      return;"
            + "    }"
            + "    if (lastSection === 'data' || findVisibleByText([/导出所有历史对话|Export all/i], true)) {"
            + "      if (reExportPhase === 'need_click') {"
            + "        var reExpBtn = findVisibleByText([/^(重新导出|再次导出|Re-?export|Export again)$/i], true);"
            + "        if (reExpBtn && triggerClick(reExpBtn)) {"
            + "          reExportPhase = 'wait_start';"
            + "          reExportWaitTicks = 0;"
            + "          exportClicked = true;"
            + "          window.AndroidMigrationBridge.onStep('Clicked Re-export');"
            + "          window.AndroidMigrationBridge.onWaitingExport();"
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
            + "        window.AndroidMigrationBridge.onStep('Clicked Download');"
            + "        clearInterval(timer);"
            + "        window.__dsappAutoExportTimer = null;"
            + "        window.__dsappAutoExportRunning = false;"
            + "        return;"
            + "      }"
            + "      if (!exportClicked) {"
            + "        var expBtn = findVisibleByText([/^(导出数据|导出|Export Data|Export)$/i], true);"
            + "        if (expBtn && triggerClick(expBtn)) {"
            + "          exportClicked = true;"
            + "          window.AndroidMigrationBridge.onStep('Clicked Export');"
            + "          window.AndroidMigrationBridge.onWaitingExport();"
            + "          return;"
            + "        }"
            + "      }"
            + "      return;"
            + "    }"
            + "    if (findVisibleByText([/^(通用设置|账号管理|General|Account)$/i], true) || findVisibleByText([/^(数据管理|Data Controls|Data management|Data)$/i], true)) {"
            + "      var dataTab = findVisibleByText([/^(数据管理|Data Controls|Data management|Data)$/i], true);"
            + "      if (dataTab && triggerClick(dataTab)) {"
            + "        lastSection = 'data';"
            + "        window.AndroidMigrationBridge.onStep('Clicked Data tab');"
            + "        return;"
            + "      }"
            + "    }"
            + "    var settingsItem = findVisibleByText([/^(系统设置|Settings)$/i], true);"
            + "    if (settingsItem && triggerClick(settingsItem)) {"
            + "      window.AndroidMigrationBridge.onStep('Clicked System Settings');"
            + "      return;"
            + "    }"
            + "    if (findVisibleByText([/^(开启新对话|New chat)$/i], true)) {"
            + "      if (lastAction !== 'profile' || ticks - lastActionTick >= 3) {"
            + "        if (clickProfileBar()) {"
            + "          lastAction = 'profile';"
            + "          lastActionTick = ticks;"
            + "          window.AndroidMigrationBridge.onStep('Clicked Profile bar');"
            + "        }"
            + "      }"
            + "      return;"
            + "    }"
            + "    if (lastAction !== 'hamburger' || ticks - lastActionTick >= 3) {"
            + "      if (clickHamburger()) {"
            + "        lastAction = 'hamburger';"
            + "        lastActionTick = ticks;"
            + "        window.AndroidMigrationBridge.onStep('Clicked Hamburger');"
            + "      }"
            + "    }"
            + "  } catch (err) {"
            + "    window.AndroidMigrationBridge.onStep('ERR: ' + err);"
            + "  }"
            + "}, 700);"
            + "window.__dsappAutoExportTimer = timer;"
            + "})();";
        webView.evaluateJavascript(js, null);
    }

    /** 将 dp 值按当前屏幕像素密度换算为 px。 */
    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    /** 严格校验目标地址是否为受信任的 https://chat.deepseek.com 默认 443 源。 */
    private static boolean isTrustedChatUrl(String rawUrl) {
        if (rawUrl == null || rawUrl.isEmpty()) {
            return false;
        }
        try {
            URL parsed = new URL(rawUrl);
            int port = parsed.getPort();
            String host = parsed.getHost() != null ? parsed.getHost().toLowerCase(Locale.ROOT) : "";
            return "https".equalsIgnoreCase(parsed.getProtocol())
                && (parsed.getUserInfo() == null || parsed.getUserInfo().isEmpty())
                && (port == -1 || port == 443)
                && "chat.deepseek.com".equals(host);
        } catch (Exception ignored) {
            return false;
        }
    }

    /** 校验目标地址是否为允许承接导出包重定向下载的华为云 OBS HTTPS 443 域名（*.myhuaweicloud.com）。 */
    private static boolean isTrustedHuaweiObsUrl(String rawUrl) {
        if (rawUrl == null || rawUrl.isEmpty()) {
            return false;
        }
        try {
            URL parsed = new URL(rawUrl);
            int port = parsed.getPort();
            String host = parsed.getHost() != null ? parsed.getHost().toLowerCase(Locale.ROOT) : "";
            return "https".equalsIgnoreCase(parsed.getProtocol())
                && (parsed.getUserInfo() == null || parsed.getUserInfo().isEmpty())
                && (port == -1 || port == 443)
                && host.length() > ".myhuaweicloud.com".length()
                && host.endsWith(".myhuaweicloud.com");
        } catch (Exception ignored) {
            return false;
        }
    }

    /** 校验 HTTP(S) 导出下载链接是否属于受信任的 chat.deepseek.com 或 *.myhuaweicloud.com HTTPS 443 地址。 */
    private static boolean isTrustedExportDownloadUrl(String rawUrl) {
        return isTrustedChatUrl(rawUrl) || isTrustedHuaweiObsUrl(rawUrl);
    }

    /** 在主线程安全读取当前顶层 WebView 页面 URL，并校验其仍处于 https://chat.deepseek.com 受信任源。 */
    private boolean isWebViewOnTrustedChatOrigin() {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            return webView != null && isTrustedChatUrl(webView.getUrl());
        }
        final AtomicReference<String> currentUrl = new AtomicReference<>(null);
        final CountDownLatch latch = new CountDownLatch(1);
        mainHandler.post(() -> {
            try {
                if (webView != null) {
                    currentUrl.set(webView.getUrl());
                }
            } finally {
                latch.countDown();
            }
        });
        try {
            if (!latch.await(2, TimeUnit.SECONDS)) {
                return false;
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return false;
        }
        return isTrustedChatUrl(currentUrl.get());
    }

    /** 拦截顶层导航：仅放行 https://chat.deepseek.com，将华为云 OBS 导出跳转直接转交后台无 Cookie 下载并阻断其余外部域。 */
    private boolean handleTopLevelNavigation(WebView view, Uri uri) {
        String target = uri != null ? uri.toString() : null;
        if (isTrustedChatUrl(target)) {
            return false;
        }
        if (isTrustedHuaweiObsUrl(target) && view != null && isTrustedChatUrl(view.getUrl())) {
            String ua = view.getSettings() != null ? view.getSettings().getUserAgentString() : "";
            String guessed = URLUtil.guessFileName(target, null, "application/zip");
            final String fileName = guessed != null && guessed.toLowerCase(Locale.ROOT).endsWith(".zip")
                ? guessed
                : "deepseek_data.zip";
            runOnUiThread(() ->
                Toast.makeText(MigrationWebViewActivity.this, "正在接管导出文件，请稍候...", Toast.LENGTH_SHORT).show()
            );
            executor.execute(() -> downloadHttpFile(target, ua, fileName));
            return true;
        }
        Log.w(TAG, "Blocked untrusted top-level navigation in MigrationWebViewActivity");
        return true;
    }

    /** WebView 下载监听器：接管 blob: 协议（注入 fetch+FileReader 转 Base64 回传）与普通 HTTP(S) 导出包下载。 */
    private class ExportDownloadListener implements DownloadListener {
        @Override
        public void onDownloadStart(
            String url,
            String userAgent,
            String contentDisposition,
            String mimetype,
            long contentLength
        ) {
            if (!isWebViewOnTrustedChatOrigin()) {
                Log.w(TAG, "Ignored download from untrusted WebView origin");
                return;
            }
            String guessedName = URLUtil.guessFileName(url, contentDisposition, mimetype);
            final String fileName = guessedName != null && guessedName.toLowerCase(Locale.ROOT).endsWith(".zip")
                ? guessedName
                : "deepseek_data.zip";

            if (url != null && url.startsWith("blob:")) {
                if (!url.toLowerCase(Locale.ROOT).startsWith("blob:https://chat.deepseek.com/")) {
                    Log.w(TAG, "Blocked untrusted blob download origin");
                    return;
                }
                runOnUiThread(() ->
                    Toast.makeText(MigrationWebViewActivity.this, "正在接管导出文件，请稍候...", Toast.LENGTH_SHORT).show()
                );
                String safeUrl = Uri.encode(url);
                String js = "(function(){"
                    + "fetch(decodeURIComponent('" + safeUrl + "'))"
                    + ".then(function(r){return r.blob();})"
                    + ".then(function(b){"
                    + "  var rd=new FileReader();"
                    + "  rd.onloadend=function(){"
                    + "    var s=rd.result||'';"
                    + "    var i=s.indexOf(',');"
                    + "    window.AndroidMigrationBridge.onBlobDownloaded(i>=0?s.slice(i+1):s," + org.json.JSONObject.quote(fileName) + ");"
                    + "  };"
                    + "  rd.readAsDataURL(b);"
                    + "})"
                    + ".catch(function(e){window.AndroidMigrationBridge.onBlobError(String(e));});"
                    + "})();";
                webView.evaluateJavascript(js, null);
                return;
            }

            if (!isTrustedExportDownloadUrl(url)) {
                Log.w(TAG, "Blocked untrusted HTTP download target");
                return;
            }
            runOnUiThread(() ->
                Toast.makeText(MigrationWebViewActivity.this, "正在接管导出文件，请稍候...", Toast.LENGTH_SHORT).show()
            );
            executor.execute(() -> downloadHttpFile(url, userAgent, fileName));
        }
    }

    /**
     * 在后台线程执行支持重定向追踪（最多 5 跳）、同域 Cookie 透传、Range 断点续传与进度刷新的 HTTP ZIP 下载，
     * 落盘后校验文件长度、ZIP 魔数与目录完整性，成功后发布至待导入队列。
     */
    private void downloadHttpFile(String urlStr, String userAgent, String fileName) {
        final int maxAttempts = 3;
        File partFile = PendingMigrationExports.staging(this);

        Exception lastError = null;
        for (int attempt = 1; attempt <= maxAttempts; attempt++) {
            HttpURLConnection conn = null;
            try {
                String currentUrl = urlStr;
                int redirects = 0;
                int code = 0;
                long existingBytes = partFile.exists() ? partFile.length() : 0L;

                while (true) {
                    if (!isTrustedExportDownloadUrl(currentUrl)) {
                        throw new SecurityException("Untrusted export download URL");
                    }
                    URL url = new URL(currentUrl);
                    conn = (HttpURLConnection) url.openConnection();
                    conn.setInstanceFollowRedirects(false);
                    conn.setConnectTimeout(20000);
                    conn.setReadTimeout(60000);
                    if (isTrustedChatUrl(currentUrl)) {
                        String cookies = CookieManager.getInstance().getCookie(currentUrl);
                        if (cookies != null && !cookies.isEmpty()) {
                            conn.setRequestProperty("Cookie", cookies);
                        }
                        conn.setRequestProperty("Referer", TARGET_URL);
                    }
                    if (userAgent != null && !userAgent.isEmpty()) {
                        conn.setRequestProperty("User-Agent", userAgent);
                    }
                    if (existingBytes > 0) {
                        conn.setRequestProperty("Range", "bytes=" + existingBytes + "-");
                    }
                    conn.connect();
                    code = conn.getResponseCode();
                    if (code == HttpURLConnection.HTTP_MOVED_TEMP
                        || code == HttpURLConnection.HTTP_MOVED_PERM
                        || code == HttpURLConnection.HTTP_SEE_OTHER
                        || code == 307
                        || code == 308) {
                        String location = conn.getHeaderField("Location");
                        conn.disconnect();
                        conn = null;
                        if (location == null || location.isEmpty() || redirects >= 5) {
                            throw new RuntimeException("HTTP " + code);
                        }
                        String nextUrl = new URL(url, location).toString();
                        if (!isTrustedExportDownloadUrl(nextUrl)) {
                            throw new SecurityException("Blocked redirect to untrusted download host");
                        }
                        currentUrl = nextUrl;
                        redirects++;
                        continue;
                    }
                    break;
                }

                if (code == 416 && existingBytes > 0) {
                    // Range 越界，从头重新下载
                    //noinspection ResultOfMethodCallIgnored
                    partFile.delete();
                    continue;
                }

                if (code < 200 || code >= 300) {
                    throw new RuntimeException("HTTP " + code);
                }

                boolean append = (code == HttpURLConnection.HTTP_PARTIAL && existingBytes > 0);
                if (!append) {
                    existingBytes = 0L;
                }
                long contentLen = conn.getContentLengthLong();
                long totalExpected = contentLen > 0 ? existingBytes + contentLen : -1L;

                long downloaded = existingBytes;
                long lastUiUpdate = 0L;
                try (InputStream in = conn.getInputStream();
                     FileOutputStream out = new FileOutputStream(partFile, append)) {
                    byte[] buf = new byte[16384];
                    int len;
                    while ((len = in.read(buf)) != -1) {
                        out.write(buf, 0, len);
                        downloaded += len;
                        long now = System.currentTimeMillis();
                        if (now - lastUiUpdate >= 350) {
                            lastUiUpdate = now;
                            final long cur = downloaded;
                            final long tot = totalExpected;
                            runOnUiThread(() -> {
                                if (guideView == null) return;
                                if (tot > 0) {
                                    int pct = (int) Math.min(99, (cur * 100L) / tot);
                                    guideView.setText(String.format(
                                        java.util.Locale.US,
                                        "正在下载导出包 %d%% (%.1f/%.1f MB)...",
                                        pct,
                                        cur / (1024.0 * 1024.0),
                                        tot / (1024.0 * 1024.0)
                                    ));
                                } else {
                                    guideView.setText(String.format(
                                        java.util.Locale.US,
                                        "正在下载导出包 (%.1f MB)...",
                                        cur / (1024.0 * 1024.0)
                                    ));
                                }
                            });
                        }
                    }
                }

                Log.d(TAG, "Downloaded HTTP file (attempt " + attempt + "): size=" + partFile.length()
                    + ", expected=" + totalExpected + ", type=" + conn.getContentType());

                if (totalExpected > 0 && partFile.length() < totalExpected) {
                    throw new java.io.IOException("下载不完整 (" + partFile.length() + "/" + totalExpected + ")");
                }
                if (!isZipMagic(partFile)) {
                    //noinspection ResultOfMethodCallIgnored
                    partFile.delete();
                    throw new java.io.IOException("下载到的不是有效 ZIP 导出包");
                }
                if (!isZipComplete(partFile)) {
                    //noinspection ResultOfMethodCallIgnored
                    partFile.delete();
                    throw new java.io.IOException("导出包校验不完整");
                }

                finishWithFile(partFile, fileName);
                return;
            } catch (Exception e) {
                lastError = e;
                Log.e(TAG, "downloadHttpFile attempt " + attempt + " failed");
                if (attempt < maxAttempts) {
                    final int nextAttempt = attempt + 1;
                    runOnUiThread(() -> {
                        if (guideView != null) {
                            guideView.setText("网络波动，正在自动续传重试 (" + nextAttempt + "/" + maxAttempts + ")...");
                        }
                    });
                    try {
                        Thread.sleep(1000L * attempt);
                    } catch (InterruptedException ignored) {
                        break;
                    }
                }
            } finally {
                if (conn != null) {
                    conn.disconnect();
                }
            }
        }

        //noinspection ResultOfMethodCallIgnored
        partFile.delete();
        final String errMsg = lastError != null && lastError.getMessage() != null
            ? lastError.getMessage()
            : "网络异常";
        runOnUiThread(() -> {
            if (guideView != null) {
                guideView.setText("下载未完成，请保持网络稳定后重新点击页面上的「下载」");
            }
            Toast.makeText(this, "下载接管失败（已重试3次）: " + errMsg, Toast.LENGTH_LONG).show();
        });
    }

    /** 使用 ZipFile 解析中央目录结构且至少包含 1 个条目，确保 ZIP 归档未截断损坏。 */
    private static boolean isZipComplete(File file) {
        try (java.util.zip.ZipFile zf = new java.util.zip.ZipFile(file)) {
            return zf.size() > 0;
        } catch (Exception e) {
            Log.e(TAG, "ZIP completeness check failed");
            return false;
        }
    }

    /** 读取文件前 4 个字节校验是否为标准 ZIP Local File Header 魔数（0x50 0x4B 0x03 0x04）。 */
    private static boolean isZipMagic(File file) {
        if (file == null || !file.exists() || file.length() < 4) {
            return false;
        }
        try (java.io.FileInputStream fis = new java.io.FileInputStream(file)) {
            byte[] header = new byte[4];
            if (fis.read(header) != 4) {
                return false;
            }
            return isZipMagic(header);
        } catch (Exception ignored) {
            return false;
        }
    }

    /** 校验内存字节数组头部是否为标准 ZIP 魔数（PK\x03\x04）。 */
    private static boolean isZipMagic(byte[] bytes) {
        return bytes != null
            && bytes.length >= 4
            && bytes[0] == 0x50
            && bytes[1] == 0x4B
            && bytes[2] == 0x03
            && bytes[3] == 0x04;
    }

    /** 暴露给内嵌迁移网页的 JavascriptInterface 桥，接收登录就绪、自动点击步骤、导出等待及 blob 二进制回传事件。 */
    private class MigrationJsBridge {
        @JavascriptInterface
        public void onLoggedIn() {
            if (!isWebViewOnTrustedChatOrigin()) {
                return;
            }
            Log.d(TAG, "onLoggedIn triggered, autoExportTriggered=" + autoExportTriggered);
            if (autoExportTriggered || completed) {
                return;
            }
            autoExportTriggered = true;
            mainHandler.post(() -> {
                if (webView == null || !isTrustedChatUrl(webView.getUrl())) {
                    autoExportTriggered = false;
                    return;
                }
                guideView.setText("已检测到登录，正在自动打开设置并导出...");
                runAutoExportScript(false);
            });
        }

        @JavascriptInterface
        public void onStep(String msg) {
            if (!isWebViewOnTrustedChatOrigin()) {
                return;
            }
            Log.d(TAG, "AutoExport step");
        }

        @JavascriptInterface
        public void onWaitingExport() {
            if (!isWebViewOnTrustedChatOrigin()) {
                return;
            }
            Log.d(TAG, "Waiting for DeepSeek server export to complete...");
            mainHandler.post(() ->
                guideView.setText("已触发官方导出，正在等待生成导出包（约需 1-3 分钟，生成后将自动下载）...")
            );
        }

        @JavascriptInterface
        public void onAutoExportTimeout() {
            if (!isWebViewOnTrustedChatOrigin()) {
                return;
            }
            Log.w(TAG, "AutoExport timed out");
            if (completed) {
                return;
            }
            mainHandler.post(() ->
                guideView.setText("未定位到按钮，请手动点「设置 → 数据管理 → 导出/下载」")
            );
        }

        @JavascriptInterface
        public void onBlobDownloaded(String base64Data, String fileName) {
            if (!isWebViewOnTrustedChatOrigin()) {
                Log.w(TAG, "Rejected onBlobDownloaded from untrusted WebView origin");
                return;
            }
            try {
                byte[] bytes = Base64.decode(base64Data, Base64.DEFAULT);
                Log.d(TAG, "onBlobDownloaded: bytes=" + bytes.length);
                if (!isZipMagic(bytes)) {
                    Log.e(TAG, "Blob is not a ZIP archive");
                    runOnUiThread(() ->
                        Toast.makeText(MigrationWebViewActivity.this, "导出的不是有效 ZIP 文件，请重试", Toast.LENGTH_LONG).show()
                    );
                    return;
                }
                File outFile = PendingMigrationExports.staging(MigrationWebViewActivity.this);
                try (FileOutputStream out = new FileOutputStream(outFile)) {
                    out.write(bytes);
                }
                if (!isZipComplete(outFile)) {
                    //noinspection ResultOfMethodCallIgnored
                    outFile.delete();
                    runOnUiThread(() ->
                        Toast.makeText(MigrationWebViewActivity.this, "导出包校验不完整，请重试", Toast.LENGTH_LONG).show()
                    );
                    return;
                }
                finishWithFile(outFile, fileName);
            } catch (Exception e) {
                Log.e(TAG, "onBlobDownloaded failed");
                runOnUiThread(() ->
                    Toast.makeText(MigrationWebViewActivity.this, "解析导出包失败", Toast.LENGTH_LONG).show()
                );
            }
        }

        @JavascriptInterface
        public void onBlobError(String error) {
            if (!isWebViewOnTrustedChatOrigin()) {
                return;
            }
            runOnUiThread(() ->
                Toast.makeText(MigrationWebViewActivity.this, "导出失败: " + error, Toast.LENGTH_LONG).show()
            );
        }
    }

    /** 互斥完成入口：首次调用将临时分片原子发布至 PendingMigrationExports 并结束 Activity；后续重复完成将清理自身临时文件。 */
    private synchronized void finishWithFile(File part, String fileName) throws java.io.IOException {
        if (completed) {
            // This attempt lost to another download. It owns only its own staging file.
            //noinspection ResultOfMethodCallIgnored
            part.delete();
            return;
        }
        File file = PendingMigrationExports.publish(this, part, fileName);
        completed = true;
        Intent result = new Intent();
        result.putExtra(EXTRA_FILE_PATH, file.getAbsolutePath());
        result.putExtra(EXTRA_FILE_NAME, fileName);
        setResult(RESULT_OK, result);
        runOnUiThread(this::finish);
    }

    /** 返回键优先回退内嵌网页历史栈，顶层页面返回时以取消状态退出。 */
    @Override
    public void onBackPressed() {
        if (webView != null && webView.canGoBack()) {
            webView.goBack();
            return;
        }
        setResult(RESULT_CANCELED);
        super.onBackPressed();
    }

    /** 销毁时移除登录轮询任务、立即中断后台下载线程，并从父容器摘除和销毁 WebView 防止内存泄漏。 */
    @Override
    protected void onDestroy() {
        mainHandler.removeCallbacks(loginPollTask);
        executor.shutdownNow();
        if (webView != null) {
            if (webView.getParent() instanceof ViewGroup) {
                ((ViewGroup) webView.getParent()).removeView(webView);
            }
            webView.destroy();
            webView = null;
        }
        super.onDestroy();
    }
}
