package com.rankchord.nuwa.nativeapp.platform;

import android.os.Handler;
import android.os.Looper;
import android.webkit.CookieManager;
import android.webkit.WebStorage;
import android.webkit.WebView;

import androidx.webkit.Profile;
import androidx.webkit.ProfileStore;
import androidx.webkit.WebStorageCompat;
import androidx.webkit.WebViewCompat;
import androidx.webkit.WebViewFeature;

import java.util.LinkedHashSet;
import java.util.Set;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * 模块职责：DeepSeek 开放平台 OAuth 登录（{@code platform.deepseek.com}）与网页版历史一键迁移（{@code chat.deepseek.com}）的 WebView 会话与 Cookie 隔离管理器。
 * 调用链与依赖：被 {@link PlatformAuthActivity}（挂载独立 Profile 与登录前清理）、{@link MigrationWebViewActivity}（换号清除聊天 Cookie）及退登流程调用，依赖 AndroidX WebKit {@link ProfileStore}。
 * 核心约束：
 * 1. 在支持 {@link WebViewFeature#MULTI_PROFILE} 的系统 WebView 上，强制将 OAuth 登录隔离到专属 {@code nuwa_deepseek_oauth} Profile，绝不触碰或清空默认 WebView Profile（保护旧版无损升级与聊天迁移状态）。
 * 2. 所有 WebView / CookieManager / WebStorage 操作必须在主线程（UI Looper）执行；针对不支持多 Profile 的旧版 WebView，按精确路径与域名覆写 {@code Max-Age=0} 定向过期指定站点的 Cookie，严禁调用全局 {@code CookieManager.getInstance().removeAllCookies()}。
 */
public final class DeepSeekWebSession {
    static final String LOGIN_PROFILE = "nuwa_deepseek_oauth";
    static final String PLATFORM = "https://platform.deepseek.com";
    static final String CHAT = "https://chat.deepseek.com";
    private static final String[] LOGIN_PATHS = {"/", "/dsh", "/dsh/authorize", "/api", "/api/v0"};
    private static final String[] CHAT_PATHS = {"/", "/a", "/api", "/api/v0", "/api/v0/users"};
    private static final Handler MAIN = new Handler(Looper.getMainLooper());

    private DeepSeekWebSession() {}

    /** 为平台 OAuth WebView 绑定独立 {@code nuwa_deepseek_oauth} Profile 并返回对应的 {@link CookieManager}（不支持多 Profile 时回退默认实例）。 */
    static CookieManager attach(WebView view) {
        if (WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) {
            WebViewCompat.setProfile(view, LOGIN_PROFILE);
            return WebViewCompat.getProfile(view).getCookieManager();
        }
        return CookieManager.getInstance();
    }

    /** 用户退出 DeepSeek 账号时在主线程异步清理开放平台登录态、遗留 OAuth 痕迹以及默认 Profile 中的聊天迁移登录 Cookie。 */
    public static void signedOut() {
        MAIN.post(() -> {
            try {
                // 一键迁移页使用默认 WebView Profile；退登后若只清 OAuth 隔离 Profile，下一使用者会被自动导出上一账号历史。
                clearLogin(() -> clearChatCookies(() -> {}));
            } catch (RuntimeException ignored) {
                // Login clears the profile again before initializing a fresh authorization.
            }
        });
    }

    /** 清理开放平台 OAuth 存储与 Cookie，全部异步清理步骤汇合完成后回调 {@code done}。 */
    static void clearLogin(Runnable done) {
        WebStorage.getInstance().deleteOrigin(PLATFORM);
        WebStorage.getInstance().deleteOrigin(PLATFORM + "/");
        if (WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) {
            Profile profile = ProfileStore.getInstance().getOrCreateProfile(LOGIN_PROFILE);
            AtomicInteger remaining = new AtomicInteger(3);
            Runnable complete = () -> { if (remaining.decrementAndGet() == 0) done.run(); };
            expireCookies(PLATFORM, LOGIN_PATHS, complete);
            // This profile is used solely by PlatformAuthActivity.
            if (WebViewFeature.isFeatureSupported(WebViewFeature.DELETE_BROWSING_DATA)) {
                WebStorageCompat.deleteBrowsingData(profile.getWebStorage(), complete);
            } else {
                profile.getWebStorage().deleteAllData();
                complete.run();
            }
            CookieManager jar = profile.getCookieManager();
            jar.removeAllCookies(ignored -> {
                jar.flush();
                complete.run();
            });
        } else {
            expireCookies(PLATFORM, LOGIN_PATHS, done);
        }
    }

    /** 定向过期 {@code chat.deepseek.com} 各常见路径下的聊天登录 Cookie（供一键迁移页面“换号”功能使用）。 */
    public static void clearChatCookies(Runnable done) {
        // SPA 可能把账号令牌存在 localStorage；只过期 Cookie 会在下一用户打开迁移页时恢复旧登录态。
        WebStorage.getInstance().deleteOrigin(CHAT);
        WebStorage.getInstance().deleteOrigin(CHAT + "/");
        expireCookies(CHAT, CHAT_PATHS, done);
    }

    /** Pre-profile WebViews only expose cookie names for specific request URLs. */
    private static void expireCookies(String origin, String[] paths, Runnable done) {
        CookieManager jar = CookieManager.getInstance();
        Set<String> expired = new LinkedHashSet<>();
        for (String path : paths) {
            String header = jar.getCookie(origin + path);
            if (header == null) continue;
            for (String part : header.split(";")) {
                int equals = part.indexOf('=');
                if (equals <= 0) continue;
                String name = part.substring(0, equals).trim();
                if (!name.matches("[a-zA-Z0-9_!#$%&'*+.^`|~-]+")) continue;
                String cookie = name + "=; Max-Age=0; Secure; Path=" + path;
                expired.add(cookie);
                if (!name.startsWith("__Host-")) expired.add(cookie + "; Domain=deepseek.com");
            }
        }
        if (expired.isEmpty()) {
            done.run();
            return;
        }
        AtomicInteger pending = new AtomicInteger(expired.size());
        for (String value : expired) {
            jar.setCookie(origin + "/", value, ignored -> {
                if (pending.decrementAndGet() == 0) {
                    jar.flush();
                    done.run();
                }
            });
        }
    }
}
