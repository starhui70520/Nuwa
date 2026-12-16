package com.rankchord.nuwa.nativeapp.platform;

import android.annotation.SuppressLint;
import android.app.AlertDialog;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.res.ColorStateList;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.webkit.CookieManager;
import android.webkit.DownloadListener;
import android.webkit.JavascriptInterface;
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
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.Locale;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.RejectedExecutionException;

public class MigrationWebViewActivity extends ComponentActivity {
    public static final String PREFS_NAME = PendingMigrationStore.PREFS_NAME;
    public static final String KEY_PENDING_PATH = PendingMigrationStore.KEY_PENDING_PATH;
    public static final String KEY_PENDING_NAME = PendingMigrationStore.KEY_PENDING_NAME;
    public static final String EXTRA_FILE_PATH = "filePath";
    public static final String EXTRA_FILE_NAME = "fileName";
    public static final String EXTRA_CLEAR_SESSION = "clear_session";
    public static final String EXTRA_FORCE_RE_EXPORT = "force_re_export";
    private static final String TARGET_URL = "https://chat.deepseek.com/";

    private WebView webView;
    private TextView guideView;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private final MigrationJsBridge bridge = new MigrationJsBridge();
    private PendingMigrationStore store;
    private Future<?> transfer;
    private boolean downloading;
    private boolean checkingPending = true;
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

