package com.rankchord.nuwa.nativeapp.platform;

import static org.junit.Assert.*;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InterruptedIOException;
import java.lang.reflect.Field;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.Base64;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;

import org.junit.Before;
import org.junit.Rule;
import org.junit.Test;
import org.junit.rules.TemporaryFolder;

public class PendingMigrationStoreTest {
    @Rule public final TemporaryFolder folder = new TemporaryFolder();
    private File root;
    private File marker;
    private PendingMigrationStore store;
    private byte[] archive;

    @Before public void setUp() throws Exception {
        root = folder.newFolder();
        store = new PendingMigrationStore(root, file -> marker = file);
        archive = zip("conversations.json", "[{\"id\":\"example\"}]");
    }

    private static byte[] zip(String name, String value) throws IOException {
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        try (ZipOutputStream zip = new ZipOutputStream(bytes)) {
            zip.putNextEntry(new ZipEntry(name));
            zip.write(value.getBytes(StandardCharsets.UTF_8));
            zip.closeEntry();
        }
        return bytes.toByteArray();
    }

    private File publish(byte[] bytes, long length) throws IOException {
        try (PendingMigrationStore.Download download = store.begin()) {
            download.write(bytes, bytes.length, length);
            return download.publish(length);
        }
    }

    private void assertPending(File file) throws IOException {
        assertEquals(file, store.current(null));
        assertArrayEquals(archive, Files.readAllBytes(file.toPath()));
        File[] parts = new File(root, "pending_migrations").listFiles((dir, name) -> name.endsWith(".part"));
        assertNotNull(parts);
        assertEquals(0, parts.length);
    }

    @Test public void declaredAndUnknownLengthLimitsNeverReplaceThePriorArchive() throws Exception {
        File saved = publish(archive, archive.length);
        long reserve = MigrationPolicy.RESERVED_BYTES;
        store = new PendingMigrationStore(root, file -> marker = file, () -> reserve);
        assertThrows(IOException.class, store::begin);
        store = new PendingMigrationStore(root, file -> marker = file, () -> reserve + archive.length - 1L);
        try (PendingMigrationStore.Download download = store.begin()) {
            assertThrows(IOException.class, () -> download.httpResponse(200, archive.length, null, null));
            assertTrue(download.failed());
        }
        try (PendingMigrationStore.Download download = store.begin()) {
            assertThrows(IOException.class, () -> download.beginBlob(archive.length));
        }
        try (PendingMigrationStore.Download download = store.begin()) {
            assertEquals(-1L, download.httpResponse(200, -1, null, null));
            assertThrows(IOException.class, () -> download.write(archive, archive.length, -1));
            assertEquals(0L, download.size());
        }
        assertPending(saved);
    }

    @Test public void mismatchedTotalsAndLateCancellationRetainTheSavedSource() throws Exception {
        File saved = publish(archive, archive.length);
        String encoded = Base64.getEncoder().encodeToString(archive);
        try (PendingMigrationStore.Download download = store.begin()) {
            download.beginBlob(archive.length);
            assertThrows(IOException.class, () -> download.writeBlob(encoded, archive.length, archive.length + 1));
            assertThrows(IOException.class, () -> download.publish(archive.length));
        }
        try (PendingMigrationStore.Download download = store.begin()) {
            download.writeBlob(encoded, archive.length, archive.length);
            java.util.concurrent.atomic.AtomicInteger reads = new java.util.concurrent.atomic.AtomicInteger();
            assertThrows(InterruptedIOException.class,
                () -> download.publish(archive.length, () -> reads.incrementAndGet() == 1));
            assertEquals(2, reads.get());
        }
        assertPending(saved);
    }

    @Test public void independentDownloadsAndStaleConfirmationPreserveBothPackages() throws Exception {
        File first, second;
        try (PendingMigrationStore.Download http = store.begin();
             PendingMigrationStore.Download blob = store.begin()) {
            http.write(archive, archive.length, -1);
            blob.writeBlob(Base64.getEncoder().encodeToString(archive), archive.length, archive.length);
            assertNull(store.current(null));
            first = http.publish(-1);
            assertEquals(first, marker);
            assertEquals(first, store.current(first.getAbsolutePath()));
            second = blob.publish(archive.length);
        }
        assertNotEquals(first, second);
        assertNull(store.current(first.getAbsolutePath()));
        assertFalse(store.acknowledge(first));
        assertEquals(second, marker);
        assertPending(second);
        assertTrue(store.acknowledge(second));
        assertFalse(store.acknowledge(second));
        assertPending(first);
        assertTrue(store.acknowledge(first));
        assertNull(marker);
        assertNull(store.current(null));
    }

