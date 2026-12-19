package com.rankchord.nuwa;

import android.content.Context;
import android.os.Build;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.regex.Pattern;
import java.util.zip.GZIPInputStream;
import java.util.zip.GZIPOutputStream;

/**
 * 模块职责：Android 原生沙盒会话保险库（getFilesDir()/nuwa_vault/sessions/<key>.json.gz），
 * 为每个会话独立维护一份 GZIP 压缩的崩溃安全 JSON 镜像，作为 WebView IndexedDB 的原生容灾备份。
 * 调用链与依赖：上游由 {@link DeepSeekMigrationPlugin} 的 vaultSaveSession / vaultDeleteSession /
 * vaultClearSessions / vaultListSessionIds / vaultReadSession 调用；下游直接操作应用内部文件系统与单线程守护执行器。
 * 核心约束：
 * 1. 完全独立于 WebView LevelDB 存储，防止切后台强杀、LevelDB 损坏或系统回收 WebView 配额导致历史对话丢失；
 * 2. 同一会话的高频连续写入通过 pendingWrites 内存合并，并在单线程 executor 中按「.tmp 写入 + fsync + ATOMIC_MOVE/renameTo」原子落盘；
 * 3. 同步读取/列举/删除均投递至同一单线程 executor 串行化，且优先命中尚未落盘的 pendingWrites 最新快照，保证读写线性一致；
 * 4. 非安全字符或超长会话 ID 自动退化为 SHA-256 前 16 字节十六进制键（h_<hex>），杜绝路径穿越。
 */
final class SessionVault {
    private static final String VAULT_REL_PATH = "nuwa_vault/sessions";
    private static final String SUFFIX = ".json.gz";
    private static final String TMP_SUFFIX = ".json.gz.tmp";
    private static final Pattern SAFE_KEY_PATTERN = Pattern.compile("^[A-Za-z0-9_-]{1,128}$");

    private static volatile SessionVault instance;

    private final File sessionsDir;
    private final ExecutorService executor;
    private final Object pendingLock = new Object();
    private final Map<String, String> pendingWrites = new HashMap<>();
    private final Set<String> scheduledKeys = new LinkedHashSet<>();

    private SessionVault(Context context) {
        this.sessionsDir = new File(context.getApplicationContext().getFilesDir(), VAULT_REL_PATH);
        this.executor = Executors.newSingleThreadExecutor(r -> {
            Thread t = new Thread(r, "nuwa-session-vault");
            t.setDaemon(true);
            return t;
        });
    }

    /** 获取全局单例 SessionVault（双重检查加锁，绑定 ApplicationContext 防止泄漏）。 */
    static SessionVault getInstance(Context context) {
        SessionVault local = instance;
        if (local == null) {
            synchronized (SessionVault.class) {
                local = instance;
                if (local == null) {
                    local = new SessionVault(context);
                    instance = local;
                }
            }
        }
        return local;
    }

