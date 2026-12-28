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
import android.os.Build;
import android.os.Bundle;
import android.text.TextUtils;
import android.util.Base64;
import android.util.Log;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.view.ViewParent;
import android.webkit.CookieManager;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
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

import com.rankchord.nuwa.nativeapp.data.NuwaSecretVault;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Locale;
import java.util.TimeZone;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.RejectedExecutionException;

/**
 * 模块职责：DeepSeek 开放平台（{@code https://platform.deepseek.com}）OAuth 2.0 + PKCE（S256）网页授权登录 Activity，完成授权码拦截、令牌换取与 AndroidKeyStore 加密回传。
 * 调用链与依赖：由 {@link com.rankchord.nuwa.nativeapp.MainActivity} 通过 {@code StartActivityForResult} 启动；通过 {@link DeepSeekWebSession} 绑定隔离的 {@code nuwa_deepseek_oauth} WebView Profile，并通过 {@link NuwaSecretVault#encrypt} 密封获得的令牌后经 Activity Result 单次移交。
 * 核心约束：
 * 1. 每次初始化均使用 {@link SecureRandom} 生成全新的 256 位随机 `verifier`、`state` 与随机本地回调端口 `http://127.0.0.1:<port>/oauth/callback`（不开启任何真实本地监听端口，仅在 WebView `shouldOverrideUrlLoading` 中纯内存拦截防本机其他进程嗅探），并严格校验 `authorize_url` 前缀与回调 `state` 一致性。
 * 2. 换取到的 `dshToken` 严禁以明文写入 SharedPreferences 共享信箱——必须立即经 {@link NuwaSecretVault#encrypt} 加密后仅通过单次 `Intent` 结果返回调用方；若用户在未完成前关闭页面，自动在 `onDestroy` 中异步发送 `auth_cancel` 作废本次授权会话。
 */
public class PlatformAuthActivity extends ComponentActivity {
    private static final String TAG = "DSAPP_PLATFORM_AUTH";
    private static final String CLIENT_VERSION = "0.2.2";
    public static final String AUTH_PREFS = "dsapp_platform_auth";
    public static final String KEY_DEVICE_ID = "device_id";
    public static final String KEY_PENDING_TOKEN = "pending_token";
    public static final String KEY_PENDING_LABEL = "pending_label";
    public static final String KEY_PENDING_EMAIL = "pending_email";
    private static final String PLATFORM_ORIGIN = "https://platform.deepseek.com";
    private static final int MAX_ERROR_BODY_BYTES = 4096;
    private static final int MAX_SUCCESS_BODY_BYTES = 256 * 1024;

    private WebView webView;
    private CookieManager loginCookies;
    private TextView statusView;
    private final ExecutorService executor = Executors.newSingleThreadExecutor();
    private volatile boolean completed = false;
    private volatile boolean exchanging = false;

    private String verifier;
    private String state;
    private String redirectUri;
    private String authorizeId;

    private boolean resolveDarkTheme() {
        SharedPreferences sp = getSharedPreferences("nuwa_native_settings_v2", MODE_PRIVATE);
        String mode = sp.getString("nuwa.themePreference", "system");
        if ("dark".equals(mode)) return true;
        if ("light".equals(mode)) return false;
        int night = getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
        return night == Configuration.UI_MODE_NIGHT_YES;
    }

    private RippleDrawable createPillDrawable(int fillColor, int borderColor, float radiusDp, int rippleColor) {
        GradientDrawable bg = new GradientDrawable();
        bg.setShape(GradientDrawable.RECTANGLE);
        bg.setCornerRadius(radiusDp * getResources().getDisplayMetrics().density);
        bg.setColor(fillColor);
        if (borderColor != Color.TRANSPARENT) {
            bg.setStroke(Math.max(1, Math.round(0.8f * getResources().getDisplayMetrics().density)), borderColor);
        }
        GradientDrawable mask = new GradientDrawable();
        mask.setShape(GradientDrawable.RECTANGLE);
        mask.setCornerRadius(radiusDp * getResources().getDisplayMetrics().density);
        mask.setColor(Color.WHITE);
        return new RippleDrawable(ColorStateList.valueOf(rippleColor), bg, mask);
    }

