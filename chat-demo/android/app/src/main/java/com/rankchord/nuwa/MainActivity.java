package com.rankchord.nuwa;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.ActivityManager;
import android.content.ComponentCallbacks2;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.res.Configuration;
import android.graphics.Color;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.SystemClock;
import android.view.Display;
import android.view.View;
import android.view.Window;
import android.view.WindowManager;
import android.webkit.MimeTypeMap;
import android.webkit.PermissionRequest;
import android.webkit.RenderProcessGoneDetail;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebSettings;
import android.webkit.WebView;
import androidx.activity.OnBackPressedCallback;
import androidx.core.content.ContextCompat;
import androidx.core.graphics.Insets;
import androidx.core.view.ViewCompat;
import androidx.core.view.WindowCompat;
import androidx.core.view.WindowInsetsCompat;
import androidx.core.view.WindowInsetsControllerCompat;
import com.getcapacitor.BridgeActivity;
import com.getcapacitor.BridgeWebChromeClient;
import com.getcapacitor.WebViewListener;

import java.util.ArrayList;
import java.util.List;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * 模块职责：Nuwa Android 宿主主界面 Activity（继承自 Capacitor {@link BridgeActivity}），
 * 负责注册原生插件、开启高刷显示与沉浸式全面屏、调优 WebView 渲染及低内存降级策略、接管系统返回键与渲染进程崩溃自愈。
 * 调用链与依赖：作为 Android Launcher 启动入口承载前端 SPA WebView，注册并联动 {@link DeepSeekMigrationPlugin}
 * 与 {@link InAppBrowserHelper}；通过 evaluateJavascript 向前端派发 dsapp:native-resume、dsapp:low-memory 事件并调用 __NUWA_HANDLE_BACK__。
 * 核心约束：
 * 1. registerPlugin(DeepSeekMigrationPlugin.class) 必须在 super.onCreate 之前调用，否则 Capacitor Bridge 初始化时无法挂载插件；
 * 2. 低内存（<=4.6GB 物理 RAM）/旧系统/低核数机型关闭 WebView 离屏预光栅化并注入 data-low-webview 属性，降低 GPU 瓦片显存压力；
 * 3. WebView 渲染进程被系统查杀（onRenderProcessGone）时以 3 秒冷却间隔自动 recreate Activity，防止无限重启风暴；
 * 4. 文件选择器 onShowFileChooser 清洗未知扩展名为合法 MIME（或 * / *），规避老版本 WebView/Capacitor 数组越界崩溃。
 */
public class MainActivity extends BridgeActivity {
    private static final Pattern CHROME_MAJOR_PATTERN = Pattern.compile("Chrome/(\\d+)");
    private static long lastRecreateMs = 0L;

    /** Activity 创建入口：注册 Capacitor 原生桥插件，初始化高刷、全面屏 Insets、WebView 策略、返回键拦截及外链预热器。 */
    @Override
    public void onCreate(Bundle savedInstanceState) {
        registerPlugin(DeepSeekMigrationPlugin.class);
        super.onCreate(savedInstanceState);

        enableHighRefreshRate();
        setupEdgeToEdgeAndInsets();
        configureWebView();
        setupBackNavigation();
        InAppBrowserHelper.getInstance().init(getApplicationContext());
    }

    /** 注册系统返回键回调：优先询问前端 window.__NUWA_HANDLE_BACK__() 消化弹窗/抽屉，未消费时退入后台而不销毁页面。 */
    private void setupBackNavigation() {
        getOnBackPressedDispatcher().addCallback(this, new OnBackPressedCallback(true) {
            @Override
            public void handleOnBackPressed() {
                if (getBridge() == null || getBridge().getWebView() == null) {
                    moveTaskToBack(true);
                    return;
                }
                WebView webView = getBridge().getWebView();
                webView.evaluateJavascript(
                    "(function(){try{return !!(window.__NUWA_HANDLE_BACK__&&window.__NUWA_HANDLE_BACK__());}catch(e){return false;}})()",
                    value -> {
                        if (!"true".equals(value)) {
                            moveTaskToBack(true);
                        }
                    }
                );
            }
        });
    }

    /** 回到前台时向 WebView 派发 dsapp:native-resume 事件，触发待导入导出包检查、授权令牌同步与流状态恢复。 */
    @Override
    public void onResume() {
        super.onResume();
        if (getBridge() != null && getBridge().getWebView() != null) {
            getBridge().getWebView().evaluateJavascript(
                "window.dispatchEvent(new Event('dsapp:native-resume'))",
                null
            );
        }
    }

