package com.rankchord.nuwa.nativeapp.viewmodel

import android.app.Application
import android.content.Context
import androidx.lifecycle.viewModelScope
import com.rankchord.nuwa.nativeapp.model.*
import com.rankchord.nuwa.nativeapp.service.ImageDescription
import com.rankchord.nuwa.nativeapp.service.ImageMemory
import com.rankchord.nuwa.nativeapp.service.ImageMemoryPlan
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit

/** No generated text is interpreted as an instruction. Descriptions are local retrieval hints only. */
internal class ImageMemoryController(
    private val vm: ChatViewModel,
    private val authorize: suspend (AccountOperations.ChatRequest) -> AppSettings,
    private val upload: suspend (FileAttachment,AppSettings) -> FileAttachment,
    private val awaitWrites: suspend (String) -> Unit,
) {
    val images = ImageMemory(vm.db,vm.knowledgeDb,vm.attachmentStore)
    private val preferences = vm.getApplication<Application>().getSharedPreferences("nuwa.image.memory",Context.MODE_PRIVATE)
    private val version = MutableStateFlow(0L)
    val revision = version.asStateFlow()
    private val enabled = MutableStateFlow(isAllowed(vm.uiState.value.settings))
    val automatic = enabled.asStateFlow()
    private val requests = mutableMapOf<Triple<String,String,String>,Job>()
    private val serial = Semaphore(1)
    private var lastFailureNotice = -30_000L

    private fun isAllowed(s: AppSettings) = s.hasActiveCredential &&
        preferences.getString("description.consent",null) == MemoryAccess.scope(s)
    private fun toast(zh: String, en: String) {
        vm.showToast(if (vm.uiState.value.settings.locale == AppLocale.EN_US) en else zh)
    }
    private fun role(id: String) = vm.creationStudioState.value.bindingsBySessionId[id]
        ?.takeIf { it.mode == SessionRoleMode.CHARACTER_CHAT }?.characterId

    fun changedSettings(before: AppSettings, after: AppSettings) {
        if (MemoryAccess.scope(before) == MemoryAccess.scope(after)) return
        requests.values.toList().forEach { it.cancel() }
        enabled.value = false
        preferences.edit().remove("description.consent").commit()
        version.update { it + 1 }
    }

    fun setEnabled(on: Boolean) {
        val s = vm.uiState.value.settings
        if (on && (!s.hasActiveCredential || ImageMemory.owner(s).isBlank())) {
            toast("请先选择可用的识图渠道","Select a vision provider first")
            return
        }
        // This switch authorizes extra paid requests. Persist revocation before acknowledging it,
        // including when the user closes the process immediately after toggling it.
        if (!on) {
            enabled.value = false
            requests.values.toList().forEach { it.cancel() }
        }
        val saved = preferences.edit().apply {
            if (on) putString("description.consent", MemoryAccess.scope(s)) else remove("description.consent")
        }.commit()
        enabled.value = on && saved
        if (!saved) toast("未能保存自动描述设置，请检查存储空间", "Could not save the setting. Check device storage.")
    }

    suspend fun rows(id: String): List<ImageMemoryRow> {
        val state = vm.uiState.value
        val source = state.activeSession?.takeIf { it.id == id } ?: return emptyList()
        val actor = role(id)
        val owner = ImageMemory.owner(state.settings)
        return withContext(Dispatchers.IO) { images.rows(id,source.visibleMessages(),owner,actor) }
    }

    fun save(row: ImageMemoryRow, alias: String, visibility: ImageVisibility) {
        if (row.excluded) return
        val s = vm.uiState.value.settings
        val owner = ImageMemory.owner(s)
        val actor = role(row.sessionId)
        if (visibility == ImageVisibility.OFF) requests[Triple(row.sessionId,row.messageId,row.file.id)]?.cancel()
        vm.viewModelScope.launch {
            val ok = try {
                awaitWrites(row.sessionId)
                withContext(Dispatchers.IO) {
                    owner == ImageMemory.owner(vm.uiState.value.settings) &&
                        vm.db.imageMemories.save(row,owner,actor,alias,visibility)
                }
            } catch (cancel: CancellationException) { throw cancel } catch (_: Exception) { false }
            version.update { it + 1 }
            if (ok) toast("图片记忆已更新","Image memory updated")
            else toast("未保存，请检查原图和分享范围","Check the source and sharing scope")
        }
    }

    // OpenAI and Gemini can inline the explicitly shared local image. Some Anthropic
    // routes only accept a file ID. Use a temporary ID without rewriting either session.
    suspend fun prepareShared(
        plan: ImageMemoryPlan?, settings: AppSettings, temporary: MutableSet<String>,
    ): ImageMemoryPlan? {
        if (plan == null || settings.effectiveProtocol != ApiProtocol.ANTHROPIC) return plan
        val replacements = mutableMapOf<FileAttachment, FileAttachment>()
        for (hit in plan.hits) {
            if (hit.external) replacements[hit.file] = prepareFile(hit.file, settings, temporary)
        }
        return plan.withExternalFiles(replacements)
    }

    private suspend fun prepareFile(
        file: FileAttachment, settings: AppSettings, temporary: MutableSet<String>,
    ): FileAttachment {
        if (settings.effectiveProtocol != ApiProtocol.ANTHROPIC) return file
        val result = upload(file, settings)
        result.serverId?.takeIf { it.isNotBlank() && it != file.serverId && !it.startsWith("inline:") }
            ?.let(temporary::add)
        return result
    }

    fun release(temporary: Set<String>, settings: AppSettings) {
        if (temporary.isEmpty()) return
        vm.viewModelScope.launch(Dispatchers.IO) {
            for (id in temporary) {
                try {
                    vm.aiClient.deleteFile(id, settings)
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (_: Exception) {
                    // Best effort. A failed cleanup must never retry against another route.
                }
            }
        }
    }

    fun afterReply(sessionId: String, user: ChatMessage, reply: ChatMessage) {
        if (!enabled.value || !isAllowed(vm.uiState.value.settings) ||
            reply.status != ReplyStatus.DONE || reply.stopReason == "refusal" || reply.hasTemplateBlock ||
            user.files.none { it.isImage && !it.excludeFromMemory }) return
        val owner = ImageMemory.owner(vm.uiState.value.settings)
        val actor = role(sessionId)
        vm.viewModelScope.launch {
            awaitWrites(sessionId)
            if (!enabled.value || owner != ImageMemory.owner(vm.uiState.value.settings)) return@launch
            val rows = try {
                withContext(Dispatchers.IO) {
                    val source = vm.db.loadSession(sessionId) ?: return@withContext emptyList()
                    val original = source.visibleMessages().firstOrNull { it.id == user.id }
                        ?: return@withContext emptyList()
                    images.rows(sessionId, listOf(original), owner, actor, includeShared = false)
                }
            } catch (cancel: CancellationException) { throw cancel } catch (_: Exception) { return@launch }
            rows.filter { it.available && !it.excluded && it.visibility != ImageVisibility.OFF && it.description.isBlank() }
                .forEach { describe(it,manual=false) }
        }
    }

    fun describe(row: ImageMemoryRow, manual: Boolean = true) {
        if (row.external || row.excluded || row.visibility == ImageVisibility.OFF || !row.available) return
        val key = Triple(row.sessionId,row.messageId,row.file.id)
        if (requests[key]?.isActive == true) {
            if (manual) toast("图片描述生成中","Description in progress")
            return
        }
        val request = vm.accounts.beginChatRequest()
        val s = request.settings
        if (!s.hasActiveCredential || ImageMemory.owner(s).isBlank()) {
            if (manual) toast("请先配置识图渠道","Choose a vision provider first")
            return
        }
        if (manual) toast("正在生成图片描述","Describing image")
        val job = vm.viewModelScope.launch(start=CoroutineStart.LAZY) {
            try {
                request.bind()
                val ok = serial.withPermit {
                    val owner = ImageMemory.owner(s)
                    awaitWrites(row.sessionId)
                    val source = withContext(Dispatchers.IO) {
                        val active = vm.db.loadSession(row.sessionId)?.visibleMessages().orEmpty()
                        val current = active.firstOrNull { it.id == row.messageId && it.role == "user" }
                            ?: return@withContext null
                        val fresh = images.rows(row.sessionId, listOf(current), owner, role(row.sessionId), includeShared = false)
                            .firstOrNull { !it.external && it.file.id == row.file.id }
                        fresh?.takeIf { it.available && !it.excluded && it.visibility != ImageVisibility.OFF &&
                            it.file.localFileName == row.file.localFileName && (manual || it.description.isBlank()) }
                    } ?: return@withPermit false
                    if (!request.isCurrent() || !manual && !isAllowed(s)) return@withPermit false
                    val authorized = authorize(request)
                    val temporary = mutableSetOf<String>()
                    val description = try {
                        withContext(Dispatchers.IO) {
                            val file = prepareFile(source.file, authorized, temporary)
                            ImageDescription.generate(vm.aiClient, authorized, file)
                        }
                    } finally {
                        release(temporary, authorized)
                    }
                    if (!request.isCurrent() || !manual && !isAllowed(s)) return@withPermit false
                    withContext(Dispatchers.IO) {
                        vm.db.imageMemories.save(source,owner,role(row.sessionId),source.alias,source.visibility,description)
                    }
                }
                if (manual && ok) toast("图片描述已保存","Image description saved")
                else if (manual) toast("图片已变更，请重新选择","Image changed. Select it again.")
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                val now = android.os.SystemClock.elapsedRealtime()
                if (manual || (now - lastFailureNotice >= 30_000 && vm.uiState.value.activeSessionId == row.sessionId)) {
                    lastFailureNotice = now
                    toast("图片描述未完成，仍可按名称或轮次查找", "Description incomplete. You can still search by name or turn.")
                }
            } finally {
                if (requests[key] === coroutineContext[Job]) requests.remove(key)
                version.update { it + 1 }
            }
        }
        requests[key] = job
        job.start()
    }
}
