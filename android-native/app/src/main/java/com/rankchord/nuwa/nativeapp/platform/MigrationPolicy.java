package com.rankchord.nuwa.nativeapp.platform;

import java.net.URI;
import java.util.Locale;

/** Pure policy shared by navigation, main-document callbacks, download starts and every HTTP redirect. */
final class MigrationPolicy {
    static final String CHAT_ORIGIN = "https://chat.deepseek.com";
    static final String HOME = CHAT_ORIGIN + "/";
    static final long MAX_BYTES = 8L * 1024 * 1024 * 1024;
    static final long RESERVED_BYTES = 128L * 1024 * 1024;
    static final int CHUNK_BYTES = 512 * 1024;
    static final int MAX_ENCODED_CHARS = ((CHUNK_BYTES + 2) / 3) * 4;

    private MigrationPolicy() {}

    private static String httpsHost(String value) {
        if (value == null || value.isEmpty()) return "";
        try {
            URI uri = URI.create(value);
            String host = uri.getHost();
            if (!"https".equalsIgnoreCase(uri.getScheme()) || host == null || uri.getRawUserInfo() != null ||
                (uri.getPort() != -1 && uri.getPort() != 443)) return "";
            return host.toLowerCase(Locale.ROOT);
        } catch (IllegalArgumentException invalid) {
            return "";
        }
    }

    static boolean serviceUrl(String value) {
        String host = httpsHost(value);
        return host.equals("deepseek.com") || host.endsWith(".deepseek.com");
    }

    static boolean chatPage(String value) {
        return httpsHost(value).equals("chat.deepseek.com");
    }

    static boolean permitsBlob(String value) {
        return value != null && value.startsWith("blob:") && chatPage(value.substring(5));
    }

    static boolean permitsDownload(String page, boolean mainDocumentConfirmed, String url, long length) {
        return mainDocumentConfirmed && chatPage(page) && (permitsBlob(url) || serviceUrl(url))
            && (length == -1 || length == 0 || validSize(length));
    }

    static boolean validSize(long length) {
        return length >= 22 && length <= MAX_BYTES;
    }

    static long budget(long available) {
        return available <= RESERVED_BYTES ? 0 : Math.min(MAX_BYTES, available - RESERVED_BYTES);
    }

    static boolean acceptsChunk(long size, long loaded, long total, int encodedLength) {
        if (!validSize(total) || size < 0 || loaded <= size || loaded > total || loaded - size > CHUNK_BYTES) {
            return false;
        }
        return encodedLength == ((loaded - size + 2L) / 3L) * 4L;
    }
}
