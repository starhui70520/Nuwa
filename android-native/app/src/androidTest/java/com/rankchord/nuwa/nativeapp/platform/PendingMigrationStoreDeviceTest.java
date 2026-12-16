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

@RunWith(AndroidJUnit4.class)
public class PendingMigrationStoreDeviceTest {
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
