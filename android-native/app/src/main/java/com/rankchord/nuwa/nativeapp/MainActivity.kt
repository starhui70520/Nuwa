package com.rankchord.nuwa.nativeapp

import android.Manifest
import android.app.Activity
import android.content.ComponentCallbacks2
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color as AndroidColor
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.PickVisualMediaRequest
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
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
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
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.ThemeMode
import com.rankchord.nuwa.nativeapp.platform.InAppBrowserHelper
import com.rankchord.nuwa.nativeapp.platform.MigrationWebViewActivity
import com.rankchord.nuwa.nativeapp.platform.PlatformAuthActivity
import com.rankchord.nuwa.nativeapp.service.ContextCompaction
import com.rankchord.nuwa.nativeapp.ui.components.AppUpdateDialog
import com.rankchord.nuwa.nativeapp.ui.components.ExportActionSheet
import com.rankchord.nuwa.nativeapp.ui.components.IncomingFileActionSheet
import com.rankchord.nuwa.nativeapp.ui.components.SelectiveRoundsExportSheet
import com.rankchord.nuwa.nativeapp.ui.components.trimFaviconMemoryCache
import com.rankchord.nuwa.nativeapp.ui.components.trimMarkdownMemoryCaches
import com.rankchord.nuwa.nativeapp.ui.screens.ChatScreen
import com.rankchord.nuwa.nativeapp.ui.screens.ContextMemorySheet
import com.rankchord.nuwa.nativeapp.ui.screens.MigrationPromptModal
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
import kotlinx.coroutines.launch
import java.io.File

class MainActivity : ComponentActivity() {
    private val viewModel: ChatViewModel by viewModels()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        InAppBrowserHelper.getInstance().init(applicationContext)
        handleIncomingIntent(intent)

        setContent {
            val state by viewModel.uiState.collectAsState()
            val scope = rememberCoroutineScope()
            val dark = when (state.settings.themeMode) {
                ThemeMode.SYSTEM -> isSystemInDarkTheme()
                ThemeMode.LIGHT -> false
                ThemeMode.DARK -> true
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
            var settingsPage by remember { mutableStateOf<SettingsPage?>(null) }
            var showContextSheet by remember { mutableStateOf(false) }
            var showSelectiveExport by remember { mutableStateOf(false) }
            var showRankChordLogin by remember { mutableStateOf(false) }
            var showRankChordProfile by remember { mutableStateOf(false) }

            // Export sheet state: (sessionIds or null=all, title)
            var pendingExportSheet by remember { mutableStateOf<Pair<Set<String>?, String>?>(null) }
            var exportBusyMode by remember { mutableStateOf<String?>(null) }
            var pendingSaveSourceFile by remember { mutableStateOf<File?>(null) }
            var pendingCameraFile by remember { mutableStateOf<File?>(null) }

            // Activity Result Launchers
            val deepSeekAuthLauncher = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { res ->
                if (res.resultCode == Activity.RESULT_OK) {
                    val p = getSharedPreferences(PlatformAuthActivity.AUTH_PREFS, Context.MODE_PRIVATE)
                    val token = p.getString(PlatformAuthActivity.KEY_PENDING_TOKEN, "").orEmpty()
                    val label = p.getString(PlatformAuthActivity.KEY_PENDING_LABEL, "").orEmpty()
                    p.edit().remove(PlatformAuthActivity.KEY_PENDING_TOKEN).remove(PlatformAuthActivity.KEY_PENDING_LABEL).apply()
                    if (token.isNotBlank()) {
                        viewModel.completeDeepSeekPlatformLogin(token, label)
                    }
                }
            }

            val migrationLauncher = rememberLauncherForActivityResult(ActivityResultContracts.StartActivityForResult()) { res ->
                if (res.resultCode == Activity.RESULT_OK) {
                    val p = getSharedPreferences(MigrationWebViewActivity.PREFS_NAME, Context.MODE_PRIVATE)
                    val path = res.data?.getStringExtra(MigrationWebViewActivity.EXTRA_FILE_PATH)
                        ?: p.getString(MigrationWebViewActivity.KEY_PENDING_PATH, null)
                    p.edit().remove(MigrationWebViewActivity.KEY_PENDING_PATH).remove(MigrationWebViewActivity.KEY_PENDING_NAME).apply()
                    if (!path.isNullOrBlank()) {
                        val file = File(path)
                        if (file.exists()) {
                            viewModel.importFromLocalFile(file, fromOneClickMigration = true)
                        }
                    }
                }
            }

            val photoPicker = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(10)) { uris ->
                if (uris.isNotEmpty()) viewModel.addAttachmentsFromUris(uris)
            }

            val docPicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
                if (uris.isNotEmpty()) viewModel.addAttachmentsFromUris(uris)
            }

