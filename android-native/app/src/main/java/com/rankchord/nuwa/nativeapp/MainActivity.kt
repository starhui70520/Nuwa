package com.rankchord.nuwa.nativeapp

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ComponentCallbacks2
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color as AndroidColor
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.View
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.activity.SystemBarStyle
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.ui.graphics.Color
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.core.view.doOnPreDraw
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import androidx.lifecycle.withResumed
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.ThemeMode
import com.rankchord.nuwa.nativeapp.platform.InAppBrowserHelper
import com.rankchord.nuwa.nativeapp.platform.MigrationWebViewActivity
import com.rankchord.nuwa.nativeapp.data.NuwaSecretVault
import com.rankchord.nuwa.nativeapp.platform.PlatformAuthActivity
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.service.MarkdownExportOptions
import com.rankchord.nuwa.nativeapp.ui.components.AppUpdateDialog
import com.rankchord.nuwa.nativeapp.ui.components.ClassicWebViewIcons
import com.rankchord.nuwa.nativeapp.ui.components.ExportActionSheet
import com.rankchord.nuwa.nativeapp.ui.components.IncomingFileActionSheet
import com.rankchord.nuwa.nativeapp.ui.components.SelectiveRoundsExportSheet
import com.rankchord.nuwa.nativeapp.ui.components.prewarmMarkdownBlocks
import com.rankchord.nuwa.nativeapp.ui.components.trimFaviconMemoryCache
import com.rankchord.nuwa.nativeapp.ui.components.trimMarkdownMemoryCaches
import com.rankchord.nuwa.nativeapp.ui.screens.ChatScreen
import com.rankchord.nuwa.nativeapp.ui.screens.ContextMemorySheet
import com.rankchord.nuwa.nativeapp.ui.screens.MigrationPromptModal
import com.rankchord.nuwa.nativeapp.ui.screens.NuwaLaunch
import com.rankchord.nuwa.nativeapp.ui.screens.NuwaLaunchOverlay
import com.rankchord.nuwa.nativeapp.ui.screens.NuwaSignInReveal
import com.rankchord.nuwa.nativeapp.ui.screens.OnboardingScreen
import com.rankchord.nuwa.nativeapp.ui.screens.RankChordLoginSheet
import com.rankchord.nuwa.nativeapp.ui.screens.RankChordProfileSheet
import com.rankchord.nuwa.nativeapp.ui.screens.SettingsPage
import com.rankchord.nuwa.nativeapp.ui.screens.SettingsScreenDialog
import com.rankchord.nuwa.nativeapp.ui.screens.trimAvatarMemoryCache
import com.rankchord.nuwa.nativeapp.ui.theme.LocalNuwaPalette
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaBrandLogoImage
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaNativeTheme
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import com.rankchord.nuwa.nativeapp.viewmodel.TimelineProjection
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

/**
 * 模块职责：Nuwa Android 原生客户端单 Activity 宿主入口，负责 Compose 根视图挂载、沉浸式系统栏适配、
 * 外部文件/深链 Intent 分发、相机/相册/SAF 文档与 OAuth/迁移子 Activity 结果桥接，以及前后台生命周期持久化冲刷。
 * 调用链与依赖：持有宿主键控的 [ChatViewModel]，向下编排 [ChatScreen]、[OnboardingScreen]、[SettingsScreenDialog]
 * 等 Compose 界面，并通过 [PlatformAuthActivity]、[MigrationWebViewActivity]、[InAppBrowserHelper] 及 [NuwaSecretVault]
 * 对接平台能力。
 * 核心约束：
 * 1. 根返回键拦截必须在 `setContent` 前注册，确保无子浮层时调用 `moveTaskToBack(true)` 而非销毁 Activity，防止长文本流式生成中断。
 * 2. 生命周期 `onPause` 与 `onStop` 都将写入和 WAL 检查点交给后台队列，主线程无需等待。
 * 3. `onTrimMemory` 按系统内存压力分级裁剪 Markdown、缩略图、站点图标与角色头像内存缓存。
 */
class MainActivity : ComponentActivity() {
    private var restartForUiStyle = false

    private companion object {
        const val RESTART_FOR_UI_STYLE = "nuwa.restartForUiStyle"
    }

    /** Activity 作用域的主业务 ViewModel，注入 Markdown 与经典版图标预热回调。 */
    private val viewModel: ChatViewModel by viewModels {
        viewModelFactory {
            initializer {
                ChatViewModel(application, TimelineProjection(
                    warmMarkdown = ::prewarmMarkdownBlocks,
                    warmClassicIcons = { ClassicWebViewIcons.prewarm() },
                ))
            }
        }
    }

