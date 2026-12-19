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

/**
 * 待导入迁移包持久化暂存库（`PendingMigrationStore`）单元测试。
 *
 * - 模块职责：验证 `PendingMigrationStore` 在 HTTP 流式下载、206 断点续传、WebView Blob Base64 分块写入、
 *   ZIP/ZIP64 中央目录零解压预检、原子发布（`publish`）及消费确认（`acknowledge`）全流程的崩溃安全性。
 * - 调用链与依赖：上游由 `MigrationTransfer` 与 `MigrationWebViewActivity` 写入导出包，下游由 `ChatViewModel`
 *   读取 `current(...)` 并在历史记录成功落库后调用 `acknowledge(...)` 清理暂存文件。
 * - 核心约束：
 *   1. 任何磁盘空间不足、长度不匹配、中途取消、线程中断或底层流异常均不得覆盖或破坏先前已成功保存的导出包，且关闭后不得残留 `.part` 临时文件。
 *   2. 发布前在不打开 `ZipFile`（避免畸形压缩包引发 native 层崩溃或超大内存分配）的前提下校验 EOCD / ZIP64 尾标、中央目录偏移、本地文件头与有效负载文件名（如非空且非 HTML 错误页的 `conversations.json`）。
 *   3. HTTP 206 续传必须同时匹配强 `ETag`（拒绝弱 ETag `W/...` 或变更 ETag）与精确连续的 `Content-Range`。
 */
public class PendingMigrationStoreTest {
    @Rule public final TemporaryFolder folder = new TemporaryFolder();
    private File root;
    private File marker;
    private PendingMigrationStore store;
    private byte[] archive;

    /** 初始化临时存储根目录、标记回调与最小合法 `conversations.json` 测试压缩包。 */
    @Before public void setUp() throws Exception {
        root = folder.newFolder();
        store = new PendingMigrationStore(root, file -> marker = file);
        archive = zip("conversations.json", "[{\"id\":\"example\"}]");
    }

    /** 构造包含单个 UTF-8 文本条目的内存 ZIP 字节数组供校验与损坏注入测试使用。 */
    private static byte[] zip(String name, String value) throws IOException {
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        try (ZipOutputStream zip = new ZipOutputStream(bytes)) {
            zip.putNextEntry(new ZipEntry(name));
            zip.write(value.getBytes(StandardCharsets.UTF_8));
            zip.closeEntry();
        }
        return bytes.toByteArray();
    }

    /** 执行一次完整的流式写入并发布为待消费迁移包文件。 */
    private File publish(byte[] bytes, long length) throws IOException {
        try (PendingMigrationStore.Download download = store.begin()) {
            download.write(bytes, bytes.length, length);
            return download.publish(length);
        }
    }

    /** 断言当前待消费迁移包与预期文件一致、内容完好且暂存目录下无残留 `.part` 分片。 */
    private void assertPending(File file) throws IOException {
        assertEquals(file, store.current(null));
        assertArrayEquals(archive, Files.readAllBytes(file.toPath()));
        File[] parts = new File(root, "pending_migrations").listFiles((dir, name) -> name.endsWith(".part"));
        assertNotNull(parts);
        assertEquals(0, parts.length);
    }

    /**
     * 验证可用空间不足以覆盖预留空间（128 MiB）加上已知或未知响应长度时，下载被拒绝且先前已发布的归档保持完好。
     */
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

    /**
     * 验证 Blob 分块累计长度与总长度不一致或发布校验中途被取消（抛出 `InterruptedIOException`）时，绝不覆盖旧归档。
     */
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

    /**
     * 验证并发或先后独立的两次下载各自保留归档文件，旧路径确认不会误删最新归档，且按序确认后才彻底清空待消费队列。
     */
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

    /**
     * 验证旧版无标记文件（`pending_migration.zip`）与遗留孤儿 `.part` 文件的保守处理：清理孤儿 `.part`，但绝不误删无关 ZIP 文件。
     */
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

    /**
     * 验证即使 SharedPreferences 标记写入抛出异常或回调丢失，已落盘的归档仍可通过目录扫描找回且多次读取不会消费文件。
     */
    @Test public void completedDownloadSurvivesLostCallbackAndPreferenceFailure() throws Exception {
        store = new PendingMigrationStore(root, f -> { throw new IllegalStateException("prefs unavailable"); });
        File saved = publish(archive, archive.length);
        store = new PendingMigrationStore(root, f -> {});
        assertPending(saved);
        assertPending(saved); // Resolving a result does not consume it.
        assertTrue(store.acknowledge(saved));
        assertNull(store.current(null));
    }

    /**
     * 验证 HTML 过期错误页、截断 ZIP、损坏本地头/中央目录/偏移、缺失 ZIP64 扩展或空 JSON 等无效归档均被拒绝且不替换已有备份。
     */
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

    /**
     * 验证底层文件描述符写入失败或当前线程带中断标志时，即使前缀字节已是完整合法 ZIP 也严禁发布。
     */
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

    /**
     * 验证 Blob 分块传输强制要求合法 Base64、单块体积受限、偏移连续且最终字节数与声明总长度精确相等。
     */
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

    /**
     * 验证 HTTP 断点续传（206 Partial Content）严格校验强 `ETag` 一致性与连续 `Content-Range`，弱 ETag 或范围不匹配时拒绝续传并重置进度。
     */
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

    /**
     * 验证不依赖 `ZipFile` 的纯流式尾标检查能够正确校验带最大 65535 字节注释的 ZIP64 EOCD 与 Locator 结构，并拦截篡改偏移。
     */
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

    /**
     * 验证当中央目录条目使用 `0xFFFFFFFF` 溢出标记转入 ZIP64 扩展字段时，64 位偏移量必须精确指向真实 Local File Header。
     */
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
