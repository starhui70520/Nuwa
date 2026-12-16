package com.rankchord.nuwa.nativeapp.viewmodel

import kotlinx.coroutines.CancellationException

/** A failed UI refresh after commit must never invite a duplicate insertion. */
internal suspend fun <T> commitStudioEdit(
    transaction: suspend () -> T,
    publish: (T) -> Unit,
    failed: (Exception, committed: Boolean) -> Unit,
    complete: (Boolean) -> Unit,
) {
    var committed = false
    try {
        val result = transaction()
        committed = true
        publish(result)
    } catch (cancel: CancellationException) {
        throw cancel
    } catch (error: Exception) {
        failed(error, committed)
    } finally {
        complete(committed)
    }
}
