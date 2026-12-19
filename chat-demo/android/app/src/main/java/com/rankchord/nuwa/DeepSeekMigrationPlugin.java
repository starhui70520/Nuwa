package com.rankchord.nuwa;

import android.Manifest;
import android.content.ActivityNotFoundException;
import android.content.ComponentName;
import android.content.ContentResolver;
import android.content.ContentUris;
import android.content.ContentValues;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.media.AudioAttributes;
import android.media.AudioFocusRequest;
import android.media.AudioManager;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.provider.MediaStore;
import android.provider.Settings;
import android.speech.RecognitionListener;
import android.speech.SpeechRecognizer;
import android.speech.tts.TextToSpeech;
import android.speech.tts.UtteranceProgressListener;
import android.util.Base64;
import android.util.Size;
import androidx.core.content.ContextCompat;
import androidx.core.content.FileProvider;

import com.getcapacitor.JSArray;
import com.getcapacitor.JSObject;
import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;
import com.getcapacitor.annotation.Permission;
import com.getcapacitor.annotation.PermissionCallback;

import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.zip.Deflater;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;

/**
 * 模块职责：Nuwa Android 端核心 Capacitor 原生桥插件（JS 名称 "DeepSeekMigration"），
 * 统一承载历史导出迁移、DeepSeek 开放平台 PKCE 登录、OEM 多引擎语音识别（ASR）与分句朗读（TTS + 状态栏歌词）、
 * 应用内 APK 自更新、前台流式生成保活、原生沙盒会话保险库（SessionVault）、64KB 恒定内存流式 ZIP 导出、
 * 最近相册缩略图读取、外链 Custom Tabs 预热及 RankChord 白名单原生网络代理。
 * 调用链与依赖：上游由 {@link MainActivity#onCreate} 注册并响应 Web 端 `Capacitor.Plugins.DeepSeekMigration` 调用；
 * 下游协调 {@link MigrationWebViewActivity}、{@link PlatformAuthActivity}、{@link PendingMigrationExports}、
 * {@link SessionVault}、{@link StreamKeepAliveService}、{@link OemSpeechHelper}、{@link FlymeLyricsMediaHelper} 与 {@link InAppBrowserHelper}。
 * 核心约束：
 * 1. SpeechRecognizer 与 TextToSpeech 的创建、监听与销毁严格收敛于主线程 mainHandler，ASR 遇厂商私有权限拒绝自动拉黑并容灾切换下一候选引擎；
 * 2. 流式 ZIP 导出（exportZip*）全链路运行于单线程守护执行器 exportZipExecutor，以 64KB 缓冲直写临时分片再流式拷入 MediaStore，避免超大历史整包进内存触发 OOM；
 * 3. rankChordRequest 严格限制仅允许 HTTPS 协议且主机名精确匹配 account.rankchord.com 或 api.rankai.rankchord.com，禁止跟随重定向且设置响应体字节上限，防止沦为开放 SSRF 代理；
 * 4. 插件销毁（handleOnDestroy）时必须主动停止保活服务、清理未完成的流式 ZIP 临时文件、释放音频焦点并关闭 ASR/TTS 与通知控制器。
 */
@CapacitorPlugin(
    name = "DeepSeekMigration",
    permissions = {
        @Permission(alias = "microphone", strings = { Manifest.permission.RECORD_AUDIO }),
        @Permission(alias = "photos", strings = { Manifest.permission.READ_MEDIA_IMAGES }),
        @Permission(alias = "photosLegacy", strings = { Manifest.permission.READ_EXTERNAL_STORAGE })
    }
)
public class DeepSeekMigrationPlugin extends Plugin {
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private SpeechRecognizer speechRecognizer;
    private final StringBuilder speechCommitted = new StringBuilder();
    private String speechPartial = "";
    private String speechLocale = "zh-CN";
    private boolean speechActive = false;
    private PluginCall pendingStopCall;
    private Runnable stopTimeoutRunnable;
    private long lastRmsEmitMs = 0L;
    private final Set<String> blacklistedAsrKeys = new HashSet<>();
    private ComponentName activeAsrComponent = null;
    private String lastWorkingAsrPkg = null;
    private boolean speechSessionReady = false;
    private int consecutiveAsrErrors = 0;
    private TextToSpeech textToSpeech;
    private boolean ttsReady = false;
    private boolean ttsInitializing = false;
    private String activeTtsEnginePkg = null;
    private String activeUtteranceId;
    private final List<Runnable> pendingTtsActions = new ArrayList<>();
    private final List<Runnable> pendingTtsErrors = new ArrayList<>();
    private final Map<String, String> utteranceChunkTexts = new HashMap<>();
    private FlymeLyricsMediaHelper lyricsMediaHelper;
    private AudioManager audioManager;
    private AudioFocusRequest audioFocusRequest;
    private final AudioManager.OnAudioFocusChangeListener audioFocusListener = focusChange -> {
        if (focusChange == AudioManager.AUDIOFOCUS_LOSS) {
            mainHandler.post(this::handleMediaStopControl);
        }
    };
    private volatile boolean updateDownloading = false;
    private volatile boolean streamKeepAliveActive = false;

    /** 持有单次流式 ZIP 导出会话的输出流、64KB 缓冲压缩流及当前条目打开状态。 */
    private static final class StreamingZipSession {
        final String fileName;
        final String mode;
        final File partFile;
        final FileOutputStream fos;
        final ZipOutputStream zos;
        boolean entryOpen = false;
        boolean closed = false;

        StreamingZipSession(String fileName, String mode, File partFile) throws Exception {
            this.fileName = fileName;
            this.mode = mode;
            this.partFile = partFile;
            this.fos = new FileOutputStream(partFile);
            this.zos = new ZipOutputStream(new BufferedOutputStream(this.fos, 65536), StandardCharsets.UTF_8);
            this.zos.setLevel(Deflater.BEST_SPEED);
        }

        void closeQuietly(boolean deletePart) {
            if (!closed) {
                closed = true;
                try {
                    if (entryOpen) {
                        zos.closeEntry();
                        entryOpen = false;
                    }
                } catch (Exception ignored) {
                }
                try {
                    zos.close();
                } catch (Exception ignored) {
                    try {
                        fos.close();
                    } catch (Exception ignored2) {
                    }
                }
            }
            if (deletePart && partFile.exists()) {
                //noinspection ResultOfMethodCallIgnored
                partFile.delete();
            }
        }
    }

