package com.rankchord.nuwa;

import android.content.Context;
import android.content.SharedPreferences;

import java.io.File;
import java.io.IOException;
import java.util.Collections;
import java.util.Set;
import java.util.UUID;

/** Each completed ZIP is its own durable queue entry. Temporary downloads never become visible. */
final class PendingMigrationExports {
    private static final String DEFAULT_NAME = "deepseek_data.zip";

    private PendingMigrationExports() {}

    private static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences(MigrationWebViewActivity.PREFS_NAME, Context.MODE_PRIVATE);
    }

    private static File directory(Context context) throws IOException {
        File dir = new File(context.getFilesDir(), "pending_migrations");
        if (!dir.isDirectory() && !dir.mkdirs() && !dir.isDirectory()) {
            throw new IOException("Pending storage unavailable");
        }
        return dir;
    }

    static File staging(Context context) {
        return new File(context.getFilesDir(), "pending_migration_" + UUID.randomUUID() + ".part");
    }

    static synchronized File publish(Context context, File part, String name) throws IOException {
        File target = new File(directory(context), UUID.randomUUID() + ".zip");
        if (!part.isFile() || target.exists() || !part.renameTo(target)) {
            throw new IOException("Pending export unavailable");
        }
        // The display name is optional. The atomic rename above commits the actual queue entry.
        prefs(context).edit().putString(target.getName(), name == null ? DEFAULT_NAME : name).apply();
        return target;
    }

    static String displayName(Context context, File file) {
        return prefs(context).getString(file.getName(), DEFAULT_NAME);
    }

    private static boolean validId(String id) {
        return id != null && id.matches("[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\\.zip");
    }

    static synchronized File latest(Context context) throws IOException {
        return latest(context, Collections.emptySet());
    }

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

    static synchronized boolean clear(Context context, String id, String expectedPath) throws IOException {
        if (!validId(id)) return false;
        File target = new File(directory(context), id);
        if (!target.getAbsolutePath().equals(expectedPath) || !target.isFile()) return false;
        if (!target.delete()) throw new IOException("Pending export cleanup failed");
        prefs(context).edit().remove(id).apply();
        return true;
    }
}
