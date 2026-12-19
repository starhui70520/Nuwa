package com.rankchord.nuwa.nativeapp.platform;

import static org.junit.Assert.*;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;

import org.junit.Rule;
import org.junit.Test;
import org.junit.rules.TemporaryFolder;

/**
 * DeepSeek 网页端一键迁移安全策略（`MigrationPolicy`）单元测试。
 *
 * - 模块职责：验证 `MigrationPolicy` 对授权聊天页面 Origin、受信任下载服务域名、`blob:` URL 归属、
 *   磁盘预留空间预算以及分块传输偏移量的校验规则。
 * - 调用链与依赖：被 `MigrationWebViewActivity`、`MigrationTransfer` 与 `PendingMigrationStore` 调用，
 *   作为 WebView 导出下载与 Base64 Blob 分片接收的前置安全闸门。
 * - 核心约束：
 *   1. 区分对话宿主页面（`chatPage`：仅限 `https://chat.deepseek.com` 默认 443 端口）与导出文件服务域名（`serviceUrl`），严禁未就绪页面、非 HTTPS、非标端口或跨域 `blob:` 触发下载。
 *   2. 最大导出包上限为 8 GiB（`8L << 30`），强制保留 128 MiB（`128L << 20`）磁盘安全余量，且小于最小 ZIP 头（<= 21 字节）的文件一律判为无效。
 *   3. Blob 分片校验全程使用 `long` 算术防溢出，强制要求偏移量单调连续、单块不超过 `CHUNK_BYTES` 且最终字节数精确对齐总长度。
 */
public class MigrationPolicyTest {
    @Rule public final TemporaryFolder tempFolder = new TemporaryFolder();
    /**
     * 验证聊天文档 Origin 与受信任下载服务 Origin 的职责隔离，拒绝明文 HTTP、非标端口、空白页及外域 `blob:` 下载请求。
     */
    @Test public void authorizedChatDocumentAndKnownServiceOriginsHaveSeparateRoles() {
        String page = MigrationPolicy.HOME;
        String download = "https://files.deepseek.com/export.zip";
        String blob = "blob:" + page + "example";
        assertTrue(MigrationPolicy.chatPage("https://chat.deepseek.com:443/account"));
        assertTrue(MigrationPolicy.serviceUrl(download));
        assertFalse(MigrationPolicy.chatPage(download));
        assertTrue(MigrationPolicy.permitsDownload(page, true, download, -1));
        assertTrue(MigrationPolicy.permitsDownload(page, true, blob, 100));
        assertFalse(MigrationPolicy.permitsDownload(page, false, download, 100));
        assertFalse(MigrationPolicy.permitsDownload(download, true, blob, 100));
        for (String other : new String[] {null, "", "https://example.test/", "http://chat.deepseek.com/",
                "https://chat.deepseek.com:8443/", "about:blank"}) {
            assertFalse(MigrationPolicy.serviceUrl(other));
            assertFalse(MigrationPolicy.permitsDownload(other, true, download, 100));
            assertFalse(MigrationPolicy.permitsDownload(page, true, other, 100));
        }
        assertFalse(MigrationPolicy.permitsBlob("blob:https://example.test/export"));
    }

    /**
     * 验证 8 GiB 容量上限、128 MiB 预留磁盘预算以及分块偏移/长度/编码字符数边界均采用 64 位长整型精确计算且无整数溢出。
     */
    @Test public void sizeAndSpaceBoundariesUseLongArithmeticAndExactOffsets() {
        long limit = MigrationPolicy.MAX_BYTES;
        long reserve = MigrationPolicy.RESERVED_BYTES;
        assertEquals(8L << 30, limit);
        assertEquals(128L << 20, reserve);
        assertEquals(0, MigrationPolicy.budget(reserve));
        assertEquals(1, MigrationPolicy.budget(reserve + 1));
        assertEquals(limit, MigrationPolicy.budget(Long.MAX_VALUE));
        assertTrue(MigrationPolicy.validSize(limit));
        assertFalse(MigrationPolicy.validSize(limit + 1));
        assertFalse(MigrationPolicy.validSize(21));
        assertTrue(MigrationPolicy.acceptsChunk(limit - 3, limit, limit, 4));
        assertTrue(MigrationPolicy.acceptsChunk(0, MigrationPolicy.CHUNK_BYTES, limit,
            MigrationPolicy.MAX_ENCODED_CHARS));
        assertFalse(MigrationPolicy.acceptsChunk(0, MigrationPolicy.CHUNK_BYTES + 1, limit,
            MigrationPolicy.MAX_ENCODED_CHARS));
        assertFalse(MigrationPolicy.acceptsChunk(4, 4, limit, 0));
        assertFalse(MigrationPolicy.acceptsChunk(4, 7, limit, 12));
        assertFalse(MigrationPolicy.acceptsChunk(1, Long.MAX_VALUE, limit, 4));
    }

