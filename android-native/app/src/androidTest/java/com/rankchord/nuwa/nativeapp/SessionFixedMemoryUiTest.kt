package com.rankchord.nuwa.nativeapp

import android.Manifest
import android.accessibilityservice.AccessibilityServiceInfo
import android.app.Application
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.ViewConfiguration
import android.view.WindowManager
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import androidx.activity.compose.setContent
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.lifecycle.ViewModelProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.rankchord.nuwa.nativeapp.data.HistoryCleanup
import com.rankchord.nuwa.nativeapp.data.HistoryStorage
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.CharacterCard
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FixedMemory
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.SessionCreationBinding
import com.rankchord.nuwa.nativeapp.model.SessionRoleMode
import com.rankchord.nuwa.nativeapp.model.ThemeMode
import com.rankchord.nuwa.nativeapp.model.UiStyle
import com.rankchord.nuwa.nativeapp.service.WebSearchProvider
import com.rankchord.nuwa.nativeapp.ui.screens.ChatScreen
import com.rankchord.nuwa.nativeapp.ui.screens.ContextMemorySheet
import com.rankchord.nuwa.nativeapp.ui.screens.SettingsPage
import com.rankchord.nuwa.nativeapp.ui.screens.SettingsScreenDialog
import com.rankchord.nuwa.nativeapp.ui.theme.NuwaNativeTheme
import com.rankchord.nuwa.nativeapp.viewmodel.ChatViewModel
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.UUID

/** Real taps and holds, local-only attachments and a temporary session in the offline scale lab. */
@RunWith(AndroidJUnit4::class)
class SessionFixedMemoryUiTest {
    private val runner = InstrumentationRegistry.getInstrumentation()
    private val app get() = runner.targetContext.applicationContext as Application
    private val ui by lazy { runner.uiAutomation }
    private lateinit var model: ChatViewModel
    private lateinit var activity: MainActivity
    private val sessionId = UUID.randomUUID().toString()
    private val card = CharacterCard(name = "林澈", persona = "A test character.")
    private val user = "Keep the blue lamp lit."
    private val first = "I can see the path."
    private val last = "Use the east gate."
    private val meeting = "明早九点，在图书馆南门。"
    private val misspelled = "沈枝会提前到。"
    private val privateThought = "Hidden thought 941"
    private val title = "Gate notes"
    private val summary = "The gate opens at dusk."
    private val pins get() = model.uiState.value.activeSession?.fixedMemories.orEmpty()
    private fun label(zh: String, en: String) = if (model.uiState.value.settings.locale == AppLocale.EN_US) en else zh

    private fun await(name: String, test: () -> Boolean) {
        val end = SystemClock.elapsedRealtime() + 15_000
        while (!test()) {
            check(SystemClock.elapsedRealtime() < end) { "Timed out waiting for $name" }
            SystemClock.sleep(60)
        }
    }

    private fun find(matches: (AccessibilityNodeInfo) -> Boolean): AccessibilityNodeInfo? {
        if (Build.VERSION.SDK_INT >= 34) ui.clearCache()
        fun search(node: AccessibilityNodeInfo): AccessibilityNodeInfo? {
            if (node.packageName?.toString() != app.packageName) return null
            if (node.isVisibleToUser && matches(node) && node.refresh() && node.isVisibleToUser && matches(node)) return node
            for (i in 0 until node.childCount) {
                val child = node.getChild(i) ?: continue
                if (Build.VERSION.SDK_INT < 34 && !child.refresh()) continue
                search(child)?.let { return it }
            }
            return null
        }
        return ui.rootInActiveWindow?.takeIf { it.refresh() }?.let(::search)
    }

    private fun node(text: String, scroll: Boolean = false, editable: Boolean = false): AccessibilityNodeInfo {
        var nextScroll = SystemClock.elapsedRealtime() + 600
        var hit: AccessibilityNodeInfo? = null
        await(text) {
            hit = find {
                if (editable) it.isEditable && it.text?.contains(text) == true
                else !it.isEditable && (it.text?.toString() == text || it.contentDescription?.toString() == text)
            }
            if (hit == null && scroll && SystemClock.elapsedRealtime() > nextScroll) {
                val action = AccessibilityNodeInfo.ACTION_SCROLL_FORWARD
                find { n -> n.isScrollable && n.actionList.any { it.id == action } }?.performAction(action)
                nextScroll = SystemClock.elapsedRealtime() + 550
            }
            hit != null
        }
        return checkNotNull(hit)
    }

