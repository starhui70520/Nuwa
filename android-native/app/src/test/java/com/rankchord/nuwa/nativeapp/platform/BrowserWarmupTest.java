package com.rankchord.nuwa.nativeapp.platform;

import java.lang.reflect.Proxy;
import java.util.ArrayList;
import java.util.List;
import org.junit.Test;
import static org.junit.Assert.*;

public class BrowserWarmupTest {
    interface Listener {
        void onResult(int status);
        boolean onReady(boolean ready);
        void onSuccess();
        void onError();
    }

    @Test public void unconnectedOrRefusedHintsRemainPendingUntilConfirmed() {
        BrowserWarmup state = new BrowserWarmup();
        String first = "https://example.org/one";
        assertTrue(state.enqueue(first));
        assertFalse(state.enqueue(first));
        assertEquals(first, state.batch().get(0));
        state.disconnected();
        assertEquals(first, state.batch().get(0));
        state.accepted(first);
        assertTrue(state.batch().isEmpty());
        assertFalse(state.enqueue(first));
        state.disconnected();
        assertTrue(state.enqueue(first));
    }

    @Test public void retainsOnlyOneShortBatchWhileWaitingForTheBrowser() {
        BrowserWarmup state = new BrowserWarmup();
        for (int i = 0; i < 6; i++) state.enqueue("https://example.org/" + i);
        assertEquals(4, state.batch().size());
        assertEquals("https://example.org/2", state.batch().get(0));
    }

    @Test public void objectMethodsNeverChangeAuthenticationState() {
        List<Boolean> updates = new ArrayList<>();
        Listener listener = (Listener) Proxy.newProxyInstance(
            Listener.class.getClassLoader(), new Class<?>[] {Listener.class}, BrowserWarmup.authCallback(updates::add));
        assertTrue(listener.equals(listener));
        assertFalse(listener.equals(null));
        assertEquals(System.identityHashCode(listener), listener.hashCode());
        assertNotNull(listener.toString());
        assertTrue(updates.isEmpty());
        listener.onResult(0);
        listener.onResult(1);
        assertFalse(listener.onReady(true));
        listener.onError();
        listener.onSuccess();
        assertEquals(java.util.Arrays.asList(true, false, true, false, true), updates);
    }
}
