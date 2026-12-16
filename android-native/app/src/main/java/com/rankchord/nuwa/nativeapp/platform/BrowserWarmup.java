package com.rankchord.nuwa.nativeapp.platform;

import java.lang.reflect.InvocationHandler;
import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.function.Consumer;

/** Only an accepted browser hint enters the per-connection cache. */
final class BrowserWarmup {
    private final LinkedHashSet<String> acceptedUrls = new LinkedHashSet<>();
    private final LinkedHashSet<String> pending = new LinkedHashSet<>();

    boolean enqueue(String url) {
        if (acceptedUrls.contains(url) || !pending.add(url)) return false;
        if (pending.size() > 4) pending.remove(pending.iterator().next());
        return true;
    }

    List<String> batch() {
        return new ArrayList<>(pending);
    }

    void accepted(String url) {
        if (!pending.remove(url)) return;
        acceptedUrls.add(url);
        if (acceptedUrls.size() > 64) acceptedUrls.remove(acceptedUrls.iterator().next());
    }

    void disconnected() {
        acceptedUrls.clear();
    }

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
