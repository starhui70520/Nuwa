package com.rankchord.nuwa.nativeapp.viewmodel

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/** Main-thread mailbox. A busy reader defers work, with no polling and no lost wakeup. */
internal class MediaCleanupQueue(
    private val scope: CoroutineScope,
    private val ready: () -> Boolean,
    private val runBatch: suspend (Batch) -> Boolean,
    private val onFailure: (Exception) -> Unit,
) {
    data class Batch(val cold: Boolean, val files: Set<String>, val portraits: Set<String>)

    private var cold = true
    private var requested = true
    private var running = false
    private var signal = 0L
    private val files = mutableSetOf<String>()
    private val portraits = mutableSetOf<String>()

    fun request(discarded: Collection<String> = emptyList(), retired: Set<String> = emptySet()) {
        files.addAll(discarded)
        portraits.addAll(retired)
        requested = true
        resume()
    }

    /** Called when a reader, import, active turn or retry completes. No retry while still blocked. */
    fun resume() {
        signal++
        if (running || !requested || !ready()) return
        scope.launch {
            if (running) return@launch
            running = true
            try {
                while (requested && ready()) {
                    val seen = signal
                    val batch = Batch(cold, files.toSet(), portraits.toSet())
                    files.clear()
                    portraits.clear()
                    requested = false
                    val succeeded = try {
                        runBatch(batch)
                    } catch (cancel: CancellationException) {
                        throw cancel
                    } catch (failure: Exception) {
                        onFailure(failure)
                        false
                    }
                    if (succeeded) cold = false
                    else {
                        requested = true
                        files.addAll(batch.files)
                        portraits.addAll(batch.portraits)
                        if (seen == signal) break
                    }
                }
            } finally {
                running = false
            }
        }
    }
}
