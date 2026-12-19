package com.rankchord.nuwa.nativeapp.platform;

import android.webkit.CookieManager;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.InterruptedIOException;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Future;
import java.util.concurrent.RejectedExecutionException;

/**
 * 模块职责：单次获准的 DeepSeek 历史导出包传输执行器，统一承载 WebView {@code blob:} 分片解码落盘与 HTTPS 直连带 ETag 断点续传下载两种传输通道。
 * 调用链与依赖：由 {@link MigrationWebViewActivity} 在顶层文档认领下载后实例化，所有磁盘流操作均提交至单线程 IO 执行器（{@code executor}），通过 {@link PendingMigrationStore} 完成预算检查、ZIP/ZIP64 结构与 CRC 完整性校验及原子发布。
 * 核心约束：
 * 1. 暂存写入流 {@code blob} 仅由该单线程 {@code executor} 独占读写，严禁跨线程并发写同一 `.part` 文件；进度回调按 350ms 最小间隔节流以避免刷爆主线程消息队列。
 * 2. HTTP 下载关闭自动重定向，手动逐跳（最多 5 跳）强制执行 {@link MigrationPolicy#downloadUrl} 白名单校验（仅放行 DeepSeek 服务域与华为云 OBS {@code *.myhuaweicloud.com} HTTPS 443），且仅在 {@link MigrationPolicy#serviceUrl} 同源跳携带 {@code Cookie}/{@code Referer} 以严防跨域凭据泄露；取消时在独立短线程异步断开 {@link HttpURLConnection} 以绝不阻塞 UI 线程。
 */
final class MigrationTransfer {
    /** 导出包传输进度、分片推进、校验阶段与完成/失败回调接口。 */
    interface Listener {
        void progress(MigrationTransfer sender, long loaded, long total);
        void nextChunk(MigrationTransfer sender);
        void verifying(MigrationTransfer sender);
        void failed(MigrationTransfer sender);
        void saved(MigrationTransfer sender, File archive);
    }

    /** HTTP 连接工厂（默认直连 {@link URL#openConnection()}，支持离线测试替身注入）。 */
    interface ConnectionOpener {
        HttpURLConnection open(URL url) throws IOException;
    }

    /** 同源站点 Cookie 读取接口（仅对 {@code *.deepseek.com} 调用，绝不向第三方对象存储泄露凭据）。 */
    interface CookieSource {
        String cookiesFor(String url);
    }

    private final PendingMigrationStore store;
    private final ExecutorService executor;
    private final Listener listener;
    private final ConnectionOpener connectionOpener;
    private final CookieSource cookieSource;
    private volatile boolean cancelled;
    private volatile HttpURLConnection connection;
    private Future<?> work;
    private PendingMigrationStore.Download blob;
    private long total;
    private boolean hasProgress;
    private long lastProgressNano;

    MigrationTransfer(PendingMigrationStore store, ExecutorService executor, Listener listener) {
        this(
            store,
            executor,
            listener,
            url -> (HttpURLConnection) url.openConnection(),
            url -> CookieManager.getInstance().getCookie(url)
        );
    }

    MigrationTransfer(
        PendingMigrationStore store,
        ExecutorService executor,
        Listener listener,
        ConnectionOpener connectionOpener,
        CookieSource cookieSource
    ) {
        this.store = store;
        this.executor = executor;
        this.listener = listener;
        this.connectionOpener = connectionOpener;
        this.cookieSource = cookieSource;
    }

    private void checkActive() throws InterruptedIOException {
        PendingMigrationStore.checkActive();
        if (cancelled) throw new InterruptedIOException();
    }

    private void progress(long size, long expected) {
        long now = System.nanoTime();
        if (hasProgress && now - lastProgressNano < 350_000_000L) return;
        hasProgress = true;
        lastProgressNano = now;
        listener.progress(this, size, expected);
    }

    /** 取消当前传输任务：置位取消标志、中断执行器任务、异步断开底层 HTTP Socket 并排入暂存文件销毁清理（执行器已关闭时同步兜底清理）。 */
    void cancel() {
        cancelled = true;
        if (work != null) work.cancel(true);
        HttpURLConnection request = connection;
        if (request != null) {
            // An interrupted socket read can outlive Future.cancel. Never block the UI waiting for it.
            new Thread(request::disconnect, "migration-disconnect").start();
        }
        try {
            executor.execute(this::discard);
        } catch (RejectedExecutionException ignored) {
            discard();
        }
    }

    private void discard() {
        if (blob != null) {
            try { blob.close(); } catch (IOException ignored) { /* Abandoned parts are swept on next open. */ }
            blob = null;
        }
    }

    private void verify(PendingMigrationStore.Download download, long expected) throws IOException {
        checkActive();
        listener.verifying(this);
        File archive = download.publish(expected, () -> !cancelled);
        if (!cancelled) listener.saved(this, archive);
    }

