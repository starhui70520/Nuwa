package com.rankchord.nuwa.nativeapp.platform;

import java.util.function.BooleanSupplier;

/**
 * 模块职责：单个前台服务实例（{@link StreamKeepAliveService}）的前台提权、唤醒锁续期与停止释放状态机。
 * 调用链与依赖：由 {@link StreamKeepAliveService} 内部一对一持有。
 * 核心约束：所有状态转移均通过 {@code synchronized} 串行化；一旦系统在后台拒绝 {@code startForeground}（如 Android 12+ 抛出 {@code ForegroundServiceStartNotAllowedException} 或配额耗尽），永久锁定 {@code failed = true} 拒绝在同实例上重复尝试或获取孤立 WakeLock。
 */
final class ForegroundSession {
    private boolean foreground;
    private boolean failed;

    /** 尝试将服务提权为前台服务；已成功则幂等返回 {@code true}，曾被系统拒绝或本次抛异常则置为失败态并返回 {@code false}。 */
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

    /** 仅当服务已成功处于前台且业务仍请求保活（{@code wanted} 为真）时执行唤醒锁续期动作。 */
    synchronized boolean renew(BooleanSupplier wanted, Runnable acquire) {
        if (!foreground || !wanted.getAsBoolean()) return false;
        acquire.run();
        return true;
    }

    /** 退出前台标记并原子触发唤醒锁释放回调。 */
    synchronized void stop(Runnable release) {
        foreground = false;
        release.run();
    }
}
