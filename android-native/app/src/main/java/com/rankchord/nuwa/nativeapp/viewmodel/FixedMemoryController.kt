package com.rankchord.nuwa.nativeapp.viewmodel

import android.app.Application
import android.content.Context
import androidx.lifecycle.viewModelScope
import com.rankchord.nuwa.nativeapp.model.ApiProtocol
import com.rankchord.nuwa.nativeapp.model.AppLocale
import com.rankchord.nuwa.nativeapp.model.AppSettings
import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.FixedMemory
import com.rankchord.nuwa.nativeapp.model.FixedRuleOption
import com.rankchord.nuwa.nativeapp.model.ImageVisibility
import com.rankchord.nuwa.nativeapp.model.ReplyStatus
import com.rankchord.nuwa.nativeapp.network.AiStreamClient
import com.rankchord.nuwa.nativeapp.network.canReferenceFrom
import com.rankchord.nuwa.nativeapp.service.FixedMemories
import com.rankchord.nuwa.nativeapp.service.FixedRuleBatch
import com.rankchord.nuwa.nativeapp.service.FixedRuleDistiller
import com.rankchord.nuwa.nativeapp.service.FixedRuleSources
import com.rankchord.nuwa.nativeapp.service.ImageMemory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Automatic classification is a separate billable operation. Never inherit consent for
 * descriptions, sponsored compaction or another model. Never fall back to a second account.
 * State and commits run on Main, source resolution and transport run off the UI thread.
 */