    /** 在单线程 IO 执行器上处理从 WebView 拉取到的单帧 Blob JSON（{@code start} / {@code chunk} / {@code end}），写入成功后驱动拉取下一分片或校验发布。 */
    void receiveBlob(String reply) {
        work = executor.submit(() -> {
            try {
                checkActive();
                if (reply == null || reply.length() > 2 * MigrationPolicy.MAX_ENCODED_CHARS + 256) {
                    throw new IOException("Invalid migration reply");
                }
                JSONObject item = new JSONObject(reply);
                switch (item.getString("type")) {
                    case "start":
                        if (blob != null) throw new IOException("Duplicate start");
                        total = item.getLong("total");
                        if (!MigrationPolicy.validSize(total)) throw new IOException("Invalid export size");
                        blob = store.begin();
                        blob.beginBlob(total);
                        break;
                    case "chunk":
                        if (blob == null) throw new IOException("Missing start");
                        blob.writeBlob(item.getString("data"), item.getLong("loaded"), total);
                        progress(blob.size(), total);
                        break;
                    case "end":
                        if (blob == null) throw new IOException("Missing data");
                        try (PendingMigrationStore.Download complete = blob) {
                            blob = null;
                            verify(complete, total);
                        }
                        return;
                    default:
                        throw new IOException("Export read failed");
                }
                if (!cancelled) listener.nextChunk(this);
            } catch (IOException | JSONException | RuntimeException error) {
                discard();
                if (!cancelled) listener.failed(this);
            }
        });
    }

    /** 在单线程 IO 执行器上启动支持最多 3 次强 ETag {@code If-Range} 断点续传的 HTTPS 导出包下载与 ZIP 完整性校验。 */
    void startHttp(String source, String userAgent) {
        work = executor.submit(() -> {
            try (PendingMigrationStore.Download download = store.begin()) {
                long expected;
                for (int attempt = 1; ; attempt++) {
                    checkActive();
                    try {
                        expected = receiveHttp(download, source, userAgent);
                        break;
                    } catch (IOException error) {
                        if (attempt >= 3 || download.failed() || error instanceof RedirectPolicyException) throw error;
                        checkActive();
                        Thread.sleep(1000L * attempt);
                    }
                }
                verify(download, expected);
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
            } catch (IOException | RuntimeException error) {
                if (!cancelled) listener.failed(this);
            }
        });
    }

    private long receiveHttp(PendingMigrationStore.Download download, String source, String userAgent)
            throws IOException {
        URL url = new URL(source);
        for (int redirects = 0; redirects <= 5; redirects++) {
            checkActive();
            String currentUrl = url.toString();
            if (!MigrationPolicy.downloadUrl(currentUrl)) {
                throw new RedirectPolicyException("Unsupported download origin");
            }
            HttpURLConnection conn = connectionOpener.open(url);
            connection = conn;
            try {
                checkActive();
                conn.setInstanceFollowRedirects(false);
                conn.setConnectTimeout(20000);
                conn.setReadTimeout(60000);
                conn.setRequestProperty("Accept-Encoding", "identity");
                if (MigrationPolicy.serviceUrl(currentUrl)) {
                    String cookies = cookieSource.cookiesFor(currentUrl);
                    if (cookies != null && !cookies.isEmpty()) conn.setRequestProperty("Cookie", cookies);
                    conn.setRequestProperty("Referer", MigrationPolicy.HOME);
                }
                if (userAgent != null && !userAgent.isEmpty()) conn.setRequestProperty("User-Agent", userAgent);
                if (download.ifRange() != null) {
                    conn.setRequestProperty("Range", "bytes=" + download.size() + "-");
                    conn.setRequestProperty("If-Range", download.ifRange());
                }
                int code = conn.getResponseCode();
                if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
                    String location = conn.getHeaderField("Location");
                    if (location == null || location.isEmpty()) throw new RedirectPolicyException("Missing redirect");
                    url = new URL(url, location);
                    continue;
                }
                long expected = download.httpResponse(code, conn.getContentLengthLong(),
                    conn.getHeaderField("Content-Range"), conn.getHeaderField("ETag"));
                try (InputStream in = conn.getInputStream()) {
                    byte[] buffer = new byte[65536];
                    int count;
                    while ((count = in.read(buffer)) != -1) {
                        checkActive();
                        download.write(buffer, count, expected);
                        progress(download.size(), expected);
                    }
                }
                if (expected >= 0 && download.size() != expected) throw new IOException("Incomplete response");
                return expected;
            } finally {
                connection = null;
                conn.disconnect();
            }
        }
        throw new RedirectPolicyException("Too many redirects");
    }

    private static final class RedirectPolicyException extends IOException {
        RedirectPolicyException(String message) {
            super(message);
        }
    }
}
