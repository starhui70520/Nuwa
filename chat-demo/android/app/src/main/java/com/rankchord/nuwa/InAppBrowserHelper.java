package com.rankchord.nuwa;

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
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * 模块职责：应用内外部链接预热（URL Pre-warming）与即时浏览器启动器（单例）。
 * 调用链与依赖：上游由 {@link MainActivity#onCreate} 初始化，并由 {@link DeepSeekMigrationPlugin} 的
 * prepareExternalUrls / openExternalUrl / getSpeechEngineInfo 调用；下游优先在小米机型上通过反射接入小米 MiCT SDK，
 * 并无缝降级至 AndroidX Custom Tabs（OEM 浏览器或 Chrome）及系统 ACTION_VIEW Intent。
 * 核心约束：
 * 1. prewarmedUrls 采用容量上限 64 的同步 LRU 集合去重，单次最多预热 4 个 http(s) 链接，防止过度占用浏览器后台内存；
 * 2. 严格校验仅允许 http:// 与 https:// 协议进入预热或打开流程，拒绝任意自定义 Scheme 注入；
 * 3. 所有反射调用与 CustomTabsService 绑定异常均做全捕获降级，保证无 Custom Tabs 服务的精简系统仍能打开外链。
 */
final class InAppBrowserHelper {
    private static final InAppBrowserHelper INSTANCE = new InAppBrowserHelper();
    private static final String ACTION_CUSTOM_TABS_SERVICE =
        "android.support.customtabs.action.CustomTabsService";

    private final Set<String> prewarmedUrls = Collections.synchronizedSet(
        Collections.newSetFromMap(new LinkedHashMap<String, Boolean>(64, 0.75f, true) {
            @Override
            protected boolean removeEldestEntry(Map.Entry<String, Boolean> eldest) {
                return size() > 64;
            }
        })
    );

    private volatile boolean initialized = false;
    private volatile boolean mictReady = false;
    private Object mictHelper = null;
    private String customTabsPkg = null;
    private CustomTabsClient customTabsClient = null;
    private CustomTabsSession customTabsSession = null;
    private boolean serviceBound = false;

    private final CustomTabsServiceConnection serviceConnection = new CustomTabsServiceConnection() {
        @Override
        public void onCustomTabsServiceConnected(@NonNull ComponentName name, @NonNull CustomTabsClient client) {
            customTabsClient = client;
            try {
                client.warmup(0L);
            } catch (Throwable ignored) {
            }
            try {
                customTabsSession = client.newSession(new CustomTabsCallback());
            } catch (Throwable ignored) {
            }
        }

        @Override
        public void onServiceDisconnected(ComponentName name) {
            customTabsClient = null;
            customTabsSession = null;
            serviceBound = false;
        }
    };

    private InAppBrowserHelper() {}

    /** 获取全局唯一的外链浏览器管理实例。 */
    static InAppBrowserHelper getInstance() {
        return INSTANCE;
    }

    /** 幂等初始化小米 MiCT（若满足条件）并绑定系统最佳 Custom Tabs 服务。 */
    synchronized void init(Context context) {
        if (initialized || context == null) {
            return;
        }
        initialized = true;
        Context appCtx = context.getApplicationContext();
        tryInitXiaomiMict(appCtx);
        bindStandardCustomTabs(appCtx);
    }

    /** 返回当前生效的外链打开模式标识（"mict" / "custom-tabs" / "system"）。 */
    String getMode() {
        if (mictHelper != null && mictReady) {
            return "mict";
        }
        if (customTabsPkg != null && !customTabsPkg.isEmpty()) {
            return "custom-tabs";
        }
        return "system";
    }

    /** 返回当前绑定的目标浏览器包名（无绑定时返回空串）。 */
    String getProviderPackage() {
        if (mictHelper != null && mictReady) {
            return "com.android.browser";
        }
        return customTabsPkg != null ? customTabsPkg : "";
    }

    /** 对尚未预热过的 http(s) 链接执行单批最多 4 条的浏览器连接与渲染预热（MiCT prepare + CustomTabs mayLaunchUrl）。 */
    void prepareUrls(Context context, List<String> urls) {
        if (context == null || urls == null || urls.isEmpty()) {
            return;
        }
        if (!initialized) {
            init(context);
        }

        List<String> fresh = new ArrayList<>();
        for (String raw : urls) {
            if (!isHttpUrl(raw) || prewarmedUrls.contains(raw)) {
                continue;
            }
            prewarmedUrls.add(raw);
            fresh.add(raw);
            if (fresh.size() >= 4) {
                break;
            }
        }
        if (fresh.isEmpty()) {
            return;
        }

        if (mictHelper != null && mictReady) {
            try {
                Method prepare = mictHelper.getClass().getMethod("prepare", Context.class, String.class);
                for (String url : fresh) {
                    prepare.invoke(mictHelper, context.getApplicationContext(), url);
                }
            } catch (Throwable ignored) {
            }
        }

        if (customTabsSession != null) {
            try {
                Uri primary = Uri.parse(fresh.get(0));
                List<Bundle> likely = null;
                if (fresh.size() > 1) {
                    likely = new ArrayList<>(fresh.size() - 1);
                    for (int i = 1; i < fresh.size(); i++) {
                        Bundle bundle = new Bundle();
                        bundle.putParcelable(CustomTabsService.KEY_URL, Uri.parse(fresh.get(i)));
                        likely.add(bundle);
                    }
                }
                customTabsSession.mayLaunchUrl(primary, null, likely);
            } catch (Throwable ignored) {
            }
        }
    }

    /** 按当前明暗主题配色以应用内 Custom Tab（或 MiCT / 系统浏览器降级）打开指定 http(s) 链接。 */
    void openUrl(Activity activity, String url, boolean dark) {
        if (activity == null || !isHttpUrl(url)) {
            return;
        }
        if (!initialized) {
            init(activity.getApplicationContext());
        }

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

    /** 在小米设备上读取 Manifest 元数据并通过反射初始化与鉴权 MiCT CustomTabsHelper。 */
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
                        (proxy, cbMethod, args) -> {
                            boolean ok = true;
                            if (args != null && args.length > 0) {
                                if (args[0] instanceof Boolean) {
                                    ok = (Boolean) args[0];
                                } else if (args[0] instanceof Integer) {
                                    ok = ((Integer) args[0]) == 0;
                                }
                            }
                            mictReady = ok;
                            return null;
                        }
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

    /** 从 AndroidManifest application meta-data 中读取小米应用标识 com.xiaomi.xms.APP_ID。 */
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

    /** 解析最佳支持 Custom Tabs 协议的浏览器包名并发起后台 Service 绑定与 warmup。 */
    private void bindStandardCustomTabs(Context appCtx) {
        customTabsPkg = resolveBestCustomTabsPackage(appCtx);
        if (customTabsPkg != null && !customTabsPkg.isEmpty() && !serviceBound) {
            try {
                serviceBound = CustomTabsClient.bindCustomTabsService(appCtx, customTabsPkg, serviceConnection);
            } catch (Throwable ignored) {
                serviceBound = false;
            }
        }
    }

    /** 尝试通过小米 MiCT 反射接口打开目标链接，失败时返回 false 以便回退至标准 Custom Tabs。 */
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

    /** 按 OEM 品牌偏好、系统默认浏览器与已安装 CustomTabsService 列表决策最优浏览器包名。 */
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

    /** 返回各手机品牌对应的首选浏览器包名优先级列表。 */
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

    /** 校验字符串是否为合法的 http:// 或 https:// 协议前缀。 */
    private static boolean isHttpUrl(String url) {
        return url != null && (url.startsWith("https://") || url.startsWith("http://"));
    }
}