            val importFilePicker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
                if (uri != null) viewModel.importFromUri(uri)
            }

            val createDocLauncher = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("*/*")) { uri ->
                val src = pendingSaveSourceFile
                pendingSaveSourceFile = null
                if (uri != null && src != null) {
                    viewModel.copyFileToUri(src, uri) { ok ->
                        viewModel.showToast(if (ok) "已保存到本机" else "保存失败，请重试")
                    }
                }
            }

            val cameraLauncher = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { ok ->
                val file = pendingCameraFile
                pendingCameraFile = null
                if (ok && file != null && file.exists()) {
                    viewModel.addCameraPhoto(file)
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
                    val dir = File(cacheDir, "camera").apply { mkdirs() }
                    val file = File(dir, "cap_${System.currentTimeMillis()}.jpg")
                    pendingCameraFile = file
                    val uri = FileProvider.getUriForFile(this, "${packageName}.fileprovider", file)
                    cameraLauncher.launch(uri)
                } else {
                    viewModel.showToast("需要相机权限才能拍照")
                }
            }

            fun openUrl(url: String) {
                InAppBrowserHelper.getInstance().openUrl(this, url, dark)
            }

            fun launchMigration(clearSession: Boolean, forceReExport: Boolean) {
                val intent = Intent(this, MigrationWebViewActivity::class.java).apply {
                    putExtra(MigrationWebViewActivity.EXTRA_CLEAR_SESSION, clearSession)
                    putExtra(MigrationWebViewActivity.EXTRA_FORCE_RE_EXPORT, forceReExport)
                }
                migrationLauncher.launch(intent)
            }

            fun shareTempBytes(name: String, bytes: ByteArray, mime: String) {
                val dir = File(cacheDir, "exports").apply { mkdirs() }
                val f = File(dir, name)
                f.writeBytes(bytes)
                val share = viewModel.buildShareIntentForFile(f, mime)
                startActivity(Intent.createChooser(share, "分享 $name"))
            }

            fun saveTempBytes(name: String, bytes: ByteArray) {
                val dir = File(cacheDir, "exports").apply { mkdirs() }
                val f = File(dir, name)
                f.writeBytes(bytes)
                pendingSaveSourceFile = f
                createDocLauncher.launch(name)
            }

            NuwaNativeTheme(settings = state.settings) {
                Box(modifier = Modifier.fillMaxSize()) {
                val showOnboarding = !state.migratingLegacyData && !state.settings.hasActiveCredential && state.sessionCount == 0 && state.historyLoaded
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
                    OnboardingScreen(
                        viewModel = viewModel,
                        onLaunchDeepSeekOAuth = {
                            deepSeekAuthLauncher.launch(Intent(this@MainActivity, PlatformAuthActivity::class.java))
                        },
                        onOpenUrl = ::openUrl,
                    )
                } else {
                    ChatScreen(
                        viewModel = viewModel,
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
                                val dir = File(cacheDir, "camera").apply { mkdirs() }
                                val file = File(dir, "cap_${System.currentTimeMillis()}.jpg")
                                pendingCameraFile = file
                                val uri = FileProvider.getUriForFile(this@MainActivity, "${packageName}.fileprovider", file)
                                cameraLauncher.launch(uri)
                            } else {
                                cameraPermLauncher.launch(Manifest.permission.CAMERA)
                            }
                        },
                        onPickGallery = {
                            photoPicker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly))
                        },
                        onPickFiles = {
                            docPicker.launch(arrayOf("*/*"))
                        },
                        onStartHoldVoiceWithPermission = {
                            if (ContextCompat.checkSelfPermission(this@MainActivity, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                                viewModel.speechService.startRecording(
                                    settings = viewModel.uiState.value.settings,
                                    onTranscript = { viewModel.sendHoldVoiceTranscript(it) },
                                    onError = { viewModel.showToast(it) },
                                    holdToTalk = true,
                                )
                                true
                            } else {
                                audioPermLauncher.launch(Manifest.permission.RECORD_AUDIO)
                                false
                            }
                        },
                    )
                }

                // Settings iOS-Style Slide-Up Sheet Drawer Overlay
                settingsPage?.let { initialPage ->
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
                    )
                }

                if (showSelectiveExport && state.activeSession != null && state.activeTimeline != null) {
                    val rounds = remember(state.activeTimeline) {
                        ContextCompaction.contextRounds(state.activeTimeline!!.messages)
                    }
                    SelectiveRoundsExportSheet(
                        rounds = rounds,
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
                                    pendingSaveSourceFile = file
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
                    ExportActionSheet(
                        title = title,
                        subtitle = if (ids == null) "将所有历史对话导出为标准 DeepSeek/Nuwa v3 ZIP 备份包" else "将所选对话导出为标准 ZIP 备份包",
                        locale = state.settings.locale,
                        busyMode = exportBusyMode,
                        onShare = {
                            exportBusyMode = "share"
                            scope.launch {
                                try {
                                    val (name, file) = viewModel.exportSessionsToTempZip(ids)
                                    pendingExportSheet = null
                                    val share = viewModel.buildShareIntentForFile(file, "application/zip")
                                    startActivity(Intent.createChooser(share, "分享 $name"))
                                } catch (e: Exception) {
                                    viewModel.showToast(e.message ?: "导出失败")
                                } finally {
                                    exportBusyMode = null
                                }
                            }
                        },
                        onSave = {
                            exportBusyMode = "save"
                            scope.launch {
                                try {
                                    val (name, file) = viewModel.exportSessionsToTempZip(ids)
                                    pendingExportSheet = null
                                    pendingSaveSourceFile = file
                                    createDocLauncher.launch(name)
                                } catch (e: Exception) {
                                    viewModel.showToast(e.message ?: "导出失败")
                                } finally {
                                    exportBusyMode = null
                                }
                            }
                        },
                        onDismiss = { pendingExportSheet = null },
                    )
                }

                state.pendingIncomingFile?.let { req ->
                    IncomingFileActionSheet(
                        request = req,
                        onAttachToChat = viewModel::acceptPendingIncomingAsChatAttachment,
                        onImportHistory = viewModel::acceptPendingIncomingAsImport,
                        onDismiss = viewModel::dismissPendingIncomingFile,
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
    }

    override fun onResume() {
        super.onResume()
        viewModel.onForeground()
    }

    override fun onStop() {
        super.onStop()
        viewModel.flushPersistenceForBackground(blocking = true)
    }

    @Suppress("DEPRECATION")
    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        when {
            level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL ||
                level >= ComponentCallbacks2.TRIM_MEMORY_COMPLETE ||
                level == ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN -> {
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

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleIncomingIntent(intent)
    }

    private fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        val uri: Uri? = when (intent.action) {
            Intent.ACTION_VIEW -> intent.data
            Intent.ACTION_SEND -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(Intent.EXTRA_STREAM)
                }
            }
            else -> null
        }
        if (uri != null) {
            viewModel.handleIncomingExternalUri(uri)
        }
    }
}
