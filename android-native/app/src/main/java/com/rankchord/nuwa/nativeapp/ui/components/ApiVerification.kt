package com.rankchord.nuwa.nativeapp.ui.components

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** The form owns its in-flight check. Returning or editing invalidates that exact draft. */
internal class ApiVerification {
    private var task by mutableStateOf<Job?>(null)
    val busy get() = task != null
    var error by mutableStateOf<String?>(null)
        private set

    fun reset() {
        task?.cancel()
        task = null
        error = null
    }

    fun start(scope: CoroutineScope, verify: suspend () -> Unit) {
        reset()
        val pending = scope.launch(start = CoroutineStart.LAZY) {
            try {
                verify()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                if (task === coroutineContext[Job]) error = failure.message ?: "API Key 验证失败"
            } finally {
                if (task === coroutineContext[Job]) task = null
            }
        }
        task = pending
        pending.start()
    }
}