    /** 响应系统内存裁剪通知：向前端派发 dsapp:low-memory 释放内存缓存，并在紧急或后台内存压力下清理 WebView HTTP 磁盘之外的内存缓存。 */
    @Override
    @SuppressWarnings("deprecation")
    public void onTrimMemory(int level) {
        super.onTrimMemory(level);
        boolean foregroundLow = level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW
            || level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL;
        boolean backgroundPressure = level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND;
        if ((foregroundLow || backgroundPressure)
            && getBridge() != null
            && getBridge().getWebView() != null) {
            final boolean isForeground = foregroundLow;
            final boolean clearHttpCache = level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL
                || backgroundPressure;
            runOnUiThread(() -> {
                if (getBridge() != null && getBridge().getWebView() != null) {
                    WebView webView = getBridge().getWebView();
                    webView.evaluateJavascript(
                        "window.dispatchEvent(new CustomEvent('dsapp:low-memory',{detail:{foreground:"
                            + (isForeground ? "true" : "false")
                            + "}}));",
                        null
                    );
                    if (clearHttpCache) {
                        webView.clearCache(false);
                    }
                }
            });
        }
    }

    /** 同步状态栏、导航栏及根窗口背景色与图标深浅样式，消除切换深色/浅色主题时的白边闪烁。 */
    public void applySystemBarsStyle(boolean dark) {
        Window window = getWindow();
        if (window == null) {
            return;
        }
        int bg = dark ? Color.parseColor("#151517") : Color.WHITE;
        View decor = window.getDecorView();
        decor.setBackgroundColor(bg);
        View content = findViewById(android.R.id.content);
        if (content != null) {
            content.setBackgroundColor(bg);
        }
        WindowInsetsControllerCompat controller = WindowCompat.getInsetsController(window, decor);
        if (controller != null) {
            controller.setAppearanceLightStatusBars(!dark);
            controller.setAppearanceLightNavigationBars(!dark);
        }
    }