        webView.addJavascriptInterface(bridge, "AndroidMigrationBridge");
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
        store = PendingMigrationStore.open(getApplicationContext());
        executor.execute(() -> {
            try {
                File pending = store.current(null);
                runOnUiThread(() -> {
                    if (completed || isFinishing()) return;
                    checkingPending = false;
                    if (pending == null || clearSession || forceReExport) {
                        startExport(clearSession);
                    } else {
                        // Only a user-initiated migration can reuse a package. Do not contact
                        // DeepSeek or start an automatic export before the user has chosen.
                        new AlertDialog.Builder(this)
                            .setTitle(isEn ? "Use the saved export?" : "使用本机已有的迁移包？")
                            .setMessage(isEn
                                ? "This export may belong to a different DeepSeek account. You can import it offline or download another copy."
                                : "上次保存的迁移包可能来自其他 DeepSeek 账号。可以离线导入，也可以重新下载。")
                            .setPositiveButton(isEn ? "Import saved" : "导入已有包", (dialog, which) -> finishWithFile(pending))
                            .setNegativeButton(isEn ? "Download again" : "重新下载", (dialog, which) -> startExport(false))
                            .setNeutralButton(isEn ? "Cancel" : "取消", (dialog, which) -> finish())
                            .setOnCancelListener(dialog -> finish())
                            .show();
                    }
                });
            } catch (IOException | RuntimeException e) {
                runOnUiThread(() -> {
                    if (completed || isFinishing()) return;
                    Toast.makeText(this, "无法读取本机迁移包，请检查存储空间后重试", Toast.LENGTH_LONG).show();
                    finish();
                });
            }
        });
    }

    private void startExport(boolean clearSession) {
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
        if (webView == null || completed || checkingPending || downloading) {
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
        if (webView == null || completed || checkingPending || downloading) {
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
            + "      return;"
            + "    }"
            + "    if (lastSection === 'data' || findVisibleByText([/导出所有历史对话|Export all/i], true)) {"
            + "      if (reExportPhase === 'need_click') {"
            + "        var reExpBtn = findVisibleByText([/^(重新导出|再次导出|Re-?export|Export again)$/i], true);"
            + "        if (reExpBtn && triggerClick(reExpBtn)) {"
            + "          reExportPhase = 'wait_start';"
            + "          reExportWaitTicks = 0;"
            + "          exportClicked = true;"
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
            + "        clearInterval(timer);"
            + "        window.__dsappAutoExportTimer = null;"
            + "        window.__dsappAutoExportRunning = false;"
            + "        return;"
            + "      }"
            + "      if (!exportClicked) {"
            + "        var expBtn = findVisibleByText([/^(导出数据|导出|Export Data|Export)$/i], true);"
            + "        if (expBtn && triggerClick(expBtn)) {"
            + "          exportClicked = true;"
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
            + "})();";
        webView.evaluateJavascript(js, null);
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    private class ExportDownloadListener implements DownloadListener {
        @Override
        public void onDownloadStart(String url, String userAgent, String disposition, String type, long length) {
            if (completed || checkingPending || downloading || url == null || webView == null) return;
            downloading = true;
            guideView.setText("正在接收导出包...");
            if (!url.startsWith("blob:")) {
                transfer = executor.submit(() -> downloadHttpFile(url, userAgent));
                return;
            }

            // Each synchronous bridge call must finish its disk write before JS reads the next slice.
            // A token prevents callbacks from a previous page/transfer from closing the current one.
            bridge.token = UUID.randomUUID().toString();
            mainHandler.postDelayed(blobTimeout, 90000);
            String js = "(function(){"
                + "var bridge=window.AndroidMigrationBridge,id='" + bridge.token + "';"
                + "function fail(){bridge.onBlobError(id);}"
                + "fetch(" + org.json.JSONObject.quote(url) + ").then(function(r){return r.blob();})"
                + ".then(function(b){"
                + "  var total=b.size, offset=0;"
                + "  if(!bridge.onBlobStart(id,total)){fail();return;}"
                + "  function next(){"
                + "    try{"
                + "      if(offset===total){bridge.onBlobEnd(id);return;}"
                + "      var end=Math.min(offset+" + PendingMigrationStore.BLOB_BYTES + ",total);"
                + "      var rd=new FileReader();"
                + "      rd.onload=function(){"
                + "        var s=rd.result||'',i=s.indexOf(',');"
                + "        if(i<0||!bridge.onBlobChunk(id,s.slice(i+1),end)){fail();return;}"
                + "        offset=end;setTimeout(next,0);"
                + "      };"
                + "      rd.onerror=rd.onabort=fail;"
                + "      rd.readAsDataURL(b.slice(offset,end));"
                + "    }catch(e){fail();}"
                + "  }"
                + "  next();"
                + "}).catch(fail);"
                + "})();";
            webView.evaluateJavascript(js, null);
        }
    }

    private void downloadHttpFile(String url, String userAgent) {
        try (PendingMigrationStore.Download download = store.begin()) {
            long expected = -1;
            for (int attempt = 1; ; attempt++) {
                PendingMigrationStore.checkActive();
                try {
                    expected = receiveHttp(download, url, userAgent);
                    break;
                } catch (IOException e) {
                    if (attempt >= 3 || download.failed()) throw e;
                    PendingMigrationStore.checkActive();
                    runOnUiThread(() -> guideView.setText("网络波动，正在重试下载..."));
                    Thread.sleep(1000L * attempt);
                }
            }
            verifyAndFinish(download, expected);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (IOException | RuntimeException e) {
            transferFailed();
        }
    }

    private long receiveHttp(PendingMigrationStore.Download download, String source, String userAgent)
            throws IOException {
        URL url = new URL(source);
        for (int redirects = 0; redirects <= 5; redirects++) {
            PendingMigrationStore.checkActive();
            if (!"https".equalsIgnoreCase(url.getProtocol())) throw new IOException("Unsupported download URL");
            HttpURLConnection conn = (HttpURLConnection) url.openConnection();
            try {
                conn.setInstanceFollowRedirects(false);
                conn.setConnectTimeout(20000);
                conn.setReadTimeout(60000);
                conn.setRequestProperty("Accept-Encoding", "identity");
                String host = url.getHost().toLowerCase(Locale.ROOT);
                if (host.equals("deepseek.com") || host.endsWith(".deepseek.com")) {
                    String cookies = CookieManager.getInstance().getCookie(url.toString());
                    if (!TextUtils.isEmpty(cookies)) conn.setRequestProperty("Cookie", cookies);
                    conn.setRequestProperty("Referer", TARGET_URL);
                }
                if (!TextUtils.isEmpty(userAgent)) conn.setRequestProperty("User-Agent", userAgent);
                if (download.ifRange() != null) {
                    conn.setRequestProperty("Range", "bytes=" + download.size() + "-");
                    conn.setRequestProperty("If-Range", download.ifRange());
                }
                int code = conn.getResponseCode();
                if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
                    String location = conn.getHeaderField("Location");
                    if (TextUtils.isEmpty(location)) throw new IOException("Missing redirect");
                    url = new URL(url, location);
                    continue;
                }

                long expected = download.httpResponse(code, conn.getContentLengthLong(),
                    conn.getHeaderField("Content-Range"), conn.getHeaderField("ETag"));
                try (InputStream in = conn.getInputStream()) {
                    byte[] buffer = new byte[65536];
                    int n;
                    while ((n = in.read(buffer)) != -1) {
                        download.write(buffer, n, expected);
                        progress(download.size(), expected);
                    }
                }
                if (expected >= 0 && download.size() != expected) throw new IOException("Incomplete response");
                return expected;
            } finally {
                conn.disconnect();
            }
        }
        throw new IOException("Too many redirects");
    }

    private long lastProgress;
    private final Runnable blobTimeout = () -> bridge.onBlobError(bridge.token);

    private void progress(long loaded, long total) {
        long now = SystemClock.elapsedRealtime();
        if (now - lastProgress < 350) return;
        lastProgress = now;
        runOnUiThread(() -> {
            if (completed || !downloading) return;
            if (bridge.token != null) {
                mainHandler.removeCallbacks(blobTimeout);
                mainHandler.postDelayed(blobTimeout, 90000);
            }
            guideView.setText(total > 0
                ? String.format(Locale.US, "正在接收导出包 %d%% (%.1f/%.1f MB)...",
                    (int) Math.min(99, loaded * 100.0 / total), loaded / 1048576.0, total / 1048576.0)
                : String.format(Locale.US, "正在接收导出包 (%.1f MB)...", loaded / 1048576.0));
        });
    }

    private void verifyAndFinish(PendingMigrationStore.Download download, long expected) throws IOException {
        runOnUiThread(() -> guideView.setText("正在校验导出包..."));
        File file = download.publish(expected);
        runOnUiThread(() -> finishWithFile(file));
    }

    private void transferFailed() {
        runOnUiThread(() -> {
            if (completed || isFinishing()) return;
            downloading = false;
            guideView.setText("接收或校验失败，请检查网络和存储空间，再点「下载」重试");
            Toast.makeText(this, "导出包未保存，请重试", Toast.LENGTH_LONG).show();
        });
    }

    private class MigrationJsBridge {
        @JavascriptInterface
        public void onLoggedIn() {
            mainHandler.post(() -> {
                if (autoExportTriggered || completed || downloading) return;
                autoExportTriggered = true;
                guideView.setText("已检测到登录，正在自动打开设置并导出...");
                runAutoExportScript(false);
            });
        }

        @JavascriptInterface
        public void onWaitingExport() {
            mainHandler.post(() -> {
                if (!completed && !downloading) {
                    guideView.setText("已触发官方导出，正在等待生成导出包（约需 1-3 分钟，生成后将自动下载）...");
                }
            });
        }

        @JavascriptInterface
        public void onAutoExportTimeout() {
            mainHandler.post(() -> {
                if (!completed && !downloading) guideView.setText("未定位到按钮，请手动点「设置 → 数据管理 → 导出/下载」");
            });
        }

        private volatile String token;
        // The transfer and its byte count are confined to executor, including cancellation.
        private PendingMigrationStore.Download blob;
        private long total;

        @JavascriptInterface
        public boolean onBlobStart(String id, long bytes) {
            return bytes > 0 && receive(id, null, bytes);
        }

        @JavascriptInterface
        public boolean onBlobChunk(String id, String data, long loaded) {
            return data != null && receive(id, data, loaded);
        }

        private boolean receive(String id, String data, long bytes) {
            if (id == null || !id.equals(token) || completed) return false;
            try {
                // WebView calls @JavascriptInterface on its bridge thread, never the UI thread.
                return executor.submit(() -> {
                    if (!id.equals(token) || completed) return false;
                    if (data == null) {
                        if (blob != null) return false;
                        total = bytes;
                        blob = store.begin();
                    } else {
                        if (blob == null) return false;
                        blob.writeBlob(data, bytes, total);
                        progress(bytes, total);
                    }
                    return true;
                }).get();
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                return false;
            } catch (java.util.concurrent.ExecutionException | RejectedExecutionException e) {
                return false;
            }
        }

        @JavascriptInterface
        public void onBlobEnd(String id) { end(id, true); }

        @JavascriptInterface
        public void onBlobError(String id) { end(id, false); }

        private void end(String id, boolean success) {
            if (id == null || !id.equals(token)) return;
            runOnUiThread(() -> {
                if (completed || !id.equals(token)) return;
                token = null;
                mainHandler.removeCallbacks(blobTimeout);
                transfer = executor.submit(() -> {
                    try (PendingMigrationStore.Download download = blob) {
                        blob = null;
                        if (success && download != null) verifyAndFinish(download, total);
                        else transferFailed();
                    } catch (IOException | RuntimeException e) {
                        transferFailed();
                    }
                });
            });
        }

        private void discard() {
            if (blob != null) {
                try {
                    blob.close();
                } catch (IOException ignored) {
                    // The next opening sweeps only abandoned staging files.
                }
                blob = null;
            }
        }
    }

    private void finishWithFile(File file) {
        if (completed || isFinishing()) return;
        completed = true;
        Intent result = new Intent();
        result.putExtra(EXTRA_FILE_PATH, file.getAbsolutePath());
        result.putExtra(EXTRA_FILE_NAME, PendingMigrationStore.DEFAULT_NAME);
        setResult(RESULT_OK, result);
        finish();
    }

    @Override
    protected void onDestroy() {
        completed = true;
        bridge.token = null;
        mainHandler.removeCallbacksAndMessages(null);
        if (transfer != null) transfer.cancel(true);
        // Drain pending bridge writes before closing their stream. Never wait on IO from the UI.
        executor.execute(bridge::discard);
        executor.shutdown();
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
