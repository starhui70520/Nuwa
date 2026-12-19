package com.rankchord.nuwa.nativeapp.data

import android.os.Process
import android.os.SystemClock
import com.rankchord.nuwa.nativeapp.data.HistoryMediaIndex.Step
import com.rankchord.nuwa.nativeapp.service.AttachmentStore
import com.rankchord.nuwa.nativeapp.service.CharacterAvatarStore
import java.nio.file.Files
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.yield

/**
 * 模块职责：本地聊天附件与创作工坊角色头像的后台增量垃圾回收协调器。
 * 调用链与依赖：由 [HistoryStorage] 持有，在启动同步与删除清理后由 `ChatViewModel` 调用 [recover]，
 * 协调 [ChatDatabase.media]、[KnowledgeDatabase.referencedAvatars]、[AttachmentStore]、[CharacterAvatarStore] 与 [SessionPersistenceCoordinator]。
 * 核心约束：
 * 1. 垃圾回收完全从属于持久化写入器——任何时候只要 [SessionPersistenceCoordinator.hasPendingOrFailedWrites] 为真，立即中止本轮回收，绝不误删尚未落盘会话引用的新文件。
 * 2. 冷启动目录对账（[recoverOldFiles]）仅登记进程启动时刻（`startup`）之前修改过的历史遗留文件，且在获取 UI 草稿保护集 `pins()` 时切回 `Dispatchers.Main.immediate` 读取最新快照。
 */
internal class HistoryMediaMaintenance(
    private val chat: ChatDatabase,
    private val studio: KnowledgeDatabase,
    private val files: AttachmentStore,
    private val avatars: CharacterAvatarStore,
    private val writer: SessionPersistenceCoordinator,
) {
    private val gate = Mutex()
    private val startup = System.currentTimeMillis() - (SystemClock.elapsedRealtime() - Process.getStartElapsedRealtime())

    /**
     * 互斥执行角色头像孤儿清理、冷启动遗留附件扫描、媒体反向索引推进及按页无引用附件物理回收。
     */
    suspend fun recover(
        cold: Boolean,
        discarded: Collection<String>,
        retiredAvatars: Set<String>,
        pins: () -> Set<String>?,
        liveAvatars: () -> Set<String>?,
    ): Boolean = gate.withLock {
        // A writer may retire an uncommitted draft after a failed save. The ticket is idempotent.
        if (discarded.isNotEmpty()) writer.runSerializedMutation { chat.media.retire(discarded) }
        val ready = writer.runSerializedRead {
            if (writer.hasPendingOrFailedWrites()) return@runSerializedRead false
            studio.writeTransaction {
                // A director call can already be visible while its reply is still in flight.
                val held = liveAvatars() ?: return@writeTransaction false
                avatars.collect(referencedAvatars() + held, startup, retiredAvatars)
                true
            }
        }
        if (!ready) return@withLock false
        if (cold && !scanned) {
            recoverOldFiles()
            scanned = true
        }
        if (!writer.runSerializedRead { chat.media.hasTickets() }) return@withLock true
        var step: Step
        do {
            yield()
            step = writer.runSerializedMutation { chat.media.advance() }
        } while (step == Step.MORE)
        if (step == Step.BLOCKED) return@withLock false
        do {
            yield()
            val protected = withContext(Dispatchers.Main.immediate) { pins() } ?: return@withLock false
            step = writer.runSerializedMutation {
                chat.media.collectPage(files, protected) { !writer.hasPendingOrFailedWrites() }
            }
        } while (step == Step.MORE)
        step == Step.READY
    }

    private var scanned = false

    /** 冷启动后使用 `DirectoryStream` 流式扫描附件目录，将早于本次进程启动时刻的文件分批送入待核验退役队列。 */
    private suspend fun recoverOldFiles() = withContext(Dispatchers.IO) {
        val folder = files.filesDirectory.toPath()
        if (Files.isSymbolicLink(folder)) return@withContext
        // A directory walk is only needed after a process restart. Avoid materializing all paths.
        Files.newDirectoryStream(folder).use { entries ->
            val batch = ArrayList<String>(64)
            for (file in entries) {
                val name = file.fileName.toString()
                if (!files.isManagedAttachment(name) || file.toFile().lastModified() !in 1L until startup) continue
                batch.add(name)
                if (batch.size >= 64) {
                    writer.runSerializedMutation { chat.media.retire(batch) }
                    batch.clear()
                    yield()
                }
            }
            if (batch.isNotEmpty()) writer.runSerializedMutation { chat.media.retire(batch) }
        }
    }
}
