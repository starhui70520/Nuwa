package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.CompactionSource
import com.rankchord.nuwa.nativeapp.model.CompactionSpan
import com.rankchord.nuwa.nativeapp.model.FileAttachment
import com.rankchord.nuwa.nativeapp.model.NuwaDefaults
import com.rankchord.nuwa.nativeapp.network.AiStreamException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.util.concurrent.ConcurrentHashMap

/**
 * 批次级规则文档原文只读缓存（线程安全）：
 * 按 `(file.id, localFileName, declaredSize, diskSize, lastModified, maxChars)` 索引物理读取结果。
 * 所有磁盘 I/O 与 DOCX XML 解析均在 `Dispatchers.IO` 且 `stateLock` 之外完成，锁内仅通过 [getPrepared] 做 O(1) 内存查表，
 * 既消除多段压缩中的 $O(N^2)$ 重复磁盘解析，又能在底层文件长度或修改时间戳变更时自动失效重读。
 */
internal class CompactionRuleTextCache(
    private val versionOf: (FileAttachment) -> FileVersion = { FileVersion(-1L, -1L) },
    private val reader: (FileAttachment, Int) -> String?,
) {
    /** 本地物理文件的版本指纹（磁盘字节长度 + 最后修改时间戳）。 */
    data class FileVersion(val diskSize: Long, val lastModified: Long)

    private data class CacheSlot(
        val fileId: String,
        val localFileName: String?,
        val declaredSize: Long,
        val maxChars: Int,
    )

    private data class CacheKey(
        val fileId: String,
        val localFileName: String?,
        val declaredSize: Long,
        val diskSize: Long,
        val lastModified: Long,
        val maxChars: Int,
    )

    private class CachedValue(val text: String?)

    private val entries = ConcurrentHashMap<CacheKey, CachedValue>()
    private val latestBySlot = ConcurrentHashMap<CacheSlot, CacheKey>()

    private fun slotOf(file: FileAttachment, maxChars: Int) = CacheSlot(
        fileId = file.id,
        localFileName = file.localFileName,
        declaredSize = file.size,
        maxChars = maxChars,
    )

    /** 在 IO 线程锁外批量预热 [files] 的文本抽取结果；相同文件版本仅物理读取一次，版本变化自动失效重读。 */
    fun prepare(files: Iterable<FileAttachment>, maxChars: Int) {
        if (maxChars <= 0) return
        val seenSlots = HashSet<CacheSlot>()
        for (file in files) {
            if (file.isImage || file.excludeFromMemory) continue
            val slot = slotOf(file, maxChars)
            if (!seenSlots.add(slot)) continue
            readOrLoad(file, maxChars)
        }
    }

    /** 在 IO 线程读取单个附件文本（命中同版本缓存直接返回，否则物理读取一次并更新最新槽位版本）。 */
    fun readOrLoad(file: FileAttachment, maxChars: Int): String? {
        if (file.isImage || maxChars <= 0) return null
        val version = runCatching { versionOf(file) }.getOrDefault(FileVersion(-1L, -1L))
        val slot = slotOf(file, maxChars)
        val key = CacheKey(
            fileId = file.id,
            localFileName = file.localFileName,
            declaredSize = file.size,
            diskSize = version.diskSize,
            lastModified = version.lastModified,
            maxChars = maxChars,
        )
        val cached = entries.computeIfAbsent(key) {
            CachedValue(runCatching { reader(file, maxChars) }.getOrNull())
        }
        latestBySlot[slot] = key
        return cached.text
    }

    /** 纯内存 O(1) 读取已预热缓存，严禁触发任何磁盘 I/O 或文件元数据系统调用（供 `stateLock` 持锁区内调用）。 */
    fun getPrepared(file: FileAttachment, maxChars: Int): String? {
        if (file.isImage || maxChars <= 0) return null
        val key = latestBySlot[slotOf(file, maxChars)] ?: return null
        return entries[key]?.text
    }

    companion object {
        /** 构造绑定到 [AttachmentStore] 本地沙盒文件的批次只读缓存，自动采集文件磁盘长度与 `lastModified` 版本键。 */
        fun forAttachmentStore(attachmentStore: AttachmentStore): CompactionRuleTextCache = CompactionRuleTextCache(
            versionOf = { file ->
                val local = attachmentStore.localFile(file)
                if (local == null) FileVersion(-1L, -1L) else FileVersion(local.length(), local.lastModified())
            },
            reader = { file, maxChars -> attachmentStore.readTextForCompaction(file, maxChars) },
        )
    }
}

