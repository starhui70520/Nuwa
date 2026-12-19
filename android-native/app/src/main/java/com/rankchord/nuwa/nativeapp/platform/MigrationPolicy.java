package com.rankchord.nuwa.nativeapp.platform;

import java.net.URI;
import java.util.Locale;

/**
 * 模块职责：DeepSeek 历史一键迁移全链路（WebView 主框架导航、顶层下载认领、Blob 分片长度校验、HTTP 重定向源站校验及磁盘剩余空间预算）的纯安全策略类。
 * 调用链与依赖：被 {@link MigrationWebViewActivity}、{@link MigrationPageScripts}、{@link MigrationTransfer} 与 {@link PendingMigrationStore} 共同调用，无任何 Android UI 或磁盘副作用。
 * 核心约束：
 * 1. 仅信任标准端口（默认或 443）、无 userinfo 的 {@code https://deepseek.com} 及其子域作为服务与 HTTP 下载重定向目标；页面与 {@code blob:} 源站必须精确匹配 {@code https://chat.deepseek.com}。
 * 2. 合法 ZIP 体积下限 22 字节（空 ZIP EOCD 最小长度），硬上限 8 GiB（{@code MAX_BYTES}），且强制为系统预留至少 128 MiB（{@code RESERVED_BYTES}）可用闪存空间，防止大导出包写满磁盘导致系统/数据库损坏。
 */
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

    /** 校验 URL 是否属于合法的 HTTPS {@code deepseek.com} 或其子域官方服务域名。 */
    static boolean serviceUrl(String value) {
        String host = httpsHost(value);
        return host.equals("deepseek.com") || host.endsWith(".deepseek.com");
    }

    /** 校验 URL 是否属于华为云 OBS 对象存储合法 HTTPS 子域（{@code *.myhuaweicloud.com}，默认或 443 端口且无 userinfo）。 */
    static boolean obsStorageUrl(String value) {
        String host = httpsHost(value);
        return host.endsWith(".myhuaweicloud.com") && host.length() > ".myhuaweicloud.com".length();
    }

    /** 校验 URL 是否属于导出包下载及重定向允许的官方服务或华为云 OBS 对象存储源站。 */
    static boolean downloadUrl(String value) {
        return serviceUrl(value) || obsStorageUrl(value);
    }

    /** 校验 URL 是否属于 {@code https://chat.deepseek.com} 聊天主站页面。 */
    static boolean chatPage(String value) {
        return httpsHost(value).equals("chat.deepseek.com");
    }

    /** 校验 URL 是否为由 {@code https://chat.deepseek.com} 创建的同源 {@code blob:} URL。 */
    static boolean permitsBlob(String value) {
        return value != null && value.startsWith("blob:") && chatPage(value.substring(5));
    }

    /** 综合判定是否允许启动导出包接收：要求当前页为聊天主站、顶层文档已认领该链接、下载源合法（含华为云 OBS 签名链接）且声明长度在允许区间内。 */
    static boolean permitsDownload(String page, boolean mainDocumentConfirmed, String url, long length) {
        return mainDocumentConfirmed && chatPage(page) && (permitsBlob(url) || downloadUrl(url))
            && (length == -1 || length == 0 || validSize(length));
    }

    static boolean validSize(long length) {
        return length >= 22 && length <= MAX_BYTES;
    }

    /** 根据当前分区可用字节数扣除 128 MiB 安全保留区后，计算本次迁移允许写入的最大字节预算。 */
    static long budget(long available) {
        return available <= RESERVED_BYTES ? 0 : Math.min(MAX_BYTES, available - RESERVED_BYTES);
    }

    /** 精确校验单块 Blob 分片的进度单调性、512 KiB 块上限及对应 Base64 编码字符长度匹配性。 */
    static boolean acceptsChunk(long size, long loaded, long total, int encodedLength) {
        if (!validSize(total) || size < 0 || loaded <= size || loaded > total || loaded - size > CHUNK_BYTES) {
            return false;
        }
        return encodedLength == ((loaded - size + 2L) / 3L) * 4L;
    }
}