    @Test public void legacyWithoutMarkerAndAbandonedPartAreHandledConservatively() throws Exception {
        File legacy = new File(root, "pending_migration.zip");
        Files.write(legacy.toPath(), archive);
        File unrelated = new File(root, "other.zip");
        Files.write(unrelated.toPath(), archive);
        assertEquals(legacy, store.current(legacy.getAbsolutePath()));
        assertNull(store.current(unrelated.getAbsolutePath()));
        assertFalse(store.acknowledge(unrelated));
        File pending = publish(archive, archive.length);
        File orphan = new File(pending.getParentFile(), "download-123456.part");
        Files.write(orphan.toPath(), archive);
        assertFalse(store.acknowledge(legacy));
        assertFalse(orphan.exists());
        assertPending(pending);
        assertTrue(store.acknowledge(pending));
        assertPending(legacy);
        assertTrue(store.acknowledge(legacy));
        assertTrue(unrelated.isFile());
        assertNull(store.current(null));
    }

    @Test public void completedDownloadSurvivesLostCallbackAndPreferenceFailure() throws Exception {
        store = new PendingMigrationStore(root, f -> { throw new IllegalStateException("prefs unavailable"); });
        File saved = publish(archive, archive.length);
        store = new PendingMigrationStore(root, f -> {});
        assertPending(saved);
        assertPending(saved); // Resolving a result does not consume it.
        assertTrue(store.acknowledge(saved));
        assertNull(store.current(null));
    }

    @Test public void rejectedArchivesNeverReplacePreviousExport() throws Exception {
        File saved = publish(archive, archive.length);
        byte[] badBody = archive.clone();
        badBody[30 + "conversations.json".length() + 1] ^= 4;
        byte[] badDirectory = archive.clone();
        int directory = ByteBuffer.wrap(archive).order(ByteOrder.LITTLE_ENDIAN).getInt(archive.length - 6);
        badDirectory[directory + 16] ^= 4;
        byte[] badOffset = archive.clone();
        badOffset[directory + 42] = 1;
        byte[] missingZip64 = archive.clone();
        Arrays.fill(missingZip64, directory + 42, directory + 46, (byte) 0xff);
        for (byte[] bad : new byte[][] {
            "<html>expired</html>".getBytes(StandardCharsets.UTF_8),
            Arrays.copyOf(archive, directory), Arrays.copyOf(archive, archive.length - 1),
            badBody, badDirectory, badOffset, missingZip64, zip("notice.txt", "error"), zip("conversations.json", ""),
            zip("nested/manifest.json", "{}"), zip("chat_session_index.json", "[]"),
            zip("conversations.json", "  <html>expired</html>")
        }) {
            assertThrows(IOException.class, () -> publish(bad, -1));
            assertPending(saved);
        }
        assertThrows(IOException.class, () -> publish(archive, archive.length + 1));
        assertThrows(IOException.class, () -> publish(archive, archive.length - 1));
        assertPending(saved);
    }

    @Test public void interruptedAndFailedWritesCannotPublishEvenAValidPrefix() throws Exception {
        File saved = publish(archive, archive.length);
        try (PendingMigrationStore.Download download = store.begin()) {
            download.write(archive, archive.length, -1);
            // Closing the underlying descriptor forces a real write failure without filling the disk.
            Field field = download.getClass().getDeclaredField("out");
            field.setAccessible(true);
            ((FileOutputStream) field.get(download)).close();
            assertThrows(IOException.class, () -> download.write(new byte[] {1}, 1, -1));
            assertTrue(download.failed());
            assertThrows(IOException.class, () -> download.publish(-1));
        }
        try (PendingMigrationStore.Download download = store.begin()) {
            download.write(archive, archive.length, -1);
            Thread.currentThread().interrupt();
            try {
                assertThrows(InterruptedIOException.class, () -> download.publish(-1));
            } finally {
                Thread.interrupted();
            }
        }
        assertPending(saved);
    }