    private fun click(text: String, scroll: Boolean = false) {
        stage("click $text")
        var target = node(text, scroll)
        while (!target.isClickable) target = checkNotNull(target.parent) { "No clickable parent for $text" }
        check(target.packageName?.toString() == app.packageName && target.isVisibleToUser && target.isEnabled)
        check(target.performAction(AccessibilityNodeInfo.ACTION_CLICK)) { "Could not click $text" }
    }

    private fun hold(text: String, scroll: Boolean = false, longPress: Boolean = true) {
        stage(if (longPress) "hold $text" else "tap $text")
        // Re-resolve after the editor closes. Its text may match the message behind it during dismissal.
        SystemClock.sleep(350)
        if (scroll) {
            node(text, scroll = true).performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_SHOW_ON_SCREEN.id)
            SystemClock.sleep(650)
        }
        val target = node(text, scroll)
        check(target.packageName?.toString() == app.packageName && target.isVisibleToUser)
        val bounds = Rect().also { target.getBoundsInScreen(it) }
        stage("bounds $bounds")
        check(!bounds.isEmpty && ui.rootInActiveWindow?.packageName?.toString() == app.packageName)
        val down = SystemClock.uptimeMillis()
        fun event(action: Int) {
            val touch = MotionEvent.obtain(down, SystemClock.uptimeMillis(), action,
                bounds.exactCenterX(), bounds.exactCenterY(), 0)
            try {
                touch.source = InputDevice.SOURCE_TOUCHSCREEN
                check(ui.injectInputEvent(touch, true))
            } finally {
                touch.recycle()
            }
        }
        event(MotionEvent.ACTION_DOWN)
        try {
            SystemClock.sleep(if (longPress) ViewConfiguration.getLongPressTimeout().toLong() + 300 else 60)
        } finally {
            event(MotionEvent.ACTION_UP)
        }
    }

    private fun stage(name: String) {
        if (InstrumentationRegistry.getArguments().getString("memoryDebug") == "true") {
            runner.sendStatus(2, Bundle().apply { putString("memoryStage", name) })
        }
    }

    private fun preview(name: String) {
        if (InstrumentationRegistry.getArguments().getString("memoryPreview") != "true") return
        SystemClock.sleep(500)
        check(ui.rootInActiveWindow?.packageName?.toString() == app.packageName)
        check(model.uiState.value.activeSessionId == sessionId)
        stage("preview $name")
        SystemClock.sleep(2_500)
    }

    private fun seed(store: HistoryStorage, character: Boolean, summarized: Boolean = true) {
        fun file(name: String) = store.attachments.saveBytes("$sessionId $name".toByteArray(), name, "text/plain")
        val question = ChatMessage(id = "q", role = "user", content = if (summarized) user else "明早和谁在哪儿碰面？",
            selectedChildId = "a", files = if (summarized) listOf(file("lamp-rules.txt")) else emptyList())
        val body = if (summarized) "$first\n\n$last" else "$meeting\n\n$misspelled"
        val answer = ChatMessage(id = "a", parentId = "q", role = "assistant", content = body,
            blocks = listOf(ReplyBlock.Thinking(text = privateThought), ReplyBlock.Text(text = body)))
        val other = ChatMessage(id = "b", parentId = "q", selectedChildId = "c", role = "assistant", content = "Alternative")
        val hidden = ChatMessage(id = "c", parentId = "b", selectedChildId = "d", role = "user",
            content = "A different branch", files = listOf(file("other-rules.txt")))
        val end = ChatMessage(id = "d", parentId = "c", role = "assistant", content = "Other path")
        val span = CompactionSpan(id = "s", startMessageId = "q", endMessageId = "a", title = title, summary = summary,
            coveredRounds = 1, originalTokensEstimate = 100, summaryTokensEstimate = 10)
        val session = ChatSession(id = sessionId, title = if (summarized) "Memory lab" else "图书馆之约", rootMessageId = "q",
            messages = listOf(question, answer, other, hidden, end), compactions = if (summarized) listOf(span) else null)
        runBlocking {
            store.persistence.runSerializedMutation {
                store.db.saveSession(session, updateSearchIndex = false)
                if (character) {
                    store.knowledgeDb.upsertCharacter(card)
                    store.knowledgeDb.saveSessionBinding(SessionCreationBinding(
                        sessionId, SessionRoleMode.CHARACTER_CHAT, characterId = card.id))
                }
            }
        }
    }

    private fun display(character: Boolean) {
        activity = runner.startActivitySync(Intent(app, MainActivity::class.java).addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)) as MainActivity
        runner.runOnMainSync {
            activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            activity.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
            model = ViewModelProvider(activity)[ChatViewModel::class.java]
        }
        await("catalog") { model.uiState.value.historyLoaded }
        runner.runOnMainSync { model.selectSession(sessionId) }
        await("visible branch") {
            model.uiState.value.activeTimeline?.messages?.map { it.id } == listOf("q", "a") &&
                (!character || model.creationStudioState.value.activeBinding(sessionId)?.characterId == card.id)
        }
        val theme = model.uiState.value.settings.copy(
            uiStyle = if (character) UiStyle.CLASSIC else UiStyle.MODERN,
            themeMode = if (character) ThemeMode.DARK else ThemeMode.LIGHT,
            useClassicTextViewForThemeFont = character,
        )
        // Mount the production screens directly to avoid onboarding and any persistent credential changes.
        runner.runOnMainSync {
            activity.setContent {
                var sheet by remember { mutableStateOf(false) }
                var settingsPage by remember { mutableStateOf<SettingsPage?>(null) }
                NuwaNativeTheme(theme) {
                    ChatScreen(model, onOpenSettings = { settingsPage = it }, onOpenContextSheet = { sheet = true },
                        onOpenRankChordLogin = {}, onOpenUrl = {}, onRequestExportSessions = { _, _ -> },
                        onShareSessionDirectly = {}, onPickCamera = {}, onPickGallery = {}, onPickFiles = {})
                    if (sheet) ContextMemorySheet(model, onDismiss = { sheet = false },
                        onOpenSelectiveExport = {}, onOpenMemorySettings = {})
                    settingsPage?.let {
                        SettingsScreenDialog(model, it, onDismiss = { settingsPage = null },
                            onOpenRankChordLogin = {}, onOpenRankChordProfile = {}, onLaunchDeepSeekOAuth = {},
                            onLaunchOneClickMigration = { _, _ -> }, onPickImportFile = {},
                            onRequestExportAll = {}, onSharePdf = { _, _ -> }, onSavePdf = { _, _ -> }, onOpenUrl = {})
                    }
                }
            }
        }
    }

    private fun exercise(character: Boolean) {
        assumeTrue(app.packageName == "com.rankchord.nuwa.scalelab")
        check(app.checkSelfPermission(Manifest.permission.INTERNET) == PackageManager.PERMISSION_DENIED)
        val store = HistoryStorage.get(app)
        try {
            seed(store, character)
            display(character)
            val save = label("保存", "Save")
            val cancel = label("取消", "Cancel")
            val remember = label("必须记住", "Always remember")
            val edit = label("编辑固定记忆", "Edit memory")

            hold(last)
            node(remember)
            if (character) preview("roleplay")
            click(remember)
            val answer = node(last, editable = true).text.toString()
            assertFalse(answer.contains(privateThought))
            assertEquals(!character, answer.contains(first))
            click(save)
            await("assistant pin") { pins.singleOrNull()?.sourceMessageIds == listOf("a") }
            assertEquals(answer, pins.single().text)
            assertEquals(FixedMemory.MESSAGE, pins.single().kind)

            hold(last)
            click(edit)
            node(last, editable = true)
            click(cancel)
            assertEquals(1, pins.size)

            hold(user)
            click(remember)
            node(user, editable = true)
            click(save)
            await("user pin") { pins.any { it.sourceMessageIds == listOf("q") && it.text == user } }

            // Character mode hides the timeline divider. Its summaries live in the same session sheet.
            if (!character) {
                hold(title)
                node(summary, editable = true)
                click(save)
                await("summary card pin") { pins.any { it.sourceSpanId == "s" && it.text == summary } }
            }

            click(label("会话设置与记忆", "Chat settings and memory"))
            // A full-page scroll during the sheet's entrance can skip the first visible controls.
            node(label("会话设置", "Chat Settings"))
            ui.waitForIdle(350, 5_000)
            val wasAutomatic = model.automaticFixedRules.value
            if (!wasAutomatic) {
                click(label("自动提炼规则", "Auto-extract rules"), scroll = true)
                node(label("开启自动提炼规则？", "Auto-extract rules?"))
                click(cancel)
                assertFalse(model.automaticFixedRules.value)
            }
            val memories = label("固定记忆", "Pinned memories")
            click(memories, scroll = true)
            ui.waitForIdle(350, 5_000)
            if (!character) preview("settings")
            click(label("提炼已有规则", "Extract from files"), scroll = true)
            node("lamp-rules.txt")
            assertTrue(find { it.text?.contains("other-rules.txt") == true } == null)
            click(cancel)
            assertEquals(wasAutomatic, model.automaticFixedRules.value)
            assertFalse(pins.any { it.kind == FixedMemory.RULE })

            click(user, scroll = true)
            val field = node(user, editable = true)
            check(field.performAction(AccessibilityNodeInfo.ACTION_CLICK))
            val updated = "The blue lamp stays on at dusk."
            check(field.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, updated)
            }))
            node(updated, editable = true)
            if (!character) {
                stage("rotate")
                runner.runOnMainSync { activity.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE }
                await("landscape") { activity.resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE }
                node(updated, editable = true)
            }
            click(save)
            await("settings edit") { pins.any { it.sourceMessageIds == listOf("q") && it.text == updated } }

            if (character) {
                node(title, scroll = true)
                preview("summaries")
                hold(title, scroll = true)
                node(summary, editable = true)
                click(save)
                await("roleplay summary pin") { pins.any { it.sourceSpanId == "s" && it.text == summary } }
            }
            assertEquals(3, pins.size)
            assertFalse(pins.any { it.text.contains(privateThought) })
            assertEquals(user, model.uiState.value.activeTimeline?.messages?.first()?.content)
            await("durable memory edits") { store.db.loadSession(sessionId)?.fixedMemories == pins }
        } finally {
            closeFixture(store, character)
        }
    }

    private fun closeFixture(store: HistoryStorage, character: Boolean) {
        if (::activity.isInitialized) {
            runner.runOnMainSync { activity.finishAndRemoveTask() }
            await("activity shutdown") { activity.isDestroyed }
        }
        runBlocking {
            store.persistence.runSerializedMutation {
                store.db.deleteSession(sessionId)
                store.persistence.markDeleted(setOf(sessionId))
                HistoryCleanup.recover(store.db, store.knowledgeDb, store.attachments, store.searchIndex)
                if (character) store.knowledgeDb.deleteCharacter(card.id)
            }
        }
    }

    private fun inReplyLab(test: () -> Unit) {
        val offline = app.packageName == "com.rankchord.nuwa.scalelab" &&
            app.checkSelfPermission(Manifest.permission.INTERNET) == PackageManager.PERMISSION_DENIED
        assumeTrue(offline || app.packageName == "com.rankchord.nuwa.replylab")
        val originalFlags = ui.serviceInfo.flags
        try {
            ui.serviceInfo = ui.serviceInfo.apply {
                flags = flags or AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS
            }
            test()
        } finally {
            ui.serviceInfo = ui.serviceInfo.apply { flags = originalFlags }
        }
    }

    private fun rotateEditor(landscape: Boolean) {
        runner.runOnMainSync {
            activity.requestedOrientation = if (landscape) ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
                else ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
        }
        val expected = if (landscape) Configuration.ORIENTATION_LANDSCAPE else Configuration.ORIENTATION_PORTRAIT
        await("editor rotation") { activity.resources.configuration.orientation == expected }
    }

    private fun visibleKeyboard(): Rect? {
        val wide = activity.resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE
        return ui.windows.firstOrNull { it.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD }
            ?.let { Rect().also(it::getBoundsInScreen) }
            ?.takeIf { it.top > 0 && !it.isEmpty && (it.width() > it.bottom) == wide }
    }

    private fun awaitEditorKeyboard(): Rect {
        await("soft keyboard after rotation") { visibleKeyboard() != null }
        ui.waitForIdle(350, 5_000)
        return checkNotNull(visibleKeyboard())
    }

    private fun returnToChatPortrait() {
        // The data update precedes dismissal. Don't rotate the chat behind the closing dialog.
        await("reply editor dismissal") {
            ui.windows.none { it.type == AccessibilityWindowInfo.TYPE_INPUT_METHOD } &&
                ui.rootInActiveWindow?.packageName?.toString() == app.packageName &&
                find { it.isEditable && it.text?.contains(meeting) == true } == null
        }
        ui.waitForIdle(350, 5_000)
        rotateEditor(landscape = false)
    }

    private fun checkReplyField(expected: String, caret: Int) {
        val keyboard = awaitEditorKeyboard()
        val focused = node(expected, editable = true)
        assertTrue(focused.isFocused)
        assertEquals(expected, focused.text.toString())
        assertEquals(caret, focused.textSelectionStart)
        assertEquals(caret, focused.textSelectionEnd)
        val bounds = Rect().also(focused::getBoundsInScreen)
        val save = Rect().also(node(label("保存", "Save"))::getBoundsInScreen)
        stage("editor field $bounds selection=$caret save=$save keyboard=$keyboard")
        assertTrue(bounds.height() >= (40 * app.resources.displayMetrics.density).toInt())
        assertTrue("Reply hidden by the keyboard", bounds.bottom <= keyboard.top + 1)
        assertFalse("Save behind keyboard", keyboard.contains(save.centerX(), save.centerY()))
    }

    private fun replyTools(character: Boolean) = inReplyLab {
        val store = HistoryStorage.get(app)
        val updated = "沈栀会提前到。"
        val mode = if (character) "character" else "regular"
        fun reply() = model.uiState.value.activeSession?.visibleMessages()?.lastOrNull()
        try {
            seed(store, character, summarized = false)
            display(character)
            val save = label("保存", "Save")
            val edited = label("已编辑", "Edited")
            val edit = label("编辑回复", "Edit reply")
            val search = label("智能搜索", "Search")
            hold(misspelled)
            node(edit, scroll = true)
            preview("$mode-menu")
            click(edit)
            val field = node(misspelled, editable = true)
            assertTrue(field.text.toString().contains(meeting))
            assertFalse(field.text.toString().contains(privateThought))
            preview("$mode-editor")
            check(field.performAction(AccessibilityNodeInfo.ACTION_CLICK))
            val draft = "$meeting\n\n$updated"
            check(field.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, draft)
            }))
            await("focused reply draft") { node(updated, editable = true).isFocused }
            preview("$mode-before-rotation")
            rotateEditor(landscape = true)
            preview("landscape-editor")
            checkReplyField(draft, draft.length)
            runner.sendKeyDownUpSync(KeyEvent.KEYCODE_1)
            node(updated + "1", editable = true)
            preview("$mode-landscape-typed")
            runner.sendKeyDownUpSync(KeyEvent.KEYCODE_DEL)
            await("landscape edit retained") { node(updated, editable = true).text.toString() == draft }
            // Accessibility ACTION_CLICK bypasses an overlapping keyboard. Tap the actual pixels.
            hold(save, longPress = false)
            await("edited session and original") {
                reply()?.id == "a" && reply()?.replyEdit?.original == "$meeting\n\n$misspelled" &&
                    reply()?.fullTextContent == "$meeting\n\n$updated" && !model.uiState.value.isGenerating
            }
            await("disk has corrected reply") { store.db.loadSession(sessionId)?.visibleMessages()?.lastOrNull() == reply() }
            returnToChatPortrait()
            node(updated)
            node(edited)
            preview("$mode-edited")
            click(edited)
            preview("$mode-restore")
            val restore = label("恢复原文", "Restore original")
            if (character) {
                check(node(updated, editable = true).performAction(AccessibilityNodeInfo.ACTION_CLICK))
                await("focus before restoring") { node(updated, editable = true).isFocused }
                rotateEditor(landscape = true)
                val keyboard = awaitEditorKeyboard()
                val button = Rect().also(node(restore)::getBoundsInScreen)
                assertTrue("Restore behind keyboard", !button.isEmpty && button.bottom <= keyboard.top)
                preview("$mode-restore-typing")
                hold(restore, longPress = false)
            } else click(restore)
            node(misspelled, editable = true)
            assertTrue(reply()?.fullTextContent?.contains(updated) == true)
            if (character) {
                preview("$mode-restoring")
                hold(save, longPress = false)
            } else click(save)
            await("restored reply") { reply()?.replyEdit == null && reply()?.fullTextContent == "$meeting\n\n$misspelled" }
            if (character) returnToChatPortrait()
            node(misspelled)
            val previous = model.uiState.value.settings.searchEnabled
            click(search)
            await("tap toggled smart search") {
                if (character) model.searchGrant.value != null else model.uiState.value.settings.searchEnabled != previous
            }
            if (character) assertEquals(previous, model.uiState.value.settings.searchEnabled)
            click(search)
            hold(search)
            node(label("搜索来源", "Search provider"))
            assertEquals(previous, model.uiState.value.settings.searchEnabled)
            assertEquals(null, model.searchGrant.value)
            preview("$mode-provider")
            click(label("自定义 API", "Custom API"), scroll = true)
            node(label("搜索与工具", "Search & tools"))
            node(label("完整 HTTPS 地址", "Full HTTPS URL"), scroll = true)
            preview("$mode-custom")
            runner.runOnMainSync { activity.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE }
            await("settings landscape") { activity.resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE }
            node(label("完整 HTTPS 地址", "Full HTTPS URL"), scroll = true)
            preview("$mode-custom-wide")
            runner.runOnMainSync { activity.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_PORTRAIT }
            await("settings portrait") { activity.resources.configuration.orientation == Configuration.ORIENTATION_PORTRAIT }
            node(label("完整 HTTPS 地址", "Full HTTPS URL"), scroll = true)
            val endpoint = "https://library.example.invalid/search"
            val custom = WebSearchProvider.CUSTOM
            await("custom search address field") {
                find { it.isEditable && !it.isPassword }?.performAction(
                    AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
                        putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, endpoint)
                    },
                ) == true
            }
            node(endpoint, editable = true)
            hold(label("保存并使用", "Save and use"), scroll = true, longPress = false)
            await("saved endpoint and manual activation") {
                model.webSearchStore.selected.value == custom && model.webSearchStore.setup(custom).endpoint == endpoint &&
                    model.searchGrant.value == null
            }
            click(label("删除此配置", "Delete configuration"), scroll = true)
            node(label("删除此配置？", "Delete this configuration?"))
            click(label("删除", "Delete"))
            await("return to channel search") {
                model.webSearchStore.selected.value == WebSearchProvider.NATIVE && !model.webSearchStore.isConfigured(custom)
            }
        } finally {
            if (::model.isInitialized) model.webSearchStore.clearAll()
            closeFixture(store, character)
        }
    }

    @Test fun replySelectionAfterRotation() = inReplyLab {
        val store = HistoryStorage.get(app)
        val anchor = "会面地点在图书馆"
        val text = (1..36).joinToString("\n") { if (it == 22) "${anchor}南门。" else "这是第 ${it} 行行程记录。" }
        val position = text.indexOf(anchor) + anchor.length
        try {
            seed(store, character = false, summarized = false)
            display(character = false)
            hold(misspelled)
            click(label("编辑回复", "Edit reply"), scroll = true)
            val field = node(misspelled, editable = true)
            check(field.performAction(AccessibilityNodeInfo.ACTION_CLICK))
            check(field.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
            }))
            check(node(anchor, editable = true).performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, Bundle().apply {
                putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, position)
                putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, position)
            }))
            await("selected insertion point") { node(anchor, editable = true).textSelectionEnd == position }
            preview("long-before-rotation")
            for (wide in listOf(true, false, true)) {
                rotateEditor(wide)
                checkReplyField(text, position)
                preview(if (wide) "long-cursor" else "long-back")
            }
            runner.sendKeyDownUpSync(KeyEvent.KEYCODE_1)
            node("${anchor}1南门", editable = true)
            preview("long-landscape-typed")
            hold(label("取消", "Cancel"), longPress = false)
            node(misspelled)
            assertEquals("$meeting\n\n$misspelled", model.uiState.value.activeSession?.visibleMessages()?.last()?.fullTextContent)
        } finally {
            closeFixture(store, character = false)
        }
    }

    @Test fun editAndSearchInRegularChat() = replyTools(character = false)
    @Test fun editAndSearchInCharacterChat() = replyTools(character = true)

    @Test fun normalChatPinsPublicTextAndSummary() = exercise(character = false)
    @Test fun characterChatPinsOnlyPressedBubbleAndSummary() = exercise(character = true)
}