/**
 * 模块职责：多段上下文压缩任务的受控并发批次调度、开场锚点先行生成、请求超限自动对半拆分降级与乐观锁串行发布协调器。
 * 调用链与依赖：由会话手动/自动整理入口在单线程宿主调度器（如 Main）上实例化并执行 [run]；
 * 下游依赖 [CompactionGuard]、[CompactionResponse]、[ContextCompaction] 及外部注入的摘要生成闭包（如 [SponsoredSummarizer.generate]）。
 * 核心约束与容错边界：
 * 1. 队列迁移由 [queueLock] 串行；乐观校验、摘要合并、发布、计数与暂停状态由 [stateLock] 串行。工作协程只在锁外等待模型并解析响应，因此既支持多线程调度又不牺牲批次并发。
 * 2. 开场先行：若首段从第 0 轮（开场设定轮）开始，强制先串行生成并发布首段摘要，再启动最多 [ContextCompaction.BATCH_COMPACT_CONCURRENCY]（3 路）协程并发处理后续区间，使后续区间能衔接开场记忆。
 * 3. 自适应降级与止损：遇 HTTP 400/413/422 体积超限时优先按二分法拆分子区间（`splitCompactionTarget`）或剥离前置摘要重试；遇鉴权/配额失败（401/402/403）或会话发生外部变更（[StaleCompaction]）立即抛出 `Halt` 取消同批其余任务；遇 429/5xx/网络中断进入 `paused` 状态不再派发新区间。
 */
