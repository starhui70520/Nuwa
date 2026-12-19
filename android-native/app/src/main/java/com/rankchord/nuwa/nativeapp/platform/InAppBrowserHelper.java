package com.rankchord.nuwa.nativeapp.platform;

import android.app.Activity;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.graphics.Color;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import androidx.annotation.NonNull;
import androidx.browser.customtabs.CustomTabColorSchemeParams;
import androidx.browser.customtabs.CustomTabsCallback;
import androidx.browser.customtabs.CustomTabsClient;
import androidx.browser.customtabs.CustomTabsIntent;
import androidx.browser.customtabs.CustomTabsService;
import androidx.browser.customtabs.CustomTabsServiceConnection;
import androidx.browser.customtabs.CustomTabsSession;

import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;

/**
 * 模块职责：应用内外部网页链接按需预热与极速浏览器打开组件，支持小米浏览器 MiCT 反射加速、各厂商首选浏览器 Custom Tabs 绑定及系统 {@code ACTION_VIEW} 三级无感降级。
 * 调用链与依赖：由 {@link com.rankchord.nuwa.nativeapp.MainActivity} 及各文档/信源点击入口通过单例调用，依赖 {@link BrowserWarmup} 与 {@link OemSpeechHelper#detectBrand()}。
 * 核心约束：
 * 1. 采用懒加载按需初始化策略：纯浏览本地聊天历史绝不提前拉起或驻留外部浏览器后台服务，仅在首次调用 {@link #prepareUrls} 或 {@link #openUrl} 时绑定 Custom Tabs 服务。
 * 2. 仅接受显式 {@code http://} 或 {@code https://} 协议 URL，拒绝 {@code file://}、{@code intent://}、{@code javascript:} 等危险 URI Scheme。
 * 3. 连接建立、服务断连与预热提示下发均通过 {@code synchronized (this)} 保护连接归属一致性，避免陈旧 ServiceConnection 回调误解绑新连接。
 */
public final class InAppBrowserHelper {
    private static final InAppBrowserHelper INSTANCE = new InAppBrowserHelper();
    private static final String ACTION_CUSTOM_TABS_SERVICE =
        "android.support.customtabs.action.CustomTabsService";

    private final BrowserWarmup warmup = new BrowserWarmup();
    private boolean mictInitialized;
    private volatile boolean mictReady;
    private volatile Object mictHelper;
    private volatile String customTabsPkg;
    private volatile CustomTabsSession customTabsSession;
    private CustomTabsServiceConnection connection;

    private InAppBrowserHelper() {}

    public static InAppBrowserHelper getInstance() {
        return INSTANCE;
    }

    /** 懒初始化小米 MiCT（若在小米设备且配置了 AppId）并按厂商优先级绑定最佳 Custom Tabs 服务。 */
    public synchronized void init(Context context) {
        if (context == null) return;
        Context app = context.getApplicationContext();
        if (!mictInitialized) {
            mictInitialized = true;
            tryInitXiaomiMict(app);
        }
        if (connection == null) bindStandardCustomTabs(app);
    }

    public String getMode() {
        if (mictHelper != null && mictReady) {
            return "mict";
        }
        if (customTabsPkg != null && !customTabsPkg.isEmpty()) {
            return "custom-tabs";
        }
        return "system";
    }

    public String getProviderPackage() {
        if (mictHelper != null && mictReady) {
            return "com.android.browser";
        }
        return customTabsPkg != null ? customTabsPkg : "";
    }

    /** 将最多 4 条 HTTP/HTTPS 候选链接加入预热队列并向已就绪的 MiCT / Custom Tabs 会话下发 {@code mayLaunchUrl} 预连接提示。 */
    public synchronized void prepareUrls(Context context, List<String> urls) {
        if (context == null || urls == null || urls.isEmpty()) return;
        init(context);
        int accepted = 0;
        for (String raw : urls) {
            if (isHttpUrl(raw) && warmup.enqueue(raw) && ++accepted == 4) break;
        }
        sendPendingHints(context.getApplicationContext());
    }

    private synchronized void sendPendingHints(Context app) {
        List<String> fresh = warmup.batch();
        if (fresh.isEmpty()) return;
        if (mictHelper != null && mictReady) {
            try {
                Method prepare = mictHelper.getClass().getMethod("prepare", Context.class, String.class);
                for (String url : fresh) {
                    Object response = prepare.invoke(mictHelper, app, url);
                    if (response == null || Boolean.TRUE.equals(response) || Integer.valueOf(0).equals(response)) {
                        warmup.accepted(url);
                    }
                }
            } catch (ReflectiveOperationException | RuntimeException ignored) {
                // Custom Tabs remains available even if the optional SDK refuses a hint.
            }
        }
        CustomTabsSession session = customTabsSession;
        if (session == null) return;
        try {
            List<Bundle> likely = null;
            if (fresh.size() > 1) {
                likely = new ArrayList<>(fresh.size() - 1);
                for (int i = 1; i < fresh.size(); i++) {
                    Bundle bundle = new Bundle();
                    bundle.putParcelable(CustomTabsService.KEY_URL, Uri.parse(fresh.get(i)));
                    likely.add(bundle);
                }
            }
            if (session.mayLaunchUrl(Uri.parse(fresh.get(0)), null, likely)) {
                for (String url : fresh) warmup.accepted(url);
            }
        } catch (RuntimeException ignored) {
            // Do not cache unsuccessful requests.
        }
    }

