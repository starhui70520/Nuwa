package com.rankchord.nuwa.nativeapp.service

import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive

/** Serialize only track start/stop. The worker owns the blocking writes and final release. */
internal class SpeechPlayback<T : Any>(private val stopTrack: (T) -> Unit) {
    private var active: T? = null

    @Synchronized
    fun start(owner: Job, track: T, play: (T) -> Unit) {
        // Stop may have won while the worker was constructing this track.
        owner.ensureActive()
        active = track
        play(track)
    }

    @Synchronized
    fun stop() {
        val track = active ?: return
        active = null
        runCatching { stopTrack(track) }
    }

    @Synchronized
    fun finish(track: T) {
        if (active === track) stop()
    }
}
