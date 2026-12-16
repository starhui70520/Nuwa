package com.rankchord.nuwa.nativeapp.service

/**
 * Owned by one editor, called only on the UI thread. Until durable acknowledgement,
 * a draft still belongs to the editor. A disposed editor may finish ownership transfer,
 * but must never navigate a replacement sheet.
 */
internal class StudioSubmission(private val busy: (Boolean) -> Unit) {
    private var active = true
    private var pending: Any? = null

    fun submit(
        write: ((Boolean) -> Unit) -> Unit,
        settle: (Boolean) -> Unit = {},
        committed: () -> Unit = {},
    ) {
        if (!active || pending != null) return
        val ticket = Any()
        pending = ticket
        busy(true)
        fun complete(saved: Boolean) {
            if (pending !== ticket) return
            pending = null
            settle(saved)
            if (!active) return
            busy(false)
            if (saved) committed()
        }
        try {
            write(::complete)
        } catch (failure: Exception) {
            complete(false)
            throw failure
        }
    }

    fun close() { active = false }
}
