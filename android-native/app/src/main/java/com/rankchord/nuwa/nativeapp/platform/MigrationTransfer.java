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

/** One transfer per authorized document. Only the serial IO executor owns the staging stream. */
final class MigrationTransfer {
    interface Listener {
        void progress(MigrationTransfer sender, long loaded, long total);
        void nextChunk(MigrationTransfer sender);
        void verifying(MigrationTransfer sender);
        void failed(MigrationTransfer sender);
        void saved(MigrationTransfer sender, File archive);
    }

    private final PendingMigrationStore store;
    private final ExecutorService executor;
    private final Listener listener;
    private volatile boolean cancelled;
    private volatile HttpURLConnection connection;
    private Future<?> work;
    private PendingMigrationStore.Download blob;
    private long total;
    private long lastProgress;

    MigrationTransfer(PendingMigrationStore store, ExecutorService executor, Listener listener) {
        this.store = store;
        this.executor = executor;
        this.listener = listener;
    }

    private void checkActive() throws InterruptedIOException {
        PendingMigrationStore.checkActive();
        if (cancelled) throw new InterruptedIOException();
    }

    private void progress(long size, long expected) {
        long now = android.os.SystemClock.elapsedRealtime();
        if (now - lastProgress < 350L) return;
        lastProgress = now;
        listener.progress(this, size, expected);
    }

    void cancel() {
        cancelled = true;
        if (work != null) work.cancel(true);
        HttpURLConnection request = connection;
        if (request != null) {
            // An interrupted socket read can outlive Future.cancel. Never block the UI waiting for it.
            new Thread(request::disconnect, "migration-disconnect").start();
        }
        executor.execute(this::discard);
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
                        if (attempt >= 3 || download.failed()) throw error;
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
            if (!MigrationPolicy.serviceUrl(url.toString())) throw new IOException("Unsupported download origin");
            HttpURLConnection conn = (HttpURLConnection) url.openConnection();
            connection = conn;
            try {
                checkActive();
                conn.setInstanceFollowRedirects(false);
                conn.setConnectTimeout(20000);
                conn.setReadTimeout(60000);
                conn.setRequestProperty("Accept-Encoding", "identity");
                String cookies = CookieManager.getInstance().getCookie(url.toString());
                if (cookies != null && !cookies.isEmpty()) conn.setRequestProperty("Cookie", cookies);
                conn.setRequestProperty("Referer", MigrationPolicy.HOME);
                if (userAgent != null && !userAgent.isEmpty()) conn.setRequestProperty("User-Agent", userAgent);
                if (download.ifRange() != null) {
                    conn.setRequestProperty("Range", "bytes=" + download.size() + "-");
                    conn.setRequestProperty("If-Range", download.ifRange());
                }
                int code = conn.getResponseCode();
                if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
                    String location = conn.getHeaderField("Location");
                    if (location == null || location.isEmpty()) throw new IOException("Missing redirect");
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
        throw new IOException("Too many redirects");
    }
}