    /** 初始化独立 Profile WebView（剥离 UA 中的 `; wv` 标记以兼容 Google 等第三方 OAuth 登录）、清理历史残留登录态并启动 PKCE 握手。 */
    @SuppressLint("SetJavaScriptEnabled")
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        final boolean isDark = resolveDarkTheme();
        final int bgSurface = isDark ? Color.parseColor("#17171A") : Color.parseColor("#FFFFFF");
        final int headerBg = isDark ? Color.parseColor("#1D1E22") : Color.parseColor("#FFFFFF");
        final int guideStripBg = isDark ? Color.parseColor("#232A38") : Color.parseColor("#F3F6FF");
        final int labelPrimary = isDark ? Color.parseColor("#F9FAFB") : Color.parseColor("#0F1115");
        final int labelSecondary = isDark ? Color.parseColor("#CFD3D6") : Color.parseColor("#525866");
        final int brandColor = isDark ? Color.parseColor("#5686FE") : Color.parseColor("#3964FE");
        final int controlFill = isDark ? Color.parseColor("#14FFFFFF") : Color.parseColor("#0D0F172A");
        final int controlBorder = isDark ? Color.parseColor("#1FFFFFFF") : Color.parseColor("#170F172A");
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

        LinearLayout headerWrap = new LinearLayout(this);
        headerWrap.setOrientation(LinearLayout.VERTICAL);
        headerWrap.setBackgroundColor(headerBg);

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
        closeBtn.setContentDescription("关闭");
        closeBtn.setBackground(createPillDrawable(controlFill, controlBorder, 17f, rippleColor));
        closeBtn.setClickable(true);
        closeBtn.setFocusable(true);
        closeBtn.setOnClickListener(v -> {
            setResult(RESULT_CANCELED);
            finish();
        });
        navRow.addView(closeBtn, new LinearLayout.LayoutParams(dp(34), dp(34)));

        TextView titleView = new TextView(this);
        titleView.setText("DeepSeek 账号登录");
        titleView.setTextColor(labelPrimary);
        titleView.setTextSize(TypedValue.COMPLEX_UNIT_SP, 16.5f);
        titleView.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        titleView.setSingleLine(true);
        titleView.setEllipsize(TextUtils.TruncateAt.END);
        LinearLayout.LayoutParams titleLp = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        titleLp.setMarginStart(dp(10));
        navRow.addView(titleView, titleLp);

