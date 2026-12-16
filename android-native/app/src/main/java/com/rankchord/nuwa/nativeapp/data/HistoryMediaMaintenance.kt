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

/** Cleanup is subordinate to the writer. Never delay a committed delete or turn a retry into rollback. */
internal class HistoryMediaMaintenance(
    private val chat: ChatDatabase,
    private val studio: KnowledgeDatabase,
    private val files: AttachmentStore,
    private val avatars: CharacterAvatarStore,
    private val writer: SessionPersistenceCoordinator,
) {
    private val gate = Mutex()
    private val startup = System.currentTimeMillis() - (SystemClock.elapsedRealtime() - Process.getStartElapsedRealtime())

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
