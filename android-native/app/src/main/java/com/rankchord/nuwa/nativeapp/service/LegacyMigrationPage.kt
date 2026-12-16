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

/** All WebView/port calls run on Main. The only recipient is our own top-level localhost document. */
internal class LegacyMigrationPage(
    private val context: Context,
    private val origin: String,
    private val messages: LegacyMigrationChannel,
) {
    private val target = LegacyMigrationDocument.target(origin)
    private val nonce = UUID.randomUUID().toString().replace("-", "")
    private var page: WebView? = null
    private var channel: WebMessagePort? = null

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

    fun acknowledge(ok: Boolean) {
        check(page?.url == target)
        checkNotNull(channel).postMessage(WebMessage(if (ok) "1" else "0"))
    }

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