    /** 在 AI 流式生成期间动态开关屏幕常亮标志（FLAG_KEEP_SCREEN_ON）并提升 WebView 渲染进程优先级。 */
    public void setStreamKeepAliveUi(boolean active) {
        Window window = getWindow();
        if (window != null) {
            if (active) {
                window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
            } else {
                window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
            && getBridge() != null
            && getBridge().getWebView() != null) {
            try {
                if (active) {
                    getBridge().getWebView().setRendererPriorityPolicy(
                        WebView.RENDERER_PRIORITY_IMPORTANT,
                        false
                    );
                } else {
                    getBridge().getWebView().setRendererPriorityPolicy(
                        WebView.RENDERER_PRIORITY_BOUND,
                        true
                    );
                }
            } catch (Throwable ignored) {
            }
        }
    }

    /** 在保持当前物理分辨率不变的前提下匹配屏幕支持的最高刷新率模式（如 90Hz/120Hz/144Hz）。 */
    private void enableHighRefreshRate() {
        Window window = getWindow();
        if (window == null) {
            return;
        }
        Display display = getActiveDisplay();
        if (display == null) {
            return;
        }
        Display.Mode currentMode = display.getMode();
        Display.Mode[] modes = display.getSupportedModes();
        if (currentMode == null || modes == null || modes.length == 0) {
            return;
        }
        Display.Mode bestMode = currentMode;
        for (Display.Mode mode : modes) {
            if (mode.getPhysicalWidth() == currentMode.getPhysicalWidth()
                && mode.getPhysicalHeight() == currentMode.getPhysicalHeight()
                && mode.getRefreshRate() > bestMode.getRefreshRate()) {
                bestMode = mode;
            }
        }
        if (bestMode.getModeId() != currentMode.getModeId()
            || bestMode.getRefreshRate() > currentMode.getRefreshRate()) {
            WindowManager.LayoutParams lp = window.getAttributes();
            lp.preferredDisplayModeId = bestMode.getModeId();
            lp.preferredRefreshRate = bestMode.getRefreshRate();
            window.setAttributes(lp);
        }
    }

    /** 兼容 Android 11+ 与旧版 API 获取当前窗口关联的 Display 实例。 */
    @SuppressWarnings("deprecation")
    private Display getActiveDisplay() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Display d = getDisplay();
            if (d != null) {
                return d;
            }
        }
        WindowManager wm = getWindowManager();
        return wm != null ? wm.getDefaultDisplay() : null;
    }

    /** 配置沉浸式全面屏、刘海屏短边延伸以及过滤系统 IME Insets（交由前端 CSS 视口自行处理软键盘避让）。 */
    @SuppressWarnings("deprecation")
    private void setupEdgeToEdgeAndInsets() {
        Window window = getWindow();
        if (window == null) {
            return;
        }
        WindowCompat.setDecorFitsSystemWindows(window, false);
        window.setStatusBarColor(Color.TRANSPARENT);
        window.setNavigationBarColor(Color.TRANSPARENT);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.setNavigationBarContrastEnforced(false);
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            WindowManager.LayoutParams lp = window.getAttributes();
            lp.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES;
            window.setAttributes(lp);
        }

        boolean night = (getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK)
            == Configuration.UI_MODE_NIGHT_YES;
        applySystemBarsStyle(night);

        View content = findViewById(android.R.id.content);
        if (content != null) {
            ViewCompat.setOnApplyWindowInsetsListener(content, (view, windowInsets) ->
                new WindowInsetsCompat.Builder(windowInsets)
                    .setInsets(WindowInsetsCompat.Type.ime(), Insets.NONE)
                    .setVisible(WindowInsetsCompat.Type.ime(), false)
                    .build()
            );
        }
    }

    /** 配置 WebView 硬件加速、字号锁定、媒体免手势播放、麦克风权限透传、安全文件选择器及渲染进程崩溃恢复监听。 */
    @SuppressLint("SetJavaScriptEnabled")
    private void configureWebView() {
        if (getBridge() == null || getBridge().getWebView() == null) {
            return;
        }
        WebView webView = getBridge().getWebView();
        boolean debuggable = (getApplicationInfo().flags & ApplicationInfo.FLAG_DEBUGGABLE) != 0;
        WebView.setWebContentsDebuggingEnabled(debuggable);
        webView.setLayerType(View.LAYER_TYPE_HARDWARE, null);
        webView.setOverScrollMode(View.OVER_SCROLL_NEVER);

        int initialMajor = getCurrentWebViewMajorVersion(webView);
        boolean initialLowPerf = isLowPerformanceDevice(initialMajor);

        WebSettings settings = webView.getSettings();
        settings.setMediaPlaybackRequiresUserGesture(false);
        settings.setTextZoom(100);
        // 低内存 / 旧系统设备关闭离屏预光栅化，避免额外占用 GPU 瓦片显存
        settings.setOffscreenPreRaster(!initialLowPerf);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            settings.setAlgorithmicDarkeningAllowed(false);
        }

        webView.setWebChromeClient(new BridgeWebChromeClient(getBridge()) {
            @Override
            public void onPermissionRequest(final PermissionRequest request) {
                boolean wantsAudio = false;
                boolean wantsVideo = false;
                for (String res : request.getResources()) {
                    if (PermissionRequest.RESOURCE_AUDIO_CAPTURE.equals(res)) {
                        wantsAudio = true;
                    } else if (PermissionRequest.RESOURCE_VIDEO_CAPTURE.equals(res)) {
                        wantsVideo = true;
                    }
                }
                if (wantsAudio && !wantsVideo
                    && ContextCompat.checkSelfPermission(MainActivity.this, Manifest.permission.RECORD_AUDIO)
                        == PackageManager.PERMISSION_GRANTED) {
                    request.grant(request.getResources());
                    return;
                }
                super.onPermissionRequest(request);
            }

            @Override
            public boolean onShowFileChooser(
                WebView view,
                ValueCallback<Uri[]> filePathCallback,
                FileChooserParams fileChooserParams
            ) {
                FileChooserParams safeParams = sanitizeFileChooserParams(fileChooserParams);
                try {
                    return super.onShowFileChooser(view, filePathCallback, safeParams);
                } catch (Exception e) {
                    try {
                        filePathCallback.onReceiveValue(null);
                    } catch (Exception ignored) {
                    }
                    return true;
                }
            }
        });

        getBridge().addWebViewListener(new WebViewListener() {
            @Override
            public void onPageLoaded(WebView view) {
                if (view == null) {
                    return;
                }
                int major = getCurrentWebViewMajorVersion(view);
                boolean lowPerf = isLowPerformanceDevice(major);
                if (lowPerf) {
                    view.evaluateJavascript(
                        "(function(){if(!document.body)return;document.body.setAttribute('data-low-webview','true');document.body.setAttribute('data-perf-tier','low');})();",
                        null
                    );
                }
            }

            @Override
            public boolean onRenderProcessGone(WebView view, RenderProcessGoneDetail detail) {
                long now = SystemClock.elapsedRealtime();
                if (now - lastRecreateMs > 3000L) {
                    lastRecreateMs = now;
                    runOnUiThread(MainActivity.this::recreate);
                }
                return true;
            }
        });
    }

    /** 解析当前系统 Android System WebView / Chrome 内核的主版本号，失败时返回 0。 */
    private int getCurrentWebViewMajorVersion(WebView view) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                PackageInfo pkg = WebView.getCurrentWebViewPackage();
                if (pkg != null && pkg.versionName != null) {
                    int dot = pkg.versionName.indexOf('.');
                    String majorStr = dot > 0 ? pkg.versionName.substring(0, dot) : pkg.versionName;
                    return Integer.parseInt(majorStr.trim());
                }
            }
        } catch (Exception ignored) {
        }
        try {
            String ua = view.getSettings().getUserAgentString();
            if (ua != null) {
                Matcher matcher = CHROME_MAJOR_PATTERN.matcher(ua);
                if (matcher.find()) {
                    String group = matcher.group(1);
                    if (group != null) {
                        return Integer.parseInt(group);
                    }
                }
            }
        } catch (Exception ignored) {
        }
        return 0;
    }

    /** 判断当前设备是否为 ActivityManager 标记的 Low-RAM 设备或物理总内存不超过约 4GB 的机型。 */
    private boolean isLowRamDevice() {
        try {
            ActivityManager am = (ActivityManager) getSystemService(Context.ACTIVITY_SERVICE);
            if (am == null) {
                return false;
            }
            if (am.isLowRamDevice()) {
                return true;
            }
            ActivityManager.MemoryInfo info = new ActivityManager.MemoryInfo();
            am.getMemoryInfo(info);
            // 4GB 及以下物理内存机型（含 4GB 标称约 3.8-4.2GB）纳入低内存优化档位
            return info.totalMem > 0L && info.totalMem <= 4_600_000_000L;
        } catch (Exception ignored) {
            return false;
        }
    }

    /** 综合内存容量、Android 系统版本、WebView 内核版本与 CPU 核心数判定是否启用低性能档位优化。 */
    private boolean isLowPerformanceDevice(int webViewMajor) {
        if (isLowRamDevice()) {
            return true;
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return true;
        }
        if (webViewMajor > 0 && webViewMajor < 115) {
            return true;
        }
        try {
            return Runtime.getRuntime().availableProcessors() <= 4;
        } catch (Exception ignored) {
            return false;
        }
    }

    /**
     * 兼容老版本 Android/WebView：Capacitor BridgeWebChromeClient 在 acceptTypes 包含无法映射的
     * 扩展名（如 .md/.ts）时会触发 validTypes[0] 越界闪退。这里统一清洗为安全 MIME 或降级为 * / *。
     */
    private WebChromeClient.FileChooserParams sanitizeFileChooserParams(
        final WebChromeClient.FileChooserParams orig
    ) {
        if (orig == null) {
            return null;
        }
        String[] rawTypes = orig.getAcceptTypes();
        List<String> valid = new ArrayList<>();
        MimeTypeMap mtm = MimeTypeMap.getSingleton();
        if (rawTypes != null) {
            for (String raw : rawTypes) {
                if (raw == null) {
                    continue;
                }
                for (String token : raw.split(",")) {
                    String t = token.trim();
                    if (t.isEmpty()) {
                        continue;
                    }
                    if (t.startsWith(".")) {
                        String ext = t.substring(1).toLowerCase();
                        String mapped = mtm.getMimeTypeFromExtension(ext);
                        if (mapped != null && !valid.contains(mapped)) {
                            valid.add(mapped);
                        }
                    } else if (t.contains("/") && !valid.contains(t)) {
                        valid.add(t);
                    }
                }
            }
        }
        final String[] safeTypes = valid.isEmpty()
            ? new String[]{"*/*"}
            : valid.toArray(new String[0]);

        return new WebChromeClient.FileChooserParams() {
            @Override
            public int getMode() {
                return orig.getMode();
            }

            @Override
            public String[] getAcceptTypes() {
                return safeTypes;
            }

            @Override
            public boolean isCaptureEnabled() {
                return orig.isCaptureEnabled();
            }

            @Override
            public CharSequence getTitle() {
                return orig.getTitle();
            }

            @Override
            public String getFilenameHint() {
                return orig.getFilenameHint();
            }

            @Override
            public Intent createIntent() {
                Intent intent = orig.createIntent();
                if (intent == null) {
                    intent = new Intent(Intent.ACTION_GET_CONTENT);
                    intent.addCategory(Intent.CATEGORY_OPENABLE);
                }
                String type = intent.getType();
                if (type == null || type.isEmpty() || type.startsWith(".")) {
                    intent.setType("*/*");
                }
                return intent;
            }
        };
    }
}
