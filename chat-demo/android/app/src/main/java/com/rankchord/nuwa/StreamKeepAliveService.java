package com.rankchord.nuwa;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.Build;
import android.os.IBinder;
import android.os.PowerManager;
import androidx.core.content.ContextCompat;

/**
 * 模块职责：Android 前台流式保活服务（Foreground Service + Partial WakeLock），
 * 在 AI 流式回复或上下文压缩进行期间维持进程前台优先级与短时 CPU 唤醒锁，防止切后台或锁屏后 WebView 与网络连接被系统冻结断流。
 * 调用链与依赖：上游由 {@link DeepSeekMigrationPlugin#setStreamKeepAlive} 及 {@link DeepSeekMigrationPlugin#handleOnResume}/
 * {@link DeepSeekMigrationPlugin#handleOnDestroy} 启停；下游依赖系统 NotificationManager 与 PowerManager，点击通知跳回 {@link MainActivity}。
 * 核心约束：
 * 1. WakeLock 设为非引用计数（setReferenceCounted(false)）并强制设置 10 分钟硬超时（MAX_WAKELOCK_MS），杜绝异常路径永久耗电；
 * 2. Android 10+ 声明 FOREGROUND_SERVICE_TYPE_DATA_SYNC 类型，Android 12+ 后台启动受限时静默捕获异常降级；
 * 3. 监听系统前台服务超时（onTimeout）与最近任务划掉（onTaskRemoved），确保第一时间释放唤醒锁并移除常驻通知。
 */
public class StreamKeepAliveService extends Service {
    private static final String CHANNEL_ID = "nuwa_stream_keepalive";
    private static final String CHANNEL_NAME = "AI 后台生成保活";
    private static final int NOTIFICATION_ID = 4103;
    private static final long MAX_WAKELOCK_MS = 10L * 60L * 1000L;

    private static volatile boolean desiredActive = false;
    private static volatile StreamKeepAliveService activeInstance = null;

    private final Object wakeLockGuard = new Object();
    private PowerManager.WakeLock wakeLock;
    private volatile boolean stopping = false;

    /** 请求启动保活前台服务或续期现有实例的 CPU 唤醒锁。 */
    public static void start(Context context) {
        if (context == null) {
            return;
        }
        desiredActive = true;
        StreamKeepAliveService instance = activeInstance;
        if (instance != null && !instance.stopping) {
            instance.acquireWakeLock();
            return;
        }
        Context app = context.getApplicationContext();
        Intent intent = new Intent(app, StreamKeepAliveService.class);
        try {
            ContextCompat.startForegroundService(app, intent);
        } catch (Throwable ignored) {
            // Android 12+ 若在后台状态下被调用可能抛出 ForegroundServiceStartNotAllowedException，静默降级。
        }
    }

    /** 请求停止保活前台服务并立即释放唤醒锁与常驻通知。 */
    public static void stop(Context context) {
        desiredActive = false;
        StreamKeepAliveService instance = activeInstance;
        if (instance != null) {
            instance.stopSelfSafely();
        }
    }

    @Override
    public void onCreate() {
        super.onCreate();
        activeInstance = this;
        stopping = false;
        ensureNotificationChannel();
        promoteToForeground();
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        activeInstance = this;
        stopping = false;
        promoteToForeground();
        if (!desiredActive) {
            stopSelfSafely();
            return START_NOT_STICKY;
        }
        acquireWakeLock();
        return START_NOT_STICKY;
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public void onTimeout(int startId) {
        desiredActive = false;
        stopSelfSafely();
    }

    @Override
    public void onTimeout(int startId, int fgsType) {
        desiredActive = false;
        stopSelfSafely();
    }

    @Override
    public void onTaskRemoved(Intent rootIntent) {
        desiredActive = false;
        stopSelfSafely();
        super.onTaskRemoved(rootIntent);
    }

    @Override
    public void onDestroy() {
        releaseWakeLock();
        if (activeInstance == this) {
            activeInstance = null;
        }
        super.onDestroy();
    }

    /** 幂等停止辅助方法：释放 WakeLock、移除前台通知并调用 stopSelf。 */
    private void stopSelfSafely() {
        stopping = true;
        releaseWakeLock();
        try {
            stopForeground(STOP_FOREGROUND_REMOVE);
        } catch (Throwable ignored) {
        }
        try {
            stopSelf();
        } catch (Throwable ignored) {
        }
    }

    /** 创建低打扰（静音、无震动、无角标）的流式保活通知渠道。 */
    private void ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return;
        }
        try {
            NotificationManager manager = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
            if (manager == null) {
                return;
            }
            NotificationChannel channel = new NotificationChannel(
                CHANNEL_ID,
                CHANNEL_NAME,
                NotificationManager.IMPORTANCE_LOW
            );
            channel.setDescription("切到后台时保持 AI 流式回复连接不断开");
            channel.setSound(null, null);
            channel.enableVibration(false);
            channel.enableLights(false);
            channel.setShowBadge(false);
            manager.createNotificationChannel(channel);
        } catch (Throwable ignored) {
        }
    }

    /** 构建保活常驻通知并将当前 Service 提升至前台服务状态。 */
    @SuppressWarnings("deprecation")
    private void promoteToForeground() {
        try {
            Intent launchIntent = new Intent(this, MainActivity.class);
            launchIntent.addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP | Intent.FLAG_ACTIVITY_CLEAR_TOP);
            PendingIntent contentIntent = PendingIntent.getActivity(
                this,
                NOTIFICATION_ID,
                launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE
            );

            Notification.Builder builder = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                ? new Notification.Builder(this, CHANNEL_ID)
                : new Notification.Builder(this).setPriority(Notification.PRIORITY_LOW);

            Notification notification = builder
                .setSmallIcon(R.drawable.ic_stat_nuwa)
                .setContentTitle("Nuwa 正在生成回复")
                .setContentText("切到后台期间保持连接不断开")
                .setContentIntent(contentIntent)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setCategory(Notification.CATEGORY_SERVICE)
                .build();

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
                );
            } else {
                startForeground(NOTIFICATION_ID, notification);
            }
        } catch (Throwable ignored) {
        }
    }

    /** 线程安全地申请带 10 分钟上限的 PARTIAL_WAKE_LOCK。 */
    private void acquireWakeLock() {
        synchronized (wakeLockGuard) {
            try {
                if (wakeLock == null) {
                    PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
                    if (pm == null) {
                        return;
                    }
                    wakeLock = pm.newWakeLock(
                        PowerManager.PARTIAL_WAKE_LOCK,
                        "com.rankchord.nuwa:StreamKeepAlive"
                    );
                    wakeLock.setReferenceCounted(false);
                }
                wakeLock.acquire(MAX_WAKELOCK_MS);
            } catch (Throwable ignored) {
            }
        }
    }

    /** 线程安全地释放当前持有的 PARTIAL_WAKE_LOCK。 */
    private void releaseWakeLock() {
        synchronized (wakeLockGuard) {
            if (wakeLock != null) {
                try {
                    if (wakeLock.isHeld()) {
                        wakeLock.release();
                    }
                } catch (Throwable ignored) {
                }
                wakeLock = null;
            }
        }
    }
}
