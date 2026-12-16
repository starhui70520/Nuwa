package com.rankchord.nuwa.nativeapp.viewmodel

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * The resumed Activity owns the wait. Once handed off, the ViewModel owns the
 * request, so pausing during rotation cannot cancel an in-flight account update.
 * Local migration, import and the history writer never wait for the request.
 */
internal class ForegroundSync(
    private val owner: CoroutineScope,
    private val runSync: suspend () -> Unit,
) {
    private val handoff = Mutex()
    private var running: Job? = null

    suspend fun afterStartup(catalog: Job?) {
        catalog?.join()
        handoff.withLock {
            running?.join()
            currentCoroutineContext().ensureActive()
            // Read the current account at launch, after any previous refresh.
            running = owner.launch { runSync() }
        }
    }
}