    /**
     * 初始化边到边窗口、根级防误退返回回调、ActivityResult 启动器集合与顶层 Compose 状态树，
     * 并在首帧绘制后调度启动后同步任务（余额、账号状态、更新检查与历史索引回填）。
     */
    override fun onCreate(savedInstanceState: Bundle?) {
        setTheme(R.style.Theme_NuwaNative)
        super.onCreate(savedInstanceState)
        // Establish the window geometry before the first Compose measurement. Theme
        // changes below only update system bar appearance.
        enableEdgeToEdge()
        // openUrl initializes Custom Tabs on demand. Browsing local history
        // should not start or hold a separate browser service.
        if (savedInstanceState?.getBoolean(RESTART_FOR_UI_STYLE) == true) {
            viewModel.applyUiStyleOnRestart()
        } else {
            handleIncomingIntent(intent, initial = true)
        }

        // Root Back handler (registered BEFORE setContent so Compose BackHandlers for drawers,
        // sheets, editors, and attachment panels take priority in LIFO order):
        // Mirrors legacy WebView MainActivity.setupBackNavigation() -> moveTaskToBack(true) so
        // pressing Back or accidentally triggering Android edge-swipe Back NEVER finishes MainActivity,
        // NEVER triggers ViewModel.onCleared(), and NEVER kills an active novel generation mid-stream!
        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                viewModel.flushPersistenceForBackground(blocking = false)
                moveTaskToBack(true)
            }
        })

        val coldLaunch = savedInstanceState == null && intent.action == Intent.ACTION_MAIN
        if (coldLaunch) {
            window.setBackgroundDrawableResource(R.color.nuwa_launch_background)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                // The view below already displays the same star. Fading a second
                // star through the system background would make it blink.
                splashScreen.setOnExitAnimationListener { it.remove() }
            }
            // Commit the rotation-invariant frame before the first expensive
            // Compose layout, so a portrait launcher can hand off immediately.
            val cover = View(this)
            cover.setBackgroundResource(R.drawable.nuwa_launch_window)
            setContentView(cover)
            cover.doOnPreDraw {
                cover.postOnAnimation {
                    if (!isFinishing && !isDestroyed) {
                        installContent(coldLaunch = true)
                    }
                }
            }
        } else {
            installContent(coldLaunch = false)
        }
    }

    private fun installContent(coldLaunch: Boolean) {
        setContent {
            val state by viewModel.uiState.collectAsState()
            val scope = rememberCoroutineScope()
            val dark = when (state.settings.themeMode) {
                ThemeMode.SYSTEM -> isSystemInDarkTheme()
                ThemeMode.LIGHT -> false
                ThemeMode.DARK -> true
            }

            // Keep screen awake while generating a long novel chapter (1:1 parity with legacy WebView, iOS & HarmonyOS).
            LaunchedEffect(state.isGenerating) {
                if (state.isGenerating) {
                    window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                } else {
                    window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
            }

            LaunchedEffect(dark) {
                enableEdgeToEdge(
                    statusBarStyle = if (dark) {
                        SystemBarStyle.dark(AndroidColor.TRANSPARENT)
                    } else {
                        SystemBarStyle.light(AndroidColor.TRANSPARENT, AndroidColor.TRANSPARENT)
                    },
                    navigationBarStyle = if (dark) {
                        SystemBarStyle.dark(AndroidColor.TRANSPARENT)
                    } else {
                        SystemBarStyle.light(AndroidColor.TRANSPARENT, AndroidColor.TRANSPARENT)
                    },
                )
            }

            // UI Modal States
            var settingsPage by rememberSaveable { mutableStateOf<SettingsPage?>(null) }
            // Observe the durable choice at the root, even if the sheet closed during the write.
            LaunchedEffect(state.pendingUiStyle) {
                if (state.pendingUiStyle == null) return@LaunchedEffect
                lifecycle.withResumed {
                    if (!restartForUiStyle && !isFinishing && !isDestroyed) {
                        restartForUiStyle = true
                        settingsPage = null
                        recreate()
                    }
                }
            }
            var showContextSheet by remember { mutableStateOf(false) }
            var showSelectiveExport by remember { mutableStateOf(false) }
            var showRankChordLogin by remember { mutableStateOf(false) }
            var showRankChordProfile by remember { mutableStateOf(false) }

            // Export sheet state: (sessionIds or null=all, title)
            var pendingExportSheet by remember { mutableStateOf<Pair<Set<String>?, String>?>(null) }
            var pendingStudioExportSheet by remember { mutableStateOf(false) }
            var exportBusyMode by remember { mutableStateOf<String?>(null) }
            var pendingSaveName by rememberSaveable { mutableStateOf<String?>(null) }
            var pendingCameraName by rememberSaveable { mutableStateOf<String?>(null) }

            // Activity Result Launchers
            val deepSeekAuthLauncher = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { res ->
                if (res.resultCode == Activity.RESULT_OK) {
                    val result = res.data
                    val stored = result?.getStringExtra(PlatformAuthActivity.KEY_PENDING_TOKEN).orEmpty()
                    val (token, plain) = NuwaSecretVault.decrypt(stored)
                    val label = result?.getStringExtra(PlatformAuthActivity.KEY_PENDING_LABEL).orEmpty()
                    val email = result?.getStringExtra(PlatformAuthActivity.KEY_PENDING_EMAIL).orEmpty()
                    if (token.isBlank() || plain) {
                        viewModel.showToast("无法读取本次登录凭据，请重新登录")
                    } else if (viewModel.completeDeepSeekPlatformLogin(token, label, email)) {
                        // Clean up any interrupted handoff from a previous client version.
                        getSharedPreferences(PlatformAuthActivity.AUTH_PREFS, Context.MODE_PRIVATE)
                            .edit().remove(PlatformAuthActivity.KEY_PENDING_TOKEN)
                            .remove(PlatformAuthActivity.KEY_PENDING_LABEL).apply()
                    }
                }
            }

            val migrationLauncher = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { res ->
                if (res.resultCode == Activity.RESULT_OK) {
                    viewModel.importPendingMigration(res.data?.getStringExtra(MigrationWebViewActivity.EXTRA_FILE_PATH))
                }
            }

            val photoPicker = rememberLauncherForActivityResult(ChatPhotoPicker) { uris ->
                if (uris.isNotEmpty()) viewModel.addAttachmentsFromUris(uris)
            }

            val docPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
                if (uris.isNotEmpty()) viewModel.addAttachmentsFromUris(uris)
            }

            val importFilePicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
                if (uri != null) viewModel.importFromUri(uri)
            }

            val createDocLauncher = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("*/*")) { uri ->
                val privateBackup = pendingSaveName?.matches(Regex("""nuwa-private-[0-9a-f-]{36}\.zip""")) == true
                val folder = File(cacheDir, if (privateBackup) "backups" else "exports")
                val src = pendingSaveName?.let { File(folder, File(it).name) }
                pendingSaveName = null
                if (uri == null) {
                    if (src != null) {
                        lifecycleScope.launch(Dispatchers.IO) { runCatching { src.delete() } }
                    }
                } else if (src?.isFile == true) {
                    viewModel.copyFileToUri(src, uri, deleteSourceAfter = true) { ok ->
                        viewModel.showToast(if (ok) "已保存到本机" else "保存失败，请重试")
                    }
                } else {
                    if (src != null) {
                        lifecycleScope.launch(Dispatchers.IO) { runCatching { src.delete() } }
                    }
                    viewModel.showToast("导出暂存文件已失效，请重新导出")
                }
            }

            val cameraLauncher = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { ok ->
                val file = pendingCameraName?.let { File(File(cacheDir, "camera"), File(it).name) }
                pendingCameraName = null
                if (ok && file != null && file.isFile && file.length() > 0) {
                    viewModel.addCameraPhoto(file)
                } else {
                    file?.delete()
                }
            }

            fun takeCameraPhoto() {
                val dir = File(cacheDir, "camera")
                var created: File? = null
                try {
                    check(dir.isDirectory || dir.mkdirs())
                    val file = File.createTempFile("cap_", ".jpg", dir)
                    created = file
                    pendingCameraName = file.name
                    cameraLauncher.launch(FileProvider.getUriForFile(this, "${packageName}.fileprovider", file))
                } catch (_: Exception) {
                    created?.delete()
                    pendingCameraName = null
                    viewModel.showToast("无法打开相机，请检查权限和可用空间")
                }
            }

            val audioPermLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
                if (granted) {
                    // User already lifted finger to tap the system permission dialog; never auto-start legacy recording.
                    viewModel.showToast(
                        if (state.settings.locale == AppLocale.EN_US) {
                            "Microphone permission granted. Hold to talk again."
                        } else {
                            "已获得麦克风权限，请再次按住说话"
                        }
                    )
                } else {
                    viewModel.showToast("需要麦克风权限才能使用语音输入")
                }
            }

            val cameraPermLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
                if (granted) {
                    takeCameraPhoto()
                } else {
                    viewModel.showToast("需要相机权限才能拍照")
                }
            }

            fun openUrl(url: String) {
                val trimmed = url.trim()
                if (trimmed.startsWith("mailto:", ignoreCase = true) &&
                    trimmed.length > 7 &&
                    !trimmed.startsWith("mailto://", ignoreCase = true)
                ) {
                    val mailUri = runCatching { Uri.parse("mailto:" + trimmed.substring(7)) }.getOrNull() ?: return
                    val opened = runCatching {
                        startActivity(Intent(Intent.ACTION_SENDTO, mailUri))
                        true
                    }.getOrElse {
                        runCatching {
                            startActivity(Intent(Intent.ACTION_VIEW, mailUri))
                            true
                        }.getOrDefault(false)
                    }
                    if (!opened) {
                        viewModel.showToast("未检测到可用的邮件应用")
                    }
                    return
                }
                InAppBrowserHelper.getInstance().openUrl(this, trimmed, dark)
            }

            fun launchMigration(clearSession: Boolean, forceReExport: Boolean) {
                val intent = Intent(this, MigrationWebViewActivity::class.java).apply {
                    putExtra(MigrationWebViewActivity.EXTRA_CLEAR_SESSION, clearSession)
                    putExtra(MigrationWebViewActivity.EXTRA_FORCE_RE_EXPORT, forceReExport)
                }
                migrationLauncher.launch(intent)
            }

            fun shareTempBytes(name: String, bytes: ByteArray, mime: String) {
                val cleanName = File(name).name
                lifecycleScope.launch {
                    val f = try {
                        withContext(Dispatchers.IO) {
                            val dir = File(cacheDir, "exports").apply { mkdirs() }
                            File(dir, cleanName).also { it.writeBytes(bytes) }
                        }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        viewModel.showToast("导出暂存文件写入失败，请检查可用空间")
                        return@launch
                    }
                    val share = viewModel.buildShareIntentForFile(f, mime)
                    startActivity(Intent.createChooser(share, "分享 $cleanName"))
                }
            }

            fun saveTempBytes(name: String, bytes: ByteArray) {
                val cleanName = File(name).name
                lifecycleScope.launch {
                    val f = try {
                        withContext(Dispatchers.IO) {
                            val dir = File(cacheDir, "exports").apply { mkdirs() }
                            File(dir, cleanName).also { it.writeBytes(bytes) }
                        }
                    } catch (e: CancellationException) {
                        throw e
                    } catch (_: Exception) {
                        viewModel.showToast("导出暂存文件写入失败，请检查可用空间")
                        return@launch
                    }
                    pendingSaveName = f.name
                    try {
                        createDocLauncher.launch(cleanName)
                    } catch (_: Exception) {
                        pendingSaveName = null
                        withContext(Dispatchers.IO) { runCatching { f.delete() } }
                        viewModel.showToast("无法打开系统文件保存器")
                    }
                }
            }

            NuwaNativeTheme(settings = state.settings) {
                Box(modifier = Modifier.fillMaxSize()) {
                val showOnboarding = !state.migratingLegacyData && !state.settings.hasActiveCredential && state.sessionCount == 0 && state.historyLoaded
                var launch by remember {
                    mutableStateOf(
                        if (coldLaunch && intent.action == Intent.ACTION_MAIN &&
                            android.animation.ValueAnimator.areAnimatorsEnabled()
                        ) NuwaLaunch(returning = state.settings.hasActiveCredential) else null
                    )
                }
                var leavingLogin by remember { mutableStateOf(false) }
                if (state.migratingLegacyData) {
                    val palette = LocalNuwaPalette.current
                    val prog = state.legacyMigrationProgress
                    val detailText = when (prog?.stage) {
                        "files" -> if (prog.filesTotal > 0) "正在迁移图片与文件附件（${prog.filesDone} / ${prog.filesTotal}）…" else "正在迁移本地附件…"
                        "sessions" -> if (prog.sessionsTotal > 0) "正在迁移历史对话（${prog.sessionsDone} / ${prog.sessionsTotal}）…" else "正在迁移历史对话…"
                        "vault" -> "正在核对并补全本地保险库备份…"
                        "settings" -> "正在继承账号与偏好设置…"
                        else -> "正在检测旧版数据，准备无损升级…"
                    }
                    Column(
                        modifier = Modifier
                            .fillMaxSize()
                            .background(palette.chatBackground)
                            .padding(horizontal = 32.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.Center,
                    ) {
                        NuwaBrandLogoImage(
                            contentDescription = "Nuwa",
                            modifier = Modifier.size(56.dp),
                        )
                        Spacer(modifier = Modifier.height(20.dp))
                        CircularProgressIndicator(
                            modifier = Modifier.size(28.dp),
                            strokeWidth = 2.6.dp,
                            color = palette.brand,
                        )
                        Spacer(modifier = Modifier.height(16.dp))
                        Text(
                            text = "正在无损升级本地数据",
                            fontSize = 18.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.labelPrimary,
                        )
                        Spacer(modifier = Modifier.height(8.dp))
                        Text(
                            text = detailText,
                            fontSize = 14.sp,
                            color = palette.labelSecondary,
                            textAlign = TextAlign.Center,
                        )
                        Spacer(modifier = Modifier.height(6.dp))
                        Text(
                            text = "请保持前台等待完成，旧版原始数据将只读保留",
                            fontSize = 12.5.sp,
                            color = palette.labelTertiary,
                            textAlign = TextAlign.Center,
                        )
                    }
                } else if (showOnboarding) {
                    SideEffect { leavingLogin = true }
                    OnboardingScreen(
                        viewModel = viewModel,
                        launch = launch,
                        onLaunchDeepSeekOAuth = {
                            deepSeekAuthLauncher.launch(Intent(this@MainActivity, PlatformAuthActivity::class.java))
                        },
                        onOpenUrl = ::openUrl,
                    )
                } else {
                    ChatScreen(
                        viewModel = viewModel,
                        launch = launch,
                        onOpenSettings = { settingsPage = it },
                        onOpenContextSheet = { showContextSheet = true },
                        onOpenRankChordLogin = { showRankChordLogin = true },
                        onOpenUrl = ::openUrl,
                        onRequestExportSessions = { ids, title -> pendingExportSheet = ids to title },
                        onShareSessionDirectly = { sessionId ->
                            scope.launch {
                                try {
                                    val (name, file) = viewModel.exportSessionsToTempZip(setOf(sessionId))
                                    val share = viewModel.buildShareIntentForFile(file, "application/zip")
                                    startActivity(Intent.createChooser(share, "分享 $name"))
                                } catch (e: Exception) {
                                    viewModel.showToast(e.message ?: "分享失败")
                                }
                            }
                        },
                        onPickCamera = {
                            if (ContextCompat.checkSelfPermission(this@MainActivity, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
                                takeCameraPhoto()
                            } else {
                                cameraPermLauncher.launch(Manifest.permission.CAMERA)
                            }
                        },
                        onPickGallery = {
                            try {
                                photoPicker.launch(Unit)
                            } catch (_: ActivityNotFoundException) {
                                viewModel.showToast(if (state.settings.locale == AppLocale.EN_US)
                                    "No photo gallery available" else "未找到可用的相册")
                            } catch (_: SecurityException) {
                                viewModel.showToast(if (state.settings.locale == AppLocale.EN_US)
                                    "Unable to open the photo gallery" else "无法打开系统相册，请检查权限")
                            }
                        },
                        onPickFiles = {
                            docPicker.launch(arrayOf("*/*"))
                        },
                        onStartHoldVoiceWithPermission = {
                            if (ContextCompat.checkSelfPermission(this@MainActivity, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                                // 录音启动时在 ViewModel 内捕获来源会话草稿键；迟到转写只回写原会话草稿（FL-22）。
                                viewModel.startHoldVoiceRecording(viewModel.uiState.value.settings)
                            } else {
                                audioPermLauncher.launch(Manifest.permission.RECORD_AUDIO)
                                false
                            }
                        },
                    )
                    if (leavingLogin) {
                        if (state.settings.hasActiveCredential && launch == null &&
                            android.animation.ValueAnimator.areAnimatorsEnabled()
                        ) {
                            NuwaSignInReveal { leavingLogin = false }
                        } else {
                            SideEffect { leavingLogin = false }
                        }
                    }
                }

                launch?.let { intro ->
                    if (state.pendingIncomingFile != null || state.historyLoadFailed ||
                        state.legacyMigrationProgress != null || state.showMigrationPrompt ||
                        state.showLegacyFreeUpgrade || state.pendingUpdate != null
                    ) {
                        LaunchedEffect(intro) { launch = null }
                    } else {
                        NuwaLaunchOverlay(intro, onboarding = showOnboarding, onFinish = { launch = null })
                    }
                }

                // Settings iOS-Style Slide-Up Sheet Drawer Overlay
                settingsPage?.takeUnless { showOnboarding }?.let { initialPage ->
                    SettingsScreenDialog(
                        viewModel = viewModel,
                        initialPage = initialPage,
                        onDismiss = { settingsPage = null },
                        onOpenRankChordLogin = { showRankChordLogin = true },
                        onOpenRankChordProfile = { showRankChordProfile = true },
                        onLaunchDeepSeekOAuth = {
                            deepSeekAuthLauncher.launch(Intent(this@MainActivity, PlatformAuthActivity::class.java))
                        },
                        onLaunchOneClickMigration = ::launchMigration,
                        onPickImportFile = {
                            importFilePicker.launch(arrayOf("application/zip", "application/json", "application/octet-stream", "*/*"))
                        },
                        onRequestExportAll = {
                            pendingExportSheet = null to "导出所有历史对话"
                        },
                        onRequestExportStudioAll = {
                            pendingStudioExportSheet = true
                        },
                        onSharePdf = { name, bytes -> shareTempBytes(name, bytes, "application/pdf") },
                        onSavePdf = { name, bytes -> saveTempBytes(name, bytes) },
                        onOpenUrl = ::openUrl,
                    )
                }
                }

                if (showContextSheet) {
                    ContextMemorySheet(
                        viewModel = viewModel,
                        onDismiss = { showContextSheet = false },
                        onOpenSelectiveExport = { showSelectiveExport = true },
                        onOpenMemorySettings = { settingsPage = SettingsPage.CHAT },
                    )
                }

                com.rankchord.nuwa.nativeapp.ui.screens.MemoryPermissionDialog(viewModel)

                if (showSelectiveExport && state.activeSession != null && state.activeTimeline != null) {
                    val rounds = remember(state.activeTimeline) {
                        // 选择性导出按用户原始提问/回答文本输出，不把助手开场白前缀混入用户发言。
                        ContextCompaction.contextRounds(state.activeTimeline!!.messages, attachOpeningGreeting = false)
                    }
                    SelectiveRoundsExportSheet(
                        rounds = rounds,
                        locale = state.settings.locale,
                        markdownOptions = MarkdownExportOptions.fromSettings(state.settings),
                        onMarkdownOptionsChange = viewModel::updateMarkdownExportOptions,
                        onShare = { picked, asMd ->
                            showSelectiveExport = false
                            scope.launch {
                                try {
                                    val (name, file) = viewModel.exportSelectedRoundsToTempFile(state.activeSession!!, picked, asMd)
                                    val share = viewModel.buildShareIntentForFile(file, if (asMd) "text/markdown" else "application/zip")
                                    startActivity(Intent.createChooser(share, "分享 $name"))
                                } catch (e: Exception) {
                                    viewModel.showToast(e.message ?: "导出失败")
                                }
                            }
                        },
                        onSave = { picked, asMd ->
                            showSelectiveExport = false
                            scope.launch {
                                try {
                                    val (name, file) = viewModel.exportSelectedRoundsToTempFile(state.activeSession!!, picked, asMd)
                                    pendingSaveName = file.name
                                    createDocLauncher.launch(name)
                                } catch (e: Exception) {
                                    viewModel.showToast(e.message ?: "导出失败")
                                }
                            }
                        },
                        onDismiss = { showSelectiveExport = false },
                    )
                }

                if (showRankChordLogin) {
                    RankChordLoginSheet(
                        viewModel = viewModel,
                        locale = state.settings.locale,
                        onDismiss = { showRankChordLogin = false },
                        onOpenUrl = ::openUrl,
                    )
                }

                if (showRankChordProfile && state.settings.rcUser != null) {
                    RankChordProfileSheet(
                        viewModel = viewModel,
                        user = state.settings.rcUser!!,
                        locale = state.settings.locale,
                        onDismiss = { showRankChordProfile = false },
                        onOpenUrl = ::openUrl,
                    )
                }

                if (state.showMigrationPrompt) {
                    MigrationPromptModal(
                        onOneClickMigrate = {
                            viewModel.dismissMigrationPrompt()
                            launchMigration(clearSession = false, forceReExport = false)
                        },
                        onUploadZip = {
                            viewModel.dismissMigrationPrompt()
                            importFilePicker.launch(arrayOf("application/zip", "application/json", "application/octet-stream", "*/*"))
                        },
                        onLater = viewModel::dismissMigrationPrompt,
                    )
                }

                pendingExportSheet?.let { (ids, title) ->
                    fun saveExport(asMarkdown: Boolean, privateBackup: Boolean) {
                        exportBusyMode = if (privateBackup) "backup" else "save"
                        scope.launch {
                            var stagedFile: File? = null
                            var launched = false
                            try {
                                val (name, file) = if (asMarkdown) {
                                    viewModel.exportSessionsToTempMarkdown(ids)
                                } else {
                                    viewModel.exportSessionsToTempZip(ids, localBackup = privateBackup)
                                }
                                stagedFile = file
                                pendingExportSheet = null
                                pendingSaveName = file.name
                                createDocLauncher.launch(name)
                                launched = true
                            } catch (e: CancellationException) {
                                throw e
                            } catch (e: Exception) {
                                pendingSaveName = null
                                viewModel.showToast(e.message ?: "导出失败")
                            } finally {
                                if (!launched && stagedFile != null) {
                                    val orphan = stagedFile
                                    lifecycleScope.launch(Dispatchers.IO) { runCatching { orphan.delete() } }
                                }
                                exportBusyMode = null
                            }
                        }
                    }
                    fun shareExport(asMarkdown: Boolean) {
                        exportBusyMode = "share"
                        scope.launch {
                            try {
                                val (name, file) = if (asMarkdown) {
                                    viewModel.exportSessionsToTempMarkdown(ids)
                                } else {
                                    viewModel.exportSessionsToTempZip(ids)
                                }
                                pendingExportSheet = null
                                val mime = if (asMarkdown) "text/markdown" else "application/zip"
                                val share = viewModel.buildShareIntentForFile(file, mime)
                                startActivity(Intent.createChooser(share, "分享 $name"))
                            } catch (e: CancellationException) {
                                throw e
                            } catch (e: Exception) {
                                viewModel.showToast(e.message ?: "导出失败")
                            } finally {
                                exportBusyMode = null
                            }
                        }
                    }
                    ExportActionSheet(
                        title = title,
                        subtitle = if (ids == null) "将所有历史对话导出为标准 DeepSeek/Nuwa v3 ZIP 备份包" else "将所选对话导出为标准 ZIP 备份包",
                        locale = state.settings.locale,
                        busyMode = exportBusyMode,
                        onShare = { shareExport(asMarkdown = false) },
                        onSave = { saveExport(asMarkdown = false, privateBackup = false) },
                        onLocalBackup = { saveExport(asMarkdown = false, privateBackup = true) },
                        supportsMarkdown = true,
                        markdownSubtitle = if (ids == null) "将所有历史对话导出为易阅读的 Markdown (.md) 文档" else "将所选对话导出为易阅读的 Markdown (.md) 文档",
                        onShareMarkdown = { shareExport(asMarkdown = true) },
                        onSaveMarkdown = { saveExport(asMarkdown = true, privateBackup = false) },
                        markdownOptions = MarkdownExportOptions.fromSettings(state.settings),
                        onMarkdownOptionsChange = viewModel::updateMarkdownExportOptions,
                        onDismiss = { pendingExportSheet = null },
                    )
                }

                if (pendingStudioExportSheet) {
                    ExportActionSheet(
                        title = "导出全部角色卡与世界书",
                        subtitle = "生成标准 .nuwa.json 完整备份包（包含全部角色卡、长期记忆、项目与世界书）",
                        locale = state.settings.locale,
                        busyMode = exportBusyMode,
                        onShare = {
                            exportBusyMode = "share"
                            scope.launch {
                                try {
                                    val (name, file) = viewModel.exportAllStudioDataToTempJson()
                                    pendingStudioExportSheet = false
                                    val share = viewModel.buildShareIntentForFile(file, "application/json")
                                    startActivity(Intent.createChooser(share, "分享 $name"))
                                } catch (e: CancellationException) {
                                    throw e
                                } catch (e: Exception) {
                                    viewModel.showToast(e.message ?: "导出角色与世界书失败")
                                } finally {
                                    exportBusyMode = null
                                }
                            }
                        },
                        onSave = {
                            exportBusyMode = "save"
                            scope.launch {
                                var stagedFile: File? = null
                                var launched = false
                                try {
                                    val (name, file) = viewModel.exportAllStudioDataToTempJson()
                                    stagedFile = file
                                    pendingStudioExportSheet = false
                                    pendingSaveName = file.name
                                    createDocLauncher.launch(name)
                                    launched = true
                                } catch (e: CancellationException) {
                                    throw e
                                } catch (e: Exception) {
                                    pendingSaveName = null
                                    viewModel.showToast(e.message ?: "导出角色与世界书失败")
                                } finally {
                                    if (!launched && stagedFile != null) {
                                        val orphan = stagedFile
                                        lifecycleScope.launch(Dispatchers.IO) { runCatching { orphan.delete() } }
                                    }
                                    exportBusyMode = null
                                }
                            }
                        },
                        onDismiss = { pendingStudioExportSheet = false },
                    )
                }

                state.pendingIncomingFile?.let { req ->
                    IncomingFileActionSheet(
                        request = req,
                        locale = state.settings.locale,
                        onAttachToChat = { viewModel.acceptPendingIncomingAsChatAttachment(req) },
                        onImportHistory = { viewModel.acceptPendingIncomingAsImport(req) },
                        onDismiss = { viewModel.dismissPendingIncomingFile(req) },
                    )
                }

                state.pendingUpdate?.let { updateInfo ->
                    AppUpdateDialog(
                        info = updateInfo,
                        downloading = state.downloadingUpdate,
                        progress = state.updateDownloadProgress,
                        onInstall = viewModel::installPendingUpdate,
                        onDismiss = viewModel::dismissUpdateDialog,
                    )
                }
            }
        }

        // Post past the first traversal. A pause cancels the wait for local startup,
        // while a request already handed to the ViewModel can finish across recreation.
        window.decorView.doOnPreDraw { root ->
            root.post {
                lifecycleScope.launch {
                    lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
                        viewModel.syncAfterStartup()
                    }
                }
            }
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        if (restartForUiStyle) outState.putBoolean(RESTART_FOR_UI_STYLE, true)
    }

    /** 回到前台时立即触发先前因磁盘锁或空间不足滞留的待重试会话写入。 */
    override fun onResume() {
        super.onResume()
        viewModel.retryPendingSaves()
    }

    /** 失去焦点（锁屏、切多任务、浮窗遮挡）时立即启动异步落盘与 WAL 检查点，抢在 `onStop` 前落入闪存。 */
    override fun onPause() {
        super.onPause()
        // Kick off non-blocking persistence + WAL flush immediately on pause (screen off / recents / overlay)
        // so writes are already committed to flash long before onStop() or aggressive OEM process kills.
        viewModel.flushPersistenceForBackground(blocking = false)
    }

    /** 完全退入后台时再次调度持久化，ViewModel 在主线程禁用同步等待。 */
    override fun onStop() {
        super.onStop()
        viewModel.flushPersistenceForBackground(blocking = true)
    }

    /** 响应系统低内存回调，按紧急程度分级释放 UI 渲染相关的内存缓存。 */
    @Suppress("DEPRECATION")
    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        when {
            // Includes UI_HIDDEN and every background urgency.
            level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL -> {
                trimMarkdownMemoryCaches(aggressive = true)
                viewModel.attachmentStore.trimThumbnailCache(aggressive = true)
                trimFaviconMemoryCache()
                trimAvatarMemoryCache()
            }
            level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_MODERATE -> {
                trimMarkdownMemoryCaches(aggressive = false)
                viewModel.attachmentStore.trimThumbnailCache(aggressive = false)
                trimFaviconMemoryCache()
            }
        }
    }

    /** SingleTop 模式下接收外部打开文件或系统分享的新 Intent。 */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIncomingIntent(intent)
    }

    /**
     * 安全解析外部 `ACTION_VIEW` 或 `ACTION_SEND` 传入的 URI，捕获畸形 Parcel 异常以防导出 Activity 崩溃。
     */
    private fun handleIncomingIntent(intent: Intent?, initial: Boolean = false) {
        if (intent == null) return
        val uri = try {
            when (intent.action) {
                Intent.ACTION_VIEW -> intent.data
                Intent.ACTION_SEND -> androidx.core.content.IntentCompat.getParcelableExtra(
                    intent, Intent.EXTRA_STREAM, Uri::class.java,
                )
                else -> null
            }
        } catch (_: RuntimeException) {
            // Invalid or mismatched parcels cannot take down an exported Activity.
            null
        }
        if (uri != null) {
            viewModel.handleIncomingExternalUri(uri, initial)
        }
    }
}
