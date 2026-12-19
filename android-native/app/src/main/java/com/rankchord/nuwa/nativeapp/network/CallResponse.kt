package com.rankchord.nuwa.nativeapp.network

import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Response

/**
 * 模块职责：OkHttp 同步 `Call.execute()` 与 Kotlin 协程结构化取消桥接扩展。
 * 调用链与依赖：被 [AiStreamClient] 的密钥校验、文件上传、文件删除及余额查询等短请求在 `Dispatchers.IO` 上调用。
 * 核心约束：必须将 `Call.cancel()` 注册到协程取消回调并在整个响应体消费闭包 `use(read)` 期间保持有效，
 * 确保页面关闭或任务取消时能立即中断阻塞中的底层 Socket 读写并自动释放响应流。
 */
internal suspend fun <T> Call.consumeCancellable(read: (Response) -> T): T =
    suspendCancellableCoroutine { result ->
        result.invokeOnCancellation { this@consumeCancellable.cancel() }
        if (!result.isActive) return@suspendCancellableCoroutine
        result.resumeWith(runCatching { execute().use(read) })
    }
