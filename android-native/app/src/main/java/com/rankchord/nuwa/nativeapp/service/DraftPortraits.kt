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

    fun close() {
        if (!open) return
        open = false
        if (paths.isNotEmpty()) release(paths.toSet())
        paths.clear()
    }
}
