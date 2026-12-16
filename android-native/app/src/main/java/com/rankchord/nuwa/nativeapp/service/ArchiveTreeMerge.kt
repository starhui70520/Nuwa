package com.rankchord.nuwa.nativeapp.service

import com.rankchord.nuwa.nativeapp.model.ChatMessage
import com.rankchord.nuwa.nativeapp.model.ChatSession
import com.rankchord.nuwa.nativeapp.model.ReplyBlock
import com.rankchord.nuwa.nativeapp.model.SessionImportOutcome
import java.util.UUID

/** Pure merge and branch identity. SQLite and archive readers supply rows lazily. */
internal object ArchiveTreeMerge {
    internal fun mergeSessionBatch(
        incoming: List<ChatSession>,
        existing: List<ChatSession>,
        previousBranch: (id: String) -> ChatSession?,
        loadExisting: (ChatSession) -> ChatSession,
    ): MergeSessionsResult {
        val merged = existing.toMutableList()
        val existingById = HashMap<String, Int>(existing.size * 2)
        existing.forEachIndexed { idx, s -> existingById[s.id] = idx }

        var added = 0
        var updated = 0
        var skipped = 0
        var branched = 0
        var focusId: String? = null
        val changed = LinkedHashSet<String>()

        fun materialize(s: ChatSession): ChatSession {
            val loaded = if (s.hasLoadedMessages) s else loadExisting(s)
            check(loaded.hasLoadedMessages && loaded.id == s.id) { "本地对话正文读取失败，已取消合并，原记录未改动" }
            return loaded
        }

        incomingLoop@ for (itemRaw in incoming) {
            require(itemRaw.hasLoadedMessages) { "导入记录缺少正文，已取消合并" }
            // Callers can also supply sessions directly. A new row bypasses path matching,
            // so enforce the same identity constraints as a strict database read here.
            require(itemRaw.id.isNotBlank()) { "对话标识为空，已取消合并" }
            val messageIds = HashSet<String>(itemRaw.messages.size)
            require(itemRaw.messages.all { it.id.isNotBlank() && messageIds.add(it.id) }) {
                "存在空白或重复消息标识，已取消合并"
            }
            val item = itemRaw.normalizedTree()
            val idx = existingById[item.id]
            if (idx == null) {
                existingById[item.id] = merged.size
                merged.add(item)
                added += 1
                focusId = item.id
                changed.add(item.id)
                continue
            }

            val local = materialize(merged[idx]).normalizedTree()
            val localKeys = messagePathKeys(local)
            val incomingKeys = messagePathKeys(item)
            val localPaths = localKeys.values.groupingBy { it }.eachCount()
            val incomingPaths = incomingKeys.values.groupingBy { it }.eachCount()
            val localHasExtra = localPaths.any { (k, count) -> count > (incomingPaths[k] ?: 0) }
            val incomingHasExtra = incomingPaths.any { (k, count) -> count > (localPaths[k] ?: 0) }

            val conflictingFiles = ArchiveSupplement.conflicts(local, item, localKeys, incomingKeys)
            if (!incomingHasExtra && !conflictingFiles) {
                // A richer backup can fill missing bytes/anchors on a previously imported metadata-only row.
                val enriched = ArchiveSupplement.restore(local, item, localKeys, incomingKeys)
                if (enriched !== local) {
                    merged[idx] = enriched
                    updated++
                    changed.add(local.id)
                    focusId = local.id
                    continue
                }
                // Rules 1 & 2: Local identical or strictly ahead -> skip without overwriting
                skipped += 1
                if (focusId == null) focusId = local.id
                continue
            }

            val extended = if (!localHasExtra && !conflictingFiles) extendLocalTree(local, item, localKeys, incomingKeys) else null
            if (extended != null) {
                // Reuse local nodes, including IDs referenced by summaries, usage and local file bindings.
                val nextTitle = item.title.trim().ifEmpty { local.title }
                val nextPinned = local.isPinned || item.isPinned
                val nextPinnedAt = if (nextPinned) (local.pinnedAt ?: item.pinnedAt ?: item.updatedAt) else null
                merged[idx] = extended.copy(
                    title = nextTitle,
                    updatedAt = maxOf(local.updatedAt, item.updatedAt),
                    isPinned = nextPinned,
                    pinnedAt = nextPinnedAt,
                    hasLoadedMessages = true,
                )
                updated += 1
                focusId = local.id
                changed.add(local.id)
                continue
            }

            // Rule 4. Resolve only branches scoped to this source ID. A renamed
            // branch is still a match. Never overwrite a collision, an edited
            // branch, or a legacy random-ID chat with a similar title.
            var attempt = 0
            var branchId: String
            while (true) {
                branchId = ArchiveSessionIdentity.branch(item, attempt++)
                val candidate = existingById[branchId]?.let { merged[it] } ?: previousBranch(branchId) ?: break
                check(candidate.id == branchId) { "分支标识与本地正文不匹配" }
                val recorded = materialize(candidate)
                val keys = messagePathKeys(recorded)
                val paths = keys.values.groupingBy { it }.eachCount()
                if (incomingPaths.all { (key, count) -> (paths[key] ?: 0) >= count } &&
                    !ArchiveSupplement.conflicts(recorded, item, keys, incomingKeys)
                ) {
                    skipped += 1
                    if (focusId == null) focusId = branchId
                    continue@incomingLoop
                }
            }

            merged[idx] = local.copy(title = withBranchPrefix(local.title, "N分支·"), hasLoadedMessages = true)
            val incomingBranched = item.copy(
                id = branchId,
                title = withBranchPrefix(item.title, "D分支·"),
                hasLoadedMessages = true,
            )
            existingById[incomingBranched.id] = merged.size
            merged.add(incomingBranched)
            branched += 1
            focusId = incomingBranched.id
            changed.add(local.id)
            changed.add(incomingBranched.id)
        }

        return MergeSessionsResult(
            mergedSessions = merged,
            changedIds = changed,
            outcome = SessionImportOutcome(added, updated, skipped, branched, focusId),
        )
    }