    /**
     * 将任意原始会话 ID 映射为安全文件名键：合法短键直接保留，特殊字符/路径分隔符/超长键转 SHA-256 摘要前缀。
     */
    static String toSafeKey(String rawId) {
        if (rawId == null) {
            return null;
        }
        String trimmed = rawId.trim();
        if (trimmed.isEmpty() || ".".equals(trimmed) || "..".equals(trimmed)) {
            return null;
        }
        if (SAFE_KEY_PATTERN.matcher(trimmed).matches()) {
            return trimmed;
        }
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] hash = md.digest(trimmed.getBytes(StandardCharsets.UTF_8));
            StringBuilder sb = new StringBuilder("h_");
            for (int i = 0; i < 16 && i < hash.length; i++) {
                sb.append(String.format(Locale.US, "%02x", hash[i] & 0xff));
            }
            return sb.toString();
        } catch (Exception e) {
            return "h_" + Math.abs(trimmed.hashCode());
        }
    }

    /** 合并同一会话的连续写请求并异步原子落盘，避免超长会话高频写入阻塞主线程。 */
    void enqueueSave(String rawId, String json) {
        final String key = toSafeKey(rawId);
        if (key == null || json == null || json.isEmpty()) {
            return;
        }
        boolean shouldSchedule;
        synchronized (pendingLock) {
            pendingWrites.put(key, json);
            shouldSchedule = scheduledKeys.add(key);
        }
        if (shouldSchedule) {
            executor.execute(() -> flushKey(key));
        }
    }

    /** 循环消费指定键的最新待写快照并执行原子 GZIP 落盘，直到没有新挂起写入为止。 */
    private void flushKey(String key) {
        while (true) {
            String payload;
            synchronized (pendingLock) {
                payload = pendingWrites.remove(key);
                if (payload == null) {
                    scheduledKeys.remove(key);
                    return;
                }
            }
            try {
                writeAtomicGzip(key, payload);
            } catch (Throwable ignored) {
                // 原生镜像失败不阻断前台对话流程
            }
            synchronized (pendingLock) {
                if (!pendingWrites.containsKey(key)) {
                    scheduledKeys.remove(key);
                    return;
                }
            }
        }
    }

    private static boolean deleteIfPresent(File file) {
        return !file.exists() || file.delete() || !file.exists();
    }

    /** 同步清除指定会话的内存挂起写与磁盘镜像文件（主文件及残留临时文件），成功清理后返回 true。 */
    boolean deleteSync(String rawId) {
        final String key = toSafeKey(rawId);
        if (key == null) {
            return false;
        }
        synchronized (pendingLock) {
            pendingWrites.remove(key);
        }
        return Boolean.TRUE.equals(runOnExecutorSync(() -> {
            synchronized (pendingLock) {
                pendingWrites.remove(key);
            }
            File target = new File(sessionsDir, key + SUFFIX);
            File tmp = new File(sessionsDir, key + TMP_SUFFIX);
            boolean deleted = deleteIfPresent(target);
            return deleteIfPresent(tmp) && deleted;
        }));
    }

    /** 同步清空所有会话的内存挂起写与保险库目录下的全部镜像文件。 */
    boolean clearSync() {
        synchronized (pendingLock) {
            pendingWrites.clear();
        }
        return Boolean.TRUE.equals(runOnExecutorSync(() -> {
            synchronized (pendingLock) {
                pendingWrites.clear();
            }
            File[] files = sessionsDir.listFiles();
            if (files == null) {
                return !sessionsDir.exists();
            }
            boolean deleted = true;
            for (File file : files) {
                if (file != null && file.isFile() && !deleteIfPresent(file)) {
                    deleted = false;
                }
            }
            return deleted;
        }));
    }

    /** 同步列举当前保险库中所有有效会话键（合并内存待落盘键与磁盘已落盘 .json.gz 键）。 */
    List<String> listKeysSync() {
        List<String> result = runOnExecutorSync(() -> {
            Set<String> keys = new LinkedHashSet<>();
            synchronized (pendingLock) {
                keys.addAll(pendingWrites.keySet());
            }
            File[] files = sessionsDir.listFiles();
            if (files != null) {
                for (File f : files) {
                    if (f != null && f.isFile()) {
                        String name = f.getName();
                        if (name.endsWith(SUFFIX) && name.length() > SUFFIX.length()) {
                            keys.add(name.substring(0, name.length() - SUFFIX.length()));
                        }
                    }
                }
            }
            return new ArrayList<>(keys);
        });
        return result != null ? result : new ArrayList<>();
    }

    /** 同步读取指定会话的 JSON 原文：若内存中存在未落盘的最新快照则直接返回，否则解压磁盘 GZIP 文件。 */
    String readSync(String rawId) {
        final String key = toSafeKey(rawId);
        if (key == null) {
            return null;
        }
        return runOnExecutorSync(() -> {
            synchronized (pendingLock) {
                String pending = pendingWrites.get(key);
                if (pending != null) {
                    return pending;
                }
            }
            File target = new File(sessionsDir, key + SUFFIX);
            if (!target.exists() || !target.isFile()) {
                return null;
            }
            return readGzipUtf8(target);
        });
    }

    /** 将任务提交至单线程保险库执行器并阻塞等待结果，异常时安全降级返回 null。 */
    private <T> T runOnExecutorSync(Callable<T> task) {
        try {
            Future<T> future = executor.submit(task);
            return future.get();
        } catch (Throwable ignored) {
            return null;
        }
    }

    private void ensureDir() throws IOException {
        if (!sessionsDir.exists() && !sessionsDir.mkdirs() && !sessionsDir.exists()) {
            throw new IOException("Unable to create session vault directory");
        }
    }

    /** 以「写入 .tmp + GZIP finish + FileDescriptor.sync + 原子替换目标文件」流程安全持久化会话 JSON。 */
    private void writeAtomicGzip(String key, String json) throws IOException {
        ensureDir();
        File tmp = new File(sessionsDir, key + TMP_SUFFIX);
        File target = new File(sessionsDir, key + SUFFIX);
        byte[] utf8 = json.getBytes(StandardCharsets.UTF_8);

        try (FileOutputStream fos = new FileOutputStream(tmp)) {
            GZIPOutputStream gz = new GZIPOutputStream(fos, 8192);
            gz.write(utf8);
            gz.finish();
            gz.flush();
            fos.flush();
            try {
                fos.getFD().sync();
            } catch (IOException ignored) {
                // 极少数虚拟存储卷不支持 fsync 时仍继续执行原子重命名
            }
        } catch (IOException e) {
            //noinspection ResultOfMethodCallIgnored
            tmp.delete();
            throw e;
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                Files.move(
                    tmp.toPath(),
                    target.toPath(),
                    StandardCopyOption.REPLACE_EXISTING,
                    StandardCopyOption.ATOMIC_MOVE
                );
                return;
            } catch (IOException ignored) {
                try {
                    Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING);
                    return;
                } catch (IOException ignored2) {
                    // 回退到 File.renameTo
                }
            }
        }
        if (!tmp.renameTo(target)) {
            //noinspection ResultOfMethodCallIgnored
            tmp.delete();
            throw new IOException("Atomic rename failed for session vault key: " + key);
        }
    }

    /** 解压并按 UTF-8 读取磁盘上的 .json.gz 会话文件；损坏或 I/O 异常时返回 null。 */
    private static String readGzipUtf8(File file) {
        try (FileInputStream fis = new FileInputStream(file);
             GZIPInputStream gz = new GZIPInputStream(fis, 8192);
             ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buf = new byte[16384];
            int n;
            while ((n = gz.read(buf)) != -1) {
                out.write(buf, 0, n);
            }
            return new String(out.toByteArray(), StandardCharsets.UTF_8);
        } catch (Throwable ignored) {
            return null;
        }
    }
}
