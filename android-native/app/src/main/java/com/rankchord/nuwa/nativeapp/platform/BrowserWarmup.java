package com.rankchord.nuwa.nativeapp.platform;

import java.lang.reflect.InvocationHandler;
import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.function.Consumer;

/**
 * 模块职责：应用内浏览器链接预热队列（LRU 容量控制）与小米 MiCT 反射鉴权动态代理回调构造器。
 * 调用链与依赖：仅供同包 {@link InAppBrowserHelper} 内部持锁调用。
 * 核心约束：
 * 1. 非线程安全纯状态容器，所有方法必须由外层 {@link InAppBrowserHelper} 的对象监视器（{@code synchronized}）串行化调用。
 * 2. 待发送预热队列最多保留最近 4 条 URL，已成功被浏览器服务受理的缓存最多保留 64 条；仅当 Custom Tabs / MiCT 明确受理后才移入已受理集合，服务断连时清空已受理集合以便重连后重新预热。
 */
final class BrowserWarmup {
    private final LinkedHashSet<String> acceptedUrls = new LinkedHashSet<>();
    private final LinkedHashSet<String> pending = new LinkedHashSet<>();

    /** 将未预热过的 URL 加入待发送队列（超出 4 条时淘汰最老待发项）。 */
    boolean enqueue(String url) {
        if (acceptedUrls.contains(url) || !pending.add(url)) return false;
        if (pending.size() > 4) pending.remove(pending.iterator().next());
        return true;
    }

    List<String> batch() {
        return new ArrayList<>(pending);
    }

    /** 标记指定 URL 已被浏览器预热服务成功接收，移入单连接 64 容量去重缓存。 */
    void accepted(String url) {
        if (!pending.remove(url)) return;
        acceptedUrls.add(url);
        if (acceptedUrls.size() > 64) acceptedUrls.remove(acceptedUrls.iterator().next());
    }

    void disconnected() {
        acceptedUrls.clear();
    }

    /** 构建适配小米浏览器 MiCT SDK 鉴权回调接口的反射 {@link InvocationHandler}，兼容布尔值、整型错误码（0 为成功）与方法名语义。 */
    static InvocationHandler authCallback(Consumer<Boolean> update) {
        return (proxy, method, args) -> {
            if (method.getDeclaringClass() == Object.class) {
                switch (method.getName()) {
                    case "hashCode": return System.identityHashCode(proxy);
                    case "equals": return args != null && args.length == 1 && args[0] == proxy;
                    case "toString": return "MiCT authentication callback";
                    default: return null;
                }
            }

            Object result = args != null && args.length > 0 ? args[0] : null;
            if ("onFailure".equals(method.getName()) || "onError".equals(method.getName())) {
                update.accept(false);
            } else if (result instanceof Boolean) {
                update.accept((Boolean) result);
            } else if (result instanceof Integer) {
                update.accept(((Integer) result) == 0);
            } else if ("onSuccess".equals(method.getName())) {
                update.accept(true);
            }
            Class<?> type = method.getReturnType();
            if (type == boolean.class) return false;
            if (type == byte.class) return (byte) 0;
            if (type == short.class) return (short) 0;
            if (type == int.class) return 0;
            if (type == long.class) return 0L;
            if (type == float.class) return 0.0f;
            if (type == double.class) return 0.0;
            if (type == char.class) return '\0';
            return null;
        };
    }
}