    /** 按当前明暗主题定制顶栏配色并依次尝试通过 MiCT、指定包名 Custom Tabs、通用 Custom Tabs 或系统默认浏览器打开 HTTP(S) 链接。 */
    public void openUrl(Activity activity, String url, boolean dark) {
        if (activity == null || !isHttpUrl(url)) {
            return;
        }
        init(activity.getApplicationContext());

        int barColor = dark ? Color.parseColor("#151517") : Color.WHITE;
        CustomTabColorSchemeParams colors = new CustomTabColorSchemeParams.Builder()
            .setToolbarColor(barColor)
            .setNavigationBarColor(barColor)
            .build();
        CustomTabsIntent customTabsIntent = new CustomTabsIntent.Builder(customTabsSession)
            .setDefaultColorSchemeParams(colors)
            .setColorScheme(dark ? CustomTabsIntent.COLOR_SCHEME_DARK : CustomTabsIntent.COLOR_SCHEME_LIGHT)
            .setShowTitle(true)
            .setShareState(CustomTabsIntent.SHARE_STATE_ON)
            .setUrlBarHidingEnabled(true)
            .build();

        Uri uri = Uri.parse(url);
        if (mictHelper != null && mictReady && tryOpenWithMict(activity, uri, customTabsIntent)) {
            return;
        }

        if (customTabsPkg != null && !customTabsPkg.isEmpty()) {
            try {
                customTabsIntent.intent.setPackage(customTabsPkg);
                customTabsIntent.launchUrl(activity, uri);
                return;
            } catch (Throwable ignored) {
                customTabsIntent.intent.setPackage(null);
            }
        }

        try {
            customTabsIntent.launchUrl(activity, uri);
        } catch (Throwable ignored) {
            try {
                Intent fallback = new Intent(Intent.ACTION_VIEW, uri);
                fallback.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                activity.startActivity(fallback);
            } catch (Throwable ignored2) {
            }
        }
    }

    private void tryInitXiaomiMict(Context appCtx) {
        if (OemSpeechHelper.detectBrand() != OemSpeechHelper.Brand.XIAOMI) {
            return;
        }
        String appId = readXiaomiAppId(appCtx);
        if (appId.isEmpty()) {
            return;
        }
        try {
            Class<?> helperClass = Class.forName("com.android.browser.customtabs.CustomTabsHelper");
            Method getInstance = helperClass.getMethod("getInstance");
            Object instance = getInstance.invoke(null);
            if (instance == null) {
                return;
            }
            mictHelper = instance;

            for (Method method : helperClass.getMethods()) {
                if (!"auth".equals(method.getName())) {
                    continue;
                }
                Class<?>[] params = method.getParameterTypes();
                if (params.length == 2 && params[0].isAssignableFrom(Context.class) && params[1].isInterface()) {
                    Object callbackProxy = Proxy.newProxyInstance(
                        helperClass.getClassLoader(),
                        new Class<?>[] { params[1] },
                        BrowserWarmup.authCallback(ready -> new Handler(Looper.getMainLooper()).post(() -> {
                            if (mictHelper != instance) return;
                            mictReady = ready;
                            if (ready) sendPendingHints(appCtx);
                        }))
                    );
                    method.invoke(instance, appCtx, callbackProxy);
                    return;
                }
                if (params.length == 1 && params[0].isAssignableFrom(Context.class)) {
                    method.invoke(instance, appCtx);
                    mictReady = true;
                    return;
                }
            }
        } catch (Throwable ignored) {
            mictHelper = null;
            mictReady = false;
        }
    }

    private static String readXiaomiAppId(Context context) {
        try {
            ApplicationInfo ai = context.getPackageManager().getApplicationInfo(
                context.getPackageName(),
                PackageManager.GET_META_DATA
            );
            if (ai != null && ai.metaData != null) {
                Object value = ai.metaData.get("com.xiaomi.xms.APP_ID");
                if (value != null) {
                    return String.valueOf(value).trim();
                }
            }
        } catch (Throwable ignored) {
        }
        return "";
    }

