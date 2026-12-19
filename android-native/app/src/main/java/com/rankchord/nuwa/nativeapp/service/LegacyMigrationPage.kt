package com.rankchord.nuwa.nativeapp.service

import android.annotation.SuppressLint
import android.content.Context
import android.net.Uri
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebMessage
import android.webkit.WebMessagePort
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import java.io.ByteArrayInputStream
import java.util.UUID

/**
 * 模块职责：运行于主线程的零网络离屏隔离 `WebView` 宿主与 `WebMessageChannel` 安全双向通信桥。
 * 调用链与依赖：由 [LegacyWebViewMigrator] 在 `Dispatchers.Main.immediate` 上调用 [start]、[acknowledge] 与 [stop]；加载 [LegacyMigrationDocument] 并向 [LegacyMigrationChannel] 转发数据帧。
 * 核心约束与容错边界：
 * 1. 全方位网络与文件隔离：关闭 `allowFileAccess`、`allowContentAccess`、弹窗并开启 `blockNetworkLoads = true`；`shouldOverrideUrlLoading` 一律拦截，`shouldInterceptRequest` 对任何子资源请求直接返回 `403 Forbidden`，且严禁使用 `addJavascriptInterface` 向页面暴露任何 Java 反射对象。
 * 2. 精确源投递与渲染崩溃兜底：页面加载完成后校验 `url == target` 并以 `Uri.parse(origin)` 目标源限定移交 `WebMessagePort`；若 WebView 渲染进程被系统回收（`onRenderProcessGone`），立即通知通道失败退出而非无限挂起。
 */
internal class LegacyMigrationPage(
    private val context: Context,
    private val origin: String,
    private val messages: LegacyMigrationChannel,
) {
    private val target = LegacyMigrationDocument.target(origin)
    private val nonce = UUID.randomUUID().toString().replace("-", "")
    private var page: WebView? = null
    private var channel: WebMessagePort? = null

    /** 初始化离屏安全受限 `WebView`，注入同源迁移脚本并在加载完成后完成一次性 Nonce 端口握手。 */
    @SuppressLint("SetJavaScriptEnabled")
    fun start() {
        val view = WebView(context)
        page = view
        view.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            @Suppress("DEPRECATION")
            databaseEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            blockNetworkLoads = true
            javaScriptCanOpenWindowsAutomatically = false
        }
        view.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?) = true

            override fun shouldInterceptRequest(view: WebView?, request: WebResourceRequest?) =
                WebResourceResponse(
                    "text/plain", "UTF-8", 403, "Forbidden",
                    mapOf("Cache-Control" to "no-store"), ByteArrayInputStream(ByteArray(0)),
                )

            override fun onPageFinished(view: WebView?, url: String?) {
                if (view == null || view !== page || channel != null) return
                if (url != target || view.url != target) {
                    messages.fail("Unexpected legacy migration document")
                    return
                }
                try {
                    val ports = view.createWebMessageChannel()
                    channel = ports[0]
                    ports[0].setWebMessageCallback(object : WebMessagePort.WebMessageCallback() {
                        override fun onMessage(port: WebMessagePort, message: WebMessage) {
                            if (channel !== ports[0] || view !== page || view.url != target) return
                            messages.accept(message.data)
                        }
                    })
                    // Android delivers the transferred port only to the main frame at this exact origin.
                    view.postWebMessage(WebMessage(nonce, arrayOf(ports[1])), Uri.parse(origin))
                } catch (_: RuntimeException) {
                    messages.fail("Legacy migration channel unavailable")
                }
            }

            override fun onRenderProcessGone(view: WebView?, detail: RenderProcessGoneDetail?): Boolean {
                messages.fail("WebView render process terminated")
                return true
            }
        }
        view.loadDataWithBaseURL(target, LegacyMigrationDocument.html(origin, nonce), "text/html", "UTF-8", target)
    }

    /** 向页面端 `MessagePort` 发送单字节确认帧（`"1"` 继续或 `"0"` 中止当前附件分片）。 */
    fun acknowledge(ok: Boolean) {
        check(page?.url == target)
        checkNotNull(channel).postMessage(WebMessage(if (ok) "1" else "0"))
    }

    /** 关闭消息端口、停止加载并彻底销毁离屏 `WebView` 实例释放原生内存。 */
    fun stop() {
        val view = page
        val port = channel
        page = null
        channel = null
        runCatching { port?.close() }
        runCatching { view?.stopLoading() }
        runCatching { view?.destroy() }
    }
}
