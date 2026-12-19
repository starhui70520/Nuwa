package com.rankchord.nuwa.nativeapp.platform;

import org.junit.Test;
import java.util.concurrent.atomic.AtomicInteger;
import static org.junit.Assert.*;

/**
 * 前台保活会话（`ForegroundSession`）状态机与唤醒锁生命周期单元测试。
 *
 * - 模块职责：验证 `ForegroundSession` 在前台服务提权（`promote`）、续期唤醒锁（`renew`）与停止释放（`stop`）
 *   之间的状态转换与幂等性。
 * - 调用链与依赖：作为 `StreamKeepAliveService` 的纯 JVM 状态协调核心，隔离 Android `Service.startForeground`
 *   及 `PowerManager.WakeLock` 系统调用以便在单元测试中验证异常分支。
 * - 核心约束：
 *   1. 若首次 `promote` 遭遇系统拒绝（如 Android 12+ 后台抛出 `SecurityException`），会话进入拒绝态，后续 `onStartCommand` 不得重试提权或获取 `WakeLock`。
 *   2. 仅当已成功处于前台态且当前确实存在活跃保活需求（`demand == true`）时才允许获取/续期 `WakeLock`；`stop` 后立即释放并允许下一轮全新 `promote`。
 */
public class ForegroundSessionTest {
    /**
     * 验证前台服务提权被系统拒绝（抛出 `SecurityException`）后不会获取唤醒锁，且在被拒绝周期内重复 `promote` 不会重复触发系统异常。
     */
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

    /**
     * 验证重复 `promote` 具备幂等性，`renew` 严格要求当前活跃需求为真，`stop` 立即释放唤醒锁并重置会话以支持后续重新提权。
     */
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
