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
    ) = gate.withLock {
        // The process may have stopped after unlink, after commit, or before publishing a draft.
        if (discarded.isNotEmpty()) writer.runSerializedMutation { chat.media.retire(discarded) }
        if (withContext(Dispatchers.Main.immediate) { pins() } == null) return@withLock
        writer.runSerializedRead {
            if (!writer.hasPendingOrFailedWrites()) studio.writeTransaction {
                avatars.collect(referencedAvatars(), startup, retiredAvatars)
            }
        }
        if (cold) recoverOldFiles()
        if (!writer.runSerializedRead { chat.media.hasTickets() }) return@withLock
        while (true) {
            yield()
            when (writer.runSerializedMutation { chat.media.advance() }) {
                Step.BLOCKED -> return@withLock
                Step.READY -> break
                Step.MORE -> continue
            }
        }
        while (true) {
            yield()
            val protected = withContext(Dispatchers.Main.immediate) { pins() } ?: return@withLock
            val step = writer.runSerializedMutation {
                chat.media.collectPage(files, protected) { !writer.hasPendingOrFailedWrites() }
            }
            if (step != Step.MORE) return@withLock
        }
    }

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
