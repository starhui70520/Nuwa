package com.rankchord.nuwa.nativeapp.platform;

import static org.junit.Assert.*;

import android.content.Context;
import android.content.ContextWrapper;
import android.content.SharedPreferences;

import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;

import org.junit.Test;
import org.junit.rules.TemporaryFolder;
import org.junit.runner.RunWith;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Base64;
import java.util.UUID;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;

/**
 * 待处理 WebView 迁移归档存储（{@link PendingMigrationStore}）原子发布与标记丢失恢复真机测试。
 *
 * <ul>
 *   <li><b>模块职责</b>：验证跨进程/跨 Activity 旧版迁移下载器在分块写入 Base64 归档、{@code publish} 原子发布新文件、{@code SharedPreferences} 指针意外丢失以及旧版 {@code pending_migration.zip} 延迟回调到达时的路径解析与逐级 {@code acknowledge} 确认清理逻辑。</li>
 *   <li><b>调用链与依赖</b>：由 {@code AndroidJUnit4} 运行；通过 {@code ContextWrapper} 与 {@code TemporaryFolder} 将 {@code filesDir} 和 {@code PendingMigrationStore.PREFS_NAME} 完全隔离至临时沙盒。</li>
 *   <li><b>核心约束</b>：未调用 {@code publish} 前新下载对 {@code current()} 不可见；即便首选项指针丢失，新生成的已发布归档仍可通过显式回传路径安全寻回并优先确认，随后自动回退暴露遗留的 {@code pending_migration.zip} 直至全部确认完毕。</li>
 * </ul>
 */
@RunWith(AndroidJUnit4.class)
public class PendingMigrationStoreDeviceTest {
    /** 验证分块写入在发布前不覆盖旧文件、首选项清空后仍能识别新发布文件并拒绝提前确认旧文件，按新后旧顺序全部确认后彻底清空标记与状态。 */
    @Test public void atomicPublicationSurvivesLostMarkerAndDelayedLegacyResult() throws Exception {
        Context app = InstrumentationRegistry.getInstrumentation().getTargetContext();
        TemporaryFolder folder = new TemporaryFolder(app.getCacheDir());
        folder.create();
        String key = "migration-test-" + UUID.randomUUID();
        Context isolated = new ContextWrapper(app) {
            @Override public File getFilesDir() { return folder.getRoot(); }

            @Override public SharedPreferences getSharedPreferences(String name, int mode) {
                assertEquals(PendingMigrationStore.PREFS_NAME, name);
                return app.getSharedPreferences(key, mode);
            }
        };
        try {
            SharedPreferences prefs = isolated.getSharedPreferences(PendingMigrationStore.PREFS_NAME, Context.MODE_PRIVATE);
            ByteArrayOutputStream bytes = new ByteArrayOutputStream();
            try (ZipOutputStream zip = new ZipOutputStream(bytes)) {
                zip.putNextEntry(new ZipEntry("conversations.json"));
                zip.write("[{\"id\":\"设备回归\"}]".getBytes(StandardCharsets.UTF_8));
                zip.closeEntry();
            }
            File legacy = new File(folder.getRoot(), "pending_migration.zip");
            Files.write(legacy.toPath(), bytes.toByteArray());
            assertTrue(prefs.edit().putString(PendingMigrationStore.KEY_PENDING_PATH, legacy.getAbsolutePath()).commit());
            assertEquals(legacy, PendingMigrationStore.current(isolated, null));

            File saved;
            try (PendingMigrationStore.Download download = PendingMigrationStore.open(isolated).begin()) {
                download.writeBlob(Base64.getEncoder().encodeToString(bytes.toByteArray()), bytes.size(), bytes.size());
                assertEquals(legacy, PendingMigrationStore.current(isolated, null));
                saved = download.publish(bytes.size());
            }
            assertEquals(saved.getAbsolutePath(), prefs.getString(PendingMigrationStore.KEY_PENDING_PATH, null));
            assertTrue(prefs.edit().clear().commit());
            assertNull(PendingMigrationStore.current(isolated, legacy.getAbsolutePath()));
            assertFalse(PendingMigrationStore.acknowledge(isolated, legacy));
            assertEquals(saved, PendingMigrationStore.current(isolated, saved.getAbsolutePath()));
            assertArrayEquals(bytes.toByteArray(), Files.readAllBytes(saved.toPath()));
            assertTrue(PendingMigrationStore.acknowledge(isolated, saved));
            assertEquals(legacy.getAbsolutePath(), prefs.getString(PendingMigrationStore.KEY_PENDING_PATH, null));
            assertTrue(PendingMigrationStore.acknowledge(isolated, legacy));
            assertTrue(prefs.getAll().isEmpty());
            assertNull(PendingMigrationStore.current(isolated, null));
        } finally {
            app.deleteSharedPreferences(key);
            folder.delete();
        }
    }
}