        headerWrap.addView(navRow, new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ));

        LinearLayout statusRow = new LinearLayout(this);
        statusRow.setOrientation(LinearLayout.HORIZONTAL);
        statusRow.setGravity(Gravity.CENTER_VERTICAL);
        statusRow.setBackgroundColor(guideStripBg);
        statusRow.setPadding(dp(16), dp(7), dp(16), dp(7));

        View dot = new View(this);
        GradientDrawable dotBg = new GradientDrawable();
        dotBg.setShape(GradientDrawable.OVAL);
        dotBg.setColor(brandColor);
        dot.setBackground(dotBg);
        LinearLayout.LayoutParams dotLp = new LinearLayout.LayoutParams(dp(6), dp(6));
        dotLp.setMarginEnd(dp(8));
        statusRow.addView(dot, dotLp);

        statusView = new TextView(this);
        statusView.setText("正在连接 DeepSeek 开放平台...");
        statusView.setTextColor(labelSecondary);
        statusView.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f);
        statusView.setSingleLine(true);
        statusView.setEllipsize(TextUtils.TruncateAt.END);
        statusRow.addView(statusView, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        headerWrap.addView(statusRow, new LinearLayout.LayoutParams(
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
        try {
            loginCookies = DeepSeekWebSession.attach(webView);
        } catch (RuntimeException error) {
            Toast.makeText(this, "无法初始化独立登录环境，请更新系统 WebView 后重试", Toast.LENGTH_LONG).show();
            finish();
            return;
        }
        webView.setBackgroundColor(bgSurface);
        WebView.setWebContentsDebuggingEnabled(com.rankchord.nuwa.nativeapp.BuildConfig.DEBUG);
        WebSettings settings = webView.getSettings();
        settings.setJavaScriptEnabled(true);
        settings.setDomStorageEnabled(true);
        settings.setDatabaseEnabled(true);
        settings.setAllowFileAccess(false);
        settings.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        // 去掉 WebView "; wv" 标记，避免 Google OAuth 等第三方登录被拦截
        String ua = settings.getUserAgentString();
        if (ua != null) {
            settings.setUserAgentString(ua.replace("; wv)", ")").replace("; wv", ""));
        }

        loginCookies.setAcceptCookie(true);
        loginCookies.setAcceptThirdPartyCookies(webView, true);

        webView.setWebChromeClient(new WebChromeClient());
        webView.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                return handleIntercept(request.getUrl().toString());
            }

            @Override
            @SuppressWarnings("deprecation")
            public boolean shouldOverrideUrlLoading(WebView view, String url) {
                return handleIntercept(url);
            }

            @Override
            public void onPageFinished(WebView view, String url) {
                loginCookies.flush();
            }
        });

        root.addView(webView, new LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            0,
            1f
        ));

        ViewCompat.setOnApplyWindowInsetsListener(root, (v, insets) -> {
            Insets sys = insets.getInsets(WindowInsetsCompat.Type.systemBars() | WindowInsetsCompat.Type.displayCutout());
            Insets ime = insets.getInsets(WindowInsetsCompat.Type.ime());
            headerWrap.setPadding(sys.left, sys.top, sys.right, 0);
            root.setPadding(0, 0, 0, Math.max(sys.bottom, ime.bottom));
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
        try {
            DeepSeekWebSession.clearLogin(() -> {
                if (!isFinishing() && !isDestroyed()) startPkceInit();
            });
        } catch (RuntimeException error) {
            statusView.setText("登录环境清理失败，请关闭后重试");
        }
    }

    public static String platformWireLocale() {
        String lang = Locale.getDefault().getLanguage();
        return lang != null && lang.toLowerCase(Locale.ROOT).startsWith("zh") ? "zh_CN" : "en_US";
    }

    /** 向 DeepSeek 开放平台认证请求注入客户端平台、版本号、语言与时区偏移协议头（亦供退登接口复用）。 */
    public static void applyPlatformClientHeaders(HttpURLConnection conn) {
        int offsetSeconds = TimeZone.getDefault().getOffset(System.currentTimeMillis()) / 1000;
        conn.setRequestProperty("x-client-bundle-id", "");
        conn.setRequestProperty("x-client-platform", "web");
        conn.setRequestProperty("x-client-version", CLIENT_VERSION);
        conn.setRequestProperty("x-client-locale", platformWireLocale());
        conn.setRequestProperty("x-client-timezone-offset", String.valueOf(offsetSeconds));
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    private String randomBase64Url(int byteCount) {
        byte[] bytes = new byte[byteCount];
        new SecureRandom().nextBytes(bytes);
        return Base64.encodeToString(bytes, Base64.URL_SAFE | Base64.NO_WRAP | Base64.NO_PADDING);
    }

    private String sha256Base64Url(String input) throws Exception {
        MessageDigest digest = MessageDigest.getInstance("SHA-256");
        byte[] hash = digest.digest(input.getBytes(StandardCharsets.US_ASCII));
        return Base64.encodeToString(hash, Base64.URL_SAFE | Base64.NO_WRAP | Base64.NO_PADDING);
    }

    private String getOrCreateDeviceId() {
        SharedPreferences prefs = getSharedPreferences(AUTH_PREFS, MODE_PRIVATE);
        String id = prefs.getString(KEY_DEVICE_ID, null);
        if (id == null || id.isEmpty()) {
            id = UUID.randomUUID().toString();
            prefs.edit().putString(KEY_DEVICE_ID, id).apply();
        }
        return id;
    }

    private boolean canScheduleWork() {
        return !completed && !isFinishing() && !isDestroyed() && !executor.isShutdown();
    }

    /** 在后台线程生成 PKCE S256 挑战码并调用 `auth_init` 获取授权页地址，校验同源前缀后驱动 WebView 加载。 */
    private void startPkceInit() {
        if (!canScheduleWork()) {
            return;
        }
        try {
            executor.execute(() -> {
                if (!canScheduleWork()) {
                    return;
                }
                try {
                    verifier = randomBase64Url(32);
                    state = randomBase64Url(32);
                    String challenge = sha256Base64Url(verifier);
                    int port = 30000 + new SecureRandom().nextInt(25000);
                    redirectUri = "http://127.0.0.1:" + port + "/oauth/callback";

                    JSONObject reqBody = new JSONObject();
                    reqBody.put("code_challenge", challenge);
                    reqBody.put("code_challenge_method", "S256");
                    reqBody.put("state", state);
                    reqBody.put("redirect_uri", redirectUri);
                    reqBody.put("locale", platformWireLocale());
                    reqBody.put("login_source", "web");

                    JSONObject bizData = postPlatform("auth_init", reqBody);
                    String authUrl = bizData.getString("authorize_url");
                    authorizeId = bizData.getString("authorize_id");

                    if (!authUrl.startsWith(PLATFORM_ORIGIN + "/dsh/authorize")) {
                        throw new IllegalStateException("Unexpected authorize_url");
                    }

                    runOnUiThread(() -> {
                        if (completed || isFinishing() || isDestroyed()) {
                            return;
                        }
                        statusView.setText("请登录并授权 Nuwa 使用你的 DeepSeek API 账号");
                        if (webView != null) {
                            webView.loadUrl(authUrl);
                        }
                    });
                } catch (Exception e) {
                    Log.e(TAG, "auth_init failed", e);
                    runOnUiThread(() -> {
                        if (completed || isFinishing() || isDestroyed()) {
                            return;
                        }
                        statusView.setText("连接开放平台失败，请检查网络后重试");
                        Toast.makeText(this, "登录初始化失败: " + e.getMessage(), Toast.LENGTH_LONG).show();
                    });
                }
            });
        } catch (RejectedExecutionException ignored) {
            // Activity is shutting down; discard late PKCE initialization cleanly.
        }
    }

    /** 拦截 WebView 重定向至随机回环回调地址的请求，核对 `state` 防 CSRF 后提取单次 `code` 进入令牌换取流程。 */
    private boolean handleIntercept(String url) {
        if (url == null || redirectUri == null) {
            return false;
        }
        if (!url.startsWith(redirectUri)) {
            return false;
        }
        if (exchanging || completed) {
            return true;
        }

        Uri uri = Uri.parse(url);
        String receivedState = uri.getQueryParameter("state");
        String code = uri.getQueryParameter("code");
        if (receivedState == null || !receivedState.equals(state) || code == null || code.isEmpty()) {
            runOnUiThread(() ->
                Toast.makeText(this, "授权回调校验失败，请重试", Toast.LENGTH_LONG).show()
            );
            return true;
        }

        exchanging = true;
        runOnUiThread(() -> statusView.setText("授权成功，正在获取账号令牌..."));
        exchangeCode(code);
        return true;
    }

    /** 使用授权码与 PKCE `code_verifier` 调用 `auth_exchange` 换取账号令牌，经 Keystore 加密封装后通过 `RESULT_OK` 结束页面。 */
    private void exchangeCode(String code) {
        if (!canScheduleWork()) {
            exchanging = false;
            return;
        }
        try {
            executor.execute(() -> {
                if (!canScheduleWork()) {
                    exchanging = false;
                    return;
                }
                try {
                    JSONObject reqBody = new JSONObject();
                    reqBody.put("code", code);
                    reqBody.put("code_verifier", verifier);
                    reqBody.put("redirect_uri", redirectUri);
                    reqBody.put("device_id", getOrCreateDeviceId());
                    reqBody.put("device_model", Build.MANUFACTURER + "-" + Build.MODEL);
                    reqBody.put("os_version", "Android " + Build.VERSION.RELEASE);

                    JSONObject bizData = postPlatform("auth_exchange", reqBody);
                    String token = bizData.getString("token");
                    JSONObject user = bizData.optJSONObject("user");
                    String label = extractLabel(user);
                    String email = user == null || user.isNull("email") ? "" : user.optString("email", "").trim();

                    // Return a single-use result to the caller. Do not leave an unencrypted
                    // credential in a shared mailbox that a later login might consume.
                    String sealed = NuwaSecretVault.encrypt(token);
                    if (sealed == null || sealed.isEmpty()) {
                        throw new IllegalStateException("设备暂时无法安全保存登录凭据");
                    }
                    Intent result = new Intent()
                        .putExtra(KEY_PENDING_TOKEN, sealed)
                        .putExtra(KEY_PENDING_LABEL, label)
                        .putExtra(KEY_PENDING_EMAIL, email);

                    loginCookies.flush();
                    completed = true;
                    setResult(RESULT_OK, result);
                    runOnUiThread(this::finish);
                } catch (Exception e) {
                    exchanging = false;
                    Log.e(TAG, "auth_exchange failed", e);
                    if (!canScheduleWork()) {
                        return;
                    }
                    runOnUiThread(() -> {
                        if (completed || isFinishing() || isDestroyed()) {
                            return;
                        }
                        statusView.setText("换取账号令牌失败，正在刷新授权页面...");
                        Toast.makeText(this, "登录失败: " + e.getMessage(), Toast.LENGTH_LONG).show();
                    });
                    startPkceInit();
                }
            });
        } catch (RejectedExecutionException ignored) {
            exchanging = false;
        }
    }

    private String extractLabel(JSONObject user) {
        if (user == null) {
            return "DeepSeek API 账号";
        }
        JSONObject idProfile = user.optJSONObject("id_profile");
        if (idProfile != null && !idProfile.isNull("name")) {
            String name = idProfile.optString("name", "").trim();
            if (!name.isEmpty()) {
                return name;
            }
        }
        for (String key : new String[] { "email", "mobile", "mobile_number" }) {
            if (user.isNull(key)) {
                continue;
            }
            String val = user.optString(key, "").trim();
            if (!val.isEmpty()) {
                return val;
            }
        }
        return "DeepSeek API 账号";
    }

    private JSONObject postPlatform(String method, JSONObject body) throws Exception {
        HttpURLConnection conn = null;
        try {
            URL url = new URL(PLATFORM_ORIGIN + "/auth-api/v0/dsh/" + method);
            conn = (HttpURLConnection) url.openConnection();
            conn.setRequestMethod("POST");
            conn.setInstanceFollowRedirects(false);
            conn.setConnectTimeout(15000);
            conn.setReadTimeout(15000);
            conn.setDoOutput(true);
            applyPlatformClientHeaders(conn);
            conn.setRequestProperty("Content-Type", "application/json");

            byte[] outBytes = body.toString().getBytes(StandardCharsets.UTF_8);
            try (OutputStream out = conn.getOutputStream()) {
                out.write(outBytes);
            }

            int status = conn.getResponseCode();
            if (status < 200 || status >= 300) {
                readBounded(conn.getErrorStream(), MAX_ERROR_BODY_BYTES);
                Log.e(TAG, "Platform " + method + " HTTP " + status);
                throw new RuntimeException("HTTP " + status);
            }
            String raw = readBounded(conn.getInputStream(), MAX_SUCCESS_BODY_BYTES);
            JSONObject envelope = new JSONObject(raw);
            if (envelope.optInt("code", -1) != 0) {
                throw new RuntimeException("code=" + envelope.optInt("code"));
            }
            JSONObject data = envelope.getJSONObject("data");
            if (data.optInt("biz_code", -1) != 0) {
                String bizMsg = data.isNull("biz_msg") ? "" : data.optString("biz_msg", "");
                throw new RuntimeException(
                    "biz_code=" + data.optInt("biz_code") + (bizMsg.isEmpty() ? "" : " (" + bizMsg + ")")
                );
            }
            return data.getJSONObject("biz_data");
        } finally {
            if (conn != null) {
                conn.disconnect();
            }
        }
    }

    private String readBounded(InputStream in, int maxBytes) throws Exception {
        if (in == null || maxBytes <= 0) {
            return "";
        }
        try (InputStream stream = in) {
            ByteArrayOutputStream out = new ByteArrayOutputStream(Math.min(maxBytes, 4096));
            byte[] buf = new byte[4096];
            int remaining = maxBytes;
            while (remaining > 0) {
                int len = stream.read(buf, 0, Math.min(buf.length, remaining));
                if (len == -1) {
                    break;
                }
                out.write(buf, 0, len);
                remaining -= len;
            }
            return new String(out.toByteArray(), StandardCharsets.UTF_8);
        }
    }

    @Override
    protected void onDestroy() {
        if (!completed && authorizeId != null && verifier != null && !executor.isShutdown()) {
            final String cancelId = authorizeId;
            final String cancelVerifier = verifier;
            try {
                executor.execute(() -> {
                    try {
                        JSONObject body = new JSONObject();
                        body.put("authorize_id", cancelId);
                        body.put("code_verifier", cancelVerifier);
                        postPlatform("auth_cancel", body);
                    } catch (Exception ignored) {
                    }
                });
            } catch (RejectedExecutionException ignored) {
            }
        }
        executor.shutdown();
        if (webView != null) {
            ViewParent parent = webView.getParent();
            if (parent instanceof ViewGroup) {
                ((ViewGroup) parent).removeView(webView);
            }
            webView.stopLoading();
            webView.destroy();
            webView = null;
        }
        super.onDestroy();
    }
}
