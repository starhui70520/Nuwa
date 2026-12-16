package com.rankchord.nuwa.nativeapp.service

/** Tracks only newly imported files. An existing card's portrait never enters this set. */
internal class DraftPortraits(private val release: (Set<String>) -> Unit) {
    private val paths = mutableSetOf<String>()
    private var open = true

    fun track(path: String?) {
        if (path.isNullOrBlank()) return
        if (open) paths.add(path) else release(setOf(path))
    }

    fun handOff(selected: String?) {
        if (selected != null) paths.remove(selected)
    }

    /** Transfer only a new portrait. Restore it on rollback, even after its sheet closes. */
    fun holdForCommit(selected: String?): (Boolean) -> Unit {
        if (selected == null || !paths.remove(selected)) return {}
        return { saved -> if (!saved) track(selected) }
    }

    fun close() {
        if (!open) return
        open = false
        if (paths.isNotEmpty()) release(paths.toSet())
        paths.clear()
    }
}
