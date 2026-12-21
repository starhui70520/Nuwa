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
import android.text.TextUtils;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.webkit.CookieManager;
import android.webkit.DownloadListener;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceRequest;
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
import java.util.Locale;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * 模块职责：DeepSeek 网页端历史对话“一键迁移”宿主 Activity，内嵌受控安全 WebView 引导用户登录 {@code chat.deepseek.com}，自动辅助触发官方数据导出并安全接收/校验备份 ZIP 包回传主界面导入。
 * 调用链与依赖：由 {@link com.rankchord.nuwa.nativeapp.MainActivity} 通过 {@code StartActivityForResult} 拉起；协调 {@link MigrationPolicy}、{@link MigrationPageScripts}、{@link MigrationTransfer}、{@link PendingMigrationStore} 与 {@link DeepSeekWebSession}。
 * 核心约束：
 * 1. **WebView 最小权限硬化**：禁用文件访问（{@code setAllowFileAccess(false)}）、内容提供者访问、自动弹窗与混合内容，且不挂载任何 {@code @JavascriptInterface}；主框架导航严格锁定在 {@code *.deepseek.com}。
 * 2. **每次导航单次密钥隔离**：每次主页面开始加载均重新生成随机 {@code documentKey} 并使旧传输作废；{@link DownloadListener} 触发时必须先经 {@link MigrationPageScripts#claim} 验证该 URL 确由当前已授权顶层文档点击产生，防止子框架诱导下载。
 * 3. **离线残留包用户确认门禁**：启动时若检测到本机存在上次未完成导入的迁移包，必须先弹窗由用户明确选择“离线导入已有包”或“重新下载”，绝不在用户选择前自动联网或静默导入可能属于其他账号的包。
 */
public class MigrationWebViewActivity extends ComponentActivity {
    public static final String PREFS_NAME = PendingMigrationStore.PREFS_NAME;
    public static final String KEY_PENDING_PATH = PendingMigrationStore.KEY_PENDING_PATH;
    public static final String KEY_PENDING_NAME = PendingMigrationStore.KEY_PENDING_NAME;
    public static final String EXTRA_FILE_PATH = "filePath";
    public static final String EXTRA_FILE_NAME = "fileName";
    public static final String EXTRA_CLEAR_SESSION = "clear_session";
    public static final String EXTRA_FORCE_RE_EXPORT = "force_re_export";
    private static final String TARGET_URL = MigrationPolicy.HOME;

    private WebView webView;
    private TextView guideView;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private String documentKey;
    private boolean pageReady;
    private PendingMigrationStore store;
    private MigrationTransfer transfer;
    private boolean checkingPending = true;
    private volatile boolean completed = false;
    private volatile boolean autoExportTriggered = false;
    private volatile boolean pendingStorageClear = false;
    private volatile boolean forceReExport = false;

    private final Runnable loginPollTask = new Runnable() {
        @Override
        public void run() {
            if (completed || webView == null) {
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
        String mode = sp.getString("nuwa.themePreference", "system");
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

    /** 初始化自适应明暗主题导航头、安全硬化 WebView、窗口边衬处理，并异步检查本机是否存在待恢复的历史迁移包。 */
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
        settings.setAllowContentAccess(false);
        settings.setJavaScriptCanOpenWindowsAutomatically(false);
        settings.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);

        CookieManager cookieManager = CookieManager.getInstance();
        cookieManager.setAcceptCookie(true);
        cookieManager.setAcceptThirdPartyCookies(webView, true);

        webView.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                if (!request.isForMainFrame()) return false;
                String url = request.getUrl().toString();
                return !MigrationPolicy.serviceUrl(url) && !MigrationPolicy.permitsBlob(url);
            }

            @Override
            public void onPageStarted(WebView view, String url, android.graphics.Bitmap icon) {
                invalidatePage();
                if (!MigrationPolicy.serviceUrl(url)) {
                    view.stopLoading();
                    return;
                }
                if (MigrationPolicy.chatPage(url)) {
                    documentKey = "migration_" + UUID.randomUUID().toString().replace("-", "");
                }
            }

            @Override
            public void onPageFinished(WebView view, String url) {
                final String key = documentKey;
                if (!currentPage(key) || !MigrationPolicy.chatPage(url) || !url.equals(view.getUrl())) return;
                if (pendingStorageClear) {
                    pendingStorageClear = false;
                    view.evaluateJavascript(MigrationPageScripts.clearSession(), null);
                    return;
                }
                view.evaluateJavascript(MigrationPageScripts.install(key), result -> {
                    if (!currentPage(key) || !"true".equals(result)) return;
                    pageReady = true;
                    checkLoginState();
                });
            }

            @Override
            public void doUpdateVisitedHistory(WebView view, String url, boolean isReload) {
                if (!MigrationPolicy.chatPage(url)) {
                    invalidatePage();
                } else {
                    checkLoginState();
                }
            }

            @Override
            public boolean onRenderProcessGone(WebView view, android.webkit.RenderProcessGoneDetail detail) {
                invalidatePage();
                finish();
                return true;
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

    /** 清除当前聊天站点存储与登录 Cookie，重新加载首页以供用户切换另一个 DeepSeek 账号导出。 */
    private void switchAccount() {
        if (webView == null || completed || checkingPending || transfer != null) {
            return;
        }
        autoExportTriggered = false;
        forceReExport = false;
        mainHandler.removeCallbacks(loginPollTask);
        guideView.setText("正在切换账号，请登录新的 DeepSeek 账号");
        invalidatePage();
        startExport(true);
    }

    private void clearDeepSeekSession(Runnable afterClear) {
        pendingStorageClear = true;
        WebStorage.getInstance().deleteOrigin(MigrationPolicy.CHAT_ORIGIN);
        DeepSeekWebSession.clearChatCookies(() -> mainHandler.post(afterClear));
    }

    private boolean currentPage(String key) {
        return !completed && !isFinishing() && webView != null && key != null && key.equals(documentKey)
            && MigrationPolicy.chatPage(webView.getUrl());
    }

    private void invalidatePage() {
        pageReady = false;
        documentKey = null;
        autoExportTriggered = false;
        cancelTransfer();
    }

    private void checkLoginState() {
        final String key = documentKey;
        if (!pageReady || !currentPage(key) || pendingStorageClear || checkingPending || transfer != null) return;
        webView.evaluateJavascript(MigrationPageScripts.status(key), result -> {
            if (!currentPage(key) || transfer != null || pendingStorageClear) return;
            if ("\"logged-in\"".equals(result) && !autoExportTriggered) {
                guideView.setText("已检测到登录，正在自动打开设置并导出...");
                runAutoExportScript(false);
            } else if ("\"waiting\"".equals(result)) {
                guideView.setText("已触发官方导出，正在等待生成导出包（约需 1-3 分钟，生成后将自动下载）...");
            } else if ("\"timeout\"".equals(result)) {
                guideView.setText("未定位到按钮，请手动点「设置 → 数据管理 → 导出/下载」");
            }
        });
    }

    private void runAutoExportScript(boolean manualTrigger) {
        final String key = documentKey;
        if (!pageReady || !currentPage(key) || checkingPending || pendingStorageClear || transfer != null) return;
        autoExportTriggered = true;
        if (manualTrigger) guideView.setText("正在尝试自动点击导出，请稍候...");
        webView.evaluateJavascript(MigrationPageScripts.automate(key, manualTrigger, forceReExport), null);
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    /** 拦截 WebView 下载事件，经顶层文档单次认领与安全策略校验通过后，分发至 Blob 分片流或 HTTPS 直连传输器。 */
    private final class ExportDownloadListener implements DownloadListener {
        @Override
        public void onDownloadStart(String url, String userAgent, String disposition, String type, long length) {
            final String key = documentKey;
            if (!currentPage(key) || !pageReady || checkingPending || pendingStorageClear || transfer != null) return;
            if (!MigrationPolicy.serviceUrl(url) && !MigrationPolicy.permitsBlob(url)) return;
            final String quoted = org.json.JSONObject.quote(url);
            // DownloadListener itself has no initiating-frame information. Require the very same link
            // to have been observed in the authorized top document before admitting any bytes.
            webView.evaluateJavascript(MigrationPageScripts.claim(key, quoted), result -> {
                if (!currentPage(key) || transfer != null || pendingStorageClear ||
                    !MigrationPolicy.permitsDownload(webView.getUrl(), "true".equals(result), url, length)) return;
                guideView.setText("正在接收导出包...");
                MigrationTransfer next = new MigrationTransfer(store, executor, listener);
                transfer = next;
                if (MigrationPolicy.permitsBlob(url)) {
                    armTimeout();
                    webView.evaluateJavascript(MigrationPageScripts.beginBlob(key, quoted), started -> {
                        if (transfer != next) return;
                        if (currentPage(key) && "true".equals(started)) pull(next, false);
                        else transferFailed(next);
                    });
                } else {
                    next.startHttp(url, userAgent);
                }
            });
        }
    }

    private final Runnable blobTimeout = () -> transferFailed(transfer);

    private void armTimeout() {
        mainHandler.removeCallbacks(blobTimeout);
        mainHandler.postDelayed(blobTimeout, 90_000);
    }

    private void pull(MigrationTransfer sender, boolean acknowledge) {
        final String key = documentKey;
        if (transfer != sender || !currentPage(key)) return;
        webView.evaluateJavascript(MigrationPageScripts.pull(key, acknowledge), reply -> {
            if (transfer != sender || !currentPage(key)) return;
            if ("null".equals(reply)) {
                mainHandler.postDelayed(() -> pull(sender, false), 16);
            } else if (reply == null || "false".equals(reply)) {
                transferFailed(sender);
            } else {
                sender.receiveBlob(reply);
            }
        });
    }

    private void cancelTransfer() {
        mainHandler.removeCallbacks(blobTimeout);
        MigrationTransfer previous = transfer;
        transfer = null;
        if (previous != null) previous.cancel();
    }

    private void transferFailed(MigrationTransfer sender) {
        if (transfer == null || transfer != sender || completed || isFinishing()) return;
        cancelTransfer();
        if (currentPage(documentKey)) webView.evaluateJavascript(MigrationPageScripts.disposeBlob(documentKey), null);
        guideView.setText("接收或校验失败，请检查网络和存储空间，再点「下载」重试");
        Toast.makeText(this, "导出包未保存，请重试", Toast.LENGTH_LONG).show();
    }

    private final MigrationTransfer.Listener listener = new MigrationTransfer.Listener() {
        @Override public void progress(MigrationTransfer sender, long loaded, long total) {
            mainHandler.post(() -> {
                if (transfer != sender || !currentPage(documentKey)) return;
                guideView.setText(total > 0
                    ? String.format(Locale.US, "正在接收导出包 %d%% (%.1f/%.1f MB)...",
                        (int) Math.min(99, loaded * 100.0 / total), loaded / 1048576.0, total / 1048576.0)
                    : String.format(Locale.US, "正在接收导出包 (%.1f MB)...", loaded / 1048576.0));
            });
        }

        @Override public void nextChunk(MigrationTransfer sender) {
            mainHandler.post(() -> {
                if (transfer != sender || !currentPage(documentKey)) return;
                armTimeout();
                pull(sender, true);
            });
        }

        @Override public void verifying(MigrationTransfer sender) {
            mainHandler.post(() -> {
                if (transfer != sender || !currentPage(documentKey)) return;
                mainHandler.removeCallbacks(blobTimeout);
                guideView.setText("正在校验导出包...");
            });
        }

        @Override public void failed(MigrationTransfer sender) {
            mainHandler.post(() -> transferFailed(sender));
        }

        @Override public void saved(MigrationTransfer sender, File archive) {
            mainHandler.post(() -> {
                if (transfer == sender && currentPage(documentKey)) {
                    transfer = null;
                    finishWithFile(archive);
                }
            });
        }
    };

    private void finishWithFile(File file) {
        if (completed || isFinishing()) return;
        completed = true;
        Intent result = new Intent();
        result.putExtra(EXTRA_FILE_PATH, file.getAbsolutePath());
        result.putExtra(EXTRA_FILE_NAME, PendingMigrationStore.DEFAULT_NAME);
        setResult(RESULT_OK, result);
        finish();
    }

    /**
     * The manifest keeps this Activity alive across display/configuration changes so an
     * in-flight WebView export is not cancelled by a transient rotation. Re-apply the
     * window insets and ask WebView to relayout after the new bounds arrive.
     */
    @Override
    public void onConfigurationChanged(Configuration newConfig) {
        super.onConfigurationChanged(newConfig);
        if (webView != null) webView.requestLayout();
        ViewCompat.requestApplyInsets(getWindow().getDecorView());
    }

    /** 销毁时置位完成屏障、取消在途传输、清空主线程回调与单线程执行器，并彻底剥离销毁 WebView 防止内存泄漏。 */
    @Override
    protected void onDestroy() {
        completed = true;
        invalidatePage();
        mainHandler.removeCallbacksAndMessages(null);
        executor.shutdown();
        if (webView != null) {
            webView.setDownloadListener(null);
            if (webView.getParent() instanceof ViewGroup) {
                ((ViewGroup) webView.getParent()).removeView(webView);
            }
            webView.destroy();
            webView = null;
        }
        super.onDestroy();
    }
}
