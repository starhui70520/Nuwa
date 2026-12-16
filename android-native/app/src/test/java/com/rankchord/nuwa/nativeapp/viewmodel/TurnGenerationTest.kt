package com.rankchord.nuwa.nativeapp.viewmodel

import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class TurnGenerationTest {
    @Test fun delayedFirstFrameCannotResurrectStoppedTurn() {
        val generation = TurnGeneration()
        val old = generation.advance()
        var live: String? = null
        val next = generation.advance()
        generation.publish(old) { live = "late" }
        assertNull(live)
        generation.publish(next) { live = "new" }
        generation.publish(old) { live = "late" }
        assertEquals("new", live)
    }

    @Test fun advancingAndClearingCannotOvertakeWorkerAlreadyPublishing() {
        val worker = Executors.newSingleThreadExecutor()
        try {
            val generation = TurnGeneration()
            val first = generation.advance()
            val writing = CountDownLatch(1)
            val stopping = CountDownLatch(1)
            var live: String? = null
            val work = worker.submit {
                generation.publish(first) {
                    writing.countDown()
                    assertTrue(stopping.await(5, TimeUnit.SECONDS))
                    live = "old"
                }
            }
            assertTrue(writing.await(5, TimeUnit.SECONDS))
            stopping.countDown()
            generation.advance()
            live = null
            work.get(5, TimeUnit.SECONDS)
            assertNull(live)
        } finally {
            worker.shutdownNow()
        }
    }
}
