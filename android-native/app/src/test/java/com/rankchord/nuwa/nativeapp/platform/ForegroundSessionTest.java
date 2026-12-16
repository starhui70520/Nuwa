package com.rankchord.nuwa.nativeapp.platform;

import org.junit.Test;
import java.util.concurrent.atomic.AtomicInteger;
import static org.junit.Assert.*;

public class ForegroundSessionTest {
    @Test public void deniedForegroundStartDoesNotAcquireOrRetryOnStartCommand() {
        ForegroundSession session = new ForegroundSession();
        AtomicInteger attempts = new AtomicInteger();
        AtomicInteger locks = new AtomicInteger();
        assertFalse(session.renew(() -> true, locks::incrementAndGet));
        assertFalse(session.promote(() -> {
            attempts.incrementAndGet();
            throw new SecurityException("synthetic denial");
        }));
        session.stop(() -> locks.set(0));
        assertFalse(session.promote(attempts::incrementAndGet));
        assertFalse(session.renew(() -> true, locks::incrementAndGet));
        assertEquals(1, attempts.get());
        assertEquals(0, locks.get());
    }

    @Test public void renewRequiresCurrentDemandAndStopsReleasingImmediately() {
        ForegroundSession session = new ForegroundSession();
        AtomicInteger starts = new AtomicInteger();
        AtomicInteger locks = new AtomicInteger();
        assertTrue(session.promote(starts::incrementAndGet));
        assertTrue(session.promote(starts::incrementAndGet));
        assertEquals(1, starts.get());
        assertFalse(session.renew(() -> false, locks::incrementAndGet));
        assertTrue(session.renew(() -> true, locks::incrementAndGet));
        assertEquals(1, locks.get());
        session.stop(() -> locks.set(0));
        assertFalse(session.renew(() -> true, locks::incrementAndGet));
        assertEquals(0, locks.get());
        assertTrue(session.promote(starts::incrementAndGet));
        assertEquals(2, starts.get());
    }
}