internal class CompactionBatch(
    private val initial: ChatSession,
    private val visible: List<ChatMessage>,
    private val targets: List<CompactionTarget>,
    private val source: CompactionSource,
    private val purgeDisabled: Boolean,
    private val current: () -> ChatSession?,
    private val publish: (ChatSession) -> Unit,
    private val progress: (CompactionProgress) -> Unit,
    private val record: (warning: Boolean, message: String) -> Unit,
    private val generate: suspend (CompactionTarget) -> CompactionResponse,
) {
    private class Halt : RuntimeException()

    /** 可选规则原文读取器；在批次启动前由宿主注入，用于把静态锚定全文计入净节省守卫。 */
    var ruleTextReader: ((FileAttachment) -> String?)? = null
    /** 可选批次级规则原文只读缓存（优先于 [ruleTextReader]）；若仅设置 [ruleTextReader]，批次内部自动包装为同构缓存并在 IO 线程锁外预热。 */
    var ruleTextCache: CompactionRuleTextCache? = null
    private lateinit var guard: CompactionGuard
    private var activeRuleCache: CompactionRuleTextCache? = null
    private var visibleRounds: List<ContextRound> = emptyList()
    @Volatile var total = targets.size
        private set
    @Volatile var done = 0
        private set
    @Volatile var firstRejectedReply: String? = null
        private set

    /** 判断整个批次是否在无暂停、全部目标区间均被接纳且最终持久化落盘成功的状态下完整结束。 */
    fun completeAndStored(stored: Boolean) = stored && !paused && accepted > 0 && accepted == total

    @Volatile var accepted = 0
        private set
    @Volatile var lastError: String? = null
        private set
    @Volatile var paused = false
        private set
    private val queueLock = Mutex()
    /** 保护 [CompactionGuard]、发布回调、计数与 [paused] 的状态迁移；模型网络请求绝不在锁内执行。 */
    private val stateLock = Mutex()
    val failed get() = done - accepted
    val skipped get() = total - done
    private var noSavings = 0
    val onlyNoSavings get() = noSavings > 0 && noSavings == total && done == total
    @Volatile var inputCount = 0
        private set
    @Volatile var outputCount = 0
        private set
    @Volatile var input = 0L
        private set
    @Volatile var output = 0L
        private set

    private fun report() = progress(CompactionProgress(done, total))

    /** 在 IO 线程且完全处于 `stateLock` 之外预热 [spans] 引用的规则文档及其尾部的同源副本。 */
    private suspend fun prepareRuleCacheForSpans(spans: List<CompactionSpan>?) {
        val cache = activeRuleCache ?: return
        if (spans.isNullOrEmpty() || visibleRounds.isEmpty()) return
        val active = ContextCompaction.resolveActiveCompactions(visibleRounds, spans)
        val candidates = ContextCompaction.collectRuleAnchorCandidateFiles(visibleRounds, active)
        if (candidates.isEmpty()) return
        withContext(Dispatchers.IO) {
            cache.prepare(candidates, ContextCompaction.MAX_COMPACTION_CLASSIFICATION_CHARS)
        }
    }

    /** 执行整个压缩批次：先串行完成开场第 1 段（若有），再按有界并发度拉起工作协程消费剩余目标队列。 */
    suspend fun run() {
        report()
        visibleRounds = ContextCompaction.contextRounds(visible)
        val cache = ruleTextCache ?: ruleTextReader?.let { fallbackReader ->
            CompactionRuleTextCache(reader = { file, _ -> fallbackReader(file) })
        }
        activeRuleCache = cache
        guard = CompactionGuard(initial, purgeDisabled).also { activeGuard ->
            activeGuard.anchoredRuleTokenEstimator = { rounds, active ->
                cache?.let {
                    ContextCompaction.estimatedAnchoredRuleTokens(rounds, active) { file ->
                        it.getPrepared(file, ContextCompaction.MAX_COMPACTION_CLASSIFICATION_CHARS)
                    }
                } ?: 0
            }
            activeGuard.anchoredRuleTokenBreakdown = { rounds, active ->
                cache?.let {
                    ContextCompaction.estimatedAnchoredRuleTokensByFile(rounds, active) { file ->
                        it.getPrepared(file, ContextCompaction.MAX_COMPACTION_CLASSIFICATION_CHARS)
                    }
                }.orEmpty()
            }
        }
        prepareRuleCacheForSpans(initial.compactions)
        try {
            coroutineScope {
                // Publish the opening context first, then share it across bounded workers.
                val queue = ArrayDeque(targets)
                if (targets.firstOrNull()?.startRoundIndex == 0) process(queue.removeFirst())
                val workers = if (targets.size <= 3) 1 else ContextCompaction.BATCH_COMPACT_CONCURRENCY
                repeat(minOf(workers, queue.size)) {
                    launch {
                        while (true) {
                            val next = queueLock.withLock {
                                if (paused || queue.isEmpty()) null else queue.removeFirst()
                            } ?: break
                            currentCoroutineContext().ensureActive()
                            process(next)
                        }
                    }
                }
            }
        } catch (_: Halt) {
            // A stale owner or invalid credential cancels all outstanding siblings.
            currentCoroutineContext().ensureActive()
        }
    }

    /** 处理单个压缩目标（及其因请求体超限而动态裂变出的子目标栈），完成乐观锁校验、摘要请求、结果合并与异常恢复。 */
    private suspend fun process(initial: CompactionTarget) {
        val pending = ArrayDeque(listOf(initial))
        while (!paused && pending.isNotEmpty()) {
            currentCoroutineContext().ensureActive()
            val target = pending.removeFirst()
            val range = "${target.startRoundIndex + 1}-${target.endRoundIndex + 1}"
            var suppliedPrevious = false
            try {
                val request = stateLock.withLock {
                    val latest = guard.requireCurrent(current(), target)
                    val previous = if (target.strippedPreviousSummaries) emptyList() else {
                        ContextCompaction.recentPreviousSummariesForMessages(visible, latest.compactions, target.startRoundIndex)
                            .ifEmpty { target.previousSummaries }
                    }
                    suppliedPrevious = previous.isNotEmpty()
                    val repeats = if (target.rounds.none { row -> row.question.files.any { !it.isImage } }) {
                        emptySet()
                    } else activeRuleCache?.let { cache ->
                        val active = ContextCompaction.resolveActiveCompactions(visibleRounds, latest.compactions)
                        ContextCompaction.repeatedAnchoredRules(visibleRounds, active, target) { file ->
                            cache.getPrepared(file, ContextCompaction.MAX_COMPACTION_CLASSIFICATION_CHARS)
                        }
                    }.orEmpty()
                    target.copy(previousSummaries = previous, repeatedRuleIds = repeats)
                }
                val response = generate(request)
                currentCoroutineContext().ensureActive()
                val span = response.asSpan(request, source, NuwaDefaults.RANKAI_MODEL)
                if (activeRuleCache != null) {
                    val expected = stateLock.withLock { guard.currentExpectedCompactions() }
                    prepareRuleCacheForSpans(expected + span)
                }
                stateLock.withLock {
                    response.inputTokens?.let { inputCount++; input += it }
                    response.outputTokens?.let { outputCount++; output += it }
                    val next = guard.merge(current(), request, span)
                    publish(next)
                    accepted++
                    done++
                    report()
                    record(false, "range=$range result=accepted original=${span.originalTokensEstimate} " +
                        "summary=${span.summaryTokensEstimate} input=${response.inputTokens} output=${response.outputTokens}")
                }
            } catch (cancel: CancellationException) {
                stateLock.withLock {
                    if (firstRejectedReply == null) firstRejectedReply = target.rounds.first().reply.id
                }
                throw cancel
            } catch (error: StaleCompaction) {
                stateLock.withLock { reject(target, range, error.message ?: "会话已变更") }
                throw Halt()
            } catch (error: AiStreamException) {
                if (!paused && CompactionResponse.isSizeError(error)) {
                    // A child may acquire new file excerpts or preceding summaries. Check the actual
                    // encoded request against its rejected parent before allowing any network I/O.
                    val bounded = target.copy(byteLimitExclusive = minOf(
                        target.byteLimitExclusive, error.rejectedBytes ?: Long.MAX_VALUE,
                    ))
                    val split = ContextCompaction.splitCompactionTarget(bounded)
                    if (split != null) {
                        stateLock.withLock {
                            record(false, "range=$range result=split status=${error.httpStatus}")
                            total++
                            report()
                        }
                        pending.addFirst(split.second)
                        pending.addFirst(split.first)
                        continue
                    }
                    if (!target.strippedPreviousSummaries && suppliedPrevious) {
                        pending.addFirst(bounded.copy(previousSummaries = emptyList(), strippedPreviousSummaries = true))
                        continue
                    }
                }
                // Let already dispatched peers finish and validate. Never start the next paid
                // range after a quota rejection, a transport failure or an ambiguous gateway result.
                val status = error.httpStatus.takeIf { it in 100..599 } ?: error.gatewayStatus
                stateLock.withLock {
                    if (CompactionResponse.shouldPause(error)) pause(status?.let { "HTTP $it" } ?: "接口未完成")
                    reject(target, range, status?.let { "HTTP $it" } ?: "接口未完成", status)
                }
                if (status == 401 || status == 402 || status == 403) throw Halt()
            } catch (error: Exception) {
                stateLock.withLock {
                    if (error is java.io.IOException) pause("网络中断")
                    val reason = if (error is IllegalStateException) {
                        error.message?.takeIf { it.isNotBlank() } ?: "摘要未通过校验，已保留原文"
                    } else "未完成整理"
                    val reasonTag = when {
                        error !is IllegalStateException -> "exception"
                        reason.contains("未节省") -> "no_savings"
                        reason.contains("硬性规则账本") -> "missing_ledger"
                        reason.contains("未正常结束") -> "truncated"
                        reason.contains("未收到摘要正文") -> "empty"
                        reason.contains("未变小") -> "not_smaller"
                        else -> "validation"
                    }
                    reject(target, range, reason, reasonTag = reasonTag)
                }
            }
        }
    }

    /** 仅在持有 [stateLock] 时调用，保证首错原因与暂停标志原子发布。 */
    private fun pause(reason: String) {
        if (!paused) lastError = reason
        paused = true
    }

    /** 仅由 [process] 在持有 [stateLock] 时调用，原子更新失败计数、首败锚点、终态原因与进度。 */
    private fun reject(
        target: CompactionTarget,
        range: String,
        reason: String,
        status: Int? = null,
        reasonTag: String? = null,
    ) {
        done++
        if (firstRejectedReply == null) firstRejectedReply = target.rounds.first().reply.id
        if (reasonTag == "no_savings") noSavings++
        if (!paused) lastError = reason
        report()
        record(true, "range=$range result=failed original=${target.originalTokensEstimate}" +
            (status?.let { " status=$it" } ?: "") +
            (reasonTag?.let { " reason=$it" } ?: ""))
    }
}
