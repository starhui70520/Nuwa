package com.rankchord.nuwa;

import android.content.Context;
import android.content.SharedPreferences;

import java.io.File;
import java.io.IOException;
import java.util.Collections;
import java.util.Set;
import java.util.UUID;

/**
 * 模块职责：管理 DeepSeek 历史导出 ZIP 包的持久化待导入队列（应用私有目录 pending_migrations/<UUID>.zip）。
 * 调用链与依赖：上游由 {@link MigrationWebViewActivity} 下载完成后调用 {@link #publish} 入队，
 * 以及由 {@link DeepSeekMigrationPlugin} 的 consumePendingExport / clearPendingExport 供 Web 端消费与确认删除；
 * 下游依赖应用内部存储（getFilesDir）与 SharedPreferences（记录原始展示文件名）。
 * 核心约束：
 * 1. 临时下载分片（.part）落盘期间绝不可见，仅通过同卷原子 renameTo 提交为合法 UUID.zip 才进入队列；
 * 2. 所有队列变更与扫描方法均通过 class 级 synchronized 串行化，防止下载线程与 Web 消费并发竞态；
 * 3. 兼容旧版固定路径 pending_migration.zip 的单次升级迁移，且严格校验 UUID 文件名与绝对路径匹配后才允许删除，杜绝路径穿越误删。
 */
final class PendingMigrationExports {
    private static final String DEFAULT_NAME = "deepseek_data.zip";

    private PendingMigrationExports() {}

    /** 获取记录导出包展示文件名映射的私有 SharedPreferences。 */
    private static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences(MigrationWebViewActivity.PREFS_NAME, Context.MODE_PRIVATE);
    }

    /** 确保并返回存放已就绪待导入 ZIP 的持久化队列目录。 */
    private static File directory(Context context) throws IOException {
        File dir = new File(context.getFilesDir(), "pending_migrations");
        if (!dir.isDirectory() && !dir.mkdirs() && !dir.isDirectory()) {
            throw new IOException("Pending storage unavailable");
        }
        return dir;
    }

    /** 在应用 filesDir 同卷下分配唯一 .part 临时下载文件，确保后续 publish 可原子重命名。 */
    static File staging(Context context) {
        return new File(context.getFilesDir(), "pending_migration_" + UUID.randomUUID() + ".part");
    }

    /**
     * 将下载并校验完毕的临时文件原子重命名为持久化队列项（UUID.zip），并记录展示文件名。
     *
     * @param context 应用或 Activity 上下文
     * @param part 已完成写入与校验的临时分片文件
     * @param name 原始导出包文件名（为空时回退至默认名）
     * @return 入队后的目标 ZIP 文件对象
     * @throws IOException 当源文件不存在或原子重命名失败时抛出
     */
    static synchronized File publish(Context context, File part, String name) throws IOException {
        File target = new File(directory(context), UUID.randomUUID() + ".zip");
        if (!part.isFile() || target.exists() || !part.renameTo(target)) {
            throw new IOException("Pending export unavailable");
        }
        // The display name is optional. The atomic rename above commits the actual queue entry.
        prefs(context).edit().putString(target.getName(), name == null ? DEFAULT_NAME : name).apply();
        return target;
    }

    /** 读取指定入队 ZIP 文件对应的用户可见文件名。 */
    static String displayName(Context context, File file) {
        return prefs(context).getString(file.getName(), DEFAULT_NAME);
    }

    /** 严格校验队列项 ID 是否为小写标准 UUID.zip，阻止任意文件名注入。 */
    private static boolean validId(String id) {
        return id != null && id.matches("[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\\.zip");
    }

    /** 获取队列中最新的一份待导入 ZIP 文件（不排除任何项）。 */
    static synchronized File latest(Context context) throws IOException {
        return latest(context, Collections.emptySet());
    }

    /**
     * 获取队列中最新的一份待导入 ZIP 文件，支持跳过已暂缓（deferred）的损坏归档 ID，
     * 并在首次扫描时安全迁移旧壳遗留的固定路径 pending_migration.zip。
     *
     * @param context 上下文
     * @param excluded 需要跳过的 exportId 集合
     * @return 最新可用 ZIP 文件；若队列为空则返回 null
     * @throws IOException 目录不可访问时抛出
     */
    static synchronized File latest(Context context, Set<String> excluded) throws IOException {
        // Upgrade the old single-slot marker without accepting arbitrary paths from preferences.
        SharedPreferences saved = prefs(context);
        File legacy = new File(context.getFilesDir(), "pending_migration.zip");
        if (legacy.getAbsolutePath().equals(saved.getString(MigrationWebViewActivity.KEY_PENDING_PATH, null))) {
            if (legacy.isFile()) {
                publish(context, legacy, saved.getString(MigrationWebViewActivity.KEY_PENDING_NAME, DEFAULT_NAME));
                saved.edit().remove(MigrationWebViewActivity.KEY_PENDING_PATH)
                    .remove(MigrationWebViewActivity.KEY_PENDING_NAME).apply();
            }
        }
        File[] items = directory(context).listFiles();
        if (items == null) throw new IOException("Pending storage unavailable");
        File latest = null;
        for (File file : items) {
            if (!validId(file.getName()) || excluded.contains(file.getName()) || !file.isFile()) continue;
            if (latest == null || file.lastModified() > latest.lastModified()
                    || (file.lastModified() == latest.lastModified() && file.getName().compareTo(latest.getName()) > 0)) {
                latest = file;
            }
        }
        return latest;
    }

    /**
     * 在 Web 端成功将导出包提交至 IndexedDB 后删除对应的持久化 ZIP 文件及文件名元数据。
     * 必须同时通过 UUID 格式校验与预期绝对路径一致性校验才执行删除，防止跨批次误删新到达的导出包。
     */
    static synchronized boolean clear(Context context, String id, String expectedPath) throws IOException {
        if (!validId(id)) return false;
        File target = new File(directory(context), id);
        if (!target.getAbsolutePath().equals(expectedPath) || !target.isFile()) return false;
        if (!target.delete()) throw new IOException("Pending export cleanup failed");
        prefs(context).edit().remove(id).apply();
        return true;
    }
}
