package com.rankchord.nuwa.nativeapp.viewmodel

/** Stop and new turns advance the generation on the UI thread. A worker cannot race the clear
 * with a check-then-set, including when both the initial and cleared StateFlow values are null.
 * Do only the state assignment in [publish], never parsing or I/O. */
internal class TurnGeneration {
    @Volatile private var value = 0L

    fun get(): Long = value

    @Synchronized fun advance(): Long = ++value

    @Synchronized fun publish(expected: Long, assign: () -> Unit) {
        if (value == expected) assign()
    }
}
