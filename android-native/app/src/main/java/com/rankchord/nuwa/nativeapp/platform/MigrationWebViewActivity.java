package com.rankchord.nuwa.nativeapp.platform;

import android.annotation.SuppressLint;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.res.ColorStateList;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.TextUtils;
import android.util.Base64;
import android.util.Log;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.webkit.CookieManager;
import android.webkit.DownloadListener;
import android.webkit.JavascriptInterface;
import android.webkit.URLUtil;
import android.webkit.WebChromeClient;
import android.webkit.WebSettings;
import android.webkit.WebStorage;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;

import androidx.activity.ComponentActivity;
import androidx.activity.OnBackPressedCallback;
import androidx.core.graphics.Insets;
import androidx.core.view.ViewCompat;
import androidx.core.view.WindowCompat;
import androidx.core.view.WindowInsetsCompat;
import androidx.core.view.WindowInsetsControllerCompat;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

public class MigrationWebViewActivity extends ComponentActivity {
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

    private boolean resolveDarkTheme() {
        SharedPreferences sp = getSharedPreferences("nuwa_native_settings_v2", MODE_PRIVATE);
        String mode = sp.getString("nuwa.themeMode", "system");
        if ("dark".equals(mode)) return true;
        if ("light".equals(mode)) return false;
        int night = getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
        return night == Configuration.UI_MODE_NIGHT_YES;
    }

    private boolean isEnglishLocale() {
        SharedPreferences sp = getSharedPreferences("nuwa_native_settings_v2", MODE_PRIVATE);
        return "en-US".equals(sp.getString("nuwa.locale", "zh-CN"));
    }

    private RippleDrawable createPillDrawable(int fillColor, int borderColor, float radiusDp, int rippleColor) {
        GradientDrawable bg = new GradientDrawable();
        bg.setShape(GradientDrawable.RECTANGLE);
        bg.setCornerRadius(dpF(radiusDp));
        bg.setColor(fillColor);
        if (borderColor != Color.TRANSPARENT) {
            bg.setStroke(Math.max(1, Math.round(0.8f * getResources().getDisplayMetrics().density)), borderColor);
        }
        GradientDrawable mask = new GradientDrawable();
        mask.setShape(GradientDrawable.RECTANGLE);
        mask.setCornerRadius(dpF(radiusDp));
        mask.setColor(Color.WHITE);
        return new RippleDrawable(ColorStateList.valueOf(rippleColor), bg, mask);
    }