    fun buildSessionPathSignatures(session: ChatSession): Set<String> = messagePathKeys(session).values.toHashSet()

    private fun messagePathKeys(session: ChatSession): Map<String, String> {
        val norm = session.normalizedTree()
        val byId = HashMap<String, ChatMessage>(norm.messages.size * 2)
        for (m in norm.messages) if (m.id !in byId) byId[m.id] = m
        val memo = HashMap<String, String>(norm.messages.size * 2)

        for (start in norm.messages) {
            if (start.id in memo) continue
            val chain = mutableListOf<ChatMessage>()
            val visiting = HashSet<String>()
            var cur: ChatMessage? = start
            while (cur != null && cur.id !in memo && visiting.add(cur.id)) {
                chain.add(cur)
                cur = cur.parentId?.let { byId[it] }
            }
            var parentSig = cur?.let { memo[it.id] } ?: "ROOT"
            for (node in chain.asReversed()) {
                val sig = hashStep(parentSig, messageSignature(node))
                memo[node.id] = sig
                parentSig = sig
            }
        }
        require(memo.size == norm.messages.size) { "存在重复消息标识，已取消合并" }
        return memo
    }

    internal fun hashStep(seed: String, text: String): String {
        var h1 = 0x811c9dc5u
        var h2 = 0x01000193u
        for (ch in seed) {
            val c = ch.code.toUInt()
            h1 = (h1 xor c) * 0x01000193u
            h2 = (h2 xor (c + 17u)) * 0x85ebca6bu
        }
        h1 = (h1 xor 0x3eu) * 0x01000193u
        h2 = (h2 xor 0x3eu) * 0x85ebca6bu
        for (ch in text) {
            val c = ch.code.toUInt()
            h1 = (h1 xor c) * 0x01000193u
            h2 = (h2 xor (c + 31u)) * 0x85ebca6bu
        }
        // Avoid Formatter and its temporary objects on every node of a large re-import.
        return buildString(16) {
            for (shift in 28 downTo 0 step 4) append("0123456789abcdef"[h1.toInt() ushr shift and 15])
            for (shift in 28 downTo 0 step 4) append("0123456789abcdef"[h2.toInt() ushr shift and 15])
        }
    }

    private fun messageSignature(msg: ChatMessage): String = if (msg.role == "user") {
        val files = msg.files.joinToString(",") { "${it.name.length}:${it.name}:${it.size}" }
        "U:${msg.content.length}:${msg.content}|$files"
    } else {
        val joined = msg.blocks.filterIsInstance<ReplyBlock.Text>().joinToString("\n") { it.text }.ifEmpty { msg.content }
        "${msg.role}:$joined"
    }

    private fun withBranchPrefix(title: String, prefix: String): String {
        val clean = title.trim()
            .removePrefix("N分支·")
            .removePrefix("D分支·")
            .trim()
            .ifEmpty { "未命名对话" }
        return "$prefix$clean"
    }

    // ZIP v3 assigns numeric IDs. Matching a filename globally can silently attach a file
    // from a different turn. Only extend a tree with an unambiguous, parent-preserving map.
    private fun extendLocalTree(
        local: ChatSession, incoming: ChatSession,
        localKeys: Map<String, String>, incomingKeys: Map<String, String>,
    ): ChatSession? {
        val candidates = incoming.messages.groupBy { incomingKeys.getValue(it.id) }
        val retained = HashMap<String, ChatMessage>()
        for (old in local.messages) {
            val matches = candidates[localKeys.getValue(old.id)] ?: return null
            val match = matches.singleOrNull() ?: matches.singleOrNull { it.id == old.id } ?: return null
            if (messageSignature(match) != messageSignature(old) || retained.put(match.id, old) != null) return null
        }
        val reserved = localKeys.keys.toMutableSet()
        val remap = incoming.messages.associate { node ->
            val id = retained[node.id]?.id ?: if (reserved.add(node.id)) node.id else UUID.randomUUID().toString()
            node.id to id
        }
        val messages = incoming.messages.map { node ->
            val old = retained[node.id]
            val parent = node.parentId?.let { remap[it] ?: return null }
            if (old != null && old.parentId != parent) return null
            val source = old ?: node
            val files = if (old == null) node.files else old.files.mapIndexed { index, file ->
                val restored = node.files[index]
                if (file.localFileName == null && restored.localFileName != null && file.id == restored.id)
                    file.copy(localFileName = restored.localFileName, mimeType = restored.mimeType)
                else file
            }
            source.copy(
                id = remap.getValue(node.id), parentId = parent,
                selectedChildId = node.selectedChildId?.let { remap[it] ?: return null }, files = files,
            )
        }
        val extended = local.copy(rootMessageId = incoming.rootMessageId?.let(remap::get), messages = messages)
        return ArchiveMemoryMetadata.merge(extended, incoming, remap)
    }
}