internal class FixedMemoryController(
    private val vm: ChatViewModel,
    private val load: (String) -> ChatSession?,
    private val pin: (ChatSession) -> (() -> Unit),
    private val commit: (ChatSession) -> Boolean,
    private val authorize: suspend (AccountOperations.ChatRequest) -> AppSettings,
    private val upload: suspend (FileAttachment, AppSettings) -> FileAttachment,
    private val release: (Set<String>, AppSettings) -> Unit,
) {
    private val prefs = vm.getApplication<Application>().getSharedPreferences("nuwa.fixed.rules", Context.MODE_PRIVATE)
    private val active = MutableStateFlow(allowed(vm.uiState.value.settings))
    val automatic = active.asStateFlow()
    private val status = MutableStateFlow<Map<String, String>>(emptyMap())
    val progress = status.asStateFlow()
    private val serial = Semaphore(1)
    private val tasks = mutableMapOf<Pair<String, String>, Job>()
    private var picker: Picker? = null

    private data class Picker(val sessionId: String, val scope: String, val batches: List<FixedRuleBatch>)

    private fun allowed(s: AppSettings) = s.hasActiveCredential &&
        prefs.getString("consent", null) == MemoryAccess.scope(s)

    private fun show(zh: String, en: String) =
        vm.showToast(if (vm.uiState.value.settings.locale == AppLocale.EN_US) en else zh)

    private fun update(id: String, state: String?) {
        status.value = if (state == null) status.value - id else status.value + (id to state)
    }

    fun setEnabled(enabled: Boolean) {
        val s = vm.uiState.value.settings
        if (enabled && !s.hasActiveCredential) {
            show("请先选择可用的模型渠道", "Select a provider first")
            return
        }
        if (!enabled) forget(null)
        val saved = prefs.edit().apply {
            if (enabled) putString("consent", MemoryAccess.scope(s)) else remove("consent")
        }.commit()
        active.value = enabled && saved
        status.value = status.value.filterValues { it != "permission" }
        if (!saved) show("未能保存规则提炼设置", "Could not save the rule setting")
    }

    fun routeChanged() {
        active.value = false
        forget(null)
        prefs.edit().remove("consent").commit()
    }

    fun forget(ids: Set<String>?) {
        if (ids == null || picker?.sessionId in ids) picker = null
        tasks.keys.filter { ids == null || it.first in ids }.forEach { tasks.remove(it)?.cancel() }
        status.value = if (ids == null) emptyMap() else status.value - ids
    }

    private fun edit(id: String, zh: String, en: String, operation: (ChatSession) -> ChatSession?): Boolean {
        val session = vm.uiState.value.activeSession?.takeIf { it.id == id && it.hasLoadedMessages } ?: return false
        val next = operation(session)
        if (next == null) {
            show("请检查来源和字数，最多 32 条，已启用内容共 12,000 字", "Check the source and length. Up to 32 notes, 12,000 active characters.")
            return false
        }
        if (next !== session && !commit(next)) return false
        if (status.value[id] == "limit") update(id, null)
        show(zh, en)
        return true
    }

    fun save(id: String, text: String, memoryId: String?, messageId: String?, spanId: String?) =
        edit(id, "已保存到本会话固定记忆", "Saved to this chat’s fixed memories") {
            FixedMemories.save(it, text, memoryId, messageId, spanId)
        }

    fun toggle(id: String, memoryId: String, on: Boolean) =
        edit(id, if (on) "已启用固定记忆" else "已暂停这条记忆", if (on) "Memory enabled" else "Memory paused") {
            FixedMemories.toggle(it, memoryId, on)
        }

    fun remove(id: String, memoryId: String) {
        edit(id, "已删除这条固定记忆", "Fixed memory removed") { FixedMemories.remove(it, memoryId) }
    }

    private suspend fun eligible(session: ChatSession, s: AppSettings, only: String?): List<FixedRuleBatch> =
        withContext(Dispatchers.IO) {
            val path = session.visibleMessages()
            val blocked = vm.db.imageMemories.notes(session.id, ImageMemory.owner(s), null)
                .filter { it.key.session == session.id && it.visibility == ImageVisibility.OFF }
                .mapTo(hashSetOf()) { it.key.file }
            FixedRuleSources.list(session, path, blocked, only) { file ->
                vm.attachmentStore.localFile(file)?.isFile == true
            }
        }

    /** Resolving the picker is entirely local. Its exact selection is re-checked before sending. */
    suspend fun options(id: String): List<FixedRuleOption> {
        val state = vm.uiState.value
        val session = state.activeSession?.takeIf { it.id == id && it.hasLoadedMessages } ?: return emptyList()
        val scope = MemoryAccess.scope(state.settings)
        val choices = eligible(session, state.settings, null)
        if (vm.uiState.value.activeSessionId != id || MemoryAccess.scope(vm.uiState.value.settings) != scope) return emptyList()
        picker = Picker(id, scope, choices)
        return choices.map { it.option() }
    }

    fun clearOptions(id: String) {
        if (picker?.sessionId == id) picker = null
    }

    fun manual(id: String, choice: String?) {
        val state = vm.uiState.value
        val selected = picker?.takeIf { p -> p.sessionId == id && state.activeSessionId == id &&
            p.scope == MemoryAccess.scope(state.settings) }?.batches?.let { all ->
            if (choice == null) all.singleOrNull() else all.singleOrNull { it.messageId == choice }
        }
        picker = null
        if (selected == null) {
            show("资料已变更，请重新选择", "The source changed. Select it again.")
            return
        }
        schedule(id, selected.messageId, selected)
    }

    fun afterReply(id: String, user: ChatMessage, reply: ChatMessage, submitted: AppSettings) {
        if (reply.status != ReplyStatus.DONE || reply.stopReason == "refusal" || reply.hasTemplateBlock ||
            !FixedRuleSources.usableCaption(user.content)) return
        val hint = FixedRuleSources.suggests(user)
        if (!hint && user.files.isEmpty()) return
        val current = vm.uiState.value.settings
        if (MemoryAccess.scope(submitted) != MemoryAccess.scope(current)) return
        if (!active.value || !allowed(current)) {
            if (hint && vm.uiState.value.activeSessionId == id) {
                update(id, "permission")
                if (!prefs.getBoolean("hintShown", false)) {
                    prefs.edit().putBoolean("hintShown", true).apply()
                    show("可在会话设置中开启自动提炼规则", "Enable automatic rule extraction in Chat Settings")
                }
            }
            return
        }
        schedule(id, user.id, null)
    }

    private fun schedule(id: String, messageId: String, selected: FixedRuleBatch?) {
        val manual = selected != null
        val key = id to messageId
        val session = load(id) ?: return
        if (tasks[key]?.isActive == true) return
        val request = vm.accounts.beginChatRequest()
        if (!request.settings.hasActiveCredential) {
            if (manual) show("请先登录或配置 API", "Sign in or configure an API first")
            return
        }
        fun current() = request.isCurrent() && (manual || active.value && allowed(request.settings))
        val job = vm.viewModelScope.launch(start = CoroutineStart.LAZY) {
            val unpin = pin(session)
            var result: String? = null
            try {
                request.bind()
                result = serial.withPermit {
                    if (!current()) return@withPermit null
                    val start = load(id) ?: return@withPermit null
                    if (start.fixedMemories.count { !it.isDeleted } >= FixedMemory.MAX_ITEMS ||
                        start.fixedMemories.filter { it.enabled }.sumOf { it.text.length } >= FixedMemory.MAX_TOTAL)
                        return@withPermit "limit"
                    val batch = eligible(start, request.settings, messageId).singleOrNull()
                        ?: return@withPermit if (manual) "failed" else null
                    if (selected != null && !selected.sameSource(batch)) return@withPermit "failed"
                    if (!current()) return@withPermit null
                    val settings = authorize(request)
                    val confirmed = load(id)?.let { eligible(it, request.settings, messageId).singleOrNull() }
                    if (!current() || !batch.sameSource(confirmed)) return@withPermit "failed"
                    val output = withTimeoutOrNull(120_000L) {
                        Extraction(extract(batch, settings))
                    } ?: return@withPermit "failed"
                    val extracted = output.value ?: return@withPermit "none"
                    // Another reply, re-upload, edit, import, branch change, exclusion or
                    // logout may have completed while the model was reading the attachments.
                    currentCoroutineContext().ensureActive()
                    if (!current()) return@withPermit null
                    val grounded = batch.copy(files = extracted.sources.map { batch.files[it] })
                    // Re-read locally if a parallel turn changed the snapshot. Never re-bill the model.
                    repeat(3) {
                        val latest = load(id) ?: return@withPermit null
                        val valid = eligible(latest, request.settings, messageId).singleOrNull()
                        if (!current() || !batch.sameSource(valid)) return@withPermit null
                        val now = load(id) ?: return@withPermit null
                        if (now.messages !== latest.messages || now.fixedMemories !== latest.fixedMemories ||
                            now.rootMessageId != latest.rootMessageId) return@repeat
                        val changed = FixedMemories.addRule(now, grounded, extracted.text) ?: return@withPermit "limit"
                        if (!commit(changed)) return@withPermit "failed"
                        if (vm.uiState.value.activeSessionId == id)
                            show("已提炼规则，可在会话设置中修改", "Rule saved. Edit it in Chat Settings.")
                        return@withPermit null
                    }
                    "failed"
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                // Do not log the provider response or sources. A failed auxiliary call cannot fail a chat.
                result = "failed"
            } finally {
                unpin()
                if (tasks[key] === currentCoroutineContext()[Job]) {
                    tasks.remove(key)
                    update(id, if (tasks.keys.any { it.first == id }) "running" else result)
                    if (manual && vm.uiState.value.activeSessionId == id) when (result) {
                        "none" -> show("没有识别到需要长期保留的规则", "No lasting rules found")
                        "failed" -> show("规则提炼未完成，请检查资料或稍后重试", "Could not extract rules. Check the sources or try again.")
                        "limit" -> show("固定记忆已满，请先精简内容", "Fixed memories are full. Shorten or remove a note.")
                        else -> Unit
                    }
                }
            }
        }
        tasks[key] = job
        update(id, "running")
        job.start()
    }

    private class Extraction(val value: FixedRuleDistiller.Result?)

    private suspend fun extract(batch: FixedRuleBatch, s: AppSettings): FixedRuleDistiller.Result? {
        val temporary = mutableSetOf<String>()
        val scope = AiStreamClient.providerScope(s.effectiveProtocol, s.effectiveBaseUrl, s.effectiveSecret, s.isUsingDeepSeekAccount)
        try {
            return withContext(Dispatchers.IO) {
                suspend fun resolve(file: FileAttachment, expired: Boolean = false): FileAttachment {
                    currentCoroutineContext().ensureActive()
                    val clean = file.copy(serverId = null, serverIdScope = null)
                    return when {
                        s.effectiveProtocol == ApiProtocol.GEMINI -> clean
                        !expired && file.canReferenceFrom(scope) -> file
                        else -> upload(clean, s).also { sent ->
                            sent.serverId?.takeIf { it.isNotBlank() && !it.startsWith("inline:") &&
                                batch.files.none { source -> source.serverId == it } }?.let(temporary::add)
                        }
                    }
                }
                currentCoroutineContext().ensureActive()
                val files = batch.files.map { resolve(it) }
                FixedRuleDistiller.run(vm.aiClient, FixedRuleDistiller.parameters(s, batch, files)) { expired ->
                    resolve(expired, expired = true)
                }
            }
        } finally {
            release(temporary, s)
        }
    }
}
