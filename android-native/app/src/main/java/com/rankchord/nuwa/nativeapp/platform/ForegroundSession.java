package com.rankchord.nuwa.nativeapp.platform;

import java.util.function.BooleanSupplier;

/** Serializes successful promotion, wake-lock renewal and release for one service instance. */
final class ForegroundSession {
    private boolean foreground;
    private boolean failed;

    synchronized boolean promote(Runnable startForeground) {
        if (failed) return false;
        if (foreground) return true;
        try {
            startForeground.run();
            foreground = true;
            return true;
        } catch (RuntimeException denied) {
            // Android can deny a background start or revoke an exhausted service quota.
            failed = true;
            return false;
        }
    }

    synchronized boolean renew(BooleanSupplier wanted, Runnable acquire) {
        if (!foreground || !wanted.getAsBoolean()) return false;
        acquire.run();
        return true;
    }

    synchronized void stop(Runnable release) {
        foreground = false;
        release.run();
    }
}