    private final ExecutorService exportZipExecutor = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "nuwa-export-zip");
        t.setDaemon(true);
        return t;
    });
    private final Map<String, StreamingZipSession> activeZipExports = new ConcurrentHashMap<>();
    /** 拉起内置 DeepSeek 历史导出辅助浏览器 {@link MigrationWebViewActivity}，支持清理旧会话或强制重新导出。 */
    @PluginMethod
    public void openExportBrowser(PluginCall call) {
        boolean clearSession = Boolean.TRUE.equals(call.getBoolean("clearSession", false));
        boolean forceReExport = Boolean.TRUE.equals(call.getBoolean("forceReExport", false));
        Intent intent = new Intent(getContext(), MigrationWebViewActivity.class);
        intent.putExtra(MigrationWebViewActivity.EXTRA_CLEAR_SESSION, clearSession);
        intent.putExtra(MigrationWebViewActivity.EXTRA_FORCE_RE_EXPORT, forceReExport);
        getActivity().startActivity(intent);
        call.resolve();
    }

    /** 查询待导入队列中最新就绪的导出 ZIP 元信息（支持排除已暂缓的损坏归档 ID），不会提前删除文件。 */
    @PluginMethod
    public void consumePendingExport(PluginCall call) {
        try {
            JSArray exclusions = call.getArray("excludeExportIds");
            Set<String> excluded = new HashSet<>();
            if (exclusions != null) {
                for (int i = 0; i < exclusions.length(); i++) {
                    excluded.add(exclusions.optString(i));
                }
            }
            File file = PendingMigrationExports.latest(getContext(), excluded);
            JSObject ret = new JSObject();
            ret.put("hasPending", file != null);
            if (file != null) {
                ret.put("exportId", file.getName());
                ret.put("filePath", file.getAbsolutePath());
                ret.put("fileName", PendingMigrationExports.displayName(getContext(), file));
            }
            call.resolve(ret);
        } catch (Exception error) {
            call.reject("PENDING_EXPORT_READ_FAILED");
        }
    }

    /** 在 Web 端完成 IndexedDB 事务提交后按 exportId + filePath 双重校验确认删除已导入的原生 ZIP 文件。 */
    @PluginMethod
    public void clearPendingExport(PluginCall call) {
        try {
            boolean cleared = PendingMigrationExports.clear(
                getContext(), call.getString("exportId"), call.getString("filePath")
            );
            JSObject ret = new JSObject();
            ret.put("cleared", cleared);
            ret.put("hasPending", PendingMigrationExports.latest(getContext()) != null);
            call.resolve(ret);
        } catch (Exception error) {
            call.reject("PENDING_EXPORT_CLEANUP_FAILED");
        }
    }

    /** 启动 DeepSeek 开放平台 PKCE 授权登录 Activity {@link PlatformAuthActivity}。 */
    @PluginMethod
    public void startPlatformAuth(PluginCall call) {
        Intent intent = new Intent(getContext(), PlatformAuthActivity.class);
        getActivity().startActivity(intent);
        call.resolve();
    }

    /** 一次性读取并清除原生层暂存的开放平台授权令牌与账号名称。 */
    @PluginMethod
    public void consumePendingPlatformAuth(PluginCall call) {
        SharedPreferences prefs = getContext().getSharedPreferences(
            PlatformAuthActivity.AUTH_PREFS,
            Context.MODE_PRIVATE
        );
        String token = prefs.getString(PlatformAuthActivity.KEY_PENDING_TOKEN, null);
        String label = prefs.getString(PlatformAuthActivity.KEY_PENDING_LABEL, null);

        JSObject ret = new JSObject();
        if (token == null || token.isEmpty()) {
            ret.put("hasPending", false);
            call.resolve(ret);
            return;
        }

        prefs.edit()
            .remove(PlatformAuthActivity.KEY_PENDING_TOKEN)
            .remove(PlatformAuthActivity.KEY_PENDING_LABEL)
            .apply();

        ret.put("hasPending", true);
        ret.put("token", token);
        ret.put("accountLabel", label != null ? label : "DeepSeek API 账号");
        call.resolve(ret);
    }

    /** 异步调用开放平台登出接口注销指定的 x-dsh-auth-token（尽力而为，不阻塞前端本地退出）。 */
    @PluginMethod
    public void logoutPlatformAuth(PluginCall call) {
        final String token = call.getString("token", "");
        if (token != null && !token.isEmpty()) {
            new Thread(() -> {
                HttpURLConnection conn = null;
                try {
                    URL url = new URL("https://platform.deepseek.com/auth-api/v0/users/logout");
                    conn = (HttpURLConnection) url.openConnection();
                    conn.setRequestMethod("POST");
                    conn.setInstanceFollowRedirects(false);
                    conn.setConnectTimeout(10000);
                    conn.setReadTimeout(10000);
                    PlatformAuthActivity.applyPlatformClientHeaders(conn);
                    conn.setRequestProperty("x-dsh-auth-token", token);
                    conn.getResponseCode();
                } catch (Exception ignored) {
                } finally {
                    if (conn != null) {
                        conn.disconnect();
                    }
                }
            }).start();
        }
        call.resolve();
    }

    /** 检查或动态申请 RECORD_AUDIO 麦克风运行时权限，返回 { granted: boolean }。 */
    @PluginMethod
    public void ensureMicrophonePermission(PluginCall call) {
        boolean granted = ContextCompat.checkSelfPermission(
            getContext(),
            Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED;
        if (granted) {
            JSObject ret = new JSObject();
            ret.put("granted", true);
            call.resolve(ret);
            return;
        }
        requestPermissionForAlias("microphone", call, "onMicrophonePermissionResult");
    }

    @PermissionCallback
    private void onMicrophonePermissionResult(PluginCall call) {
        if (call == null) {
            return;
        }
        boolean granted = ContextCompat.checkSelfPermission(
            getContext(),
            Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED;
        JSObject ret = new JSObject();
        ret.put("granted", granted);
        call.resolve(ret);
    }

    /** 启动原生连续语音识别：按 OEM 品牌排序候选引擎并支持静音断句自动续听与失败热切换。 */
    @PluginMethod
    public void startSpeechRecognition(PluginCall call) {
        final String locale = call.getString("locale", "zh-CN");
        mainHandler.post(() -> {
            if (ContextCompat.checkSelfPermission(getContext(), Manifest.permission.RECORD_AUDIO)
                != PackageManager.PERMISSION_GRANTED) {
                call.reject("PERMISSION_DENIED");
                return;
            }
            destroySpeechRecognizerInternal();
            speechCommitted.setLength(0);
            speechPartial = "";
            speechLocale = locale != null && !locale.isEmpty() ? locale : "zh-CN";
            speechActive = true;
            speechSessionReady = false;
            consecutiveAsrErrors = 0;
            pendingStopCall = null;

            List<ComponentName> candidates = OemSpeechHelper.getRankedAsrCandidates(
                getContext(),
                speechLocale,
                blacklistedAsrKeys
            );
            if (candidates.isEmpty() && !blacklistedAsrKeys.isEmpty()) {
                blacklistedAsrKeys.clear();
                candidates = OemSpeechHelper.getRankedAsrCandidates(
                    getContext(),
                    speechLocale,
                    blacklistedAsrKeys
                );
            }
            if (candidates.isEmpty()) {
                speechActive = false;
                call.reject("UNAVAILABLE");
                return;
            }
            startRecognizerWithCandidate(candidates.get(0), call);
        });
    }

    /** 使用指定候选 RecognitionService 组件初始化识别器并挂载音量 RMS、增量文本、断句续听及容灾切换监听。 */
    private void startRecognizerWithCandidate(final ComponentName candidate, final PluginCall initialCall) {
        if (!speechActive) {
            if (initialCall != null) {
                initialCall.resolve();
            }
            return;
        }
        destroySpeechRecognizerInternal();
        activeAsrComponent = candidate;
        speechSessionReady = false;
        final String candidateKey = candidate != null ? candidate.flattenToString() : "__default__";

        try {
            speechRecognizer = candidate != null
                ? SpeechRecognizer.createSpeechRecognizer(getContext(), candidate)
                : SpeechRecognizer.createSpeechRecognizer(getContext());
        } catch (Exception e) {
            blacklistedAsrKeys.add(candidateKey);
            tryNextAsrCandidate(initialCall, e);
            return;
        }

        if (speechRecognizer == null) {
            blacklistedAsrKeys.add(candidateKey);
            tryNextAsrCandidate(initialCall, null);
            return;
        }

        final OemSpeechHelper.Brand brand = OemSpeechHelper.detectBrand();
        speechRecognizer.setRecognitionListener(new RecognitionListener() {
            @Override
            public void onReadyForSpeech(Bundle params) {
                speechSessionReady = true;
                consecutiveAsrErrors = 0;
                if (candidate != null) {
                    lastWorkingAsrPkg = candidate.getPackageName();
                }
            }

            @Override
            public void onBeginningOfSpeech() {
                speechSessionReady = true;
                consecutiveAsrErrors = 0;
            }

            @Override
            public void onRmsChanged(float rmsdB) {
                long now = System.currentTimeMillis();
                if (now - lastRmsEmitMs < 40L) {
                    return;
                }
                lastRmsEmitMs = now;
                float level = Math.max(0f, Math.min(1f, (rmsdB + 2f) / 12f));
                emitWebEvent("window.dispatchEvent(new CustomEvent('dsapp:speech-rms',{detail:" + level + "}))");
            }

            @Override
            public void onBufferReceived(byte[] buffer) {
            }

            @Override
            public void onEndOfSpeech() {
            }

            @Override
            public void onError(int error) {
                if (pendingStopCall != null) {
                    finishPendingStop();
                    return;
                }
                if (!speechActive) {
                    return;
                }
                boolean hasMicPerm = ContextCompat.checkSelfPermission(
                    getContext(),
                    Manifest.permission.RECORD_AUDIO
                ) == PackageManager.PERMISSION_GRANTED;
                if (error == SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS && !hasMicPerm) {
                    speechActive = false;
                    destroySpeechRecognizerInternal();
                    emitWebEvent("window.dispatchEvent(new CustomEvent('dsapp:speech-error',{detail:'PERMISSION_DENIED'}))");
                    return;
                }
                // OEM private-permission or unready client error: failover to next ranked engine.
                if (!speechSessionReady
                    && (error == SpeechRecognizer.ERROR_CLIENT
                        || error == SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS
                        || error == SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED
                        || error == 11 /* ERROR_SERVER_DISCONNECTED */)) {
                    blacklistedAsrKeys.add(candidateKey);
                    tryNextAsrCandidate(null, null);
                    return;
                }
                if (error == SpeechRecognizer.ERROR_NO_MATCH || error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT) {
                    scheduleAsrRestart(120L, brand);
                    return;
                }
                consecutiveAsrErrors++;
                if (consecutiveAsrErrors >= 4 && getCombinedSpeechText().isEmpty()) {
                    speechActive = false;
                    destroySpeechRecognizerInternal();
                    emitWebEvent("window.dispatchEvent(new CustomEvent('dsapp:speech-error',{detail:'UNAVAILABLE'}))");
                    return;
                }
                if (error == SpeechRecognizer.ERROR_CLIENT && getCombinedSpeechText().isEmpty()) {
                    blacklistedAsrKeys.add(candidateKey);
                    tryNextAsrCandidate(null, null);
                    return;
                }
                scheduleAsrRestart(160L, brand);
            }

            @Override
            public void onResults(Bundle results) {
                speechSessionReady = true;
                consecutiveAsrErrors = 0;
                if (candidate != null) {
                    lastWorkingAsrPkg = candidate.getPackageName();
                }
                ArrayList<String> matches = results != null
                    ? results.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    : null;
                if (matches != null && !matches.isEmpty()) {
                    String text = matches.get(0);
                    if (text != null && !text.isEmpty()) {
                        speechCommitted.append(text);
                    }
                }
                speechPartial = "";
                if (pendingStopCall != null) {
                    finishPendingStop();
                } else if (speechActive) {
                    scheduleAsrRestart(60L, brand);
                }
            }

            @Override
            public void onPartialResults(Bundle partialResults) {
                speechSessionReady = true;
                ArrayList<String> matches = partialResults != null
                    ? partialResults.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    : null;
                if (matches != null && !matches.isEmpty()) {
                    String text = matches.get(0);
                    if (text != null && !text.isEmpty()) {
                        speechPartial = text;
                    }
                }
            }

            @Override
            public void onEvent(int eventType, Bundle params) {
            }
        });

        try {
            speechRecognizer.startListening(OemSpeechHelper.buildRecognizerIntent(getContext(), speechLocale, brand));
            if (initialCall != null) {
                initialCall.resolve();
            }
        } catch (Exception e) {
            blacklistedAsrKeys.add(candidateKey);
            tryNextAsrCandidate(initialCall, e);
        }
    }

    /** 当前语音识别引擎不可用或拒绝连接时，切换至黑名单之外的下一个最高分候选引擎；全部耗尽时回报 UNAVAILABLE。 */
    private void tryNextAsrCandidate(final PluginCall initialCall, final Exception lastError) {
        destroySpeechRecognizerInternal();
        if (!speechActive) {
            if (initialCall != null) {
                initialCall.resolve();
            }
            return;
        }
        List<ComponentName> next = OemSpeechHelper.getRankedAsrCandidates(
            getContext(),
            speechLocale,
            blacklistedAsrKeys
        );
        if (!next.isEmpty()) {
            startRecognizerWithCandidate(next.get(0), initialCall);
            return;
        }
        speechActive = false;
        if (initialCall != null) {
            if (lastError != null) {
                initialCall.reject("UNAVAILABLE", lastError);
            } else {
                initialCall.reject("UNAVAILABLE");
            }
        } else {
            emitWebEvent("window.dispatchEvent(new CustomEvent('dsapp:speech-error',{detail:'UNAVAILABLE'}))");
        }
    }

    private void scheduleAsrRestart(long delayMs, final OemSpeechHelper.Brand brand) {
        mainHandler.postDelayed(() -> {
            if (speechActive && speechRecognizer != null) {
                try {
                    speechRecognizer.startListening(
                        OemSpeechHelper.buildRecognizerIntent(getContext(), speechLocale, brand)
                    );
                } catch (Exception ignored) {
                }
            }
        }, delayMs);
    }

    /** 停止语音识别并等待最终识别片段回调（最长 900ms 超时兜底），返回拼接后的完整文本。 */
    @PluginMethod
    public void stopSpeechRecognition(PluginCall call) {
        mainHandler.post(() -> {
            speechActive = false;
            if (speechRecognizer == null) {
                JSObject ret = new JSObject();
                ret.put("text", getCombinedSpeechText());
                speechCommitted.setLength(0);
                speechPartial = "";
                call.resolve(ret);
                return;
            }
            if (pendingStopCall != null) {
                JSObject prev = new JSObject();
                prev.put("text", "");
                pendingStopCall.resolve(prev);
            }
            pendingStopCall = call;
            try {
                speechRecognizer.stopListening();
            } catch (Exception ignored) {
                finishPendingStop();
                return;
            }
            stopTimeoutRunnable = this::finishPendingStop;
            mainHandler.postDelayed(stopTimeoutRunnable, 900L);
        });
    }

    /** 立即取消正在进行的语音识别会话并丢弃全部已累积文本。 */
    @PluginMethod
    public void cancelSpeechRecognition(PluginCall call) {
        mainHandler.post(() -> {
            speechActive = false;
            if (stopTimeoutRunnable != null) {
                mainHandler.removeCallbacks(stopTimeoutRunnable);
                stopTimeoutRunnable = null;
            }
            if (pendingStopCall != null) {
                JSObject empty = new JSObject();
                empty.put("text", "");
                pendingStopCall.resolve(empty);
                pendingStopCall = null;
            }
            speechCommitted.setLength(0);
            speechPartial = "";
            destroySpeechRecognizerInternal();
            call.resolve();
        });
    }

    /** 宿主恢复前台时：若流式保活标志仍处于激活态，重新确保前台保活服务与屏幕常亮策略生效。 */
    @Override
    protected void handleOnResume() {
        super.handleOnResume();
        if (streamKeepAliveActive) {
            mainHandler.post(() -> {
                if (!streamKeepAliveActive) {
                    return;
                }
                try {
                    StreamKeepAliveService.start(getContext());
                    if (getActivity() instanceof MainActivity) {
                        ((MainActivity) getActivity()).setStreamKeepAliveUi(true);
                    }
                } catch (Throwable ignored) {
                }
            });
        }
    }

    /** 插件销毁生命周期：关闭流式保活服务、清理未完成 ZIP 会话、销毁 ASR/TTS 实例并释放音频焦点与媒体通知。 */
    @Override
    protected void handleOnDestroy() {
        streamKeepAliveActive = false;
        StreamKeepAliveService.stop(getContext());
        exportZipExecutor.execute(() -> {
            for (StreamingZipSession session : activeZipExports.values()) {
                session.closeQuietly(true);
            }
            activeZipExports.clear();
        });
        exportZipExecutor.shutdown();
        mainHandler.post(() -> {
            speechActive = false;
            pendingStopCall = null;
            destroySpeechRecognizerInternal();
            activeUtteranceId = null;
            utteranceChunkTexts.clear();
            pendingTtsActions.clear();
            pendingTtsErrors.clear();
            abandonTtsAudioFocus();
            if (lyricsMediaHelper != null) {
                lyricsMediaHelper.destroy();
                lyricsMediaHelper = null;
            }
            if (textToSpeech != null) {
                try {
                    textToSpeech.stop();
                    textToSpeech.shutdown();
                } catch (Exception ignored) {
                }
                textToSpeech = null;
            }
            activeTtsEnginePkg = null;
            ttsReady = false;
            ttsInitializing = false;
        });
        super.handleOnDestroy();
    }

    private String getCombinedSpeechText() {
        String partial = speechPartial != null ? speechPartial : "";
        return (speechCommitted.toString() + partial).trim();
    }

    private void finishPendingStop() {
        if (stopTimeoutRunnable != null) {
            mainHandler.removeCallbacks(stopTimeoutRunnable);
            stopTimeoutRunnable = null;
        }
        PluginCall stopCall = pendingStopCall;
        pendingStopCall = null;
        String text = getCombinedSpeechText();
        speechCommitted.setLength(0);
        speechPartial = "";
        speechActive = false;
        destroySpeechRecognizerInternal();
        if (stopCall != null) {
            JSObject ret = new JSObject();
            ret.put("text", text);
            stopCall.resolve(ret);
        }
    }

    private void destroySpeechRecognizerInternal() {
        if (stopTimeoutRunnable != null) {
            mainHandler.removeCallbacks(stopTimeoutRunnable);
            stopTimeoutRunnable = null;
        }
        if (speechRecognizer != null) {
            try {
                speechRecognizer.destroy();
            } catch (Exception ignored) {
            }
            speechRecognizer = null;
        }
    }

    /** 读取当前 Android 安装包的版本号（versionName 与 versionCode）。 */
    @PluginMethod
    public void getAppVersion(PluginCall call) {
        try {
            PackageInfo info = getContext().getPackageManager().getPackageInfo(
                getContext().getPackageName(),
                0
            );
            long versionCode = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
                ? info.getLongVersionCode()
                : info.versionCode;
            JSObject ret = new JSObject();
            ret.put("versionName", info.versionName != null ? info.versionName : "0.1.1");
            ret.put("versionCode", versionCode);
            call.resolve(ret);
        } catch (Exception e) {
            call.reject("Failed to read app version", e);
        }
    }

    /** 下载应用更新 APK（支持最多 6 跳重定向与进度事件推送）并通过 FileProvider 调起系统安装器；缺少未知来源安装权限时引导跳转系统设置。 */
    @PluginMethod
    public void downloadAndInstallApk(PluginCall call) {
        String downloadUrl = call.getString("url");
        if (downloadUrl == null || (!downloadUrl.startsWith("https://") && !downloadUrl.startsWith("http://"))) {
            call.reject("Invalid APK URL");
            return;
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
            && !getContext().getPackageManager().canRequestPackageInstalls()) {
            Intent permIntent = new Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:" + getContext().getPackageName())
            );
            permIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            getContext().startActivity(permIntent);
            JSObject ret = new JSObject();
            ret.put("started", false);
            ret.put("needsInstallPermission", true);
            call.resolve(ret);
            return;
        }

        if (updateDownloading) {
            call.reject("Update download already in progress");
            return;
        }

        updateDownloading = true;
        new Thread(() -> {
            HttpURLConnection conn = null;
            try {
                String currentUrl = downloadUrl;
                for (int hop = 0; hop < 6; hop++) {
                    URL url = new URL(currentUrl);
                    conn = (HttpURLConnection) url.openConnection();
                    conn.setInstanceFollowRedirects(false);
                    conn.setConnectTimeout(15000);
                    conn.setReadTimeout(30000);
                    conn.setRequestProperty("User-Agent", "Nuwa-Android-Updater");
                    int code = conn.getResponseCode();
                    if (code == HttpURLConnection.HTTP_MOVED_PERM
                        || code == HttpURLConnection.HTTP_MOVED_TEMP
                        || code == HttpURLConnection.HTTP_SEE_OTHER
                        || code == 307
                        || code == 308) {
                        String location = conn.getHeaderField("Location");
                        conn.disconnect();
                        conn = null;
                        if (location == null || location.isEmpty()) {
                            throw new IllegalStateException("Redirect without Location header");
                        }
                        currentUrl = new URL(url, location).toString();
                        continue;
                    }
                    break;
                }

                if (conn == null || conn.getResponseCode() < 200 || conn.getResponseCode() >= 300) {
                    int status = conn != null ? conn.getResponseCode() : -1;
                    throw new IllegalStateException("HTTP " + status);
                }

                long totalBytes = conn.getContentLengthLong();
                File updateDir = new File(getContext().getCacheDir(), "updates");
                if (!updateDir.exists()) {
                    //noinspection ResultOfMethodCallIgnored
                    updateDir.mkdirs();
                }
                File partFile = new File(updateDir, "nuwa-update.apk.part");
                File targetFile = new File(updateDir, "nuwa-update.apk");
                if (partFile.exists()) {
                    //noinspection ResultOfMethodCallIgnored
                    partFile.delete();
                }

                long downloaded = 0L;
                try (InputStream in = conn.getInputStream();
                     FileOutputStream out = new FileOutputStream(partFile)) {
                    byte[] buffer = new byte[16384];
                    int lastPercent = -1;
                    long lastEmitMs = 0L;
                    int read;
                    while ((read = in.read(buffer)) != -1) {
                        out.write(buffer, 0, read);
                        downloaded += read;
                        if (totalBytes > 0) {
                            int pct = (int) Math.min(100L, (downloaded * 100L) / totalBytes);
                            long now = System.currentTimeMillis();
                            if (pct != lastPercent && (now - lastEmitMs >= 120 || pct == 100)) {
                                lastPercent = pct;
                                lastEmitMs = now;
                                emitWebEvent(
                                    "window.dispatchEvent(new CustomEvent('dsapp:update-progress',{detail:{progress:"
                                        + pct
                                        + "}}));"
                                );
                            }
                        }
                    }
                    out.flush();
                }

                if (totalBytes > 0 && downloaded != totalBytes) {
                    //noinspection ResultOfMethodCallIgnored
                    partFile.delete();
                    throw new java.io.IOException(
                        "Incomplete APK download (" + downloaded + "/" + totalBytes + " bytes)"
                    );
                }

                if (targetFile.exists()) {
                    //noinspection ResultOfMethodCallIgnored
                    targetFile.delete();
                }
                if (!partFile.renameTo(targetFile)) {
                    throw new IllegalStateException("Failed to finalize APK file");
                }

                emitWebEvent("window.dispatchEvent(new CustomEvent('dsapp:update-progress',{detail:{progress:100}}));");

                Uri apkUri = FileProvider.getUriForFile(
                    getContext(),
                    getContext().getPackageName() + ".fileprovider",
                    targetFile
                );
                Intent installIntent = new Intent(Intent.ACTION_VIEW);
                installIntent.setDataAndType(apkUri, "application/vnd.android.package-archive");
                installIntent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);

                mainHandler.post(() -> {
                    getContext().startActivity(installIntent);
                    JSObject ret = new JSObject();
                    ret.put("started", true);
                    call.resolve(ret);
                });
            } catch (Exception e) {
                mainHandler.post(() -> call.reject("APK download failed: " + e.getMessage(), e));
            } finally {
                updateDownloading = false;
                if (conn != null) {
                    conn.disconnect();
                }
            }
        }).start();
    }

    /** 动态切换宿主状态栏与导航栏的深色/浅色外观。 */
    @PluginMethod
    public void setSystemBarsStyle(PluginCall call) {
        final boolean dark = Boolean.TRUE.equals(call.getBoolean("dark", false));
        mainHandler.post(() -> {
            if (getActivity() instanceof MainActivity) {
                ((MainActivity) getActivity()).applySystemBarsStyle(dark);
            }
            call.resolve();
        });
    }

    /** 开启或关闭 AI 流式回复期间的前台服务保活、短时唤醒锁与 WebView 渲染高优先级保护。 */
    @PluginMethod
    public void setStreamKeepAlive(PluginCall call) {
        final boolean active = Boolean.TRUE.equals(call.getBoolean("active", false));
        streamKeepAliveActive = active;
        mainHandler.post(() -> {
            try {
                if (active) {
                    StreamKeepAliveService.start(getContext());
                } else {
                    StreamKeepAliveService.stop(getContext());
                }
                if (getActivity() instanceof MainActivity) {
                    ((MainActivity) getActivity()).setStreamKeepAliveUi(active);
                }
            } catch (Throwable ignored) {
            }
            call.resolve();
        });
    }

    /** 将指定会话的最新 JSON 异步合并写入原生沙盒保险库 {@link SessionVault}。 */
    @PluginMethod
    public void vaultSaveSession(PluginCall call) {
        String id = call.getString("id", "");
        String json = call.getString("json", "");
        if (id != null && !id.trim().isEmpty() && json != null && !json.isEmpty()) {
            SessionVault.getInstance(getContext()).enqueueSave(id, json);
        }
        call.resolve();
    }

    /** 从原生沙盒保险库同步删除单个已移除会话的镜像文件，失败时明确 reject 供前端保留待清理标记。 */
    @PluginMethod
    public void vaultDeleteSession(PluginCall call) {
        final String id = call.getString("id", "");
        runVaultDelete(call, () -> SessionVault.getInstance(getContext()).deleteSync(id));
    }

    /** 清空原生沙盒保险库中的全部会话镜像文件。 */
    @PluginMethod
    public void vaultClearSessions(PluginCall call) {
        runVaultDelete(call, () -> SessionVault.getInstance(getContext()).clearSync());
    }

    private void runVaultDelete(PluginCall call, java.util.concurrent.Callable<Boolean> delete) {
        new Thread(() -> {
            try {
                if (Boolean.TRUE.equals(delete.call())) {
                    JSObject result = new JSObject();
                    result.put("deleted", true);
                    mainHandler.post(() -> call.resolve(result));
                    return;
                }
            } catch (Exception ignored) {
                // 明确回报失败，交给 Web 端保留删除标记并重试。
            }
            mainHandler.post(() -> call.reject("Vault cleanup failed"));
        }).start();
    }

    /** 列举原生沙盒保险库中当前存留的全部会话安全键 ID。 */
    @PluginMethod
    public void vaultListSessionIds(PluginCall call) {
        new Thread(() -> {
            JSArray ids = new JSArray();
            try {
                List<String> keys = SessionVault.getInstance(getContext()).listKeysSync();
                for (String key : keys) {
                    ids.put(key);
                }
            } catch (Throwable ignored) {
            }
            JSObject ret = new JSObject();
            ret.put("ids", ids);
            mainHandler.post(() -> call.resolve(ret));
        }).start();
    }

    /** 按会话 ID 从原生沙盒保险库读取 GZIP 解压后的会话 JSON 字符串（用于 IndexedDB 丢失后的冷启动恢复）。 */
    @PluginMethod
    public void vaultReadSession(PluginCall call) {
        final String id = call.getString("id", "");
        new Thread(() -> {
            String json = null;
            try {
                if (id != null && !id.trim().isEmpty()) {
                    json = SessionVault.getInstance(getContext()).readSync(id);
                }
            } catch (Throwable ignored) {
            }
            final String finalJson = json;
            JSObject ret = new JSObject();
            if (finalJson != null) {
                ret.put("json", finalJson);
            }
            mainHandler.post(() -> call.resolve(ret));
        }).start();
    }

    /** 查询当前设备品牌、ROM 标签、生效的 ASR/TTS 语音引擎名称以及内嵌浏览器模式信息。 */
    @PluginMethod
    public void getSpeechEngineInfo(PluginCall call) {
        OemSpeechHelper.Brand brand = OemSpeechHelper.detectBrand();
        boolean hyperOs = OemSpeechHelper.isHyperOs();
        String osLabel = OemSpeechHelper.getOsLabel();

        String asrPkg = lastWorkingAsrPkg;
        if (asrPkg == null || asrPkg.isEmpty()) {
            List<ComponentName> asrList = OemSpeechHelper.getRankedAsrCandidates(
                getContext(),
                "zh-CN",
                blacklistedAsrKeys
            );
            for (ComponentName cn : asrList) {
                if (cn != null && cn.getPackageName() != null && !cn.getPackageName().isEmpty()) {
                    asrPkg = cn.getPackageName();
                    break;
                }
            }
        }
        String ttsPkg = activeTtsEnginePkg;
        if (ttsPkg == null || ttsPkg.isEmpty()) {
            List<String> ttsList = OemSpeechHelper.getRankedTtsEngines(getContext(), "zh-CN");
            for (String pkg : ttsList) {
                if (pkg != null && !pkg.isEmpty()) {
                    ttsPkg = pkg;
                    break;
                }
            }
        }

        String resolvedAsrPkg = asrPkg != null ? asrPkg : "";
        String resolvedTtsPkg = ttsPkg != null ? ttsPkg : "";
        JSObject ret = new JSObject();
        ret.put("brand", brand.name().toLowerCase(Locale.ROOT));
        ret.put("osLabel", osLabel);
        ret.put("isHyperOs", hyperOs);
        ret.put("isFlyme", OemSpeechHelper.isFlyme());
        ret.put("asrEngine", resolvedAsrPkg);
        ret.put("asrLabel", OemSpeechHelper.describeEnginePackage(getContext(), resolvedAsrPkg));
        ret.put("ttsEngine", resolvedTtsPkg);
        ret.put("ttsLabel", OemSpeechHelper.describeEnginePackage(getContext(), resolvedTtsPkg));
        ret.put("browserMode", InAppBrowserHelper.getInstance().getMode());
        ret.put("browserPkg", InAppBrowserHelper.getInstance().getProviderPackage());
        call.resolve(ret);
    }

    /** 预热即将展示在消息中的最多 5 个外部链接（委托 {@link InAppBrowserHelper} 执行连接与 Custom Tabs 预热）。 */
    @PluginMethod
    public void prepareExternalUrls(PluginCall call) {
        JSArray arr = call.getArray("urls");
        final List<String> urls = new ArrayList<>();
        if (arr != null) {
            int limit = Math.min(arr.length(), 5);
            for (int i = 0; i < limit; i++) {
                try {
                    String item = arr.getString(i);
                    if (item != null && !item.trim().isEmpty()) {
                        urls.add(item.trim());
                    }
                } catch (Exception ignored) {
                }
            }
        }
        if (!urls.isEmpty()) {
            mainHandler.post(() -> InAppBrowserHelper.getInstance().prepareUrls(getContext(), urls));
        }
        call.resolve();
    }

    /** 使用应用内 Custom Tabs / 小米 MiCT 打开外部 http(s) 网页链接。 */
    @PluginMethod
    public void openExternalUrl(PluginCall call) {
        final String url = call.getString("url", "");
        final boolean dark = Boolean.TRUE.equals(call.getBoolean("dark", false));
        mainHandler.post(() -> {
            if (getActivity() != null && url != null && !url.isEmpty()) {
                InAppBrowserHelper.getInstance().openUrl(getActivity(), url, dark);
            }
            call.resolve();
        });
    }

    /** 校验纯数字群号（5-15 位）后通过 mqqapi Scheme 调起手机 QQ 打开指定群资料卡。 */
    @PluginMethod
    public void openQQGroup(PluginCall call) {
        final String rawGroup = call.getString("groupNumber", "");
        final String group = rawGroup != null ? rawGroup.trim() : "";
        if (!group.matches("^[0-9]{5,15}$")) {
            JSObject ret = new JSObject();
            ret.put("opened", false);
            call.resolve(ret);
            return;
        }
        final String uri = "mqqapi://card/show_pslcard?src_type=internal&version=1&uin="
            + group + "&card_type=group&source=qrcode";
        mainHandler.post(() -> {
            JSObject ret = new JSObject();
            try {
                Intent intent = new Intent(Intent.ACTION_VIEW, Uri.parse(uri));
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                if (getActivity() != null) {
                    getActivity().startActivity(intent);
                } else {
                    getContext().startActivity(intent);
                }
                ret.put("opened", true);
            } catch (ActivityNotFoundException ignored) {
                ret.put("opened", false);
            } catch (Exception ignored) {
                ret.put("opened", false);
            }
            call.resolve(ret);
        });
    }

    /** 跳转系统 TTS 语音合成设置页（不兼容特定 Action 的 ROM 自动回退至系统主设置页）。 */
    @PluginMethod
    public void openSystemTtsSettings(PluginCall call) {
        try {
            Intent intent = new Intent("com.android.settings.TTS_SETTINGS");
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            getContext().startActivity(intent);
        } catch (Exception ignored) {
            try {
                Intent fallback = new Intent(Settings.ACTION_SETTINGS);
                fallback.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                getContext().startActivity(fallback);
            } catch (Exception ignored2) {
            }
        }
        call.resolve();
    }

    /** 按句子切分文本并调用原生 TextToSpeech 队列朗读，同步申请音频焦点并联动锁屏媒体卡片与 Flyme 状态栏歌词。 */
    @PluginMethod
    public void speakText(PluginCall call) {
        final String rawText = call.getString("text", "");
        final String locale = call.getString("locale", "zh-CN");
        final String voiceTone = call.getString("voice", "stella");
        final String text = rawText != null ? rawText.trim() : "";
        if (text.isEmpty()) {
            call.reject("EMPTY_TEXT");
            return;
        }
        mainHandler.post(() -> ensureTtsInitialized(
            locale,
            () -> {
                if (textToSpeech == null) {
                    call.reject("TTS_UNAVAILABLE");
                    return;
                }
                Locale targetLocale = (locale != null && locale.toLowerCase(Locale.ROOT).startsWith("en"))
                    ? Locale.US
                    : Locale.SIMPLIFIED_CHINESE;
                int langRes = textToSpeech.setLanguage(targetLocale);
                if (langRes == TextToSpeech.LANG_MISSING_DATA || langRes == TextToSpeech.LANG_NOT_SUPPORTED) {
                    textToSpeech.setLanguage(Locale.getDefault());
                }
                OemSpeechHelper.selectBestVoice(textToSpeech, targetLocale, voiceTone);
                requestTtsAudioFocus();

                final String utteranceId = UUID.randomUUID().toString();
                activeUtteranceId = utteranceId;
                utteranceChunkTexts.clear();
                int maxLen = Math.max(500, Math.min(3800, TextToSpeech.getMaxSpeechInputLength() - 200));
                List<String> chunks = splitIntoLyricSentences(text, maxLen);
                if (chunks.isEmpty()) {
                    chunks.add(text);
                }
                for (int i = 0; i < chunks.size(); i++) {
                    int queueMode = (i == 0) ? TextToSpeech.QUEUE_FLUSH : TextToSpeech.QUEUE_ADD;
                    String chunkId = (i == chunks.size() - 1) ? utteranceId : (utteranceId + ":" + i);
                    String chunkText = chunks.get(i);
                    utteranceChunkTexts.put(chunkId, chunkText);
                    int status = textToSpeech.speak(chunkText, queueMode, null, chunkId);
                    if (status != TextToSpeech.SUCCESS) {
                        activeUtteranceId = null;
                        utteranceChunkTexts.clear();
                        abandonTtsAudioFocus();
                        if (lyricsMediaHelper != null) {
                            lyricsMediaHelper.stop();
                        }
                        call.reject("TTS_SPEAK_FAILED");
                        return;
                    }
                }
                getLyricsMediaHelper().startOrUpdate(getActivity(), chunks.get(0));
                JSObject ret = new JSObject();
                ret.put("utteranceId", utteranceId);
                call.resolve(ret);
            },
            () -> call.reject("TTS_UNAVAILABLE")
        ));
    }

    /** 立即停止当前原生 TTS 朗读，释放音频焦点并清除朗读通知栏/状态栏歌词。 */
    @PluginMethod
    public void stopSpeaking(PluginCall call) {
        mainHandler.post(() -> {
            activeUtteranceId = null;
            utteranceChunkTexts.clear();
            pendingTtsActions.clear();
            pendingTtsErrors.clear();
            abandonTtsAudioFocus();
            if (lyricsMediaHelper != null) {
                lyricsMediaHelper.stop();
            }
            if (textToSpeech != null) {
                try {
                    textToSpeech.stop();
                } catch (Exception ignored) {
                }
            }
            call.resolve();
        });
    }

    /** 供前端云端 TTS 播放期间主动更新通知栏媒体卡片与 Flyme 状态栏实时朗读字幕。 */
    @PluginMethod
    public void updateReadAloudNotification(PluginCall call) {
        final String line = call.getString("line", "");
        mainHandler.post(() -> {
            if (line != null && !line.trim().isEmpty()) {
                getLyricsMediaHelper().startOrUpdate(getActivity(), line);
            }
            call.resolve();
        });
    }

    /** 清除通知栏朗读媒体卡片与状态栏歌词。 */
    @PluginMethod
    public void clearReadAloudNotification(PluginCall call) {
        mainHandler.post(() -> {
            if (lyricsMediaHelper != null) {
                lyricsMediaHelper.stop();
            }
            call.resolve();
        });
    }

    private void ensureTtsInitialized(final String locale, Runnable onReady, Runnable onError) {
        if (textToSpeech != null && ttsReady) {
            onReady.run();
            return;
        }
        pendingTtsActions.add(onReady);
        pendingTtsErrors.add(onError);
        if (ttsInitializing) {
            return;
        }
        ttsInitializing = true;
        Locale targetLocale = (locale != null && locale.toLowerCase(Locale.ROOT).startsWith("en"))
            ? Locale.US
            : Locale.SIMPLIFIED_CHINESE;
        List<String> engines = OemSpeechHelper.getRankedTtsEngines(getContext(), locale);
        tryInitTtsEngine(engines, 0, targetLocale);
    }

    private void tryInitTtsEngine(final List<String> engines, final int index, final Locale targetLocale) {
        if (index >= engines.size()) {
            ttsInitializing = false;
            ttsReady = false;
            activeTtsEnginePkg = null;
            List<Runnable> errorList = new ArrayList<>(pendingTtsErrors);
            pendingTtsActions.clear();
            pendingTtsErrors.clear();
            for (Runnable err : errorList) {
                err.run();
            }
            return;
        }

        final String enginePkg = engines.get(index);
        final TextToSpeech[] holder = new TextToSpeech[1];
        TextToSpeech.OnInitListener listener = (status) -> mainHandler.post(() -> {
            TextToSpeech instance = holder[0];
            if (status == TextToSpeech.SUCCESS && instance != null) {
                int avail = TextToSpeech.LANG_AVAILABLE;
                try {
                    avail = instance.isLanguageAvailable(targetLocale);
                } catch (Exception ignored) {
                }
                if ((avail == TextToSpeech.LANG_MISSING_DATA || avail == TextToSpeech.LANG_NOT_SUPPORTED)
                    && index + 1 < engines.size()) {
                    try {
                        instance.shutdown();
                    } catch (Exception ignored) {
                    }
                    if (textToSpeech == instance) {
                        textToSpeech = null;
                    }
                    tryInitTtsEngine(engines, index + 1, targetLocale);
                    return;
                }

                textToSpeech = instance;
                ttsInitializing = false;
                ttsReady = true;
                activeTtsEnginePkg = enginePkg != null ? enginePkg : instance.getDefaultEngine();
                try {
                    instance.setAudioAttributes(
                        new AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                            .build()
                    );
                } catch (Exception ignored) {
                }
                instance.setOnUtteranceProgressListener(new UtteranceProgressListener() {
                    @Override
                    public void onStart(String id) {
                        emitTtsState(id, "playing", false);
                    }

                    @Override
                    public void onDone(String id) {
                        emitTtsState(id, "done", true);
                    }

                    @Override
                    public void onError(String id) {
                        emitTtsState(id, "error", false);
                    }

                    @Override
                    public void onError(String id, int errorCode) {
                        emitTtsState(id, "error", false);
                    }

                    @Override
                    public void onStop(String id, boolean interrupted) {
                        emitTtsState(id, "done", false);
                    }
                });

                List<Runnable> readyList = new ArrayList<>(pendingTtsActions);
                pendingTtsActions.clear();
                pendingTtsErrors.clear();
                for (Runnable action : readyList) {
                    action.run();
                }
            } else {
                if (instance != null) {
                    try {
                        instance.shutdown();
                    } catch (Exception ignored) {
                    }
                }
                if (textToSpeech == instance) {
                    textToSpeech = null;
                }
                tryInitTtsEngine(engines, index + 1, targetLocale);
            }
        });

        try {
            Context appCtx = getContext().getApplicationContext();
            holder[0] = enginePkg != null
                ? new TextToSpeech(appCtx, listener, enginePkg)
                : new TextToSpeech(appCtx, listener);
            textToSpeech = holder[0];
        } catch (Exception e) {
            tryInitTtsEngine(engines, index + 1, targetLocale);
        }
    }

    @SuppressWarnings("deprecation")
    private void requestTtsAudioFocus() {
        try {
            if (audioManager == null) {
                audioManager = (AudioManager) getContext().getApplicationContext()
                    .getSystemService(Context.AUDIO_SERVICE);
            }
            if (audioManager == null) {
                return;
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                if (audioFocusRequest == null) {
                    AudioAttributes attrs = new AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build();
                    audioFocusRequest = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
                        .setAudioAttributes(attrs)
                        .setOnAudioFocusChangeListener(audioFocusListener)
                        .build();
                }
                audioManager.requestAudioFocus(audioFocusRequest);
            } else {
                audioManager.requestAudioFocus(
                    audioFocusListener,
                    AudioManager.STREAM_MUSIC,
                    AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK
                );
            }
        } catch (Exception ignored) {
        }
    }

    @SuppressWarnings("deprecation")
    private void abandonTtsAudioFocus() {
        try {
            if (audioManager == null) {
                return;
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                if (audioFocusRequest != null) {
                    audioManager.abandonAudioFocusRequest(audioFocusRequest);
                }
            } else {
                audioManager.abandonAudioFocus(audioFocusListener);
            }
        } catch (Exception ignored) {
        }
    }

    private FlymeLyricsMediaHelper getLyricsMediaHelper() {
        if (lyricsMediaHelper == null) {
            lyricsMediaHelper = new FlymeLyricsMediaHelper(
                getContext(),
                mainHandler,
                this::handleMediaStopControl
            );
        }
        return lyricsMediaHelper;
    }

    private void handleMediaStopControl() {
        activeUtteranceId = null;
        utteranceChunkTexts.clear();
        pendingTtsActions.clear();
        pendingTtsErrors.clear();
        abandonTtsAudioFocus();
        if (lyricsMediaHelper != null) {
            lyricsMediaHelper.stop();
        }
        if (textToSpeech != null) {
            try {
                textToSpeech.stop();
            } catch (Exception ignored) {
            }
        }
        emitWebEvent("window.dispatchEvent(new CustomEvent('dsapp:media-stop'));");
    }

    private void emitTtsState(final String id, final String state, final boolean requireExactId) {
        mainHandler.post(() -> {
            if (activeUtteranceId == null || id == null) {
                return;
            }
            boolean exact = id.equals(activeUtteranceId);
            boolean prefix = id.startsWith(activeUtteranceId + ":");
            if (requireExactId ? !exact : !(exact || prefix)) {
                return;
            }
            final String rootId = activeUtteranceId;
            if ("playing".equals(state)) {
                String lyricLine = utteranceChunkTexts.get(id);
                if (lyricLine != null && !lyricLine.isEmpty()) {
                    getLyricsMediaHelper().startOrUpdate(null, lyricLine);
                }
            } else {
                activeUtteranceId = null;
                utteranceChunkTexts.clear();
                abandonTtsAudioFocus();
                if (lyricsMediaHelper != null) {
                    lyricsMediaHelper.stop();
                }
            }
            emitWebEvent(
                "window.dispatchEvent(new CustomEvent('dsapp:tts-state',{detail:{id:'"
                    + rootId
                    + "',state:'"
                    + state
                    + "'}}));"
            );
        });
    }

    private List<String> splitIntoLyricSentences(String text, int hardMaxLen) {
        List<String> rawSentences = new ArrayList<>();
        int start = 0;
        int len = text.length();
        for (int i = 0; i < len; i++) {
            char c = text.charAt(i);
            boolean strongBreak = c == '。' || c == '！' || c == '？' || c == '；' || c == '\n';
            boolean asciiBreak = (c == '.' || c == '!' || c == '?' || c == ';')
                && (i + 1 >= len || Character.isWhitespace(text.charAt(i + 1)));
            if (strongBreak || asciiBreak) {
                appendClausePieces(rawSentences, text.substring(start, i + 1).trim(), hardMaxLen);
                start = i + 1;
            }
        }
        if (start < len) {
            appendClausePieces(rawSentences, text.substring(start).trim(), hardMaxLen);
        }

        List<String> merged = new ArrayList<>();
        for (String piece : rawSentences) {
            if (piece.isEmpty()) {
                continue;
            }
            if (!merged.isEmpty()) {
                int lastIdx = merged.size() - 1;
                String prev = merged.get(lastIdx);
                if ((prev.length() < 8 || piece.length() < 8) && prev.length() + piece.length() + 1 <= 56) {
                    merged.set(lastIdx, joinFragment(prev, piece));
                    continue;
                }
            }
            merged.add(piece);
        }
        return merged;
    }

    private void appendClausePieces(List<String> out, String sentence, int hardMaxLen) {
        if (sentence.isEmpty()) {
            return;
        }
        int clauseLimit = Math.min(52, hardMaxLen);
        if (sentence.length() <= clauseLimit) {
            out.add(sentence);
            return;
        }
        int start = 0;
        int len = sentence.length();
        for (int i = 0; i < len; i++) {
            char c = sentence.charAt(i);
            boolean clauseBreak = c == '，' || c == '、' || c == '：'
                || ((c == ',' || c == ':') && (i + 1 >= len || Character.isWhitespace(sentence.charAt(i + 1))));
            if (clauseBreak && (i + 1 - start) >= 16) {
                addBoundedChunks(out, sentence.substring(start, i + 1).trim(), hardMaxLen);
                start = i + 1;
            }
        }
        if (start < len) {
            addBoundedChunks(out, sentence.substring(start).trim(), hardMaxLen);
        }
    }

    private void addBoundedChunks(List<String> out, String text, int hardMaxLen) {
        if (text.isEmpty()) {
            return;
        }
        int maxLen = Math.min(52, hardMaxLen);
        if (text.length() <= maxLen) {
            out.add(text);
            return;
        }
        int start = 0;
        int total = text.length();
        while (start < total) {
            int end = Math.min(total, start + maxLen);
            if (end < total) {
                int minBreak = start + maxLen / 2;
                int breakAt = -1;
                for (int i = end - 1; i >= minBreak; i--) {
                    if (Character.isWhitespace(text.charAt(i))) {
                        breakAt = i + 1;
                        break;
                    }
                }
                if (breakAt > start) {
                    end = breakAt;
                }
            }
            String part = text.substring(start, end).trim();
            if (!part.isEmpty()) {
                out.add(part);
            }
            start = end;
        }
    }

    private static String joinFragment(String prev, String next) {
        char last = prev.charAt(prev.length() - 1);
        char first = next.charAt(0);
        boolean cjkOrPunct = last > 127 || first > 127;
        return cjkOrPunct ? (prev + next) : (prev + " " + next);
    }

    /** 校验分享 ID 格式（4-64 位字母数字下划线连字符）并在原生层拉取 DeepSeek 公开分享对话 JSON，绕过 WebView CORS 限制。 */
    @PluginMethod
    public void fetchShareContent(PluginCall call) {
        final String shareId = call.getString("shareId", "").trim();
        if (!shareId.matches("^[A-Za-z0-9_-]{4,64}$")) {
            call.reject("INVALID_SHARE_ID");
            return;
        }
        new Thread(() -> {
            HttpURLConnection conn = null;
            try {
                URL url = new URL("https://chat.deepseek.com/api/v0/share/content?share_id=" + shareId);
                conn = (HttpURLConnection) url.openConnection();
                conn.setRequestMethod("GET");
                conn.setConnectTimeout(15000);
                conn.setReadTimeout(20000);
                conn.setRequestProperty("Accept", "application/json");
                conn.setRequestProperty(
                    "User-Agent",
                    "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36"
                );
                int status = conn.getResponseCode();
                java.io.InputStream stream = status >= 400 ? conn.getErrorStream() : conn.getInputStream();
                java.io.ByteArrayOutputStream baos = new java.io.ByteArrayOutputStream();
                if (stream != null) {
                    byte[] buf = new byte[8192];
                    int read;
                    while ((read = stream.read(buf)) != -1) {
                        baos.write(buf, 0, read);
                    }
                    stream.close();
                }
                String body = baos.toString("UTF-8");
                JSObject ret = new JSObject();
                ret.put("status", status);
                ret.put("body", body);
                call.resolve(ret);
            } catch (Exception e) {
                call.reject("FETCH_SHARE_FAILED: " + e.getMessage());
            } finally {
                if (conn != null) {
                    conn.disconnect();
                }
            }
        }).start();
    }

    /** 在原生层追踪最多 6 跳重定向并下载远程导出归档文件至缓存目录，返回状态码、本地路径、文件名与最终 URL。 */
    @PluginMethod
    public void downloadRemoteFile(PluginCall call) {
        final String rawUrl = call.getString("url", "").trim();
        if (!rawUrl.startsWith("https://") && !rawUrl.startsWith("http://")) {
            call.reject("INVALID_URL");
            return;
        }
        new Thread(() -> {
            HttpURLConnection conn = null;
            try {
                String currentUrl = rawUrl;
                int status = 0;
                for (int hop = 0; hop < 6; hop++) {
                    URL url = new URL(currentUrl);
                    conn = (HttpURLConnection) url.openConnection();
                    conn.setInstanceFollowRedirects(false);
                    conn.setRequestMethod("GET");
                    conn.setConnectTimeout(15000);
                    conn.setReadTimeout(60000);
                    conn.setRequestProperty(
                        "User-Agent",
                        "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36"
                    );
                    status = conn.getResponseCode();
                    if (status == 301 || status == 302 || status == 303 || status == 307 || status == 308) {
                        String location = conn.getHeaderField("Location");
                        conn.disconnect();
                        conn = null;
                        if (location == null || location.trim().isEmpty()) {
                            break;
                        }
                        currentUrl = new URL(url, location.trim()).toString();
                        continue;
                    }
                    break;
                }
                if (conn == null) {
                    call.reject("DOWNLOAD_REDIRECT_FAILED");
                    return;
                }
                String contentType = conn.getContentType();
                if (contentType == null) {
                    contentType = "";
                }
                String fileName = "deepseek_export.zip";
                String cd = conn.getHeaderField("Content-Disposition");
                if (cd != null && !cd.isEmpty()) {
                    java.util.regex.Matcher m = java.util.regex.Pattern
                        .compile("filename\\*?=(?:UTF-8''|\"?)([^\";\\r\\n]+)", java.util.regex.Pattern.CASE_INSENSITIVE)
                        .matcher(cd);
                    if (m.find() && m.group(1) != null) {
                        String candidate = java.net.URLDecoder.decode(m.group(1).replace("\"", "").trim(), "UTF-8");
                        if (!candidate.isEmpty()) {
                            fileName = candidate;
                        }
                    }
                } else {
                    try {
                        String path = new URL(currentUrl).getPath();
                        int slash = path.lastIndexOf('/');
                        String seg = slash >= 0 ? path.substring(slash + 1) : path;
                        if (!seg.isEmpty() && seg.contains(".")) {
                            fileName = seg;
                        }
                    } catch (Exception ignored) {
                    }
                }
                java.io.File outFile = new java.io.File(
                    getContext().getCacheDir(),
                    "link_import_" + java.util.UUID.randomUUID() + ".zip"
                );
                java.io.InputStream stream = status >= 400 ? conn.getErrorStream() : conn.getInputStream();
                if (stream != null) {
                    try (java.io.InputStream in = stream;
                         java.io.FileOutputStream fos = new java.io.FileOutputStream(outFile)) {
                        byte[] buf = new byte[16384];
                        int read;
                        while ((read = in.read(buf)) != -1) {
                            fos.write(buf, 0, read);
                        }
                    }
                } else if (outFile.exists()) {
                    //noinspection ResultOfMethodCallIgnored
                    outFile.delete();
                }
                JSObject ret = new JSObject();
                ret.put("status", status);
                ret.put("filePath", outFile.getAbsolutePath());
                ret.put("fileName", fileName);
                ret.put("contentType", contentType);
                ret.put("finalUrl", currentUrl);
                call.resolve(ret);
            } catch (Exception e) {
                call.reject("DOWNLOAD_REMOTE_FAILED: " + e.getMessage());
            } finally {
                if (conn != null) {
                    conn.disconnect();
                }
            }
        }).start();
    }

    /** 清理 {@link #downloadRemoteFile} 生成的缓存临时文件（仅允许删除 cacheDir 下 link_import_<UUID>.zip）。 */
    @PluginMethod
    public void cleanupRemoteFile(PluginCall call) {
        String rawPath = call.getString("filePath", "");
        if (rawPath != null && !rawPath.trim().isEmpty()) {
            try {
                File cacheDir = getContext().getCacheDir().getCanonicalFile();
                File target = new File(rawPath.trim()).getCanonicalFile();
                if (cacheDir.equals(target.getParentFile())
                    && target.getName().matches("^link_import_[0-9a-fA-F-]{36}\\.zip$")
                    && target.isFile()) {
                    //noinspection ResultOfMethodCallIgnored
                    target.delete();
                }
            } catch (Exception ignored) {
            }
        }
        call.resolve();
    }

    /** 将 Base64 编码的小型导出文件保存至系统公共「Download/Nuwa」目录（Android 10+ MediaStore）或拉起系统分享面板。 */
    @PluginMethod
    public void saveFileToDocuments(PluginCall call) {
        String rawName = call.getString("name", "");
        String base64 = call.getString("data", "");
        final String mode = call.getString("mode", "save");
        if (rawName == null || rawName.trim().isEmpty() || base64 == null || base64.isEmpty()) {
            call.reject("INVALID_DATA");
            return;
        }
        String safeName = rawName.trim().replaceAll("[\\\\/:*?\"<>|]", "_");
        if (safeName.isEmpty()) {
            safeName = "nuwa-history.zip";
        }
        final String finalName = safeName;
        final String lowerName = finalName.toLowerCase(Locale.ROOT);
        final String mimeType = lowerName.endsWith(".zip")
            ? "application/zip"
            : lowerName.endsWith(".pdf")
                ? "application/pdf"
                : lowerName.endsWith(".md")
                    ? "text/markdown"
                    : lowerName.endsWith(".txt")
                        ? "text/plain"
                        : "application/octet-stream";

        new Thread(() -> {
            try {
                byte[] bytes = Base64.decode(base64, Base64.DEFAULT);
                if (bytes == null || bytes.length == 0) {
                    mainHandler.post(() -> call.reject("INVALID_DATA"));
                    return;
                }

                // Android 10+ (API 29+) 且为「保存到本机」模式：直接通过 MediaStore 写入系统公共「下载/Nuwa」目录，无需存储权限
                if (!"share".equals(mode) && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    try {
                        ContentResolver resolver = getContext().getContentResolver();
                        ContentValues values = new ContentValues();
                        values.put(MediaStore.Downloads.DISPLAY_NAME, finalName);
                        values.put(MediaStore.Downloads.MIME_TYPE, mimeType);
                        values.put(
                            MediaStore.Downloads.RELATIVE_PATH,
                            Environment.DIRECTORY_DOWNLOADS + "/Nuwa"
                        );
                        values.put(MediaStore.Downloads.IS_PENDING, 1);

                        Uri uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values);
                        if (uri != null) {
                            try (OutputStream out = resolver.openOutputStream(uri)) {
                                if (out == null) {
                                    throw new IllegalStateException("Cannot open MediaStore output stream");
                                }
                                out.write(bytes);
                                out.flush();
                            } catch (Exception writeErr) {
                                resolver.delete(uri, null, null);
                                throw writeErr;
                            }
                            ContentValues doneValues = new ContentValues();
                            doneValues.put(MediaStore.Downloads.IS_PENDING, 0);
                            resolver.update(uri, doneValues, null, null);

                            JSObject ret = new JSObject();
                            ret.put("presented", true);
                            ret.put("savedPath", "Download/Nuwa/" + finalName);
                            mainHandler.post(() -> call.resolve(ret));
                            return;
                        }
                    } catch (Exception ignored) {
                        // 若个别定制 ROM 的 MediaStore 异常，自动降级为系统分享/保存面板
                    }
                }

                // Android 9 及以下或 MediaStore 降级：写入 cache/exports 并拉起系统分享/保存面板
                File exportDir = new File(getContext().getCacheDir(), "exports");
                if (!exportDir.exists()) {
                    //noinspection ResultOfMethodCallIgnored
                    exportDir.mkdirs();
                }
                File outFile = new File(exportDir, finalName);
                try (FileOutputStream fos = new FileOutputStream(outFile)) {
                    fos.write(bytes);
                    fos.flush();
                }

                Uri shareUri = FileProvider.getUriForFile(
                    getContext(),
                    getContext().getPackageName() + ".fileprovider",
                    outFile
                );
                Intent shareIntent = new Intent(Intent.ACTION_SEND);
                shareIntent.setType(mimeType);
                shareIntent.putExtra(Intent.EXTRA_STREAM, shareUri);
                shareIntent.putExtra(Intent.EXTRA_SUBJECT, finalName);
                shareIntent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
                Intent chooser = Intent.createChooser(shareIntent, finalName);
                chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);

                mainHandler.post(() -> {
                    getContext().startActivity(chooser);
                    JSObject ret = new JSObject();
                    ret.put("presented", true);
                    call.resolve(ret);
                });
            } catch (Exception e) {
                mainHandler.post(() -> call.reject("EXPORT_SAVE_FAILED: " + e.getMessage(), e));
            }
        }).start();
    }

    /** 开启单线程流式 ZIP 导出会话，清理超过 2 小时的孤儿 .zip.part 分片并返回唯一 exportId。 */
    @PluginMethod
    public void exportZipBegin(PluginCall call) {
        String rawName = call.getString("name", "nuwa-history.zip");
        final String mode = call.getString("mode", "save");
        String safeName = rawName != null ? rawName.trim().replaceAll("[\\\\/:*?\"<>|]", "_") : "";
        if (safeName.isEmpty()) {
            safeName = "nuwa-history.zip";
        }
        if (!safeName.toLowerCase(Locale.ROOT).endsWith(".zip")) {
            safeName = safeName + ".zip";
        }
        final String finalName = safeName;
        final String exportId = UUID.randomUUID().toString();

        exportZipExecutor.execute(() -> {
            try {
                File exportDir = new File(getContext().getCacheDir(), "exports");
                if (!exportDir.exists()) {
                    //noinspection ResultOfMethodCallIgnored
                    exportDir.mkdirs();
                }
                // 清理超过 2 小时残留的未完成临时分片文件
                long cutoff = System.currentTimeMillis() - 2L * 60L * 60L * 1000L;
                File[] existing = exportDir.listFiles();
                if (existing != null) {
                    for (File f : existing) {
                        if (f != null && f.isFile() && f.getName().endsWith(".zip.part") && f.lastModified() < cutoff) {
                            //noinspection ResultOfMethodCallIgnored
                            f.delete();
                        }
                    }
                }
                File partFile = new File(exportDir, exportId + ".zip.part");
                StreamingZipSession session = new StreamingZipSession(finalName, mode != null ? mode : "save", partFile);
                activeZipExports.put(exportId, session);
                JSObject ret = new JSObject();
                ret.put("exportId", exportId);
                mainHandler.post(() -> call.resolve(ret));
            } catch (Exception e) {
                mainHandler.post(() -> call.reject("EXPORT_ZIP_BEGIN_FAILED: " + e.getMessage(), e));
            }
        });
    }

    /** 在指定流式 ZIP 会话中打开新条目（可按条目类型切换快速压缩或零压缩级别）。 */
    @PluginMethod
    public void exportZipOpenEntry(PluginCall call) {
        final String exportId = call.getString("exportId", "");
        final String entryName = call.getString("entryName", "");
        final boolean compress = !Boolean.FALSE.equals(call.getBoolean("compress", true));
        if (exportId == null || exportId.isEmpty() || entryName == null || entryName.isEmpty()) {
            call.reject("INVALID_ARGS");
            return;
        }
        exportZipExecutor.execute(() -> {
            StreamingZipSession session = activeZipExports.get(exportId);
            if (session == null || session.closed) {
                mainHandler.post(() -> call.reject("EXPORT_SESSION_NOT_FOUND"));
                return;
            }
            try {
                if (session.entryOpen) {
                    session.zos.closeEntry();
                    session.entryOpen = false;
                }
                session.zos.setLevel(compress ? Deflater.BEST_SPEED : Deflater.NO_COMPRESSION);
                ZipEntry entry = new ZipEntry(entryName);
                entry.setMethod(ZipEntry.DEFLATED);
                entry.setTime(315532800000L);
                session.zos.putNextEntry(entry);
                session.entryOpen = true;
                mainHandler.post(call::resolve);
            } catch (Exception e) {
                mainHandler.post(() -> call.reject("EXPORT_ZIP_ENTRY_FAILED: " + e.getMessage(), e));
            }
        });
    }

    /** 向当前打开的流式 ZIP 条目追加写入 UTF-8 文本分块或 Base64 二进制分块。 */
    @PluginMethod
    public void exportZipWriteChunk(PluginCall call) {
        final String exportId = call.getString("exportId", "");
        final String dataUtf8 = call.getString("dataUtf8");
        final String dataBase64 = call.getString("dataBase64");
        if (exportId == null || exportId.isEmpty()) {
            call.reject("INVALID_ARGS");
            return;
        }
        exportZipExecutor.execute(() -> {
            StreamingZipSession session = activeZipExports.get(exportId);
            if (session == null || session.closed || !session.entryOpen) {
                mainHandler.post(() -> call.reject("EXPORT_ENTRY_NOT_OPEN"));
                return;
            }
            try {
                if (dataUtf8 != null && !dataUtf8.isEmpty()) {
                    byte[] bytes = dataUtf8.getBytes(StandardCharsets.UTF_8);
                    session.zos.write(bytes);
                } else if (dataBase64 != null && !dataBase64.isEmpty()) {
                    byte[] bytes = Base64.decode(dataBase64, Base64.DEFAULT);
                    if (bytes != null && bytes.length > 0) {
                        session.zos.write(bytes);
                    }
                }
                mainHandler.post(call::resolve);
            } catch (Exception e) {
                mainHandler.post(() -> call.reject("EXPORT_ZIP_WRITE_FAILED: " + e.getMessage(), e));
            }
        });
    }

    /** 关闭流式 ZIP 会话中当前处于打开状态的条目。 */
    @PluginMethod
    public void exportZipCloseEntry(PluginCall call) {
        final String exportId = call.getString("exportId", "");
        if (exportId == null || exportId.isEmpty()) {
            call.reject("INVALID_ARGS");
            return;
        }
        exportZipExecutor.execute(() -> {
            StreamingZipSession session = activeZipExports.get(exportId);
            if (session == null || session.closed) {
                mainHandler.post(() -> call.reject("EXPORT_SESSION_NOT_FOUND"));
                return;
            }
            try {
                if (session.entryOpen) {
                    session.zos.closeEntry();
                    session.entryOpen = false;
                }
                mainHandler.post(call::resolve);
            } catch (Exception e) {
                mainHandler.post(() -> call.reject("EXPORT_ZIP_CLOSE_ENTRY_FAILED: " + e.getMessage(), e));
            }
        });
    }

    /** 完成流式 ZIP 归档尾部写入并以 64KB 恒定缓冲提交至 MediaStore Download/Nuwa 或调起系统分享面板。 */
    @PluginMethod
    public void exportZipFinish(PluginCall call) {
        final String exportId = call.getString("exportId", "");
        if (exportId == null || exportId.isEmpty()) {
            call.reject("INVALID_ARGS");
            return;
        }
        exportZipExecutor.execute(() -> {
            StreamingZipSession session = activeZipExports.remove(exportId);
            if (session == null) {
                mainHandler.post(() -> call.reject("EXPORT_SESSION_NOT_FOUND"));
                return;
            }
            try {
                if (session.entryOpen) {
                    session.zos.closeEntry();
                    session.entryOpen = false;
                }
                session.zos.finish();
                session.zos.flush();
                session.zos.close();
                session.closed = true;

                // Android 10+ 且为「保存到本机」模式：64KB 恒定内存流式拷贝进 Download/Nuwa，绝不整包读入内存
                if (!"share".equals(session.mode) && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    try {
                        ContentResolver resolver = getContext().getContentResolver();
                        ContentValues values = new ContentValues();
                        values.put(MediaStore.Downloads.DISPLAY_NAME, session.fileName);
                        values.put(MediaStore.Downloads.MIME_TYPE, "application/zip");
                        values.put(
                            MediaStore.Downloads.RELATIVE_PATH,
                            Environment.DIRECTORY_DOWNLOADS + "/Nuwa"
                        );
                        values.put(MediaStore.Downloads.IS_PENDING, 1);

                        Uri uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values);
                        if (uri != null) {
                            try (FileInputStream in = new FileInputStream(session.partFile);
                                 OutputStream out = resolver.openOutputStream(uri)) {
                                if (out == null) {
                                    throw new IllegalStateException("Cannot open MediaStore output stream");
                                }
                                byte[] buf = new byte[65536];
                                int read;
                                while ((read = in.read(buf)) != -1) {
                                    out.write(buf, 0, read);
                                }
                                out.flush();
                            } catch (Exception writeErr) {
                                resolver.delete(uri, null, null);
                                throw writeErr;
                            }
                            ContentValues doneValues = new ContentValues();
                            doneValues.put(MediaStore.Downloads.IS_PENDING, 0);
                            resolver.update(uri, doneValues, null, null);
                            //noinspection ResultOfMethodCallIgnored
                            session.partFile.delete();

                            JSObject ret = new JSObject();
                            ret.put("presented", true);
                            ret.put("savedPath", "Download/Nuwa/" + session.fileName);
                            mainHandler.post(() -> call.resolve(ret));
                            return;
                        }
                    } catch (Exception ignored) {
                        // 定制 ROM MediaStore 异常时降级到 FileProvider 分享
                    }
                }

                // 分享模式或低版本系统：直接原子重命名后走 FileProvider 分享，零内存拷贝
                File exportDir = session.partFile.getParentFile();
                File outFile = new File(exportDir, session.fileName);
                if (outFile.exists()) {
                    //noinspection ResultOfMethodCallIgnored
                    outFile.delete();
                }
                if (!session.partFile.renameTo(outFile)) {
                    outFile = session.partFile;
                }
                Uri shareUri = FileProvider.getUriForFile(
                    getContext(),
                    getContext().getPackageName() + ".fileprovider",
                    outFile
                );
                Intent shareIntent = new Intent(Intent.ACTION_SEND);
                shareIntent.setType("application/zip");
                shareIntent.putExtra(Intent.EXTRA_STREAM, shareUri);
                shareIntent.putExtra(Intent.EXTRA_SUBJECT, session.fileName);
                shareIntent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
                Intent chooser = Intent.createChooser(shareIntent, session.fileName);
                chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);

                mainHandler.post(() -> {
                    getContext().startActivity(chooser);
                    JSObject ret = new JSObject();
                    ret.put("presented", true);
                    call.resolve(ret);
                });
            } catch (Exception e) {
                session.closeQuietly(true);
                mainHandler.post(() -> call.reject("EXPORT_ZIP_FINISH_FAILED: " + e.getMessage(), e));
            }
        });
    }

    /** 中止流式 ZIP 导出会话并静默关闭、删除未完成的临时 .zip.part 文件。 */
    @PluginMethod
    public void exportZipAbort(PluginCall call) {
        final String exportId = call.getString("exportId", "");
        exportZipExecutor.execute(() -> {
            if (exportId != null && !exportId.isEmpty()) {
                StreamingZipSession session = activeZipExports.remove(exportId);
                if (session != null) {
                    session.closeQuietly(true);
                }
            }
            mainHandler.post(call::resolve);
        });
    }

    private boolean hasPhotoReadPermission() {
        Context ctx = getContext();
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            boolean full = ContextCompat.checkSelfPermission(
                ctx,
                Manifest.permission.READ_MEDIA_IMAGES
            ) == PackageManager.PERMISSION_GRANTED;
            if (full) {
                return true;
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                return ContextCompat.checkSelfPermission(
                    ctx,
                    Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED
                ) == PackageManager.PERMISSION_GRANTED;
            }
            return false;
        }
        return ContextCompat.checkSelfPermission(
            ctx,
            Manifest.permission.READ_EXTERNAL_STORAGE
        ) == PackageManager.PERMISSION_GRANTED;
    }

    /** 读取系统相册最近最多 30 张照片的 JPEG 压缩缩略图（兼容 Android 13/14 媒体细粒度授权）。 */
    @PluginMethod
    public void getRecentPhotos(PluginCall call) {
        boolean requestPermission = Boolean.TRUE.equals(call.getBoolean("requestPermission", true));
        if (!hasPhotoReadPermission()) {
            if (!requestPermission) {
                JSObject ret = new JSObject();
                ret.put("permission", "denied");
                ret.put("items", new JSArray());
                call.resolve(ret);
                return;
            }
            String alias = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU
                ? "photos"
                : "photosLegacy";
            requestPermissionForAlias(alias, call, "handlePhotosPermissionResult");
            return;
        }
        loadRecentPhotosAsync(call);
    }

    @PermissionCallback
    private void handlePhotosPermissionResult(PluginCall call) {
        if (!hasPhotoReadPermission()) {
            JSObject ret = new JSObject();
            ret.put("permission", "denied");
            ret.put("items", new JSArray());
            call.resolve(ret);
            return;
        }
        loadRecentPhotosAsync(call);
    }

    private void loadRecentPhotosAsync(PluginCall call) {
        final int limit = Math.max(1, Math.min(30, call.getInt("limit", 16)));
        new Thread(() -> {
            JSArray items = new JSArray();
            ContentResolver resolver = getContext().getContentResolver();
            String[] projection = new String[] {
                MediaStore.Images.Media._ID,
                MediaStore.Images.Media.DISPLAY_NAME,
                MediaStore.Images.Media.MIME_TYPE
            };
            String sortOrder = MediaStore.Images.Media.DATE_ADDED + " DESC";
            try (Cursor cursor = resolver.query(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                projection,
                null,
                null,
                sortOrder
            )) {
                if (cursor != null) {
                    int idCol = cursor.getColumnIndexOrThrow(MediaStore.Images.Media._ID);
                    int nameCol = cursor.getColumnIndex(MediaStore.Images.Media.DISPLAY_NAME);
                    int mimeCol = cursor.getColumnIndex(MediaStore.Images.Media.MIME_TYPE);
                    int count = 0;
                    while (cursor.moveToNext() && count < limit) {
                        long id = cursor.getLong(idCol);
                        String name = nameCol >= 0 ? cursor.getString(nameCol) : null;
                        String mime = mimeCol >= 0 ? cursor.getString(mimeCol) : null;
                        if (name == null || name.trim().isEmpty()) {
                            name = "photo_" + id + ".jpg";
                        }
                        if (mime == null || mime.trim().isEmpty()) {
                            mime = "image/jpeg";
                        }
                        Uri contentUri = ContentUris.withAppendedId(
                            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                            id
                        );
                        Bitmap thumb = decodePhotoThumbnail(resolver, contentUri);
                        if (thumb == null) {
                            continue;
                        }
                        ByteArrayOutputStream baos = new ByteArrayOutputStream();
                        thumb.compress(Bitmap.CompressFormat.JPEG, 72, baos);
                        thumb.recycle();
                        String b64 = Base64.encodeToString(baos.toByteArray(), Base64.NO_WRAP);

                        JSObject item = new JSObject();
                        item.put("id", String.valueOf(id));
                        item.put("name", name);
                        item.put("mimeType", mime);
                        item.put("thumbnail", "data:image/jpeg;base64," + b64);
                        items.put(item);
                        count++;
                    }
                }
                JSObject ret = new JSObject();
                ret.put("permission", "granted");
                ret.put("items", items);
                mainHandler.post(() -> call.resolve(ret));
            } catch (Exception e) {
                mainHandler.post(() -> call.reject("RECENT_PHOTOS_FAILED: " + e.getMessage(), e));
            }
        }).start();
    }

    private Bitmap decodePhotoThumbnail(ContentResolver resolver, Uri uri) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try {
                return resolver.loadThumbnail(uri, new Size(220, 220), null);
            } catch (Exception ignored) {
            }
        }
        try {
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            try (InputStream is = resolver.openInputStream(uri)) {
                if (is == null) return null;
                BitmapFactory.decodeStream(is, null, bounds);
            }
            int sample = 1;
            int maxDim = Math.max(bounds.outWidth, bounds.outHeight);
            while (maxDim / sample > 440) {
                sample *= 2;
            }
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inSampleSize = sample;
            try (InputStream is = resolver.openInputStream(uri)) {
                if (is == null) return null;
                return BitmapFactory.decodeStream(is, null, opts);
            }
        } catch (Exception ignored) {
            return null;
        }
    }

    /** 按 MediaStore 图片 ID 读取原图字节并编码为 Base64 返回前端（单张上限 24MB 防止桥传输 OOM）。 */
    @PluginMethod
    public void readRecentPhoto(PluginCall call) {
        String idStr = call.getString("id", "");
        if (idStr == null || idStr.trim().isEmpty()) {
            call.reject("INVALID_ID");
            return;
        }
        if (!hasPhotoReadPermission()) {
            call.reject("PERMISSION_DENIED");
            return;
        }
        new Thread(() -> {
            try {
                long id = Long.parseLong(idStr.trim());
                Uri contentUri = ContentUris.withAppendedId(
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                    id
                );
                ContentResolver resolver = getContext().getContentResolver();
                String name = "photo_" + id + ".jpg";
                String mime = "image/jpeg";
                try (Cursor c = resolver.query(
                    contentUri,
                    new String[] { MediaStore.Images.Media.DISPLAY_NAME, MediaStore.Images.Media.MIME_TYPE },
                    null,
                    null,
                    null
                )) {
                    if (c != null && c.moveToFirst()) {
                        String n = c.getString(0);
                        String m = c.getString(1);
                        if (n != null && !n.trim().isEmpty()) name = n;
                        if (m != null && !m.trim().isEmpty()) mime = m;
                    }
                }
                ByteArrayOutputStream baos = new ByteArrayOutputStream();
                try (InputStream is = resolver.openInputStream(contentUri)) {
                    if (is == null) {
                        throw new IllegalStateException("Cannot open photo stream");
                    }
                    byte[] buf = new byte[16384];
                    int read;
                    int total = 0;
                    while ((read = is.read(buf)) != -1) {
                        total += read;
                        if (total > 24 * 1024 * 1024) {
                            throw new IllegalStateException("Photo exceeds 24MB limit");
                        }
                        baos.write(buf, 0, read);
                    }
                }
                String b64 = Base64.encodeToString(baos.toByteArray(), Base64.NO_WRAP);
                JSObject ret = new JSObject();
                ret.put("name", name);
                ret.put("mimeType", mime);
                ret.put("data", b64);
                mainHandler.post(() -> call.resolve(ret));
            } catch (Exception e) {
                mainHandler.post(() -> call.reject("READ_PHOTO_FAILED: " + e.getMessage(), e));
            }
        }).start();
    }

    /** 返回去重拼接制造商与型号后的可读 Android 设备展示名称。 */
    @PluginMethod
    public void getDeviceDisplayName(PluginCall call) {
        String manufacturer = Build.MANUFACTURER != null ? Build.MANUFACTURER.trim() : "";
        String model = Build.MODEL != null ? Build.MODEL.trim() : "";
        String displayName;
        if (model.isEmpty()) {
            displayName = manufacturer.isEmpty() ? "Android" : manufacturer;
        } else if (!manufacturer.isEmpty()
            && model.toLowerCase(Locale.ROOT).startsWith(manufacturer.toLowerCase(Locale.ROOT))) {
            displayName = model;
        } else if (!manufacturer.isEmpty()) {
            displayName = manufacturer + " " + model;
        } else {
            displayName = model;
        }
        JSObject ret = new JSObject();
        ret.put("deviceName", displayName);
        ret.put("platform", "android");
        call.resolve(ret);
    }

    /**
     * 执行受严格域名白名单（仅限 HTTPS account.rankchord.com 与 api.rankai.rankchord.com）约束的原生 HTTP 请求，
     * 绕过 WebView CORS 限制并支持二进制 Base64 请求体/响应体（最大 12MB 二进制或 2MB 文本截断保护）。
     */
    @PluginMethod
    public void rankChordRequest(PluginCall call) {
        final String urlStr = call.getString("url", "");
        final String rawMethod = call.getString("method", "GET");
        final String method = rawMethod != null ? rawMethod.trim().toUpperCase(Locale.ROOT) : "GET";
        final JSObject headersObj = call.getObject("headers");
        final String bodyText = call.getString("body");
        final String bodyBase64 = call.getString("bodyBase64");
        final boolean responseBase64 = Boolean.TRUE.equals(call.getBoolean("responseBase64", false));

        if (urlStr == null || urlStr.trim().isEmpty()) {
            call.reject("INVALID_URL");
            return;
        }
        if (!("GET".equals(method) || "POST".equals(method) || "PATCH".equals(method)
            || "PUT".equals(method) || "DELETE".equals(method))) {
            call.reject("UNSUPPORTED_METHOD");
            return;
        }

        final URL parsedUrl;
        try {
            parsedUrl = new URL(urlStr.trim());
        } catch (Exception e) {
            call.reject("INVALID_URL", e);
            return;
        }
        String protocol = parsedUrl.getProtocol() != null ? parsedUrl.getProtocol().toLowerCase(Locale.ROOT) : "";
        String host = parsedUrl.getHost() != null ? parsedUrl.getHost().toLowerCase(Locale.ROOT) : "";
        if (!"https".equals(protocol)
            || (!"account.rankchord.com".equals(host) && !"api.rankai.rankchord.com".equals(host))) {
            call.reject("HOST_NOT_ALLOWED");
            return;
        }

        new Thread(() -> {
            HttpURLConnection conn = null;
            try {
                conn = (HttpURLConnection) parsedUrl.openConnection();
                conn.setRequestMethod(method);
                conn.setInstanceFollowRedirects(false);
                conn.setConnectTimeout(15000);
                conn.setReadTimeout(responseBase64 ? 45000 : 25000);
                conn.setRequestProperty("Accept", "application/json");
                conn.setRequestProperty("User-Agent", "Nuwa-Android");

                if (headersObj != null) {
                    Iterator<String> keys = headersObj.keys();
                    while (keys.hasNext()) {
                        String key = keys.next();
                        if (key == null || key.trim().isEmpty()) {
                            continue;
                        }
                        String val = headersObj.getString(key);
                        if (val != null) {
                            conn.setRequestProperty(key, val);
                        }
                    }
                }

                byte[] payload = null;
                if (bodyBase64 != null && !bodyBase64.isEmpty()) {
                    payload = Base64.decode(bodyBase64, Base64.DEFAULT);
                } else if (bodyText != null) {
                    payload = bodyText.getBytes(StandardCharsets.UTF_8);
                }

                if (payload != null && !"GET".equals(method)) {
                    conn.setDoOutput(true);
                    conn.setFixedLengthStreamingMode(payload.length);
                    try (OutputStream out = conn.getOutputStream()) {
                        out.write(payload);
                        out.flush();
                    }
                } else if ("POST".equals(method) || "PATCH".equals(method) || "PUT".equals(method)) {
                    conn.setDoOutput(true);
                    conn.setFixedLengthStreamingMode(0);
                    try (OutputStream out = conn.getOutputStream()) {
                        out.flush();
                    }
                }

                int status = conn.getResponseCode();
                String contentType = conn.getContentType();
                InputStream stream = status >= 400 ? conn.getErrorStream() : conn.getInputStream();
                byte[] rawBytes = new byte[0];
                if (stream != null) {
                    int maxBytes = responseBase64 ? 12 * 1024 * 1024 : 2 * 1024 * 1024;
                    try (InputStream in = stream;
                         ByteArrayOutputStream baos = new ByteArrayOutputStream()) {
                        byte[] buf = new byte[8192];
                        int read;
                        int total = 0;
                        while ((read = in.read(buf)) != -1) {
                            total += read;
                            if (total > maxBytes) {
                                break;
                            }
                            baos.write(buf, 0, read);
                        }
                        rawBytes = baos.toByteArray();
                    }
                }

                final int finalStatus = status;
                final boolean returnBinary = responseBase64 && status >= 200 && status < 300;
                final String finalBody = returnBinary ? "" : new String(rawBytes, StandardCharsets.UTF_8);
                final String finalBodyBase64 = returnBinary
                    ? Base64.encodeToString(rawBytes, Base64.NO_WRAP)
                    : "";
                final String finalContentType = contentType != null ? contentType : "";
                mainHandler.post(() -> {
                    JSObject ret = new JSObject();
                    ret.put("status", finalStatus);
                    ret.put("body", finalBody);
                    if (returnBinary) {
                        ret.put("bodyBase64", finalBodyBase64);
                    }
                    ret.put("contentType", finalContentType);
                    call.resolve(ret);
                });
            } catch (Exception e) {
                mainHandler.post(() -> call.reject("RANKCHORD_REQUEST_FAILED: " + e.getMessage(), e));
            } finally {
                if (conn != null) {
                    conn.disconnect();
                }
            }
        }).start();
    }

    /** 在主线程向宿主 Capacitor WebView 注入一段事件派发 JavaScript。 */
    private void emitWebEvent(final String script) {
        if (getBridge() != null && getBridge().getWebView() != null) {
            mainHandler.post(() -> {
                if (getBridge() != null && getBridge().getWebView() != null) {
                    getBridge().getWebView().evaluateJavascript(script, null);
                }
            });
        }
    }
}