    @Test public void blobRequiresBoundedContiguousChunksAndExactFinalLength() throws Exception {
        File saved = publish(archive, archive.length);
        String full = Base64.getEncoder().encodeToString(archive);
        for (String bad : new String[] {"#%", full, "A".repeat(2 * PendingMigrationStore.BLOB_BYTES)}) {
            try (PendingMigrationStore.Download download = store.begin()) {
                assertThrows(IOException.class, () -> download.writeBlob(bad, archive.length + 1, archive.length + 1));
                assertThrows(IOException.class, () -> download.publish(-1));
            }
        }
        try (PendingMigrationStore.Download download = store.begin()) {
            download.writeBlob(full, archive.length, archive.length + 1);
            assertThrows(IOException.class, () -> download.publish(archive.length + 1));
        }
        assertPending(saved);
    }

    @Test public void resumeRequiresSameEntityAndExactContiguousContentRange() throws Exception {
        int n = archive.length;
        String tag = "\"v1\"";
        String range = "bytes 7-" + (n - 1) + "/" + n;
        try (PendingMigrationStore.Download download = store.begin()) {
            assertEquals(n, download.httpResponse(200, n, null, tag));
            download.write(archive, 7, n);
            assertEquals(tag, download.ifRange());
            assertEquals(n, download.httpResponse(206, n - 7, range, tag));
            download.write(Arrays.copyOfRange(archive, 7, n), n - 7, n);
            assertPending(download.publish(n));
        }
        for (String bad : new String[] {null, "bytes 8-9/10", "bytes 7-9/" + n,
                "bytes 7-9223372036854775808/9223372036854775809", range}) {
            try (PendingMigrationStore.Download download = store.begin()) {
                download.httpResponse(200, n, null, tag);
                download.write(archive, 7, n);
                String responseTag = range.equals(bad) ? "\"changed\"" : tag;
                assertThrows(IOException.class, () -> download.httpResponse(206, n - 7, bad, responseTag));
                assertEquals(0, download.size());
                assertNull(download.ifRange());
            }
        }
        try (PendingMigrationStore.Download download = store.begin()) {
            download.httpResponse(200, n, null, "W/\"weak\"");
            download.write(archive, 7, n);
            assertNull(download.ifRange());
            download.httpResponse(200, n, null, null);
            assertEquals(0, download.size());
            download.write(archive, n, n);
            assertPending(download.publish(n));
        }
    }

    @Test public void zip64TrailerAndMaximumCommentAreCheckedWithoutOpeningZipFile() throws Exception {
        int end = archive.length - 22;
        ByteBuffer old = ByteBuffer.wrap(archive).order(ByteOrder.LITTLE_ENDIAN);
        ByteBuffer zip64 = ByteBuffer.allocate(archive.length + 76 + 65535).order(ByteOrder.LITTLE_ENDIAN);
        zip64.put(archive, 0, end);
        zip64.putInt(0x06064b50).putLong(44).putShort((short) 45).putShort((short) 45);
        zip64.putLong(0).putLong(1).putLong(1).putLong(old.getInt(end + 12)).putLong(old.getInt(end + 16));
        zip64.putInt(0x07064b50).putInt(0).putLong(end).putInt(1);
        zip64.putInt(0x06054b50).putInt(0).putInt(-1).putLong(-1).putShort((short) -1);
        File good = publish(zip64.array(), -1);
        zip64.putLong(end + 64, Long.MAX_VALUE);
        assertThrows(IOException.class, () -> publish(zip64.array(), -1));
        assertEquals(good, store.current(null));
    }

    @Test public void zip64OffsetFieldMustPointToTheActualLocalHeader() throws Exception {
        int end = archive.length - 22;
        ByteBuffer old = ByteBuffer.wrap(archive).order(ByteOrder.LITTLE_ENDIAN);
        int directory = old.getInt(end + 16);
        int extra = old.getShort(directory + 30) & 0xffff;
        int insert = directory + 46 + (old.getShort(directory + 28) & 0xffff) + extra;
        ByteBuffer large = ByteBuffer.allocate(archive.length + 12).order(ByteOrder.LITTLE_ENDIAN);
        large.put(archive, 0, insert).putShort((short) 1).putShort((short) 8).putLong(0);
        large.put(archive, insert, archive.length - insert);
        large.putShort(directory + 30, (short) (extra + 12));
        large.putInt(directory + 42, -1);
        large.putInt(end + 12 + 12, old.getInt(end + 12) + 12);
        File good = publish(large.array(), -1);
        large.putLong(insert + 4, 1L);
        assertThrows(IOException.class, () -> publish(large.array(), -1));
        assertEquals(good, store.current(null));
    }
}