    private TextView buildActionPill(
        String label,
        int textColor,
        int fillColor,
        int borderColor,
        int rippleColor,
        boolean bold,
        View.OnClickListener onClick
    ) {
        TextView tv = new TextView(this);
        tv.setText(label);
        tv.setTextColor(textColor);
        tv.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f);
        tv.setTypeface(Typeface.DEFAULT, bold ? Typeface.BOLD : Typeface.NORMAL);
        tv.setGravity(Gravity.CENTER);
        tv.setSingleLine(true);
        tv.setMinHeight(dp(30));
        tv.setPadding(dp(12), dp(5), dp(12), dp(5));
        tv.setBackground(createPillDrawable(fillColor, borderColor, 15f, rippleColor));
        tv.setClickable(true);
        tv.setFocusable(true);
        tv.setOnClickListener(onClick);
        return tv;
    }

    private float dpF(float value) {
        return value * getResources().getDisplayMetrics().density;
    }

    @SuppressLint("SetJavaScriptEnabled")
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        final boolean isDark = resolveDarkTheme();
        final boolean isEn = isEnglishLocale();

        // Exact Nuwa light/dark palette tokens matching NuwaTheme.kt
        final int bgSurface = isDark ? Color.parseColor("#17171A") : Color.parseColor("#FFFFFF");
        final int headerBg = isDark ? Color.parseColor("#1D1E22") : Color.parseColor("#FFFFFF");
        final int guideStripBg = isDark ? Color.parseColor("#232A38") : Color.parseColor("#F3F6FF");
        final int labelPrimary = isDark ? Color.parseColor("#F9FAFB") : Color.parseColor("#0F1115");
        final int labelSecondary = isDark ? Color.parseColor("#CFD3D6") : Color.parseColor("#525866");
        final int brandColor = isDark ? Color.parseColor("#5686FE") : Color.parseColor("#3964FE");
        final int brandText = isDark ? Color.parseColor("#679EFE") : Color.parseColor("#3964FE");
        final int controlFill = isDark ? Color.parseColor("#14FFFFFF") : Color.parseColor("#0D0F172A");
        final int controlBorder = isDark ? Color.parseColor("#1FFFFFFF") : Color.parseColor("#170F172A");
        final int toggleActiveFill = isDark ? Color.parseColor("#283142") : Color.parseColor("#EDF3FE");
        final int toggleActiveBorder = isDark ? Color.parseColor("#4868B2") : Color.parseColor("#B7C8FE");
        final int rippleColor = isDark ? Color.parseColor("#28FFFFFF") : Color.parseColor("#180F172A");

        WindowCompat.setDecorFitsSystemWindows(getWindow(), false);
        getWindow().setStatusBarColor(Color.TRANSPARENT);
        getWindow().setNavigationBarColor(Color.TRANSPARENT);
        WindowInsetsControllerCompat insetsCtrl = WindowCompat.getInsetsController(getWindow(), getWindow().getDecorView());
        if (insetsCtrl != null) {
            insetsCtrl.setAppearanceLightStatusBars(!isDark);
            insetsCtrl.setAppearanceLightNavigationBars(!isDark);
        }

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(bgSurface);
        root.setLayoutParams(new ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT
        ));

        // Top container: adaptive Nuwa sheet header + full-width guide strip + crisp hairline divider
        LinearLayout headerWrap = new LinearLayout(this);
        headerWrap.setOrientation(LinearLayout.VERTICAL);
        headerWrap.setBackgroundColor(headerBg);

        // Row 1: Native Nuwa navigation bar (34dp circular close | Title | compact capsule actions)
        LinearLayout navRow = new LinearLayout(this);
        navRow.setOrientation(LinearLayout.HORIZONTAL);
        navRow.setGravity(Gravity.CENTER_VERTICAL);
        navRow.setPadding(dp(14), dp(8), dp(14), dp(8));

        TextView closeBtn = new TextView(this);
        closeBtn.setText("✕");
        closeBtn.setTextColor(labelPrimary);
        closeBtn.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f);
        closeBtn.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        closeBtn.setGravity(Gravity.CENTER);
        closeBtn.setContentDescription(isEn ? "Close" : "关闭");
        closeBtn.setBackground(createPillDrawable(controlFill, controlBorder, 17f, rippleColor));
        closeBtn.setClickable(true);
        closeBtn.setFocusable(true);
        closeBtn.setOnClickListener(v -> {
            setResult(RESULT_CANCELED);
            finish();
        });
        LinearLayout.LayoutParams closeLp = new LinearLayout.LayoutParams(dp(34), dp(34));
        navRow.addView(closeBtn, closeLp);

        TextView titleView = new TextView(this);
        titleView.setText(isEn ? "DeepSeek Migration" : "一键迁移");
        titleView.setTextColor(labelPrimary);
        titleView.setTextSize(TypedValue.COMPLEX_UNIT_SP, 16.5f);
        titleView.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        titleView.setSingleLine(true);
        titleView.setEllipsize(TextUtils.TruncateAt.END);
        LinearLayout.LayoutParams titleLp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        titleLp.setMarginStart(dp(10));
        titleLp.setMarginEnd(dp(8));
        navRow.addView(titleView, titleLp);

        TextView switchPill = buildActionPill(
            isEn ? "Switch" : "换号",
            labelPrimary,
            controlFill,
            controlBorder,
            rippleColor,
            false,
            v -> switchAccount()
        );
        LinearLayout.LayoutParams switchLp = new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        );
        switchLp.setMarginEnd(dp(8));
        navRow.addView(switchPill, switchLp);

        TextView autoPill = buildActionPill(
            isEn ? "Auto Export" : "自动导出",
            brandText,
            toggleActiveFill,
            toggleActiveBorder,
            rippleColor,
            true,
            v -> runAutoExportScript(true)
        );
        navRow.addView(autoPill, new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ));

        headerWrap.addView(navRow, new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ));

        // Row 2: Full-width subtle status guide banner (never squished by action buttons)
        LinearLayout guideRow = new LinearLayout(this);
        guideRow.setOrientation(LinearLayout.HORIZONTAL);
        guideRow.setGravity(Gravity.CENTER_VERTICAL);
        guideRow.setBackgroundColor(guideStripBg);
        guideRow.setPadding(dp(16), dp(7), dp(16), dp(7));

        View statusDot = new View(this);
        GradientDrawable dotBg = new GradientDrawable();
        dotBg.setShape(GradientDrawable.OVAL);
        dotBg.setColor(brandColor);
        statusDot.setBackground(dotBg);
        LinearLayout.LayoutParams dotLp = new LinearLayout.LayoutParams(dp(6), dp(6));
        dotLp.setMarginEnd(dp(8));
        guideRow.addView(statusDot, dotLp);

        guideView = new TextView(this);
        guideView.setText("请先登录 DeepSeek 账号，登录成功后将自动辅助导出");
        guideView.setTextColor(labelSecondary);
        guideView.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f);
        guideView.setMaxLines(2);
        guideView.setEllipsize(TextUtils.TruncateAt.END);
        guideView.setLineSpacing(0f, 1.22f);
        guideRow.addView(guideView, new LinearLayout.LayoutParams(
            0,
            ViewGroup.LayoutParams.WRAP_CONTENT,
            1f
        ));

        headerWrap.addView(guideRow, new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ));

        View divider = new View(this);
        divider.setBackgroundColor(controlBorder);
        headerWrap.addView(divider, new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            Math.max(1, Math.round(0.75f * getResources().getDisplayMetrics().density))
        ));

        root.addView(headerWrap, new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ));

        webView = new WebView(this);
        webView.setBackgroundColor(bgSurface);
        WebView.setWebContentsDebuggingEnabled(com.rankchord.nuwa.nativeapp.BuildConfig.DEBUG);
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
            public void onPageFinished(WebView view, String url) {
                super.onPageFinished(view, url);
                if (pendingStorageClear && url != null && url.contains("deepseek.com")) {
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
                if (!autoExportTriggered) {
                    checkLoginState();
                }
            }

            @Override
            public void doUpdateVisitedHistory(WebView view, String url, boolean isReload) {
                super.doUpdateVisitedHistory(view, url, isReload);
                if (!pendingStorageClear && !autoExportTriggered) {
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

        ViewCompat.setOnApplyWindowInsetsListener(root, (v, insets) -> {
            Insets sys = insets.getInsets(WindowInsetsCompat.Type.systemBars() | WindowInsetsCompat.Type.displayCutout());
            Insets ime = insets.getInsets(WindowInsetsCompat.Type.ime());
            headerWrap.setPadding(sys.left, sys.top, sys.right, 0);
            int bottomPad = Math.max(sys.bottom, ime.bottom);
            root.setPadding(0, 0, 0, bottomPad);
            return insets;
        });

        setContentView(root);
        ViewCompat.requestApplyInsets(root);
        getOnBackPressedDispatcher().addCallback(this, new OnBackPressedCallback(true) {
            @Override
            public void handleOnBackPressed() {
                if (webView != null && webView.canGoBack()) {
                    webView.goBack();
                    return;
                }
                setResult(RESULT_CANCELED);
                finish();
            }
        });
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

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    private class ExportDownloadListener implements DownloadListener {
        @Override
        public void onDownloadStart(
            String url,
            String userAgent,
            String contentDisposition,
            String mimetype,
            long contentLength
        ) {
            String guessedName = URLUtil.guessFileName(url, contentDisposition, mimetype);
            final String fileName = guessedName != null && guessedName.toLowerCase().endsWith(".zip")
                ? guessedName
                : "deepseek_data.zip";

            runOnUiThread(() ->
                Toast.makeText(MigrationWebViewActivity.this, "正在接管导出文件，请稍候...", Toast.LENGTH_SHORT).show()
            );

            if (url != null && url.startsWith("blob:")) {
                String safeUrl = Uri.encode(url);
                // 512KB chunked Blob.slice streaming (1:1 iOS MigrationWebViewController) — constant <2MB peak RAM even on 500MB+ exports!
                String js = "(function(){"
                    + "fetch(decodeURIComponent('" + safeUrl + "'))"
                    + ".then(function(r){return r.blob();})"
                    + ".then(function(b){"
                    + "  var CHUNK=524288, total=b.size||0, offset=0, fileName=" + org.json.JSONObject.quote(fileName) + ";"
                    + "  window.AndroidMigrationBridge.onBlobStart(fileName, total);"
                    + "  function next(){"
                    + "    if(offset>=total){ window.AndroidMigrationBridge.onBlobEnd(fileName); return; }"
                    + "    var end=Math.min(offset+CHUNK, total);"
                    + "    var rd=new FileReader();"
                    + "    rd.onload=function(){"
                    + "      var s=rd.result||'';"
                    + "      var i=s.indexOf(',');"
                    + "      var b64=i>=0?s.slice(i+1):s;"
                    + "      offset=end;"
                    + "      window.AndroidMigrationBridge.onBlobChunk(b64, offset, total);"
                    + "      setTimeout(next, 0);"
                    + "    };"
                    + "    rd.onerror=function(e){ window.AndroidMigrationBridge.onBlobError(String(e)); };"
                    + "    rd.readAsDataURL(b.slice(offset, end));"
                    + "  }"
                    + "  next();"
                    + "})"
                    + ".catch(function(e){window.AndroidMigrationBridge.onBlobError(String(e));});"
                    + "})();";
                webView.evaluateJavascript(js, null);
                return;
            }

            executor.execute(() -> downloadHttpFile(url, userAgent, fileName));
        }
    }

    private void downloadHttpFile(String urlStr, String userAgent, String fileName) {
        final int maxAttempts = 3;
        File partFile = new File(getFilesDir(), "pending_migration.zip.part");
        File outFile = new File(getFilesDir(), "pending_migration.zip");
        //noinspection ResultOfMethodCallIgnored
        partFile.delete();

        Exception lastError = null;
        for (int attempt = 1; attempt <= maxAttempts; attempt++) {
            HttpURLConnection conn = null;
            try {
                String currentUrl = urlStr;
                int redirects = 0;
                int code = 0;
                long existingBytes = partFile.exists() ? partFile.length() : 0L;

                while (true) {
                    URL url = new URL(currentUrl);
                    conn = (HttpURLConnection) url.openConnection();
                    conn.setInstanceFollowRedirects(false);
                    conn.setConnectTimeout(20000);
                    conn.setReadTimeout(60000);
                    String host = url.getHost() != null ? url.getHost().toLowerCase() : "";
                    if (host.endsWith("deepseek.com")) {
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
                        currentUrl = new URL(url, location).toString();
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

                logZipSummary(partFile);
                if (outFile.exists()) {
                    //noinspection ResultOfMethodCallIgnored
                    outFile.delete();
                }
                if (!partFile.renameTo(outFile)) {
                    throw new java.io.IOException("保存导出包失败");
                }
                finishWithFile(outFile, fileName);
                return;
            } catch (Exception e) {
                lastError = e;
                Log.e(TAG, "downloadHttpFile attempt " + attempt + " failed: " + e.getMessage(), e);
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

    private static boolean isZipComplete(File file) {
        try (java.util.zip.ZipFile zf = new java.util.zip.ZipFile(file)) {
            return zf.size() > 0;
        } catch (Exception e) {
            Log.e(TAG, "isZipComplete check failed: " + e.getMessage());
            return false;
        }
    }

    private static void logZipSummary(File file) {
        try (java.util.zip.ZipFile zf = new java.util.zip.ZipFile(file)) {
            java.util.Enumeration<? extends java.util.zip.ZipEntry> entries = zf.entries();
            StringBuilder sb = new StringBuilder();
            int total = 0;
            while (entries.hasMoreElements()) {
                java.util.zip.ZipEntry e = entries.nextElement();
                if (total < 6) {
                    if (total > 0) {
                        sb.append(", ");
                    }
                    sb.append(e.getName()).append("(").append(e.getSize()).append(")");
                }
                total++;
            }
            Log.d(TAG, "ZIP summary: total=" + total + " first=[" + sb + "]");
        } catch (Exception e) {
            Log.e(TAG, "logZipSummary failed: " + e.getMessage());
        }
    }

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

    private static boolean isZipMagic(byte[] bytes) {
        return bytes != null
            && bytes.length >= 4
            && bytes[0] == 0x50
            && bytes[1] == 0x4B
            && bytes[2] == 0x03
            && bytes[3] == 0x04;
    }

    private class MigrationJsBridge {
        @JavascriptInterface
        public void onLoggedIn() {
            Log.d(TAG, "onLoggedIn triggered, autoExportTriggered=" + autoExportTriggered);
            if (autoExportTriggered || completed) {
                return;
            }
            autoExportTriggered = true;
            mainHandler.post(() -> {
                guideView.setText("已检测到登录，正在自动打开设置并导出...");
                runAutoExportScript(false);
            });
        }

        @JavascriptInterface
        public void onStep(String msg) {
            Log.d(TAG, "AutoExport step: " + msg);
        }

        @JavascriptInterface
        public void onWaitingExport() {
            Log.d(TAG, "Waiting for DeepSeek server export to complete...");
            mainHandler.post(() ->
                guideView.setText("已触发官方导出，正在等待生成导出包（约需 1-3 分钟，生成后将自动下载）...")
            );
        }

        @JavascriptInterface
        public void onAutoExportTimeout() {
            Log.w(TAG, "AutoExport timed out");
            if (completed) {
                return;
            }
            mainHandler.post(() ->
                guideView.setText("未定位到按钮，请手动点「设置 → 数据管理 → 导出/下载」")
            );
        }

        private File blobPartFile;
        private FileOutputStream blobPartStream;
        private boolean blobStreamFailed = false;
        private long lastBlobProgressMs = 0L;

        private void closeBlobPartStreamQuietly() {
            if (blobPartStream != null) {
                try {
                    blobPartStream.close();
                } catch (Exception ignored) {
                }
                blobPartStream = null;
            }
        }

        @JavascriptInterface
        public void onBlobStart(String fileName, long totalBytes) {
            executor.execute(() -> {
                closeBlobPartStreamQuietly();
                blobPartFile = new File(getFilesDir(), "pending_migration.zip.part");
                //noinspection ResultOfMethodCallIgnored
                blobPartFile.delete();
                blobStreamFailed = false;
                lastBlobProgressMs = 0L;
                try {
                    blobPartStream = new FileOutputStream(blobPartFile, false);
                } catch (Exception e) {
                    Log.e(TAG, "onBlobStart failed", e);
                    blobStreamFailed = true;
                }
            });
            runOnUiThread(() -> {
                if (guideView != null) {
                    guideView.setText("正在流式接收导出包...");
                }
            });
        }

        @JavascriptInterface
        public void onBlobChunk(String base64Chunk, long loadedBytes, long totalBytes) {
            long now = System.currentTimeMillis();
            if (now - lastBlobProgressMs >= 160L) {
                lastBlobProgressMs = now;
                runOnUiThread(() -> {
                    if (guideView == null) return;
                    double curMb = loadedBytes / (1024.0 * 1024.0);
                    if (totalBytes > 0) {
                        int pct = (int) Math.min(99L, (loadedBytes * 100L) / totalBytes);
                        double totMb = totalBytes / (1024.0 * 1024.0);
                        guideView.setText(String.format(java.util.Locale.US, "正在接收导出包 %d%% (%.1f/%.1f MB)...", pct, curMb, totMb));
                    } else {
                        guideView.setText(String.format(java.util.Locale.US, "正在接收导出包 (%.1f MB)...", curMb));
                    }
                });
            }
            executor.execute(() -> {
                if (blobStreamFailed || blobPartStream == null) return;
                try {
                    byte[] chunk = Base64.decode(base64Chunk, Base64.DEFAULT);
                    blobPartStream.write(chunk);
                } catch (Exception e) {
                    Log.e(TAG, "onBlobChunk write failed", e);
                    blobStreamFailed = true;
                }
            });
        }

        @JavascriptInterface
        public void onBlobEnd(String fileName) {
            executor.execute(() -> {
                closeBlobPartStreamQuietly();
                File part = blobPartFile;
                blobPartFile = null;
                if (blobStreamFailed || part == null || !part.exists()) {
                    if (part != null) {
                        //noinspection ResultOfMethodCallIgnored
                        part.delete();
                    }
                    runOnUiThread(() -> {
                        if (guideView != null) guideView.setText("解析导出包失败");
                        Toast.makeText(MigrationWebViewActivity.this, "解析导出包失败，请重试", Toast.LENGTH_LONG).show();
                    });
                    return;
                }
                if (!isZipMagic(part) || !isZipComplete(part)) {
                    //noinspection ResultOfMethodCallIgnored
                    part.delete();
                    runOnUiThread(() -> {
                        if (guideView != null) guideView.setText("导出的不是有效 ZIP 文件，请重试");
                        Toast.makeText(MigrationWebViewActivity.this, "导出的不是有效 ZIP 文件，请重试", Toast.LENGTH_LONG).show();
                    });
                    return;
                }
                File outFile = new File(getFilesDir(), "pending_migration.zip");
                if (outFile.exists()) {
                    //noinspection ResultOfMethodCallIgnored
                    outFile.delete();
                }
                if (!part.renameTo(outFile)) {
                    //noinspection ResultOfMethodCallIgnored
                    part.delete();
                    runOnUiThread(() ->
                        Toast.makeText(MigrationWebViewActivity.this, "保存导出包失败", Toast.LENGTH_LONG).show()
                    );
                    return;
                }
                String safeName = (fileName != null && fileName.toLowerCase().endsWith(".zip")) ? fileName : "deepseek_data.zip";
                finishWithFile(outFile, safeName);
            });
        }

        @JavascriptInterface
        public void onBlobDownloaded(String base64Data, String fileName) {
            executor.execute(() -> {
                try {
                    byte[] bytes = Base64.decode(base64Data, Base64.DEFAULT);
                    if (!isZipMagic(bytes)) {
                        runOnUiThread(() ->
                            Toast.makeText(MigrationWebViewActivity.this, "导出的不是有效 ZIP 文件，请重试", Toast.LENGTH_LONG).show()
                        );
                        return;
                    }
                    File outFile = new File(getFilesDir(), "pending_migration.zip");
                    try (FileOutputStream out = new FileOutputStream(outFile)) {
                        out.write(bytes);
                    }
                    finishWithFile(outFile, fileName);
                } catch (Exception e) {
                    Log.e(TAG, "onBlobDownloaded failed", e);
                    runOnUiThread(() ->
                        Toast.makeText(MigrationWebViewActivity.this, "解析导出包失败", Toast.LENGTH_LONG).show()
                    );
                }
            });
        }

        @JavascriptInterface
        public void onBlobError(String error) {
            runOnUiThread(() ->
                Toast.makeText(MigrationWebViewActivity.this, "导出失败: " + error, Toast.LENGTH_LONG).show()
            );
        }
    }

    private synchronized void finishWithFile(File file, String fileName) {
        if (completed) {
            return;
        }
        completed = true;
        // 持久化待导入标记，避免系统回收或重启 MainActivity 时丢失回调
        SharedPreferences prefs = getSharedPreferences(PREFS_NAME, MODE_PRIVATE);
        prefs.edit()
            .putString(KEY_PENDING_PATH, file.getAbsolutePath())
            .putString(KEY_PENDING_NAME, fileName)
            .apply();

        Intent result = new Intent();
        result.putExtra(EXTRA_FILE_PATH, file.getAbsolutePath());
        result.putExtra(EXTRA_FILE_NAME, fileName);
        setResult(RESULT_OK, result);
        runOnUiThread(this::finish);
    }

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