    /**
     * 验证华为云 OBS（`*.myhuaweicloud.com` HTTPS 443）仅作为受信任导出包下载目标放行，
     * 绝不放行顶层 WebView 浏览（`serviceUrl == false`），且严格拒绝裸域、HTTP、非标端口与 userinfo。
     */
    @Test public void huaweiCloudObsAllowedForDownloadOnlyFromReadyChatPage() {
        String page = MigrationPolicy.HOME;
        String obs = "https://ds-export.obs.cn-east-3.myhuaweicloud.com/export.zip?AccessKeyId=signed";
        assertTrue(MigrationPolicy.obsStorageUrl(obs));
        assertTrue(MigrationPolicy.downloadUrl(obs));
        assertFalse(MigrationPolicy.serviceUrl(obs));
        assertTrue(MigrationPolicy.permitsDownload(page, true, obs, 4096));
        assertFalse(MigrationPolicy.permitsDownload(page, false, obs, 4096));
        assertFalse(MigrationPolicy.permitsDownload("https://files.deepseek.com/", true, obs, 4096));

        for (String invalidObs : new String[] {
            "https://myhuaweicloud.com/export.zip",
            "http://ds-export.obs.cn-east-3.myhuaweicloud.com/export.zip",
            "https://ds-export.obs.cn-east-3.myhuaweicloud.com:8443/export.zip",
            "https://user:pass@ds-export.obs.cn-east-3.myhuaweicloud.com/export.zip",
            "https://myhuaweicloud.com.evil.test/export.zip"
        }) {
            assertFalse(invalidObs, MigrationPolicy.obsStorageUrl(invalidObs));
            assertFalse(invalidObs, MigrationPolicy.downloadUrl(invalidObs));
            assertFalse(invalidObs, MigrationPolicy.permitsDownload(page, true, invalidObs, 4096));
        }
    }

