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

/** Authentication and chat migration have separate lifetimes. Never erase the default WebView profile. */
public final class DeepSeekWebSession {
    static final String LOGIN_PROFILE = "nuwa_deepseek_oauth";
    static final String PLATFORM = "https://platform.deepseek.com";
    static final String CHAT = "https://chat.deepseek.com";
    private static final String[] LOGIN_PATHS = {"/", "/dsh", "/dsh/authorize", "/api", "/api/v0"};
    private static final String[] CHAT_PATHS = {"/", "/a", "/api", "/api/v0", "/api/v0/users"};
    private static final Handler MAIN = new Handler(Looper.getMainLooper());

    private DeepSeekWebSession() {}

    static CookieManager attach(WebView view) {
        if (WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) {
            WebViewCompat.setProfile(view, LOGIN_PROFILE);
            return WebViewCompat.getProfile(view).getCookieManager();
        }
        return CookieManager.getInstance();
    }

    /** Also remove OAuth state left by older versions that used the default profile. */
    public static void signedOut() {
        MAIN.post(() -> {
            try {
                clearLogin(() -> {});
            } catch (RuntimeException ignored) {
                // Login clears the profile again before initializing a fresh authorization.
            }
        });
    }

    static void clearLogin(Runnable done) {
        WebStorage.getInstance().deleteOrigin(PLATFORM);
        WebStorage.getInstance().deleteOrigin(PLATFORM + "/");
        if (WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) {
            Profile profile = ProfileStore.getInstance().getOrCreateProfile(LOGIN_PROFILE);
            AtomicInteger remaining = new AtomicInteger(2);
            Runnable complete = () -> { if (remaining.decrementAndGet() == 0) done.run(); };
            expireCookies(PLATFORM, LOGIN_PATHS, complete);
            // This profile is used solely by PlatformAuthActivity.
            if (WebViewFeature.isFeatureSupported(WebViewFeature.DELETE_BROWSING_DATA)) {
                WebStorageCompat.deleteBrowsingData(profile.getWebStorage(), complete);
            } else {
                profile.getWebStorage().deleteAllData();
                CookieManager jar = profile.getCookieManager();
                jar.removeAllCookies(ignored -> {
                    jar.flush();
                    complete.run();
                });
            }
        } else {
            expireCookies(PLATFORM, LOGIN_PATHS, done);
        }
    }

    public static void clearChatCookies(Runnable done) {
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
