package com.rankchord.nuwa.nativeapp.platform;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.Build;
import android.os.IBinder;
import android.os.PowerManager;
import androidx.core.app.ServiceCompat;
import androidx.core.content.ContextCompat;
import com.rankchord.nuwa.nativeapp.R;

/**
 * 在 AI 流式回复或上下文整理进行期间维持前台服务与短时 CPU 唤醒锁，
 * 防止切到后台或锁屏后系统冻结 WebView 进程与网络连接导致断流重试。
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
    private final ForegroundSession session = new ForegroundSession();

    public static void start(Context context) {
        if (context == null) {
            return;
        }
        desiredActive = true;
        StreamKeepAliveService instance = activeInstance;
        if (instance != null && instance.renewIfForeground()) {
            return;
        }
        Context app = context.getApplicationContext();
        Intent intent = new Intent(app, StreamKeepAliveService.class);
        try {
            ContextCompat.startForegroundService(app, intent);
        } catch (RuntimeException ignored) {
            if (activeInstance == null) desiredActive = false;
            // Android 12+ 若在后台状态下被调用可能抛出 ForegroundServiceStartNotAllowedException，静默降级。
        }
    }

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
        ensureNotificationChannel();
        if (!session.promote(this::promoteToForeground)) {
            desiredActive = false;
            stopSelfSafely();
            return;
        }
        activeInstance = this;
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (!desiredActive || !session.promote(this::promoteToForeground)) {
            stopSelfSafely();
            return START_NOT_STICKY;
        }
        activeInstance = this;
        if (!renewIfForeground()) stopSelfSafely();
        return START_NOT_STICKY;
    }

    private boolean renewIfForeground() {
        return session.renew(() -> desiredActive && activeInstance == this, this::acquireWakeLock);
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
        session.stop(this::releaseWakeLock);
        if (activeInstance == this) {
            activeInstance = null;
        }
        super.onDestroy();
    }

    private void stopSelfSafely() {
        session.stop(this::releaseWakeLock);
        if (activeInstance == this) activeInstance = null;
        try {
            stopForeground(STOP_FOREGROUND_REMOVE);
        } catch (Throwable ignored) {
        }
        try {
            stopSelf();
        } catch (Throwable ignored) {
        }
    }

    private void ensureNotificationChannel() {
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

    /** Resolve only our declared launcher. Never replay action, data, or extras from another intent. */
    static Intent notificationTarget(Context context) {
        String ownPackage = context.getPackageName();
        Intent entry = context.getPackageManager().getLaunchIntentForPackage(ownPackage);
        ComponentName component = entry == null ? null : entry.getComponent();
        if (component == null || !ownPackage.equals(component.getPackageName())) return null;
        return new Intent().setComponent(component)
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP | Intent.FLAG_ACTIVITY_CLEAR_TOP);
    }

    private void promoteToForeground() {
        Intent launchIntent = notificationTarget(this);
        PendingIntent contentIntent = launchIntent == null ? null : PendingIntent.getActivity(
            this,
            NOTIFICATION_ID,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE
        );

        Notification.Builder builder = new Notification.Builder(this, CHANNEL_ID);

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
            ServiceCompat.startForeground(
                this, NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            );
        } else {
            startForeground(NOTIFICATION_ID, notification);
        }
    }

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