    private void bindStandardCustomTabs(Context appCtx) {
        try {
            customTabsPkg = resolveBestCustomTabsPackage(appCtx);
        } catch (RuntimeException unavailable) {
            customTabsPkg = null;
        }
        if (customTabsPkg == null || customTabsPkg.isEmpty()) return;
        CustomTabsServiceConnection next = new CustomTabsServiceConnection() {
            @Override
            public void onCustomTabsServiceConnected(@NonNull ComponentName name, @NonNull CustomTabsClient client) {
                synchronized (InAppBrowserHelper.this) {
                    if (connection != this) return;
                    try {
                        client.warmup(0L);
                    } catch (RuntimeException ignored) {}
                    try {
                        customTabsSession = client.newSession(new CustomTabsCallback());
                    } catch (RuntimeException unavailable) {
                        customTabsSession = null;
                    }
                    if (customTabsSession == null) disconnect(appCtx, this);
                    else sendPendingHints(appCtx);
                }
            }

            @Override public void onServiceDisconnected(ComponentName name) { disconnect(appCtx, this); }
            @Override public void onBindingDied(ComponentName name) { disconnect(appCtx, this); }
            @Override public void onNullBinding(ComponentName name) { disconnect(appCtx, this); }
        };
        connection = next;
        try {
            if (!CustomTabsClient.bindCustomTabsService(appCtx, customTabsPkg, next)) {
                connection = null;
            }
        } catch (RuntimeException unavailable) {
            connection = null;
        }
    }

    private synchronized void disconnect(Context context, CustomTabsServiceConnection owner) {
        if (connection != owner) return;
        connection = null;
        customTabsSession = null;
        warmup.disconnected();
        try {
            context.unbindService(owner);
        } catch (RuntimeException ignored) {}
    }

    private boolean tryOpenWithMict(Activity activity, Uri uri, CustomTabsIntent customTabsIntent) {
        try {
            Class<?> helperClass = mictHelper.getClass();
            for (Method method : helperClass.getMethods()) {
                if (!"openCustomTab".equals(method.getName())) {
                    continue;
                }
                Class<?>[] params = method.getParameterTypes();
                if (params.length == 4
                    && params[0].isAssignableFrom(Activity.class)
                    && params[1] == Uri.class
                    && params[2].isAssignableFrom(CustomTabsIntent.class)) {
                    method.invoke(mictHelper, activity, uri, customTabsIntent, null);
                    return true;
                }
                if (params.length == 3
                    && params[0].isAssignableFrom(Activity.class)
                    && params[1] == Uri.class
                    && params[2].isAssignableFrom(CustomTabsIntent.class)) {
                    method.invoke(mictHelper, activity, uri, customTabsIntent);
                    return true;
                }
            }
        } catch (Throwable ignored) {
        }
        return false;
    }

    private static String resolveBestCustomTabsPackage(Context context) {
        PackageManager pm = context.getPackageManager();
        Intent activityIntent = new Intent(Intent.ACTION_VIEW, Uri.parse("https://www.example.com"));
        List<ResolveInfo> resolvedViews = pm.queryIntentActivities(activityIntent, PackageManager.MATCH_ALL);
        Set<String> supporting = new LinkedHashSet<>();

        for (ResolveInfo info : resolvedViews) {
            if (info == null || info.activityInfo == null || info.activityInfo.packageName == null) {
                continue;
            }
            String pkg = info.activityInfo.packageName;
            Intent serviceIntent = new Intent(ACTION_CUSTOM_TABS_SERVICE);
            serviceIntent.setPackage(pkg);
            if (pm.resolveService(serviceIntent, 0) != null) {
                supporting.add(pkg);
            }
        }

        if (supporting.isEmpty()) {
            Intent serviceQuery = new Intent(ACTION_CUSTOM_TABS_SERVICE);
            List<ResolveInfo> services = pm.queryIntentServices(serviceQuery, 0);
            for (ResolveInfo ri : services) {
                if (ri != null && ri.serviceInfo != null && ri.serviceInfo.packageName != null) {
                    supporting.add(ri.serviceInfo.packageName);
                }
            }
        }

        if (supporting.isEmpty()) {
            return null;
        }

        for (String preferred : getPreferredBrowsersForBrand(OemSpeechHelper.detectBrand())) {
            if (supporting.contains(preferred)) {
                return preferred;
            }
        }

        ResolveInfo defaultView = pm.resolveActivity(activityIntent, PackageManager.MATCH_DEFAULT_ONLY);
        if (defaultView != null && defaultView.activityInfo != null) {
            String defaultPkg = defaultView.activityInfo.packageName;
            if (supporting.contains(defaultPkg)) {
                return defaultPkg;
            }
        }

        return supporting.iterator().next();
    }

    private static List<String> getPreferredBrowsersForBrand(OemSpeechHelper.Brand brand) {
        switch (brand) {
            case XIAOMI:
                return Arrays.asList("com.android.browser", "com.mi.globalbrowser", "com.android.chrome");
            case OPPO:
                return Arrays.asList("com.heytap.browser", "com.coloros.browser", "com.android.chrome");
            case VIVO:
                return Arrays.asList("com.vivo.browser", "com.android.chrome");
            case HONOR_HUAWEI:
                return Arrays.asList("com.hihonor.baidu.browser", "com.huawei.browser", "com.android.chrome");
            case MEIZU:
                return Arrays.asList("com.android.browser", "com.android.chrome");
            case SAMSUNG:
                return Arrays.asList("com.sec.android.app.sbrowser", "com.android.chrome");
            default:
                return Arrays.asList("com.android.chrome", "com.android.browser");
        }
    }

    private static boolean isHttpUrl(String url) {
        return url != null && (url.startsWith("https://") || url.startsWith("http://"));
    }
}