    /**
     * 验证 `MigrationTransfer` 从 `chat.deepseek.com` 302 跳转至 `*.myhuaweicloud.com` 时：
     * 首跳携带 DeepSeek `Cookie` 与 `Referer`，跨域 OBS 跳彻底剥离 `Cookie` 与 `Referer` 并落盘完整 ZIP；
     * 跳转至未知第三方域名立即失败且绝不发起跨域连接；执行器关闭后调用 `cancel()` 不抛 `RejectedExecutionException`。
     */
    @Test public void redirectToHuaweiObsStripsCookiesRejectsUntrustedHopsAndCancelSurvivesShutdown() throws Exception {
        File root = tempFolder.newFolder();
        PendingMigrationStore store = new PendingMigrationStore(root, f -> {});
        byte[] zipPayload = buildValidExportZip();
        String startUrl = "https://chat.deepseek.com/api/v0/chat/export_download";
        String obsUrl = "https://ds-export.obs.cn-east-3.myhuaweicloud.com/bucket/export.zip?signature=xyz";

        Map<String, FakeHttpConnection> opened = new HashMap<>();
        ExecutorService executor = Executors.newSingleThreadExecutor();
        CountDownLatch doneLatch = new CountDownLatch(1);
        AtomicReference<File> savedFile = new AtomicReference<>();
        AtomicBoolean failed = new AtomicBoolean(false);

        MigrationTransfer.Listener listener = new MigrationTransfer.Listener() {
            @Override public void progress(MigrationTransfer sender, long loaded, long total) {}
            @Override public void nextChunk(MigrationTransfer sender) {}
            @Override public void verifying(MigrationTransfer sender) {}
            @Override public void failed(MigrationTransfer sender) {
                failed.set(true);
                doneLatch.countDown();
            }
            @Override public void saved(MigrationTransfer sender, File archive) {
                savedFile.set(archive);
                doneLatch.countDown();
            }
        };

        try {
            MigrationTransfer transfer = new MigrationTransfer(
                store,
                executor,
                listener,
                url -> {
                    FakeHttpConnection conn;
                    if (url.toString().equals(startUrl)) {
                        conn = FakeHttpConnection.redirect(url, 302, obsUrl);
                    } else if (url.toString().equals(obsUrl)) {
                        conn = FakeHttpConnection.ok(url, zipPayload);
                    } else {
                        throw new AssertionError("Unexpected URL: " + url);
                    }
                    opened.put(url.toString(), conn);
                    return conn;
                },
                url -> "ds_auth=top_secret_session_cookie"
            );
            transfer.startHttp(startUrl, "NuwaTest/1.0");
            assertTrue(doneLatch.await(5, TimeUnit.SECONDS));
            assertFalse(failed.get());
            assertNotNull(savedFile.get());
            assertArrayEquals(zipPayload, Files.readAllBytes(savedFile.get().toPath()));

            FakeHttpConnection firstHop = opened.get(startUrl);
            assertNotNull(firstHop);
            assertEquals("ds_auth=top_secret_session_cookie", firstHop.requestHeader("Cookie"));
            assertEquals(MigrationPolicy.HOME, firstHop.requestHeader("Referer"));

            FakeHttpConnection obsHop = opened.get(obsUrl);
            assertNotNull(obsHop);
            assertNull("OBS hop must NEVER receive DeepSeek Cookie", obsHop.requestHeader("Cookie"));
            assertNull("OBS hop must NEVER receive DeepSeek Referer", obsHop.requestHeader("Referer"));

            // Redirect to untrusted domain must fail immediately without opening untrusted socket
            CountDownLatch failLatch = new CountDownLatch(1);
            AtomicBoolean untrustedFailed = new AtomicBoolean(false);
            AtomicBoolean untrustedOpened = new AtomicBoolean(false);
            MigrationTransfer badTransfer = new MigrationTransfer(
                store,
                executor,
                new MigrationTransfer.Listener() {
                    @Override public void progress(MigrationTransfer sender, long loaded, long total) {}
                    @Override public void nextChunk(MigrationTransfer sender) {}
                    @Override public void verifying(MigrationTransfer sender) {}
                    @Override public void failed(MigrationTransfer sender) {
                        untrustedFailed.set(true);
                        failLatch.countDown();
                    }
                    @Override public void saved(MigrationTransfer sender, File archive) {
                        failLatch.countDown();
                    }
                },
                url -> {
                    if (url.toString().equals(startUrl)) {
                        return FakeHttpConnection.redirect(url, 302, "https://evil.example.test/steal.zip");
                    }
                    untrustedOpened.set(true);
                    throw new AssertionError("Must not open untrusted redirect target: " + url);
                },
                url -> "ds_auth=top_secret_session_cookie"
            );
            badTransfer.startHttp(startUrl, "NuwaTest/1.0");
            assertTrue(failLatch.await(5, TimeUnit.SECONDS));
            assertTrue(untrustedFailed.get());
            assertFalse(untrustedOpened.get());
        } finally {
            executor.shutdownNow();
        }

        // Calling cancel() after executor is shut down must NOT throw RejectedExecutionException
        MigrationTransfer cancelledAfterShutdown = new MigrationTransfer(
            store, executor, listener,
            url -> { throw new IOException("unused"); },
            url -> null
        );
        cancelledAfterShutdown.cancel();
    }

    private static byte[] buildValidExportZip() throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        try (ZipOutputStream zip = new ZipOutputStream(out)) {
            zip.putNextEntry(new ZipEntry("conversations.json"));
            zip.write("[{\"id\":\"obs-1\"}]".getBytes(StandardCharsets.UTF_8));
            zip.closeEntry();
        }
        return out.toByteArray();
    }

    private static final class FakeHttpConnection extends HttpURLConnection {
        private final int status;
        private final Map<String, String> responseHeaders;
        private final byte[] body;
        private final Map<String, String> sentHeaders = new HashMap<>();

        private FakeHttpConnection(URL u, int status, Map<String, String> responseHeaders, byte[] body) {
            super(u);
            this.status = status;
            this.responseHeaders = responseHeaders;
            this.body = body;
        }

        static FakeHttpConnection redirect(URL u, int status, String location) {
            Map<String, String> headers = new HashMap<>();
            headers.put("Location", location);
            return new FakeHttpConnection(u, status, headers, new byte[0]);
        }

        static FakeHttpConnection ok(URL u, byte[] body) {
            Map<String, String> headers = new HashMap<>();
            headers.put("ETag", "\"obs-etag-1\"");
            return new FakeHttpConnection(u, 200, headers, body);
        }

        @Override public void setRequestProperty(String key, String value) {
            sentHeaders.put(key, value);
        }

        String requestHeader(String key) {
            return sentHeaders.get(key);
        }

        @Override public int getResponseCode() {
            return status;
        }

        @Override public String getHeaderField(String name) {
            return responseHeaders.get(name);
        }

        @Override public long getContentLengthLong() {
            return body.length;
        }

        @Override public InputStream getInputStream() {
            return new ByteArrayInputStream(body);
        }

        @Override public void disconnect() {}
        @Override public boolean usingProxy() { return false; }
        @Override public void connect() {}
    }
}
