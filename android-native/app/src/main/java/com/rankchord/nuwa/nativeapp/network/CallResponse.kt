package com.rankchord.nuwa.nativeapp.network

import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Response

/** Run on the caller's IO dispatcher. Keep cancellation attached through the body read. */
internal suspend fun <T> Call.consumeCancellable(read: (Response) -> T): T =
    suspendCancellableCoroutine { result ->
        result.invokeOnCancellation { this@consumeCancellable.cancel() }
        if (!result.isActive) return@suspendCancellableCoroutine
        result.resumeWith(runCatching { execute().use(read) })
    }
