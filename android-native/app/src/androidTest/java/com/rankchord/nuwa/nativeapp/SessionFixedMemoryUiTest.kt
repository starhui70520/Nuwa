package com.rankchord.nuwa.nativeapp

import android.Manifest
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
import android.view.MotionEvent
import android.view.ViewConfiguration
import android.view.WindowManager
import android.view.accessibility.AccessibilityNodeInfo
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
import com.rankchord.nuwa.nativeapp.ui.screens.ChatScreen
import com.rankchord.nuwa.nativeapp.ui.screens.ContextMemorySheet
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
    private val card = CharacterCard(name = "Lamp keeper", persona = "A test character.")
    private val user = "Keep the blue lamp lit."
    private val first = "I can see the path."
    private val last = "Use the east gate."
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

    private fun hold(text: String, scroll: Boolean = false) {
        stage("hold $text")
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
            SystemClock.sleep(ViewConfiguration.getLongPressTimeout().toLong() + 300)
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

    private fun seed(store: HistoryStorage, character: Boolean) {
        fun file(name: String) = store.attachments.saveBytes("$sessionId $name".toByteArray(), name, "text/plain")
        val question = ChatMessage(id = "q", role = "user", content = user,
            selectedChildId = "a", files = listOf(file("lamp-rules.txt")))
        val answer = ChatMessage(id = "a", parentId = "q", role = "assistant", content = "$first\n\n$last",
            blocks = listOf(ReplyBlock.Thinking(text = privateThought), ReplyBlock.Text(text = "$first\n\n$last")))
        val other = ChatMessage(id = "b", parentId = "q", selectedChildId = "c", role = "assistant", content = "Alternative")
        val hidden = ChatMessage(id = "c", parentId = "b", selectedChildId = "d", role = "user",
            content = "A different branch", files = listOf(file("other-rules.txt")))
        val end = ChatMessage(id = "d", parentId = "c", role = "assistant", content = "Other path")
        val span = CompactionSpan(id = "s", startMessageId = "q", endMessageId = "a", title = title, summary = summary,
            coveredRounds = 1, originalTokensEstimate = 100, summaryTokensEstimate = 10)
        val session = ChatSession(id = sessionId, title = "Memory lab", rootMessageId = "q",
            messages = listOf(question, answer, other, hidden, end), compactions = listOf(span))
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
                NuwaNativeTheme(theme) {
                    ChatScreen(model, onOpenSettings = {}, onOpenContextSheet = { sheet = true },
                        onOpenRankChordLogin = {}, onOpenUrl = {}, onRequestExportSessions = { _, _ -> },
                        onShareSessionDirectly = {}, onPickCamera = {}, onPickGallery = {}, onPickFiles = {})
                    if (sheet) ContextMemorySheet(model, onDismiss = { sheet = false },
                        onOpenSelectiveExport = {}, onOpenMemorySettings = {})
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
            val wasAutomatic = model.automaticFixedRules.value
            if (!wasAutomatic) {
                click(label("自动提炼规则", "Auto-extract rules"), scroll = true)
                node(label("开启自动提炼规则？", "Auto-extract rules?"))
                click(cancel)
                assertFalse(model.automaticFixedRules.value)
            }
            val memories = label("固定记忆", "Pinned memories")
            click(memories, scroll = true)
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
    }

    @Test fun normalChatPinsPublicTextAndSummary() = exercise(character = false)
    @Test fun characterChatPinsOnlyPressedBubbleAndSummary() = exercise(character = true)
}
